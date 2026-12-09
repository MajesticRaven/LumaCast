#!/bin/bash
# Xcode Run Script: "${SRCROOT}/scripts/embed-tools.sh" "${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?Pass the destination .app path}"
case "$app" in *.app) ;; *) echo "Expected an .app bundle path" >&2; exit 1;; esac

"$root/scripts/build-media-runner.sh" "$app"

sources_from_payload() {
  tools="$1/Tools"
  frameworks="$1/Frameworks"
  notices="$1/ThirdParty"
}

sources_from_app() {
  local candidate="$1"
  local plist="$candidate/Contents/Info.plist"
  [[ -f "$plist" && -x "$candidate/Contents/Resources/Tools/ffprobe" && -x "$candidate/Contents/Resources/Tools/ffmpeg" ]] || return 1
  local identifier
  identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$plist" 2>/dev/null)" || return 1
  [[ "$identifier" == "local.lumacast.player" ]] || return 1
  if [[ -d "$app" && "$app" -ef "$candidate" ]]; then exit 0; fi
  tools="$candidate/Contents/Resources/Tools"
  # Built app Frameworks can also contain Swift/runtime pieces. Copy only the
  # FFmpeg dependency names from the Embedded media payload manifest.
  frameworks="$candidate/Contents/Frameworks"
  notices="$candidate/Contents/Resources/ThirdParty"
  [[ -f "$notices/media-libraries.txt" ]]
}

if [[ -n "${LUMACAST_MEDIA_PAYLOAD:-}" ]]; then
  sources_from_payload "$LUMACAST_MEDIA_PAYLOAD"
elif [[ -x "$root/Vendor/MediaTools/Tools/ffprobe" ]]; then
  sources_from_payload "$root/Vendor/MediaTools"
elif sources_from_app "$root/Prebuilt/LumaCast.app"; then
  :
elif sources_from_app "/Applications/LumaCast.app"; then
  :
else
  payload="$root/.build/MediaTools"
  if [[ ! -f "$payload/.complete" ]]; then
    python3 "$root/scripts/prepare-media-tools.py" "$payload"
  fi
  sources_from_payload "$payload"
fi
for tool in ffmpeg ffprobe; do
  [[ -x "$tools/$tool" ]] || { echo "Missing media utility: $tools/$tool" >&2; exit 1; }
done
resources="$app/Contents/Resources"
mkdir -p "$resources/Tools" "$resources/ThirdParty" "$app/Contents/Frameworks"
/usr/bin/rsync -a "$tools/ffmpeg" "$tools/ffprobe" "$resources/Tools/"
/usr/bin/rsync -a "$notices/" "$resources/ThirdParty/"
while IFS= read -r dylib; do
  [[ "$dylib" == *.dylib && "$dylib" != */* && "$dylib" != .* ]] || { echo "Invalid media payload entry" >&2; exit 1; }
done < "$notices/media-libraries.txt"
/usr/bin/rsync -a --files-from="$notices/media-libraries.txt" "$frameworks/" "$app/Contents/Frameworks/"
