#!/bin/bash
set -euo pipefail
if [[ $# != 0 && ( $# != 2 || "$1" != --part || ! "${2:-}" =~ ^[12]$ ) ]]; then
    echo "Usage: $0 [--part 1|2]" >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/lumacast-sessions.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
app="$tmp/SessionChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" SessionChecks
binary="$app/Contents/MacOS/SessionChecks"
suite="$root/Tests/Integration"
sources=(
    "$root/Sources/TVStream/Diagnostics"/*.swift
    "$root/Sources/TVStream/Localization"/*.swift
    "$root/Sources/TVStream/Library/Monitoring"/*.swift
    "$root/Sources/TVStream/Library"/*.swift
    "$root/Sources/TVStream/Playback"/*.swift
    "$suite/MockRenderer.swift" "$suite/SessionChecks.swift" "$suite/FolderResumeChecks.swift" "$suite/PlaybackTransitionChecks.swift"
    "$suite/LegacyPreferencesChecks.swift" "$suite/PreparedReplayChecks.swift"
    "$suite/NextEpisodeChecks.swift" "$suite/ResumeRewindChecks.swift"
    "$suite/WatchedRuleChecks.swift" "$suite/SubtitlePreferenceChecks.swift"
    "$suite/ManualHistoryChecks.swift" "$suite/ManualRemovalChecks.swift" "$suite/LinkedRootRemovalChecks.swift"
)
swiftc -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" "${sources[@]}" -o "$binary"
mkdir -p "$tmp/home"
HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home" TMPDIR="$tmp" "$binary" "$@"
