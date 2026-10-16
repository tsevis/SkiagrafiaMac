"""Per-run pipeline settings the app can choose instead of inheriting.

Every setting here already reaches the pipeline, but only through
``~/.config/skiagrafia/preferences.json``, which belongs to the Tkinter
application and which this app never edits. Sending them with the request lets
a person choose them natively while leaving that file alone.

An absent option means "use whatever the core's preferences say", so a request
that carries none behaves exactly as before.

The bounds are the core's own: the profile values are the ones its preferences
window offers, and the numeric ranges are the ones ``core.batch_template
.BatchTemplate`` documents for the same fields.
"""
from __future__ import annotations

from typing import Any

_QUALITY_PROFILES = ("fast", "balanced", "detailed")
_INTERROGATION_PROFILES = ("fast", "balanced", "deep")
_FALLBACK_MODES = ("adaptive_auto", "always_enrich", "moondream_only")
_CORNER_THRESHOLD_RANGE = (30, 90)
_SPECKLE_RANGE = (2, 20)
_LENGTH_THRESHOLD_RANGE = (2.0, 8.0)


def _choice(value: object, field: str, allowed: tuple[str, ...]) -> str:
    if not isinstance(value, str) or value not in allowed:
        raise ValueError(f"{field} must be one of {', '.join(allowed)}")
    return value


def _flag(value: object, field: str) -> bool:
    if not isinstance(value, bool):
        raise ValueError(f"{field} must be true or false")
    return value


def _bounded_int(value: object, field: str, bounds: tuple[int, int]) -> int:
    low, high = bounds
    # bool is an int subclass; a flag here is a mistake, not a number.
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise ValueError(f"{field} must be a whole number between {low} and {high}")
    return value


def _bounded_float(value: object, field: str, bounds: tuple[float, float]) -> float:
    low, high = bounds
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"{field} must be a number between {low} and {high}")
    number = float(value)
    if not low <= number <= high:
        raise ValueError(f"{field} must be a number between {low} and {high}")
    return number


def _processing_options(params: dict[str, Any]) -> dict[str, Any]:
    """Validate the optional per-run settings, keeping only what was supplied."""
    raw = params.get("processingOptions")
    if raw is None:
        return {}
    if not isinstance(raw, dict):
        raise ValueError("processingOptions must be an object")

    readers = {
        "qualityProfile": lambda v: _choice(v, "qualityProfile", _QUALITY_PROFILES),
        "interrogationProfile": lambda v: _choice(
            v, "interrogationProfile", _INTERROGATION_PROFILES
        ),
        "fallbackMode": lambda v: _choice(v, "fallbackMode", _FALLBACK_MODES),
        "enableTiledFallback": lambda v: _flag(v, "enableTiledFallback"),
        "preservePathDetail": lambda v: _flag(v, "preservePathDetail"),
        "discoverParts": lambda v: _flag(v, "discoverParts"),
        "solidMasks": lambda v: _flag(v, "solidMasks"),
        "verifyObjects": lambda v: _flag(v, "verifyObjects"),
        "refineEdges": lambda v: _flag(v, "refineEdges"),
        "cornerThreshold": lambda v: _bounded_int(
            v, "cornerThreshold", _CORNER_THRESHOLD_RANGE
        ),
        "speckle": lambda v: _bounded_int(v, "speckle", _SPECKLE_RANGE),
        "lengthThreshold": lambda v: _bounded_float(
            v, "lengthThreshold", _LENGTH_THRESHOLD_RANGE
        ),
        "boxThreshold": lambda v: _bounded_float(v, "boxThreshold", (0.01, 1.0)),
        "textThreshold": lambda v: _bounded_float(v, "textThreshold", (0.01, 1.0)),
    }

    unknown = sorted(set(raw) - set(readers))
    if unknown:
        raise ValueError(f"processingOptions has unknown settings: {', '.join(unknown)}")
    # A client that serialises its unset options as null means the same thing
    # as one that omits them, so choosing nothing never fails a request.
    return {name: readers[name](raw[name]) for name in raw if raw[name] is not None}


def _preferences_with_options(
    prefs: dict[str, Any], options: dict[str, Any]
) -> dict[str, Any]:
    """A copy of the core's preferences with this run's choices applied.

    The caller's dictionary is never mutated: these belong to the Tkinter
    application, and a run borrows them rather than owning them.
    """
    if not options:
        return prefs
    mapping = {
        "qualityProfile": "quality_profile",
        "interrogationProfile": "interrogation_profile",
        "fallbackMode": "interrogation_fallback_mode",
        "enableTiledFallback": "enable_tiled_fallback",
        "preservePathDetail": "preserve_path_detail",
        "discoverParts": "discover_parts",
        "solidMasks": "solid_masks",
        "verifyObjects": "verify_objects",
        "refineEdges": "refine_edges",
        "cornerThreshold": "vtracer_corner_threshold",
        "speckle": "vtracer_speckle",
        "lengthThreshold": "vtracer_length_threshold",
        "boxThreshold": "sam_box_threshold",
        "textThreshold": "sam_text_threshold",
    }
    return {**prefs, **{mapping[name]: value for name, value in options.items()}}


def _interrogation_overrides(selection_request: str, options: dict[str, Any]) -> dict[str, Any]:
    """Per-run interrogation overrides the core's factory understands."""
    overrides: dict[str, Any] = {"selection_request": selection_request}
    if "interrogationProfile" in options:
        overrides["profile"] = options["interrogationProfile"]
    if "discoverParts" in options:
        overrides["discover_parts"] = options["discoverParts"]
    if "fallbackMode" in options:
        overrides["fallback_mode"] = options["fallbackMode"]
    if "enableTiledFallback" in options:
        overrides["enable_tiled_fallback"] = options["enableTiledFallback"]
    return overrides
