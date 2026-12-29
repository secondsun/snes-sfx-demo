# Rob Northen Decompressor (SuperFX / X-GSU)

Decompresses **RNC Method 1** streams on the SuperFX (GSU / FX3) chip.

## API (`gsu_decompress.i`)

- `parseHeader rom_addr : header_out` — Parses the 18-byte RNC header from ROM into `RNC_HEADER` (caller sets `ROMB`).
- `initialize_buffer data_addr, bank, size_hi, size_lo` — Initializes `RNC_WORD_BUFFER` pointing past the 18-byte header. Note: `index`/`size` are stored as metadata only; bitstream reads track `bank`/`address` with LoROM `$FFFF → $8000` bank wrap.
- `read_buffer bit_count : out` / `peek_buffer bit_count : out` — Reads or peeks LSB-first bits from the bitstream.
- `read_source_byte : byte_out` — Reads a raw literal byte from `RNC_WORD_BUFFER` without disturbing the bit buffer.
- `init_hufftree address` / `decode_next table_addr : value` — Builds and queries RNC Huffman tables (`decode_next` bounds-checks against `nodeCount`).
- `decompress data_addr, bank, output, outCounter` — One-shot decompression into a flat buffer at `output`.
- `decompress_stream_init data_addr, bank, buf_base, buf_size, out_counter` + `decompress_frame frame_bytes : produced` — Resumable frame-sliced streaming decompression from ROM into a circular lookback buffer of size `buf_size` (all state persisted in `RNC_STREAM_STATE`).
- `decompress_ram_init src_addr, dst_addr, out_count` + `decompress_ram_slice slice_bytes : produced` (and one-shot wrapper `decompress_ram`) — High-speed resumable RAM-source RNC Method 1 decompressor for GSURAM-staged streams (such as MSU-1 frames in [`BadAppleDemo`](../BadAppleDemo/README.md)). Locks its hot decode loop, 256-byte O(1) Huffman prefix LUTs, literal copy, and `offset == 1` RLE fast path inside a single 16-byte-aligned 512-byte instruction cache window.

## Memory & Segments

State (`RNC_HEADER`, `RNC_WORD_BUFFER`, `RNC_STREAM_STATE`, `literalTable`, `lengthTable`, `positionTable`) is allocated in `.segment "GSURAM"`. Callers provide the destination/lookback buffer in GSURAM.

Note: In RNC Method 1, the second Huffman table (`lengthTable`) encodes match distance/offset and the third (`positionTable`) encodes match length.

## Unit Tests

- `X-GSU/tests/buffer_rnc` — Header parsing and 95 bitstream reads.
- `X-GSU/tests/hufftable_rnc` — Huffman table construction.
- `X-GSU/tests/decode_rnc` — Full one-shot decompression (342 bytes).
- `X-GSU/tests/decompress_stream_rnc` — Resumable streaming decompression with circular wrap-around and frame slicing.
- `X-GSU/tests/badapple_rnc` — Multi-pack Bad Apple 1bpp streaming decompression benchmark, bank-boundary coverage, and IEEE CRC32 validation.

## Demo

- [`X-GSU/BadAppleDemo`](../BadAppleDemo/README.md) — 256×192 @ 30.0 fps SuperFX 3 + MSU-1 video player powered by `decompress_ram_init` / `decompress_ram_slice`.
