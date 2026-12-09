# Synthetic HDR fixtures

`gab2-subtitles.avi` is a one-second 64 × 48 synthetic Xvid test pattern with two embedded GAB2 SubRip streams. They have distinct titles and text so the Samsung compatibility test can verify which subtitle payload reached the output.

All four clips were generated for LumaCast using small test patterns and synthetic metadata. They contain no user video or third-party footage. The FFmpeg encoder was 7.1 with libx265 4.1. These clips test the application's format detection and the survival of stream metadata after copying tracks. Their luminance values are illustrative and do not provide a reference for grading a display.

| File | Video and metadata |
| --- | --- |
| hdr10plus.mkv | Four 160 × 96 HEVC Main10 PQ frames. Each frame carries a registered ITU-T T.35 prefix SEI containing ST 2094-40 metadata. The average MaxRGB value changes between frames. |
| dv5.mkv | Two HEVC frames, a Dolby Vision profile 5 configuration record with compatibility ID 0, and a distinct in-band Dolby Vision RPU per frame. |
| dv8.mkv | Two HEVC PQ frames, a Dolby Vision profile 8 configuration record with compatibility ID 1, static mastering metadata, and an RPU per frame. |
| dv8-hdr10plus.mkv | Two profile 8.1 frames carrying both Dolby Vision RPU and ST 2094-40 prefix SEI payloads. |

## Regenerate

Run from this directory on a system with Python 3, FFmpeg 7.1 with libx265, and the FFmpeg development headers.

```sh
python3 generate-hdr10plus.py hdr10plus.mkv
cc -Wall -Wextra make-dovi.c $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o /tmp/lumacast-make-dovi
/tmp/lumacast-make-dovi 5 dv5.mkv
/tmp/lumacast-make-dovi 8 dv8.mkv
python3 generate-hdr10plus.py --sei-only /tmp/lumacast-hdr10plus-sei.bin
/tmp/lumacast-make-dovi 8 dv8-hdr10plus.mkv /tmp/lumacast-hdr10plus-sei.bin
```

Inspect each file with the packaged ffprobe to check both its stream configuration and decoded frame side data.

```sh
ffprobe -v error -select_streams v:0 -show_streams -show_frames -of json dv8-hdr10plus.mkv
```

`LumaCast-4K-HDR10plus.mkv` is a 30-second synthetic 3840×2160 color chart encoded in HEVC Main10 with BT.2020, PQ, static HDR10 metadata, dynamic ST 2094-40 messages, and a silent AAC audio track. Use it to check the TV's HDR mode.

`bitmap-caption.sup` contains a synthetic 4×2-pixel PGS subtitle at 0.1 seconds and a clear event at 0.8 seconds. The media tests mux it alongside ASS captions and a local font, then compare the subtitle packets, flags and font bytes after an audio-track change.

`surround-5.1.dts` contains two seconds of synthetic six-channel DTS Core at 48 kHz, with distinct tones on the six channels. The tests copy these packets into the input movies to exercise DTS decoding and conversion to AC-3 5.1. Regenerate the track with FFmpeg.

```sh
ffmpeg -f lavfi -i 'aevalsrc=0.1*sin(2*PI*220*t)|0.1*sin(2*PI*330*t)|0.1*sin(2*PI*440*t)|0.1*sin(2*PI*80*t)|0.1*sin(2*PI*550*t)|0.1*sin(2*PI*660*t):s=48000:c=5.1:d=2' -c:a dca -strict experimental -b:a 768k -f dts surround-5.1.dts
```
