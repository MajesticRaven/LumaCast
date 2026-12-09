#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-queue.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
app="$tmp/QueueChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" QueueChecks
binary="$app/Contents/MacOS/QueueChecks"
swiftc -swift-version 5 -module-cache-path "${TMPDIR:-/tmp}/lumacast-queue-cache" \
    "$root/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$root/Sources/TVStream/Views/"{EpisodeListState,QueueTable}.swift "$root/Tests/Integration/QueueChecks.swift" -o "$binary"
TMPDIR="$tmp" "$binary"
