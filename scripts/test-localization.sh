#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# An absolute suite in /tmp is accessible to the macOS preferences service.
scratch="$(mktemp -d /tmp/lumacast-localization.XXXXXX)"
app="$scratch/LocalizationChecks.app"
binary="$app/Contents/MacOS/LocalizationChecks"
trap 'rm -rf "$scratch"' EXIT
"$root/scripts/make-test-bundle.sh" "$app" LocalizationChecks
plutil -replace CFBundleIdentifier -string "local.lumacast.qa.LocalizationChecks.$(uuidgen)" "$app/Contents/Info.plist"
swiftc -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$root/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$root/Tests/Integration/LocalizationChecks.swift" -o "$binary"

preferences="$scratch/preferences"
"$binary" "$preferences" check en -AppleLanguages '(ru)'
"$binary" "$preferences" save en ru
"$binary" "$preferences" check ru
"$binary" "$preferences" save ru en
"$binary" "$preferences" check en
"$binary" "$preferences" save en unsupported
"$binary" "$preferences" check en
echo 'PASS English default, both catalogs, formatted messages, stored choice across launches and invalid preference recovery'
