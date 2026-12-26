"""Exercise EOF recovery with the real pipe and lock, without using IOKit."""
from pathlib import Path
import subprocess
import tempfile
import time
import unittest


class RecoveryTest(unittest.TestCase):
    def test_parent_exit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = Path(__file__).resolve().parents[1] / "Sources/LidSleep/Recovery.swift"
            text = source.read_text()
            directory = 'URL.applicationSupportDirectory.appendingPathComponent("LidSleep")'
            self.assertIn(directory, text)
            (root / "Recovery.swift").write_text(text.replace(directory, 'URL(fileURLWithPath: "' + tmp + '")'))
            (root / "main.swift").write_text("""
import Foundation
enum ClamshellControl {
    static func setLidSleepDisabled(_ disabled: Bool) -> Bool {
        precondition(!disabled)
        try! Data().write(to: URL(fileURLWithPath: "restored"))
        return true
    }
}
if CommandLine.arguments.contains("--recover-on-eof") { Recovery.watch(); exit(0) }
let lease = Recovery()
precondition(lease.acquire() && lease.arm())
if CommandLine.arguments.contains("--clean") {
    lease.disarm()
    lease.finish()
} else {
    _exit(42)
}
""")
            subprocess.run(["swiftc", "main.swift", "Recovery.swift", "-o", "check"], cwd=tmp, check=True)
            subprocess.run(["./check", "--clean"], cwd=tmp, check=True)
            time.sleep(0.3)
            self.assertFalse((root / "restored").exists())
            self.assertFalse((root / "takeover.pending").exists())
            self.assertEqual(subprocess.run(["./check"], cwd=tmp).returncode, 42)
            for _ in range(60):
                if (root / "restored").exists() and not (root / "takeover.pending").exists():
                    break
                time.sleep(0.05)
            self.assertTrue((root / "restored").exists())
            self.assertFalse((root / "takeover.pending").exists())


if __name__ == "__main__":
    unittest.main()
