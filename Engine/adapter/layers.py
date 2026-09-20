"""Mask previews and layer metadata shared by the single and batch paths."""
from __future__ import annotations

from PIL import Image
from pathlib import Path
from typing import TYPE_CHECKING, Any
# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without making the preflight -- which has to run when the core
# is absent -- depend on importing it.
if TYPE_CHECKING:
    from core.orchestrator import PipelineResult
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


def _layer_metadata(result: "PipelineResult", output_directory: Path) -> list[dict[str, Any]]:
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


def _process_outputs(result: "PipelineResult", output_directory: Path) -> dict[str, Any]:
    """Validated local output metadata for one finished single-image run.

    The all-objects composite already travels inside ``tiffURLs``; naming it
    separately lets the app tell the whole-subject sidecar apart from a
    per-layer export instead of inferring it from a filename.
    """
    svg_path = (
        _validated_output_path(result.svg_path, output_directory, description="SVG export")
        if result.svg_path
        else None
    )
    tiff_paths = [
        _validated_output_path(path, output_directory, description="TIFF export")
        for path in result.tiff_files
    ]
    composite = getattr(result, "all_objects_tiff_path", None)
    composite_path = (
        _validated_output_path(composite, output_directory, description="all-objects TIFF export")
        if composite
        else None
    )
    return {
        "outputDirectory": _file_url(output_directory),
        "svgURL": _file_url(svg_path) if svg_path else None,
        "tiffURLs": [_file_url(path) for path in tiff_paths],
        "allObjectsTIFFURL": _file_url(composite_path) if composite_path else None,
    }
