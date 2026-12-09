"""Generate a tiny synthetic ST 2094-40 metadata fixture using Python and FFmpeg."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile


def registration(frame):
    bits = []
    def put(value, width):
        bits.append(format(value, f"0{width}b"))
    put(1, 8)                  # application version
    put(1, 2)                  # one processing window (entire frame)
    put(1_000, 27)       # target display 1000 cd/m²
    put(0, 1)                  # no per-pixel target luminance grid
    for channel in [10_000, 9_000, 8_000]:
        put(channel + 300 * frame, 17)
    put(1_600 + 100 * frame, 17)
    put(1, 4)                  # one histogram percentile
    put(99, 7)
    put(9_000 + 300 * frame, 17)
    put(30, 10)                # fraction of bright pixels, in thousandths
    put(0, 1)                  # no per-pixel mastering display luminance grid
    put(0, 1)                  # no tone mapping curve
    put(0, 1)                  # no saturation mapping
    bit_string = "".join(bits)
    padded = bit_string + "0" * (-len(bit_string) % 8)
    app_data = int(padded, 2).to_bytes(len(padded)//8, "big")
    return bytes.fromhex("b5 003c 0001 04") + app_data


def prefix_sei(frame):
    payload = registration(frame)
    # registered_user_data_itu_t_t35, size, serialized payload, rbsp_trailing_bits
    rbsp = bytes([4, len(payload)]) + payload + b"\x80"
    escaped = bytearray()
    zeros = 0
    for b in rbsp:
        if zeros == 2 and b <= 3:
            escaped.append(3)
            zeros = 0
        escaped.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return b"\0\0\0\1\x4e\x01" + escaped


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("output", type=Path)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--sei-only", action="store_true", help="write two size-prefixed EBSP NALs for make-dovi.c")
    args = parser.parse_args()
    if args.sei_only:
        with args.output.open("wb") as output:
            for i in range(2):
                nal = prefix_sei(i)[4:]
                output.write(bytes([len(nal)]) + nal)
        return
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        source = path/"source.hevc"
        tagged = path/"tagged.hevc"
        subprocess.run([args.ffmpeg, "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x96:r=2:d=2",
                        "-pix_fmt", "yuv420p10le", "-c:v", "libx265", "-preset", "ultrafast",
                        "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
                        "-x265-params", "log-level=error:pools=1:frame-threads=1:keyint=1:repeat-headers=1:aud=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,300",
                        "-f", "hevc", str(source)],check=True)
        units = re.split(b"\x00\x00(?:\x00)?\x01", source.read_bytes())
        frame = 0
        with tagged.open("wb") as out:
            for nal in filter(None, units):
                if ((nal[0] >> 1) & 63) < 32:
                    out.write(prefix_sei(frame))
                    frame += 1
                out.write(b"\0\0\0\1" + nal)
        assert frame == 4
        subprocess.run([args.ffmpeg, "-v","error","-r","2","-i",str(tagged),"-c","copy",
                        "-y",str(args.output)],check=True)


if __name__ == "__main__":
    main()
