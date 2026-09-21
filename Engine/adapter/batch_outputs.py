"""Validated per-job output metadata and batch status payloads."""
from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING, Any
# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without making the preflight -- which has to run when the core
# is absent -- depend on importing it.
if TYPE_CHECKING:
    from core.orchestrator import PipelineResult

from .job_status import JobStatus
from .layers import _layer_metadata
from .protocol import _emit
from .validation import _file_url, _is_within, _path_from_file_url, _validated_output_path


def _batch_outputs(result: "PipelineResult", job_directory: Path) -> tuple[list[dict[str, Any]], dict[str, Any]]:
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


def _batch_outputs_are_valid(outputs: object, job_directory: Path) -> bool:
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
        if status == JobStatus.COMPLETE:
            completed += 1
        elif status == JobStatus.FAILED:
            failed += 1
        elif status == JobStatus.SKIPPED:
            skipped += 1
        jobs.append(
            {
                "id": job["id"],
                "sourceURL": job["sourceURL"],
                "status": status,
                "message": job.get("message"),
                "layerCount": int(job.get("layerCount", 0)),
                "outputs": job.get("outputs"),
                # What the pipeline could not do on this image. The core
                # already collapses repeats to one line with a count, so a
                # job that rejected ten masks carries one sentence, not ten.
                "warnings": [str(warning) for warning in job.get("warnings") or []],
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
