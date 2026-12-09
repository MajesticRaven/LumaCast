#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# An absolute suite in /tmp can be shared with the macOS preferences service in background tests.
scratch="$(mktemp -d /tmp/lumacast-appearance.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/AppearanceChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" AppearanceChecks
binary="$app/Contents/MacOS/AppearanceChecks"
swiftc -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$root/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$root/Sources/TVStream/App/AppAppearance.swift" "$root/Tests/Integration/AppearanceChecks.swift" -o "$binary"

# Each invocation creates its own AppKit process and reopens the same temporary preference domain.
domain="$scratch/preferences"
"$binary" "$domain" absent dark light
"$binary" "$domain" light light system
"$binary" "$domain" system system dark
"$binary" "$domain" dark dark invalid
"$binary" "$domain" invalid dark done
echo 'PASS default dark, live AppKit overrides, persistence across launches, system inheritance and invalid preference recovery'
