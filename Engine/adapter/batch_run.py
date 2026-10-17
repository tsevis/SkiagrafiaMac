"""Batch capability construction and sequential job execution."""
from __future__ import annotations

from pathlib import Path
from typing import TYPE_CHECKING, Any
# Imported for type checking only. The local core is resolved at run time by
# inserting its checkout on ``sys.path``, so naming its types here documents
# the contract without making the preflight -- which has to run when the core
# is absent -- depend on importing it.
if TYPE_CHECKING:
    from core.contracts import CapabilitySet
import contextlib
import os
import sys
import threading

from .batch_outputs import _batch_outputs, _batch_status_payload, _emit_batch_status
from .batch_state import _batch_knowledge_pack_path, _load_batch_state, _new_batch_state, _write_batch_state
from .batch_triage import _batch_job_triage
from .environment import _apply_native_preference_overrides, _effective_segmentation_backend, _legacy_root, _mlx_python_executable, _mlx_source_directory
from .mlx_bridge import MLXSAM3SubprocessBridge
from .protocol import OperationCancelled, _emit, is_operation_failure
from .job_status import TERMINAL_STATUSES, JobStatus
from .presets import _resolve_knowledge_pack
from .processing_options import _interrogation_overrides, _preferences_with_options
from .validation import (
    _check_cancelled,
    _confirmed_labels,
    _output_mode,
    _preset_id,
    _path_from_file_url,
    _selection_request,
)


def _batch_capabilities(
    prefs: dict[str, Any],
    output_directory: Path,
    selection_request: str,
    processing_options: dict[str, Any],
) -> "CapabilitySet":
    """Build one real local capability set, preserving explicit MLX semantics.

    The MLX route below goes through the adapter's strict bridge rather than
    the core's own build_detector(), for the reason recorded at the single-image
    construction site and in documents/Convergence-and-Hardening-Plan.md
    section 4.2: the core's MLXSAM3 falls back to SAM 2.1, which this protocol
    forbids.
    """
    from core.factory import build_capabilities
    from utils.preferences import get_models_dir

    selected_backend = _effective_segmentation_backend(
        str(prefs.get("segmentation_backend", "auto")),
        get_models_dir(prefs),
    )
    if selected_backend != "mlx-sam3":
        return build_capabilities(
            prefs,
            interrogation_overrides=_interrogation_overrides(
                selection_request, processing_options
            ),
        )

    python_executable = _mlx_python_executable()
    source_directory = _mlx_source_directory(get_models_dir(prefs))
    if python_executable is None or not source_directory.is_dir():
        raise RuntimeError("MLX SAM 3 batch processing needs a ready local Python 3.13 MLX runtime.")
    # MLX detections return real worker masks. Batch mode has no manual boxes,
    # so there is no route to an implicit SAM 2.1 fallback.
    sam2_preferences = dict(prefs, segmentation_backend="sam2")
    capabilities = build_capabilities(
        sam2_preferences,
        interrogation_overrides=_interrogation_overrides(
            selection_request, processing_options
        ),
    )
    bridge = MLXSAM3SubprocessBridge(
        python_executable=python_executable,
        source_directory=source_directory,
        working_directory=output_directory / ".mlx-sam3-worker",
        cache_owner=capabilities.segmenter,
        confidence=float(prefs.get("sam3_confidence", 0.2)),
        core_directory=_legacy_root(),
        localization_confidence=float(prefs.get("sam3_localization_confidence", 0.65)),
    )
    capabilities.detector = bridge
    capabilities.segmenter = bridge
    return capabilities


def _state_with_job(state: dict[str, Any], position: int, job: dict[str, Any]) -> dict[str, Any]:
    """A copy of the batch state whose job at ``position`` is ``job``.

    Job records are replaced rather than edited so that every value written to
    the manifest, and every value handed to an event, is one nothing else still
    holds a reference to.
    """
    jobs = list(state["jobs"])
    jobs[position] = job
    return {**state, "jobs": jobs}


def _run_batch(request_id: str, state: dict[str, Any], output_directory: Path, cancel_event: threading.Event) -> None:
    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError("The local legacy Skiagrafia checkout was not found. Set SKIAGRAFIA_LEGACY_SOURCE to its directory.")

    confirmed_labels = _confirmed_labels({"confirmedLabels": state["confirmedLabels"]})
    selection_request = _selection_request({"selectionRequest": state.get("selectionRequest", "")})
    total = len(state["jobs"])
    if total == 0:
        raise RuntimeError("The local batch contains no images.")

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_edge_refiner
        from core.orchestrator import PIPELINE_STEPS, Orchestrator
        from utils.preferences import load_preferences

        # The manifest froze these when the run started.
        processing_options = state.get("processingOptions") or {}
        preferences = _preferences_with_options(
            _apply_native_preference_overrides(load_preferences()), processing_options
        )
        backend_override = os.environ.get("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "").strip()
        if backend_override:
            if backend_override not in {"sam2", "mlx-sam3", "auto"}:
                raise ValueError("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND must be sam2, mlx-sam3, or auto")
            preferences["segmentation_backend"] = backend_override
        capabilities = _batch_capabilities(
            preferences,
            output_directory,
            selection_request,
            processing_options,
        )
        # Built once: it keeps BiRefNet loaded across every image of the batch.
        edge_refiner = build_edge_refiner(preferences)
        guide_path = _batch_knowledge_pack_path(state, output_directory)
        # The manifest froze whichever vocabulary the run started with.
        knowledge_pack = _resolve_knowledge_pack(state.get("presetID"), guide_path)

        try:
            for position, job in enumerate(state["jobs"]):
                index = position + 1
                if job["status"] in TERMINAL_STATUSES:
                    continue
                _check_cancelled(cancel_event)
                staged_source = _path_from_file_url(str(job["stagedSourceURL"]), field="stagedSourceURL")
                job_labels, job_selections = _batch_job_triage(job, confirmed_labels)
                if not job_labels:
                    job = {
                        **job,
                        "status": JobStatus.SKIPPED,
                        "message": "Skipped by per-image human triage: all confirmed labels were excluded",
                        "layerCount": 0,
                        "outputs": None,
                    }
                    state = _state_with_job(state, position, job)
                    _write_batch_state(output_directory, state)
                    _emit_batch_status(
                        request_id,
                        state,
                        job["message"],
                        fraction_completed=index / total,
                    )
                    continue
                job_directory = output_directory / "jobs" / job["id"]
                job_directory.mkdir(parents=True, exist_ok=True)
                job = {
                    **job,
                    "status": JobStatus.RUNNING,
                    "message": f"Processing {Path(job['sourceURL']).name}",
                    "layerCount": 0,
                    "outputs": None,
                }
                state = _state_with_job(state, position, job)
                _write_batch_state(output_directory, state)
                _emit_batch_status(
                    request_id,
                    state,
                    job["message"],
                    fraction_completed=(index - 1) / total,
                )

                def report_progress(step: int, message: str, *, job_index: int = index) -> None:
                    _check_cancelled(cancel_event)
                    completed_portion = (job_index - 1 + (step + 1) / max(len(PIPELINE_STEPS), 1)) / total
                    _emit_batch_status(
                        request_id,
                        state,
                        f"{Path(job['sourceURL']).name}: {message}",
                        fraction_completed=min(completed_portion, 0.99),
                    )

                orchestrator = Orchestrator(
                    capabilities=capabilities,
                    output_dir=job_directory,
                    output_mode=_output_mode(state),
                    quality=str(preferences.get("quality_profile", "balanced")),
                    bilateral_d=int(preferences.get("bilateral_filter_d", 9)),
                    box_threshold=float(preferences.get("sam_box_threshold", 0.35)),
                    text_threshold=float(preferences.get("sam_text_threshold", 0.25)),
                    solid_masks=bool(preferences.get("solid_masks", False)),
                    verify_objects=bool(preferences.get("verify_objects", False)),
                    edge_refiner=edge_refiner,
                    progress_callback=report_progress,
                    knowledge_pack=knowledge_pack,
                )
                # The local Python core applies this policy only after it has
                # detected real instances for the confirmed label.
                orchestrator.set_confirmed_selections(job_selections)
                try:
                    with contextlib.chdir(job_directory):
                        result = orchestrator.process(staged_source, job_labels)
                    _check_cancelled(cancel_event)
                    # What the pipeline could not do on this image. The
                    # single-image path has always emitted these; dropping
                    # them here made a batch the one place a skipped check
                    # stayed invisible, which is where it matters most.
                    warnings = [str(warning) for warning in result.warnings]
                    if result.error:
                        job = {
                            **job,
                            "status": JobStatus.FAILED,
                            "message": result.error,
                            "warnings": warnings,
                        }
                    else:
                        layers, outputs = _batch_outputs(result, job_directory)
                        job = {
                            **job,
                            "status": JobStatus.COMPLETE,
                            "message": (
                                f"Completed with {len(layers)} real layer{'s' if len(layers) != 1 else ''}"
                                if layers
                                else "Completed without usable masks"
                            ),
                            "layerCount": len(layers),
                            "outputs": outputs,
                            "warnings": warnings,
                        }
                except OperationCancelled:
                    raise
                except BaseException as exc:
                    if not is_operation_failure(exc):
                        raise
                    job = {**job, "status": JobStatus.FAILED, "message": str(exc)}
                state = _state_with_job(state, position, job)
                _write_batch_state(output_directory, state)
                # Named by image: a bare "Could not locate 'computer'" says
                # nothing useful in a run of 231. This mirrors how
                # report_progress above attributes its own messages.
                for warning in job.get("warnings") or []:
                    _emit_batch_status(
                        request_id,
                        state,
                        f"{Path(job['sourceURL']).name}: {warning}",
                        fraction_completed=index / total,
                        kind="warning",
                    )
                _emit_batch_status(
                    request_id,
                    state,
                    job["message"],
                    fraction_completed=index / total,
                )
        except OperationCancelled:
            state = {
                **state,
                "jobs": [
                    {
                        **job,
                        "status": JobStatus.PENDING,
                        "message": "Paused before completion; ready to resume",
                    }
                    if job["status"] == JobStatus.RUNNING
                    else job
                    for job in state["jobs"]
                ],
            }
            _write_batch_state(output_directory, state)
            raise
        finally:
            detector = getattr(capabilities, "detector", None)
            segmenter = getattr(capabilities, "segmenter", None)
            detector_clear_cache = getattr(detector, "clear_cache", None)
            if callable(detector_clear_cache):
                detector_clear_cache()
            if segmenter is not detector:
                segmenter_clear_cache = getattr(segmenter, "clear_cache", None)
                if callable(segmenter_clear_cache):
                    segmenter_clear_cache()

    summary = _batch_status_payload(state)
    _emit(
        request_id,
        "completed",
        (
            f"Local batch complete: {summary['completed']} complete, "
            f"{summary['failed']} failed, {len([job for job in summary['jobs'] if job['status'] == 'skipped'])} skipped"
        ),
        fraction_completed=1.0,
        batch_status=summary,
    )


def _batch_start(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _new_batch_state(params)
    _emit_batch_status(request_id, state, "Staged local batch inputs", fraction_completed=0.0)
    _run_batch(request_id, state, output_directory, cancel_event)


def _batch_resume(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _load_batch_state(params)
    _emit_batch_status(request_id, state, "Resuming unfinished local batch images", fraction_completed=0.0)
    if _batch_status_payload(state)["remaining"] == 0:
        summary = _batch_status_payload(state)
        _emit(
            request_id,
            "completed",
            (
                f"Local batch already complete: {summary['completed']} complete, "
                f"{summary['failed']} failed, {len([job for job in summary['jobs'] if job['status'] == 'skipped'])} skipped"
            ),
            fraction_completed=1.0,
            batch_status=summary,
        )
        return
    _run_batch(request_id, state, output_directory, cancel_event)


def _retried_jobs(state: dict[str, Any], retried: set[str]) -> dict[str, Any]:
    """Queue the named jobs again, as a new state value.

    Their warnings go with their outputs. They describe the attempt that
    failed, and a retry may well not repeat it, so keeping them would report
    a problem against a run that has not happened.
    """
    return {
        **state,
        "jobs": [
            {
                **job,
                "status": JobStatus.PENDING,
                "message": "Retry requested by the user",
                "layerCount": 0,
                "outputs": None,
                "warnings": [],
            }
            if str(job["id"]) in retried
            else job
            for job in state["jobs"]
        ],
    }


def _batch_retry(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    state, output_directory = _load_batch_state(params)
    raw_job_ids = params.get("jobIDs", [])
    if not isinstance(raw_job_ids, list) or not raw_job_ids:
        raise ValueError("jobIDs must contain one or more failed local batch jobs")
    job_ids = [str(job_id) for job_id in raw_job_ids]
    if len(set(job_ids)) != len(job_ids):
        raise ValueError("jobIDs must not contain duplicates")

    jobs_by_id = {str(job["id"]): job for job in state["jobs"]}
    unavailable = [
        job_id
        for job_id in job_ids
        if job_id not in jobs_by_id or jobs_by_id[job_id]["status"] != JobStatus.FAILED
    ]
    if unavailable:
        raise ValueError("Each retried batch job must currently be failed")

    state = _retried_jobs(state, set(job_ids))
    _write_batch_state(output_directory, state)
    _emit_batch_status(
        request_id,
        state,
        f"Retrying {len(job_ids)} failed local image{'s' if len(job_ids) != 1 else ''}",
        fraction_completed=0.0,
    )
    _run_batch(request_id, state, output_directory, cancel_event)
