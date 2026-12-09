#!/bin/bash
# Create a disposable background test harness with its own bundle identity.
set -euo pipefail
app="${1:?Expected temporary app bundle path}"
suite="${2:?Expected test executable name}"
[[ "$app" == *.app && "$suite" =~ ^[A-Za-z][A-Za-z0-9]+Checks$ ]] || exit 2
plist="$app/Contents/Info.plist"
if [[ -e "$plist" ]]; then
    identifier="$(plutil -extract CFBundleIdentifier raw -o - "$plist")"
    [[ "$identifier" == "local.lumacast.qa.$suite" || "$identifier" == "local.lumacast.qa.$suite."* ]] || exit 2
fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
plutil -create xml1 "$plist"
plutil -insert CFBundleExecutable -string "$suite" "$plist"
plutil -insert CFBundleName -string "$suite" "$plist"
plutil -insert CFBundleIdentifier -string "local.lumacast.qa.$suite" "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleDevelopmentRegion -string en "$plist"
plutil -insert LSBackgroundOnly -bool YES "$plist"
root="$(cd "$(dirname "$0")/.." && pwd)"
for catalog in "$root/Sources/TVStream/Localization/"*.xcstrings; do
    xcrun xcstringstool compile "$catalog" --output-directory "$app/Contents/Resources"
done
if [[ "${3:-}" == "--media-tools" ]]; then
    bundled="$root/Prebuilt/LumaCast.app/Contents"
    local_tools="$app/Contents/Resources/Tools"
    local_frameworks="$app/Contents/Frameworks"
    if [[ -z "${LUMACAST_MEDIA_PAYLOAD:-}" && ! -d "$root/Vendor/MediaTools" &&
          -x "$bundled/Resources/Tools/ffmpeg" && -x "$bundled/Resources/Tools/ffprobe" &&
          ( ! -d "$local_tools" || -L "$local_tools" ) && ( ! -d "$local_frameworks" || -L "$local_frameworks" ) ]]; then
        "$root/scripts/build-media-runner.sh" "$app"
        # Link into the parent so rerunning replaces the link itself.
        ln -sf "$bundled/Resources/Tools" "$app/Contents/Resources/"
        ln -sf "$bundled/Frameworks" "$app/Contents/"
    else
        # The previous run may have borrowed the signed release's directories.
        for link in "$local_tools" "$local_frameworks"; do
            if [[ -L "$link" ]]; then unlink "$link"; fi
        done
        "$root/scripts/embed-tools.sh" "$app"
    fi
fi
