#!/bin/bash
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/stream-upnp.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT
app="$test_dir/UPnPChecks.app"
"$project_dir/scripts/make-test-bundle.sh" "$app" UPnPChecks
binary="$app/Contents/MacOS/UPnPChecks"
swiftc -swift-version 5 -D UPNP_CONTRACT_TEST -module-cache-path "${TVSTREAM_SWIFT_CACHE:-${TMPDIR:-/tmp}/stream-swift-cache}" \
  "$project_dir/Sources/TVStream/Localization/InterfaceLanguage.swift" \
  "$project_dir/Sources/TVStream/Networking/UPnP"/*.swift "$project_dir/Tests/Integration/UPnPChecks.swift" -o "$binary"
TMPDIR="$test_dir" "$binary" "$@"
