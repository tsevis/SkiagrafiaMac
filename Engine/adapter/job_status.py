"""The statuses a native batch job can hold.

``StrEnum`` rather than a plain enum, matching the core's own
``core.state_manager.JobStatus``: a status read back from
``native-batch-state.json`` is an ordinary string, and it has to keep comparing
equal to the member that names it.
"""
from __future__ import annotations

from enum import StrEnum


class JobStatus(StrEnum):
    PENDING = "pending"
    RUNNING = "running"
    COMPLETE = "complete"
    FAILED = "failed"
    SKIPPED = "skipped"


# A job in one of these has finished, whatever the outcome: a run never starts
# it again, and a resume leaves it alone. Derived from the vocabulary above
# rather than spelled out a second time, because the way these two drift is for
# a status to be added to one and forgotten in the other.
TERMINAL_STATUSES = frozenset(
    {JobStatus.COMPLETE, JobStatus.FAILED, JobStatus.SKIPPED}
)
