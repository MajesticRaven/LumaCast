"""Focused native regression checks. Build Release before running packaging.
Set LUMACAST_BASELINE and LUMACAST_RELEASE to override the sibling paths.
"""
import json
import os
import plistlib
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest

SUITE = Path(__file__).resolve().parent
ROOT = SUITE.parents[1]
WORK = Path(os.environ.get("TMPDIR", tempfile.gettempdir())).resolve().parent


class AuditChecks(unittest.TestCase):
    def command(self, *args, **kwargs):
        result = subprocess.run(args, cwd=ROOT, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, **kwargs)
        if result.returncode:
            self.fail(f"{args[0]} exited {result.returncode}\n{result.stdout[-3000:]}")
        return result.stdout

    def native(self, name, cases, *, doubles=False, source=ROOT, baseline=False):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            app = work / "AuditChecks.app"
            bundle = [ROOT / "scripts/make-test-bundle.sh", app, "AuditChecks"]
            if not doubles:
                bundle.append("--media-tools")
            self.command(*bundle)
            binary = app / "Contents/MacOS/AuditChecks"
            directory = source / "Sources/TVStream"
            modules = ["Diagnostics", "Localization"]
            flags = ["-D", "AUDIT", "-D", "LUMACAST_MEDIA_TEST"]
            if name == "Metrics":
                flags.append("-O")
                if baseline:
                    flags.extend(["-D", "BASELINE"])
            inputs = [SUITE / "AuditSupport.swift", SUITE / f"Audit{name}.swift"]
            if name != "Encoding":
                modules += ["Library", "Library/Monitoring", "Playback"]
            if doubles:
                inputs += [SUITE / "MockRenderer.swift", SUITE / "SessionChecks.swift"]
            else:
                modules += ["Media"]
                if name != "Encoding":
                    modules += ["Networking/HTTP", "Networking/UPnP"]
                    inputs += [directory / "App/LumaCastDelegate.swift", directory / "App/AppAppearance.swift"]
            if name == "Persistence":
                modules.append("Views")
                inputs += [directory / "App/AppCommands.swift", directory / "App/FileImport.swift"]
            for module in modules:
                inputs.extend(sorted((directory / module).glob("*.swift")))
            if name == "Metrics":
                inputs.remove(directory / "Library/FileAccess.swift")
            cache = os.environ.get("CLANG_MODULE_CACHE_PATH", Path(tempfile.gettempdir()) / "lumacast-swift-cache")
            diagnostics = self.command("swiftc", "-whole-module-optimization", "-swift-version", "5",
                                       "-module-cache-path", cache, *flags, *inputs, "-o", binary)
            if diagnostics:
                print(diagnostics[:1200], flush=True)
            home = work / "home"
            (home / "Library/Application Support").mkdir(parents=True)
            scratch = work / "fixtures"
            scratch.mkdir()
            env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(scratch))
            output = self.command(binary, scratch, SUITE / "Fixtures/dv8.mkv", env=env)
            print(output.strip(), flush=True)
            self.assertNotRegex(output, r"(?im)^(SKIP|FAIL)")
            self.assertCountEqual([line.split()[1] for line in output.splitlines() if line.startswith("PASS ")],
                                  [f"LC-{key:02}" for key in cases])
            return output

    def test_folder_browser(self):
        output = self.command(ROOT / "scripts/test-folder-browser.sh")
        self.assertNotRegex(output, r"(?i)accessibilitySetValue|\bSKIP\b")
        passes = [line for line in output.splitlines() if line.startswith("PASS ")]
        self.assertEqual(len(passes), 5, output[-1000:])
        print("\n".join(passes), flush=True)

    def test_persistence(self):
        self.native("Persistence", range(2, 7))

    def test_playback(self):
        self.native("Playback", [1, 7, 8, 11], doubles=True)

    def test_library(self):
        self.native("Library", [9, 10, 12, 13, 16, 17])

    def test_encoding(self):
        self.native("Encoding", [14, 15])

    def test_folders(self):
        self.native("Folders", [18, 19, 20], doubles=True)

    def test_metrics(self):
        base = Path(os.environ.get("LUMACAST_BASELINE", WORK / "baseline"))
        self.assertTrue((base / "Sources/TVStream").is_dir())
        self.assertFalse(base.samefile(ROOT))
        for label, source in [("BASE", base), ("CANDIDATE", ROOT)]:
            print(label, "Swift -O, local synthetic files, stubbed track reads", flush=True)
            self.native("Metrics", [12, 13, 19, 20], doubles=True, source=source, baseline=source == base)

    def test_packaging(self):
        app = Path(os.environ.get("LUMACAST_RELEASE", WORK / "release/LumaCast.app"))
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        self.assertGreater(int(info["CFBundleVersion"]), 34)
        self.command("codesign", "--verify", "--deep", "--strict", app)
        release = self.diagnostics(app)
        if (ROOT / ".git").exists():
            self.assertEqual(release["revision"], self.command("git", "rev-parse", "--short=12", "HEAD").strip())
            state = "dirty" if self.command("git", "status", "--porcelain").strip() else "clean"
            self.assertEqual(release["state"], state)
        self.assertRegex(release["fingerprint"], "^[0-9a-f]{16}$")
        print("Release", info["CFBundleVersion"], release["state"], release["revision"], release["fingerprint"],
              release["source"], release["ffmpeg"], release["ffprobe"], release["ffmpegArch"], flush=True)
        self.check_payload(app)

    def check_payload(self, app):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scripts = root / "scripts"
            scripts.mkdir()
            for script in ["build-media-runner.sh", "build-info.py", "prepare-media-tools.py", "embed-tools.sh"]:
                shutil.copy2(ROOT / "scripts" / script, scripts)
            shutil.copytree(ROOT / "Sources/MediaRunner", root / "Sources/MediaRunner")
            (root / "Prebuilt").mkdir()
            (root / "Prebuilt/LumaCast.app").symlink_to(app, target_is_directory=True)
            env = dict(os.environ)
            for key in ["LUMACAST_REFRESH_MEDIA_TOOLS", "LUMACAST_MEDIA_PAYLOAD"]:
                env.pop(key, None)

            def embed(name, expected, **settings):
                staged = root / (name + ".app")
                self.command(scripts / "embed-tools.sh", staged, env={**env, **settings})
                report = self.diagnostics(staged)
                self.assertEqual(report["source"], expected)
                return report

            first = embed("fallback", "Prebuilt")
            self.assertEqual((first["revision"], first["state"]), ("unknown", "unknown"))
            variant = root / "Sources/Example.swift"
            variant.write_text("let variant = 1\n")
            second = embed("variant", "Prebuilt")
            self.assertNotEqual(first["fingerprint"], second["fingerprint"])
            self.assertEqual(first["ffmpeg"], second["ffmpeg"])
            print("PASS LC-21 built diagnostics, no-Git fallback, distinct source fingerprints", flush=True)

            # Real signed arm64 executables with controlled version output.
            # The cache and all staged bundles are disposable.
            programs = root / "bin"
            programs.mkdir()
            env["PATH"] = str(programs) + os.pathsep + env["PATH"]

            library = programs / "libfixture.dylib"
            dependency = root / "fixture.c"

            def tools(version, marker, *, shared=True):
                dependency.write_text("int fixture(void) { return " + str(marker) + "; }\n")
                if shared:
                    self.command("xcrun", "clang", "-arch", "arm64", "-dynamiclib", dependency, "-o", library)
                fixture = root / "version.c"
                for tool in ["ffmpeg", "ffprobe"]:
                    # Source and staged executables can report different builds.
                    fixture.write_text(f"""#include <stdio.h>
#include <string.h>
int fixture(void);
int main(int argc, char **argv) {{
    const char *version = strstr(argv[0], "/bin/{tool}") ? "source" : "{version}";
    printf("{tool} version %s %d\\n", version, fixture());
    return 0;
}}
""")
                    self.command("xcrun", "clang", "-arch", "arm64", fixture, library if shared else dependency,
                                 "-o", programs / tool)

            cache = root / ".build/MediaTools"
            prepare = scripts / "prepare-media-tools.py"

            def fault(action, refresh):
                # Fault a single filesystem operation inside the disposable CLI.
                inject = """
import runpy, sys
from unittest.mock import patch
action = sys.argv.pop(1)
sys.argv.pop(0)
target = 'shutil.copyfile' if action == 'stage' else 'ctypes.CDLL'
with patch(target) as dependency:
    call = dependency if action == 'stage' else dependency.return_value.renamex_np
    call.side_effect = PermissionError(13, 'fixture denied')
    runpy.run_path(sys.argv[0], run_name='__main__')
"""
                command = ["python3", "-c", inject, action, prepare]
                if refresh:
                    command.append("--refresh")
                result = subprocess.run([*command, cache], env=env, text=True, capture_output=True)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stderr.splitlines()[-1], f"Cannot {action} media tools: fixture denied")
                self.assertEqual(list(cache.parent.glob(cache.name + "-*")), [])

            tools("old", 1)
            for action in ["stage", "publish"]:
                fault(action, refresh=False)
                self.assertFalse(cache.exists())
            self.command("python3", prepare, cache, env=env)
            old = shutil.copytree(cache, root / "old")
            tools("new", 2)
            self.command("python3", prepare, cache, env=env)
            override = embed("override", "LUMACAST_MEDIA_PAYLOAD", LUMACAST_MEDIA_PAYLOAD=str(cache))
            self.assertEqual(override["ffmpeg"], "ffmpeg version old")
            self.assertEqual(override["ffprobe"], "ffprobe version old")
            (root / "Vendor").mkdir()
            (root / "Vendor/MediaTools").symlink_to(cache, target_is_directory=True)
            vendor = embed("vendor", "Vendor/MediaTools")
            self.assertEqual(vendor["ffmpeg"], "ffmpeg version old")
            refreshed = embed("refresh", "Homebrew (refresh)", LUMACAST_REFRESH_MEDIA_TOOLS="1")
            self.assertEqual(refreshed["ffprobe"], "ffprobe version new")
            with self.subTest(payload="incremental"):
                self.check_incremental(root, env, embed, old, shutil.copytree(cache, root / "new"))

            def payload(directory=cache):
                return {p.relative_to(directory): p.read_bytes() for p in directory.rglob("*") if p.is_file()}

            saved = payload()
            self.assertIn(Path(".complete"), saved)
            (programs / "ffprobe").write_bytes(b"bad staging input")
            failed = subprocess.run(["python3", prepare, "--refresh", cache], env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(failed.returncode, 1)
            self.assertEqual(failed.stdout.splitlines()[-1], "Cannot stage media tools: codesign failed for ffprobe")
            self.assertEqual(payload(), saved)
            recovered = embed("recovered", "Vendor/MediaTools")
            self.assertEqual(recovered["ffprobe"], "ffprobe version new")
            tools("latest", 3)
            for action in ["stage", "publish"]:
                fault(action, refresh=True)
                self.assertEqual(payload(), saved)
            self.command("python3", prepare, "--refresh", cache, env=env)
            latest = embed("retried", "Vendor/MediaTools")
            for name in ["ffmpeg", "ffprobe"]:
                self.assertEqual(latest[name], name + " version latest")
            committed = payload()
            self.assertNotEqual(committed, saved)
            self.command("python3", prepare, cache, env=env)
            self.assertEqual(payload(), committed)
            print("PASS LC-22 Prebuilt, override, Vendor, cache hit, explicit refresh, failed refresh preserves bytes", flush=True)

            # Only the first line is used by diagnostics and the release launcher.
            version = "7.1.1-local"
            tools(version, 4)
            self.assertEqual(self.command(programs / "ffmpeg", "-version"), "ffmpeg version source 4\n")
            app = root / "retried.app"
            verify = ["python3", scripts / "build-info.py", "--verify", app / "Contents"]

            def reject_release(name, replacement, diagnostic):
                tool = app / "Contents/Resources/Tools" / name
                original = tool.rename(root / "held")
                try:
                    shutil.copy2(replacement, tool)
                    before = payload(app)
                    result = subprocess.run(verify, capture_output=True, text=True)
                    self.assertEqual(payload(app), before)
                    self.assertEqual((result.returncode, result.stderr.strip()), (1, diagnostic))
                finally:
                    original.replace(tool)
                self.command(*verify)

            for name in ("ffmpeg", "ffprobe"):
                for case, output in [("empty", ""), ("missing-version", f'puts("{name} version \\n42");')]:
                    with self.subTest(tool=name, banner=case):
                        target = shutil.copytree(cache, root / f"{case}-{name}")
                        source = root / "banner.c"
                        source.write_text("#include <stdio.h>\nint main(void) { " + output + " return 0; }\n")
                        bad = root / "bad"
                        self.command("xcrun", "clang", "-arch", "arm64", source, "-o", bad)
                        direct = shutil.copytree(cache, root / f"direct-{case}-{name}")
                        shutil.copy2(bad, direct / "Tools" / name)
                        saved_app = payload(app)
                        rejected = subprocess.run([scripts / "embed-tools.sh", app], capture_output=True, text=True,
                                                  env={**env, "LUMACAST_MEDIA_PAYLOAD": str(direct)})
                        self.assertEqual(payload(app), saved_app)
                        original = (programs / name).rename(root / "good")
                        try:
                            shutil.copy2(bad, programs / name)
                            failure = subprocess.run(["python3", prepare, "--refresh", target], env=env,
                                                     capture_output=True, text=True)
                        finally:
                            original.replace(programs / name)
                        unchanged = payload(target) == committed
                        self.command("python3", prepare, "--refresh", target, env=env)
                        repaired = embed("retried", "LUMACAST_MEDIA_PAYLOAD", LUMACAST_MEDIA_PAYLOAD=str(target))
                        metadata = json.loads((app / "Contents/Resources/ThirdParty/media-build.json").read_bytes())
                        self.assertEqual(metadata["ffmpeg"], f"ffmpeg version {version} 4")
                        for tool in ("ffmpeg", "ffprobe"):
                            self.assertEqual(repaired[tool], f"{tool} version {version}")
                        self.assertEqual((failure.returncode, failure.stderr.strip(), unchanged,
                                          rejected.returncode, rejected.stderr.strip()),
                                         (1, f"Cannot stage media tools: Invalid staged {name}", True,
                                          1, f"Invalid embedded {name}"))
                        reject_release(name, bad, f"Invalid embedded {name}")
                with self.subTest(tool=name, banner="different-version"):
                    reject_release(name, cache / "Tools" / name, f"Bundled {name} differs from the build report")
            tools("solo", 4, shared=False)
            solo = root / "solo"
            self.command("python3", prepare, solo, env=env)
            self.assertEqual(list((solo / "Frameworks").iterdir()), [])
            manifest = solo / "ThirdParty/media-libraries.txt"
            # A complete cache created by earlier builds contains one newline for zero dylibs.
            for kind, data in [("prepared", manifest.read_bytes()), ("empty", b""), ("legacy", b"\n")]:
                with self.subTest(payload=kind):
                    manifest.write_bytes(data)
                    embed("retried", "Vendor/MediaTools")
                    report = embed("retried", "LUMACAST_MEDIA_PAYLOAD", LUMACAST_MEDIA_PAYLOAD=str(solo))
                    for tool in ("ffmpeg", "ffprobe"):
                        self.assertEqual(report[tool], f"{tool} version solo")
                    self.assertFalse((root / "retried.app/Contents/Frameworks/libfixture.dylib").exists())

    def check_incremental(self, root, env, embed, old, new):
        manifest = Path("ThirdParty/media-libraries.txt")
        library = Path("Frameworks/libfixture.dylib")
        obsolete = Path("Frameworks/libobsolete.dylib")
        notice = Path("ThirdParty/license.txt")
        selected = [Path("Tools/ffmpeg"), Path("Tools/ffprobe"), library, notice]
        shutil.copy2(old / library, old / obsolete)
        with (old / manifest).open("a") as entries:
            entries.write(obsolete.name + "\n")
        for payload in [old, new]:
            (payload / notice).write_text(payload.name)
            for path in selected:
                os.utime(payload / path, (1700000000, 1700000000))
        for path in selected:
            before, after = old / path, new / path
            self.assertEqual(before.stat().st_size, after.stat().st_size, path)
            self.assertEqual(before.stat().st_mtime_ns, after.stat().st_mtime_ns, path)
            self.assertNotEqual(before.read_bytes(), after.read_bytes(), path)

        def publish(name, payload, marker):
            report = embed(name, "LUMACAST_MEDIA_PAYLOAD", LUMACAST_MEDIA_PAYLOAD=str(payload))
            contents = root / (name + ".app") / "Contents"
            for tool in ("ffmpeg", "ffprobe"):
                version = f"{tool} version {payload.name}"
                self.assertEqual(report[tool], version)
                self.assertEqual(self.command(contents / "Resources/Tools" / tool, "-version"), f"{version} {marker}\n")
            self.command("codesign", "--verify", "--strict", contents / library)
            for path in [*selected, manifest]:
                base = contents if path.parent.name == "Frameworks" else contents / "Resources"
                self.assertEqual((base / path).read_bytes(), (payload / path).read_bytes(), path)
            self.assertEqual((contents / obsolete).exists(), payload == old)
            return report

        expected = publish("fresh", new, 2)
        app = root / "incremental.app"
        contents = app / "Contents"
        publish("incremental", old, 1)
        unrelated = [contents / path for path in ("Resources/Tools/other", "Resources/ThirdParty/other",
                                                   "Frameworks/libother.dylib")]
        for path in unrelated:
            path.write_bytes(b"keep")

        def retry():
            self.assertEqual(publish("incremental", new, 2), expected)
            for path in unrelated:
                self.assertEqual(path.read_bytes(), b"keep", path)

        def snapshot():
            return {p.relative_to(app): (p.stat().st_mode, p.read_bytes()) for p in app.rglob("*") if p.is_file()}

        retry()
        for fault in ("wrong-tool", "invalid-entry", "blank-entry", "missing-manifest"):
            publish("incremental", old, 1)
            saved = snapshot()
            damaged = shutil.copytree(new, root / fault)
            if fault == "wrong-tool":
                shutil.copy2(damaged / "Tools/ffmpeg", damaged / "Tools/ffprobe")
                diagnostic = "Invalid embedded ffprobe"
            elif fault in ("invalid-entry", "blank-entry"):
                entry = "../libother.dylib" if fault == "invalid-entry" else "\n"
                (damaged / manifest).write_text(library.name + "\n" + entry)
                diagnostic = "Invalid media payload entry"
            else:
                (damaged / manifest).unlink()
                diagnostic = "Missing media payload manifest"
            failure = subprocess.run([root / "scripts/embed-tools.sh", app], capture_output=True, text=True,
                                     env={**env, "LC_ALL": "C", "LUMACAST_MEDIA_PAYLOAD": str(damaged)})
            self.assertEqual(snapshot(), saved)
            retry()
            self.assertEqual(failure.returncode, 1, (fault, failure.stderr))
            self.assertEqual(failure.stderr.strip(), diagnostic)
        print("PASS LC-22 incremental tools, library and notice match fresh bytes, invalid staging and manifest leave prior app intact before retry", flush=True)

    def diagnostics(self, app):
        resources = app / "Contents/Resources"
        report = plistlib.loads((resources / "LumaCastBuild.plist").read_bytes())
        for name in ["ffmpeg", "ffprobe"]:
            executable = resources / "Tools" / name
            self.command("codesign", "--verify", "--strict", executable)
            version = self.command(executable, "-version").splitlines()[0].split()[:3]
            self.assertEqual(version[:2], [name, "version"])
            self.assertEqual(report[name], " ".join(version))
            arch = self.command("lipo", "-archs", executable).strip()
            self.assertIn("arm64", arch.split())
            self.assertEqual(report[name + "Arch"], arch)
        return report
