#!/bin/bash
# Xcode Run Script: "${SRCROOT}/scripts/embed-tools.sh" "${TARGET_BUILD_DIR}/${WRAPPER_NAME}"
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?Pass the destination .app path}"
case "$app" in *.app) ;; *) echo "Expected an .app bundle path" >&2; exit 1;; esac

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

if [[ "${LUMACAST_REFRESH_MEDIA_TOOLS:-0}" == 1 ]]; then
  source_name="Homebrew (refresh)"
  python3 "$root/scripts/prepare-media-tools.py" --refresh "$root/.build/MediaTools"
  sources_from_payload "$root/.build/MediaTools"
elif [[ -n "${LUMACAST_MEDIA_PAYLOAD:-}" ]]; then
  source_name="LUMACAST_MEDIA_PAYLOAD"
  sources_from_payload "$LUMACAST_MEDIA_PAYLOAD"
elif [[ -x "$root/Vendor/MediaTools/Tools/ffprobe" ]]; then
  source_name="Vendor/MediaTools"
  sources_from_payload "$root/Vendor/MediaTools"
elif sources_from_app "$root/Prebuilt/LumaCast.app"; then
  source_name="Prebuilt"
elif sources_from_app "/Applications/LumaCast.app"; then
  source_name="Applications"
else
  source_name="MediaTools cache"
  payload="$root/.build/MediaTools"
  if [[ ! -f "$payload/.complete" ]]; then
    source_name="Homebrew"
    python3 "$root/scripts/prepare-media-tools.py" "$payload"
  fi
  sources_from_payload "$payload"
fi
for tool in ffmpeg ffprobe; do
  [[ -x "$tools/$tool" ]] || { echo "Missing media utility: $tools/$tool" >&2; exit 1; }
done
manifest="$notices/media-libraries.txt"
[[ -f "$manifest" ]] || { echo "Missing media payload manifest" >&2; exit 1; }

valid_library() {
  [[ "$1" == *.dylib && "$1" != */* && "$1" != .* ]]
}

# Verify the selected payload in isolation. An old library in DerivedData
# must not mask a missing dependency or survive a failed replacement as new.
stage="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-embed.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
"$root/scripts/build-media-runner.sh" "$stage"
resources="$stage/Contents/Resources"
mkdir -p "$resources/Tools" "$resources/ThirdParty" "$stage/Contents/Frameworks"
while IFS= read -r dylib || [[ -n "$dylib" ]]; do
  # Older system-only payloads represented an empty list with one newline.
  if [[ -z "$dylib" && $(wc -c < "$manifest") -eq 1 ]]; then continue; fi
  valid_library "$dylib" || { echo "Invalid media payload entry" >&2; exit 1; }
done < "$manifest"
/usr/bin/rsync -a "$tools/ffmpeg" "$tools/ffprobe" "$resources/Tools/"
/usr/bin/rsync -a "$notices/" "$resources/ThirdParty/"
/usr/bin/rsync -a --files-from="$manifest" "$frameworks/" "$stage/Contents/Frameworks/"
python3 "$root/scripts/build-info.py" "$stage" "$source_name"

# Only the old manifest's direct children belong to the media payload.
# Frameworks and Resources also contain files owned by other build phases.
contents="$app/Contents"
previous="$contents/Resources/ThirdParty/media-libraries.txt"
for dir in "$app" "$contents" "$contents/Frameworks" "$contents/Resources" "$contents/Resources/ThirdParty"; do
  [[ ! -L "$dir" ]] || { echo "Unexpected symlink in media destination" >&2; exit 1; }
done
if [[ -f "$previous" && ! -L "$previous" ]]; then
  cp "$previous" "$stage/previous"
fi
mkdir -p "$contents"
# Equal size and mtime do not imply equal bytes across media builds.
/usr/bin/rsync -ac --delay-updates "$stage/Contents/" "$contents/"
if [[ -f "$stage/previous" ]]; then
  while IFS= read -r dylib || [[ -n "$dylib" ]]; do
    valid_library "$dylib" || continue
    if [[ ! -e "$stage/Contents/Frameworks/$dylib" ]]; then
      rm -f "$contents/Frameworks/$dylib"
    fi
  done < "$stage/previous"
fi
