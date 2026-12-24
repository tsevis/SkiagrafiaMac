"""How the helper listens to the application, and how it goes away with it."""
from __future__ import annotations

import contextlib
import os
import select
import signal
import subprocess
import sys
from types import FrameType

_READ_SIZE = 65_536
_SERVER_STOP_SECONDS = 2.0


class CommandReader:
    """Lines from a file descriptor, without losing any to a hidden buffer.

    ``select`` reports on the descriptor while ``sys.stdin.readline`` may
    already hold the next line in its own buffer, so a cancel that arrived
    together with the request was never seen. Buffering here keeps the two in
    agreement.
    """

    def __init__(self, descriptor: int) -> None:
        self._descriptor = descriptor
        self._pending = b""
        self.closed = False

    def read_line(self) -> str:
        """Block for one line. Empty only when the input ended first."""
        while b"\n" not in self._pending and not self.closed:
            self._fill()
        return self._take_line()

    def poll_line(self, timeout: float) -> str:
        """One line if it arrives within ``timeout`` seconds, else empty."""
        if b"\n" not in self._pending and not self.closed:
            readable, _, _ = select.select([self._descriptor], [], [], timeout)
            if readable:
                self._fill()
        return self._take_line() if b"\n" in self._pending else ""

    def _fill(self) -> None:
        chunk = os.read(self._descriptor, _READ_SIZE)
        if chunk:
            self._pending += chunk
        else:
            self.closed = True

    def _take_line(self) -> str:
        line, _, self._pending = self._pending.partition(b"\n")
        return line.decode("utf-8", errors="replace")


def _stop_managed_vlm_server() -> None:
    """Stop the core's managed ``llama-server``, if this process started one.

    The core stops it from an ``atexit`` hook, which first waits for the lock
    an inference in progress is holding. A helper being terminated has no time
    for that, and one killed by the signal's default action never runs the
    hook, so the server stayed behind with its model in memory.
    """
    manager = getattr(sys.modules.get("models.local_vlm"), "_SERVER", None)
    if manager is None:
        return
    # The interrupted operation reads a dead server as a reason to start its
    # fallback model, and it keeps running while this waits.
    manager.start = _refuse_to_start
    server = getattr(manager, "process", None)
    if server is None:
        return
    with contextlib.suppress(OSError):
        server.terminate()
        try:
            server.wait(timeout=_SERVER_STOP_SECONDS)
        except subprocess.TimeoutExpired:
            server.kill()


def _refuse_to_start(*_arguments: object, **_options: object) -> str:
    raise RuntimeError("The helper is shutting down.")


def _exit_on_termination(signum: int, _frame: FrameType | None) -> None:
    try:
        _stop_managed_vlm_server()
    finally:
        # Not SystemExit: that would run the hook described above, and give
        # the interrupted operation time to start a fallback server.
        os._exit(128 + signum)


def install_termination_handler() -> None:
    signal.signal(signal.SIGTERM, _exit_on_termination)
