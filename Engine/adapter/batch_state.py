"""Durable native batch state: staging, persistence, and reload."""
from __future__ import annotations

from pathlib import Path
from typing import Any
import hashlib
import json
import os
import shutil
import tempfile

from .batch_outputs import _batch_outputs_are_valid
from .batch_triage import _batch_job_triage, _batch_triage_decisions
from .job_status import JobStatus
from .processing_options import _processing_options
from .validation import (
    _DOMAIN_GUIDE_FILENAME,
    _confirmed_labels,
    _file_url,
    _is_within,
    _output_directory,
    _output_mode,
    _path_from_file_url,
    _preset_id,
    _selection_request,
)


_BATCH_IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".bmp", ".webp"}
_BATCH_STATE_FILENAME = "native-batch-state.json"


def _batch_source_paths(params: dict[str, Any]) -> tuple[Path, list[Path]]:
    input_directory = _path_from_file_url(str(params["inputDirectoryURL"]), field="inputDirectoryURL")
    if not input_directory.is_dir() or input_directory == Path(input_directory.anchor):
        raise ValueError("inputDirectoryURL must be a non-root local directory")
    raw_sources = params.get("sourceURLs", [])
    if not isinstance(raw_sources, list) or not raw_sources:
        raise ValueError("sourceURLs must contain one or more reviewed local images")

    sources: list[Path] = []
    seen: set[Path] = set()
    for index, value in enumerate(raw_sources, start=1):
        source = _path_from_file_url(str(value), field=f"sourceURLs[{index}]")
        if not source.is_file() or source.suffix.lower() not in _BATCH_IMAGE_EXTENSIONS:
            raise ValueError(f"sourceURLs[{index}] is not a supported local image")
        if not _is_within(source, input_directory):
            raise ValueError(f"sourceURLs[{index}] is outside inputDirectoryURL")
        if source in seen:
            raise ValueError("sourceURLs must not contain duplicates")
        seen.add(source)
        sources.append(source)
    return input_directory, sources


def _stage_batch_knowledge_pack(
    params: dict[str, Any],
    input_directory: Path,
    output_directory: Path,
) -> str | None:
    """Copy an input-folder Domain Guide into immutable batch-local state."""
    raw_url = params.get("knowledgePackURL")
    if raw_url is None:
        return None
    if not isinstance(raw_url, str):
        raise ValueError("knowledgePackURL must be a local file URL")
    source = _path_from_file_url(raw_url, field="knowledgePackURL")
    if not source.is_file() or source.suffix.lower() != ".toml":
        raise ValueError("knowledgePackURL must be a readable local TOML file")
    # PROTOCOL.md names the conventional guide, and _batch_knowledge_pack_path
    # already requires that name on resume. Accepting any .toml here would let
    # an unrelated file be staged under the guide's name.
    if source.name != _DOMAIN_GUIDE_FILENAME:
        raise ValueError(f"knowledgePackURL must be the conventional {_DOMAIN_GUIDE_FILENAME}")
    if not _is_within(source, input_directory):
        raise ValueError("knowledgePackURL must be inside inputDirectoryURL")

    guide_directory = output_directory / ".engine-guide"
    guide_directory.mkdir(parents=True, exist_ok=True)
    staged = guide_directory / _DOMAIN_GUIDE_FILENAME
    try:
        shutil.copy2(source, staged)
    except OSError as exc:
        raise RuntimeError("Could not stage the local Domain Guide for this batch.") from exc
    return _file_url(staged)


def _batch_knowledge_pack_path(state: dict[str, Any], output_directory: Path) -> Path | None:
    """Resolve only a helper-staged guide; never use a mutable external path."""
    raw_url = state.get("knowledgePackURL")
    if raw_url is None:
        return None
    if not isinstance(raw_url, str):
        raise RuntimeError("The local batch has an invalid Domain Guide reference.")
    path = _path_from_file_url(raw_url, field="knowledgePackURL")
    guide_directory = output_directory / ".engine-guide"
    if (
        path.name != _DOMAIN_GUIDE_FILENAME
        or path.suffix.lower() != ".toml"
        or not path.is_file()
        or not _is_within(path, guide_directory)
    ):
        raise RuntimeError("The local batch Domain Guide is missing or outside its isolated workspace.")
    return path


def _batch_job_id(source_path: Path, index: int) -> str:
    digest = hashlib.sha256(str(source_path).encode("utf-8")).hexdigest()[:12]
    return f"image-{index:04d}-{digest}"


def _batch_state_path(output_directory: Path) -> Path:
    return output_directory / _BATCH_STATE_FILENAME


def _write_batch_state(output_directory: Path, state: dict[str, Any]) -> None:
    """Persist batch state durably.

    This mirrors ``utils.security.atomic_write_bytes`` in the local core
    deliberately rather than importing it: batch state is written before the
    core is imported, so persisting it must not require the sibling checkout to
    be importable, and the adapter's own tests stay free of that dependency.

    A plain write followed by ``os.replace`` is atomic but not durable. After a
    crash the replacement can be visible with its contents unwritten, and
    PROTOCOL.md calls this state durable. The temporary file is also removed on
    failure so a later resume cannot find a partial state beside the real one.
    """
    state_path = _batch_state_path(output_directory)
    payload = (json.dumps(state, indent=2, sort_keys=True) + "\n").encode("utf-8")
    descriptor, temporary_name = tempfile.mkstemp(
        dir=state_path.parent, prefix=f".{state_path.name}.", suffix=".tmp"
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, state_path)
    finally:
        temporary.unlink(missing_ok=True)


def _new_batch_state(params: dict[str, Any]) -> tuple[dict[str, Any], Path]:
    input_directory, sources = _batch_source_paths(params)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    if not confirmed_labels:
        raise ValueError("Batch processing requires one or more human-confirmed labels")
    exclusions_by_source, selections_by_source = _batch_triage_decisions(
        params, sources, confirmed_labels
    )
    output_directory = _output_directory(params)
    if _is_within(output_directory, input_directory):
        raise ValueError("outputDirectory must not be inside inputDirectoryURL")
    if _batch_state_path(output_directory).exists():
        raise ValueError("This local batch directory already has state. Use batchResume instead.")

    staging_directory = output_directory / ".engine-input"
    staging_directory.mkdir(parents=True, exist_ok=True)
    knowledge_pack_url = _stage_batch_knowledge_pack(params, input_directory, output_directory)
    jobs: list[dict[str, Any]] = []
    for index, source in enumerate(sources, start=1):
        job_id = _batch_job_id(source, index)
        staged_source = staging_directory / f"{job_id}-{source.name}"
        try:
            shutil.copy2(source, staged_source)
        except OSError as exc:
            raise RuntimeError(f"Could not stage local batch image '{source.name}'.") from exc
        jobs.append(
            {
                "id": job_id,
                "sourceURL": _file_url(source),
                "stagedSourceURL": _file_url(staged_source),
                "status": JobStatus.PENDING,
                "message": "Awaiting local processing",
                "layerCount": 0,
                "outputs": None,
                "excludedLabels": exclusions_by_source.get(source, []),
                "selectionPolicies": [
                    {"label": label, "selection": selection}
                    for label, selection in selections_by_source.get(source, {}).items()
                ],
            }
        )

    state = {
        "version": 1,
        "batchID": f"batch-{hashlib.sha256(str(output_directory).encode('utf-8')).hexdigest()[:12]}",
        "inputDirectoryURL": _file_url(input_directory),
        "outputDirectory": _file_url(output_directory),
        "confirmedLabels": confirmed_labels,
        "selectionRequest": selection_request,
        "outputMode": _output_mode(params),
        "presetID": _preset_id(params),
        "processingOptions": _processing_options(params),
        "knowledgePackURL": knowledge_pack_url,
        "jobs": jobs,
    }
    _write_batch_state(output_directory, state)
    return state, output_directory


def _load_batch_state(params: dict[str, Any]) -> tuple[dict[str, Any], Path]:
    output_directory = _output_directory(params)
    state_path = _batch_state_path(output_directory)
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise RuntimeError("The selected local batch has no readable native batch state.") from exc
    if state.get("version") != 1 or not isinstance(state.get("jobs"), list):
        raise RuntimeError("The selected local batch state is unsupported.")
    if state.get("outputDirectory") != _file_url(output_directory):
        raise RuntimeError("The selected batch state belongs to a different local output directory.")
    confirmed_labels = _confirmed_labels({"confirmedLabels": state.get("confirmedLabels", [])})
    if not confirmed_labels:
        raise RuntimeError("The selected batch has no confirmed labels to resume.")
    _selection_request({"selectionRequest": state.get("selectionRequest", "")})
    _batch_knowledge_pack_path(state, output_directory)

    staged_root = output_directory / ".engine-input"
    valid_statuses = {str(status) for status in JobStatus}
    # Rebuilt rather than edited in place: the state this returns is a new
    # value, so nothing downstream can be surprised by a job it already read.
    restored_jobs: list[dict[str, Any]] = []
    for job in state["jobs"]:
        if not isinstance(job, dict):
            raise RuntimeError("The selected batch state contains an invalid job.")
        job_id = job.get("id")
        if not isinstance(job_id, str) or not job_id or Path(job_id).name != job_id:
            raise RuntimeError("The selected batch state contains an unsafe job identifier.")
        staged_source = _path_from_file_url(str(job.get("stagedSourceURL", "")), field="stagedSourceURL")
        if not staged_source.is_file() or not _is_within(staged_source, staged_root):
            raise RuntimeError("The selected batch is missing a staged local input and cannot be resumed safely.")
        status = job.get("status")
        if status not in valid_statuses:
            raise RuntimeError("The selected batch state contains an unsupported job status.")
        _batch_job_triage(job, confirmed_labels)
        job_directory = output_directory / "jobs" / job_id
        if status == JobStatus.COMPLETE and not _batch_outputs_are_valid(
            job.get("outputs"), job_directory
        ):
            job = {
                **job,
                "status": JobStatus.PENDING,
                "message": "Previous local outputs are unavailable; ready to process again",
                "layerCount": 0,
                "outputs": None,
                # Warnings describe the attempt that produced those outputs.
                # Keeping them would report a skipped check against a run that
                # has not happened yet, and may not skip it.
                "warnings": [],
            }
        elif status == JobStatus.RUNNING:
            job = {
                **job,
                "status": JobStatus.PENDING,
                "message": "Interrupted before completion; ready to resume",
                "warnings": [],
            }
        restored_jobs.append(job)

    state = {**state, "jobs": restored_jobs}
    _write_batch_state(output_directory, state)
    return state, output_directory
