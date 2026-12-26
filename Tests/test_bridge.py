import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "integrations/agent-activity.py"


@unittest.skipUnless(sys.platform == "darwin", "macOS assertions")
class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.label = "Harness test " + str(os.getpid())

    def check(self, count):
        for _ in range(40):
            text = subprocess.check_output(["pmset", "-g", "assertions"], text=True)
            actual = text.count("LidSleep Agent: " + self.label)
            if actual == count:
                return
            time.sleep(.05)
        self.fail(f"Expected {count} assertions, got {actual}")

    def test_hooks(self):
        with tempfile.TemporaryDirectory() as tmp:
            def hook(action, session, turn):
                subprocess.run([sys.executable, str(SCRIPT), "hook", self.label, action], check=True,
                               env=dict(os.environ, LIDSLEEP_ACTIVITY_DIR=tmp), capture_output=True,
                               input=json.dumps(dict(session=session, turn=turn)), text=True)
            hook("start", "one", "A")
            hook("start", "one", "B")
            hook("stop", "one", "A")
            self.check(1)
            hook("start", "two", "C")
            self.check(2)
            hook("end", "two", "C")
            self.check(1)
            hook("stop", "one", "B")
            self.check(0)

    def test_host_exit(self):
        code = """import {createActivity} from './integrations/bridge.mjs';
        createActivity(process.argv[1]).set('one',true); setInterval(()=>{},1000)"""
        proc = subprocess.Popen(["node", "--input-type=module", "-e", code, self.label], cwd=ROOT)
        try:
            self.check(1)
        finally:
            proc.kill()
            proc.wait(timeout=4)
        self.check(0)
