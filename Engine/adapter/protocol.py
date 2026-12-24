"""JSON Lines envelope: version, event emission, and request validation."""
from __future__ import annotations

from typing import Any
import json
import sys
import threading

PROTOCOL_VERSION = "1"
_EMIT_LOCK = threading.Lock()


class OperationCancelled(RuntimeError):
    """Marks a cooperative cancellation without fabricating a failed result."""


def is_operation_failure(exc: BaseException) -> bool:
    """Whether an exception is a failed operation rather than the interpreter
    stopping. pyo3 raises a Rust panic (VTracer's, for one) as
    `PanicException`, which derives from BaseException and so slips past
    `except Exception`; it is matched by name because its module exists only
    once a pyo3 extension has loaded."""
    return isinstance(exc, Exception) or type(exc).__name__ == "PanicException"


def _emit(
    request_id: str,
    kind: str,
    message: str,
    *,
    fraction_completed: float | None = None,
    candidates: list[dict[str, Any]] | None = None,
    layers: list[dict[str, Any]] | None = None,
    outputs: dict[str, Any] | None = None,
    setup_status: dict[str, Any] | None = None,
    batch_status: dict[str, Any] | None = None,
    templates: list[dict[str, Any]] | None = None,
) -> None:
    event: dict[str, Any] = {
        "version": PROTOCOL_VERSION,
        "id": request_id,
        "kind": kind,
        "message": message,
        "fractionCompleted": fraction_completed,
        "candidates": candidates or [],
        "layers": layers or [],
    }
    if outputs is not None:
        event["outputs"] = outputs
    if setup_status is not None:
        event["setupStatus"] = setup_status
    if batch_status is not None:
        event["batchStatus"] = batch_status
    if templates is not None:
        event["templates"] = templates
    with _EMIT_LOCK:
        # Third-party ML dependencies are allowed to log to `sys.stdout`.
        # Protocol output must remain on the original process stdout even
        # while their chatter is redirected to stderr below.
        try:
            print(json.dumps(event), file=sys.__stdout__, flush=True)
        except BrokenPipeError as exc:
            # The app has gone. Any other error would be recorded against the
            # image in progress, and a resume skips a failed image.
            raise OperationCancelled("The application is no longer listening.") from exc


def _setup_component(
    component_id: str,
    title: str,
    state: str,
    detail: str,
    remediation: str | None = None,
) -> dict[str, Any]:
    return {
        "id": component_id,
        "title": title,
        "state": state,
        "detail": detail,
        "remediation": remediation,
    }


def _request_id_for_error(request: dict[str, Any] | None) -> str:
    if request and request.get("id"):
        return str(request["id"])
    return "00000000-0000-0000-0000-000000000000"


def _validate_initial_request(request: dict[str, Any]) -> None:
    if not request.get("id"):
        raise ValueError("Request is missing id")
    if request.get("version") != PROTOCOL_VERSION:
        raise ValueError(f"Unsupported protocol version: {request.get('version')}")
    if request.get("method") not in {"setupStatus", "templates", "scan", "process", "batchStart", "batchResume", "batchRetry"}:
        raise ValueError(f"Unsupported method: {request.get('method')}")
