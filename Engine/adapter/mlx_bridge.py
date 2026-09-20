"""Strict MLX SAM 3 worker bridge. It has no SAM 2.1 fallback by design."""
from __future__ import annotations

from PIL import Image
from pathlib import Path
from typing import TYPE_CHECKING, Any, Protocol, TextIO

# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without importing it at module load.
if TYPE_CHECKING:
    from models.grounded_sam import DetectionResult


def _spatially_ordered(detections: list["DetectionResult"]) -> list["DetectionResult"]:
    """Order detections the way the local core orders its own MLX results.

    Layer identifiers are assigned in detection order, so this is what decides
    which instance becomes ``object-001``. ``models.mlx_sam3.MLXSAM3`` sorts by
    the same key and says why: spatial order keeps instance naming stable
    across runs. Returning the worker's order instead would make one image
    produce differently numbered exports depending on which front end ran it.
    """
    return sorted(detections, key=lambda detection: (detection.bbox[0], detection.bbox[1]))


class _CacheOwner(Protocol):
    """The one thing this bridge needs from the segmenter it displaced.

    The SAM 2.1 pipeline component is still built and still holds model state;
    the bridge releases it alongside its own worker rather than leaving it
    resident.
    """

    def clear_cache(self) -> None: ...
import json
import math
import numpy as np
import subprocess
import threading
import uuid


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
        cache_owner: _CacheOwner,
        confidence: float,
        core_directory: Path,
        localization_confidence: float,
    ) -> None:
        self._python_executable = python_executable
        self._source_directory = source_directory
        self._working_directory = working_directory
        self._cache_owner = cache_owner
        self._confidence = confidence
        self._core_directory = core_directory
        self._localization_confidence = localization_confidence
        self._worker: subprocess.Popen[str] | None = None
        self._diagnostics_handle: TextIO | None = None
        self._lock = threading.RLock()
        self.warnings: list[str] = []

    def _ensure_worker(self) -> subprocess.Popen[str]:
        if self._worker is not None and self._worker.poll() is None:
            return self._worker

        # The worker stays beside the engine entry point, not inside this
        # package, so it is addressed from the Engine directory.
        worker_script = Path(__file__).resolve().parents[1] / "mlx_sam3_worker.py"
        if not worker_script.is_file():
            raise RuntimeError("The local MLX SAM 3 worker script is missing.")
        if not self._source_directory.is_dir():
            raise RuntimeError("The local MLX SAM 3 source directory is missing.")
        if not self._core_directory.is_dir():
            raise RuntimeError("The local Skiagrafia core directory is missing.")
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
                "--core-directory",
                str(self._core_directory),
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
        require_presence: bool = False,
    ) -> list["DetectionResult"]:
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
                "localizationConfidence": self._localization_confidence,
                "requirePresence": require_presence,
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

            detections: list["DetectionResult"] = []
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
                # Built out rather than comprehended, so the four the
                # length check above guarantees are the four in the type.
                bbox = (
                    int(raw_bbox[0]),
                    int(raw_bbox[1]),
                    int(raw_bbox[2]),
                    int(raw_bbox[3]),
                )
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
            return _spatially_ordered(detections)
        finally:
            image_path.unlink(missing_ok=True)

    def detect_instances(
        self,
        image: np.ndarray,
        label: str,
        box_threshold: float = 0.35,
        text_threshold: float = 0.25,
        allow_fallback: bool = True,
    ) -> list["DetectionResult"]:
        # The thresholds belong to GroundingDINO; MLX SAM 3 has its own
        # confidence. There is no fallback here by design, so the flag is
        # accepted and ignored rather than quietly enabling one.
        del box_threshold, text_threshold, allow_fallback
        with self._lock:
            return self._detect(image, label)

    def detect_part_instances(
        self,
        image: np.ndarray,
        label: str,
        box_threshold: float = 0.35,
        text_threshold: float = 0.25,
    ) -> list["DetectionResult"]:
        # Parts are the model's own suggestions, so SAM 3's presence veto stays
        # in force for them; models.sam3_scoring says why a confirmed label
        # does not get it.
        del box_threshold, text_threshold
        with self._lock:
            return self._detect(image, label, require_presence=True)

    def detect_box(
        self,
        image: np.ndarray,
        label: str,
        box_threshold: float = 0.35,
        text_threshold: float = 0.25,
    ) -> "DetectionResult | None":
        detections = self.detect_instances(image, label, box_threshold, text_threshold)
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

        masked = [(detection, detection.mask) for detection in detections if detection.mask is not None]
        if not masked:
            raise RuntimeError("MLX SAM 3 returned a manual-box detection without a mask.")

        def prompt_iou(entry: tuple["DetectionResult", np.ndarray]) -> float:
            _, mask = entry
            mask_area = int(np.count_nonzero(mask))
            intersection = int(np.count_nonzero(mask[y0:y1, x0:x1]))
            union = mask_area + prompt_area - intersection
            return intersection / union if union else 0.0

        # The geometric API can return several proposals. The drawn box is the
        # user's authoritative spatial intent, so select an actual returned
        # mask by its overlap before considering the model confidence.
        _, mask = max(
            masked,
            key=lambda entry: (prompt_iou(entry), entry[0].confidence),
        )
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
