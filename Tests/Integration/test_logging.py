"""Exercise the native logger and its callers in a disposable app and home."""
from datetime import datetime
import errno
import os
import re
from pathlib import Path
import subprocess
import tempfile
import unittest

SUITE = Path(__file__).resolve().parent
ROOT = SUITE.parents[1]


SESSION = "INFO session.start version=4.3.2 build=123"
LIMIT = 262_144


class LoggingChecks(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        app = Path(tmp.name) / "LoggingChecks.app"
        cls.binary = app / "Contents/MacOS/LoggingChecks"
        subprocess.run([ROOT / "scripts/make-test-bundle.sh", app, "LoggingChecks"], check=True)
        for key, value in [("CFBundleShortVersionString", "4.3.2"), ("CFBundleVersion", "123")]:
            subprocess.run(["plutil", "-insert", key, "-string", value, app / "Contents/Info.plist"], check=True)
        subprocess.run([ROOT / "scripts/build-media-runner.sh", app], check=True)
        src = ROOT / "Sources/TVStream"
        modules = ["Diagnostics", "Localization", "Library", "Library/Monitoring", "Playback",
                   "Media", "Networking/HTTP", "Networking/UPnP"]
        files = [path for module in modules for path in sorted((src / module).glob("*.swift"))]
        cache = os.environ.get("CLANG_MODULE_CACHE_PATH", Path(tempfile.gettempdir()) / "lumacast-swift-cache")
        subprocess.run(["swiftc", "-whole-module-optimization", "-swift-version", "5", "-module-cache-path", cache,
                        "-D", "UPNP_CONTRACT_TEST", "-D", "LUMACAST_MEDIA_TEST", *files,
                        src / "App/LumaCastDelegate.swift", src / "App/AppAppearance.swift",
                        SUITE / "LoggingChecks.swift", "-o", cls.binary], check=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name).resolve()
        (self.home / "Library/Application Support").mkdir(parents=True)
        self.log = self.home / "Library/Logs/LumaCast/errors.log"

    def invoke(self, mode, expected=0):
        env = dict(os.environ, HOME=str(self.home), CFFIXED_USER_HOME=str(self.home), TMPDIR=str(self.home))
        result = subprocess.run([self.binary, self.home, mode], env=env, timeout=30,
                                stdout=subprocess.PIPE, text=True)
        self.assertEqual(result.returncode, 0, result.stdout)
        if mode != "launch":
            self.assertEqual(result.stdout.strip(), f"errno {expected}")

    def lines(self, prefix=b""):
        data = self.log.read_bytes()
        self.assertTrue(data.startswith(prefix))
        self.assertTrue(data.endswith(b"\n"))
        events = []
        for line in data[len(prefix):].decode().splitlines():
            stamp, event = line.split(" ", 1)
            self.assertRegex(stamp, r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z$")
            datetime.fromisoformat(stamp[:-1])
            events.append(event)
        return events

    def test_owner_launch_concurrent_writes_and_termination(self):
        self.invoke("launch")
        events = self.lines()
        self.assertEqual(events[0], SESSION)
        self.assertCountEqual(events[1:], [f"ERROR test.parallel code={i} Source.swift:42" for i in range(256)])
        self.assertEqual(self.log.parent.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.log.stat().st_mode & 0o777, 0o600)
        self.reopen()

    def reopen(self):
        before = self.log.read_bytes()
        self.invoke("session")
        self.assertEqual(self.lines(before), [SESSION])
        self.assertEqual(list(self.log.parent.iterdir()), [self.log])

    def test_size_and_whole_line_boundaries(self):
        self.invoke("session")
        line_size = self.log.stat().st_size
        for delta, cut in [(-1, 0), (0, 0), (1, -1), (1, 0), (1, 1)]:
            with self.subTest(delta=delta, cut=cut):
                size = LIMIT - line_size + delta
                last = "новая\n".encode()
                middle = b"b" * (size // 2 + cut - len(last) - 1) + b"\n"
                first = b"a" * (size - len(last) - len(middle) - 1) + b"\n"
                old = first + middle + last
                self.log.write_bytes(old)
                self.invoke("session")
                retained = old if delta <= 0 else (middle + last if cut <= 0 else last)
                self.assertEqual(self.lines(retained), [SESSION])
                self.assertEqual(self.log.stat().st_size, len(retained) + line_size)
                if delta > 0:
                    self.reopen()

    def check_recovery(self, denied, retained):
        denied.chmod(0o400 if denied == self.log else 0o500)
        try:
            self.invoke("recover")
        finally:
            self.log.parent.chmod(0o700)
        self.assertEqual(self.lines(retained), ["ERROR test.retry Retry.swift:7"])
        self.reopen()

    def test_failure_rollback_retry_and_restart(self):
        folder = self.log.parent
        folder.mkdir(parents=True, mode=0o700)
        tail = b"b" * (LIMIT // 2 - 1) + b"\n"
        for operation, before, retained in [
            ("create", None, b""),
            ("append", b"earlier\n", b"earlier\n"),
            ("rollover", b"a" * (LIMIT // 2 - 1) + b"\n" + tail, tail),
        ]:
            with self.subTest(operation=operation):
                self.log.unlink(missing_ok=True)
                if before is not None:
                    self.log.write_bytes(before)
                self.check_recovery(self.log if operation == "append" else folder, retained)

    def test_short_write_rollback_retry_and_restart(self):
        self.log.parent.mkdir(parents=True, mode=0o700)
        # A rollback by truncation can itself fail above the imposed 48-byte limit.
        earlier = b"a" * 61 + b"\n"
        tail = b"b" * (LIMIT // 2 - 1) + b"\n"
        for operation, before, retained in [
            ("create", None, b""),
            ("append", earlier, earlier),
            ("rollover", b"a" * (LIMIT // 2 - 1) + b"\n" + tail, tail),
        ]:
            with self.subTest(operation=operation):
                self.log.unlink(missing_ok=True)
                if before is not None:
                    self.log.write_bytes(before)
                self.invoke("short-write")
                self.assertEqual(self.lines(retained), ["ERROR test.retry Retry.swift:7"])
                self.reopen()

    def test_incomplete_last_line(self):
        self.log.parent.mkdir(parents=True, mode=0o700)
        fragment = b"cut:\xe2\x82"
        # The line "x" falls outside the original last half, even though
        # removing the fragment before measuring would put it inside.
        first = b"a" * (LIMIT // 2 - 3) + b"\nx\n"
        tail = b"b" * (LIMIT // 2 - len(fragment) - 1) + b"\n"
        for operation, before, retained, denied in [
            ("no complete lines", fragment, b"", self.log),
            ("append", "новая\npartial".encode(), "новая\n".encode(), self.log.parent),
            ("rollover", first + tail + fragment, tail, self.log.parent),
        ]:
            with self.subTest(operation=operation):
                self.log.write_bytes(before)
                self.invoke("session")
                self.assertEqual(self.lines(retained), [SESSION])
                self.reopen()

                self.log.write_bytes(before)
                self.check_recovery(denied, retained)

    def test_linked_destinations(self):
        folder = self.log.parent
        folder.mkdir(parents=True, mode=0o700)
        target = self.home / "unrelated"
        target.write_bytes(b"untouched")
        for link, error in [(os.symlink, errno.ELOOP), (os.link, errno.EPERM)]:
            with self.subTest(link=link.__name__):
                self.log.unlink(missing_ok=True)
                link(target, self.log)
                self.invoke("session", error)
                self.assertTrue(self.log.samefile(target))
                self.assertEqual(target.read_bytes(), b"untouched")
                self.log.unlink()
                self.invoke("session")
                self.assertEqual(self.lines(), [SESSION])

    def test_linked_directory(self):
        target = self.home / "other"
        target.mkdir()
        self.log.parent.parent.mkdir(parents=True)
        self.log.parent.symlink_to(target)
        self.invoke("session", errno.ENOTDIR)
        self.assertEqual(list(target.iterdir()), [])
        self.assertTrue(self.log.parent.is_symlink())
        self.log.parent.unlink()
        self.invoke("session")
        self.assertEqual(self.lines(), [SESSION])

    def test_linked_ancestors(self):
        self.log.parent.mkdir(parents=True)
        target = self.home / "other"
        for directory in [self.home / "Library/Logs", self.home / "Library"]:
            with self.subTest(directory=directory.name):
                self.log.write_bytes(b"untouched\n")
                directory.rename(target)
                directory.symlink_to(target)
                try:
                    self.invoke("session", errno.ENOTDIR)
                    self.assertTrue(directory.is_symlink())
                    self.assertEqual((target / self.log.relative_to(directory)).read_bytes(), b"untouched\n")
                finally:
                    directory.unlink()
                    target.rename(directory)
                self.assertEqual(self.log.read_bytes(), b"untouched\n")
                self.reopen()

    def test_callers_privacy_and_recovery(self):
        self.invoke("callers")
        events = self.lines()
        self.assertEqual(events[0], SESSION)
        self.assertEqual(len(events), 9, events)
        for event, expected in zip(events[1:], [
            "media.tool.missing MediaWorkspace",
            "media.inspect code=1 PlayerStore+Queue",
            "playback.start code=714 PlaybackControls",
            "playback.failure code=714 LoggingChecks",
            "playback.failure code=-999 LoggingChecks",
            "media.tool.exit code=23 ToolCommand",
            "library.save code=513 LibraryPersistence",
            "http.read code=1 HTTPWorker",
        ]):
            self.assertRegex(event, "^ERROR " + re.escape(expected) + r"\.swift:[1-9]\d*$")
