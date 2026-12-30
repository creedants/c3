import runpy
import unittest
from pathlib import Path
from unittest.mock import patch

cli = runpy.run_path(str(Path(__file__).resolve().parents[1] / "c3-alert"))


class Alerts(unittest.TestCase):
    def test_transitions(self):
        row = dict(threadId="a", latestRunId="one", title="private", status="running")
        state = lambda **kw: cli["snapshot"]([row | kw])
        changes = cli["changes"]
        pending = state(waitingForInput=True)
        self.assertEqual(changes(None, pending), set())
        self.assertEqual(changes(state(), pending), {"waiting"})
        self.assertEqual(changes(pending, pending), set())
        self.assertEqual(changes(pending, state(status="completed")), {"done"})
        self.assertEqual(changes(state(), state(status="failed")), {"failed"})
        self.assertEqual(state(parentThreadId="parent"), {})
        self.assertNotIn("private", str(pending))

    @patch("http.client.HTTPSConnection")
    def test_generic_push(self, https):
        conn = https.return_value
        conn.getresponse.return_value.status = 200
        cli["forward"]("a" * 32)
        method, path, body, headers = conn.request.call_args.args
        self.assertEqual(body, b"Open C3 to review your desktop.")
        self.assertEqual(headers["Click"], "c3remote://alerts")
        self.assertEqual(headers["Cache"], "no")
