"""Bundled Domain Guide presets the local core ships."""
from __future__ import annotations

import sys
import tomllib
from pathlib import Path
from types import ModuleType
from typing import TYPE_CHECKING, Any
# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without making the preflight -- which has to run when the core
# is absent -- depend on importing it.
if TYPE_CHECKING:
    from core.knowledge import KnowledgePack

from .environment import _legacy_root


def _core_preset_library() -> ModuleType | None:
    """Import the core's preset library, or None when the core is absent.

    A missing core is not an error here: the preflight reports that condition
    through its own component, and an empty preset list is the honest answer
    rather than a failure of the whole status request.
    """
    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        return None
    if str(legacy_root) not in sys.path:
        sys.path.insert(0, str(legacy_root))
    try:
        from core import preset_library
    except ImportError:
        return None
    return preset_library


def _preset_title(path: Path, fallback: str) -> str:
    """The preset's own domain name, read from the guide it ships."""
    try:
        with path.open("rb") as handle:
            domain = tomllib.load(handle).get("domain", {})
    except (OSError, tomllib.TOMLDecodeError):
        return fallback
    name = domain.get("name")
    return name if isinstance(name, str) and name.strip() else fallback


def _available_presets() -> list[dict[str, Any]]:
    """Read-only description of every preset the local core ships.

    The core exposes one identifier and rejects any other, so this mirrors that
    rather than enumerating files it would refuse to load. If the core ever
    grows a listing API, use it here instead.
    """
    library = _core_preset_library()
    if library is None:
        return []
    try:
        path = library.preset_path(library.APPLE_PRESET_ID)
    except (AttributeError, ValueError, OSError):
        return []
    if not path.is_file():
        return []
    return [
        {
            "id": library.APPLE_PRESET_ID,
            "title": _preset_title(path, library.APPLE_PRESET_ID),
            "selectionRequest": library.APPLE_SELECTION_REQUEST,
        }
    ]


def _resolve_knowledge_pack(
    preset_id: str | None, guide_path: Path | None
) -> "KnowledgePack | None":
    """Build the knowledge pack for one run: a preset, a folder guide, or none.

    Callers have already rejected requests that supply both. This must run with
    the core importable; unknown preset identifiers surface as the core's own
    error rather than being guessed at here.
    """
    from core.factory import build_knowledge_pack

    if preset_id:
        from core.preset_library import preset_path

        return build_knowledge_pack(str(preset_path(preset_id)))
    return build_knowledge_pack(str(guide_path)) if guide_path else None
