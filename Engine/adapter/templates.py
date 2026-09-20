"""The batch templates a person saved in the local Python application.

A template is that application's way of promoting a reviewed single-image
session into a batch. It records more than this app's protocol carries, so
every entry also states plainly what could not be applied: adopting one while
silently dropping part of it would be the kind of half-truth the rest of this
app refuses to tell.
"""
from __future__ import annotations

import sys
from pathlib import Path
from typing import TYPE_CHECKING, Any
# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without making the preflight -- which has to run when the core
# is absent -- depend on importing it.
if TYPE_CHECKING:
    from core.batch_template import BatchTemplate

from .environment import _legacy_root

# The batch wizard's vocabulary for the setting the pipeline calls
# quality_profile. Mirrors the table in ui/batch/batch_view.py.
_VTRACER_QUALITY_TO_PROFILE = {
    "draft": "fast",
    "balanced": "balanced",
    "maximum": "detailed",
}

_UNSUPPORTED_REASONS = {
    "confirmedChildren": (
        "This app confirms parent labels only; child parts arrive as scan "
        "suggestions rather than as a saved decision."
    ),
    "guidePath": (
        "A Domain Guide is adopted from the reviewed folder or from a bundled "
        "preset, never from a path saved elsewhere."
    ),
    "preferredVLM": (
        "The semantic model is chosen for the whole helper in Settings, not "
        "per run."
    ),
    "textReasonerModel": (
        "The semantic model is chosen for the whole helper in Settings, not "
        "per run."
    ),
}


def _core_batch_template() -> "type[BatchTemplate] | None":
    """The core's BatchTemplate, or None when the core is absent."""
    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        return None
    if str(legacy_root) not in sys.path:
        sys.path.insert(0, str(legacy_root))
    try:
        from core.batch_template import BatchTemplate
    except ImportError:
        return None
    return BatchTemplate


def _template_options(template: "BatchTemplate") -> dict[str, Any]:
    """The settings a template records that this app's requests can carry."""
    options: dict[str, Any] = {
        "cornerThreshold": int(template.corner_threshold),
        "speckle": int(template.speckle),
        "lengthThreshold": float(template.length_threshold),
    }
    profile = _VTRACER_QUALITY_TO_PROFILE.get(str(template.vtracer_quality))
    if profile is not None:
        options["qualityProfile"] = profile
    interrogation = getattr(template, "interrogation_profile", None)
    if interrogation:
        options["interrogationProfile"] = str(interrogation)
    fallback = getattr(template, "fallback_mode", None)
    if fallback:
        options["fallbackMode"] = str(fallback)
    tiled = getattr(template, "enable_tiled_fallback", None)
    if isinstance(tiled, bool):
        options["enableTiledFallback"] = tiled
    return options


def _template_unsupported(template: "BatchTemplate") -> list[dict[str, str]]:
    """What this template asks for that this app does not apply.

    Only settings the template actually carries are reported, so the list says
    what would be lost for this template rather than listing every gap.
    """
    carried = {
        "confirmedChildren": bool(getattr(template, "confirmed_children", None)),
        "guidePath": bool(getattr(template, "guide_path", None)),
        "preferredVLM": bool(getattr(template, "preferred_vlm", None)),
        "textReasonerModel": bool(getattr(template, "text_reasoner_model", None)),
    }
    return [
        {"setting": setting, "reason": _UNSUPPORTED_REASONS[setting]}
        for setting, present in carried.items()
        if present
    ]


def _template_entry(path: Path, template: "BatchTemplate") -> dict[str, Any]:
    """One template as the protocol describes it."""
    return {
        "id": path.stem,
        "name": str(template.name),
        "createdAt": str(getattr(template, "created_at", "") or ""),
        "sourceImage": Path(str(getattr(template, "source_image", ""))).name,
        "confirmedLabels": [str(label) for label in template.confirmed_labels],
        "selectionRequest": str(getattr(template, "selection_request", "") or ""),
        "outputMode": str(template.output_mode),
        "processingOptions": _template_options(template),
        "guideName": (getattr(template, "guide_name", None) or None),
        "unsupported": _template_unsupported(template),
    }


def _available_templates() -> list[dict[str, Any]]:
    """Every readable template, newest first.

    An absent core yields an empty list rather than an error: the preflight
    already reports that condition through its own component.
    """
    model = _core_batch_template()
    if model is None:
        return []
    try:
        found = model.list_all_with_paths()
    except (AttributeError, OSError):
        return []
    return [_template_entry(path, template) for path, template in found]
