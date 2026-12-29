# BadAppleDemo — SNES SuperFX 3 (FX3) + MSU-1 30 fps Video Player

A real-time **256×192 @ 30.0 fps** monochrome video and **44.1 kHz stereo** audio player for the **Super Nintendo Entertainment System (SNES)** powered by the **SuperFX 3 (FX3 / GSU)** coprocessor and **MSU-1**.

Every video frame is pre-ordered into SNES 8×8 1bpp tiles and compressed with **Rob Northen Compression (RNC Method 1)**. At runtime, the 65816 CPU streams compressed frames from `BadAppleDemo.msu` into GSURAM while playing synchronized CD-quality audio from `BadAppleDemo-1.pcm`, and the 21.47 MHz SuperFX coprocessor decompresses each frame in two pipelined half-frame slices directly from its 512-byte instruction cache.

---

## Specifications & Compression Metrics

| Property | Value |
| :--- | :--- |
| **Video Resolution** | `256×192` (`32×24` 8×8 tiles), centered vertically in 224-line NTSC (`BG1VOFS = -16`) |
| **Pixel Format** | 1bpp monochrome (`6,144 B/frame` raw) uploaded via zero-expansion `bp0`-only DMA into Mode 0 2bpp tiles (`bp1` stays `$00`) |
| **Frame Rate** | Locked **30.0 fps** (2 NTSC VBlanks per video frame, snapped to a free-running audio-locked clock for zero A/V drift) |
| **Audio** | 44.1 kHz, 16-bit signed stereo PCM via MSU-1 Track 1 (`BadAppleDemo-1.pcm`) |
| **Video Compression** | Per-frame **RNC Method 1** inside a custom `BAP1` container (`BadAppleDemo.msu`) |
| **Cartridge Config** | 128 KB Fast LoROM (`$80..$83`), SuperFX 3 (`ROM_CHIPSET = $17`), 32 KB Expansion RAM (`$70:0000..$70:7FFF`) |
| **Full PV Stats** (`6,573` frames, ~3m 39s) | `BadAppleDemo.sfc`: **128 KiB** (`131,072 B`) · `BadAppleDemo.msu`: **3.40 MiB** (`3,563,802 B`, avg **534.2 B/frame**, max **1,487 B**, ~**8.7%** of `40.38 MB` raw) · `BadAppleDemo-1.pcm`: **36.86 MiB** (`38,645,720 B`) |

---

## Prerequisites (Software to Install)

Install the following tools on your host machine before converting the video or building the ROM:

| Software | Version | Required For | Verify |
| :--- | :--- | :--- | :--- |
| **Git** | 2.x+ | Cloning [`retro-superfx`](https://github.com/secondsun/retro-superfx) with submodules | `git --version` |
| **FFmpeg** | 4.x+ | Extracting 44.1 kHz stereo PCM audio and `256×192` 30 fps grayscale frames in [`build_msu.py`](./build_msu.py) | `ffmpeg -version` |
| **Python 3** | 3.10+ | Running [`build_msu.py`](./build_msu.py) and [`recode_1bpp_rnc.py`](../tests/badapple_rnc/recode_1bpp_rnc.py) (**standard library only — no `pip` packages required**) | `python3 --version` |
| **JDK (Java)** | **26+** | Building and running [`sfx-optimizer`](https://github.com/secondsun/sfx-optimizer) (`sfx-optimizer.jar`) during `.sgs` compilation (Maven Wrapper `./mvnw` is bundled) | `java -version` |
| **GNU Make** | 4.x+ | Building the SNES ROM via [`libSFX.make`](../../libSFX/libSFX.make) | `make --version` |
| **C/C++ Toolchain** *(non-Linux x86-64 only)* | `gcc`/`g++` or `clang` | Rebuilding bundled `ca65`, `ld65`, and `superfamicheck` from source on macOS / ARM / Windows (Linux x86-64 binaries are already precompiled in `libSFX/tools/`) | `g++ --version` |
| **SNES Emulator** | FX3 + MSU-1 | Running `BadAppleDemo.sfc` with `BadAppleDemo.msu` and `BadAppleDemo-1.pcm`, and running headless Mesen tests (e.g. [Mesen 2](https://github.com/SourMesen/Mesen2) / FX3-enabled Mesen CE; see [snes-fx3](https://github.com/LimitedRunGames-Tech/snes-fx3)) | `Mesen --help` |

### Quick System Package Installation Examples

- **Debian / Ubuntu**:
  ```bash
  sudo apt update && sudo apt install -y git make python3 ffmpeg curl
  ```
- **Fedora**:
  ```bash
  sudo dnf install -y git make python3 ffmpeg curl
  ```
- **Arch Linux**:
  ```bash
  sudo pacman -S git make python ffmpeg curl
  ```
- **macOS (Homebrew)**:
  ```bash
  brew install git make python ffmpeg
  ```

> **JDK 26+**: Install OpenJDK 26+ (for example via [Adoptium](https://adoptium.net/), [SDKMAN!](https://sdkman.io/), or your OS package manager) and ensure `java` is on your `PATH`.

---

## Step 1: Clone `retro-superfx` and Build the Toolchain

`BadAppleDemo` uses [`sfx-optimizer`](https://github.com/secondsun/sfx-optimizer) (from the parent [`retro-superfx`](https://github.com/secondsun/retro-superfx) umbrella workspace) to compile [`SuperFX.sgs`](./SuperFX.sgs) before assembling with `ca65`.

1. **Clone the umbrella workspace with all submodules**:
   ```bash
   git clone --recurse-submodules https://github.com/secondsun/retro-superfx.git
   cd retro-superfx
   ```
   *(If you already cloned without `--recurse-submodules`, run `git submodule update --init --recursive`.)*

2. **Build and install the upstream JVM artifacts (including `sfx-optimizer.jar`)**:
   ```bash
   ./tools/install-local.sh
   ```
   This builds and installs [`java-language-server`](https://github.com/secondsun/java-language-server) → [`retro-common`](https://github.com/secondsun/retro-common) → [`sfx-optimizer`](https://github.com/secondsun/sfx-optimizer) into `~/.m2` and produces `sfx-optimizer/target/sfx-optimizer.jar`.

   *(Alternatively, run `./tools/build-all.sh --install --skip-tests` to compile the entire workspace without running the JVM test suites.)*

3. **Non-Linux x86-64 hosts only (macOS, ARM Linux, Cygwin/MSYS2)**:
   Precompiled Linux x86-64 binaries for `ca65`, `ld65`, and `superfamicheck` are already checked in under `snes-sfx-demo/libSFX/tools/`. On other operating systems or CPU architectures, compile them once from source:
   ```bash
   make -C snes-sfx-demo/libSFX cc65 superfamicheck
   ```

---

## Step 2: Download the Original Bad Apple!! Video

The source video and audio are **not** committed to this repository (`.msu` and `.pcm` outputs are `.gitignore`d). Download the original *Bad Apple!!* shadow-art PV from the Internet Archive:

- **Internet Archive page**: https://archive.org/details/bad-apple-pv_202307
- **Original file**: `【東方】Bad Apple!! ＰＶ【影絵】.mp4` (`19,542,433` bytes / ~18.6 MiB, MPEG4)

### Option A — Download in a Browser
1. Open [https://archive.org/details/bad-apple-pv_202307](https://archive.org/details/bad-apple-pv_202307).
2. In the **Download Options** panel on the right, click **MPEG4** to download `【東方】Bad Apple!! ＰＶ【影絵】.mp4`.
3. Save (or rename) the file somewhere convenient outside or inside a scratch path, e.g. `~/Downloads/bad_apple.mp4`.

### Option B — Download from the Command Line
Save directly to an ASCII filename (`bad_apple.mp4`) using `curl` or `wget`:

```bash
# Using curl
curl -L -o bad_apple.mp4 \
  "https://archive.org/download/bad-apple-pv_202307/%E3%80%90%E6%9D%B1%E6%96%B9%E3%80%91Bad%20Apple%21%21%20%EF%BC%B0%EF%BC%B6%E3%80%90%E5%BD%B1%E7%B5%B5%E3%80%91.mp4"

# Or using wget
wget -O bad_apple.mp4 \
  "https://archive.org/download/bad-apple-pv_202307/%E3%80%90%E6%9D%B1%E6%96%B9%E3%80%91Bad%20Apple%21%21%20%EF%BC%B0%EF%BC%B6%E3%80%90%E5%BD%B1%E7%B5%B5%E3%80%91.mp4"
```

---

## Step 3: Convert the Video to RNC Compressed Format (`build_msu.py`)

Run [`build_msu.py`](./build_msu.py) to convert the downloaded MP4 into both MSU-1 data files (`BadAppleDemo.msu` and `BadAppleDemo-1.pcm`):

```bash
cd snes-sfx-demo/X-GSU/BadAppleDemo
python3 build_msu.py /path/to/bad_apple.mp4
```

> **Quick smoke test**: Pass `--max-frames 300` (10 seconds of video at 30 fps) to generate a small test pack in a couple of seconds:
> ```bash
> python3 build_msu.py /path/to/bad_apple.mp4 --max-frames 300
> ```

### Command-Line Options

| Argument | Default | Description |
| :--- | :--- | :--- |
| `input_mp4` | *(required)* | Path to the downloaded Bad Apple MP4 (or any FFmpeg-readable video file) |
| `--out-dir DIR` | `BadAppleDemo/` directory | Destination directory for `BadAppleDemo.msu` and `BadAppleDemo-1.pcm` |
| `--fps FPS` | `30` | Target video frame rate (the SNES player locks playback to 30.0 fps) |
| `--max-frames N` | `0` (all frames) | Limit conversion to the first `N` video frames (`0` converts the entire video) |

### What `build_msu.py` Does

1. **Audio extraction (`extract_pcm`)**:
   - Invokes `ffmpeg -i <mp4> -vn -ac 2 -ar 44100 -f s16le -` to decode 44.1 kHz, 16-bit signed little-endian stereo PCM.
   - Prepends the 8-byte MSU-1 audio header (`"MSU1"` magic + `uint32 LE` loop point `0`) and writes **`BadAppleDemo-1.pcm`**.
2. **Frame extraction & SNES 1bpp tile swizzling (`extract_and_pack_msu`)**:
   - Invokes `ffmpeg` with `-vf fps=30,scale=256:192:flags=area,format=gray` to stream raw 8-bit grayscale frames.
   - Thresholds pixels at `>= 128` (`1` = white, `0` = black) and packs them MSB-first into **`32×24` SNES 8×8 1bpp tiles** (`6,144` bytes per frame) so the SNES can DMA them straight into VRAM with zero CPU bit-swizzling.
3. **Parallel RNC Method 1 compression**:
   - Imports the pure-Python RNC Method 1 encoder/decoder from [`../tests/badapple_rnc/recode_1bpp_rnc.py`](../tests/badapple_rnc/recode_1bpp_rnc.py).
   - Compresses every 6,144-byte frame across all CPU cores using `multiprocessing.Pool`, running automatic round-trip decompression assertions on frames `0`, `500`, `1500`, and `3000`.
4. **`BAP1` container packing**:
   - Writes **`BadAppleDemo.msu`** with a 16-byte header, an 8-byte-per-frame lookup table, and all concatenated RNC Method 1 blobs:

```text
BadAppleDemo.msu ("BAP1" Container, Little-Endian)
├── 0x00..0x03 : Magic "BAP1" (4 bytes)
├── 0x04..0x07 : frame_count (uint32 LE — e.g. 6573)
├── 0x08..0x0B : frame_raw_size (uint32 LE — 6144)
├── 0x0C..0x0F : reserved (uint32 LE — 0)
├── 0x10..     : frame_count × 8-byte entries:
│                ├── offset    (uint32 LE — byte offset in .msu)
│                └── comp_size (uint32 LE — compressed RNC blob size, <= 4096 B)
└── payload    : Concatenated RNC Method 1 blobs ("RNC\x01" 18-byte header + bitstream)
```

---

## Step 4: Build the SNES ROM (`BadAppleDemo.sfc`)

From the `retro-superfx` umbrella root:

```bash
make -C snes-sfx-demo/X-GSU/BadAppleDemo
```

Or from inside `snes-sfx-demo/X-GSU/BadAppleDemo/`:

```bash
make           # Incremental build
make clean all # Clean rebuild
```

> **Custom `sfx-optimizer.jar` path**: By default, [`libSFX.make`](../../libSFX/libSFX.make) runs `java -jar ../../libSFX/../../sfx-optimizer/target/sfx-optimizer.jar`. If your JAR lives elsewhere, pass `sfx_opt`:
> ```bash
> make sfx_opt="java -jar /path/to/sfx-optimizer.jar"
> ```

### Build Pipeline Breakdown

Running `make` invokes [`libSFX.make`](../../libSFX/libSFX.make), which executes four stages:

1. **SuperFX Optimization (`sfx-optimizer.jar`)**: Expands `.include` directives in [`SuperFX.sgs`](./SuperFX.sgs) (including [`../rnc/gsu_decompress.i`](../rnc/gsu_decompress.i)), performs Chaitin-Briggs register allocation, `R10` stack spill analysis, inlining, peephole optimization, `.dbg` source-line mapping, and `.d` header dependency generation → `.build/SuperFX.opt.sgs`.
2. **Assembly (`ca65`)**: Assembles [`MainCPU.s`](./MainCPU.s), `.build/SuperFX.opt.sgs` (`-D TARGET_GSU`), and the `libSFX` 65816/SPC700 runtime objects.
3. **Linking (`ld65`)**: Links all objects according to [`Map.cfg`](./Map.cfg) (`4 × 32 KB` LoROM banks, `GSUCODE` in `ROM3`, `GSURAM` in Bank `$70`, WRAM-resident `MAIN_LOOP` and `VBLANK`) → `BadAppleDemo.sfc`, `BadAppleDemo.cpu.sym`, and `BadAppleDemo.dbg`.
4. **Checksum Repair (`superfamicheck -f`)**: Fixes and validates the internal SNES ROM header checksum.

---

## Step 5: Run & Verify

### Playing the Demo in an Emulator

Ensure all three files sit in the **same directory** with matching base names:

```text
BadAppleDemo/
├── BadAppleDemo.sfc     # 128 KB SNES + SuperFX 3 ROM (from Step 4)
├── BadAppleDemo.msu     # RNC-compressed video container (from Step 3)
└── BadAppleDemo-1.pcm   # 44.1 kHz stereo MSU-1 audio track (from Step 3)
```

Open `BadAppleDemo.sfc` in a SuperFX 3 (`$17`) + MSU-1 capable SNES emulator (such as FX3-enabled **Mesen 2 / Mesen CE**).

> **Missing MSU-1 / Media Check**: On boot, [`MainCPU.s`](./MainCPU.s) verifies the `"S-MSU1"` hardware signature at `$2002..$2007`, validates the `"BAP1"` magic and frame count in `BadAppleDemo.msu`, and starts Track 1 (`BadAppleDemo-1.pcm`). If MSU-1 or either companion file is missing, the ROM displays a crimson **`MSU-1 REQUIRED`** alert screen and halts cleanly.

### Optional: Live SuperFX FPS Overlay in Mesen

[`MainCPU.s`](./MainCPU.s) exports `VRAM_screen_select` in `BadAppleDemo.cpu.sym`, making it directly compatible with [`X-GSU/utilities/superfx-fps.lua`](../utilities/superfx-fps.lua):

- **Interactive**: In Mesen, open **Debug → Script Window → Open**, load `snes-sfx-demo/X-GSU/utilities/superfx-fps.lua`, and click **Run** to see live 30.0 fps telemetry on screen.
- **Headless**:
  ```bash
  Mesen --testrunner snes-sfx-demo/X-GSU/utilities/superfx-fps.lua snes-sfx-demo/X-GSU/BadAppleDemo/BadAppleDemo.sfc
  ```

### Optional: Run the Automated RNC Decompressor Unit Tests

From the `retro-superfx` umbrella root, verify the underlying SuperFX RNC Method 1 decompressor in headless Mesen CE using [`tools/run-sfx-test.sh`](https://github.com/secondsun/retro-superfx/blob/prototype/tools/run-sfx-test.sh):

```bash
./tools/run-sfx-test.sh badapple_rnc 30
./tools/run-sfx-test.sh decompress_stream_rnc 15
./tools/run-sfx-test.sh decode_rnc 15
./tools/run-sfx-test.sh buffer_rnc 10
./tools/run-sfx-test.sh hufftable_rnc 10
```

---

## Architecture Overview

```mermaid
flowchart LR
    MSU["BadAppleDemo.msu\n(BAP1 + RNC frames)"] -->|"Active display:\n32x-unrolled FastROM copy"| SRC["GSURAM\nRNC_SRC_BUF (4 KB)"]
    PCM["BadAppleDemo-1.pcm\n(MSU-1 Track 1)"] -->|"44.1 kHz stereo\ncontinuous hardware play"| AUDIO["SNES Audio Out"]
    SRC -->|"Half 0 (3,072 B): GSU_Code\nHalf 1 (3,072 B): GSU_SecondHalf"| GSU["SuperFX 3 (21.47 MHz)\n512B Cache-Locked RNC Kernel\n+ 256B O(1) Huffman LUTs"]
    GSU --> FB["GSURAM\nFRAME_BUF (6,144 B)"]
    FB -->|"VBlank Phase 0: 3,072 B bp0 DMA\nVBlank Phase 1: 3,072 B bp0 DMA + flip"| VRAM["Double-Buffered VRAM\nScreen 1 ($0000) / Screen 2 ($4000)"]
    VRAM --> PPU["SNES PPU Mode 0 BG1\n256x192 @ 30.0 fps"]
```

### Key Performance Techniques

- **Zero-Expansion `bp0`-Only VRAM DMA**: At boot, VRAM `$0000..$FFFF` is zeroed so bitplane 1 (the high byte of every 2bpp word) stays `$00` permanently. Each VBlank sets `VMAIN = $00` (increment `VMADD` on `VMDATAL` `$2118` write) and DMAs 3,072 raw 1bpp bytes directly into `VMDATAL`, cutting VRAM transfer bandwidth in half (`6,144 B/frame` instead of `12,288 B/frame`).
- **2-VBlank Half-Frame Pipeline**:
  - **VBlank Phase 0**: DMAs Half 0 (`FRAME_BUF[0..3071]`) to the back VRAM buffer and immediately starts `GSU_SecondHalf`.
  - **VBlank Phase 1**: DMAs Half 1 (`FRAME_BUF[3072..6143]`), flips `BG12NBA` to show the finished frame, snaps `frame_idx` to the audio-locked `target_frame_idx`, and signals the WRAM main loop to fetch the next frame.
  - **Active Display (`Main2`)**: Copies the next compressed RNC frame from `$2001` (`MSU_READ`) into `RNC_SRC_BUF` via a FastROM 32×-unrolled loop (`msu_copy_to_gsuram_fast`) and kicks off `GSU_Code` for the next frame's Half 0.
- **Single 512-Byte Cache-Locked RNC Kernel**: [`decompress_ram_init` / `decompress_ram_slice`](../rnc/gsu_decompress.i) executes directly from cached ROM3 (`PBR = $03`). Cold Huffman table initialization builds three 256-byte prefix LUTs (`RNC_LUT_LIT`, `RNC_LUT_OFF`, `RNC_LUT_LEN`) before `_rnc_ram_run_slice` executes a single 16-byte-aligned `cache` instruction locking the entire hot subchunk decoder, literal hardware `loop` copy, and LZ77 match copy (with a ~5–6 cycle/byte `offset == 1` RLE fast path) inside 512 bytes. CBR stays locked across Half 0, Half 1, and every subsequent frame.

---

## Project File Layout

| File | Purpose |
| :--- | :--- |
| [`MainCPU.s`](./MainCPU.s) | 65816 host driver: MSU-1 detection & `"MSU-1 REQUIRED"` error screen, 32×-unrolled FastROM MSU-1 copy, audio-locked 30 fps 2-phase VBlank DMA scheduler |
| [`SuperFX.sgs`](./SuperFX.sgs) | SuperFX entry points (`GSU_Code` for Half 0, `GSU_SecondHalf` for Half 1) and GSURAM buffer reservations (`RNC_SRC_BUF`, `FRAME_BUF`, `HALF_READY`) |
| [`build_msu.py`](./build_msu.py) | Python 3 + FFmpeg converter generating `BadAppleDemo.msu` (`BAP1` + RNC Method 1) and `BadAppleDemo-1.pcm` (`MSU1` PCM) |
| [`Makefile`](./Makefile) | libSFX project Makefile (`name := BadAppleDemo`, `debug := 1`) |
| [`libSFX.cfg`](./libSFX.cfg) | SNES ROM header configuration (`ROM_CHIPSET = $17` FX3, `ROM_ROMSIZE = $07` 128 KB, `ROM_EXPRAMSIZE = $05` 32 KB) |
| [`Map.cfg`](./Map.cfg) | `ld65` memory map (`4 × 32 KB` LoROM banks, `GSUCODE` in `ROM3`, `GSURAM` in Bank `$70`, WRAM-resident `MAIN_LOOP`/`VBLANK`) |

---

## `retro-superfx` Tools & Utilities Used

### Umbrella Workspace & Compiler Toolchain

| Tool / Repository | Role in `BadAppleDemo` |
| :--- | :--- |
| **[`retro-superfx`](https://github.com/secondsun/retro-superfx)** | Umbrella workspace coordinating the compiler, LSP, and SNES homebrew repositories |
| **[`sfx-optimizer`](https://github.com/secondsun/sfx-optimizer)** | SuperFX compiler pass invoked by `libSFX.make` to compile `SuperFX.sgs` + `gsu_decompress.i` (Chaitin-Briggs register allocation, `R10` spill lowering, inlining, peephole optimization, `.dbg` line mapping, Make `.d` depfiles; see [Pipeline Integration Doc](https://github.com/secondsun/retro-superfx/blob/prototype/docs/sfx-optimizer-pipeline-integration.md)) |
| **[`retro-common`](https://github.com/secondsun/retro-common)** | CA65 / 65816 / SuperFX lexer, parser, AST, and ISA model (upstream dependency of `sfx-optimizer`) |
| **[`java-language-server`](https://github.com/secondsun/java-language-server)** | Pure-Java LSP models installed alongside `retro-common` by `install-local.sh` |
| **[`retro-lsp`](https://github.com/secondsun/retro-lsp)** *(optional)* | SuperFX / 65816 Language Server & VS Code extension for editing `.s`, `.sgs`, and `.i` sources with live diagnostics and register analysis |
| **[`tools/install-local.sh`](https://github.com/secondsun/retro-superfx/blob/prototype/tools/install-local.sh)** | Builds and installs `java-language-server` → `retro-common` → `sfx-optimizer` locally (producing `sfx-optimizer.jar`) |
| **[`tools/build-all.sh`](https://github.com/secondsun/retro-superfx/blob/prototype/tools/build-all.sh)** | Full multi-project workspace build and verification script |
| **[`tools/run-sfx-test.sh`](https://github.com/secondsun/retro-superfx/blob/prototype/tools/run-sfx-test.sh)** | Automated headless Mesen CE runner for `X-GSU/tests/` suites |

### In-Repo `snes-sfx-demo` Frameworks & Utilities

| Component | Path | Role |
| :--- | :--- | :--- |
| **libSFX SDK & Build Rules** | [`../../libSFX/README.md`](../../libSFX/README.md) · [`../../libSFX/libSFX.make`](../../libSFX/libSFX.make) | SNES initialization, NMI/VBlank runtime, `CPU_MSU.i` register definitions, and bundled [`cc65`](https://cc65.github.io/) (`ca65`/`ld65`) & [`SuperFamicheck`](https://github.com/Optiroc/SuperFamicheck) |
| **X-GSU Macro DSL** | [`../README.md`](../README.md) · [`../common/cpu_macros.i`](../common/cpu_macros.i) · [`../common/function.i`](../common/function.i) · [`../common/stack.i`](../common/stack.i) · [`../common/structs.i`](../common/structs.i) | Structured SuperFX `function`/`call`/`register` macros, `R10` stack helpers, and 65816 GSU control macros (`sfx_init_gsu`, `sfx_gsu_start`, `sfx_gsu_running`) |
| **SuperFX RNC Decompressor** | [`../rnc/README.md`](../rnc/README.md) · [`../rnc/gsu_decompress.i`](../rnc/gsu_decompress.i) | Cache-locked RAM-source RNC Method 1 streaming decompressor (`decompress_ram_init`, `decompress_ram_slice`) |
| **RNC Method 1 Python Codec** | [`../tests/badapple_rnc/recode_1bpp_rnc.py`](../tests/badapple_rnc/recode_1bpp_rnc.py) | Pure-Python RNC Method 1 LZ77/Huffman encoder & round-trip decoder imported by [`build_msu.py`](./build_msu.py) |
| **SNES UI Font Tiles** | [`../snes_ui/README.md`](../snes_ui/README.md) · [`../snes_ui/ui_font_tiles.i`](../snes_ui/ui_font_tiles.i) | 8×8 ASCII font tiles rendered on the `"MSU-1 REQUIRED"` boot alert screen |
| **SuperFX FPS Overlay** | [`../utilities/superfx-fps.lua`](../utilities/superfx-fps.lua) | Real-time Mesen OSD & console logger tracking `VRAM_screen_select` buffer swaps |
| **RNC Regression Tests** | [`../tests/badapple_rnc/`](../tests/badapple_rnc/) · [`../tests/decompress_stream_rnc/`](../tests/decompress_stream_rnc/) | Automated Mesen CE tests validating multi-pack streaming RNC decompression, CRC32 integrity, and cycles/byte throughput |

---

## Credits & Source Material

- **Bad Apple!! Shadow Art PV**: *【東方】 Bad Apple!! ＰＶ【影絵】* — archived at [https://archive.org/details/bad-apple-pv_202307](https://archive.org/details/bad-apple-pv_202307).
- **libSFX**: Bare-metal SNES development SDK by David Lindecrantz ([optiroc/libSFX](https://github.com/Optiroc/libSFX)).
- **SuperFX 3 (FX3)**: Architecture documentation by Randy Linden ([DOOM-FX](https://github.com/RandalLinden/DOOM-FX/tree/master/docs)) and [snes-fx3](https://github.com/LimitedRunGames-Tech/snes-fx3).
