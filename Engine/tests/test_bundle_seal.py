"""Running the helper must leave the folder it was started from unchanged.

Installed, that folder is inside the signed app. Python's bytecode cache added
files to it at the first launch, and the app's signature no longer verified.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

_ENGINE_DIRECTORY = Path(__file__).resolve().parents[1]


class BundleSealTests(unittest.TestCase):
    def test_a_run_adds_no_files_beside_the_helper(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            engine = Path(directory) / "Engine"
            shutil.copytree(
                _ENGINE_DIRECTORY, engine, ignore=shutil.ignore_patterns("__pycache__", "tests")
            )
            environment = {
                name: value
                for name, value in os.environ.items()
                if name not in {"PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX"}
            }
            request = {"version": "1", "id": "a", "method": "unsupported", "params": {}}
            completed = subprocess.run(
                [sys.executable, str(engine / "skiagrafia_engine.py")],
                input=json.dumps(request) + "\n",
                capture_output=True,
                text=True,
                env=environment,
                timeout=30,
                check=True,
            )
            self.assertIn("Unsupported method", completed.stdout)
            self.assertFalse((engine / "adapter" / "__pycache__").exists())


if __name__ == "__main__":
    unittest.main()
