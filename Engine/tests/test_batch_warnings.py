"""What a batch tells the operator about a job it completed imperfectly.

The single-image path emits every `result.warnings` entry as a `warning`
event. The batch path read only `result.error` and dropped the rest, so a
run of 231 images produced 2790 events and not one warning -- including the
warning that says glyph validation was skipped.
"""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path


def _adapter_module():
    adapter_path = Path(__file__).resolve().parents[1] / "skiagrafia_engine.py"
    spec = importlib.util.spec_from_file_location("skiagrafia_engine", adapter_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class BatchWarningTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.adapter = _adapter_module()

    def _state_with(self, **job_overrides):
        job = {
            "id": "image-0001-abc123",
            "sourceURL": "file:///input/product.png",
            "stagedSourceURL": "file:///output/.engine-input/image-0001-abc123-product.png",
            "status": "complete",
            "message": "Completed with 3 real layers",
            "layerCount": 3,
            "outputs": None,
            "excludedLabels": [],
            "selectionPolicies": [],
        }
        job.update(job_overrides)
        return {
            "version": 1,
            "batchID": "batch-abc123",
            "outputDirectory": "file:///output",
            "confirmedLabels": ["product"],
            "jobs": [job],
        }

    def test_the_status_payload_carries_a_jobs_warnings(self) -> None:
        """Without this the app cannot show them even if it wanted to."""
        state = self._state_with(
            warnings=["Empty or tiny mask for 'button' (x10)"]
        )

        payload = self.adapter._batch_status_payload(state)

        self.assertEqual(
            payload["jobs"][0]["warnings"],
            ["Empty or tiny mask for 'button' (x10)"],
        )

    def test_a_job_with_no_warnings_reports_an_empty_list(self) -> None:
        """Additive in protocol v1: absent means none, never missing."""
        payload = self.adapter._batch_status_payload(self._state_with())

        self.assertEqual(payload["jobs"][0]["warnings"], [])

    def test_a_job_queued_again_drops_the_warnings_it_had(self) -> None:
        """Warnings describe one attempt. Carrying them onto the next one
        would report a skipped check that the new attempt may well make."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source_directory = root / "input"
            source_directory.mkdir()
            source = source_directory / "product.png"
            source.write_bytes(b"local input")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": source_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            job = state["jobs"][0]
            interrupted = {
                **job,
                "status": "running",
                "warnings": ["Glyphs for 'letters' could not be validated individually"],
            }
            self.adapter._write_batch_state(
                output_directory, {**state, "jobs": [interrupted]}
            )

            reloaded, _ = self.adapter._load_batch_state(
                {"outputDirectory": output_directory.as_uri()}
            )

            self.assertEqual(reloaded["jobs"][0]["status"], "pending")
            self.assertEqual(reloaded["jobs"][0].get("warnings", []), [])

    def test_a_retried_job_drops_the_warnings_of_the_attempt_that_failed(self) -> None:
        """Same reason as a resumed job: they describe the previous attempt."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source_directory = root / "input"
            source_directory.mkdir()
            source = source_directory / "product.png"
            source.write_bytes(b"local input")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": source_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            job = state["jobs"][0]
            failed = {
                **job,
                "status": "failed",
                "message": "Invalid image input",
                "warnings": ["Could not locate 'product'"],
            }
            self.adapter._write_batch_state(
                output_directory, {**state, "jobs": [failed]}
            )

            reloaded, _ = self.adapter._load_batch_state(
                {"outputDirectory": output_directory.as_uri()}
            )
            requeued = self.adapter._retried_jobs(reloaded, {job["id"]})

            self.assertEqual(requeued["jobs"][0]["status"], "pending")
            self.assertEqual(requeued["jobs"][0].get("warnings", []), [])


if __name__ == "__main__":
    unittest.main()
