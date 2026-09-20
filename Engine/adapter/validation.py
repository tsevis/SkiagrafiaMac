"""Boundary validation for protocol paths, labels, and geometry."""
from __future__ import annotations

from PIL import Image
from PIL import ImageOps
from pathlib import Path
from typing import Any
from urllib.parse import unquote
from urllib.parse import urlparse
import math
import numpy as np
import shutil
import threading

from .protocol import OperationCancelled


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


def _is_within(path: Path, directory: Path) -> bool:
    try:
        path.resolve(strict=True).relative_to(directory.resolve(strict=True))
    except (OSError, ValueError):
        return False
    return True


_DOMAIN_GUIDE_FILENAME = "skiagrafia_guide.toml"


def _source_knowledge_pack(params: dict[str, Any], source_path: Path) -> Path | None:
    """Validate an optional Domain Guide offered for one local image.

    The batch path snapshots the guide found in a reviewed folder. A single
    image has no reviewed folder, so the only defensible boundary is the
    image's own directory together with the conventional filename.
    """
    raw_url = params.get("knowledgePackURL")
    if raw_url is None:
        return None
    if not isinstance(raw_url, str):
        raise ValueError("knowledgePackURL must be a local file URL")
    path = _path_from_file_url(raw_url, field="knowledgePackURL")
    if path.name != _DOMAIN_GUIDE_FILENAME:
        raise ValueError(f"knowledgePackURL must be the conventional {_DOMAIN_GUIDE_FILENAME}")
    if not path.is_file():
        raise ValueError("knowledgePackURL must be a readable local file")
    if path.parent.resolve() != source_path.parent.resolve():
        raise ValueError("knowledgePackURL must sit beside sourceURL")
    return path


# The core takes output_mode as an orchestrator argument but keeps no
# preference for it, so the choice has to travel with the request.
_OUTPUT_MODES = ("vector+bitmap", "vector", "bitmap")


def _output_mode(params: dict[str, Any]) -> str:
    """Validate the requested output mode, defaulting to both."""
    raw_mode = params.get("outputMode")
    if raw_mode is None:
        return _OUTPUT_MODES[0]
    if not isinstance(raw_mode, str) or raw_mode not in _OUTPUT_MODES:
        raise ValueError(f"outputMode must be one of {', '.join(_OUTPUT_MODES)}")
    return raw_mode


def _preset_id(params: dict[str, Any]) -> str | None:
    """Validate an optional bundled preset choice.

    A preset and a folder's Domain Guide both supply a vocabulary, so accepting
    both would leave which one wins to import order rather than to the person
    who chose them. The identifier itself is resolved by the core, which owns
    the list of presets it ships.
    """
    raw_id = params.get("presetID")
    if raw_id is None:
        return None
    if not isinstance(raw_id, str) or not raw_id.strip():
        raise ValueError("presetID must be a non-empty preset identifier")
    if params.get("knowledgePackURL") is not None:
        raise ValueError("Supply presetID or knowledgePackURL, not both")
    return raw_id.strip()
