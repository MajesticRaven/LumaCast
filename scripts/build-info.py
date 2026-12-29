"""Write source and media diagnostics inside the staged app before signing."""
import hashlib
import plistlib
import subprocess
import sys
import tempfile
from pathlib import Path


def version_header(name, output):
    """Read the first version line without borrowing tokens from later lines."""
    try:
        lines = output.decode("utf-8").splitlines()
    except UnicodeDecodeError:
        return None
    if not lines or not lines[0].replace("\t", " ").isprintable():
        return None
    fields = lines[0].split()
    if len(fields) < 3 or fields[:2] != [name, "version"]:
        return None
    return lines[0]


def version_label(name, output):
    header = version_header(name, output)
    if not header:
        raise SystemExit(f"Invalid embedded {name}")
    return " ".join(header.split()[:3])


def verify_release(contents):
    report = plistlib.loads((contents / "Resources" / "LumaCastBuild.plist").read_bytes())
    print(f"Source revision {report['revision']} · {report['state']} · {report['fingerprint']}")
    print("Media source", report["source"])
    runner = contents / "Helpers" / "LumaMediaRunner"
    for name in ("ffmpeg", "ffprobe"):
        tool = contents / "Resources" / "Tools" / name
        # Keep the owner pipe open while the runner works. A long version
        # banner must not block the child on a full stdout pipe.
        with tempfile.TemporaryFile() as output, subprocess.Popen(
            [runner, tool, "-version"], stdin=subprocess.PIPE, stdout=output
        ) as process:
            try:
                status = process.wait(timeout=60)
            except subprocess.TimeoutExpired:
                raise SystemExit(f"Failed to start bundled {name}")
            if status != 0:
                raise SystemExit(f"Failed to start bundled {name}")
            output.seek(0)
            if version_label(name, output.read()) != report[name]:
                raise SystemExit(f"Bundled {name} differs from the build report")
            print(report[name], report[name + "Arch"])


def source_info(root):
    digest = hashlib.sha256()
    paths = [root / "Config/Info.plist", root / "LumaCast.xcodeproj/project.pbxproj", root / "Package.swift"]
    for folder in ("Sources", "scripts"):
        paths.extend(path for path in (root / folder).rglob("*") if path.suffix in
                     {".swift", ".c", ".h", ".sh", ".py", ".xcstrings"} and not path.name.startswith("test-"))
    for path in sorted(paths):
        if path.is_file():
            digest.update(str(path.relative_to(root)).encode() + b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    revision = state = "unknown"
    if (root / ".git").exists():
        def git(*args):
            return subprocess.check_output(["git", *args], cwd=root, text=True,
                                           stderr=subprocess.DEVNULL, timeout=10).strip()
        try:
            revision = git("rev-parse", "--short=12", "HEAD")
            state = "dirty" if git("status", "--porcelain", "--untracked-files=normal") else "clean"
        except (OSError, subprocess.SubprocessError):
            pass
    return dict(revision=revision, state=state, fingerprint=digest.hexdigest()[:16])


def main():
    if sys.argv[1] == "--verify":
        verify_release(Path(sys.argv[2]))
        return
    resources = Path(sys.argv[1]) / "Contents" / "Resources"
    report = source_info(Path(__file__).resolve().parents[1])
    report["source"] = sys.argv[2]
    print("Media source", report["source"])
    for name in ("ffmpeg", "ffprobe"):
        tool = resources / "Tools" / name
        arch = subprocess.check_output(["lipo", "-archs", tool], text=True).strip()
        # Cold startup of a freshly staged FFmpeg dependency tree can exceed 15 seconds.
        if "arm64" not in arch.split():
            raise SystemExit(f"Invalid embedded {name}")
        report[name] = version_label(name, subprocess.check_output([tool, "-version"], timeout=60))
        report[name + "Arch"] = arch
        print(report[name], arch)
    (resources / "LumaCastBuild.plist").write_bytes(plistlib.dumps(report))


if __name__ == "__main__":
    main()
