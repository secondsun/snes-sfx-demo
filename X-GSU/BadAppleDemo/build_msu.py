#!/usr/bin/env python3
"""Extracts Bad Apple MP4 via ffmpeg to:
  - BadAppleDemo-1.pcm  (44.1 kHz stereo 16-bit PCM with MSU1 header)
  - BadAppleDemo.msu    (BAP1 header + offset table + per-frame RNC Method 1
                         256x192 1bpp chunks pre-ordered into 8x8 SNES tiles)
"""

import argparse
import os
import struct
import subprocess
import sys
from multiprocessing import Pool

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
RNC_HELPER_DIR = os.path.normpath(os.path.join(SCRIPT_DIR, "../tests/badapple_rnc"))
sys.path.insert(0, RNC_HELPER_DIR)
import recode_1bpp_rnc as rnc  # noqa: E402

WIDTH = 256
HEIGHT = 192
TILES_X = WIDTH // 8   # 32
TILES_Y = HEIGHT // 8  # 24
FRAME_RAW_1BPP = (WIDTH * HEIGHT) // 8  # 6,144 bytes
THRESHOLD = 128


def row_major_gray_to_tile_1bpp(gray: bytes) -> bytes:
    """Converts 256x192 8-bit grayscale bytes into 32x24 SNES 8x8 1bpp tiles (MSB-first)."""
    out = bytearray(FRAME_RAW_1BPP)
    dst = 0
    for ty in range(TILES_Y):
        y0 = ty * 8
        for tx in range(TILES_X):
            x0 = tx * 8
            for r in range(8):
                base = (y0 + r) * WIDTH + x0
                b = 0
                if gray[base] >= THRESHOLD:
                    b |= 0x80
                if gray[base + 1] >= THRESHOLD:
                    b |= 0x40
                if gray[base + 2] >= THRESHOLD:
                    b |= 0x20
                if gray[base + 3] >= THRESHOLD:
                    b |= 0x10
                if gray[base + 4] >= THRESHOLD:
                    b |= 0x08
                if gray[base + 5] >= THRESHOLD:
                    b |= 0x04
                if gray[base + 6] >= THRESHOLD:
                    b |= 0x02
                if gray[base + 7] >= THRESHOLD:
                    b |= 0x01
                out[dst] = b
                dst += 1
    return bytes(out)


def _compress_one_frame(args):
    import contextlib
    import io

    idx, tile_1bpp = args
    with contextlib.redirect_stdout(io.StringIO()):
        blob = rnc.compress_rnc(tile_1bpp)
    if idx in (0, 500, 1500, 3000):
        chk = rnc.decompress_rnc(blob)
        assert bytes(chk) == tile_1bpp, f"Round-trip mismatch at frame {idx}"
    return idx, blob


def extract_pcm(mp4_path: str, pcm_path: str):
    print(f"Extracting MSU-1 PCM audio -> {pcm_path} ...")
    raw_pcm = subprocess.check_output(
        [
            "ffmpeg",
            "-v", "error",
            "-i", mp4_path,
            "-vn",
            "-ac", "2",
            "-ar", "44100",
            "-f", "s16le",
            "-",
        ]
    )
    with open(pcm_path, "wb") as f:
        f.write(b"MSU1")
        f.write(struct.pack("<I", 0))  # loop sample = 0
        f.write(raw_pcm)
    print(f"  Wrote {pcm_path} ({len(raw_pcm) + 8:,} bytes)")


def extract_and_pack_msu(mp4_path: str, msu_path: str, fps: int = 30, max_frames: int = 0):
    print(f"Extracting {WIDTH}x{HEIGHT} @ {fps} fps grayscale frames from {mp4_path} ...")
    cmd = [
        "ffmpeg",
        "-v", "error",
        "-i", mp4_path,
        "-vf", f"fps={fps},scale={WIDTH}:{HEIGHT}:flags=area,format=gray",
    ]
    if max_frames > 0:
        cmd += ["-frames:v", str(max_frames)]
    cmd += ["-f", "rawvideo", "-"]

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    frame_size_gray = WIDTH * HEIGHT
    work = []
    idx = 0
    while True:
        chunk = proc.stdout.read(frame_size_gray)
        if len(chunk) < frame_size_gray:
            break
        work.append((idx, row_major_gray_to_tile_1bpp(chunk)))
        idx += 1
    proc.wait()
    if proc.returncode != 0:
        raise RuntimeError(f"ffmpeg failed with code {proc.returncode}")

    frame_count = len(work)
    print(f"  Extracted {frame_count} tile-ordered 1bpp frames ({frame_count * FRAME_RAW_1BPP:,} B raw)")
    print("Compressing frames with RNC Method 1 in parallel ...")

    with Pool() as pool:
        results = pool.map(_compress_one_frame, work, chunksize=16)
    results.sort(key=lambda x: x[0])

    # Build BAP1 container:
    #   0..3:  b"BAP1"
    #   4..7:  frame_count (u32 LE)
    #   8..11: frame_raw_size (u32 LE = 6144)
    #   12..15: reserved (u32 LE = 0)
    #   16..:  frame_count * (offset u32 LE, comp_size u32 LE)
    #   followed by concatenated RNC blobs
    header_size = 16 + frame_count * 8
    cur_off = header_size
    table = bytearray()
    max_comp = 0
    total_comp = 0
    for _, blob in results:
        csize = len(blob)
        table.extend(struct.pack("<II", cur_off, csize))
        cur_off += csize
        total_comp += csize
        if csize > max_comp:
            max_comp = csize

    with open(msu_path, "wb") as f:
        f.write(struct.pack("<4sIII", b"BAP1", frame_count, FRAME_RAW_1BPP, 0))
        f.write(table)
        for _, blob in results:
            f.write(blob)

    ratio = total_comp / (frame_count * FRAME_RAW_1BPP) if frame_count else 0
    print(f"  Wrote {msu_path} ({cur_off:,} bytes total)")
    print(f"  frames={frame_count}, max_comp_frame={max_comp} B, avg_comp={total_comp/frame_count:.1f} B ({ratio*100:.1f}%)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("input_mp4", help="Path to Bad Apple MP4")
    ap.add_argument("--out-dir", default=SCRIPT_DIR, help="Output directory")
    ap.add_argument("--fps", type=int, default=30)
    ap.add_argument("--max-frames", type=int, default=0, help="0 = all frames")
    args = ap.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    pcm_path = os.path.join(args.out_dir, "BadAppleDemo-1.pcm")
    msu_path = os.path.join(args.out_dir, "BadAppleDemo.msu")

    extract_pcm(args.input_mp4, pcm_path)
    extract_and_pack_msu(args.input_mp4, msu_path, fps=args.fps, max_frames=args.max_frames)


if __name__ == "__main__":
    main()
