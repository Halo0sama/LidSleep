import contextlib
import os
from pathlib import Path
import runpy
import tempfile
import unittest


class ActivityTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.a = runpy.run_path(str(Path(__file__).resolve().parents[1] / "integrations/agent-activity.py"))["hold"].__globals__
        self.key = self.a["session_key"]("zcode", "session")
        self.path = Path(temp.name) / (self.key + ".json")
        owner = self.a["process_info"](os.getpid()).identity
        self.a.update(STATE=Path(temp.name), hook_owner=lambda: owner,
                      inhibit_idle_sleep=lambda name: contextlib.nullcontext())
        self.a["write_state"](self.path, dict(owner=owner, worker=owner, generation="gen", turn="A"))

    def test_new_turn_during_log_read(self):
        checked = []

        def log_check(key, turn, logs):
            checked.append(turn)
            if turn == "A":
                self.a["mark"]("zcode", "start", dict(session_id="session", turn_id="B"))
            return True

        self.a["zcode_turn_ended"] = log_check
        self.a["hold"]("zcode", self.key, "gen")
        self.assertEqual(checked, ["A", "B"])
        self.assertFalse(self.path.exists())

    def test_late_stop_and_old_worker(self):
        self.a["mark"]("zcode", "stop", dict(session_id="session", turn_id="old"))
        self.a["hold"]("zcode", self.key, "old-generation")
        self.assertEqual(self.a["read_state"](self.path)["turn"], "A")


if __name__ == "__main__":
    unittest.main()
