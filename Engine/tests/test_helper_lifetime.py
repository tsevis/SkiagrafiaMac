"""The helper must not outlive the application that started it.

Each test runs the real ``main()`` in its own process, because what is under
test is process behaviour: end of input, a signal, and lines sharing a read.
"""
from __future__ import annotations

import json
import signal
import subprocess
import sys
import unittest
from pathlib import Path

_ENGINE_DIRECTORY = Path(__file__).resolve().parents[1]

# A scan that runs for 20 s unless it is cancelled, beside a stand-in for the
# core's managed llama-server when the test asks for one.
_HARNESS = """
import subprocess, sys, time, types
sys.path.insert(0, sys.argv[1])
import skiagrafia_engine as engine

class Child(subprocess.Popen):
    def wait(self, timeout=None):
        code = super().wait(timeout)
        time.sleep(0.3)  # room for the operation to react, as it can in life
        return code

class Server:
    process = None
    def start(self):
        # Its own output: holding the helper's would keep the test reading
        # until the server ended by itself, and then find it gone.
        self.process = Child(["/bin/sleep", "60"], stdout=subprocess.DEVNULL)
        engine._emit("server", "progress", str(self.process.pid))

def serve(server):
    # The core answers a dead server by starting its fallback model.
    while True:
        if server.process.poll() is not None:
            server.start()
        time.sleep(0.005)

def slow_scan(request_id, params, cancel_event):
    if params.get("managedServer"):
        module = types.ModuleType("models.local_vlm")
        module._SERVER = Server()
        sys.modules["models.local_vlm"] = module
        module._SERVER.start()
        serve(module._SERVER)
    for _ in range(200):
        engine._check_cancelled(cancel_event)
        time.sleep(0.1)

engine._scan = slow_scan
raise SystemExit(engine.main())
"""


def _line(identifier: str, method: str, **params: object) -> str:
    return json.dumps({"version": "1", "id": identifier, "method": method, "params": params}) + "\n"


class HelperLifetimeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.helper = subprocess.Popen(
            [sys.executable, "-c", _HARNESS, str(_ENGINE_DIRECTORY)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        self.addCleanup(self._discard_helper)

    def _discard_helper(self) -> None:
        self.helper.kill()
        self.helper.wait()
        for stream in (self.helper.stdin, self.helper.stdout):
            if stream is not None and not stream.closed:
                stream.close()

    def _send(self, text: str) -> None:
        assert self.helper.stdin is not None
        self.helper.stdin.write(text)
        self.helper.stdin.flush()

    def _next_event(self) -> dict[str, object]:
        assert self.helper.stdout is not None
        return json.loads(self.helper.stdout.readline())

    def test_the_operation_is_cancelled_when_the_application_goes_away(self) -> None:
        self._send(_line("a", "scan"))
        self.assertEqual(self._next_event()["kind"], "started")
        assert self.helper.stdin is not None
        self.helper.stdin.close()
        self.assertEqual(self._next_event()["kind"], "cancelled")
        self.assertEqual(self.helper.wait(timeout=5), 0)

    def test_a_cancel_sharing_a_read_with_its_request_is_honoured(self) -> None:
        self._send(_line("a", "scan") + _line("b", "cancel", requestID="a"))
        self.helper.wait(timeout=5)
        assert self.helper.stdout is not None
        events = [json.loads(line) for line in self.helper.stdout]
        self.assertIn(("a", "cancelled"), [(event["id"], event["kind"]) for event in events])

    def test_terminating_the_helper_stops_the_managed_vlm_server(self) -> None:
        self._send(_line("a", "scan", managedServer=True))
        self._next_event()
        server_pids = [str(self._next_event()["message"])]
        self.helper.send_signal(signal.SIGTERM)
        self.assertEqual(self.helper.wait(timeout=5), 128 + signal.SIGTERM)
        assert self.helper.stdout is not None
        server_pids += [str(json.loads(line)["message"]) for line in self.helper.stdout]
        for pid in server_pids:
            self.addCleanup(subprocess.run, ["/bin/kill", pid], stderr=subprocess.DEVNULL)
        alive = subprocess.run(["/bin/ps", "-p", ",".join(server_pids)], stdout=subprocess.DEVNULL)
        self.assertNotEqual(alive.returncode, 0, "a managed VLM server was left running")

    def test_an_event_nobody_can_read_is_a_cancellation_not_a_failure(self) -> None:
        # The batch records any other error as a failed image, which a resume
        # then skips, although the image was sound and the app had just quit.
        code = (
            "import sys; sys.path.insert(0, sys.argv[1])\n"
            "from adapter.protocol import OperationCancelled, _emit\n"
            "sys.stdin.readline()\n"
            "try: _emit('a', 'progress', 'x')\n"
            "except OperationCancelled: sys.stderr.write('cancelled')\n"
        )
        helper = subprocess.Popen(
            [sys.executable, "-c", code, str(_ENGINE_DIRECTORY)],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        assert helper.stdin is not None and helper.stdout is not None and helper.stderr is not None
        with helper.stdin, helper.stdout, helper.stderr:
            helper.stdout.close()
            helper.stdin.write("go\n")
            helper.stdin.flush()
            self.assertTrue(helper.stderr.read().startswith("cancelled"))
        helper.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
