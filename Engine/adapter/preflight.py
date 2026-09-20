"""The read-only setupStatus preflight and its per-component checks."""
from __future__ import annotations

from pathlib import Path
from typing import Any
import os
import subprocess
import sys

from .environment import _configured_core_preferences, _configured_vlm_backend, _configured_models_directory, _effective_segmentation_backend, _legacy_root, _mlx_python_executable, _mlx_source_directory
from .preflight_vlm import _vlm_component
from .presets import _available_presets
from .protocol import _emit, _setup_component
from .validation import _file_url


def _core_python_component() -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Verify the local core's locked Python 3.13 adapter runtime."""
    version = ".".join(str(value) for value in sys.version_info[:3])
    executable = Path(sys.executable).resolve()
    if sys.version_info[:2] == (3, 13):
        return (
            _setup_component(
                "python-runtime",
                "Local Python core runtime",
                "ready",
                f"Python {version} at {executable}",
            ),
            [],
        )
    remediation = "Use the existing local Skiagrafia Python 3.13 environment; the adapter will not install or change it."
    issue = {
        "id": "core-python-version",
        "severity": "error",
        "message": f"The development adapter is running on Python {version}, but the local core is locked to Python 3.13.",
        "remediation": remediation,
    }
    return (
        _setup_component(
            "python-runtime",
            "Local Python core runtime",
            "error",
            f"Python {version} at {executable}",
            remediation,
        ),
        [issue],
    )


def _model_library_component(models_directory: Path) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Check the local files that the unchanged pipeline resolves at runtime.

    This deliberately uses a fixed read-only path inventory rather than
    importing the Python core's model manager: that manager creates a folder
    as part of initialization, which would violate setupStatus' no-mutation
    contract.
    """
    models_directory = models_directory.expanduser()
    if not models_directory.is_dir():
        remediation = "Choose an existing local model library in Settings; setup does not download or create model files."
        issue = {
            "id": "model-library-missing",
            "severity": "error",
            "message": "The local model library folder is missing.",
            "remediation": remediation,
        }
        return (
            _setup_component(
                "model-library",
                "Model library",
                "error",
                f"Missing folder: {models_directory}",
                remediation,
            ),
            [issue],
        )

    required_files = {
        "Grounded-SAM-2 source": models_directory / "Grounded-SAM-2",
        "GroundingDINO checkpoint": models_directory / "Grounded-SAM-2" / "gdino_checkpoints" / "groundingdino_swint_ogc.pth",
        "SAM 2.1 checkpoint": models_directory / "Grounded-SAM-2" / "checkpoints" / "sam2.1_hiera_large.pt",
        "VitMatte config": models_directory / "vitmatte-base-composition-1k" / "config.json",
        "VitMatte preprocessor": models_directory / "vitmatte-base-composition-1k" / "preprocessor_config.json",
    }
    vitmatte_weights = [
        models_directory / "vitmatte-base-composition-1k" / "model.safetensors",
        models_directory / "vitmatte-base-composition-1k" / "pytorch_model.bin",
    ]
    missing = [name for name, path in required_files.items() if not path.exists()]
    if not any(path.is_file() for path in vitmatte_weights):
        missing.append("VitMatte weights")

    if missing:
        remediation = "Install the listed assets into this existing local model library, then run Check Local Engine again."
        issue = {
            "id": "model-library-assets-missing",
            "severity": "error",
            "message": "The local model library is missing required SAM 2.1 pipeline assets: " + ", ".join(missing) + ".",
            "remediation": remediation,
        }
        return (
            _setup_component(
                "model-library",
                "Model library",
                "error",
                f"{models_directory.resolve()} — missing: {', '.join(missing)}",
                remediation,
            ),
            [issue],
        )

    return (
        _setup_component(
            "model-library",
            "Model library",
            "ready",
            f"SAM 2.1 and VitMatte assets found in {models_directory.resolve()}",
        ),
        [],
    )


def _mlx_bridge_issues(models_directory: Path | None = None) -> list[dict[str, Any]]:
    """Read-only check for the core runtime and local MLX SAM 3 assets."""
    issues: list[dict[str, Any]] = []
    python_executable = _mlx_python_executable()
    source_directory = _mlx_source_directory(models_directory)
    checkpoint = source_directory / "sam3-mod-weights" / "model.safetensors"
    if python_executable is None:
        issues.append(
            {
                "id": "mlx-python-missing",
                "severity": "error",
                "message": "A local Python 3.13 executable for MLX SAM 3 was not found.",
                "remediation": "Restore the existing local Skiagrafia Python 3.13 environment, or provide a verified local override in Settings.",
            }
        )
    if not source_directory.is_dir():
        issues.append(
            {
                "id": "mlx-source-missing",
                "severity": "error",
                "message": "The local MLX SAM 3 source directory was not found.",
                "remediation": "Provide SKIAGRAFIA_MLX_SAM3_SOURCE or place the local source under the configured model library.",
            }
        )
    elif not checkpoint.is_file():
        issues.append(
            {
                "id": "mlx-checkpoint-missing",
                "severity": "error",
                "message": "The local MLX SAM 3 checkpoint is missing.",
                "remediation": "Place the existing local sam3-mod-weights/model.safetensors in the MLX source directory.",
            }
        )
    if python_executable and source_directory.is_dir() and checkpoint.is_file():
        environment = os.environ.copy()
        environment["PYTHONPATH"] = str(source_directory) + os.pathsep + environment.get("PYTHONPATH", "")
        try:
            check = subprocess.run(
                [
                    python_executable,
                    "-c",
                    "import numpy; from PIL import Image; import mlx; import sam3; print('ready')",
                ],
                cwd=source_directory,
                env=environment,
                capture_output=True,
                text=True,
                timeout=12,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired) as exc:
            issues.append(
                {
                    "id": "mlx-runtime-unavailable",
                    "severity": "error",
                    "message": "The local Python 3.13 MLX runtime could not be started.",
                    "remediation": f"Verify the local MLX runtime: {exc}",
                }
            )
        else:
            if check.returncode != 0:
                detail = (check.stderr or check.stdout).strip().splitlines()[-1:]
                issues.append(
                    {
                        "id": "mlx-runtime-import",
                        "severity": "error",
                        "message": "The local Python 3.13 runtime cannot import MLX SAM 3.",
                        "remediation": detail[0] if detail else "Install the required packages into the local Python 3.13 environment.",
                    }
                )
    return issues


def _mlx_component(models_directory: Path, *, required: bool) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    if not required:
        return (
            _setup_component(
                "mlx-sam3",
                "MLX SAM 3 requirements",
                "notRequired",
                "Not required while the effective backend is SAM 2.1 or Automatic.",
            ),
            [],
        )

    issues = _mlx_bridge_issues(models_directory)
    python_executable = _mlx_python_executable() or "not found"
    source_directory = _mlx_source_directory(models_directory)
    checkpoint = source_directory / "sam3-mod-weights" / "model.safetensors"
    if issues:
        remediation = "Resolve the MLX Python 3.13 runtime, local MLX SAM 3 source, and checkpoint shown below. No SAM 2.1 fallback will be used."
        return (
            _setup_component(
                "mlx-sam3",
                "MLX SAM 3 requirements",
                "error",
                f"Python: {python_executable}; source: {source_directory}; checkpoint: {checkpoint}",
                remediation,
            ),
            issues,
        )
    return (
        _setup_component(
            "mlx-sam3",
            "MLX SAM 3 requirements",
            "ready",
            f"Python 3.13 runtime: {python_executable}; local source and checkpoint: {source_directory}",
        ),
        [],
    )


def _setup_status(request_id: str) -> None:
    legacy_root = _legacy_root()
    issues: list[dict[str, Any]] = []
    components: list[dict[str, Any]] = [
        _setup_component(
            "helper",
            "Development helper",
            "ready",
            "Bundled development JSON-Lines adapter is running."
            if os.environ.get("SKIAGRAFIA_BUNDLED_DEVELOPMENT_HELPER") == "1"
            else "Local JSON-Lines development adapter is running.",
        )
    ]
    python_component, python_issues = _core_python_component()
    components.append(python_component)
    issues.extend(python_issues)
    python_version = ".".join(str(value) for value in sys.version_info[:3])
    configured_preferences = _configured_core_preferences()
    models_directory = _configured_models_directory()
    configured_backend = str(configured_preferences.get("segmentation_backend", "auto"))
    override = os.environ.get("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "").strip()
    requested_backend = override or configured_backend
    effective_backend = _effective_segmentation_backend(requested_backend, models_directory)

    if requested_backend not in {"sam2", "mlx-sam3", "auto"}:
        issues.append(
            {
                "id": "unknown-segmentation-backend",
                "severity": "error",
                "message": f"Unsupported segmentation backend: {requested_backend}.",
                "remediation": "Choose Automatic, SAM 2.1, or MLX SAM 3 in the local development settings.",
            }
        )
    if override and override != configured_backend:
        issues.append(
            {
                "id": "backend-override-active",
                "severity": "info",
                "message": f"Using explicit local backend override: {override}.",
                "remediation": None,
            }
        )

    if not legacy_root.is_dir():
        remediation = "Set SKIAGRAFIA_LEGACY_SOURCE to the existing local checkout directory."
        issues.append(
            {
                "id": "legacy-source-missing",
                "severity": "error",
                "message": "The local legacy Skiagrafia checkout was not found.",
                "remediation": remediation,
            }
        )
        components.append(
            _setup_component(
                "legacy-source",
                "Local Python core",
                "error",
                f"Missing checkout: {legacy_root}",
                remediation,
            )
        )
    else:
        components.append(
            _setup_component(
                "legacy-source",
                "Local Python core",
                "ready",
                str(legacy_root.resolve()),
            )
        )

    # Report on the backend this run will actually use, not the one the
    # Tkinter application has saved, or the preflight would vouch for a
    # route the native choice has replaced.
    vlm_component, vlm_issues = _vlm_component(
        dict(configured_preferences, vlm_backend=_configured_vlm_backend())
    )
    components.append(vlm_component)
    issues.extend(vlm_issues)
    model_component, model_issues = _model_library_component(models_directory)
    components.append(model_component)
    issues.extend(model_issues)
    mlx_component, mlx_issues = _mlx_component(
        models_directory,
        required=effective_backend == "mlx-sam3",
    )
    components.append(mlx_component)
    issues.extend(mlx_issues)

    status = {
        "isReady": not any(issue["severity"] == "error" for issue in issues),
        "legacySourceURL": _file_url(legacy_root) if legacy_root.is_dir() else None,
        "presets": _available_presets(),
        "presets": _available_presets(),
        "pythonVersion": python_version,
        "configuredSegmentationBackend": configured_backend,
        "effectiveSegmentationBackend": effective_backend,
        "issues": issues,
        "components": components,
    }
    _emit(
        request_id,
        "completed",
        "Local engine is ready" if status["isReady"] else "Local engine needs attention",
        fraction_completed=1.0,
        setup_status=status,
    )
