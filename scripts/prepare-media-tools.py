#!/usr/bin/env python3
"""Create a relocatable arm64 FFmpeg/ffprobe payload from installed Homebrew kegs.

An already prepared Vendor/MediaTools directory is sufficient for subsequent
offline builds. No network requests or changes to the installed tools are made.
"""
import argparse
import ctypes
import json
import os
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
from collections import deque
from pathlib import Path


def run(*args):
    return subprocess.check_output(args, text=True).strip()


def require_program(name):
    result = shutil.which(name)
    if not result:
        # Xcode launched from Finder may omit Homebrew from PATH.
        result = shutil.which(name, path="/opt/homebrew/bin")
    if not result:
        raise SystemExit(f"Cannot find {name}. Install FFmpeg with `brew install ffmpeg` or set LUMACAST_MEDIA_PAYLOAD.")
    return Path(result).resolve()


def command_tool(name):
    return run("xcrun", "--find", name)


def system_path(value):
    return value.startswith(("/usr/lib/", "/System/Library/", "/Library/Apple/System/Library/"))


def load_commands(otool, binary):
    dump = run(otool, "-arch", "arm64", "-l", str(binary))
    rpaths, links = [], []
    minos = None
    for block in re.split(r'(?m)^Load command [0-9]+\s*$', dump):
        kind = re.search(r"(?m)^\s*cmd (\S+)\s*$", block)
        if not kind:
            continue
        kind = kind[1]
        if kind == "LC_RPATH":
            rpaths.append(re.search(r"\bpath (.+?) \(offset", block)[1])
        elif kind in {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB"}:
            links.append(re.search(r"\bname (.+?) \(offset", block)[1])
        elif kind == "LC_BUILD_VERSION":
            match = re.search(r"(?m)^\s*minos ([\d.]+)", block)
            if match:
                minos = match[1]
    return rpaths, links, minos


def resolve_link(original, owner, rpaths):
    value = original.replace("@loader_path", str(owner.parent))
    if value.startswith("@rpath/"):
        suffix = value[len("@rpath/"):]
        paths = [Path(p.replace("@loader_path", str(owner.parent))) / suffix for p in rpaths]
        paths.extend((owner.parent / suffix, owner.parent.parent / "lib" / suffix))
    elif value.startswith("@executable_path/"):
        paths = [owner.parent / value[len("@executable_path/"):]]
    else:
        paths = [Path(value)]
    for path in paths:
        if path.is_absolute() and path.is_file():
            return path.resolve()
    raise RuntimeError(f"Cannot resolve dependency {original} from {owner}")


def copy_keg_provenance(kegs, notices):
    packages = []
    for keg in sorted(kegs):
        key = f"{keg.parent.name}-{keg.name}"
        folder = notices / key
        folder.mkdir()
        files = set()
        for mask in ("COPYING*", "LICENSE*", "LICENCE*", "NOTICE*", "COPYRIGHT*", "AUTHORS*",
                     ".brew/*.rb", "sbom.spdx.json"):
            files.update(p for p in keg.glob(mask) if p.is_file())
        doc = keg / "share" / "doc"
        if doc.is_dir():
            files.update(p for p in doc.rglob("*") if p.is_file() and
                         re.match(r"^(COPYING|LICENSE|LICENCE|NOTICE|COPYRIGHT)", p.name, re.I))
        for path in sorted(files):
            # Relative file paths preserve multiple license texts with identical names.
            copy = folder / path.relative_to(keg)
            copy.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, copy)
        packages.append(key)
    (notices / "COMPONENTS.txt").write_text(
        "LumaCast uses FFmpeg and ffprobe as separate, unmodified media utilities. "
        "The executable and library load paths were relocated for this app bundle. "
        "Per-component directories include the texts and Homebrew formulae supplied "
        "by the local installation, including upstream source URLs, checksums and patches. "
        "The preparation and relocation steps are in scripts/prepare-media-tools.py.\n\n"
        + "\n".join(packages) + "\n", encoding="utf-8")


def prepare(destination):
    tool_sources = {require_program(name): name for name in ("ffmpeg", "ffprobe")}
    otool, editor = command_tool("otool"), command_tool("install_name_tool")
    pending = deque(tool_sources)
    graph, versions = {}, []
    while pending:
        path = pending.popleft()
        if path in graph:
            continue
        rpaths, links, minos = load_commands(otool, path)
        if minos:
            versions.append(minos)
        edges = {}
        for link in links:
            if system_path(link):
                continue
            child = resolve_link(link, path, rpaths)
            edges[link] = child
            pending.append(child)
        graph[path] = edges
    binaries = destination/"Tools"
    libs = destination/"Frameworks"
    notices = destination/"ThirdParty"
    for folder in (binaries, libs, notices):
        folder.mkdir()
    seen, kegs = set(), set()
    for source, dependencies in graph.items():
        tool = source in tool_sources
        target = binaries/tool_sources[source] if tool else libs/source.name
        if target in seen:
            raise RuntimeError(f"Duplicate target name: {target}")
        seen.add(target)
        shutil.copyfile(source, target)
        target.chmod(0o755)
        args = [] if tool else ["-id", "@rpath/"+target.name]
        prefix = "@loader_path/../../Frameworks/" if tool else "@loader_path/"
        for old, child in dependencies.items():
            args.extend(("-change", old, prefix+child.name))
        if args:
            subprocess.run([editor, *args, str(target)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", str(target)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        for ancestor in source.parents:
            if (ancestor/".brew").is_dir():
                kegs.add(ancestor)
                break
    copy_keg_provenance(kegs, notices)
    (notices/"media-libraries.txt").write_text("".join(f"{p.name}\n" for p in sorted(libs.iterdir())), encoding="utf-8")
    min_version = max(versions, key=lambda v: tuple(map(int, v.split("."))), default="13.0")
    # Validate in the final relative loader layout before advertising a complete cache.
    version_header = runpy.run_path(str(Path(__file__).with_name("build-info.py")))["version_header"]
    headers = {}
    with tempfile.TemporaryDirectory(dir=destination) as scratch:
        contents = Path(scratch)
        (contents / "Frameworks").symlink_to(libs, target_is_directory=True)
        tools = contents / "Resources" / "Tools"
        shutil.copytree(binaries, tools)
        for name in ("ffmpeg", "ffprobe"):
            tool = tools / name
            subprocess.run(["codesign", "--verify", "--strict", tool], check=True)
            subprocess.run(["lipo", tool, "-verify_arch", "arm64"], check=True)
            headers[name] = version_header(name, subprocess.check_output([tool, "-version"], timeout=60))
            if not headers[name]:
                raise RuntimeError(f"Invalid staged {name}")
    (notices/"media-build.json").write_text(json.dumps({
        "architecture": "arm64", "minimumOSOfTools": min_version, "ffmpeg": headers["ffmpeg"],
        "libraries": len(seen)-len(tool_sources)
    }, indent=2)+"\n", encoding="utf-8")
    (destination/".complete").write_text("1\n")
    print(f"Prepared {len(seen)} Mach-O files, {len(kegs)} component notices. Minimum macOS {min_version}.", flush=True)


def publish(staged, destination, refresh):
    # Darwin renamex_np preserves a complete old payload at staged on refresh.
    # Refuse to overwrite a cache created concurrently during initial staging.
    rename_swap, rename_excl = 2, 4
    libc = ctypes.CDLL(None, use_errno=True)
    flags = rename_swap if refresh else rename_excl
    if libc.renamex_np(os.fsencode(staged), os.fsencode(destination), flags) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--refresh", action="store_true", help="Replace a complete cache after validating the new tools")
    args = parser.parse_args()
    if args.destination.is_symlink():
        raise SystemExit("Media cache must be a directory")
    dest = args.destination.resolve()
    complete = (dest/".complete").is_file()
    if complete and not args.refresh:
        print(dest)
        return
    if dest.exists() and not complete:
        raise SystemExit(f"Destination already exists and is incomplete: {dest}")
    temp = None
    action = "stage"
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
        temp = Path(tempfile.mkdtemp(prefix=dest.name+"-", dir=dest.parent))
        prepare(temp)
        action = "publish"
        publish(temp, dest, complete)
    except subprocess.SubprocessError as error:
        command = Path(error.cmd[0]).name
        tool = next((Path(arg).name for arg in error.cmd if Path(arg).name in ("ffmpeg", "ffprobe")), None)
        target = f" for {tool}" if tool and tool != command else ""
        raise SystemExit(f"Cannot {action} media tools: {command} failed{target}") from error
    except (OSError, RuntimeError) as error:
        reason = error.strerror if isinstance(error, OSError) else str(error)
        raise SystemExit(f"Cannot {action} media tools: {reason}") from error
    finally:
        if temp is not None and temp.exists():
            shutil.rmtree(temp, ignore_errors=True)


if __name__ == "__main__":
    main()
