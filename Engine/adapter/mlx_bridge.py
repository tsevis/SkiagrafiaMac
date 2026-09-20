"""Strict MLX SAM 3 worker bridge. It has no SAM 2.1 fallback by design."""
from __future__ import annotations

from PIL import Image
from pathlib import Path
from typing import Any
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

        # The worker stays beside the engine entry point, not inside this
        # package, so it is addressed from the Engine directory.
        worker_script = Path(__file__).resolve().parents[1] / "mlx_sam3_worker.py"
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
