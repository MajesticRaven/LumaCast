#!/bin/sh
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/lumacast-series.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
swiftc -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-series-cache}" \
    "$project_dir/Sources/TVStream/Library/Monitoring"/*.swift "$project_dir/Sources/TVStream/Library/FileAccess.swift" "$project_dir/Tests/Integration/SeriesDirectoryChecks.swift" \
    -o "$scratch/SeriesDirectoryChecks"
TMPDIR="$scratch" "$scratch/SeriesDirectoryChecks"
