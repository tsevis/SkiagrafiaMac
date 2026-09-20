#!/usr/bin/env python3
"""Development-only JSON Lines adapter for the local Skiagrafia core.

The adapter has no network listener. It receives one scan or process request
over stdin and emits versioned JSON events over stdout. A second ``cancel``
request on the same stdin cooperatively stops the active operation at the next
safe pipeline boundary.
"""
from __future__ import annotations

import contextlib
import hashlib
import ipaddress
import json
import math
import os
import select
import shutil
import subprocess
import tempfile
import sys
import threading
import time
import traceback
import uuid
from pathlib import Path
from typing import Any
from urllib.parse import unquote, urlparse

import numpy as np
from PIL import Image, ImageOps

PROTOCOL_VERSION = "1"
_EMIT_LOCK = threading.Lock()


class OperationCancelled(RuntimeError):
    """Marks a cooperative cancellation without fabricating a failed result."""


class MLXSAM3SubprocessBridge:
    """Use the local core Python 3.13 runtime for strict MLX SAM 3 masks.

    The main pipeline receives ordinary ``DetectionResult`` objects containing
    actual MLX SAM 3 masks. Text labels and manually drawn boxes use the same
    worker: a manual box becomes a native MLX SAM 3 geometric prompt. This
    bridge deliberately has no SAM 2.1 fallback.
    """

    def __init__(
        self,
        *,
        python_executable: str,
        source_directory: Path,
        working_directory: Path,
        cache_owner: Any,
        confidence: float,
    ) -> None:
        self._python_executable = python_executable
        self._source_directory = source_directory
        self._working_directory = working_directory
        self._cache_owner = cache_owner
        self._confidence = confidence
        self._worker: subprocess.Popen[str] | None = None
        self._diagnostics_handle: Any | None = None
        self._lock = threading.RLock()
        self.warnings: list[str] = []

    def _ensure_worker(self) -> subprocess.Popen[str]:
        if self._worker is not None and self._worker.poll() is None:
            return self._worker

        worker_script = Path(__file__).with_name("mlx_sam3_worker.py")
        if not worker_script.is_file():
            raise RuntimeError("The local MLX SAM 3 worker script is missing.")
        if not self._source_directory.is_dir():
            raise RuntimeError("The local MLX SAM 3 source directory is missing.")
        if not Path(self._python_executable).is_file():
            raise RuntimeError("The configured MLX Python 3.13 executable is missing.")

        self._working_directory.mkdir(parents=True, exist_ok=True)
        diagnostics_path = self._working_directory / "mlx-worker-diagnostics.log"
        self._diagnostics_handle = diagnostics_path.open("a", encoding="utf-8")
        self._worker = subprocess.Popen(
            [
                self._python_executable,
                str(worker_script),
                "--source-directory",
                str(self._source_directory),
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self._diagnostics_handle,
            text=True,
            encoding="utf-8",
            bufsize=1,
            cwd=self._working_directory,
        )
        return self._worker

    def _diagnostic_tail(self) -> str:
        path = self._working_directory / "mlx-worker-diagnostics.log"
        try:
            return path.read_text(errors="replace")[-1_500:].strip()
        except OSError:
            return ""

    @staticmethod
    def _normalized_manual_box(
        image: np.ndarray,
        bbox: tuple[int, int, int, int],
    ) -> tuple[list[float], tuple[int, int, int, int]]:
        """Validate a source-pixel box and convert it to MLX's unit space."""
        if image.ndim != 3 or image.shape[2] != 3:
            raise RuntimeError("MLX SAM 3 received an image with invalid dimensions.")
        height, width = image.shape[:2]
        if width <= 0 or height <= 0:
            raise RuntimeError("MLX SAM 3 received an image with invalid dimensions.")
        if len(bbox) != 4:
            raise RuntimeError("MLX SAM 3 received an invalid manual box.")
        values: list[float] = []
        for value in bbox:
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                raise RuntimeError("MLX SAM 3 received an invalid manual box.")
            number = float(value)
            if not math.isfinite(number):
                raise RuntimeError("MLX SAM 3 received an invalid manual box.")
            values.append(number)
        x0, y0, x1, y1 = values
        if x0 < 0 or y0 < 0 or x1 > width or y1 > height or x1 <= x0 or y1 <= y0:
            raise RuntimeError("MLX SAM 3 received a manual box outside the source image.")
        pixel_box = (int(x0), int(y0), int(x1), int(y1))
        return (
            [
                ((x0 + x1) / 2) / width,
                ((y0 + y1) / 2) / height,
                (x1 - x0) / width,
                (y1 - y0) / height,
            ],
            pixel_box,
        )

    def _detect(
        self,
        image: np.ndarray,
        label: str,
        *,
        manual_box: list[float] | None = None,
    ) -> list[Any]:
        from models.grounded_sam import DetectionResult

        if image.ndim != 3 or image.shape[2] != 3:
            raise RuntimeError("MLX SAM 3 received an image with invalid dimensions.")

        request_id = uuid.uuid4().hex
        image_path = self._working_directory / f"mlx-input-{request_id}.png"
        try:
            # The worker owns an isolated per-run directory. Ensure it exists
            # before staging the first PNG, rather than assuming a previous
            # text detection already launched the subprocess.
            worker = self._ensure_worker()
            Image.fromarray(np.asarray(image, dtype=np.uint8), mode="RGB").save(image_path, format="PNG")
            if worker.stdin is None or worker.stdout is None:
                raise RuntimeError("The local MLX SAM 3 worker has no protocol pipes.")
            request = {
                "id": request_id,
                "imagePath": str(image_path),
                "label": label,
                "confidence": self._confidence,
                "outputDirectory": str(self._working_directory),
            }
            if manual_box is not None:
                request["manualBox"] = manual_box
            worker.stdin.write(json.dumps(request) + "\n")
            worker.stdin.flush()
            line = worker.stdout.readline()
            if not line:
                diagnostics = self._diagnostic_tail()
                detail = f" {diagnostics}" if diagnostics else ""
                raise RuntimeError(f"The local MLX SAM 3 worker stopped without a result.{detail}")
            response = json.loads(line)
            if response.get("id") != request_id:
                raise RuntimeError("The local MLX SAM 3 worker returned a mismatched response.")
            if not response.get("ok"):
                raise RuntimeError(str(response.get("error") or "MLX SAM 3 inference failed."))

            detections: list[Any] = []
            canonical_root = self._working_directory.resolve(strict=True)
            for raw in response.get("detections", []):
                mask_path = Path(str(raw["maskPath"])).resolve(strict=True)
                try:
                    mask_path.relative_to(canonical_root)
                except ValueError as exc:
                    raise RuntimeError("MLX SAM 3 returned a mask outside its local worker directory.") from exc
                try:
                    mask = np.load(mask_path, allow_pickle=False)
                finally:
                    mask_path.unlink(missing_ok=True)
                if mask.shape != image.shape[:2]:
                    raise RuntimeError("MLX SAM 3 returned a mask with invalid dimensions.")
                binary_mask = (np.asarray(mask, dtype=np.uint8) > 0).astype(np.uint8) * 255
                if not np.any(binary_mask):
                    raise RuntimeError("MLX SAM 3 returned an empty mask.")
                raw_bbox = raw.get("bbox")
                if not isinstance(raw_bbox, list) or len(raw_bbox) != 4:
                    raise RuntimeError("MLX SAM 3 returned an invalid bounding box.")
                if any(
                    isinstance(value, bool)
                    or not isinstance(value, (int, float))
                    or not math.isfinite(float(value))
                    for value in raw_bbox
                ):
                    raise RuntimeError("MLX SAM 3 returned an invalid bounding box.")
                bbox = tuple(int(value) for value in raw_bbox)
                height, width = image.shape[:2]
                if bbox[0] < 0 or bbox[1] < 0 or bbox[2] > width or bbox[3] > height or bbox[2] <= bbox[0] or bbox[3] <= bbox[1]:
                    raise RuntimeError("MLX SAM 3 returned an invalid bounding box.")
                raw_confidence = raw.get("confidence")
                if (
                    isinstance(raw_confidence, bool)
                    or not isinstance(raw_confidence, (int, float))
                    or not math.isfinite(float(raw_confidence))
                ):
                    raise RuntimeError("MLX SAM 3 returned an invalid confidence value.")
                detections.append(
                    DetectionResult(
                        label=label,
                        bbox=bbox,
                        confidence=float(raw_confidence),
                        mask=binary_mask,
                        source="mlx-sam3",
                    )
                )
            return detections
        finally:
            image_path.unlink(missing_ok=True)

    def detect_instances(self, image: np.ndarray, label: str, *_: Any) -> list[Any]:
        with self._lock:
            return self._detect(image, label)

    def detect_part_instances(self, image: np.ndarray, label: str, *_: Any) -> list[Any]:
        with self._lock:
            return self._detect(image, label)

    def detect_box(self, image: np.ndarray, label: str, *_: Any) -> Any | None:
        detections = self.detect_instances(image, label)
        return max(detections, key=lambda item: item.confidence) if detections else None

    def segment(self, image: np.ndarray, bbox: tuple[int, int, int, int], label: str = "", prefer_full_box: bool = False) -> np.ndarray:
        del prefer_full_box  # MLX SAM 3 uses the explicit geometric prompt itself.
        manual_box, pixel_box = self._normalized_manual_box(image, bbox)
        with self._lock:
            detections = self._detect(image, label, manual_box=manual_box)
        if not detections:
            raise RuntimeError("MLX SAM 3 did not produce a mask for the manual box.")
        x0, y0, x1, y1 = pixel_box
        prompt_area = (x1 - x0) * (y1 - y0)

        def prompt_iou(detection: Any) -> float:
            mask_area = int(np.count_nonzero(detection.mask))
            intersection = int(np.count_nonzero(detection.mask[y0:y1, x0:x1]))
            union = mask_area + prompt_area - intersection
            return intersection / union if union else 0.0

        # The geometric API can return several proposals. The drawn box is the
        # user's authoritative spatial intent, so select an actual returned
        # mask by its overlap before considering the model confidence.
        mask = max(
            detections,
            key=lambda detection: (prompt_iou(detection), detection.confidence),
        ).mask
        if not np.any(mask[y0:y1, x0:x1]):
            raise RuntimeError("MLX SAM 3 returned a manual-box mask outside the prompted region.")
        return mask

    def clear_cache(self) -> None:
        with self._lock:
            if self._worker is not None:
                self._worker.terminate()
                try:
                    self._worker.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self._worker.kill()
                self._worker = None
            if self._diagnostics_handle is not None:
                self._diagnostics_handle.close()
                self._diagnostics_handle = None
            self._cache_owner.clear_cache()


def _legacy_root() -> Path:
    configured = os.environ.get("SKIAGRAFIA_LEGACY_SOURCE")
    if configured:
        return Path(configured).expanduser().resolve()
    return Path(__file__).resolve().parents[2] / "skiagrafia"


def _emit(
    request_id: str,
    kind: str,
    message: str,
    *,
    fraction_completed: float | None = None,
    candidates: list[dict[str, Any]] | None = None,
    layers: list[dict[str, Any]] | None = None,
    outputs: dict[str, Any] | None = None,
    setup_status: dict[str, Any] | None = None,
    batch_status: dict[str, Any] | None = None,
) -> None:
    event: dict[str, Any] = {
        "version": PROTOCOL_VERSION,
        "id": request_id,
        "kind": kind,
        "message": message,
        "fractionCompleted": fraction_completed,
        "candidates": candidates or [],
        "layers": layers or [],
    }
    if outputs is not None:
        event["outputs"] = outputs
    if setup_status is not None:
        event["setupStatus"] = setup_status
    if batch_status is not None:
        event["batchStatus"] = batch_status
    with _EMIT_LOCK:
        # Third-party ML dependencies are allowed to log to `sys.stdout`.
        # Protocol output must remain on the original process stdout even
        # while their chatter is redirected to stderr below.
        print(json.dumps(event), file=sys.__stdout__, flush=True)


def _path_from_file_url(value: str, *, field: str) -> Path:
    parsed = urlparse(value)
    if parsed.scheme != "file" or parsed.netloc not in {"", "localhost"}:
        raise ValueError(f"{field} must be a local file URL")
    return Path(unquote(parsed.path)).resolve()


def _load_rgb_image(path: Path) -> np.ndarray:
    if not path.is_file():
        raise FileNotFoundError(f"Source image does not exist: {path}")
    with Image.open(path) as image:
        return np.asarray(ImageOps.exif_transpose(image).convert("RGB"))


def _confirmed_labels(params: dict[str, Any]) -> list[str]:
    raw = params.get("confirmedLabels", [])
    if not isinstance(raw, list):
        raise ValueError("confirmedLabels must be an array of strings")
    labels = [str(label).strip() for label in raw]
    return list(dict.fromkeys(label for label in labels if label))


def _selection_request(params: dict[str, Any]) -> str:
    """Validate bounded human semantic intent without treating it as approval.

    The local VLM may use this wording to rank or constrain review
    suggestions, but confirmed labels, manual boxes, and per-image Triage
    remain the only authoritative native decisions.
    """
    raw = params.get("selectionRequest", "")
    if raw is None:
        return ""
    if not isinstance(raw, str):
        raise ValueError("selectionRequest must be a string")
    request = raw.strip()
    if len(request) > 2_000:
        raise ValueError("selectionRequest must be at most 2000 characters")
    if "\x00" in request or any(
        ord(character) < 32 and character not in {"\n", "\r", "\t"}
        for character in request
    ):
        raise ValueError("selectionRequest contains unsupported control characters")
    return request


def _manual_detections(
    params: dict[str, Any],
    confirmed_labels: list[str],
    *,
    image_width: int,
    image_height: int,
) -> list[dict[str, Any]]:
    """Validate viewport-independent manual boxes and convert them to pixels.

    The native client sends normalized coordinates because its image may be
    fitted, zoomed, or panned.  The legacy orchestrator deliberately receives
    its established pixel ``bbox`` contract only after all input validation.
    """
    raw = params.get("manualDetections", [])
    if not isinstance(raw, list):
        raise ValueError("manualDetections must be an array")
    if image_width <= 0 or image_height <= 0:
        raise ValueError("Source image has invalid dimensions for manual detections")

    permitted_labels = {label.casefold() for label in confirmed_labels}
    detections: list[dict[str, Any]] = []
    for index, entry in enumerate(raw, start=1):
        if not isinstance(entry, dict):
            raise ValueError(f"manualDetections[{index}] must be an object")
        label = str(entry.get("label", "")).strip()
        if not label:
            raise ValueError(f"manualDetections[{index}] is missing a label")
        if label.casefold() not in permitted_labels:
            raise ValueError(
                f"Manual box label '{label}' must also be a confirmed label."
            )
        bounding_box = entry.get("boundingBox")
        if not isinstance(bounding_box, dict):
            raise ValueError(f"manualDetections[{index}] is missing boundingBox")

        coordinates: list[float] = []
        for field in ("x", "y", "width", "height"):
            value = bounding_box.get(field)
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                raise ValueError(f"manualDetections[{index}].boundingBox.{field} must be a number")
            number = float(value)
            if not math.isfinite(number):
                raise ValueError(f"manualDetections[{index}].boundingBox.{field} must be finite")
            coordinates.append(number)
        x, y, width, height = coordinates
        if x < 0 or y < 0 or width <= 0 or height <= 0 or x + width > 1 or y + height > 1:
            raise ValueError(f"manualDetections[{index}] must stay within the source image")

        x0 = math.floor(x * image_width)
        y0 = math.floor(y * image_height)
        x1 = math.ceil((x + width) * image_width)
        y1 = math.ceil((y + height) * image_height)
        if x1 <= x0 or y1 <= y0:
            raise ValueError(f"manualDetections[{index}] is too small to form a source-pixel box")
        detections.append({"label": label, "bbox": [x0, y0, x1, y1]})
    return detections


def _check_cancelled(cancel_event: threading.Event) -> None:
    if cancel_event.is_set():
        raise OperationCancelled("Local operation cancelled")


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
    shared = Path.home() / "ai" / "claudecode" / "mozaix" / "models"
    if shared.is_dir():
        return shared
    return Path.home() / "Library" / "Application Support" / "skiagrafia" / "models"


def _apply_native_preference_overrides(prefs: dict[str, Any]) -> dict[str, Any]:
    """Apply native-only settings without touching the sibling preferences file."""
    native_models_directory = os.environ.get("SKIAGRAFIA_ENGINE_MODELS_DIRECTORY", "").strip()
    if not native_models_directory:
        return prefs
    models_directory = Path(native_models_directory).expanduser()
    if not models_directory.is_dir():
        raise RuntimeError("The configured local model library does not exist or is not a folder.")
    overridden = dict(prefs)
    overridden["models_directory"] = str(models_directory.resolve())
    return overridden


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


def _setup_component(
    component_id: str,
    title: str,
    state: str,
    detail: str,
    remediation: str | None = None,
) -> dict[str, Any]:
    return {
        "id": component_id,
        "title": title,
        "state": state,
        "detail": detail,
        "remediation": remediation,
    }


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


_LOCAL_VLM_FILES: dict[str, tuple[str, str, str]] = {
    "Qwen3-VL-8B-Instruct": (
        "Qwen--Qwen3-VL-8B-Instruct-GGUF",
        "Qwen3VL-8B-Instruct-Q4_K_M.gguf",
        "mmproj-Qwen3VL-8B-Instruct-Q8_0.gguf",
    ),
    "gemma-4-12B-it": (
        "ggml-org--gemma-4-12B-it-GGUF",
        "gemma-4-12B-it-Q4_K_M.gguf",
        "mmproj-gemma-4-12B-it-Q8_0.gguf",
    ),
}


def _local_vlm_pair(model: str, cache_directory: Path) -> tuple[Path, Path] | None:
    """Find the core's already-downloaded managed VLM pair without a launch."""
    specification = _LOCAL_VLM_FILES.get(model)
    if specification is None:
        return None
    repository, weights_name, projector_name = specification
    snapshots = cache_directory / f"models--{repository}" / "snapshots"
    try:
        candidates = sorted(snapshots.iterdir(), reverse=True)
    except OSError:
        return None
    for snapshot in candidates:
        weights, projector = snapshot / weights_name, snapshot / projector_name
        try:
            if all(path.is_file() and path.stat().st_size > 1_000_000 for path in (weights, projector)):
                return weights, projector
        except OSError:
            continue
    return None


def _local_llama_server() -> Path | None:
    binary = shutil.which("llama-server")
    if binary:
        return Path(binary)
    candidate = Path.home() / ".local" / "bin" / "llama-server"
    return candidate if candidate.is_file() else None


def _validate_loopback_vlm_endpoint(raw_endpoint: str) -> str:
    """Match the core's local-only VLM endpoint rules without connecting."""
    try:
        parsed = urlparse(raw_endpoint.strip())
        port = parsed.port
    except ValueError as exc:
        raise ValueError("The local VLM endpoint has an invalid port.") from exc
    if parsed.scheme not in {"http", "https"}:
        raise ValueError("The local VLM endpoint must use HTTP or HTTPS.")
    if not parsed.hostname or parsed.username or parsed.password:
        raise ValueError("The local VLM endpoint must not contain credentials.")
    if parsed.path not in {"", "/"} or parsed.query or parsed.fragment:
        raise ValueError("The local VLM endpoint must be a server root URL.")
    if port is not None and not 1 <= port <= 65_535:
        raise ValueError("The local VLM endpoint has an invalid port.")
    hostname = parsed.hostname.rstrip(".").lower()
    if hostname != "localhost":
        try:
            if not ipaddress.ip_address(hostname).is_loopback:
                raise ValueError("VLM services must use a loopback address.")
        except ValueError as exc:
            if str(exc) == "VLM services must use a loopback address.":
                raise
            raise ValueError("VLM services must use localhost or a loopback address.") from exc
    return parsed.geturl().rstrip("/")


def _vlm_component(
    preferences: dict[str, Any],
    *,
    cache_directory: Path | None = None,
    local_server_binary: Path | None = None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Describe the semantic VLM route without opening a socket or a model."""
    backend = str(preferences.get("vlm_backend", "ollama")).strip().lower()
    if backend == "local":
        primary = str(preferences.get("local_primary_model", "Qwen3-VL-8B-Instruct"))
        fallback = str(preferences.get("local_fallback_model", "gemma-4-12B-it"))
        cache = cache_directory or (Path.home() / ".cache" / "huggingface" / "hub")
        binary = local_server_binary if local_server_binary is not None else _local_llama_server()
        primary_pair = _local_vlm_pair(primary, cache)
        fallback_pair = _local_vlm_pair(fallback, cache)
        issues: list[dict[str, Any]] = []
        if binary is None:
            issues.append(
                {
                    "id": "vlm-local-server-missing",
                    "severity": "error",
                    "message": "The local managed VLM launcher (llama-server) was not found.",
                    "remediation": "Restore the existing local llama-server executable; setup does not install one.",
                }
            )
        if primary_pair is None:
            issues.append(
                {
                    "id": "vlm-local-primary-missing",
                    "severity": "error",
                    "message": f"The configured local primary VLM '{primary}' has no complete local weights/projector pair.",
                    "remediation": "Restore the existing local VLM files; setup does not download models.",
                }
            )
        if fallback != primary and fallback_pair is None:
            issues.append(
                {
                    "id": "vlm-local-fallback-missing",
                    "severity": "warning",
                    "message": f"The configured local fallback VLM '{fallback}' has no complete local weights/projector pair.",
                    "remediation": "Restore the existing local fallback files to retain semantic quality checks.",
                }
            )
        state = "error" if any(issue["severity"] == "error" for issue in issues) else "warning" if issues else "ready"
        detail = (
            f"Managed local llama.cpp; primary {primary}: {'ready' if primary_pair else 'missing'}; "
            f"fallback {fallback}: {'ready' if fallback_pair or fallback == primary else 'missing'}; "
            f"launcher: {binary or 'missing'}. No model process was started."
        )
        remediation = next((issue["remediation"] for issue in issues if issue["severity"] == "error"), None)
        return _setup_component("semantic-vlm", "Semantic VLM runtime", state, detail, remediation), issues

    endpoint_key = "ollama_url" if backend == "ollama" else "llamacpp_url"
    default_endpoint = "http://localhost:11434" if backend == "ollama" else "http://localhost:8080"
    if backend not in {"ollama", "llamacpp"}:
        remediation = "Choose local, Ollama, or llama.cpp in the local Python core preferences."
        return (
            _setup_component(
                "semantic-vlm",
                "Semantic VLM runtime",
                "error",
                f"Unsupported VLM backend: {backend or 'missing'}",
                remediation,
            ),
            [
                {
                    "id": "vlm-backend-unsupported",
                    "severity": "error",
                    "message": f"Unsupported local VLM backend: {backend or 'missing'}.",
                    "remediation": remediation,
                }
            ],
        )
    try:
        endpoint = _validate_loopback_vlm_endpoint(str(preferences.get(endpoint_key, default_endpoint)))
    except ValueError as exc:
        remediation = "Configure a loopback-only local VLM endpoint with no credentials or path."
        return (
            _setup_component("semantic-vlm", "Semantic VLM runtime", "error", str(exc), remediation),
            [
                {
                    "id": "vlm-endpoint-invalid",
                    "severity": "error",
                    "message": str(exc),
                    "remediation": remediation,
                }
            ],
        )
    return (
        _setup_component(
            "semantic-vlm",
            "Semantic VLM runtime",
            "warning",
            f"{backend} is configured at {endpoint}. Setup does not contact or start VLM services; Scan reports availability.",
        ),
        [
            {
                "id": "vlm-service-not-probed",
                "severity": "warning",
                "message": f"The configured local {backend} VLM service was not contacted during preflight.",
                "remediation": "Start the local service before Scan if it is not already running.",
            }
        ],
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

    vlm_component, vlm_issues = _vlm_component(configured_preferences)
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


def _scan(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    source_path = _path_from_file_url(str(params["sourceURL"]), field="sourceURL")
    image = _load_rgb_image(source_path)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    _check_cancelled(cancel_event)

    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError(
            "The local legacy Skiagrafia checkout was not found. "
            "Set SKIAGRAFIA_LEGACY_SOURCE to its directory."
        )

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_interrogation_settings
        from core.interrogation import GuidedInterrogator
        from utils.preferences import load_preferences

        _emit(request_id, "progress", "Preparing local semantic scan", fraction_completed=0.2)
        settings = build_interrogation_settings(
            _apply_native_preference_overrides(load_preferences()),
            overrides={"selection_request": selection_request},
        )
        interrogator = GuidedInterrogator(settings)
        result = interrogator.interrogate(
            image,
            confirmed_labels=confirmed_labels or None,
        )
    _check_cancelled(cancel_event)
    candidates = [
        {
            "id": candidate.canonical_label,
            "label": candidate.display_label,
            "confidence": candidate.confidence,
            "boundingBox": None,
        }
        for candidate in result.candidates
    ]
    _emit(
        request_id,
        "candidates",
        result.confidence_summary or "Local scan complete",
        fraction_completed=0.9,
        candidates=candidates,
    )
    _emit(
        request_id,
        "completed",
        "Local semantic scan complete",
        fraction_completed=1.0,
        candidates=candidates,
    )


def _output_directory(params: dict[str, Any]) -> Path:
    try:
        directory = _path_from_file_url(str(params["outputDirectory"]), field="outputDirectory")
    except KeyError as exc:
        raise ValueError("process requires outputDirectory") from exc
    if directory == Path(directory.anchor):
        raise ValueError("outputDirectory must not be the filesystem root")
    directory.mkdir(parents=True, exist_ok=True)
    if not directory.is_dir():
        raise RuntimeError(f"Output directory could not be created: {directory}")
    return directory


def _file_url(path: str | Path) -> str:
    return Path(path).resolve().as_uri()


def _stage_source_for_pipeline(source_path: Path, output_directory: Path) -> Path:
    """Copy the input into the private local run directory.

    The legacy pipeline mostly honours ``output_dir``, but development
    adapters must also protect against older dependencies that derive an
    auxiliary path from the source image or the working directory.  Staging
    gives the pipeline no route to write alongside a user-selected file or
    the sibling source checkout.
    """
    staging_directory = output_directory / ".engine-input"
    staging_directory.mkdir(parents=True, exist_ok=True)
    staged_source = staging_directory / source_path.name
    if staged_source.is_dir():
        raise RuntimeError("The local engine staging path is a directory.")
    try:
        shutil.copy2(source_path, staged_source)
    except OSError as exc:
        raise RuntimeError("The selected image could not be staged for local processing.") from exc
    return staged_source


def _validated_output_path(
    value: str | Path,
    output_directory: Path,
    *,
    description: str,
) -> Path:
    """Return a real artifact only when it is confined to this local run."""
    try:
        root = output_directory.resolve(strict=True)
        candidate = Path(value).resolve(strict=True)
        candidate.relative_to(root)
    except (OSError, ValueError) as exc:
        raise RuntimeError(
            f"Pipeline returned {description} outside this local export directory."
        ) from exc
    if not candidate.is_file():
        raise RuntimeError(f"Pipeline reported a missing {description}.")
    return candidate


def _normalised_bbox(bbox: tuple[int, int, int, int], width: int, height: int) -> dict[str, float]:
    if width <= 0 or height <= 0:
        raise RuntimeError("Pipeline returned an invalid image size.")
    x0, y0, x1, y1 = bbox
    x0 = min(max(x0, 0), width)
    y0 = min(max(y0, 0), height)
    x1 = min(max(x1, x0), width)
    y1 = min(max(y1, y0), height)
    return {
        "x": x0 / width,
        "y": y0 / height,
        "width": (x1 - x0) / width,
        "height": (y1 - y0) / height,
    }


def _write_mask_preview(mask: np.ndarray, destination: Path) -> Path:
    """Persist the actual 8-bit mask as a transparent, canvas-safe PNG."""
    if mask.ndim != 2:
        raise RuntimeError("Pipeline returned a mask with invalid dimensions.")
    alpha = np.asarray(mask, dtype=np.uint8)
    rgba = np.empty((*alpha.shape, 4), dtype=np.uint8)
    rgba[..., :3] = 255
    rgba[..., 3] = alpha
    Image.fromarray(rgba, mode="RGBA").save(destination, format="PNG")
    with Image.open(destination) as decoded:
        if decoded.mode != "RGBA" or decoded.size != (alpha.shape[1], alpha.shape[0]):
            raise RuntimeError("Mask preview failed integrity validation.")
    return destination


def _layer_metadata(result: Any, output_directory: Path) -> list[dict[str, Any]]:
    layers: list[dict[str, Any]] = []
    for layer in result.layers:
        if layer.mask is None:
            raise RuntimeError(f"Pipeline did not return a real mask for '{layer.label}'.")
        mask_path = _write_mask_preview(
            layer.mask,
            output_directory / f"{layer.layer_id}_mask.png",
        )
        alpha_path = (
            _validated_output_path(
                layer.alpha_path,
                output_directory,
                description=f"alpha output for '{layer.label}'",
            )
            if layer.alpha_path
            else None
        )
        layers.append(
            {
                "id": layer.layer_id,
                "label": layer.label,
                "role": layer.role,
                "parentID": layer.parent_id,
                "parentLabel": layer.parent_label,
                "confidence": layer.confidence,
                "source": layer.source,
                "boundingBox": _normalised_bbox(layer.bbox, result.width, result.height),
                "maskURL": _file_url(mask_path),
                "alphaURL": _file_url(alpha_path) if alpha_path is not None else None,
            }
        )
    return layers


def _process(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    source_path = _path_from_file_url(str(params["sourceURL"]), field="sourceURL")
    # Fail before loading heavyweight models when the source is invalid.
    source_image = _load_rgb_image(source_path)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    manual_detections = _manual_detections(
        params,
        confirmed_labels,
        image_width=int(source_image.shape[1]),
        image_height=int(source_image.shape[0]),
    )
    output_directory = _output_directory(params)
    staged_source = _stage_source_for_pipeline(source_path, output_directory)
    _check_cancelled(cancel_event)

    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError(
            "The local legacy Skiagrafia checkout was not found. "
            "Set SKIAGRAFIA_LEGACY_SOURCE to its directory."
        )

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_capabilities
        from core.orchestrator import PIPELINE_STEPS, Orchestrator
        from utils.preferences import get_models_dir, load_preferences

        prefs = _apply_native_preference_overrides(load_preferences())
        # The sibling core is locked to Python 3.13. SAM 2.1 remains an
        # explicit local override; MLX SAM 3 is routed through a strict local
        # worker without editing the core's preferences.
        backend_override = os.environ.get("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "").strip()
        if backend_override:
            if backend_override not in {"sam2", "mlx-sam3", "auto"}:
                raise ValueError("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND must be sam2, mlx-sam3, or auto")
            prefs["segmentation_backend"] = backend_override
        prompt_detail = (
            f" with {len(manual_detections)} manual box prompt"
            f"{'s' if len(manual_detections) != 1 else ''}"
            if manual_detections
            else ""
        )
        _emit(
            request_id,
            "progress",
            f"Preparing local segmentation pipeline{prompt_detail}",
            fraction_completed=0.08,
        )

        def report_progress(step: int, message: str) -> None:
            _check_cancelled(cancel_event)
            fraction = 0.12 + 0.80 * ((step + 1) / max(len(PIPELINE_STEPS), 1))
            _emit(request_id, "progress", message, fraction_completed=min(fraction, 0.92))

        selected_backend = _effective_segmentation_backend(
            str(prefs.get("segmentation_backend", "auto")),
            get_models_dir(prefs),
        )
        if selected_backend == "mlx-sam3":
            python_executable = _mlx_python_executable()
            source_directory = _mlx_source_directory(get_models_dir(prefs))
            if python_executable is None:
                raise RuntimeError(
                    "MLX SAM 3 needs the local Python 3.13 runtime. Check Local Engine for details."
                )
            if not source_directory.is_dir():
                raise RuntimeError("The local MLX SAM 3 source directory is missing. Check Local Engine for details.")
            # Keep auxiliary pipeline components unchanged, then replace both
            # detection and segmentation with the strict MLX bridge. MLX
            # detections supply their own masks and manual boxes become MLX
            # geometric prompts, never an implicit SAM 2.1 call.
            #
            # This deliberately does not use the core's own MLX route via
            # core.factory.build_detector(). That returns models.mlx_sam3
            # .MLXSAM3, which answers a different contract: it degrades to
            # GroundingDINO + SAM 2.1 whenever an MLX call fails, and its
            # segment() delegates to that fallback unconditionally, so a manual
            # box would never reach MLX at all. PROTOCOL.md promises the
            # opposite on both counts. The duplication here is the price of
            # that promise; see documents/Convergence-and-Hardening-Plan.md
            # section 4.2.
            prefs = dict(prefs, segmentation_backend="sam2")
            capabilities = build_capabilities(
                prefs,
                interrogation_overrides={"selection_request": selection_request},
            )
            bridge = MLXSAM3SubprocessBridge(
                python_executable=python_executable,
                source_directory=source_directory,
                working_directory=output_directory / ".mlx-sam3-worker",
                cache_owner=capabilities.segmenter,
                confidence=float(prefs.get("sam3_confidence", 0.2)),
            )
            capabilities.detector = bridge
            capabilities.segmenter = bridge
        else:
            capabilities = build_capabilities(
                prefs,
                interrogation_overrides={"selection_request": selection_request},
            )
        _check_cancelled(cancel_event)
        orchestrator = Orchestrator(
            capabilities=capabilities,
            output_dir=output_directory,
            output_mode="vector+bitmap",
            quality=str(prefs.get("quality_profile", "balanced")),
            bilateral_d=int(prefs.get("bilateral_filter_d", 9)),
            box_threshold=float(prefs.get("sam_box_threshold", 0.35)),
            text_threshold=float(prefs.get("sam_text_threshold", 0.25)),
            progress_callback=report_progress,
        )
        # Keep legacy CWD-derived writes inside the run folder as a second
        # containment layer.  All required model paths have already been
        # resolved before this point.
        with contextlib.chdir(output_directory):
            result = orchestrator.process(
                staged_source,
                confirmed_labels or None,
                manual_detections=manual_detections or None,
            )
    _check_cancelled(cancel_event)
    if result.error:
        raise RuntimeError(result.error)

    layers = _layer_metadata(result, output_directory)
    svg_path = (
        _validated_output_path(result.svg_path, output_directory, description="SVG export")
        if result.svg_path
        else None
    )
    tiff_paths = [
        _validated_output_path(path, output_directory, description="TIFF export")
        for path in result.tiff_files
    ]
    outputs = {
        "outputDirectory": _file_url(output_directory),
        "svgURL": _file_url(svg_path) if svg_path else None,
        "tiffURLs": [_file_url(path) for path in tiff_paths],
    }
    _emit(
        request_id,
        "layers",
        f"Created {len(layers)} real local layer{'s' if len(layers) != 1 else ''}",
        fraction_completed=0.96,
        layers=layers,
        outputs=outputs,
    )
    for warning in result.warnings:
        _emit(request_id, "warning", warning, fraction_completed=0.96)
    _emit(
        request_id,
        "completed",
        "Local processing complete" if layers else "Processing completed without usable masks",
        fraction_completed=1.0,
        layers=layers,
        outputs=outputs,
    )


_BATCH_IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".bmp", ".webp"}
_BATCH_STATE_FILENAME = "native-batch-state.json"
_DOMAIN_GUIDE_FILENAME = "skiagrafia_guide.toml"


def _is_within(path: Path, directory: Path) -> bool:
    try:
        path.resolve(strict=True).relative_to(directory.resolve(strict=True))
    except (OSError, ValueError):
        return False
    return True


def _batch_source_paths(params: dict[str, Any]) -> tuple[Path, list[Path]]:
    input_directory = _path_from_file_url(str(params["inputDirectoryURL"]), field="inputDirectoryURL")
    if not input_directory.is_dir() or input_directory == Path(input_directory.anchor):
        raise ValueError("inputDirectoryURL must be a non-root local directory")
    raw_sources = params.get("sourceURLs", [])
    if not isinstance(raw_sources, list) or not raw_sources:
        raise ValueError("sourceURLs must contain one or more reviewed local images")

    sources: list[Path] = []
    seen: set[Path] = set()
    for index, value in enumerate(raw_sources, start=1):
        source = _path_from_file_url(str(value), field=f"sourceURLs[{index}]")
        if not source.is_file() or source.suffix.lower() not in _BATCH_IMAGE_EXTENSIONS:
            raise ValueError(f"sourceURLs[{index}] is not a supported local image")
        if not _is_within(source, input_directory):
            raise ValueError(f"sourceURLs[{index}] is outside inputDirectoryURL")
        if source in seen:
            raise ValueError("sourceURLs must not contain duplicates")
        seen.add(source)
        sources.append(source)
    return input_directory, sources


def _batch_triage_decisions(
    params: dict[str, Any],
    sources: list[Path],
    confirmed_labels: list[str],
) -> tuple[dict[Path, list[str]], dict[Path, dict[str, str]]]:
    """Validate explicit, per-image human exclusions and instance policies.

    A triage decision can only refer to an already reviewed source and an
    already confirmed global label.  It is a curator instruction, never an ML
    suggestion, and is persisted next to the isolated native batch state.
    """
    raw_decisions = params.get("triageDecisions", [])
    if not isinstance(raw_decisions, list):
        raise ValueError("triageDecisions must be an array")

    reviewed_sources = set(sources)
    exclusions_by_source: dict[Path, list[str]] = {}
    selections_by_source: dict[Path, dict[str, str]] = {}
    for index, raw_decision in enumerate(raw_decisions, start=1):
        if not isinstance(raw_decision, dict):
            raise ValueError(f"triageDecisions[{index}] must be an object")
        source = _path_from_file_url(
            str(raw_decision.get("sourceURL", "")),
            field=f"triageDecisions[{index}].sourceURL",
        )
        if source not in reviewed_sources:
            raise ValueError(f"triageDecisions[{index}].sourceURL is not a reviewed batch source")
        if source in exclusions_by_source:
            raise ValueError("triageDecisions must not repeat a source image")

        raw_labels = raw_decision.get("excludedLabels", [])
        if not isinstance(raw_labels, list):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must be an array of strings")
        labels = [str(label).strip() for label in raw_labels]
        if any(not label for label in labels):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must not contain empty labels")
        if len(set(labels)) != len(labels):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must not contain duplicates")
        unknown = [label for label in labels if label not in confirmed_labels]
        if unknown:
            raise ValueError(
                f"triageDecisions[{index}].excludedLabels must be globally confirmed labels"
            )
        raw_policies = raw_decision.get("selectionPolicies", [])
        if not isinstance(raw_policies, list):
            raise ValueError(f"triageDecisions[{index}].selectionPolicies must be an array")
        selections: dict[str, str] = {}
        for policy_index, raw_policy in enumerate(raw_policies, start=1):
            if not isinstance(raw_policy, dict):
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies[{policy_index}] must be an object"
                )
            label = str(raw_policy.get("label", "")).strip()
            selection = str(raw_policy.get("selection", "")).strip()
            if not label or label not in confirmed_labels or label in labels:
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies must target an included globally confirmed label"
                )
            if selection not in {"all", "leftmost", "rightmost", "largest", "smallest"}:
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies has an unsupported instance selection"
                )
            if label in selections:
                raise ValueError(f"triageDecisions[{index}].selectionPolicies must not repeat a label")
            selections[label] = selection
        exclusions_by_source[source] = labels
        selections_by_source[source] = selections
    return exclusions_by_source, selections_by_source


def _stage_batch_knowledge_pack(
    params: dict[str, Any],
    input_directory: Path,
    output_directory: Path,
) -> str | None:
    """Copy an input-folder Domain Guide into immutable batch-local state."""
    raw_url = params.get("knowledgePackURL")
    if raw_url is None:
        return None
    if not isinstance(raw_url, str):
        raise ValueError("knowledgePackURL must be a local file URL")
    source = _path_from_file_url(raw_url, field="knowledgePackURL")
    if not source.is_file() or source.suffix.lower() != ".toml":
        raise ValueError("knowledgePackURL must be a readable local TOML file")
    # PROTOCOL.md names the conventional guide, and _batch_knowledge_pack_path
    # already requires that name on resume. Accepting any .toml here would let
    # an unrelated file be staged under the guide's name.
    if source.name != _DOMAIN_GUIDE_FILENAME:
        raise ValueError(f"knowledgePackURL must be the conventional {_DOMAIN_GUIDE_FILENAME}")
    if not _is_within(source, input_directory):
        raise ValueError("knowledgePackURL must be inside inputDirectoryURL")

    guide_directory = output_directory / ".engine-guide"
    guide_directory.mkdir(parents=True, exist_ok=True)
    staged = guide_directory / _DOMAIN_GUIDE_FILENAME
    try:
        shutil.copy2(source, staged)
    except OSError as exc:
        raise RuntimeError("Could not stage the local Domain Guide for this batch.") from exc
    return _file_url(staged)


def _batch_knowledge_pack_path(state: dict[str, Any], output_directory: Path) -> Path | None:
    """Resolve only a helper-staged guide; never use a mutable external path."""
    raw_url = state.get("knowledgePackURL")
    if raw_url is None:
        return None
    if not isinstance(raw_url, str):
        raise RuntimeError("The local batch has an invalid Domain Guide reference.")
    path = _path_from_file_url(raw_url, field="knowledgePackURL")
    guide_directory = output_directory / ".engine-guide"
    if (
        path.name != _DOMAIN_GUIDE_FILENAME
        or path.suffix.lower() != ".toml"
        or not path.is_file()
        or not _is_within(path, guide_directory)
    ):
        raise RuntimeError("The local batch Domain Guide is missing or outside its isolated workspace.")
    return path


def _batch_job_id(source_path: Path, index: int) -> str:
    digest = hashlib.sha256(str(source_path).encode("utf-8")).hexdigest()[:12]
    return f"image-{index:04d}-{digest}"


def _batch_state_path(output_directory: Path) -> Path:
    return output_directory / _BATCH_STATE_FILENAME


def _write_batch_state(output_directory: Path, state: dict[str, Any]) -> None:
    """Persist batch state durably.

    This mirrors ``utils.security.atomic_write_bytes`` in the local core
    deliberately rather than importing it: batch state is written before the
    core is imported, so persisting it must not require the sibling checkout to
    be importable, and the adapter's own tests stay free of that dependency.

    A plain write followed by ``os.replace`` is atomic but not durable. After a
    crash the replacement can be visible with its contents unwritten, and
    PROTOCOL.md calls this state durable. The temporary file is also removed on
    failure so a later resume cannot find a partial state beside the real one.
    """
    state_path = _batch_state_path(output_directory)
    payload = (json.dumps(state, indent=2, sort_keys=True) + "\n").encode("utf-8")
    descriptor, temporary_name = tempfile.mkstemp(
        dir=state_path.parent, prefix=f".{state_path.name}.", suffix=".tmp"
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, state_path)
    finally:
        temporary.unlink(missing_ok=True)


def _batch_outputs(result: Any, job_directory: Path) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    layers = _layer_metadata(result, job_directory)
    svg_path = (
        _validated_output_path(result.svg_path, job_directory, description="SVG export")
        if result.svg_path
        else None
    )
    tiff_paths = [
        _validated_output_path(path, job_directory, description="TIFF export")
        for path in result.tiff_files
    ]
    return layers, {
        "outputDirectory": _file_url(job_directory),
        "svgURL": _file_url(svg_path) if svg_path else None,
        "tiffURLs": [_file_url(path) for path in tiff_paths],
    }


def _batch_outputs_are_valid(outputs: Any, job_directory: Path) -> bool:
    """Reject stale or edited completion metadata before a resume is exposed."""
    if not isinstance(outputs, dict) or not job_directory.is_dir():
        return False
    try:
        recorded_directory = _path_from_file_url(
            str(outputs.get("outputDirectory", "")), field="outputs.outputDirectory"
        )
        if recorded_directory != job_directory.resolve():
            return False

        svg_url = outputs.get("svgURL")
        if svg_url is not None:
            svg_path = _path_from_file_url(str(svg_url), field="outputs.svgURL")
            if not svg_path.is_file() or not _is_within(svg_path, job_directory):
                return False

        tiff_urls = outputs.get("tiffURLs")
        if not isinstance(tiff_urls, list):
            return False
        for index, value in enumerate(tiff_urls, start=1):
            tiff_path = _path_from_file_url(str(value), field=f"outputs.tiffURLs[{index}]")
            if not tiff_path.is_file() or not _is_within(tiff_path, job_directory):
                return False
    except (OSError, ValueError):
        return False
    return True


def _batch_status_payload(state: dict[str, Any]) -> dict[str, Any]:
    jobs: list[dict[str, Any]] = []
    completed = 0
    failed = 0
    skipped = 0
    for job in state["jobs"]:
        status = str(job["status"])
        if status == "complete":
            completed += 1
        elif status == "failed":
            failed += 1
        elif status == "skipped":
            skipped += 1
        jobs.append(
            {
                "id": job["id"],
                "sourceURL": job["sourceURL"],
                "status": status,
                "message": job.get("message"),
                "layerCount": int(job.get("layerCount", 0)),
                "outputs": job.get("outputs"),
            }
        )
    total = len(jobs)
    return {
        "batchID": state["batchID"],
        "outputDirectory": state["outputDirectory"],
        "total": total,
        "completed": completed,
        "failed": failed,
        "remaining": total - completed - failed - skipped,
        "jobs": jobs,
    }


def _emit_batch_status(
    request_id: str,
    state: dict[str, Any],
    message: str,
    *,
    fraction_completed: float,
    kind: str = "progress",
) -> None:
    _emit(
        request_id,
        kind,
        message,
        fraction_completed=fraction_completed,
        batch_status=_batch_status_payload(state),
    )


def _new_batch_state(params: dict[str, Any]) -> tuple[dict[str, Any], Path]:
    input_directory, sources = _batch_source_paths(params)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    if not confirmed_labels:
        raise ValueError("Batch processing requires one or more human-confirmed labels")
    exclusions_by_source, selections_by_source = _batch_triage_decisions(
        params, sources, confirmed_labels
    )
    output_directory = _output_directory(params)
    if _is_within(output_directory, input_directory):
        raise ValueError("outputDirectory must not be inside inputDirectoryURL")
    if _batch_state_path(output_directory).exists():
        raise ValueError("This local batch directory already has state. Use batchResume instead.")

    staging_directory = output_directory / ".engine-input"
    staging_directory.mkdir(parents=True, exist_ok=True)
    knowledge_pack_url = _stage_batch_knowledge_pack(params, input_directory, output_directory)
    jobs: list[dict[str, Any]] = []
    for index, source in enumerate(sources, start=1):
        job_id = _batch_job_id(source, index)
        staged_source = staging_directory / f"{job_id}-{source.name}"
        try:
            shutil.copy2(source, staged_source)
        except OSError as exc:
            raise RuntimeError(f"Could not stage local batch image '{source.name}'.") from exc
        jobs.append(
            {
                "id": job_id,
                "sourceURL": _file_url(source),
                "stagedSourceURL": _file_url(staged_source),
                "status": "pending",
                "message": "Awaiting local processing",
                "layerCount": 0,
                "outputs": None,
                "excludedLabels": exclusions_by_source.get(source, []),
                "selectionPolicies": [
                    {"label": label, "selection": selection}
                    for label, selection in selections_by_source.get(source, {}).items()
                ],
            }
        )

    state = {
        "version": 1,
        "batchID": f"batch-{hashlib.sha256(str(output_directory).encode('utf-8')).hexdigest()[:12]}",
        "inputDirectoryURL": _file_url(input_directory),
        "outputDirectory": _file_url(output_directory),
        "confirmedLabels": confirmed_labels,
        "selectionRequest": selection_request,
        "knowledgePackURL": knowledge_pack_url,
        "jobs": jobs,
    }
    _write_batch_state(output_directory, state)
    return state, output_directory


def _load_batch_state(params: dict[str, Any]) -> tuple[dict[str, Any], Path]:
    output_directory = _output_directory(params)
    state_path = _batch_state_path(output_directory)
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError("The selected local batch has no readable native batch state.") from exc
    if state.get("version") != 1 or not isinstance(state.get("jobs"), list):
        raise RuntimeError("The selected local batch state is unsupported.")
    if state.get("outputDirectory") != _file_url(output_directory):
        raise RuntimeError("The selected batch state belongs to a different local output directory.")
    confirmed_labels = _confirmed_labels({"confirmedLabels": state.get("confirmedLabels", [])})
    if not confirmed_labels:
        raise RuntimeError("The selected batch has no confirmed labels to resume.")
    _selection_request({"selectionRequest": state.get("selectionRequest", "")})
    _batch_knowledge_pack_path(state, output_directory)

    staged_root = output_directory / ".engine-input"
    valid_statuses = {"pending", "running", "complete", "failed", "skipped"}
    for job in state["jobs"]:
        if not isinstance(job, dict):
            raise RuntimeError("The selected batch state contains an invalid job.")
        job_id = job.get("id")
        if not isinstance(job_id, str) or not job_id or Path(job_id).name != job_id:
            raise RuntimeError("The selected batch state contains an unsafe job identifier.")
        staged_source = _path_from_file_url(str(job.get("stagedSourceURL", "")), field="stagedSourceURL")
        if not staged_source.is_file() or not _is_within(staged_source, staged_root):
            raise RuntimeError("The selected batch is missing a staged local input and cannot be resumed safely.")
        status = job.get("status")
        if status not in valid_statuses:
            raise RuntimeError("The selected batch state contains an unsupported job status.")
        _batch_job_triage(job, confirmed_labels)
        job_directory = output_directory / "jobs" / job_id
        if status == "complete" and not _batch_outputs_are_valid(job.get("outputs"), job_directory):
            job["status"] = "pending"
            job["message"] = "Previous local outputs are unavailable; ready to process again"
            job["layerCount"] = 0
            job["outputs"] = None
        elif status == "running":
            job["status"] = "pending"
            job["message"] = "Interrupted before completion; ready to resume"
    _write_batch_state(output_directory, state)
    return state, output_directory


def _batch_capabilities(
    prefs: dict[str, Any],
    output_directory: Path,
    selection_request: str,
) -> Any:
    """Build one real local capability set, preserving explicit MLX semantics.

    The MLX route below goes through the adapter's strict bridge rather than
    the core's own build_detector(), for the reason recorded at the single-image
    construction site and in documents/Convergence-and-Hardening-Plan.md
    section 4.2: the core's MLXSAM3 falls back to SAM 2.1, which this protocol
    forbids.
    """
    from core.factory import build_capabilities
    from utils.preferences import get_models_dir

    selected_backend = _effective_segmentation_backend(
        str(prefs.get("segmentation_backend", "auto")),
        get_models_dir(prefs),
    )
    if selected_backend != "mlx-sam3":
        return build_capabilities(
            prefs,
            interrogation_overrides={"selection_request": selection_request},
        )

    python_executable = _mlx_python_executable()
    source_directory = _mlx_source_directory(get_models_dir(prefs))
    if python_executable is None or not source_directory.is_dir():
        raise RuntimeError("MLX SAM 3 batch processing needs a ready local Python 3.13 MLX runtime.")
    # MLX detections return real worker masks. Batch mode has no manual boxes,
    # so there is no route to an implicit SAM 2.1 fallback.
    sam2_preferences = dict(prefs, segmentation_backend="sam2")
    capabilities = build_capabilities(
        sam2_preferences,
        interrogation_overrides={"selection_request": selection_request},
    )
    bridge = MLXSAM3SubprocessBridge(
        python_executable=python_executable,
        source_directory=source_directory,
        working_directory=output_directory / ".mlx-sam3-worker",
        cache_owner=capabilities.segmenter,
        confidence=float(prefs.get("sam3_confidence", 0.2)),
    )
    capabilities.detector = bridge
    capabilities.segmenter = bridge
    return capabilities


def _batch_job_triage(
    job: dict[str, Any], confirmed_labels: list[str]
) -> tuple[list[str], dict[str, str]]:
    """Return one job's retained labels and actual-instance selection rules."""
    raw_exclusions = job.get("excludedLabels", [])
    if not isinstance(raw_exclusions, list):
        raise RuntimeError("Local batch job has invalid per-image triage labels.")
    exclusions = [str(label).strip() for label in raw_exclusions]
    if (
        any(not label for label in exclusions)
        or len(set(exclusions)) != len(exclusions)
        or any(label not in confirmed_labels for label in exclusions)
    ):
        raise RuntimeError("Local batch job has invalid per-image triage labels.")
    raw_policies = job.get("selectionPolicies", [])
    if not isinstance(raw_policies, list):
        raise RuntimeError("Local batch job has invalid instance selection policies.")
    excluded = set(exclusions)
    selections: dict[str, str] = {}
    for raw_policy in raw_policies:
        if not isinstance(raw_policy, dict):
            raise RuntimeError("Local batch job has invalid instance selection policies.")
        label = str(raw_policy.get("label", "")).strip()
        selection = str(raw_policy.get("selection", "")).strip()
        if (
            not label
            or label not in confirmed_labels
            or label in excluded
            or selection not in {"all", "leftmost", "rightmost", "largest", "smallest"}
            or label in selections
        ):
            raise RuntimeError("Local batch job has invalid instance selection policies.")
        selections[label] = selection
    return [label for label in confirmed_labels if label not in excluded], selections


def _batch_job_labels(job: dict[str, Any], confirmed_labels: list[str]) -> list[str]:
    """Compatibility helper for contracts that only need the retained labels."""
    return _batch_job_triage(job, confirmed_labels)[0]


def _run_batch(request_id: str, state: dict[str, Any], output_directory: Path, cancel_event: threading.Event) -> None:
    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError("The local legacy Skiagrafia checkout was not found. Set SKIAGRAFIA_LEGACY_SOURCE to its directory.")

    confirmed_labels = _confirmed_labels({"confirmedLabels": state["confirmedLabels"]})
    selection_request = _selection_request({"selectionRequest": state.get("selectionRequest", "")})
    total = len(state["jobs"])
    if total == 0:
        raise RuntimeError("The local batch contains no images.")

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_knowledge_pack
        from core.orchestrator import PIPELINE_STEPS, Orchestrator
        from utils.preferences import load_preferences

        preferences = _apply_native_preference_overrides(load_preferences())
        backend_override = os.environ.get("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "").strip()
        if backend_override:
            if backend_override not in {"sam2", "mlx-sam3", "auto"}:
                raise ValueError("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND must be sam2, mlx-sam3, or auto")
            preferences["segmentation_backend"] = backend_override
        capabilities = _batch_capabilities(
            preferences,
            output_directory,
            selection_request,
        )
        guide_path = _batch_knowledge_pack_path(state, output_directory)
        knowledge_pack = build_knowledge_pack(str(guide_path)) if guide_path else None

        try:
            for index, job in enumerate(state["jobs"], start=1):
                if job["status"] in {"complete", "failed", "skipped"}:
                    continue
                _check_cancelled(cancel_event)
                staged_source = _path_from_file_url(str(job["stagedSourceURL"]), field="stagedSourceURL")
                job_labels, job_selections = _batch_job_triage(job, confirmed_labels)
                if not job_labels:
                    job["status"] = "skipped"
                    job["message"] = "Skipped by per-image human triage: all confirmed labels were excluded"
                    job["layerCount"] = 0
                    job["outputs"] = None
                    _write_batch_state(output_directory, state)
                    _emit_batch_status(
                        request_id,
                        state,
                        job["message"],
                        fraction_completed=index / total,
                    )
                    continue
                job_directory = output_directory / "jobs" / job["id"]
                job_directory.mkdir(parents=True, exist_ok=True)
                job["status"] = "running"
                job["message"] = f"Processing {Path(job['sourceURL']).name}"
                job["layerCount"] = 0
                job["outputs"] = None
                _write_batch_state(output_directory, state)
                _emit_batch_status(
                    request_id,
                    state,
                    job["message"],
                    fraction_completed=(index - 1) / total,
                )

                def report_progress(step: int, message: str, *, job_index: int = index) -> None:
                    _check_cancelled(cancel_event)
                    completed_portion = (job_index - 1 + (step + 1) / max(len(PIPELINE_STEPS), 1)) / total
                    _emit_batch_status(
                        request_id,
                        state,
                        f"{Path(job['sourceURL']).name}: {message}",
                        fraction_completed=min(completed_portion, 0.99),
                    )

                orchestrator = Orchestrator(
                    capabilities=capabilities,
                    output_dir=job_directory,
                    output_mode="vector+bitmap",
                    quality=str(preferences.get("quality_profile", "balanced")),
                    bilateral_d=int(preferences.get("bilateral_filter_d", 9)),
                    box_threshold=float(preferences.get("sam_box_threshold", 0.35)),
                    text_threshold=float(preferences.get("sam_text_threshold", 0.25)),
                    progress_callback=report_progress,
                    knowledge_pack=knowledge_pack,
                )
                # The local Python core applies this policy only after it has
                # detected real instances for the confirmed label.
                orchestrator.set_confirmed_selections(job_selections)
                try:
                    with contextlib.chdir(job_directory):
                        result = orchestrator.process(staged_source, job_labels)
                    _check_cancelled(cancel_event)
                    if result.error:
                        job["status"] = "failed"
                        job["message"] = result.error
                    else:
                        layers, outputs = _batch_outputs(result, job_directory)
                        job["status"] = "complete"
                        job["message"] = (
                            f"Completed with {len(layers)} real layer{'s' if len(layers) != 1 else ''}"
                            if layers
                            else "Completed without usable masks"
                        )
                        job["layerCount"] = len(layers)
                        job["outputs"] = outputs
                except OperationCancelled:
                    raise
                except Exception as exc:
                    job["status"] = "failed"
                    job["message"] = str(exc)
                _write_batch_state(output_directory, state)
                _emit_batch_status(
                    request_id,
                    state,
                    job["message"],
                    fraction_completed=index / total,
                )
        except OperationCancelled:
            for job in state["jobs"]:
                if job["status"] == "running":
                    job["status"] = "pending"
                    job["message"] = "Paused before completion; ready to resume"
            _write_batch_state(output_directory, state)
            raise
        finally:
            detector = getattr(capabilities, "detector", None)
            segmenter = getattr(capabilities, "segmenter", None)
            detector_clear_cache = getattr(detector, "clear_cache", None)
            if callable(detector_clear_cache):
                detector_clear_cache()
            if segmenter is not detector:
                segmenter_clear_cache = getattr(segmenter, "clear_cache", None)
                if callable(segmenter_clear_cache):
                    segmenter_clear_cache()

    summary = _batch_status_payload(state)
    _emit(
        request_id,
        "completed",
        (
            f"Local batch complete: {summary['completed']} complete, "
            f"{summary['failed']} failed, {len([job for job in summary['jobs'] if job['status'] == 'skipped'])} skipped"
        ),
        fraction_completed=1.0,
        batch_status=summary,
    )


def _batch_start(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _new_batch_state(params)
    _emit_batch_status(request_id, state, "Staged local batch inputs", fraction_completed=0.0)
    _run_batch(request_id, state, output_directory, cancel_event)


def _batch_resume(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _load_batch_state(params)
    _emit_batch_status(request_id, state, "Resuming unfinished local batch images", fraction_completed=0.0)
    if _batch_status_payload(state)["remaining"] == 0:
        summary = _batch_status_payload(state)
        _emit(
            request_id,
            "completed",
            (
                f"Local batch already complete: {summary['completed']} complete, "
                f"{summary['failed']} failed, {len([job for job in summary['jobs'] if job['status'] == 'skipped'])} skipped"
            ),
            fraction_completed=1.0,
            batch_status=summary,
        )
        return
    _run_batch(request_id, state, output_directory, cancel_event)


def _batch_retry(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _load_batch_state(params)
    raw_job_ids = params.get("jobIDs", [])
    if not isinstance(raw_job_ids, list) or not raw_job_ids:
        raise ValueError("jobIDs must contain one or more failed local batch jobs")
    job_ids = [str(job_id) for job_id in raw_job_ids]
    if len(set(job_ids)) != len(job_ids):
        raise ValueError("jobIDs must not contain duplicates")

    jobs_by_id = {str(job["id"]): job for job in state["jobs"]}
    unavailable = [job_id for job_id in job_ids if job_id not in jobs_by_id or jobs_by_id[job_id]["status"] != "failed"]
    if unavailable:
        raise ValueError("Each retried batch job must currently be failed")

    for job_id in job_ids:
        job = jobs_by_id[job_id]
        job["status"] = "pending"
        job["message"] = "Retry requested by the user"
        job["layerCount"] = 0
        job["outputs"] = None
    _write_batch_state(output_directory, state)
    _emit_batch_status(
        request_id,
        state,
        f"Retrying {len(job_ids)} failed local image{'s' if len(job_ids) != 1 else ''}",
        fraction_completed=0.0,
    )
    _run_batch(request_id, state, output_directory, cancel_event)


def _run_operation(
    request: dict[str, Any],
    cancel_event: threading.Event,
) -> None:
    request_id = str(request["id"])
    try:
        method = request["method"]
        params = dict(request.get("params", {}))
        _emit(request_id, "started", f"Starting local {method}", fraction_completed=0.0)
        if method == "setupStatus":
            _setup_status(request_id)
        elif method == "scan":
            _scan(request_id, params, cancel_event)
        elif method == "process":
            _process(request_id, params, cancel_event)
        elif method == "batchStart":
            _batch_start(request_id, params, cancel_event)
        elif method == "batchResume":
            _batch_resume(request_id, params, cancel_event)
        elif method == "batchRetry":
            _batch_retry(request_id, params, cancel_event)
        else:
            raise ValueError(f"Unsupported method: {method}")
    except OperationCancelled:
        _emit(request_id, "cancelled", "Local operation cancelled")
    except Exception as exc:
        _emit(request_id, "failed", str(exc))
        traceback.print_exc(file=sys.stderr)


def _request_id_for_error(request: dict[str, Any] | None) -> str:
    if request and request.get("id"):
        return str(request["id"])
    return "00000000-0000-0000-0000-000000000000"


def _validate_initial_request(request: dict[str, Any]) -> None:
    if not request.get("id"):
        raise ValueError("Request is missing id")
    if request.get("version") != PROTOCOL_VERSION:
        raise ValueError(f"Unsupported protocol version: {request.get('version')}")
    if request.get("method") not in {"setupStatus", "scan", "process", "batchStart", "batchResume", "batchRetry"}:
        raise ValueError(f"Unsupported method: {request.get('method')}")


def _handle_cancel(command: dict[str, Any], active_id: str, cancel_event: threading.Event) -> None:
    command_id = _request_id_for_error(command)
    if command.get("version") != PROTOCOL_VERSION:
        _emit(command_id, "failed", f"Unsupported protocol version: {command.get('version')}")
        return
    target = str(dict(command.get("params", {})).get("requestID", ""))
    if target != active_id:
        _emit(command_id, "failed", "Cancellation request does not match the active operation.")
        return
    _emit(command_id, "started", "Cancelling local operation", fraction_completed=0.0)
    cancel_event.set()
    _emit(command_id, "completed", "Cancellation request accepted", fraction_completed=1.0)


def main() -> int:
    raw = sys.stdin.readline()
    if not raw:
        return 0

    request: dict[str, Any] | None = None
    try:
        request = json.loads(raw)
        _validate_initial_request(request)
    except Exception as exc:
        _emit(_request_id_for_error(request), "failed", str(exc))
        traceback.print_exc(file=sys.stderr)
        return 0

    cancel_event = threading.Event()
    worker = threading.Thread(target=_run_operation, args=(request, cancel_event), daemon=True)
    worker.start()

    # The app keeps stdin open until it receives a terminal operation event.
    # Polling with select lets this thread accept `cancel` without blocking the
    # worker or requiring a socket/server.
    while worker.is_alive():
        readable, _, _ = select.select([sys.stdin], [], [], 0.1)
        if not readable:
            continue
        command_raw = sys.stdin.readline()
        if not command_raw:
            time.sleep(0.05)
            continue
        try:
            command = json.loads(command_raw)
            if command.get("method") == "cancel":
                _handle_cancel(command, str(request["id"]), cancel_event)
            else:
                _emit(
                    _request_id_for_error(command),
                    "failed",
                    "The helper accepts one local operation at a time.",
                )
        except Exception as exc:
            _emit("00000000-0000-0000-0000-000000000000", "failed", str(exc))
            traceback.print_exc(file=sys.stderr)

    worker.join()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
