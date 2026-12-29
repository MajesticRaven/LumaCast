#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d /tmp/lumacast-folder-browser.XXXXXX)"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/FolderBrowserChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" FolderBrowserChecks --media-tools
plutil -replace CFBundleIdentifier -string "local.lumacast.qa.FolderBrowserChecks.$(uuidgen)" "$app/Contents/Info.plist"
plutil -insert CFBundleShortVersionString -string "Test" "$app/Contents/Info.plist"
plutil -insert CFBundleVersion -string "35" "$app/Contents/Info.plist"
python3 "$root/scripts/build-info.py" "$app" "QA bundle"
binary="$app/Contents/MacOS/FolderBrowserChecks"
src="$root/Sources/TVStream"
sources=("$src"/{Diagnostics,Localization}/*.swift "$src"/Library/{,Monitoring/}*.swift "$src"/Media/*.swift "$src"/Networking/{HTTP,UPnP}/*.swift
    "$src"/Playback/*.swift "$src"/Views/*.swift "$src"/App/{AppAppearance,AppCommands,FileImport}.swift)
swiftc -whole-module-optimization -swift-version 5 -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "${sources[@]}" "$root/Tests/Integration/FolderBrowserChecks.swift" -o "$binary"
mkdir -p "$scratch/home" "$scratch/fixture" "$scratch/tmp"
printf '1\n00:00:00,000 --> 00:00:00,800\nTest line\n' > "$scratch/captions.srt"
"$app/Contents/Resources/Tools/ffmpeg" -v error -f lavfi -i 'color=size=48x32:rate=2:duration=1' -i "$scratch/captions.srt" \
    -map 0:v -map 1:s -map 1:s -map 1:s -map 1:s -map 1:s -c:v mpeg4 -c:s copy \
    -metadata:s:s:0 language=rus -disposition:s:0 default -metadata:s:s:1 language=rus -disposition:s:1 forced \
    -metadata:s:s:2 language=eng -disposition:s:2 0 -metadata:s:s:3 language=eng -disposition:s:3 0 \
    -disposition:s:4 0 "$scratch/fixture/Subtitle choices.mkv"
for episode in 1 2; do
    extra=rus
    if [[ "$episode" == 2 ]]; then extra=ukr; fi
    "$app/Contents/Resources/Tools/ffmpeg" -v error -f lavfi -i 'color=size=48x32:rate=2:duration=1' \
        -f lavfi -i 'sine=frequency=440:duration=1' -i "$scratch/captions.srt" \
        -map 0:v -map 1:a -map 1:a -map 2:s -map 2:s -c:v mpeg4 -c:a aac -c:s copy \
        -metadata:s:a:0 language=eng -metadata:s:a:1 language="$extra" \
        -metadata:s:s:0 language=rus -metadata:s:s:1 language="$extra" -metadata:s:s:1 title="Extra $episode" \
        "$scratch/fixture/Settings $episode.mkv"
done
HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp" "$binary" "$scratch/fixture"
