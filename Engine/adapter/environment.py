"""Read-only resolution of the local checkout, preferences, and backend."""
from __future__ import annotations

from pathlib import Path
from typing import Any
import json
import os
import shutil
import sys


# Anchored on the Engine directory rather than counted from this file, so
# moving this module cannot silently change which checkout is found.
_ENGINE_DIRECTORY = Path(__file__).resolve().parents[1]
_APP_ROOT = _ENGINE_DIRECTORY.parent


def _legacy_root() -> Path:
    configured = os.environ.get("SKIAGRAFIA_LEGACY_SOURCE")
    if configured:
        return Path(configured).expanduser().resolve()
    # The local core checkout sits beside this app's own directory.
    return _APP_ROOT.parent / "skiagrafia"


def _configured_segmentation_backend() -> str:
    """Read the local core preference without importing or mutating its core."""
    return str(_configured_core_preferences().get("segmentation_backend", "auto"))


def _configured_core_preferences() -> dict[str, Any]:
    """Read only the core's JSON preference file; malformed data is ignored."""
    preferences_path = Path.home() / ".config" / "skiagrafia" / "preferences.json"
    try:
        saved = json.loads(preferences_path.read_text())
    except (OSError, json.JSONDecodeError):
        return {}
    return saved if isinstance(saved, dict) else {}


def _configured_models_directory() -> Path:
    """Match the legacy default model location without importing its core."""
    native_override = os.environ.get("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY", "").strip()
    if native_override:
        return Path(native_override).expanduser()
    saved = _configured_core_preferences()
    configured = str(saved.get("models_directory", "")).strip()
    if configured:
        return Path(configured).expanduser()
    # Mirrors utils.preferences._SHARED_MODELS_DIR in the core, which is that
    # project's single source of truth for the default model library. It is
    # duplicated rather than imported because this resolution runs during the
    # read-only preflight, which must work when the core cannot be imported at
    # all -- that is the condition the preflight exists to report.
    shared = Path.home() / "ai" / "claudecode" / "mozaix" / "models"
    if shared.is_dir():
        return shared
    return Path.home() / "Library" / "Application Support" / "skiagrafia" / "models"


# The semantic routes the core's factory knows how to build.
_VLM_BACKENDS = ("ollama", "llamacpp", "local")


def _native_vlm_backend_override() -> str | None:
    """The native semantic backend choice, if one was made for this launch."""
    configured = os.environ.get("SKIAGRAFIA_ENGINE_VLM_BACKEND", "").strip()
    if not configured:
        return None
    if configured not in _VLM_BACKENDS:
        raise ValueError(
            f"SKIAGRAFIA_ENGINE_VLM_BACKEND must be one of {', '.join(_VLM_BACKENDS)}"
        )
    return configured


def _configured_vlm_backend() -> str:
    """The semantic backend this run will actually use."""
    override = _native_vlm_backend_override()
    if override is not None:
        return override
    return str(_configured_core_preferences().get("vlm_backend", "ollama"))


def _apply_native_preference_overrides(prefs: dict[str, Any]) -> dict[str, Any]:
    """Apply native-only settings without touching the sibling preferences file.

    Both overrides are in-memory for this run only. The app deliberately never
    edits ``~/.config/skiagrafia/preferences.json``, which belongs to the
    Tkinter application.
    """
    overridden = dict(prefs)
    changed = False

    native_models_directory = os.environ.get("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY", "").strip()
    if native_models_directory:
        models_directory = Path(native_models_directory).expanduser()
        if not models_directory.is_dir():
            raise RuntimeError("The configured local model library does not exist or is not a folder.")
        overridden["models_directory"] = str(models_directory.resolve())
        changed = True
    elif not str(prefs.get("models_directory", "")).strip():
        # The core's own default no longer matches the folder the preflight
        # checks, so a run must load the library the preflight reported on.
        reported = _configured_models_directory()
        if reported.is_dir():
            overridden["models_directory"] = str(reported.resolve())
            changed = True

    vlm_backend = _native_vlm_backend_override()
    if vlm_backend is not None:
        overridden["vlm_backend"] = vlm_backend
        changed = True

    return overridden if changed else prefs


def _mlx_source_directory(models_directory: Path | None = None) -> Path:
    configured = os.environ.get("SKIAGRAFIA_MLX_SAM3_SOURCE", "").strip()
    if configured:
        return Path(configured).expanduser()
    return (models_directory or _configured_models_directory()) / "mlx_sam3"


def _mlx_python_executable() -> str | None:
    configured = os.environ.get("SKIAGRAFIA_MLX_PYTHON", "").strip()
    if configured:
        candidate = Path(configured).expanduser()
        # Keep a virtual-environment symlink intact. Resolving
        # `.venv/bin/python` to its base interpreter loses the environment's
        # site-packages when the worker is launched.
        return str(candidate.absolute()) if candidate.is_file() else None
    if sys.version_info[:2] == (3, 13) and Path(sys.executable).is_file():
        return sys.executable
    return shutil.which("python3.13")


def _effective_segmentation_backend(configured: str, models_directory: Path) -> str:
    """Resolve the local core's non-mutating automatic backend policy."""
    if configured != "auto":
        return configured
    checkpoint = _mlx_source_directory(models_directory) / "sam3-mod-weights" / "model.safetensors"
    return "mlx-sam3" if checkpoint.is_file() else "sam2"
