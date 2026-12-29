#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-power.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/PowerChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" PowerChecks
binary="$app/Contents/MacOS/PowerChecks"
sources="$root/Sources/TVStream"
swiftc -swift-version 5 -D LUMACAST_MEDIA_TEST -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$sources/Diagnostics"/*.swift \
    "$sources/Localization/InterfaceLanguage.swift" \
    "$sources/App/LumaCastDelegate.swift" "$sources/App/AppAppearance.swift" \
    "$sources/Library"/*.swift "$sources/Library/Monitoring"/*.swift "$sources/Playback"/*.swift \
    "$sources/Media"/*.swift \
    "$sources/Networking/HTTP"/*.swift "$sources/Networking/UPnP"/*.swift \
    "$root/Tests/Integration/PowerChecks.swift" -o "$binary"

test_home="$scratch/home"
mkdir -p "$test_home/Library/Application Support" "$scratch/tmp"
HOME="$test_home" CFFIXED_USER_HOME="$test_home" TMPDIR="$scratch/tmp" "$binary"
