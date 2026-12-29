#!/bin/sh
# Add --require-network on a host that must run live localhost checks.
set -eu
project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/lumacast-http.XXXXXX")
trap 'rm -rf "$scratch_dir"' EXIT
app="$scratch_dir/HTTPChecks.app"
"$project_dir/scripts/make-test-bundle.sh" "$app" HTTPChecks --media-tools
binary="$app/Contents/MacOS/HTTPChecks"
swiftc -parse-as-library -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-http-module-cache}" \
    "$project_dir/Sources/TVStream/Diagnostics"/*.swift \
    "$project_dir/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$project_dir/Sources/TVStream/Networking/HTTP"/*.swift "$project_dir/Sources/TVStream/Media"/*.swift \
    "$project_dir/Tests/Integration/HTTPChecks.swift" -o "$binary"
for mode in vbr cbr; do
    muxrate=0
    if [ "$mode" = cbr ]; then muxrate=2000000; fi
    "$app/Contents/Resources/Tools/ffmpeg" -v error -f lavfi -i testsrc2=size=160x120:rate=25 -t 30 \
        -c:v mpeg2video -g 25 -bf 0 -sc_threshold 1000000000 -threads 1 -muxrate "$muxrate" -f mpegts "$scratch_dir/$mode.ts"
done
"$app/Contents/Resources/Tools/ffmpeg" -v error -i "$scratch_dir/vbr.ts" -map 0 -c copy -mpegts_m2ts_mode 1 "$scratch_dir/disc.m2ts"
"$app/Contents/Resources/Tools/ffmpeg" -v error -f lavfi -i testsrc2=size=160x120:rate=25 -t 57 \
    -c:v libx264 -preset ultrafast -g 500 -keyint_min 500 -sc_threshold 0 -bf 0 -threads 1 -f mpegts "$scratch_dir/long-gop.ts"
"$app/Contents/Resources/Tools/ffmpeg" -v error -i "$scratch_dir/long-gop.ts" -map 0 -c copy -mpegts_m2ts_mode 1 "$scratch_dir/long-gop.m2ts"
LUMACAST_TEST_TS_DIR="$scratch_dir" TMPDIR="$scratch_dir" "$binary" "$@"
