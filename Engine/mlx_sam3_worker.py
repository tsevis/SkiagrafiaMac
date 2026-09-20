#!/usr/bin/env python3
"""Local JSON-Lines MLX SAM 3 detector for the Python 3.13 core bridge.

This worker intentionally has no network transport and no fallback model. It
loads only the locally configured MLX SAM 3 source and returns actual binary
mask files to its parent process.

It does import one module from the local core: ``models.sam3_grounding``, which
decides which of SAM 3's grounding queries become detections. That rule is not
duplicated here on purpose. The core's own MLX route answers a different
contract and is kept at arm's length (see ``adapter/mlx_bridge.py``), but a
scoring rule that drifted between the two front ends would make one image
produce different masks depending on which application ran it.
"""
from __future__ import annotations

import argparse
import contextlib
import json
import math
import sys
from pathlib import Path
from typing import Any


class Worker:
    def __init__(self, source_directory: Path, core_directory: Path) -> None:
        self.source_directory = source_directory.resolve()
        self.core_directory = core_directory.resolve()
        self.checkpoint = self.source_directory / "sam3-mod-weights" / "model.safetensors"
        self.processor: Any | None = None
        self.mx: Any | None = None
        self.np: Any | None = None
        self.image_type: Any | None = None

    def _load(self) -> None:
        if self.processor is not None:
            return
        if not self.source_directory.is_dir():
            raise RuntimeError("The local MLX SAM 3 source directory is missing.")
        if not self.checkpoint.is_file():
            raise RuntimeError("The local MLX SAM 3 checkpoint is missing.")
        if not self.core_directory.is_dir():
            raise RuntimeError("The local Skiagrafia core directory is missing.")
        if str(self.source_directory) not in sys.path:
            sys.path.insert(0, str(self.source_directory))
        if str(self.core_directory) not in sys.path:
            sys.path.insert(0, str(self.core_directory))

        import mlx.core as mx
        import numpy as np
        from PIL import Image
        from sam3 import build_sam3_image_model
        from sam3.model.sam3_image_processor import Sam3Processor

        model = build_sam3_image_model(checkpoint_path=str(self.checkpoint))
        mx.eval(model.parameters())
        self.processor = Sam3Processor(model, confidence_threshold=0.5)
        self.mx = mx
        self.np = np
        self.image_type = Image

    @staticmethod
    def _safe_child(root: Path, candidate: Path) -> Path:
        canonical_root = root.resolve(strict=True)
        canonical_candidate = candidate.resolve(strict=False)
        try:
            canonical_candidate.relative_to(canonical_root)
        except ValueError as exc:
            raise RuntimeError("MLX worker output path escapes its local directory.") from exc
        return canonical_candidate

    @staticmethod
    def _manual_box(request: dict[str, Any]) -> list[float] | None:
        """Validate a native MLX geometric prompt without inventing a box."""
        raw = request.get("manualBox")
        if raw is None:
            return None
        if not isinstance(raw, list) or len(raw) != 4:
            raise RuntimeError("MLX SAM 3 manualBox must be four normalized numbers.")
        values: list[float] = []
        for value in raw:
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                raise RuntimeError("MLX SAM 3 manualBox must be four normalized numbers.")
            number = float(value)
            if not math.isfinite(number):
                raise RuntimeError("MLX SAM 3 manualBox must be four normalized numbers.")
            values.append(number)
        center_x, center_y, width, height = values
        if (
            width <= 0
            or height <= 0
            or center_x - width / 2 < 0
            or center_y - height / 2 < 0
            or center_x + width / 2 > 1
            or center_y + height / 2 > 1
        ):
            raise RuntimeError("MLX SAM 3 manualBox must stay within the source image.")
        return values

    def _text_masks(
        self, request: dict[str, Any], state: Any, label: str, width: int, height: int
    ) -> tuple[Any, Any, Any]:
        """Score a text prompt with the local core's shared SAM 3 rule."""
        from models.sam3_grounding import build_policy, ground_text_prompt

        policy = build_policy(
            confidence=float(request.get("confidence", 0.5)),
            localization_confidence=float(request.get("localizationConfidence", 0.65)),
            require_presence=bool(request.get("requirePresence", False)),
        )
        grounded = ground_text_prompt(self.processor, state, label, width, height, policy)
        if grounded.rescued:
            print(
                f"MLX SAM 3 presence score {grounded.presence:.4f} rejected "
                f"{label!r}; kept the best localisation instead",
                file=sys.stderr,
                flush=True,
            )
        return grounded.masks, grounded.boxes, grounded.scores

    def _box_masks(
        self, state: Any, manual_box: list[float], height: int, width: int
    ) -> tuple[Any, Any, Any]:
        """Score a geometric prompt, which carries no recognition question."""
        assert self.mx is not None and self.np is not None and self.processor is not None
        np = self.np
        prompted = self.processor.add_geometric_prompt(box=manual_box, label=True, state=state)
        self.mx.eval(prompted)
        masks = np.asarray(prompted["masks"])
        masks = (masks.reshape(-1, height, width) > 0).astype(np.uint8) * 255
        return masks, np.asarray(prompted["boxes"]), np.asarray(prompted["scores"])

    def detect(self, request: dict[str, Any]) -> list[dict[str, Any]]:
        self._load()
        assert self.processor is not None and self.mx is not None
        assert self.np is not None and self.image_type is not None
        np = self.np
        Image = self.image_type

        request_id = str(request["id"])
        manual_box = self._manual_box(request)
        label = str(request.get("label", "")).strip()
        if manual_box is None and not label:
            raise RuntimeError("MLX SAM 3 requires a confirmed label.")
        image_path = Path(str(request["imagePath"])).resolve(strict=True)
        output_directory = Path(str(request["outputDirectory"])).resolve()
        output_directory.mkdir(parents=True, exist_ok=True)
        output_directory = output_directory.resolve(strict=True)

        with Image.open(image_path) as image:
            rgb = np.asarray(image.convert("RGB"))
        height, width = rgb.shape[:2]

        confidence = float(request.get("confidence", 0.5))
        self.processor.confidence_threshold = confidence
        state = self.processor.set_image(Image.fromarray(rgb))
        self.mx.eval(state)
        self.processor.reset_all_prompts(state)
        if manual_box is None:
            masks, boxes, scores = self._text_masks(request, state, label, width, height)
        else:
            masks, boxes, scores = self._box_masks(state, manual_box, height, width)

        return self._records(
            masks, boxes, scores, request_id, output_directory, height, width
        )

    def _records(
        self,
        masks: Any,
        boxes: Any,
        scores: Any,
        request_id: str,
        output_directory: Path,
        height: int,
        width: int,
    ) -> list[dict[str, Any]]:
        """Write each accepted mask to its own file and describe it."""
        assert self.np is not None
        np = self.np
        detections: list[dict[str, Any]] = []
        for index, (mask, box, score) in enumerate(zip(masks, boxes, scores)):
            binary = np.asarray(mask, dtype=np.uint8).reshape(height, width)
            if not np.any(binary):
                continue
            if np.size(box) != 4 or not np.isfinite(box).all():
                continue
            x0, y0, x1, y1 = box
            bbox = [
                max(0, int(x0)),
                max(0, int(y0)),
                min(width, int(np.ceil(x1))),
                min(height, int(np.ceil(y1))),
            ]
            if bbox[2] <= bbox[0] or bbox[3] <= bbox[1]:
                continue
            mask_path = self._safe_child(output_directory, output_directory / f"mlx-mask-{request_id}-{index}.npy")
            np.save(mask_path, binary, allow_pickle=False)
            detections.append(
                {
                    "bbox": bbox,
                    "confidence": float(score),
                    "maskPath": str(mask_path),
                }
            )
        return detections


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-directory", required=True)
    parser.add_argument("--core-directory", required=True)
    arguments = parser.parse_args()
    worker = Worker(Path(arguments.source_directory), Path(arguments.core_directory))

    for line in sys.stdin:
        request: dict[str, Any] = {}
        try:
            request = json.loads(line)
            request_id = str(request["id"])
            # Model imports and inference may be chatty. Preserve stdout as a
            # protocol-only stream even when a third-party dependency prints.
            with contextlib.redirect_stdout(sys.stderr):
                detections = worker.detect(request)
            response = {"id": request_id, "ok": True, "detections": detections}
        except Exception as exc:
            response = {"id": str(request.get("id", "")), "ok": False, "error": str(exc)}
        print(json.dumps(response), file=sys.__stdout__, flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
