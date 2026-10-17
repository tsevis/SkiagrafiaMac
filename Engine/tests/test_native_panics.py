"""A panic in a native extension must still end the request.

pyo3 raises a Rust panic as `PanicException`, which derives from
BaseException, not Exception. VTracer panicked this way on a 37.5 MP mask;
the worker thread died, no terminal event was written, and the app waited on
a request that could never finish.
"""
from __future__ import annotations

import importlib.util
import sys
import threading
import unittest
from pathlib import Path


def _adapter_module():
    adapter_path = Path(__file__).resolve().parents[1] / "skiagrafia_engine.py"
    spec = importlib.util.spec_from_file_location("skiagrafia_engine", adapter_path)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class PanicException(BaseException):
    """Stands in for pyo3_runtime.PanicException, which matches by name."""


class NativePanicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.adapter = _adapter_module()

    def test_a_native_panic_ends_the_request_as_failed(self) -> None:
        emitted: list[tuple[str, str]] = []

        def panicking_process(*_args: object) -> None:
            raise PanicException("range end index out of range for slice")

        original_emit = self.adapter._emit
        original_process = self.adapter._process
        original_stderr = sys.stderr
        self.adapter._emit = lambda _id, kind, message, **_kw: emitted.append((kind, message))
        self.adapter._process = panicking_process
        sys.stderr = open("/dev/null", "w")
        try:
            self.adapter._run_operation(
                {"id": "5B1C9E0A-7D2F-4E3A-9C6B-1A2B3C4D5E6F", "method": "process", "params": {}},
                threading.Event(),
            )
        finally:
            sys.stderr.close()
            sys.stderr = original_stderr
            self.adapter._emit = original_emit
            self.adapter._process = original_process

        self.assertEqual(emitted[-1][0], "failed")
        self.assertIn("range end index", emitted[-1][1])

    def test_an_interpreter_exit_is_not_reported_as_a_failure(self) -> None:
        self.assertFalse(self.adapter.is_operation_failure(SystemExit(0)))
        self.assertTrue(self.adapter.is_operation_failure(PanicException("x")))
        self.assertTrue(self.adapter.is_operation_failure(ValueError("x")))


if __name__ == "__main__":
    unittest.main()
