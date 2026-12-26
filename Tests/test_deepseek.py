"""Real DSH runner with a local, deterministic streaming model and isolated HOME."""
import http.server
import json
import sys
import shutil
import re
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
LABEL = "LidSleep Agent: DeepSeek Harness"


def workers():
    text = subprocess.check_output(["pmset", "-g", "assertions"], text=True)
    return {int(m[1]) for line in text.splitlines() if LABEL in line
            for m in [re.search(r"pid (\d+)\(", line)] if m}


class DeepSeekTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin" and shutil.which("dsh"), "requires macOS and dsh")
    def test_headless(self):
        owned = set()
        acquired = threading.Event()
        probe = ROOT / "build/LidSleep.app/Contents/MacOS/LidSleep"
        observed = []

        class Model(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                self.rfile.read(int(self.headers["Content-Length"]))
                for _ in range(20):
                    receipt = Path(tmp) / "Library/Application Support/LidSleep/last-deepseek-cli.json"
                    if receipt.exists():
                        host = json.loads(receipt.read_text())["pid"]
                        children = subprocess.run(["pgrep", "-P", str(host)], text=True, capture_output=True)
                        owned.update(workers().intersection(map(int, children.stdout.split())))
                        if owned:
                            acquired.set()
                            break
                    time.sleep(.1)
                if acquired.is_set() and probe.exists() and not observed:
                    observed.append(subprocess.check_output([str(probe), "--probe"], text=True, timeout=15))
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                for delta, reason in [({"role": "assistant", "content": "LIDSLEEP_OK"}, None), ({}, "stop")]:
                    chunk = dict(id="test", object="chat.completion.chunk", created=1, model="deepseek-v4-pro",
                                 choices=[dict(index=0, delta=delta, finish_reason=reason)])
                    try:
                        self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                    except (BrokenPipeError, ConnectionResetError):
                        return  # DSH can cancel a secondary title request.
                try:
                    self.wfile.write(b"data: [DONE]\n\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass

        with tempfile.TemporaryDirectory() as tmp, http.server.HTTPServer(("127.0.0.1", 0), Model) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                home = Path(tmp) / ".dsh"
                env = {key: val for key, val in os.environ.items() if key.lower().endswith("_proxy") or key == "PATH"}
                env.update(HOME=tmp, DSH_HOME=str(home), DEEPSEEK_API_KEY="local-test",
                           DEEPSEEK_BASE_URL=f"http://127.0.0.1:{server.server_port}", NO_PROXY="localhost,127.0.0.1",
                           no_proxy="localhost,127.0.0.1")
                def run(*args):
                    result = subprocess.run(["dsh", "--profile", "headless", *args], env=env, cwd=tmp,
                                            capture_output=True, text=True, timeout=25)
                    self.assertEqual(result.returncode, 0, result.stderr[-1800:])
                    return result.stdout
                run("--help")
                profile = home / "profiles/headless"
                install = [sys.executable, str(ROOT / "integrations/install-deepseek.py"), "headless"]
                for _ in range(2):
                    subprocess.run(install, env=env, cwd=tmp, check=True)
                self.assertIn("LIDSLEEP_OK", run("Reply only LIDSLEEP_OK. Do not use tools."))
                if probe.exists():
                    self.assertIn("持锁：DeepSeek Harness — " + LABEL, observed[0])
                subprocess.run(install + ["--remove"], env=env, cwd=tmp, check=True)
                self.assertNotIn("lidsleep", (profile / "cordis.patch.yml").read_text())
                self.assertTrue(acquired.is_set(), "no assertion during DSH request")
                for _ in range(20):
                    if not workers().intersection(owned):
                        break
                    time.sleep(.1)
                self.assertFalse(workers().intersection(owned), "assertion leaked after exit")
            finally:
                server.shutdown()


if __name__ == "__main__":
    unittest.main()
