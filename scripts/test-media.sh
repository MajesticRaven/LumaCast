#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/lumacast-media.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
app="$scratch/MediaChecks.app"
"$root/scripts/make-test-bundle.sh" "$app" MediaChecks --media-tools
binary="$app/Contents/MacOS/MediaChecks"
ffmpeg="$app/Contents/Resources/Tools/ffmpeg"
fixture_dir="$root/Tests/Integration/Fixtures"
swiftc -swift-version 5 -D LUMACAST_MEDIA_TEST -module-cache-path "${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/lumacast-swift-cache}" \
    "$root/Sources/TVStream/Diagnostics"/*.swift \
    "$root/Sources/TVStream/Localization/InterfaceLanguage.swift" \
    "$root/Sources/TVStream/Media"/*.swift "$root/Tests/Integration/MediaChecks.swift" -o "$binary"
printf '1\n00:00:00,000 --> 00:00:00,800\nSubtitle\n' > "$scratch/text.srt"
"$ffmpeg" -v error -f lavfi -i testsrc2=size=128x96:rate=25 -f lavfi -i sine=frequency=500 \
    -f lavfi -i sine=frequency=800 -i "$scratch/text.srt" -t 2 -map 0 -map 1 -map 2 -map 3 \
    -metadata:s:a:0 language=pol -metadata:s:a:1 language=eng -c:v libx264 -pix_fmt yuv420p -c:a aac -c:s srt -disposition:s:0 default "$scratch/multi.mkv"
"$ffmpeg" -v error -i "$scratch/multi.mkv" -map 0:v:0 -frames:v 1 -update 1 "$scratch/cover.jpg"
"$ffmpeg" -v error -i "$scratch/multi.mkv" -f dts -i "$fixture_dir/surround-5.1.dts" \
    -t 0.4 -map 0:v:0 -map 1:a:0 -map 0:a:1 -map 0:s:0 -c copy -metadata:s:a:0 language=rus \
    -metadata:s:a:0 title=LostFilm -disposition:a:0 default -c:a:1 ac3 -metadata:s:a:1 language=eng \
    -metadata:s:a:1 title=Commentary -disposition:a:1 comment \
    -attach "$scratch/cover.jpg" -metadata:s:t:0 mimetype=image/jpeg -metadata:s:t:0 filename=cover.jpg "$scratch/dts.mkv"
"$ffmpeg" -v error -f lavfi -i testsrc2=size=128x96:rate=25 -f lavfi -i sine=frequency=500 \
    -t 1 -map 0 -map 1 -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le \
    -x265-params 'log-level=error:frame-threads=1:pools=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400' \
    -c:a aac -metadata:s:a:0 language=eng "$scratch/hdr.mkv"
"$ffmpeg" -v error -f lavfi -i testsrc2=size=640x480:rate=25 -f lavfi -i sine=frequency=300 -t 1 -c:v mpeg4 -profile:v 15 -vtag XVID -c:a libmp3lame -ac 2 "$scratch/legacy.avi"
"$ffmpeg" -v error -i "$scratch/legacy.avi" -map 0:v -map 0:a -c:v copy -vtag XVID -c:a ac3 -ac 6 -ar 48000 "$scratch/surround.avi"
"$ffmpeg" -v error -i "$scratch/multi.mkv" -map 0:v -map 0:a:0 -map 0:s:0 -c:v copy -c:a adpcm_ima_qt -c:s mov_text "$scratch/quicktime.mov"
for tag in DX50 DIVX; do
    "$ffmpeg" -v error -i "$scratch/legacy.avi" -map 0 -c copy -vtag "$tag" "$scratch/$tag.avi"
done
# Font bytes come from the local Mac and remain in the disposable test directory.
font="$(find /System/Library/Fonts -type f -name '*.ttf' -print -quit)"
"$ffmpeg" -v error -i "$scratch/multi.mkv" -f sup -i "$root/Tests/Integration/Fixtures/bitmap-caption.sup" \
    -map 0:v -map 0:a -map 0:s:0 -map 1:s:0 -c copy -c:s:0 ass -disposition:s:0 default -disposition:s:1 forced \
    -metadata:s:s:0 language=rus -metadata:s:s:1 language=eng -attach "$font" \
    -metadata:s:t mimetype=application/x-truetype-font -metadata:s:t filename=fixture.ttf "$scratch/styled.mkv"
"$ffmpeg" -v error -f lavfi -i testsrc2=size=128x96:rate=25 -t 1 -c:v libx264 -x264-params 'colorprim=bt709:transfer=bt709:colormatrix=bt709' -movflags +write_colr "$scratch/bt709.mp4"
"$ffmpeg" -v error -f lavfi -i testsrc2=size=128x96:rate=10 -f lavfi -i sine=frequency=440 \
    -f lavfi -i sine=frequency=880 -t 90 -map 0 -map 1 -map 2 -c:v libx264 -g 50 -keyint_min 50 -sc_threshold 0 \
    -c:a aac -metadata:s:a:0 language=pol -metadata:s:a:1 language=eng "$scratch/seek.mp4"
"$ffmpeg" -v error -i "$scratch/seek.mp4" -map 0 -c copy -output_ts_offset 120 -f mpegts "$scratch/seek.ts"
seek_input=(-f lavfi -i testsrc2=size=128x96:rate=25 -f lavfi -i sine=frequency=501:sample_rate=48000 -t 12 -g 12 -threads:v 2)
"$ffmpeg" -v error "${seek_input[@]}" -c:v mpeg2video -bf 2 -c:a mp2 -ac 2 -f mpeg "$scratch/seek.mpg"
"$ffmpeg" -v error "${seek_input[@]}" -c:v mpeg2video -bf 2 -c:a ac3 -ac 2 -f vob "$scratch/seek.vob"
"$ffmpeg" -v error "${seek_input[@]}" -c:v mpeg2video -bf 2 -pix_fmt yuv422p -c:a pcm_s16le -ac 2 "$scratch/seek.mxf"
"$ffmpeg" -v error "${seek_input[@]}" -an -c:v libvpx -deadline realtime "$scratch/seek.ivf"
# A receiver may auto-enable default and forced captions; make the second audio track the default.
printf '1\n00:00:00,050 --> 00:00:00,800\nSelected English subtitle\n\n2\n00:00:50,000 --> 00:00:51,000\nSelected after seek\n' > "$scratch/english.srt"
cp "$fixture_dir/gab2-subtitles.avi" "$scratch/"
"$ffmpeg" -v error -i "$scratch/seek.mp4" -i "$scratch/text.srt" -i "$scratch/english.srt" -map 0:v:0 -map 0:a -map 1:s:0 -map 2:s:0 \
    -c copy -disposition:a:0 0 -disposition:a:1 default -disposition:s:0 default -disposition:s:1 forced \
    -metadata:s:s:0 language=pol -metadata:s:s:1 language=eng "$scratch/captioned.mkv"
printf '1\n00:00:01,000 --> 00:00:02,000\nExpired\n\n2\n00:00:04,200 --> 00:00:15,000\nOverlapping\n\n3\n00:00:18,000 --> 00:00:19,000\nLater\n' > "$scratch/overlap.srt"
"$ffmpeg" -v error -i "$scratch/seek.mp4" -i "$scratch/overlap.srt" -t 25 \
    -map 0:v -map 0:a -map 1:s -map 1:s -map 1:s -c copy -c:s:2 ass \
    -metadata:s:s:0 language=en -metadata:s:s:1 language=en-US -metadata:s:s:2 language=eng \
    -metadata:s:s:2 title=Styled -disposition:s:0 default -disposition:s:2 forced \
    -attach "$font" -metadata:s:t mimetype=application/x-truetype-font -metadata:s:t filename=fixture.ttf "$scratch/overlap.mkv"
python3 - "$fixture_dir/bitmap-caption.sup" "$scratch" <<'PY'
import struct
import sys
from pathlib import Path

raw = Path(sys.argv[1]).read_bytes()
directory = Path(sys.argv[2])
header = struct.Struct(">2sIIBH")
displays = {}
offset = 0
while offset < len(raw):
    magic, pts, _, kind, length = header.unpack_from(raw, offset)
    assert magic == b"PG"
    offset += header.size
    displays.setdefault(pts, []).append((kind, raw[offset:offset+length]))
    offset += length
display, clear = list(displays.values())
assert [kind for kind, _ in display] == [0x16, 0x17, 0x14, 0x15, 0x80]

def at(segments, seconds):
    pts = seconds * 90_000
    return b"".join(header.pack(b"PG", pts, pts, kind, len(payload)) + payload for kind, payload in segments)

# This composition uses the existing object and changes its palette without a new bitmap.
composition = bytearray(display[0][1])
composition[6:9] = bytes([2, 0, 0x80])
palette = bytearray(display[2][1])
palette[1], palette[3] = 2, 60
palette_update = [(0x16, composition), (0x14, palette), (0x80, b"")]
(directory / "bitmap-dependent.sup").write_bytes(
    at(display, 0) + at(clear, 2) + at(display, 4) + at(palette_update, 8) + at(clear, 14)
)
(directory / "bitmap-terminal.sup").write_bytes(at(display, 0))
PY
for bitmap in dependent terminal; do
    "$ffmpeg" -v error -f lavfi -i color=size=128x96:rate=5:duration=20 -f sup -i "$scratch/bitmap-$bitmap.sup" \
        -map 0:v -map 1:s -map_metadata -1 -c:v libx264 -bf 0 -g 10 -sc_threshold 0 -c:s copy "$scratch/bitmap-$bitmap.mkv"
done
dynamic_inputs=()
for fixture in "$fixture_dir/hdr10plus.mkv" "$fixture_dir"/dv*.mkv "$fixture_dir"/dv*.mp4; do
    [[ -f "$fixture" ]] || continue
    filename="$(basename "$fixture")"
    "$ffmpeg" -v error -i "$fixture" -f lavfi -i sine=frequency=440 -f lavfi -i sine=frequency=720 \
        -map 0:v:0 -map 1:a:0 -map 2:a:0 -shortest -c:v copy -c:a aac -metadata:s:a:0 language=pol \
        -metadata:s:a:1 language=eng -strict unofficial "$scratch/$filename"
    dynamic_inputs+=("$scratch/$filename")
    if [[ "$filename" == dv5.mkv || "$filename" == dv8.mkv ]]; then
        mp4="${filename%.mkv}-iso.mp4"
        tag=dvh1
        if [[ "$filename" == dv8.mkv ]]; then tag=hvc1; fi
        "$ffmpeg" -v error -i "$scratch/$filename" -map 0 -c copy -tag:v "$tag" -strict unofficial "$scratch/$mp4"
        dynamic_inputs+=("$scratch/$mp4")
    fi
done
"$ffmpeg" -v error -i "$scratch/dv8-hdr10plus.mkv" -i "$scratch/text.srt" -map 0 -map 1:s:0 \
    -c copy -disposition:s:0 forced -strict unofficial "$scratch/captioned-hdr.mkv"
"$ffmpeg" -v error -i "$scratch/multi.mkv" -f dts -i "$fixture_dir/surround-5.1.dts" \
    -map 0:v:0 -map 1:a:0 -map 0:s:0 -c copy -metadata:s:a:0 language=pol "$scratch/dts-only.mkv"
"$ffmpeg" -v error -i "$scratch/captioned-hdr.mkv" -map 0:v:0 -map 0:a:0 -map 0:s:0 \
    -c copy -c:a truehd -strict -2 -ar:a 48000 -ac:a 2 "$scratch/truehd-only.mkv"
TMPDIR="$scratch" "$binary" "$scratch" "$fixture_dir/LumaCast-4K-HDR10plus.mkv" "${dynamic_inputs[@]}"
stream_hash() {
    local movie="$1" selector="$2"
    shift 2
    "$ffmpeg" -v error -i "$movie" -map "$selector" -c copy "$@" -f streamhash -hash sha256 -
}
for sample in multi hdr; do
    if [[ "$sample" == multi ]]; then bsf=h264_mp4toannexb; audio=0:a:1; else bsf=hevc_mp4toannexb; audio=0:a:0; fi
    [[ "$(stream_hash "$scratch/$sample.mkv" 0:v:0 -bsf:v "$bsf")" == "$(stream_hash "$scratch/$sample.mp4" 0:v:0 -bsf:v "$bsf")" ]]
    [[ "$(stream_hash "$scratch/$sample.mkv" "$audio")" == "$(stream_hash "$scratch/$sample.mp4" 0:a:0)" ]]
done
for sample in dts-only truehd-only; do
    [[ "$(stream_hash "$scratch/$sample.mkv" 0:v:0)" == "$(stream_hash "$scratch/$sample-converted.mkv" 0:v:0)" ]]
done
echo 'PASS Samsung audio conversion keeps SDR and dynamic HDR video bitstreams unchanged'
ffprobe="$app/Contents/Resources/Tools/ffprobe"
surround="$scratch/dts-only-converted.mkv"
[[ "$("$ffprobe" -v error -select_streams a:0 -show_entries stream=bit_rate -of csv=p=0 "$surround")" == 640000 ]]
# Compare the six distinct fixture tones after decoding both soundtracks to PCM.
# A six-channel header alone would also pass if the encoder muted or swapped a channel.
python3 - "$ffmpeg" "$scratch/dts-only.mkv" "$surround" <<'PY'
import array
import subprocess
import sys

def channel_frequencies(movie):
    data = subprocess.check_output([sys.argv[1], "-v", "error", "-ss", "0.5", "-i", movie,
                                    "-map", "0:a:0", "-t", "0.5", "-c:a", "pcm_s16le", "-f", "s16le", "-"])
    samples = array.array("h", data)
    if sys.byteorder != "little":
        samples.byteswap()
    assert len(samples) == 6 * 24000
    frequencies = []
    for index in range(6):
        channel = samples[index::6]
        crossings = sum(a <= 0 < b for a, b in zip(channel, channel[1:]))
        frequencies.append(crossings * 2)
    return frequencies

source, converted = map(channel_frequencies, sys.argv[2:])
assert min(source) > 0 and len(set(source)) == 6, source
assert all(abs(a - b) <= 6 for a, b in zip(source, converted)), (source, converted)
PY
echo 'PASS 640 kbit/s AC-3 preserves the tone on each of the six DTS channels'
for sample in captioned captioned-hdr; do
    if [[ "$sample" == captioned ]]; then bsf=h264_mp4toannexb; else bsf=hevc_mp4toannexb; fi
    [[ "$(stream_hash "$scratch/$sample.mkv" 0:v:0 -bsf:v "$bsf")" == "$(stream_hash "$scratch/$sample-off.media" 0:v:0 -bsf:v "$bsf")" ]]
    for audio in 0:a:0 0:a:1; do
        [[ "$(stream_hash "$scratch/$sample.mkv" "$audio")" == "$(stream_hash "$scratch/$sample-off.media" "$audio")" ]]
    done
done
echo 'PASS subtitles off preserves the video and both audio stream SHA-256 digests in SDR and dynamic HDR'
for file in "${dynamic_inputs[@]}"; do
    output="$scratch/validated-$(basename "$file")"
    [[ "$(stream_hash "$file" 0:v:0 -bsf:v hevc_mp4toannexb)" == "$(stream_hash "$output" 0:v:0 -bsf:v hevc_mp4toannexb)" ]]
    [[ "$(stream_hash "$file" 0:a:1)" == "$(stream_hash "$output" 0:a:0)" ]]
done
echo 'PASS source/remux video and selected audio bitstream SHA-256' 
