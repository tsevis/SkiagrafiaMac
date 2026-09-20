"""Explicit per-image human triage decisions and their validation."""
from __future__ import annotations

from pathlib import Path
from typing import Any

from .validation import _path_from_file_url


def _batch_triage_decisions(
    params: dict[str, Any],
    sources: list[Path],
    confirmed_labels: list[str],
) -> tuple[dict[Path, list[str]], dict[Path, dict[str, str]]]:
    """Validate explicit, per-image human exclusions and instance policies.

    A triage decision can only refer to an already reviewed source and an
    already confirmed global label.  It is a curator instruction, never an ML
    suggestion, and is persisted next to the isolated native batch state.
    """
    raw_decisions = params.get("triageDecisions", [])
    if not isinstance(raw_decisions, list):
        raise ValueError("triageDecisions must be an array")

    reviewed_sources = set(sources)
    exclusions_by_source: dict[Path, list[str]] = {}
    selections_by_source: dict[Path, dict[str, str]] = {}
    for index, raw_decision in enumerate(raw_decisions, start=1):
        if not isinstance(raw_decision, dict):
            raise ValueError(f"triageDecisions[{index}] must be an object")
        source = _path_from_file_url(
            str(raw_decision.get("sourceURL", "")),
            field=f"triageDecisions[{index}].sourceURL",
        )
        if source not in reviewed_sources:
            raise ValueError(f"triageDecisions[{index}].sourceURL is not a reviewed batch source")
        if source in exclusions_by_source:
            raise ValueError("triageDecisions must not repeat a source image")

        raw_labels = raw_decision.get("excludedLabels", [])
        if not isinstance(raw_labels, list):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must be an array of strings")
        labels = [str(label).strip() for label in raw_labels]
        if any(not label for label in labels):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must not contain empty labels")
        if len(set(labels)) != len(labels):
            raise ValueError(f"triageDecisions[{index}].excludedLabels must not contain duplicates")
        unknown = [label for label in labels if label not in confirmed_labels]
        if unknown:
            raise ValueError(
                f"triageDecisions[{index}].excludedLabels must be globally confirmed labels"
            )
        raw_policies = raw_decision.get("selectionPolicies", [])
        if not isinstance(raw_policies, list):
            raise ValueError(f"triageDecisions[{index}].selectionPolicies must be an array")
        selections: dict[str, str] = {}
        for policy_index, raw_policy in enumerate(raw_policies, start=1):
            if not isinstance(raw_policy, dict):
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies[{policy_index}] must be an object"
                )
            label = str(raw_policy.get("label", "")).strip()
            selection = str(raw_policy.get("selection", "")).strip()
            if not label or label not in confirmed_labels or label in labels:
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies must target an included globally confirmed label"
                )
            if selection not in {"all", "leftmost", "rightmost", "largest", "smallest"}:
                raise ValueError(
                    f"triageDecisions[{index}].selectionPolicies has an unsupported instance selection"
                )
            if label in selections:
                raise ValueError(f"triageDecisions[{index}].selectionPolicies must not repeat a label")
            selections[label] = selection
        exclusions_by_source[source] = labels
        selections_by_source[source] = selections
    return exclusions_by_source, selections_by_source


def _batch_job_triage(
    job: dict[str, Any], confirmed_labels: list[str]
) -> tuple[list[str], dict[str, str]]:
    """Return one job's retained labels and actual-instance selection rules."""
    raw_exclusions = job.get("excludedLabels", [])
    if not isinstance(raw_exclusions, list):
        raise RuntimeError("Local batch job has invalid per-image triage labels.")
    exclusions = [str(label).strip() for label in raw_exclusions]
    if (
        any(not label for label in exclusions)
        or len(set(exclusions)) != len(exclusions)
        or any(label not in confirmed_labels for label in exclusions)
    ):
        raise RuntimeError("Local batch job has invalid per-image triage labels.")
    raw_policies = job.get("selectionPolicies", [])
    if not isinstance(raw_policies, list):
        raise RuntimeError("Local batch job has invalid instance selection policies.")
    excluded = set(exclusions)
    selections: dict[str, str] = {}
    for raw_policy in raw_policies:
        if not isinstance(raw_policy, dict):
            raise RuntimeError("Local batch job has invalid instance selection policies.")
        label = str(raw_policy.get("label", "")).strip()
        selection = str(raw_policy.get("selection", "")).strip()
        if (
            not label
            or label not in confirmed_labels
            or label in excluded
            or selection not in {"all", "leftmost", "rightmost", "largest", "smallest"}
            or label in selections
        ):
            raise RuntimeError("Local batch job has invalid instance selection policies.")
        selections[label] = selection
    return [label for label in confirmed_labels if label not in excluded], selections


def _batch_job_labels(job: dict[str, Any], confirmed_labels: list[str]) -> list[str]:
    """Compatibility helper for contracts that only need the retained labels."""
    return _batch_job_triage(job, confirmed_labels)[0]
