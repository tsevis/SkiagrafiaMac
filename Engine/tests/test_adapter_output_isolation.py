"""Focused contract tests for development-adapter output confinement."""
from __future__ import annotations

import importlib.util
import os
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
from PIL import Image


def _adapter_module():
    adapter_path = Path(__file__).resolve().parents[1] / "skiagrafia_engine.py"
    spec = importlib.util.spec_from_file_location("skiagrafia_engine", adapter_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _mlx_worker_module():
    worker_path = Path(__file__).resolve().parents[1] / "mlx_sam3_worker.py"
    spec = importlib.util.spec_from_file_location("mlx_sam3_worker", worker_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _adapter_modules():
    """Every loaded module that makes up the adapter."""
    return [
        module
        for name, module in list(sys.modules.items())
        if name == "skiagrafia_engine" or name.startswith("adapter.")
    ]


def _replace_adapter_function(name, replacement):
    """Swap a module-level function across every binding the adapter holds.

    The adapter's modules import each other by name, so one function can be
    bound in several modules at once. Replacing a single binding would leave
    the others calling the original, and a test would silently observe nothing.
    """
    originals = [
        (module, getattr(module, name))
        for module in _adapter_modules()
        if hasattr(module, name)
    ]
    assert originals, f"no adapter module binds {name}"
    for module, _ in originals:
        setattr(module, name, replacement)
    return originals


def _restore_adapter_function(name, originals):
    for module, original in originals:
        setattr(module, name, original)


class AdapterOutputIsolationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.adapter = _adapter_module()

    def test_staged_source_is_confined_to_the_run_directory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / "input.png"
            source.write_bytes(b"local input")
            output = root / "output"
            output.mkdir()

            staged = self.adapter._stage_source_for_pipeline(source, output)

            self.assertEqual(staged.parent, output / ".engine-input")
            self.assertEqual(staged.read_bytes(), b"local input")
            self.assertEqual(source.read_bytes(), b"local input")

    def test_rejects_artifact_outside_the_run_directory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            output = root / "output"
            output.mkdir()
            outside = root / "outside.tiff"
            outside.write_bytes(b"not an export")

            with self.assertRaisesRegex(RuntimeError, "outside this local export directory"):
                self.adapter._validated_output_path(
                    outside,
                    output,
                    description="TIFF export",
                )

    def test_mlx_preflight_reports_a_missing_python_runtime(self) -> None:
        missing_python = "/tmp/skiagrafia-missing-python3.13"
        previous = os.environ.get("SKIAGRAFIA_MLX_PYTHON")
        os.environ["SKIAGRAFIA_MLX_PYTHON"] = missing_python
        try:
            issues = self.adapter._mlx_bridge_issues()
        finally:
            if previous is None:
                os.environ.pop("SKIAGRAFIA_MLX_PYTHON", None)
            else:
                os.environ["SKIAGRAFIA_MLX_PYTHON"] = previous

        self.assertTrue(any(issue["id"] == "mlx-python-missing" for issue in issues))

    def test_mlx_runtime_override_preserves_a_virtual_environment_symlink(self) -> None:
        previous = os.environ.get("SKIAGRAFIA_MLX_PYTHON")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            base_python = root / "base-python"
            base_python.touch()
            venv_python = root / ".venv" / "bin" / "python"
            venv_python.parent.mkdir(parents=True)
            venv_python.symlink_to(base_python)
            os.environ["SKIAGRAFIA_MLX_PYTHON"] = str(venv_python)
            try:
                resolved = self.adapter._mlx_python_executable()
            finally:
                if previous is None:
                    os.environ.pop("SKIAGRAFIA_MLX_PYTHON", None)
                else:
                    os.environ["SKIAGRAFIA_MLX_PYTHON"] = previous

        self.assertEqual(resolved, str(venv_python.absolute()))

    def test_automatic_backend_prefers_mlx_only_when_the_local_checkpoint_exists(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            models_directory = Path(temporary) / "models"
            checkpoint = models_directory / "mlx_sam3" / "sam3-mod-weights" / "model.safetensors"
            checkpoint.parent.mkdir(parents=True)

            self.assertEqual(
                self.adapter._effective_segmentation_backend("auto", models_directory),
                "sam2",
            )
            checkpoint.write_bytes(b"local checkpoint placeholder")
            self.assertEqual(
                self.adapter._effective_segmentation_backend("auto", models_directory),
                "mlx-sam3",
            )

    def test_mlx_bridge_sends_a_native_geometric_prompt_for_manual_boxes(self) -> None:
        cache_owner = mock.Mock()
        bridge = self.adapter.MLXSAM3SubprocessBridge(
            python_executable=sys.executable,
            source_directory=Path.cwd(),
            working_directory=Path(tempfile.gettempdir()) / "skiagrafia-mlx-bridge-test",
            cache_owner=cache_owner,
            confidence=0.2,
            core_directory=Path.cwd(),
            localization_confidence=0.65,
        )
        image = self.adapter.np.zeros((100, 200, 3), dtype=self.adapter.np.uint8)
        prompt_matched_mask = self.adapter.np.zeros((100, 200), dtype=self.adapter.np.uint8)
        prompt_matched_mask[10:60, 20:120] = 255
        high_confidence_fragment = self.adapter.np.zeros((100, 200), dtype=self.adapter.np.uint8)
        high_confidence_fragment[10:20, 20:30] = 255
        bridge._detect = mock.Mock(
            return_value=[
                mock.Mock(confidence=0.4, mask=prompt_matched_mask),
                mock.Mock(confidence=0.99, mask=high_confidence_fragment),
            ]
        )

        result = bridge.segment(image, (20, 10, 120, 60), "cup")

        self.assertTrue(self.adapter.np.array_equal(result, prompt_matched_mask))
        bridge._detect.assert_called_once_with(
            image,
            "cup",
            manual_box=[0.35, 0.35, 0.5, 0.5],
        )
        cache_owner.segment.assert_not_called()

    def test_mlx_manual_box_stays_inside_the_source_image(self) -> None:
        image = self.adapter.np.zeros((4, 4, 3), dtype=self.adapter.np.uint8)

        with self.assertRaisesRegex(RuntimeError, "outside the source image"):
            self.adapter.MLXSAM3SubprocessBridge._normalized_manual_box(image, (0, 0, 5, 4))

    def test_local_vlm_preflight_checks_existing_assets_without_starting_a_server(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            cache = root / "huggingface" / "hub"
            launcher = root / "llama-server"
            launcher.touch()
            for model, (repository, weights_name, projector_name) in self.adapter._LOCAL_VLM_FILES.items():
                snapshot = cache / f"models--{repository}" / "snapshots" / "local"
                snapshot.mkdir(parents=True)
                (snapshot / weights_name).write_bytes(b"w" * 1_000_001)
                (snapshot / projector_name).write_bytes(b"p" * 1_000_001)

            component, issues = self.adapter._vlm_component(
                {
                    "vlm_backend": "local",
                    "local_primary_model": "Qwen3-VL-8B-Instruct",
                    "local_fallback_model": "gemma-4-12B-it",
                },
                cache_directory=cache,
                local_server_binary=launcher,
            )

        self.assertEqual(component["state"], "ready")
        self.assertIn("No model process was started", component["detail"])
        self.assertEqual(issues, [])

    def test_vlm_preflight_rejects_a_nonlocal_service_endpoint(self) -> None:
        component, issues = self.adapter._vlm_component(
            {"vlm_backend": "ollama", "ollama_url": "https://example.com"}
        )

        self.assertEqual(component["state"], "error")
        self.assertTrue(any(issue["id"] == "vlm-endpoint-invalid" for issue in issues))

    def test_mlx_worker_uses_the_model_geometric_prompt_and_writes_a_real_mask(self) -> None:
        worker_module = _mlx_worker_module()

        class FakeMX:
            def eval(self, value):
                return value

        class FakeProcessor:
            confidence_threshold = 0.0

            def __init__(self) -> None:
                self.geometric_calls: list[tuple[list[float], bool, dict]] = []

            def set_image(self, image):
                return {"image": image}

            def reset_all_prompts(self, state):
                return None

            def add_geometric_prompt(self, *, box, label, state):
                self.geometric_calls.append((box, label, state))
                return {
                    "masks": np.array([[[[1, 0, 0], [0, 1, 0]]]], dtype=np.uint8),
                    "boxes": np.array([[0, 0, 3, 2]], dtype=float),
                    "scores": np.array([0.91], dtype=float),
                }

            def set_text_prompt(self, label, state):
                raise AssertionError("a manual box must not become a text prompt")

        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_path = root / "input.png"
            Image.new("RGB", (3, 2), "white").save(input_path)
            worker = worker_module.Worker(root, root)
            processor = FakeProcessor()
            worker.processor = processor
            worker.mx = FakeMX()
            worker.np = np
            worker.image_type = Image

            detections = worker.detect(
                {
                    "id": "manual-box",
                    "imagePath": str(input_path),
                    "outputDirectory": str(root),
                    "manualBox": [0.5, 0.5, 1.0, 1.0],
                }
            )

            self.assertEqual(processor.geometric_calls[0][0], [0.5, 0.5, 1.0, 1.0])
            self.assertTrue(processor.geometric_calls[0][1])
            self.assertEqual(len(detections), 1)
            stored_mask = np.load(detections[0]["maskPath"], allow_pickle=False)
            self.assertEqual(stored_mask.shape, (2, 3))
            self.assertGreater(int(stored_mask.sum()), 0)

    def test_native_model_library_override_is_in_memory_and_requires_a_folder(self) -> None:
        previous = os.environ.get("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY")
        with tempfile.TemporaryDirectory() as temporary:
            models_directory = Path(temporary) / "models"
            models_directory.mkdir()
            os.environ["SKIAGRAFIA_ENGINE_MODELS_DIRECTORY"] = str(models_directory)
            try:
                overridden = self.adapter._apply_native_preference_overrides({"models_directory": "legacy"})
            finally:
                if previous is None:
                    os.environ.pop("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY", None)
                else:
                    os.environ["SKIAGRAFIA_ENGINE_MODELS_DIRECTORY"] = previous

        self.assertEqual(overridden["models_directory"], str(models_directory.resolve()))

    def test_processing_uses_the_model_library_the_preflight_reported(self) -> None:
        """The core's own default stopped being the shared library on
        2026-10-09. A preflight that checks one folder and a run that loads
        another reported "Ready" and then failed on every image."""
        with tempfile.TemporaryDirectory() as temporary:
            shared = Path(temporary) / "ai" / "claudecode" / "mozaix" / "models"
            shared.mkdir(parents=True)
            with mock.patch.object(Path, "home", return_value=Path(temporary)), \
                    mock.patch.dict(os.environ, {"SKIAGRAFIA_ENGINE_MODELS_DIRECTORY": ""}):
                with mock.patch.object(
                    self.adapter, "_configured_core_preferences", return_value={}
                ):
                    overridden = self.adapter._apply_native_preference_overrides(
                        {"models_directory": ""}
                    )

            self.assertEqual(overridden["models_directory"], str(shared.resolve()))

    def test_preflight_keeps_model_library_and_mlx_requirements_separate(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            models_directory = Path(temporary) / "models"
            models_directory.mkdir()

            model_component, model_issues = self.adapter._model_library_component(models_directory)
            mlx_component, mlx_issues = self.adapter._mlx_component(models_directory, required=False)

        self.assertEqual(model_component["id"], "model-library")
        self.assertEqual(model_component["state"], "error")
        self.assertTrue(any(issue["id"] == "model-library-assets-missing" for issue in model_issues))
        self.assertEqual(mlx_component["id"], "mlx-sam3")
        self.assertEqual(mlx_component["state"], "notRequired")
        self.assertEqual(mlx_issues, [])

    def test_selection_request_is_bounded_human_intent_not_a_confirmed_label(self) -> None:
        request = self.adapter._selection_request(
            {"selectionRequest": "  Only the leftmost red bag; exclude captions.  "}
        )

        self.assertEqual(request, "Only the leftmost red bag; exclude captions.")
        self.assertEqual(self.adapter._confirmed_labels({"confirmedLabels": []}), [])
        with self.assertRaisesRegex(ValueError, "at most 2000 characters"):
            self.adapter._selection_request({"selectionRequest": "x" * 2_001})

    def test_a_single_image_domain_guide_must_be_the_convention_beside_its_source(self) -> None:
        """The batch path already snapshots a reviewed folder's guide. A single
        image has no reviewed folder, so the only defensible boundary is the
        image's own directory and the conventional filename."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            folder = root / "shoot"
            folder.mkdir()
            source = folder / "product.png"
            source.write_bytes(b"local input")
            guide = folder / "skiagrafia_guide.toml"
            guide.write_text("[domain]\nname = 'Test'\n", encoding="utf-8")
            elsewhere = root / "skiagrafia_guide.toml"
            elsewhere.write_text("[domain]\nname = 'Elsewhere'\n", encoding="utf-8")
            misnamed = folder / "notes.toml"
            misnamed.write_text("[notes]\n", encoding="utf-8")

            self.assertIsNone(self.adapter._source_knowledge_pack({}, source))
            self.assertEqual(
                self.adapter._source_knowledge_pack({"knowledgePackURL": guide.as_uri()}, source),
                guide.resolve(),
            )
            with self.assertRaisesRegex(ValueError, "skiagrafia_guide.toml"):
                self.adapter._source_knowledge_pack({"knowledgePackURL": misnamed.as_uri()}, source)
            with self.assertRaisesRegex(ValueError, "beside"):
                self.adapter._source_knowledge_pack({"knowledgePackURL": elsewhere.as_uri()}, source)

    def test_scan_candidates_carry_the_child_parts_the_core_found(self) -> None:
        """discover_parts is on by default in the core, so every scan already
        produces child parts. Dropping them left the native review step unable
        to offer a part the local pipeline had genuinely identified."""
        parent = mock.Mock(canonical_label="monitor", display_label="monitor", confidence=0.8)
        childless = mock.Mock(canonical_label="cable", display_label="cable", confidence=0.4)
        result = mock.Mock(
            candidates=[parent, childless],
            children_by_parent={"monitor": ["screen", "stand"]},
        )

        candidates = self.adapter._scan_candidates(result)

        self.assertEqual([c["id"] for c in candidates], ["monitor", "cable"])
        self.assertEqual(candidates[0]["children"], ["screen", "stand"])
        self.assertEqual(candidates[1]["children"], [])

    def test_scan_candidates_carry_no_unmeasured_confidence(self) -> None:
        """A scan only asks the vision-language model for labels; the core
        stamps each one 0.8 or 0.72 by prompt style. The app showed that as
        "72% confidence" on every suggestion, a number nothing measured."""
        candidate = mock.Mock(canonical_label="phone", display_label="phone", confidence=0.72)
        result = mock.Mock(candidates=[candidate], children_by_parent={})

        self.assertIsNone(self.adapter._scan_candidates(result)[0]["confidence"])

    def test_a_scan_that_found_nothing_says_so(self) -> None:
        """A flat field, noise and a one-pixel image all scanned to no objects
        and reported "Local semantic scan complete" -- the same sentence as a
        scan that found eight. The app then showed an empty review step with
        nothing explaining it."""
        self.assertEqual(
            self.adapter._scan_completion_message([]),
            "Local semantic scan found no objects in this image.",
        )
        self.assertEqual(
            self.adapter._scan_completion_message([{"id": "monitor"}]),
            "Local semantic scan complete",
        )

    def test_process_outputs_identify_the_all_objects_composite(self) -> None:
        """The composite already travels inside tiffURLs, so the app cannot tell
        it apart from a per-layer export. Naming it lets the canvas treat the
        whole-subject sidecar as what it is."""
        with tempfile.TemporaryDirectory() as temporary:
            output_directory = Path(temporary)
            layer_tiff = output_directory / "image_layer-001.tiff"
            composite = output_directory / "image_all-objects.tiff"
            svg = output_directory / "image.svg"
            for path in (layer_tiff, composite, svg):
                path.write_bytes(b"real local export")
            result = mock.Mock(
                svg_path=str(svg),
                tiff_files=[str(layer_tiff), str(composite)],
                all_objects_tiff_path=str(composite),
            )

            outputs = self.adapter._process_outputs(result, output_directory)

            self.assertEqual(outputs["allObjectsTIFFURL"], composite.resolve().as_uri())
            self.assertEqual(len(outputs["tiffURLs"]), 2)
            self.assertEqual(outputs["svgURL"], svg.resolve().as_uri())

    def test_output_mode_is_a_bounded_choice_that_defaults_to_both(self) -> None:
        """output_mode is not among the core's preferences, so the adapter hard
        coded it and a user could never ask for vector only, which skips the
        per-layer matte and TIFF work entirely."""
        self.assertEqual(self.adapter._output_mode({}), "vector+bitmap")
        self.assertEqual(self.adapter._output_mode({"outputMode": "vector"}), "vector")
        self.assertEqual(self.adapter._output_mode({"outputMode": "bitmap"}), "bitmap")
        for invalid in ["", "svg", "vector+", 3, None.__class__]:
            with self.assertRaisesRegex(ValueError, "outputMode"):
                self.adapter._output_mode({"outputMode": invalid})

    def test_a_resumed_batch_keeps_the_output_mode_it_started_with(self) -> None:
        """Changing what a half-finished batch produces partway through would
        leave one run with two different kinds of output."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputMode": "vector",
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            self.assertEqual(state["outputMode"], "vector")

            reloaded, _ = self.adapter._load_batch_state(
                {"outputDirectory": output_directory.as_uri()}
            )
            self.assertEqual(reloaded["outputMode"], "vector")

    def test_a_preset_and_a_folder_guide_are_mutually_exclusive(self) -> None:
        """Both supply a Domain Guide. Accepting both would leave which one won
        to import order rather than to the person who chose them."""
        self.assertIsNone(self.adapter._preset_id({}))
        self.assertEqual(
            self.adapter._preset_id({"presetID": "apple-the-first-50-years"}),
            "apple-the-first-50-years",
        )
        with self.assertRaisesRegex(ValueError, "presetID"):
            self.adapter._preset_id({"presetID": ""})
        with self.assertRaisesRegex(ValueError, "presetID"):
            self.adapter._preset_id({"presetID": 7})
        with self.assertRaisesRegex(ValueError, "not both"):
            self.adapter._preset_id(
                {
                    "presetID": "apple-the-first-50-years",
                    "knowledgePackURL": "file:///tmp/shoot/skiagrafia_guide.toml",
                }
            )

    def test_a_batch_freezes_the_preset_it_started_with(self) -> None:
        """A resume must not swap the vocabulary a half-finished run used."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "presetID": "apple-the-first-50-years",
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            self.assertEqual(state["presetID"], "apple-the-first-50-years")

            reloaded, _ = self.adapter._load_batch_state(
                {"outputDirectory": output_directory.as_uri()}
            )
            self.assertEqual(reloaded["presetID"], "apple-the-first-50-years")

    def test_the_native_vlm_backend_override_is_in_memory_and_bounded(self) -> None:
        """The adapter must never edit the Tkinter app's preferences file, so a
        native choice of semantic backend has to be a per-run override like the
        segmentation one already is."""
        preferences = {"vlm_backend": "ollama"}
        with mock.patch.dict(os.environ, {"SKIAGRAFIA_ENGINE_VLM_BACKEND": "local"}):
            overridden = self.adapter._apply_native_preference_overrides(preferences)
            self.assertEqual(overridden["vlm_backend"], "local")
            self.assertEqual(self.adapter._configured_vlm_backend(), "local")
        # The caller's dictionary is left alone.
        self.assertEqual(preferences["vlm_backend"], "ollama")

        with mock.patch.dict(os.environ, {"SKIAGRAFIA_ENGINE_VLM_BACKEND": "gpt"}):
            with self.assertRaisesRegex(ValueError, "SKIAGRAFIA_ENGINE_VLM_BACKEND"):
                self.adapter._apply_native_preference_overrides(preferences)

    def test_processing_options_are_bounded_and_absent_means_inherit(self) -> None:
        """These settings reach the pipeline today only through the Tkinter
        application's preferences file, which this app must never edit. An
        absent option has to keep meaning "use whatever that file says"."""
        self.assertEqual(self.adapter._processing_options({}), {})

        supplied = self.adapter._processing_options(
            {
                "processingOptions": {
                    "qualityProfile": "detailed",
                    "interrogationProfile": "deep",
                    "preservePathDetail": False,
                    "discoverParts": False,
                    "cornerThreshold": 45,
                    "speckle": 6,
                    "lengthThreshold": 3.5,
                    "boxThreshold": 0.4,
                    "textThreshold": 0.3,
                }
            }
        )
        self.assertEqual(supplied["qualityProfile"], "detailed")
        self.assertEqual(supplied["interrogationProfile"], "deep")
        self.assertIs(supplied["preservePathDetail"], False)
        self.assertIs(supplied["discoverParts"], False)
        self.assertEqual(supplied["cornerThreshold"], 45)
        self.assertEqual(supplied["lengthThreshold"], 3.5)

        for invalid in [
            {"qualityProfile": "maximum"},
            {"interrogationProfile": "detailed"},
            {"preservePathDetail": "yes"},
            {"solidMasks": 1},
            {"cornerThreshold": 5},
            {"cornerThreshold": 200},
            {"speckle": 0},
            {"lengthThreshold": 99.0},
            {"boxThreshold": 0},
            {"textThreshold": 1.5},
            {"qualityProfile": 3},
        ]:
            with self.assertRaises(ValueError, msg=f"accepted {invalid}"):
                self.adapter._processing_options({"processingOptions": invalid})

        with self.assertRaisesRegex(ValueError, "processingOptions"):
            self.adapter._processing_options({"processingOptions": ["nope"]})

    def test_a_batch_freezes_the_processing_options_it_started_with(self) -> None:
        """A resume must not quietly finish a run at a different quality."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "processingOptions": {"qualityProfile": "fast"},
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            self.assertEqual(state["processingOptions"], {"qualityProfile": "fast"})

            reloaded, _ = self.adapter._load_batch_state(
                {"outputDirectory": output_directory.as_uri()}
            )
            self.assertEqual(reloaded["processingOptions"], {"qualityProfile": "fast"})

    def test_every_processing_option_maps_onto_a_preference_the_core_reads(self) -> None:
        """A typo in the mapping would be silent: the option would validate,
        land under a name nothing reads, and the run would quietly ignore it.
        Tie the names to the core's own defaults instead."""
        legacy_root = self.adapter._legacy_root()
        if not legacy_root.is_dir():
            self.fail(f"The local core checkout is required for this test: {legacy_root}")
        sys.path.insert(0, str(legacy_root))
        try:
            from utils.preferences import DEFAULT_PREFERENCES
        finally:
            sys.path.remove(str(legacy_root))

        options = {
            "qualityProfile": "fast",
            "interrogationProfile": "deep",
            "preservePathDetail": False,
            "discoverParts": False,
            "cornerThreshold": 45,
            "speckle": 6,
            "lengthThreshold": 3.5,
            "boxThreshold": 0.4,
            "textThreshold": 0.3,
            "solidMasks": True,
            "verifyObjects": True,
            "refineEdges": True,
        }
        applied = self.adapter._preferences_with_options({}, options)
        unknown = sorted(set(applied) - set(DEFAULT_PREFERENCES))
        self.assertEqual(unknown, [], "these preference names are not read by the core")
        self.assertEqual(len(applied), len(options), "an option was dropped or merged")
        self.assertEqual(applied["quality_profile"], "fast")
        self.assertEqual(applied["vtracer_corner_threshold"], 45)
        self.assertEqual(applied["sam_box_threshold"], 0.4)
        self.assertIs(applied["solid_masks"], True)
        self.assertIs(applied["verify_objects"], True)
        self.assertIs(applied["refine_edges"], True)

    def test_processing_options_leave_the_core_preferences_untouched(self) -> None:
        """The preferences dictionary belongs to the Tkinter application; a run
        borrows it rather than owning it."""
        original = {"quality_profile": "balanced"}
        applied = self.adapter._preferences_with_options(original, {"qualityProfile": "fast"})
        self.assertEqual(original, {"quality_profile": "balanced"})
        self.assertEqual(applied["quality_profile"], "fast")
        self.assertIs(self.adapter._preferences_with_options(original, {}), original)

    def test_an_unset_processing_option_is_the_same_as_an_absent_one(self) -> None:
        """A client that serialises its unset options as null means the same
        thing as one that omits them. Rejecting null would make a request fail
        for choosing nothing."""
        options = self.adapter._processing_options(
            {"processingOptions": {"qualityProfile": None, "speckle": 6}}
        )
        self.assertEqual(options, {"speckle": 6})

    def test_processing_options_carry_the_semantic_fallback_settings(self) -> None:
        """A saved batch template records these, and the core's factory reads
        both as per-run overrides, so there is no reason to drop them."""
        options = self.adapter._processing_options(
            {
                "processingOptions": {
                    "fallbackMode": "always_enrich",
                    "enableTiledFallback": False,
                }
            }
        )
        self.assertEqual(options["fallbackMode"], "always_enrich")
        self.assertIs(options["enableTiledFallback"], False)

        overrides = self.adapter._interrogation_overrides("", options)
        self.assertEqual(overrides["fallback_mode"], "always_enrich")
        self.assertIs(overrides["enable_tiled_fallback"], False)

        with self.assertRaisesRegex(ValueError, "fallbackMode"):
            self.adapter._processing_options({"processingOptions": {"fallbackMode": "guess"}})

    def _batch_template(self, **overrides):
        legacy_root = self.adapter._legacy_root()
        if not legacy_root.is_dir():
            self.fail(f"The local core checkout is required for this test: {legacy_root}")
        sys.path.insert(0, str(legacy_root))
        try:
            from core.batch_template import BatchTemplate
        finally:
            sys.path.remove(str(legacy_root))
        fields = {
            "name": "Apple run",
            "created_at": "2026-01-01T00:00:00+00:00",
            "source_image": "/tmp/shoot/product.png",
            "confirmed_labels": ["product"],
            "confirmed_children": {},
            "output_mode": "vector",
            "corner_threshold": 45,
            "speckle": 6,
            "length_threshold": 3.5,
            "vtracer_quality": "maximum",
        }
        fields.update(overrides)
        return BatchTemplate(**fields)

    def test_a_template_maps_onto_the_settings_this_app_carries(self) -> None:
        """vtracer_quality is quality_profile in the batch wizard's vocabulary;
        the translation lives in ui/batch/batch_view.py and is mirrored here."""
        entry = self.adapter._template_entry(Path("/tmp/apple-run.json"), self._batch_template())

        self.assertEqual(entry["id"], "apple-run")
        self.assertEqual(entry["name"], "Apple run")
        self.assertEqual(entry["confirmedLabels"], ["product"])
        self.assertEqual(entry["outputMode"], "vector")
        options = entry["processingOptions"]
        self.assertEqual(options["qualityProfile"], "detailed")
        self.assertEqual(options["cornerThreshold"], 45)
        self.assertEqual(options["speckle"], 6)
        self.assertEqual(options["lengthThreshold"], 3.5)
        # Whatever it maps must survive the same validation a request does.
        self.assertEqual(
            self.adapter._processing_options({"processingOptions": options}), options
        )

    def test_a_template_says_what_this_app_cannot_apply(self) -> None:
        """Adopting a template while silently dropping part of it would be the
        kind of half-truth the rest of this app refuses to tell."""
        plain = self.adapter._template_entry(Path("/tmp/a.json"), self._batch_template())
        self.assertEqual(plain["unsupported"], [])

        loaded = self.adapter._template_entry(
            Path("/tmp/b.json"),
            self._batch_template(
                confirmed_children={"product": ["label"]},
                guide_path="/somewhere/else/skiagrafia_guide.toml",
                preferred_vlm="qwen2.5vl:7b",
                text_reasoner_model="gemma4:e4b",
            ),
        )
        settings = [item["setting"] for item in loaded["unsupported"]]
        self.assertEqual(
            settings,
            ["confirmedChildren", "guidePath", "preferredVLM", "textReasonerModel"],
        )
        for item in loaded["unsupported"]:
            self.assertTrue(item["reason"], f"{item['setting']} has no reason")

    def test_terminal_job_statuses_are_drawn_from_the_status_vocabulary(self) -> None:
        """The batch path needs both 'every valid status' and 'the ones that
        mean finished'. Spelling either as a literal set is how the two drift:
        a status added to one and not the other reads as valid everywhere and
        terminal nowhere."""
        statuses = set(self.adapter.JobStatus)
        self.assertEqual(
            {str(status) for status in statuses},
            {"pending", "running", "complete", "failed", "skipped"},
        )
        self.assertTrue(self.adapter.TERMINAL_STATUSES <= statuses)
        self.assertEqual(
            {str(status) for status in self.adapter.TERMINAL_STATUSES},
            {"complete", "failed", "skipped"},
        )
        # Values loaded from JSON are plain strings; they must still compare.
        self.assertIn("complete", self.adapter.TERMINAL_STATUSES)
        self.assertNotIn("running", self.adapter.TERMINAL_STATUSES)

    def test_replacing_a_job_leaves_the_state_it_was_given_untouched(self) -> None:
        """The batch path writes its manifest and emits events from the same
        state object. Editing a job in place means a value already handed to an
        event can change under it; producing a new state cannot."""
        original = {
            "batchID": "batch-1",
            "jobs": [
                {"id": "a", "status": "pending", "message": ""},
                {"id": "b", "status": "pending", "message": ""},
            ],
        }
        original_jobs = original["jobs"]
        first_job = original_jobs[0]

        updated = self.adapter._state_with_job(
            original, 0, {"id": "a", "status": "complete", "message": "done"}
        )

        self.assertEqual(updated["jobs"][0]["status"], "complete")
        self.assertEqual(updated["jobs"][1], original_jobs[1])
        # Nothing the caller still holds has changed.
        self.assertIs(original["jobs"], original_jobs)
        self.assertEqual(first_job["status"], "pending")
        self.assertEqual(original["jobs"][0]["status"], "pending")
        self.assertIsNot(updated["jobs"], original_jobs)

    def test_mlx_detections_are_ordered_the_way_the_core_orders_them(self) -> None:
        """Layer identifiers are assigned in detection order, so the order is
        what decides which instance ends up in object-001. The core sorts its
        MLX detections spatially for exactly that reason; a bridge that returns
        the worker's order instead makes the same image produce differently
        numbered exports depending on which front end ran it."""
        unordered = [
            mock.Mock(bbox=(662, 103, 700, 156)),
            mock.Mock(bbox=(0, 421, 35, 590)),
            mock.Mock(bbox=(64, 254, 122, 306)),
        ]

        ordered = self.adapter._spatially_ordered(unordered)

        self.assertEqual(
            [detection.bbox for detection in ordered],
            [(0, 421, 35, 590), (64, 254, 122, 306), (662, 103, 700, 156)],
        )
        # Same left edge falls back to the top edge, as the core's key does.
        tied = [mock.Mock(bbox=(10, 90, 20, 100)), mock.Mock(bbox=(10, 5, 20, 15))]
        self.assertEqual(
            [d.bbox for d in self.adapter._spatially_ordered(tied)],
            [(10, 5, 20, 15), (10, 90, 20, 100)],
        )

    def test_manual_boxes_are_converted_to_real_source_pixels(self) -> None:
        detections = self.adapter._manual_detections(
            {
                "manualDetections": [
                    {
                        "label": "cup",
                        "boundingBox": {"x": 0.1, "y": 0.25, "width": 0.5, "height": 0.5},
                    }
                ]
            },
            ["cup"],
            image_width=1_000,
            image_height=800,
        )

        self.assertEqual(detections, [{"label": "cup", "bbox": [100, 200, 600, 600]}])

    def test_manual_box_requires_a_confirmed_label_and_valid_bounds(self) -> None:
        with self.assertRaisesRegex(ValueError, "must also be a confirmed label"):
            self.adapter._manual_detections(
                {
                    "manualDetections": [
                        {
                            "label": "cup",
                            "boundingBox": {"x": 0, "y": 0, "width": 0.5, "height": 0.5},
                        }
                    ]
                },
                ["vase"],
                image_width=100,
                image_height=100,
            )

        with self.assertRaisesRegex(ValueError, "must stay within the source image"):
            self.adapter._manual_detections(
                {
                    "manualDetections": [
                        {
                            "label": "cup",
                            "boundingBox": {"x": 0.8, "y": 0, "width": 0.3, "height": 0.5},
                        }
                    ]
                },
                ["cup"],
                image_width=100,
                image_height=100,
            )

    def test_batch_stages_only_reviewed_sources_inside_its_run_directory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")
            output = root / "batch-output"

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": output.as_uri(),
                }
            )

            staged = Path(state["jobs"][0]["stagedSourceURL"].removeprefix("file://"))
            self.assertEqual(output_directory, output.resolve())
            self.assertTrue(staged.is_relative_to(output_directory / ".engine-input"))
            self.assertEqual(staged.read_bytes(), b"local input")
            self.assertTrue((output_directory / "native-batch-state.json").is_file())

    def test_batch_persists_explicit_per_image_triage_without_changing_global_labels(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            first = input_directory / "first.png"
            second = input_directory / "second.png"
            first.write_bytes(b"first")
            second.write_bytes(b"second")

            state, _ = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [first.as_uri(), second.as_uri()],
                    "confirmedLabels": ["product", "person"],
                    "selectionRequest": "Select product; exclude captions.",
                    "triageDecisions": [
                        {"sourceURL": first.as_uri(), "excludedLabels": ["product"]},
                        {
                            "sourceURL": second.as_uri(),
                            "excludedLabels": [],
                            "selectionPolicies": [{"label": "person", "selection": "largest"}],
                        },
                    ],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )

            self.assertEqual(state["confirmedLabels"], ["product", "person"])
            self.assertEqual(state["selectionRequest"], "Select product; exclude captions.")
            self.assertEqual(state["jobs"][0]["excludedLabels"], ["product"])
            self.assertEqual(state["jobs"][1]["excludedLabels"], [])
            self.assertEqual(
                state["jobs"][1]["selectionPolicies"],
                [{"label": "person", "selection": "largest"}],
            )
            self.assertEqual(
                self.adapter._batch_job_labels(state["jobs"][0], state["confirmedLabels"]),
                ["person"],
            )
            self.assertEqual(
                self.adapter._batch_job_triage(state["jobs"][1], state["confirmedLabels"]),
                (["product", "person"], {"person": "largest"}),
            )

    def test_batch_stages_a_domain_guide_inside_its_isolated_workspace(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            guide = input_directory / "skiagrafia_guide.toml"
            source.write_bytes(b"local input")
            guide.write_text("[domain]\nname = 'Test domain'\n", encoding="utf-8")

            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "knowledgePackURL": guide.as_uri(),
                    "outputDirectory": (root / "output").as_uri(),
                }
            )

            staged = self.adapter._batch_knowledge_pack_path(state, output_directory)
            self.assertIsNotNone(staged)
            assert staged is not None
            self.assertTrue(staged.is_relative_to(output_directory / ".engine-guide"))
            self.assertEqual(staged.read_text(encoding="utf-8"), guide.read_text(encoding="utf-8"))

    def test_batch_rejects_domain_guides_outside_the_reviewed_input_folder(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            outside_guide = root / "skiagrafia_guide.toml"
            source.write_bytes(b"local input")
            outside_guide.write_text("[domain]\nname = 'Outside'\n", encoding="utf-8")

            with self.assertRaisesRegex(ValueError, "must be inside inputDirectoryURL"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [source.as_uri()],
                        "confirmedLabels": ["product"],
                        "knowledgePackURL": outside_guide.as_uri(),
                        "outputDirectory": (root / "output").as_uri(),
                    }
                )

    def test_batch_state_write_leaves_no_temporary_file_behind(self) -> None:
        """A failed state write must not leave a partial file in the batch
        directory, where a later resume would find it beside the real one."""
        with tempfile.TemporaryDirectory() as temporary:
            output_directory = Path(temporary) / "output"
            output_directory.mkdir()

            with mock.patch.object(self.adapter.os, "replace", side_effect=OSError("no space")):
                with self.assertRaises(OSError):
                    self.adapter._write_batch_state(output_directory, {"version": 1})

            self.assertEqual(sorted(p.name for p in output_directory.iterdir()), [])

    def test_batch_rejects_a_toml_that_is_not_the_conventional_domain_guide(self) -> None:
        """PROTOCOL.md names skiagrafia_guide.toml, and resume already enforces
        that name. Accepting any .toml at batchStart lets an unrelated file be
        staged under the guide's name and used as the batch's Domain Guide."""
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            unrelated = input_directory / "notes.toml"
            source.write_bytes(b"local input")
            unrelated.write_text("[notes]\nkeep = true\n", encoding="utf-8")

            with self.assertRaisesRegex(ValueError, "skiagrafia_guide.toml"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [source.as_uri()],
                        "confirmedLabels": ["product"],
                        "knowledgePackURL": unrelated.as_uri(),
                        "outputDirectory": (root / "output").as_uri(),
                    }
                )

    def test_batch_triage_rejects_unreviewed_sources_and_unconfirmed_labels(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            outside = root / "outside.png"
            source.write_bytes(b"local input")
            outside.write_bytes(b"local input")

            with self.assertRaisesRegex(ValueError, "not a reviewed batch source"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [source.as_uri()],
                        "confirmedLabels": ["product"],
                        "triageDecisions": [{"sourceURL": outside.as_uri(), "excludedLabels": ["product"]}],
                        "outputDirectory": (root / "outside-source-output").as_uri(),
                    }
                )

            with self.assertRaisesRegex(ValueError, "globally confirmed labels"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [source.as_uri()],
                        "confirmedLabels": ["product"],
                        "triageDecisions": [{"sourceURL": source.as_uri(), "excludedLabels": ["person"]}],
                        "outputDirectory": (root / "unknown-label-output").as_uri(),
                    }
                )

            with self.assertRaisesRegex(ValueError, "target an included globally confirmed label"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [source.as_uri()],
                        "confirmedLabels": ["product"],
                        "triageDecisions": [{
                            "sourceURL": source.as_uri(),
                            "excludedLabels": ["product"],
                            "selectionPolicies": [{"label": "product", "selection": "largest"}],
                        }],
                        "outputDirectory": (root / "excluded-policy-output").as_uri(),
                    }
                )

    def test_skipped_triage_job_is_terminal_without_claiming_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")
            state, _ = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "triageDecisions": [{"sourceURL": source.as_uri(), "excludedLabels": ["product"]}],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            job = state["jobs"][0]
            job.update(
                status="skipped",
                message="Skipped by per-image human triage",
                layerCount=0,
                outputs=None,
            )

            payload = self.adapter._batch_status_payload(state)

            self.assertEqual(payload["remaining"], 0)
            self.assertEqual(payload["jobs"][0]["status"], "skipped")
            self.assertIsNone(payload["jobs"][0]["outputs"])

    def test_batch_rejects_source_outside_the_reviewed_input_directory(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            outside = root / "outside.png"
            outside.write_bytes(b"local input")

            with self.assertRaisesRegex(ValueError, "outside inputDirectoryURL"):
                self.adapter._new_batch_state(
                    {
                        "inputDirectoryURL": input_directory.as_uri(),
                        "sourceURLs": [outside.as_uri()],
                        "confirmedLabels": ["product"],
                        "outputDirectory": (root / "output").as_uri(),
                    }
                )

    def test_resume_reprocesses_a_completed_job_when_real_outputs_were_removed(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")
            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            job = state["jobs"][0]
            job["status"] = "complete"
            job["layerCount"] = 1
            job["outputs"] = {
                "outputDirectory": (output_directory / "jobs" / job["id"]).as_uri(),
                "svgURL": None,
                "tiffURLs": [],
            }
            self.adapter._write_batch_state(output_directory, state)

            loaded, _ = self.adapter._load_batch_state({"outputDirectory": output_directory.as_uri()})

            self.assertEqual(loaded["jobs"][0]["status"], "pending")
            self.assertEqual(loaded["jobs"][0]["layerCount"], 0)
            self.assertIsNone(loaded["jobs"][0]["outputs"])

    def test_resume_keeps_failed_jobs_visible_without_rerunning_them(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")
            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            state["jobs"][0]["status"] = "failed"
            state["jobs"][0]["message"] = "A real local pipeline failure"
            self.adapter._write_batch_state(output_directory, state)

            emitted: list[dict[str, object]] = []
            original_emit = None

            def capture_emit(
                request_id: str,
                kind: str,
                message: str,
                *,
                fraction_completed: float | None = None,
                **payload: object,
            ) -> None:
                emitted.append(
                    {
                        "id": request_id,
                        "kind": kind,
                        "message": message,
                        "fractionCompleted": fraction_completed,
                        **payload,
                    }
                )

            original_emit = _replace_adapter_function("_emit", capture_emit)
            try:
                self.adapter._batch_resume(
                    "3C7739BE-35E3-4CE5-B88A-9E79E42D4155",
                    {"outputDirectory": output_directory.as_uri()},
                    threading.Event(),
                )
            finally:
                _restore_adapter_function("_emit", original_emit)

            terminal = emitted[-1]
            self.assertEqual(terminal["kind"], "completed")
            self.assertEqual(terminal["batch_status"]["failed"], 1)
            self.assertEqual(terminal["batch_status"]["jobs"][0]["status"], "failed")

    def test_retry_changes_only_explicit_failed_jobs_back_to_pending(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            input_directory = root / "input"
            input_directory.mkdir()
            source = input_directory / "product.png"
            source.write_bytes(b"local input")
            state, output_directory = self.adapter._new_batch_state(
                {
                    "inputDirectoryURL": input_directory.as_uri(),
                    "sourceURLs": [source.as_uri()],
                    "confirmedLabels": ["product"],
                    "outputDirectory": (root / "output").as_uri(),
                }
            )
            job = state["jobs"][0]
            job["status"] = "failed"
            job["message"] = "A real local pipeline failure"
            self.adapter._write_batch_state(output_directory, state)

            received_states: list[dict[str, object]] = []
            original_emit = None
            original_emit = _replace_adapter_function("_emit", lambda *args, **kwargs: None)
            original_run_batch = _replace_adapter_function(
                "_run_batch",
                lambda _request_id, received_state, _directory, _cancel: received_states.append(received_state),
            )
            try:
                self.adapter._batch_retry(
                    "45A7624E-CA01-4355-8F2A-929B441592B2",
                    {"outputDirectory": output_directory.as_uri(), "jobIDs": [job["id"]]},
                    threading.Event(),
                )
            finally:
                _restore_adapter_function("_emit", original_emit)
                _restore_adapter_function("_run_batch", original_run_batch)

            self.assertEqual(len(received_states), 1)
            retried_job = received_states[0]["jobs"][0]
            self.assertEqual(retried_job["status"], "pending")
            self.assertEqual(retried_job["message"], "Retry requested by the user")

if __name__ == "__main__":
    unittest.main()
