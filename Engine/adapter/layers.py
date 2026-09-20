"""Mask previews and layer metadata shared by the single and batch paths."""
from __future__ import annotations

from PIL import Image
from pathlib import Path
from typing import Any
import numpy as np

from .validation import _file_url, _normalised_bbox, _validated_output_path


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
