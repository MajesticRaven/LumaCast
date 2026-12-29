"""Manual transport controls against a local renderer in a disposable home."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SUITE = Path(__file__).resolve().parent
ROOT = SUITE.parents[1]


class SkipChecks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        app = Path(tmp.name) / "SkipChecks.app"
        cls.binary = app / "Contents/MacOS/SkipChecks"
        subprocess.run([ROOT / "scripts/make-test-bundle.sh", app, "SkipChecks"], check=True)
        src = ROOT / "Sources/TVStream"
        modules = ["Diagnostics", "Localization", "Library", "Library/Monitoring", "Playback"]
        files = [path for module in modules for path in sorted((src / module).glob("*.swift"))]
        cache = os.environ.get("CLANG_MODULE_CACHE_PATH", Path(tempfile.gettempdir()) / "lumacast-swift-cache")
        subprocess.run(["swiftc", "-whole-module-optimization", "-swift-version", "5", "-module-cache-path", cache,
                        "-D", "AUDIT", *files, SUITE / "SessionChecks.swift", SUITE / "MockRenderer.swift",
                        SUITE / "AuditSupport.swift", SUITE / "SkipChecks.swift", "-o", cls.binary], check=True)

    def check_case(self, name, *, interruptions=0, timeouts=0):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp).resolve()
            (home / "Library/Application Support").mkdir(parents=True)
            env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home))
            result = subprocess.run([self.binary, home, name], env=env, timeout=20,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn(f"PASS {name}", result.stdout.splitlines())
            events = (home / "Library/Logs/LumaCast/errors.log").read_text()
            self.assertEqual(events.count("ERROR playback.interrupted-preparation "), interruptions)
            self.assertEqual(events.count("ERROR playback.skip.timeout "), timeouts)

    def test_pending_navigation(self):
        for case in ["rapid", "reverse", "direct-previous", "direct-next"]:
            with self.subTest(case=case):
                self.check_case(case)

    def test_interruption_and_retry(self):
        for case in ["missing", "prepare", "load", "play"]:
            with self.subTest(case=case):
                self.check_case(case, interruptions=1)

    def test_return_to_active_stream(self):
        for case in ["refill", "zero-playing", "zero-buffering", "zero-paused", "zero-paused-failure"]:
            with self.subTest(case=case):
                self.check_case(case)

    def test_return_requires_healthy_owned_stream(self):
        for case in ["foreign", "decoder-error", "pending-seek"]:
            with self.subTest(case=case):
                self.check_case(case)

    def test_timeout_and_retry(self):
        for case in ["silent", "after-interactive", "idle"]:
            with self.subTest(case=case):
                self.check_case(case, timeouts=1)

    def test_deadline_exclusions(self):
        for case in ["before", "stop", "cancel", "superseded", "takeover", "switched"]:
            with self.subTest(case=case):
                self.check_case(case)
