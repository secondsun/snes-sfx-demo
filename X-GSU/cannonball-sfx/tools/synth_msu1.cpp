// =============================================================================
// synth_msu1.cpp — Headless Offline YM2151 + SegaPCM MSU-1 Audio Synthesizer
//
// Compiles directly against ref/cannonball/src/main/hwaudio/ (ym2151, segapcm,
// soundchip) and engine/audio/osound.cpp to render authentic OutRun Rev B music
// tracks into SNES MSU-1 format ("MSU1" + uint32 loop sample + 44.1 kHz S16LE
// stereo PCM):
//   Track 1: Magical Sound Shower (sound::MUSIC_MAGICAL)
//   Track 2: Passing Breeze       (sound::MUSIC_BREEZE)
//   Track 3: Splash Wave          (sound::MUSIC_SPLASH)
//   Track 4: Last Wave            (sound::MUSIC_LASTWAVE)
//
// Clean-room notice: reads arcade ROMs strictly at build time from --rom-dir
// and writes outputs only to --out-dir (gitignored gen/).
// =============================================================================

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <unordered_map>
#include <vector>

#include "engine/audio/commands.hpp"
#include "engine/audio/osound.hpp"
#include "engine/audio/osoundadr.hpp"
#include "hwaudio/segapcm.hpp"
#include "hwaudio/ym2151.hpp"
#include "roms.hpp"

namespace fs = std::filesystem;

// -----------------------------------------------------------------------------
// Minimal RomLoader / Roms definitions (no Boost or SDL2 dependency)
// -----------------------------------------------------------------------------
RomLoader::RomLoader() : rom(nullptr), length(0), loaded(false), load(nullptr) {}
RomLoader::~RomLoader() {
    if (rom != nullptr) {
        delete[] rom;
        rom = nullptr;
    }
}
void RomLoader::init(const uint32_t len) {
    if (rom != nullptr) {
        delete[] rom;
    }
    length = len;
    rom = new uint8_t[len];
    std::memset(rom, 0, len);
    loaded = false;
}
void RomLoader::unload(void) {
    if (rom != nullptr) {
        delete[] rom;
        rom = nullptr;
    }
    length = 0;
    loaded = false;
}
int RomLoader::load_rom(const char*, const int, const int, const int, const uint8_t, const bool) { return 1; }
int RomLoader::load_crc32(const char*, const int, const int, const int, const uint8_t, const bool) { return 1; }
int RomLoader::load_binary(const char*) { return 1; }
int RomLoader::create_map() { return 1; }
int RomLoader::filesize(const char*) { return 0; }

Roms::Roms() : rom0p(nullptr), rom1p(nullptr), jap_rom_status(-1) {}
Roms::~Roms() {}
bool Roms::load_revb_roms(bool) { return false; }
bool Roms::load_japanese_roms() { return false; }
int Roms::load_pcm_rom(bool) { return 1; }
bool Roms::load_ym_data(const char*) { return false; }

Roms roms;

// -----------------------------------------------------------------------------
// CRC32 helper (IEEE 802.3) for resilient ROM file lookup
// -----------------------------------------------------------------------------
static uint32_t compute_crc32(const uint8_t* data, size_t len) {
    static uint32_t table[256];
    static bool init = false;
    if (!init) {
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
        init = true;
    }
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; ++i) {
        c = table[(c ^ data[i]) & 0xFFu] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFu;
}

static bool load_rom_chunk(
    const fs::path& rom_dir,
    const std::unordered_map<uint32_t, fs::path>& crc_map,
    const char* filename,
    uint32_t expected_crc,
    uint8_t* dst,
    size_t dst_offset,
    size_t expected_len
) {
    fs::path chosen = rom_dir / filename;
    if (!fs::exists(chosen)) {
        auto it = crc_map.find(expected_crc);
        if (it == crc_map.end()) {
            std::cerr << "[synth_msu1] Missing ROM: " << filename
                      << " (crc32=0x" << std::hex << expected_crc << std::dec << ")\n";
            return false;
        }
        chosen = it->second;
    }
    std::ifstream in(chosen, std::ios::binary);
    if (!in) {
        std::cerr << "[synth_msu1] Cannot open ROM: " << chosen << "\n";
        return false;
    }
    in.read(reinterpret_cast<char*>(dst + dst_offset), static_cast<std::streamsize>(expected_len));
    if (static_cast<size_t>(in.gcount()) != expected_len) {
        std::cerr << "[synth_msu1] Short read on ROM: " << chosen << "\n";
        return false;
    }
    return true;
}

static bool load_audio_roms(const fs::path& rom_dir) {
    std::unordered_map<uint32_t, fs::path> crc_map;
    if (fs::exists(rom_dir) && fs::is_directory(rom_dir)) {
        for (const auto& entry : fs::directory_iterator(rom_dir)) {
            if (!entry.is_regular_file()) continue;
            auto sz = entry.file_size();
            if (sz == 0 || sz > 0x40000) continue;
            std::ifstream in(entry.path(), std::ios::binary);
            if (!in) continue;
            std::vector<uint8_t> buf(sz);
            in.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(sz));
            crc_map[compute_crc32(buf.data(), buf.size())] = entry.path();
        }
    }

    roms.z80.init(0x10000);
    if (!load_rom_chunk(rom_dir, crc_map, "epr-10187.88", 0xa10abaa9u, roms.z80.rom, 0x0000, 0x8000)) {
        return false;
    }
    roms.z80.loaded = true;

    roms.pcm.init(0x60000);
    std::memset(roms.pcm.rom, 0x80, 0x60000); // unsigned 8-bit PCM silence center
    struct PcmRomSpec {
        const char* name;
        size_t offset;
        uint32_t crc;
    };
    const PcmRomSpec pcm_specs[] = {
        {"opr-10193.66", 0x00000, 0xbcd10ddeu},
        {"opr-10192.67", 0x10000, 0x770f1270u},
        {"opr-10191.68", 0x20000, 0x20a284abu},
        {"opr-10190.69", 0x30000, 0x7cab70e2u},
        {"opr-10189.70", 0x40000, 0x01366b54u},
        {"opr-10188.71", 0x50000, 0xbad30ad9u},
    };
    for (const auto& s : pcm_specs) {
        if (!load_rom_chunk(rom_dir, crc_map, s.name, s.crc, roms.pcm.rom, s.offset, 0x8000)) {
            return false;
        }
    }
    roms.pcm.loaded = true;
    return true;
}

// -----------------------------------------------------------------------------
// Exact All-Channel Z80 MML Timing Tracer (computes intro & loop ticks at 125 Hz)
// -----------------------------------------------------------------------------
struct TrackTiming {
    bool loops;
    uint32_t loop_start_ticks;
    uint32_t end_ticks;
};

enum class ChannelStatus {
    Disabled,
    Loop,
    End,
};

struct ChannelTiming {
    ChannelStatus status;
    uint32_t loop_start_ticks;
    uint32_t end_ticks;
};

static uint64_t gcd_u64(uint64_t a, uint64_t b) {
    while (b != 0) {
        uint64_t t = a % b;
        a = b;
        b = t;
    }
    return a;
}

static uint64_t lcm_u64(uint64_t a, uint64_t b) {
    if (a == 0 || b == 0) return 0;
    return (a / gcd_u64(a, b)) * b;
}

static ChannelTiming trace_mml_channel(const uint8_t* z80, uint16_t ch_adr) {
    auto r16 = [&](uint16_t a) -> uint16_t {
        return static_cast<uint16_t>(z80[a] | (z80[a + 1] << 8));
    };

    uint8_t flags = z80[ch_adr];
    uint8_t fm_flags = z80[ch_adr + 1];
    if ((flags & 0x80u) == 0) {
        return {ChannelStatus::Disabled, 0, 0};
    }

    uint8_t tempo = z80[ch_adr + 2];
    uint16_t pos = r16(static_cast<uint16_t>(ch_adr + 7));
    uint8_t mem_off = z80[ch_adr + 0x0A];
    uint8_t fm_marker = z80[ch_adr + 0x0D];

    std::unordered_map<uint8_t, uint16_t> stack;
    std::unordered_map<uint8_t, uint8_t> loops;
    std::unordered_map<uint16_t, uint32_t> first_seen_tick;

    uint32_t ticks = 0;
    first_seen_tick[pos] = 0;

    constexpr uint8_t MML_PCM_FINALIZE = 0x19;

    for (int step = 0; step < 500000; ++step) {
        uint8_t b = z80[pos];
        if (b < 0x80 || b >= 0xBF) {
            pos++;
            uint16_t dur = z80[pos];
            if (fm_marker & 2) {
                if (fm_marker & 1) {
                    fm_marker &= ~1;
                    pos++;
                    dur = static_cast<uint16_t>(dur + (z80[pos] << 8));
                }
            } else {
                dur = static_cast<uint16_t>(tempo * dur);
            }
            pos++;
            ticks += dur;
        } else {
            uint8_t cmd = b & 0x3F;
            pos++;
            switch (cmd) {
                case mml::TEMPO:
                    tempo = z80[pos++];
                    break;
                case mml::SAMPLE_LEVEL:
                    // Hardware check from osound.cpp:676:
                    // BIT_6 (0x40) == 1 => PCM channel (2 bytes: vol_l, vol_r)
                    // BIT_6 (0x40) == 0 => YM channel (1 byte: FM_MARKER)
                    if (!(fm_flags & 0x40)) {
                        fm_marker = z80[pos++];
                    } else {
                        pos += 2;
                    }
                    break;
                case mml::SEAMLESS:
                case mml::NOISE_ON:
                case mml::PITCH_BEND_END:
                case mml::NOISE_OFF:
                case mml::RIGHT_CH_ONLY:
                case mml::LEFT_CH_ONLY:
                case mml::BOTH_CH:
                    break;
                case mml::END_FM_TRACK:
                case MML_PCM_FINALIZE:
                    return {ChannelStatus::End, 0, ticks};
                case mml::SET_TL:
                case mml::KEY_FRACTIONS:
                case mml::TRANSPOSE:
                case mml::LOAD_PATCH:
                case mml::VOICE_PITCH:
                    pos++;
                    break;
                case mml::CALL: {
                    uint16_t target = r16(pos);
                    mem_off = static_cast<uint8_t>(mem_off - 2);
                    stack[mem_off] = static_cast<uint16_t>(pos + 2);
                    pos = target;
                    break;
                }
                case mml::RET:
                    pos = stack[mem_off];
                    mem_off = static_cast<uint8_t>(mem_off + 2);
                    break;
                case mml::LOOP_FOREVER: {
                    uint16_t target = r16(pos);
                    auto it = first_seen_tick.find(target);
                    if (it != first_seen_tick.end()) {
                        return {ChannelStatus::Loop, it->second, ticks};
                    }
                    // Unconditional GOTO into shared MML stream (e.g. Passing Breeze ch01/ch02 -> ch00)
                    pos = target;
                    break;
                }
                case mml::LOOP: {
                    uint8_t lid = z80[pos];
                    uint8_t lcnt = z80[pos + 1];
                    uint16_t target = r16(static_cast<uint16_t>(pos + 2));
                    if (loops[lid] == 0) loops[lid] = lcnt;
                    if (--loops[lid] != 0) {
                        pos = target;
                    } else {
                        pos = static_cast<uint16_t>(pos + 4);
                    }
                    break;
                }
                case mml::PITCH_BEND_START:
                    pos = static_cast<uint16_t>(pos + 3);
                    break;
                case mml::FIXED_TEMPO:
                    fm_marker |= 2;
                    break;
                case mml::LONG:
                    fm_marker |= 1;
                    break;
                default:
                    return {ChannelStatus::End, 0, ticks};
            }
        }
        if (first_seen_tick.find(pos) == first_seen_tick.end()) {
            first_seen_tick[pos] = ticks;
        }
    }
    return {ChannelStatus::End, 0, ticks};
}

static TrackTiming trace_mml_track(uint16_t ptr_adr) {
    const uint8_t* z80 = roms.z80.rom;
    auto r16 = [&](uint16_t a) -> uint16_t {
        return static_cast<uint16_t>(z80[a] | (z80[a + 1] << 8));
    };

    uint16_t hdr = r16(ptr_adr);
    uint8_t nch = z80[hdr];
    if (nch == 0) return {false, 0, 125 * 60};

    uint32_t max_end_ticks = 0;
    uint32_t max_loop_start_ticks = 0;
    uint64_t composite_loop_ticks = 1;
    bool has_loop = false;
    bool any_end = false;

    for (uint8_t c = 0; c < nch; ++c) {
        uint16_t ch_adr = r16(static_cast<uint16_t>(hdr + 1 + c * 2));
        ChannelTiming res = trace_mml_channel(z80, ch_adr);
        if (res.status == ChannelStatus::Disabled) {
            continue;
        }
        if (res.end_ticks > max_end_ticks) {
            max_end_ticks = res.end_ticks;
        }
        if (res.status == ChannelStatus::End) {
            any_end = true;
        } else if (res.status == ChannelStatus::Loop) {
            has_loop = true;
            if (res.loop_start_ticks > max_loop_start_ticks) {
                max_loop_start_ticks = res.loop_start_ticks;
            }
            if (res.end_ticks > res.loop_start_ticks) {
                uint64_t ll = static_cast<uint64_t>(res.end_ticks - res.loop_start_ticks);
                composite_loop_ticks = lcm_u64(composite_loop_ticks, ll);
            }
        }
    }

    if (has_loop && !any_end) {
        // All active channels loop: align loop point at max(loop_start) and render
        // full composite LCM loop so every FM & PCM drum channel wraps in exact phase.
        uint64_t aligned_end = static_cast<uint64_t>(max_loop_start_ticks) + composite_loop_ticks;
        if (aligned_end < max_end_ticks) {
            aligned_end = max_end_ticks;
        }
        return {true, max_loop_start_ticks, static_cast<uint32_t>(aligned_end)};
    }

    if (has_loop && any_end) {
        // Mixed END + LOOP channels (e.g. Splash Wave): render through full all-channel
        // end and wrap over the composite LCM loop length of the looping channels.
        uint32_t loop_start = 0;
        if (composite_loop_ticks > 1 && max_end_ticks > composite_loop_ticks) {
            loop_start = static_cast<uint32_t>(max_end_ticks - composite_loop_ticks);
        }
        return {true, loop_start, max_end_ticks};
    }

    // Pure one-shot track (e.g. Last Wave): all channels end naturally.
    return {false, 0, max_end_ticks > 0 ? max_end_ticks : 125 * 60};
}

// -----------------------------------------------------------------------------
// Synthesize one OutRun track to a valid MSU-1 .pcm file
// -----------------------------------------------------------------------------
static bool synthesize_track(
    int track_id,
    const char* track_name,
    uint8_t sound_cmd,
    uint16_t z80_data_adr,
    const fs::path& out_pcm,
    double max_seconds
) {
    constexpr int32_t SAMPLE_RATE = 44100;
    constexpr int32_t FPS = 60;
    constexpr uint32_t SOUND_CLOCK = 4000000;
    constexpr int32_t FRAME_SAMPLES = SAMPLE_RATE / FPS; // 735 exact stereo frames/video frame

    TrackTiming timing = trace_mml_track(z80_data_adr);
    double detected_end_sec = static_cast<double>(timing.end_ticks) / 125.0;
    double detected_loop_sec = static_cast<double>(timing.loop_start_ticks) / 125.0;

    // For non-looping Last Wave (or if capped), add a short 1.5s reverb tail if uncapped.
    double render_sec = timing.loops ? detected_end_sec : (detected_end_sec + 1.5);
    if (max_seconds > 0.0 && render_sec > max_seconds) {
        render_sec = max_seconds;
        if (detected_loop_sec >= render_sec) {
            detected_loop_sec = 0.0;
        }
    }

    uint32_t total_frames = static_cast<uint32_t>(render_sec * FPS + 0.5);
    if (total_frames < FPS) total_frames = FPS;
    uint32_t total_stereo_samples = total_frames * FRAME_SAMPLES;
    uint32_t loop_sample = static_cast<uint32_t>(detected_loop_sec * SAMPLE_RATE + 0.5);
    if (loop_sample >= total_stereo_samples) {
        loop_sample = 0;
    }

    uint8_t pcm_ram[0x100];
    std::memset(pcm_ram, 0, sizeof(pcm_ram));

    // Authentic MAME segaorun.cpp FM:PCM balance = 0.30 : 0.70
    SegaPCM pcm(SOUND_CLOCK, &roms.pcm, pcm_ram, SegaPCM::BANK_512);
    YM2151 ym(0.30f, SOUND_CLOCK);
    pcm.init(SAMPLE_RATE, FPS);
    ym.init(SAMPLE_RATE, FPS);

    // Clear PCM RAM after SegaPCM ctor initializes to 0xFF, matching OSoundInt::init()
    std::memset(pcm_ram, 0, sizeof(pcm_ram));

    OSound osound;
    osound.init(&ym, pcm_ram);
    for (int i = 0; i < 8; ++i) {
        osound.engine_data[i] = 0;
    }

    // Trigger track command on tick 0
    osound.command_input = sound_cmd;

    std::ofstream out(out_pcm, std::ios::binary);
    if (!out) {
        std::cerr << "[synth_msu1] Failed to open output: " << out_pcm << "\n";
        return false;
    }

    // MSU-1 PCM header: "MSU1" + uint32_t little-endian loop point (stereo samples)
    const char magic[4] = {'M', 'S', 'U', '1'};
    out.write(magic, 4);
    uint8_t loop_le[4] = {
        static_cast<uint8_t>(loop_sample & 0xFFu),
        static_cast<uint8_t>((loop_sample >> 8) & 0xFFu),
        static_cast<uint8_t>((loop_sample >> 16) & 0xFFu),
        static_cast<uint8_t>((loop_sample >> 24) & 0xFFu),
    };
    out.write(reinterpret_cast<const char*>(loop_le), 4);

    std::vector<int16_t> mix_buf(FRAME_SAMPLES * 2);
    double audio_ticks = 0.0;
    int32_t peak_abs = 0;

    for (uint32_t f = 0; f < total_frames; ++f) {
        // Exact CannonBall 125 Hz tick cadence (2 or 3 ticks per 60 Hz frame)
        audio_ticks += 125.0 / static_cast<double>(FPS);
        int ticks_this_frame = static_cast<int>(audio_ticks);
        for (int t = 0; t < ticks_this_frame; ++t) {
            osound.tick();
        }
        audio_ticks -= ticks_this_frame;

        pcm.stream_update();
        ym.stream_update();

        const int16_t* pcm_buf = pcm.get_buffer();
        const int16_t* ym_buf = ym.get_buffer();
        const uint32_t n_vals = static_cast<uint32_t>(FRAME_SAMPLES * 2);
        for (uint32_t i = 0; i < n_vals; ++i) {
            int32_t pcm_scaled = (static_cast<int32_t>(pcm_buf[i]) * 7) / 10;
            int32_t mixed = pcm_scaled + static_cast<int32_t>(ym_buf[i]);
            if (mixed > 32767) mixed = 32767;
            if (mixed < -32768) mixed = -32768;
            int32_t a = mixed < 0 ? -mixed : mixed;
            if (a > peak_abs) peak_abs = a;
            mix_buf[i] = static_cast<int16_t>(mixed);
        }
        out.write(reinterpret_cast<const char*>(mix_buf.data()), static_cast<std::streamsize>(n_vals * sizeof(int16_t)));
    }

    out.flush();
    if (!out.good()) {
        std::cerr << "[synth_msu1] Write error on: " << out_pcm << "\n";
        return false;
    }

    std::cout << "[synth_msu1] Track " << track_id << " (" << track_name << "): "
              << total_stereo_samples << " stereo samples ("
              << (static_cast<double>(total_stereo_samples) / SAMPLE_RATE) << "s), "
              << "loop=" << loop_sample << " ("
              << (static_cast<double>(loop_sample) / SAMPLE_RATE) << "s), "
              << "peak=" << peak_abs << " -> " << out_pcm.filename().string() << "\n";
    return peak_abs > 0;
}

int main(int argc, char** argv) {
    fs::path rom_dir;
    fs::path out_dir;
    std::string prefix = "CannonBall";
    double max_seconds = 0.0; // 0 = full authentic track length

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--rom-dir" && i + 1 < argc) {
            rom_dir = argv[++i];
        } else if (arg == "--out-dir" && i + 1 < argc) {
            out_dir = argv[++i];
        } else if (arg == "--prefix" && i + 1 < argc) {
            prefix = argv[++i];
        } else if (arg == "--max-seconds" && i + 1 < argc) {
            max_seconds = std::atof(argv[++i]);
        } else {
            std::cerr << "Usage: synth_msu1 --rom-dir <outrun> --out-dir <gen> [--prefix CannonBall] [--max-seconds N]\n";
            return 2;
        }
    }

    if (rom_dir.empty() || out_dir.empty()) {
        std::cerr << "[synth_msu1] --rom-dir and --out-dir are required.\n";
        return 2;
    }

    fs::create_directories(out_dir);

    if (!load_audio_roms(rom_dir)) {
        std::cerr << "[synth_msu1] Failed to load OutRun Z80/PCM ROMs from " << rom_dir << "\n";
        return 1;
    }

    // Write valid MSU-1 companion .msu manifest file
    {
        fs::path msu_path = out_dir / (prefix + ".msu");
        std::ofstream msu(msu_path, std::ios::binary);
        if (!msu) {
            std::cerr << "[synth_msu1] Failed to write " << msu_path << "\n";
            return 1;
        }
        const char header[16] = {'S', '-', 'M', 'S', 'U', '1', 'C', 'B', 'O', 'R', 'F', 'X', '3', 0, 0, 0};
        msu.write(header, sizeof(header));
    }

    struct TrackSpec {
        int id;
        const char* name;
        uint8_t cmd;
        uint16_t data_adr;
    };
    const TrackSpec tracks[] = {
        {1, "Magical Sound Shower", sound::MUSIC_MAGICAL,  z80_adr::DATA_MAGICAL},
        {2, "Passing Breeze",       sound::MUSIC_BREEZE,   z80_adr::DATA_BREEZE},
        {3, "Splash Wave",          sound::MUSIC_SPLASH,   z80_adr::DATA_SPLASH},
        {4, "Last Wave",            sound::MUSIC_LASTWAVE, z80_adr::DATA_LASTWAVE},
    };

    fs::path override_dir = rom_dir / "msu";
    for (const auto& t : tracks) {
        fs::path out_pcm = out_dir / (prefix + "-" + std::to_string(t.id) + ".pcm");
        fs::path override_pcm = override_dir / (prefix + "-" + std::to_string(t.id) + ".pcm");
        fs::path override_alt = override_dir / ("track-" + std::to_string(t.id) + ".pcm");
        if (fs::exists(override_pcm)) {
            fs::copy_file(override_pcm, out_pcm, fs::copy_options::overwrite_existing);
            std::cout << "[synth_msu1] Track " << t.id << " copied from override " << override_pcm << "\n";
            continue;
        }
        if (fs::exists(override_alt)) {
            fs::copy_file(override_alt, out_pcm, fs::copy_options::overwrite_existing);
            std::cout << "[synth_msu1] Track " << t.id << " copied from override " << override_alt << "\n";
            continue;
        }
        if (!synthesize_track(t.id, t.name, t.cmd, t.data_adr, out_pcm, max_seconds)) {
            std::cerr << "[synth_msu1] Failed synthesizing track " << t.id << "\n";
            return 1;
        }
    }

    return 0;
}
