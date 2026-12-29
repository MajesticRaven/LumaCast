#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-tool-lifecycle.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/ToolLifecycleChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" ToolLifecycleChecks --media-tools
media="$root/Sources/TVStream/Media"
binary="$app/Contents/MacOS/ToolLifecycleChecks"
swiftc -swift-version 5 -D LUMACAST_MEDIA_TEST -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$root/Sources/TVStream/Diagnostics"/*.swift \
    "$root/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$media"/*.swift "$root/Tests/Integration/ToolLifecycleChecks.swift" -o "$binary"
mkdir "$scratch/tmp"
TMPDIR="$scratch/tmp" "$binary" check "$scratch"
