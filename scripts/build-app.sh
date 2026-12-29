#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${1:-$root/dist}"
mkdir -p "$output"
output="$(cd "$output" && pwd -P)"
destination="$output/LumaCast.app"
derived="${LUMACAST_DERIVED_DATA:-$root/.build/Xcode}"

if [[ -e "$destination" || -L "$destination" ]]; then
    identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$destination/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -L "$destination" || "$identifier" != "local.lumacast.player" ]]; then
        echo "В папке назначения уже существует другой объект LumaCast.app." >&2
        exit 1
    fi
fi

xcodebuild -project "$root/LumaCast.xcodeproj" -scheme LumaCast -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" build

# Stage on the destination volume so a failed rebuild leaves the working app intact.
stage="$(mktemp -d "$output/.lumacast-release.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/LumaCast.app"
/usr/bin/ditto "$derived/Build/Products/Release/LumaCast.app" "$bundle"
/usr/bin/codesign --verify --deep --strict "$bundle"
python3 "$root/scripts/build-info.py" --verify "$bundle/Contents"
if [[ -d "$destination" ]]; then
    python3 - "$bundle" "$destination" <<'PY'
import ctypes
import os
import sys

# Darwin renamex_np with RENAME_SWAP atomically exchanges the two bundles.
libc = ctypes.CDLL(None, use_errno=True)
if libc.renamex_np(os.fsencode(sys.argv[1]), os.fsencode(sys.argv[2]), 2) != 0:
    code = ctypes.get_errno()
    raise OSError(code, os.strerror(code))
PY
else
    mv "$bundle" "$destination"
fi
echo "$destination"
