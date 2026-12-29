#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-formats.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/FormatChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" FormatChecks --media-tools
ffmpeg="$app/Contents/Resources/Tools/ffmpeg"
fixtures="$scratch/videos"
mkdir -p "$fixtures" "$scratch/home"

# Generate short programs with moving pictures and a real, non-silent soundtrack.
# Remux aliases into their own muxer when their container variants differ.
encode() {
    "$ffmpeg" -nostdin -hide_banner -loglevel error -y "$@"
}
base="$fixtures/sample.mp4"
encode -f lavfi -i testsrc2=size=352x288:rate=25 -f lavfi -i sine=frequency=440:sample_rate=48000 \
    -t 4 -c:v libx264 -threads:v 2 -preset ultrafast -g 25 -pix_fmt yuv420p -c:a aac -ac 2 "$base"
sample() {
    local name="$1"
    shift
    encode -i "$base" -map 0:v:0 -map '0:a:0?' -threads:v 2 "$@" "$fixtures/$name"
}
for ext in mov 3gp 3g2 f4v; do sample sample."$ext" -c copy -f "$ext"; done
cp "$fixtures/sample.mov" "$fixtures/sample.qt"
cp "$fixtures/sample.3gp" "$fixtures/sample.3gpp"
cp "$fixtures/sample.3g2" "$fixtures/sample.3gpp2"
sample sample.m4v -c copy -f ipod
sample sample.mkv -c copy -f matroska
sample old-audio.mkv -c:v copy -c:a wmav1 -f matroska
sample sample.mk3d -c copy -metadata:s:v:0 stereo_mode=left_right -f matroska
sample sample.avi -c:v mpeg4 -vtag XVID -q:v 4 -c:a libmp3lame -f avi
sample sample.divx -c:v mpeg4 -vtag DIVX -q:v 4 -c:a libmp3lame -f avi
sample sample.ts -c copy -f mpegts
sample sample.m2ts -c:v copy -c:a ac3 -mpegts_m2ts_mode 1 -f mpegts
cp "$fixtures/sample.m2ts" "$fixtures/sample.mts"
for ext in m2t tp trp; do cp "$fixtures/sample.ts" "$fixtures/sample.$ext"; done
sample sample.mpg -c:v mpeg1video -g 12 -c:a mp2 -f mpeg
cp "$fixtures/sample.mpg" "$fixtures/sample.mpe"
sample sample.m1v -an -c:v mpeg1video -g 12 -f mpeg1video
sample sample.mpeg -c:v mpeg2video -g 12 -c:a mp2 -f mpeg
sample sample.vob -c:v mpeg2video -g 12 -c:a ac3 -f dvd
sample sample.m2v -an -c:v mpeg2video -g 12 -f mpeg2video
sample sample.flv -c:v flv -g 25 -c:a libmp3lame -ar 44100 -f flv
sample sample.wmv -c:v wmv2 -g 25 -c:a wmav2 -f asf
cp "$fixtures/sample.wmv" "$fixtures/sample.asf"
sample sample.ogv -c:v libtheora -q:v 5 -g 25 -c:a libvorbis -f ogg
sample sample.webm -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -g 25 -c:a libopus -f webm
sample vp8.webm -c:v libvpx -deadline realtime -cpu-used 8 -g 25 -c:a libvorbis -f webm
sample sample.mxf -c:v mpeg2video -g 12 -b:v 3M -c:a pcm_s16le -f mxf
sample sample.rm -c:v rv10 -g 25 -c:a ac3 -ab 96k -f rm
sample sample.rmvb -c:v rv20 -q:v 5 -g 25 -c:a ac3 -ab 96k -f rm
sample sample.dv -vf scale=720:576 -pix_fmt yuv420p -c:v dvvideo -c:a pcm_s16le -f dv
sample sample.h264 -an -c:v copy -bsf:v h264_mp4toannexb -f h264
cp "$fixtures/sample.h264" "$fixtures/sample.264"
sample sample.hevc -an -c:v libx265 -preset ultrafast -x265-params 'log-level=error:pools=1:frame-threads=1:keyint=25' -f hevc
for ext in h265 265; do cp "$fixtures/sample.hevc" "$fixtures/sample.$ext"; done
encode -i "$fixtures/sample.webm" -map 0:v:0 -c:v copy -bsf:v 'setts=time_base=1/25:pts=N:dts=N:duration=1' -f ivf "$fixtures/sample.ivf"
encode -r 25 -i "$fixtures/sample.hevc" -i "$base" -map 0:v:0 -map 1:a:0 -c copy -f mp4 "$fixtures/hevc.mp4"
sample av1.mkv -c:v libaom-av1 -cpu-used 8 -row-mt 1 -crf 40 -g 25 -c:a libopus -f matroska
sample mjpeg.avi -c:v mjpeg -q:v 5 -c:a pcm_s16le -f avi
sample elementary.m4v -an -c:v mpeg4 -g 25 -f m4v
sample prores.mov -vf 'format=yuv422p10le,setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709' \
    -c:v prores_ks -profile:v 2 -color_primaries:v bt709 -color_trc:v bt709 -colorspace:v bt709 \
    -movflags +write_colr -c:a pcm_s16le -f mov
cp "$base" "$fixtures/mp4-renamed.mov"
mkdir "$scratch/invalid"
touch "$scratch/invalid/empty.mp4"
printf 'truncated video' > "$scratch/invalid/truncated.mkv"
encode -i "$base" -vn -c:a copy -f mp4 "$scratch/invalid/audio-only.mp4"
encode -i "$base" -c copy -encryption_scheme cenc-aes-ctr -encryption_key 55555555555555555555555555555555 \
    -encryption_kid 11111111111111111111111111111111 "$scratch/invalid/encrypted.mp4"

swiftc -swift-version 5 -D LUMACAST_MEDIA_TEST \
    -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$root"/Sources/TVStream/{Diagnostics,Localization,Library,Library/Monitoring,Media,Networking/HTTP,Playback}/*.swift \
    "$root/Tests/Integration/MockRenderer.swift" "$root/Tests/Integration/FormatChecks.swift" \
    -o "$app/Contents/MacOS/FormatChecks"
HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch" \
    "$app/Contents/MacOS/FormatChecks" "$scratch" "$root/Config/Info.plist"
