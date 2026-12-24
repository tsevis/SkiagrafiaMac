#!/usr/bin/env python3
"""Development-only JSON Lines adapter for the local Skiagrafia core.

The adapter has no network listener. It receives one scan or process request
over stdin and emits versioned JSON events over stdout. A second ``cancel``
request on the same stdin cooperatively stops the active operation at the next
safe pipeline boundary.
"""
from __future__ import annotations

import contextlib
import json
import os
import sys
import threading
import traceback
from pathlib import Path
from typing import Any

import numpy as np  # noqa: F401 -- the adapter tests reach it through this module

# This module is also loaded by absolute path -- by the adapter's test
# suite and by the development bundle's launcher -- where the interpreter
# does not place its own directory on the import path. Make the sibling
# adapter package importable in both cases before reaching for it.
_ENGINE_DIRECTORY = str(Path(__file__).resolve().parent)
if _ENGINE_DIRECTORY not in sys.path:
    sys.path.insert(0, _ENGINE_DIRECTORY)

# Installed, this directory is inside the signed app, and a bytecode cache
# written there breaks the signature. Restored below, so the local core and its
# packages keep theirs.
_writes_no_bytecode = sys.dont_write_bytecode
sys.dont_write_bytecode = True

# Re-exported so this module keeps presenting the adapter's whole surface,
# which the protocol tests address directly.
from adapter.batch_outputs import (
    _batch_outputs,
    _batch_outputs_are_valid,
    _batch_status_payload,
    _emit_batch_status,
)
from adapter.batch_run import (
    _state_with_job,
    _batch_capabilities,
    _batch_resume,
    _batch_retry,
    _retried_jobs,
    _batch_start,
    _run_batch,
)
from adapter.batch_state import (
    _BATCH_IMAGE_EXTENSIONS,
    _BATCH_STATE_FILENAME,
    _DOMAIN_GUIDE_FILENAME,
    _batch_job_id,
    _batch_knowledge_pack_path,
    _batch_source_paths,
    _batch_state_path,
    _load_batch_state,
    _new_batch_state,
    _stage_batch_knowledge_pack,
    _write_batch_state,
)
from adapter.batch_triage import (
    _batch_job_labels,
    _batch_job_triage,
    _batch_triage_decisions,
)
from adapter.environment import (
    _configured_vlm_backend,
    _apply_native_preference_overrides,
    _configured_core_preferences,
    _configured_models_directory,
    _configured_segmentation_backend,
    _effective_segmentation_backend,
    _legacy_root,
    _mlx_python_executable,
    _mlx_source_directory,
)
from adapter.job_status import (
    TERMINAL_STATUSES,
    JobStatus,
)
from adapter.layers import (
    _layer_metadata,
    _process_outputs,
    _write_mask_preview,
)
from adapter.lifetime import CommandReader, install_termination_handler
from adapter.mlx_bridge import (
    _spatially_ordered,
    MLXSAM3SubprocessBridge,
)
from adapter.preflight import (
    _core_python_component,
    _mlx_bridge_issues,
    _mlx_component,
    _model_library_component,
    _setup_status,
)
from adapter.preflight_vlm import (
    _LOCAL_VLM_FILES,
    _local_llama_server,
    _local_vlm_pair,
    _validate_loopback_vlm_endpoint,
    _vlm_component,
)
from adapter.presets import (
    _available_presets,
    _resolve_knowledge_pack,
)
from adapter.processing_options import (
    _interrogation_overrides,
    _preferences_with_options,
    _processing_options,
)
from adapter.templates import (
    _available_templates,
    _template_entry,
)
from adapter.protocol import (
    OperationCancelled,
    PROTOCOL_VERSION,
    _EMIT_LOCK,
    _emit,
    _request_id_for_error,
    _setup_component,
    is_operation_failure,
    _validate_initial_request,
)
from adapter.validation import (
    _DOMAIN_GUIDE_FILENAME,
    _OUTPUT_MODES,
    _check_cancelled,
    _confirmed_labels,
    _file_url,
    _is_within,
    _load_rgb_image,
    _manual_detections,
    _normalised_bbox,
    _output_directory,
    _output_mode,
    _preset_id,
    _path_from_file_url,
    _selection_request,
    _source_knowledge_pack,
    _stage_source_for_pipeline,
    _validated_output_path,
)

sys.dont_write_bytecode = _writes_no_bytecode


def _scan_completion_message(candidates: list[dict[str, Any]]) -> str:
    """What the scan says when it finishes.

    A scan that found nothing used to end with the same sentence as one that
    found eight objects, and the app showed an empty review step with no
    explanation for it. Saying it plainly is the whole point.
    """
    if candidates:
        return "Local semantic scan complete"
    return "Local semantic scan found no objects in this image."


def _scan_candidates(result: Any) -> list[dict[str, Any]]:
    """Protocol candidates, including the child parts the core identified.

    Dropping them left the native review step unable to offer a part the local
    pipeline had genuinely found.

    A scan only knows parts when a Domain Guide supplies them: the core fills
    ``children_by_parent`` from ``_known_parts``, which needs both
    ``discover_parts`` and a knowledge pack and returns nothing without one.
    Measured on 128k.png -- no guide gives ``children: []`` for every
    candidate, while the ``apple-the-first-50-years`` preset gives nine parts
    for "Apple computer". Visual part discovery runs later, per candidate, on
    the crop during ``process``.
    """
    children_by_parent = getattr(result, "children_by_parent", None) or {}
    return [
        {
            "id": candidate.canonical_label,
            "label": candidate.display_label,
            # Not measured: the core assigns a fixed prior per prompt style.
            # No detector runs during a scan, so there is no score to report.
            "confidence": None,
            "boundingBox": None,
            "children": list(children_by_parent.get(candidate.canonical_label, [])),
        }
        for candidate in result.candidates
    ]


def _scan(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    source_path = _path_from_file_url(str(params["sourceURL"]), field="sourceURL")
    image = _load_rgb_image(source_path)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    preset_id = _preset_id(params)
    processing_options = _processing_options(params)
    knowledge_pack_path = _source_knowledge_pack(params, source_path)
    _check_cancelled(cancel_event)

    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError(
            "The local legacy Skiagrafia checkout was not found. "
            "Set SKIAGRAFIA_LEGACY_SOURCE to its directory."
        )

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_interrogation_settings
        from core.interrogation import GuidedInterrogator
        from utils.preferences import load_preferences

        _emit(request_id, "progress", "Preparing local semantic scan", fraction_completed=0.2)
        settings = build_interrogation_settings(
            _preferences_with_options(
                _apply_native_preference_overrides(load_preferences()), processing_options
            ),
            overrides=_interrogation_overrides(selection_request, processing_options),
        )
        interrogator = GuidedInterrogator(settings)
        knowledge_pack = _resolve_knowledge_pack(preset_id, knowledge_pack_path)
        result = interrogator.interrogate(
            image,
            confirmed_labels=confirmed_labels or None,
            knowledge_pack=knowledge_pack,
        )
    _check_cancelled(cancel_event)
    candidates = _scan_candidates(result)
    _emit(
        request_id,
        "candidates",
        result.confidence_summary or "Local scan complete",
        fraction_completed=0.9,
        candidates=candidates,
    )
    _emit(
        request_id,
        "completed",
        _scan_completion_message(candidates),
        fraction_completed=1.0,
        candidates=candidates,
    )


def _process(request_id: str, params: dict[str, Any], cancel_event: threading.Event) -> None:
    source_path = _path_from_file_url(str(params["sourceURL"]), field="sourceURL")
    # Fail before loading heavyweight models when the source is invalid.
    source_image = _load_rgb_image(source_path)
    confirmed_labels = _confirmed_labels(params)
    selection_request = _selection_request(params)
    manual_detections = _manual_detections(
        params,
        confirmed_labels,
        image_width=int(source_image.shape[1]),
        image_height=int(source_image.shape[0]),
    )
    preset_id = _preset_id(params)
    processing_options = _processing_options(params)
    knowledge_pack_path = _source_knowledge_pack(params, source_path)
    output_directory = _output_directory(params)
    staged_source = _stage_source_for_pipeline(source_path, output_directory)
    _check_cancelled(cancel_event)

    legacy_root = _legacy_root()
    if not legacy_root.is_dir():
        raise RuntimeError(
            "The local legacy Skiagrafia checkout was not found. "
            "Set SKIAGRAFIA_LEGACY_SOURCE to its directory."
        )

    with contextlib.redirect_stdout(sys.stderr):
        sys.path.insert(0, str(legacy_root))
        from core.factory import build_capabilities
        from core.factory import build_edge_refiner
        from core.orchestrator import PIPELINE_STEPS, Orchestrator
        from utils.preferences import get_models_dir, load_preferences

        prefs = _preferences_with_options(
            _apply_native_preference_overrides(load_preferences()), processing_options
        )
        # The sibling core is locked to Python 3.13. SAM 2.1 remains an
        # explicit local override; MLX SAM 3 is routed through a strict local
        # worker without editing the core's preferences.
        backend_override = os.environ.get("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND", "").strip()
        if backend_override:
            if backend_override not in {"sam2", "mlx-sam3", "auto"}:
                raise ValueError("SKIAGRAFIA_ENGINE_SEGMENTATION_BACKEND must be sam2, mlx-sam3, or auto")
            prefs["segmentation_backend"] = backend_override
        prompt_detail = (
            f" with {len(manual_detections)} manual box prompt"
            f"{'s' if len(manual_detections) != 1 else ''}"
            if manual_detections
            else ""
        )
        _emit(
            request_id,
            "progress",
            f"Preparing local segmentation pipeline{prompt_detail}",
            fraction_completed=0.08,
        )

        def report_progress(step: int, message: str) -> None:
            _check_cancelled(cancel_event)
            fraction = 0.12 + 0.80 * ((step + 1) / max(len(PIPELINE_STEPS), 1))
            _emit(request_id, "progress", message, fraction_completed=min(fraction, 0.92))

        selected_backend = _effective_segmentation_backend(
            str(prefs.get("segmentation_backend", "auto")),
            get_models_dir(prefs),
        )
        if selected_backend == "mlx-sam3":
            python_executable = _mlx_python_executable()
            source_directory = _mlx_source_directory(get_models_dir(prefs))
            if python_executable is None:
                raise RuntimeError(
                    "MLX SAM 3 needs the local Python 3.13 runtime. Check Local Engine for details."
                )
            if not source_directory.is_dir():
                raise RuntimeError("The local MLX SAM 3 source directory is missing. Check Local Engine for details.")
            # Keep auxiliary pipeline components unchanged, then replace both
            # detection and segmentation with the strict MLX bridge. MLX
            # detections supply their own masks and manual boxes become MLX
            # geometric prompts, never an implicit SAM 2.1 call.
            #
            # This deliberately does not use the core's own MLX route via
            # core.factory.build_detector(). That returns models.mlx_sam3
            # .MLXSAM3, which answers a different contract: it degrades to
            # GroundingDINO + SAM 2.1 whenever an MLX call fails, and its
            # segment() delegates to that fallback unconditionally, so a manual
            # box would never reach MLX at all. PROTOCOL.md promises the
            # opposite on both counts. The duplication here is the price of
            # that promise; see documents/Convergence-and-Hardening-Plan.md
            # section 4.2.
            prefs = dict(prefs, segmentation_backend="sam2")
            capabilities = build_capabilities(
                prefs,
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
                core_directory=legacy_root,
                localization_confidence=float(
                    prefs.get("sam3_localization_confidence", 0.65)
                ),
            )
            capabilities.detector = bridge
            capabilities.segmenter = bridge
        else:
            capabilities = build_capabilities(
                prefs,
                interrogation_overrides=_interrogation_overrides(
                    selection_request, processing_options
                ),
            )
        _check_cancelled(cancel_event)
        orchestrator = Orchestrator(
            capabilities=capabilities,
            output_dir=output_directory,
            output_mode=_output_mode(params),
            quality=str(prefs.get("quality_profile", "balanced")),
            bilateral_d=int(prefs.get("bilateral_filter_d", 9)),
            box_threshold=float(prefs.get("sam_box_threshold", 0.35)),
            text_threshold=float(prefs.get("sam_text_threshold", 0.25)),
            solid_masks=bool(prefs.get("solid_masks", False)),
            verify_objects=bool(prefs.get("verify_objects", False)),
            edge_refiner=build_edge_refiner(prefs),
            progress_callback=report_progress,
            # The batch path has always honoured a reviewed folder's guide; a
            # single image can carry the same local convention beside it.
            knowledge_pack=_resolve_knowledge_pack(preset_id, knowledge_pack_path),
        )
        # Keep legacy CWD-derived writes inside the run folder as a second
        # containment layer.  All required model paths have already been
        # resolved before this point.
        with contextlib.chdir(output_directory):
            result = orchestrator.process(
                staged_source,
                confirmed_labels or None,
                manual_detections=manual_detections or None,
            )
    _check_cancelled(cancel_event)
    if result.error:
        raise RuntimeError(result.error)

    layers = _layer_metadata(result, output_directory)
    outputs = _process_outputs(result, output_directory)
    _emit(
        request_id,
        "layers",
        f"Created {len(layers)} real local layer{'s' if len(layers) != 1 else ''}",
        fraction_completed=0.96,
        layers=layers,
        outputs=outputs,
    )
    for warning in result.warnings:
        _emit(request_id, "warning", warning, fraction_completed=0.96)
    _emit(
        request_id,
        "completed",
        "Local processing complete" if layers else "Processing completed without usable masks",
        fraction_completed=1.0,
        layers=layers,
        outputs=outputs,
    )


def _templates(request_id: str) -> None:
    """Report the batch templates saved in the local Python application.

    Read-only, like the preflight: it lists what is on disk and never writes,
    edits, or deletes a template.
    """
    templates = _available_templates()
    _emit(
        request_id,
        "completed",
        f"Found {len(templates)} local batch template{'s' if len(templates) != 1 else ''}",
        fraction_completed=1.0,
        templates=templates,
    )


def _run_operation(
    request: dict[str, Any],
    cancel_event: threading.Event,
) -> None:
    request_id = str(request["id"])
    try:
        method = request["method"]
        params = dict(request.get("params", {}))
        _emit(request_id, "started", f"Starting local {method}", fraction_completed=0.0)
        if method == "setupStatus":
            _setup_status(request_id)
        elif method == "templates":
            _templates(request_id)
        elif method == "scan":
            _scan(request_id, params, cancel_event)
        elif method == "process":
            _process(request_id, params, cancel_event)
        elif method == "batchStart":
            _batch_start(request_id, params, cancel_event)
        elif method == "batchResume":
            _batch_resume(request_id, params, cancel_event)
        elif method == "batchRetry":
            _batch_retry(request_id, params, cancel_event)
        else:
            raise ValueError(f"Unsupported method: {method}")
    except OperationCancelled:
        _emit(request_id, "cancelled", "Local operation cancelled")
    except BaseException as exc:
        if not is_operation_failure(exc):
            raise
        _emit(request_id, "failed", str(exc))
        traceback.print_exc(file=sys.stderr)


def _handle_cancel(command: dict[str, Any], active_id: str, cancel_event: threading.Event) -> None:
    command_id = _request_id_for_error(command)
    if command.get("version") != PROTOCOL_VERSION:
        _emit(command_id, "failed", f"Unsupported protocol version: {command.get('version')}")
        return
    target = str(dict(command.get("params", {})).get("requestID", ""))
    if target != active_id:
        _emit(command_id, "failed", "Cancellation request does not match the active operation.")
        return
    _emit(command_id, "started", "Cancelling local operation", fraction_completed=0.0)
    cancel_event.set()
    _emit(command_id, "completed", "Cancellation request accepted", fraction_completed=1.0)


def main() -> int:
    install_termination_handler()
    commands = CommandReader(sys.stdin.fileno())
    raw = commands.read_line()
    if not raw:
        return 0

    request: dict[str, Any] | None = None
    active_request_id = ""
    try:
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            raise ValueError("A local request must be a JSON object.")
        request = parsed
        _validate_initial_request(request)
        active_request_id = str(request["id"])
    except Exception as exc:
        _emit(_request_id_for_error(request), "failed", str(exc))
        traceback.print_exc(file=sys.stderr)
        return 0

    cancel_event = threading.Event()
    worker = threading.Thread(target=_run_operation, args=(request, cancel_event), daemon=True)
    worker.start()

    # The app keeps stdin open until it receives a terminal operation event, so
    # input that ends before then means the app is gone. Cancelling leaves a
    # batch resumable; carrying on would hold the GPU for nobody, and the next
    # event would hit a broken pipe and record a sound image as failed.
    while worker.is_alive():
        if commands.closed:
            cancel_event.set()
            worker.join()
            break
        command_raw = commands.poll_line(0.1)
        if not command_raw.strip():
            continue
        try:
            command = json.loads(command_raw)
            if command.get("method") == "cancel":
                _handle_cancel(command, active_request_id, cancel_event)
            else:
                _emit(
                    _request_id_for_error(command),
                    "failed",
                    "The helper accepts one local operation at a time.",
                )
        except Exception as exc:
            _emit("00000000-0000-0000-0000-000000000000", "failed", str(exc))
            traceback.print_exc(file=sys.stderr)

    worker.join()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
