#!/usr/bin/env python3
"""Create a relocatable arm64 FFmpeg/ffprobe payload from installed Homebrew kegs.

An already prepared Vendor/MediaTools directory is sufficient for subsequent
offline builds. No network requests or changes to the installed tools are made.
"""
import argparse
import json
import os
import re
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
    (notices/"media-libraries.txt").write_text("\n".join(sorted(p.name for p in libs.iterdir()))+"\n", encoding="utf-8")
    min_version = max(versions, key=lambda v: tuple(map(int, v.split("."))), default="13.0")
    (notices/"media-build.json").write_text(json.dumps({
        "architecture":"arm64", "minimumOSOfTools":min_version, "ffmpeg":run(str(next(iter(tool_sources))),"-version").splitlines()[0],
        "libraries":len(seen)-len(tool_sources)
    }, indent=2)+"\n", encoding="utf-8")
    (destination/".complete").write_text("1\n")
    print(f"Prepared {len(seen)} Mach-O files, {len(kegs)} component notices. Minimum macOS {min_version}.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path)
    dest = parser.parse_args().destination.resolve()
    if (dest/".complete").is_file():
        print(dest)
        return
    if dest.exists():
        raise SystemExit(f"Destination already exists and is incomplete: {dest}")
    dest.parent.mkdir(parents=True, exist_ok=True)
    temp = Path(tempfile.mkdtemp(prefix=dest.name+"-", dir=dest.parent))
    try:
        prepare(temp)
        temp.rename(dest)
    except Exception:
        shutil.rmtree(temp, ignore_errors=True)
        raise


if __name__ == "__main__":
    main()
