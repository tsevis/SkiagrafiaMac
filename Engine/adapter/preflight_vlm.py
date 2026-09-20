"""Read-only semantic VLM checks. Nothing here starts or contacts a model."""
from __future__ import annotations

from pathlib import Path
from typing import Any
from urllib.parse import urlparse
import ipaddress
import shutil

from .protocol import _setup_component


_LOCAL_VLM_FILES: dict[str, tuple[str, str, str]] = {
    "Qwen3-VL-8B-Instruct": (
        "Qwen--Qwen3-VL-8B-Instruct-GGUF",
        "Qwen3VL-8B-Instruct-Q4_K_M.gguf",
        "mmproj-Qwen3VL-8B-Instruct-Q8_0.gguf",
    ),
    "gemma-4-12B-it": (
        "ggml-org--gemma-4-12B-it-GGUF",
        "gemma-4-12B-it-Q4_K_M.gguf",
        "mmproj-gemma-4-12B-it-Q8_0.gguf",
    ),
}


def _local_vlm_pair(model: str, cache_directory: Path) -> tuple[Path, Path] | None:
    """Find the core's already-downloaded managed VLM pair without a launch."""
    specification = _LOCAL_VLM_FILES.get(model)
    if specification is None:
        return None
    repository, weights_name, projector_name = specification
    snapshots = cache_directory / f"models--{repository}" / "snapshots"
    try:
        candidates = sorted(snapshots.iterdir(), reverse=True)
    except OSError:
        return None
    for snapshot in candidates:
        weights, projector = snapshot / weights_name, snapshot / projector_name
        try:
            if all(path.is_file() and path.stat().st_size > 1_000_000 for path in (weights, projector)):
                return weights, projector
        except OSError:
            continue
    return None


def _local_llama_server() -> Path | None:
    binary = shutil.which("llama-server")
    if binary:
        return Path(binary)
    candidate = Path.home() / ".local" / "bin" / "llama-server"
    return candidate if candidate.is_file() else None


def _validate_loopback_vlm_endpoint(raw_endpoint: str) -> str:
    """Match the core's local-only VLM endpoint rules without connecting."""
    try:
        parsed = urlparse(raw_endpoint.strip())
        port = parsed.port
    except ValueError as exc:
        raise ValueError("The local VLM endpoint has an invalid port.") from exc
    if parsed.scheme not in {"http", "https"}:
        raise ValueError("The local VLM endpoint must use HTTP or HTTPS.")
    if not parsed.hostname or parsed.username or parsed.password:
        raise ValueError("The local VLM endpoint must not contain credentials.")
    if parsed.path not in {"", "/"} or parsed.query or parsed.fragment:
        raise ValueError("The local VLM endpoint must be a server root URL.")
    if port is not None and not 1 <= port <= 65_535:
        raise ValueError("The local VLM endpoint has an invalid port.")
    hostname = parsed.hostname.rstrip(".").lower()
    if hostname != "localhost":
        try:
            if not ipaddress.ip_address(hostname).is_loopback:
                raise ValueError("VLM services must use a loopback address.")
        except ValueError as exc:
            if str(exc) == "VLM services must use a loopback address.":
                raise
            raise ValueError("VLM services must use localhost or a loopback address.") from exc
    return parsed.geturl().rstrip("/")


def _vlm_component(
    preferences: dict[str, Any],
    *,
    cache_directory: Path | None = None,
    local_server_binary: Path | None = None,
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Describe the semantic VLM route without opening a socket or a model."""
    backend = str(preferences.get("vlm_backend", "ollama")).strip().lower()
    if backend == "local":
        primary = str(preferences.get("local_primary_model", "Qwen3-VL-8B-Instruct"))
        fallback = str(preferences.get("local_fallback_model", "gemma-4-12B-it"))
        cache = cache_directory or (Path.home() / ".cache" / "huggingface" / "hub")
        binary = local_server_binary if local_server_binary is not None else _local_llama_server()
        primary_pair = _local_vlm_pair(primary, cache)
        fallback_pair = _local_vlm_pair(fallback, cache)
        issues: list[dict[str, Any]] = []
        if binary is None:
            issues.append(
                {
                    "id": "vlm-local-server-missing",
                    "severity": "error",
                    "message": "The local managed VLM launcher (llama-server) was not found.",
                    "remediation": "Restore the existing local llama-server executable; setup does not install one.",
                }
            )
        if primary_pair is None:
            issues.append(
                {
                    "id": "vlm-local-primary-missing",
                    "severity": "error",
                    "message": f"The configured local primary VLM '{primary}' has no complete local weights/projector pair.",
                    "remediation": "Restore the existing local VLM files; setup does not download models.",
                }
            )
        if fallback != primary and fallback_pair is None:
            issues.append(
                {
                    "id": "vlm-local-fallback-missing",
                    "severity": "warning",
                    "message": f"The configured local fallback VLM '{fallback}' has no complete local weights/projector pair.",
                    "remediation": "Restore the existing local fallback files to retain semantic quality checks.",
                }
            )
        state = "error" if any(issue["severity"] == "error" for issue in issues) else "warning" if issues else "ready"
        detail = (
            f"Managed local llama.cpp; primary {primary}: {'ready' if primary_pair else 'missing'}; "
            f"fallback {fallback}: {'ready' if fallback_pair or fallback == primary else 'missing'}; "
            f"launcher: {binary or 'missing'}. No model process was started."
        )
        remediation = next((issue["remediation"] for issue in issues if issue["severity"] == "error"), None)
        return _setup_component("semantic-vlm", "Semantic VLM runtime", state, detail, remediation), issues

    endpoint_key = "ollama_url" if backend == "ollama" else "llamacpp_url"
    default_endpoint = "http://localhost:11434" if backend == "ollama" else "http://localhost:8080"
    if backend not in {"ollama", "llamacpp"}:
        remediation = "Choose local, Ollama, or llama.cpp in the local Python core preferences."
        return (
            _setup_component(
                "semantic-vlm",
                "Semantic VLM runtime",
                "error",
                f"Unsupported VLM backend: {backend or 'missing'}",
                remediation,
            ),
            [
                {
                    "id": "vlm-backend-unsupported",
                    "severity": "error",
                    "message": f"Unsupported local VLM backend: {backend or 'missing'}.",
                    "remediation": remediation,
                }
            ],
        )
    try:
        endpoint = _validate_loopback_vlm_endpoint(str(preferences.get(endpoint_key, default_endpoint)))
    except ValueError as exc:
        remediation = "Configure a loopback-only local VLM endpoint with no credentials or path."
        return (
            _setup_component("semantic-vlm", "Semantic VLM runtime", "error", str(exc), remediation),
            [
                {
                    "id": "vlm-endpoint-invalid",
                    "severity": "error",
                    "message": str(exc),
                    "remediation": remediation,
                }
            ],
        )
    return (
        _setup_component(
            "semantic-vlm",
            "Semantic VLM runtime",
            "warning",
            f"{backend} is configured at {endpoint}. Setup does not contact or start VLM services; Scan reports availability.",
        ),
        [
            {
                "id": "vlm-service-not-probed",
                "severity": "warning",
                "message": f"The configured local {backend} VLM service was not contacted during preflight.",
                "remediation": "Start the local service before Scan if it is not already running.",
            }
        ],
    )
