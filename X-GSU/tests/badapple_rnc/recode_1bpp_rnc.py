#!/usr/bin/env python3
"""Decompresses the 1-byte-per-pixel (0x00/0x80) badapple.bin, repacks to 1bpp
(8 pixels/byte MSB-first), and compresses to RNC Method 1 ($4000 dict window)."""

import heapq
import os
import struct
import zlib
from collections import Counter

SRC_PATH = os.path.join(os.path.dirname(__file__), "badapple.bin")
OUT_PATH = os.path.join(os.path.dirname(__file__), "badapple_1bpp.bin")

WINDOW_SIZE = 0x4000
MAX_MATCH = 4096
MIN_MATCH = 2
MAX_PACK_SUBCHUNKS = 8192
MAX_CHAIN = 16


def rnc_crc16(data: bytes) -> int:
    crc = 0
    for b in data:
        crc ^= b
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ 0xA001
            else:
                crc >>= 1
    return crc


class BitReader:
    def __init__(self, buf: bytes, pos: int):
        self.buf = buf
        self.pos = pos
        self.word = 0
        self.count = 0

    def refill(self):
        lo = self.buf[self.pos] if self.pos < len(self.buf) else 0
        hi = self.buf[self.pos + 1] if self.pos + 1 < len(self.buf) else 0
        self.pos += 2
        self.word = lo | (hi << 8)
        self.count = 16

    def peek(self, n: int) -> int:
        w, c, p, out = self.word, self.count, self.pos, 0
        for i in range(n):
            if c == 0:
                lo = self.buf[p] if p < len(self.buf) else 0
                hi = self.buf[p + 1] if p + 1 < len(self.buf) else 0
                w = lo | (hi << 8)
                p += 2
                c = 16
            if w & 1:
                out |= 1 << i
            w >>= 1
            c -= 1
        return out

    def read(self, n: int) -> int:
        out = 0
        for i in range(n):
            if self.count == 0:
                self.refill()
            if self.word & 1:
                out |= 1 << i
            self.word >>= 1
            self.count -= 1
        return out

    def read_byte(self) -> int:
        b = self.buf[self.pos]
        self.pos += 1
        return b


def inv_bits(v: int, n: int) -> int:
    o = 0
    for _ in range(n):
        o = (o << 1) | (v & 1)
        v >>= 1
    return o


def build_huff_decode(br: BitReader):
    cnt = br.read(5)
    depths = [br.read(4) for _ in range(cnt)]
    encs = [0] * cnt
    div, val = 0x8000, 0
    for bc in range(1, 17):
        for i in range(cnt):
            if depths[i] == bc:
                encs[i] = inv_bits(val // div, bc)
                val += div
        div >>= 1
    return list(zip(depths, encs))


def dec_sym(br: BitReader, tbl):
    p = br.peek(16)
    for i, (d, e) in enumerate(tbl):
        if d and (p & ((1 << d) - 1)) == e:
            br.read(d)
            if i < 2:
                return i
            return br.read(i - 1) | (1 << (i - 1))
    raise ValueError(f"Huffman decode failed at pos={br.pos} peek={p:#x}")


def decompress_rnc(data: bytes) -> bytearray:
    assert data[:4] == b"RNC\x01", "Not RNC Method 1"
    unpacked = struct.unpack(">I", data[4:8])[0]
    br = BitReader(data, 18)
    br.read(2)
    out = bytearray()
    while len(out) < unpacked:
        lit_t = build_huff_decode(br)
        dist_t = build_huff_decode(br)
        len_t = build_huff_decode(br)
        sub = br.read(16)
        while sub > 0 and len(out) < unpacked:
            sub -= 1
            ll = dec_sym(br, lit_t)
            for _ in range(ll):
                if len(out) >= unpacked:
                    break
                out.append(br.read_byte())
            if sub > 0 and len(out) < unpacked:
                dist = dec_sym(br, dist_t) + 1
                ml = dec_sym(br, len_t) + 2
                for _ in range(ml):
                    if len(out) >= unpacked:
                        break
                    out.append(out[-dist])
    return out


def pack_1bpp_msb(raw: bytearray) -> bytes:
    """Packs 8 pixels/byte (0x00 -> 0, non-zero -> 1), MSB first."""
    assert len(raw) % 8 == 0
    out = bytearray(len(raw) // 8)
    for i in range(len(out)):
        base = i * 8
        b = 0
        if raw[base]:
            b |= 0x80
        if raw[base + 1]:
            b |= 0x40
        if raw[base + 2]:
            b |= 0x20
        if raw[base + 3]:
            b |= 0x10
        if raw[base + 4]:
            b |= 0x08
        if raw[base + 5]:
            b |= 0x04
        if raw[base + 6]:
            b |= 0x02
        if raw[base + 7]:
            b |= 0x01
        out[i] = b
    return bytes(out)


def rnc_sym(val: int):
    """Returns (symbol_index, extra_bits_value, extra_bit_count)."""
    if val < 2:
        return val, 0, 0
    nb = val.bit_length() - 1
    return nb + 1, val & ((1 << nb) - 1), nb


def build_huff_encode(freqs: Counter):
    """Builds canonical RNC Huffman table: returns (depths_list, enc_dict)."""
    if not freqs:
        return [], {}
    max_sym = max(freqs.keys())
    num_entries = max_sym + 1
    items = [(c, s) for s, c in freqs.items() if c > 0]
    depths = [0] * num_entries
    if len(items) == 1:
        depths[items[0][1]] = 1
    else:
        # Standard Huffman tree
        heap = [[w, [s]] for w, s in items]
        heapq.heapify(heap)
        while len(heap) > 1:
            lo = heapq.heappop(heap)
            hi = heapq.heappop(heap)
            for s in lo[1]:
                depths[s] += 1
            for s in hi[1]:
                depths[s] += 1
            heapq.heappush(heap, [lo[0] + hi[0], lo[1] + hi[1]])
        # Clamp max depth to 15 (safe inside 4-bit field & 16-bit peek)
        if max(depths) > 15:
            # Simple kraft-safe fallback: assign uniform depth based on count
            used = sorted(s for _, s in items)
            u_depth = max(1, (len(used) - 1).bit_length())
            for i in range(num_entries):
                depths[i] = 0
            for s in used:
                depths[s] = u_depth

    encs = {}
    div, val = 0x8000, 0
    for bc in range(1, 17):
        for i in range(num_entries):
            if depths[i] == bc:
                encs[i] = (inv_bits(val // div, bc), bc)
                val += div
        div >>= 1
    return depths, encs


class BitWriter:
    """RNC Method 1 interleaved 16-bit LE word bitwriter."""

    def __init__(self):
        self.buf = bytearray()
        self.word_pos = None
        self.word = 0
        self.count = 0

    def _ensure_word(self):
        if self.word_pos is None or self.count == 16:
            self.flush_word()
            self.word_pos = len(self.buf)
            self.buf.extend(b"\x00\x00")
            self.word = 0
            self.count = 0

    def flush_word(self):
        if self.word_pos is not None:
            self.buf[self.word_pos] = self.word & 0xFF
            self.buf[self.word_pos + 1] = (self.word >> 8) & 0xFF
            self.word_pos = None

    def write_bits(self, value: int, nbits: int):
        for i in range(nbits):
            self._ensure_word()
            if (value >> i) & 1:
                self.word |= 1 << self.count
            self.count += 1

    def write_bytes(self, raw: bytes):
        self.buf.extend(raw)

    def finalize(self) -> bytes:
        self.flush_word()
        return bytes(self.buf)


def lz77_tokenize(data: bytes):
    """Generates (lit_bytes, dist_or_None, len_or_None) tokens."""
    n = len(data)
    pos = 0
    lit_start = 0
    head = {}  # 2-byte key -> list of recent positions
    tokens = []
    # Fast path for long identical-byte runs (very common in Bad Apple!)
    while pos < n:
        best_len = 0
        best_dist = 0
        max_l = min(MAX_MATCH, n - pos)

        if pos > 0 and max_l >= MIN_MATCH:
            # Check dist=1 RLE run first (extremely fast and optimal for black/white spans)
            b0 = data[pos]
            if data[pos - 1] == b0:
                run = 1
                while run < max_l and data[pos + run] == b0:
                    run += 1
                if run >= MIN_MATCH:
                    best_len = run
                    best_dist = 1

            # If not already a huge run or at EOF, check hash chain for 2+ byte matches
            if best_len < 64 and best_len < max_l and pos + 2 <= n:
                key = (data[pos] << 8) | data[pos + 1]
                chain = head.get(key)
                if chain:
                    min_p = max(0, pos - WINDOW_SIZE)
                    for prev in reversed(chain):
                        if prev < min_p:
                            break
                        d = pos - prev
                        # Quick check at best_len before scanning
                        if best_len > 0 and data[prev + best_len] != data[pos + best_len]:
                            continue
                        ml = 0
                        while ml < max_l and data[prev + ml] == data[pos + ml]:
                            ml += 1
                        if ml > best_len:
                            best_len = ml
                            best_dist = d
                            if best_len == max_l:
                                break

        if best_len >= MIN_MATCH:
            # Record current & skipped positions sparsely for speed
            tokens.append((data[lit_start:pos], best_dist, best_len))
            end_p = pos + best_len
            step = 1 if best_len < 16 else 4
            for p in range(pos, min(end_p, n - 1), step):
                k = (data[p] << 8) | data[p + 1]
                lst = head.get(k)
                if lst is None:
                    head[k] = [p]
                else:
                    lst.append(p)
                    if len(lst) > MAX_CHAIN:
                        del lst[:-MAX_CHAIN]
            pos = end_p
            lit_start = pos
        else:
            if pos + 1 < n:
                k = (data[pos] << 8) | data[pos + 1]
                lst = head.get(k)
                if lst is None:
                    head[k] = [pos]
                else:
                    lst.append(pos)
                    if len(lst) > MAX_CHAIN:
                        del lst[:-MAX_CHAIN]
            pos += 1

    if lit_start < n:
        tokens.append((data[lit_start:n], None, None))
    return tokens


def compress_rnc(raw: bytes) -> bytes:
    tokens = lz77_tokenize(raw)
    bw = BitWriter()
    bw.write_bits(0, 2)  # lock/key bits

    # Split tokens into RNC packs
    idx = 0
    packs = 0
    while idx < len(tokens):
        pack = tokens[idx : idx + MAX_PACK_SUBCHUNKS]
        idx += len(pack)
        # Ensure the last token of every non-final pack has no match?
        # No: RNC Method 1 checks `subchunks > 0` after each literal run;
        # `subchunks` counts the number of (literal, optional match) pairs + 1 if trailing match.
        # In our format, every token with a match is followed by a match, so if the last token
        # has a match we append an empty trailing literal token (no match) so decoder stops cleanly.
        if pack[-1][1] is not None:
            subchunks = len(pack) + 1
            trailing_empty = True
        else:
            subchunks = len(pack)
            trailing_empty = False

        lit_f, dist_f, len_f = Counter(), Counter(), Counter()
        for lit, dist, ml in pack:
            lit_f[rnc_sym(len(lit))[0]] += 1
            if dist is not None:
                dist_f[rnc_sym(dist - 1)[0]] += 1
                len_f[rnc_sym(ml - 2)[0]] += 1
        if trailing_empty:
            lit_f[0] += 1

        lit_d, lit_e = build_huff_encode(lit_f)
        dist_d, dist_e = build_huff_encode(dist_f)
        len_d, len_e = build_huff_encode(len_f)

        for depths in (lit_d, dist_d, len_d):
            bw.write_bits(len(depths), 5)
            for d in depths:
                bw.write_bits(d, 4)

        bw.write_bits(subchunks, 16)

        for lit, dist, ml in pack:
            lsym, lext, lnb = rnc_sym(len(lit))
            code, clen = lit_e[lsym]
            bw.write_bits(code, clen)
            if lnb:
                bw.write_bits(lext, lnb)
            if lit:
                bw.write_bytes(lit)
            if dist is not None:
                dsym, dext, dnb = rnc_sym(dist - 1)
                code, clen = dist_e[dsym]
                bw.write_bits(code, clen)
                if dnb:
                    bw.write_bits(dext, dnb)
                msym, mext, mnb = rnc_sym(ml - 2)
                code, clen = len_e[msym]
                bw.write_bits(code, clen)
                if mnb:
                    bw.write_bits(mext, mnb)

        if trailing_empty:
            code, clen = lit_e[0]
            bw.write_bits(code, clen)

        packs += 1

    payload = bw.finalize()
    header = struct.pack(
        ">4sIIHHBB",
        b"RNC\x01",
        len(raw),
        len(payload),
        rnc_crc16(raw),
        rnc_crc16(payload),
        0,
        packs & 0xFF,
    )
    print(f"Compressed {len(raw)} -> {len(payload)} (+18 header = {len(payload)+18} B) in {packs} packs")
    return header + payload


def main():
    with open(SRC_PATH, "rb") as f:
        src_rnc = f.read()
    raw_1bpp_src = decompress_rnc(src_rnc)
    print(f"Decompressed source: {len(raw_1bpp_src)} bytes")
    packed_1bpp = pack_1bpp_msb(raw_1bpp_src)
    src_crc = zlib.crc32(packed_1bpp) & 0xFFFFFFFF
    print(f"Packed 1bpp: {len(packed_1bpp)} bytes (CRC32=0x{src_crc:08X})")

    rnc_1bpp = compress_rnc(packed_1bpp)

    # Round-trip verify
    check = decompress_rnc(rnc_1bpp)
    chk_crc = zlib.crc32(check) & 0xFFFFFFFF
    assert len(check) == len(packed_1bpp), f"len mismatch: {len(check)} != {len(packed_1bpp)}"
    assert chk_crc == src_crc, f"CRC mismatch: 0x{chk_crc:08X} != 0x{src_crc:08X}"
    print(f"Round-trip VERIFIED! CRC32=0x{chk_crc:08X}")

    with open(OUT_PATH, "wb") as f:
        f.write(rnc_1bpp)
    ratio = len(rnc_1bpp) / len(src_rnc)
    print(f"Saved {OUT_PATH}")
    print(f"Size comparison: {len(src_rnc):,} B -> {len(rnc_1bpp):,} B ({ratio*100:.1f}% of original)")


if __name__ == "__main__":
    main()
