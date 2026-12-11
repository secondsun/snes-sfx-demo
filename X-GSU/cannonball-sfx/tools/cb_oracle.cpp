// =============================================================================
// cb_oracle.cpp — Headless C++ Reference Oracle for CannonBall-SFX 1:1 Harness
//
// Compiles directly against ref/cannonball/src/main/engine/, hwvideo/,
// trackloader.cpp, roms.cpp, and utils.cpp with ZERO SDL2 / OpenGL / Boost
// dependencies. Runs the authentic CannonBall 60 Hz tick loop deterministically
// against USA Rev B ROMs and emits per-frame JSONL telemetry.
// =============================================================================

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <unordered_map>
#include <vector>

#include "globals.hpp"
#include "main.hpp"
#include "romloader.hpp"
#include "roms.hpp"
#include "trackloader.hpp"
#include "video.hpp"
#include "directx/ffeedback.hpp"
#include "frontend/config.hpp"
#include "sdl2/audio.hpp"
#include "sdl2/input.hpp"
#include "engine/outrun.hpp"
#include "engine/oroad.hpp"
#include "engine/oinitengine.hpp"
#include "engine/oferrari.hpp"
#include "engine/otraffic.hpp"
#include "engine/olevelobjs.hpp"
#include "engine/osprites.hpp"
#include "engine/ostats.hpp"
#include "engine/oinputs.hpp"
#include "engine/ooutputs.hpp"
#include "engine/omusic.hpp"
#include "engine/otiles.hpp"
#include "engine/opalette.hpp"
#include "engine/ohiscore.hpp"
#include "engine/outils.hpp"
#include "engine/audio/osoundint.hpp"
#include "hwvideo/hwroad.hpp"
#include "hwvideo/hwsprites.hpp"
#include "hwvideo/hwtiles.hpp"

namespace fs = std::filesystem;

// =============================================================================
// 1. CannonBall Global State & Headless Platform Stubs
// =============================================================================

namespace cannonball {
    Audio  audio;
    int    frame       = 0;
    bool   tick_frame  = true;
    double frame_ms    = 1000.0 / 60.0;
    int    fps_counter = 60;
    int    state       = STATE_GAME;
}

// --- Audio Stub (matches sdl2/audio.hpp under COMPILE_SOUND_CODE) ---
Audio::Audio() : sound_enabled(false), mix_buffer(nullptr), gap_est(0), avg_gap(0.0), dev(0) {
    std::memset(&wavfile, 0, sizeof(wavfile));
}
Audio::~Audio() {}
void   Audio::init() {}
void   Audio::tick() {}
void   Audio::start_audio() {}
void   Audio::stop_audio() {}
double Audio::adjust_speed() { return 1.0; }
void   Audio::load_wav(const char*) {}
void   Audio::clear_wav() {}
void   Audio::clear_buffers() {}
void   Audio::pause_audio() {}
void   Audio::resume_audio() {}

// --- ForceFeedback Stub ---
namespace forcefeedback {
    bool init(int, int, int) { return false; }
    void close() {}
    int  set(int, int) { return 0; }
    bool is_supported() { return false; }
}

// --- OSoundInt Stub (no YM2151 / SegaPCM execution needed for engine oracle) ---
OSoundInt osoundint;
OSoundInt::OSoundInt()
    : pcm(nullptr), ym(nullptr), has_booted(false), audio_ticks(0.0),
      pcm_ram(nullptr), sound_counter(0), sounds_queued(0), sound_head(0), sound_tail(0) {
    std::memset(engine_data, 0, sizeof(engine_data));
    std::memset(queue, 0, sizeof(queue));
}
OSoundInt::~OSoundInt() {}
void OSoundInt::init() {
    has_booted = true;
    reset();
}
void OSoundInt::reset() {
    std::memset(engine_data, 0, sizeof(engine_data));
    sounds_queued = 0;
    sound_head = 0;
    sound_tail = 0;
}
void OSoundInt::tick() {}
void OSoundInt::play_queued_sound() {}
void OSoundInt::queue_sound_service(uint8_t) {}
void OSoundInt::queue_sound(uint8_t) {}
void OSoundInt::queue_clear() {
    sounds_queued = 0;
    sound_head = 0;
    sound_tail = 0;
}
void OSoundInt::add_to_queue(uint8_t) {}

// --- Config Stub (authentic 60 Hz USA Rev B defaults) ---
Config config;

Config::Config(void) {
    std::memset(&menu, 0, sizeof(menu));
    std::memset(&video, 0, sizeof(video));
    std::memset(&controls, 0, sizeof(controls));
    std::memset(&engine, 0, sizeof(engine));
    std::memset(&ttrial, 0, sizeof(ttrial));
    std::memset(&smartypi, 0, sizeof(smartypi));

    data.rom_path = "./";
    data.res_path = "./";
    data.save_path = "./";
    data.cfg_file = "./config.xml";
    data.crc32 = 1;

    // Authentic 60 Hz smooth mode, standard 320x224 arcade viewport
    video.mode       = video_settings_t::MODE_WINDOW;
    video.scale      = 1;
    video.scanlines  = 0;
    video.widescreen = 0;
    video.fps        = 2; // 60 Hz smooth mode
    video.fps_count  = 0;
    video.hires      = 0;
    video.filtering  = 0;
    video.vsync      = 0;
    video.shadow     = 0;

    s16_width  = S16_WIDTH;
    s16_height = S16_HEIGHT;
    s16_x_off  = 0;
    fps        = 60;
    tick_fps   = 60;
    cont_traffic = 3;

    // Sound metadata (OMusic indexes config.sound.music)
    sound.enabled     = 0;
    sound.rate        = 44100;
    sound.advertise   = 0;
    sound.preview     = 0;
    sound.fix_samples = 0;
    sound.music_timer = MUSIC_TIMER;
    {
        music_t magical, breeze, splash;
        magical.title = "MAGICAL SOUND SHOWER";
        breeze.title  = "PASSING BREEZE";
        splash.title  = "SPLASH WAVE";
        magical.type  = music_t::IS_YM_INT;
        breeze.type   = music_t::IS_YM_INT;
        splash.type   = music_t::IS_YM_INT;
        magical.cmd   = sound::MUSIC_MAGICAL;
        breeze.cmd    = sound::MUSIC_BREEZE;
        splash.cmd    = sound::MUSIC_SPLASH;
        sound.music.push_back(magical);
        sound.music.push_back(breeze);
        sound.music.push_back(splash);
    }

    // Controls
    controls.gear        = controls_settings_t::GEAR_BUTTON;
    controls.steer_speed = 3;
    controls.pedal_speed = 4;
    controls.analog      = 0;
    controls.rumble      = 0.0f;
    controls.haptic      = 0;

    // Engine settings: USA Rev B, normal time (dip_time=0), normal traffic (dip_traffic=1)
    engine.dip_time        = 0;
    engine.dip_traffic     = 1;
    engine.freeplay        = false;
    engine.freeze_timer    = false;
    engine.disable_traffic = false;
    engine.jap             = 0;
    engine.prototype       = 0;
    engine.randomgen       = 1; // Deterministic 0x2A6D365A hardware PRNG seed
    engine.level_objects   = 1;
    engine.fix_bugs        = true;
    engine.fix_bugs_backup = true;
    engine.fix_timer       = false;
    engine.layout_debug    = false;
    engine.hiscore_delete  = true;
    engine.hiscore_timer   = HIGHSCORE_TIMER;
    engine.new_attract     = 0;
    engine.grippy_tyres    = false;
    engine.offroad         = false;
    engine.bumper          = false;
    engine.turbo           = false;
    engine.car_pal         = 0;

    smartypi.enabled = 0;
    smartypi.ouputs  = 0;
    smartypi.cabinet = CABINET_UPRIGHT;
}

Config::~Config(void) {}
void Config::set_config_file(const std::string& filename) { data.cfg_file = filename; }
void Config::load() {}
bool Config::save() { return true; }
void Config::load_scores(bool) {}
void Config::save_scores(bool) {}
void Config::load_tiletrial_scores() {}
void Config::save_tiletrial_scores() {}
bool Config::clear_scores() { return true; }
void Config::set_fps(int f) {
    video.fps = f;
    this->fps = (video.fps == 0) ? 30 : 60;
    this->tick_fps = (video.fps < 2) ? 30 : 60;
    cannonball::frame_ms = 1000.0 / this->fps;
}
void Config::inc_time() {}
void Config::inc_traffic() {}

// --- Input Stub (identical semantics to sdl2/input.cpp, zero SDL dependency) ---
Input input;

Input::Input(void)
    : gamepad(false), rumble_supported(0), analog(0), key_press(0), joy_button(0),
      wheel(CENTRE), a_wheel(CENTRE), a_accel(0), a_brake(0), a_motor(0),
      stick(nullptr), controller(nullptr), haptic(nullptr),
      pad_id(0), pad_config(nullptr), key_config(nullptr), axis(nullptr), invert(nullptr),
      wheel_zone(75), wheel_dead(0), axis_last(0), axis_counter(0), axis_config(0) {
    std::memset(keys, 0, sizeof(keys));
    std::memset(keys_old, 0, sizeof(keys_old));
    std::memset(motor_limits, 0, sizeof(motor_limits));
}
Input::~Input(void) {}
void Input::init(int, int*, int*, const int, int*, bool*, int*) {}
void Input::open_joy() {}
void Input::close_joy() {}
void Input::handle_key_up(SDL_Keysym*) {}
void Input::handle_key_down(SDL_Keysym*) {}
void Input::handle_joy_axis(SDL_JoyAxisEvent*) {}
void Input::handle_joy_down(SDL_JoyButtonEvent*) {}
void Input::handle_joy_up(SDL_JoyButtonEvent*) {}
void Input::handle_joy_hat(SDL_JoyHatEvent*) {}
void Input::handle_controller_axis(SDL_ControllerAxisEvent*) {}
void Input::handle_controller_down(SDL_ControllerButtonEvent*) {}
void Input::handle_controller_up(SDL_ControllerButtonEvent*) {}
void Input::frame_done() { std::memcpy(keys_old, keys, sizeof(keys)); }
bool Input::is_pressed(presses p) { return keys[p]; }
bool Input::is_pressed_clear(presses p) {
    bool pressed = keys[p];
    keys[p] = false;
    return pressed;
}
bool Input::has_pressed(presses p) { return keys[p] && !keys_old[p]; }
void Input::reset_axis_config() {}
int  Input::get_axis_config() { return 0; }
void Input::set_rumble(bool, float) {}
void Input::bind_axis(SDL_GameControllerAxis, int) {}
void Input::bind_button(SDL_GameControllerButton, int) {}
void Input::handle_key(const int, const bool) {}
void Input::handle_joy(const uint8_t, const bool) {}
void Input::handle_axis(const uint8_t, const int16_t) {}
void Input::store_last_axis(const uint8_t, const int16_t) {}
int  Input::scale_trigger(const int v) { return v; }

// --- Video Implementation (real hwvideo/ backing stores, headless renderer) ---
Video video;

Video::Video()
    : sprite_layer(new hwsprites()), tile_layer(new hwtiles()),
      pixels(nullptr), enabled(false), renderer(nullptr) {
    std::memset(palette, 0, sizeof(palette));
}

Video::~Video() {
    delete sprite_layer;
    delete tile_layer;
    if (pixels) delete[] pixels;
}

int Video::init(Roms* r, video_settings_t* settings) {
    set_video_mode(settings);
    if (pixels) delete[] pixels;
    pixels = new uint16_t[config.s16_width * config.s16_height];
    std::memset(pixels, 0, sizeof(uint16_t) * config.s16_width * config.s16_height);

    tile_layer->init(r->tiles.rom, config.video.hires != 0);
    clear_tile_ram();
    clear_text_ram();

    sprite_layer->init(r->sprites.rom);
    hwroad.init(r->road.rom, config.video.hires != 0);

    enabled = true;
    return 1;
}

void Video::disable() { enabled = false; }

int Video::set_video_mode(video_settings_t* settings) {
    if (settings && settings->widescreen) {
        config.s16_width = S16_WIDTH_WIDE;
        config.s16_x_off = (S16_WIDTH_WIDE - S16_WIDTH) / 2;
    } else {
        config.s16_width = S16_WIDTH;
        config.s16_x_off = 0;
    }
    config.s16_height = S16_HEIGHT;
    return 1;
}

void Video::set_shadow_intensity(float) {}
void Video::prepare_frame() {}
void Video::render_frame() {}
bool Video::supports_window() { return false; }
bool Video::supports_vsync() { return false; }

void Video::clear_text_ram() {
    std::memset(tile_layer->text_ram, 0, sizeof(tile_layer->text_ram));
}
void Video::write_text8(uint32_t addr, const uint8_t data) {
    tile_layer->text_ram[addr & 0xFFF] = data;
}
void Video::write_text16(uint32_t* addr, const uint16_t data) {
    tile_layer->text_ram[*addr & 0xFFF] = (data >> 8) & 0xFF;
    tile_layer->text_ram[(*addr + 1) & 0xFFF] = data & 0xFF;
    *addr += 2;
}
void Video::write_text16(uint32_t addr, const uint16_t data) {
    tile_layer->text_ram[addr & 0xFFF] = (data >> 8) & 0xFF;
    tile_layer->text_ram[(addr + 1) & 0xFFF] = data & 0xFF;
}
void Video::write_text32(uint32_t* addr, const uint32_t data) {
    tile_layer->text_ram[*addr & 0xFFF] = (data >> 24) & 0xFF;
    tile_layer->text_ram[(*addr + 1) & 0xFFF] = (data >> 16) & 0xFF;
    tile_layer->text_ram[(*addr + 2) & 0xFFF] = (data >> 8) & 0xFF;
    tile_layer->text_ram[(*addr + 3) & 0xFFF] = data & 0xFF;
    *addr += 4;
}
void Video::write_text32(uint32_t addr, const uint32_t data) {
    tile_layer->text_ram[addr & 0xFFF] = (data >> 24) & 0xFF;
    tile_layer->text_ram[(addr + 1) & 0xFFF] = (data >> 16) & 0xFF;
    tile_layer->text_ram[(addr + 2) & 0xFFF] = (data >> 8) & 0xFF;
    tile_layer->text_ram[(addr + 3) & 0xFFF] = data & 0xFF;
}
uint8_t Video::read_text8(uint32_t addr) {
    return tile_layer->text_ram[addr & 0xFFF];
}

void Video::clear_tile_ram() {
    std::memset(tile_layer->tile_ram, 0, sizeof(tile_layer->tile_ram));
}
void Video::write_tile8(uint32_t addr, const uint8_t data) {
    tile_layer->tile_ram[addr & 0xFFFF] = data;
}
void Video::write_tile16(uint32_t* addr, const uint16_t data) {
    tile_layer->tile_ram[*addr & 0xFFFF] = (data >> 8) & 0xFF;
    tile_layer->tile_ram[(*addr + 1) & 0xFFFF] = data & 0xFF;
    *addr += 2;
}
void Video::write_tile16(uint32_t addr, const uint16_t data) {
    tile_layer->tile_ram[addr & 0xFFFF] = (data >> 8) & 0xFF;
    tile_layer->tile_ram[(addr + 1) & 0xFFFF] = data & 0xFF;
}
void Video::write_tile32(uint32_t* addr, const uint32_t data) {
    tile_layer->tile_ram[*addr & 0xFFFF] = (data >> 24) & 0xFF;
    tile_layer->tile_ram[(*addr + 1) & 0xFFFF] = (data >> 16) & 0xFF;
    tile_layer->tile_ram[(*addr + 2) & 0xFFFF] = (data >> 8) & 0xFF;
    tile_layer->tile_ram[(*addr + 3) & 0xFFFF] = data & 0xFF;
    *addr += 4;
}
void Video::write_tile32(uint32_t addr, const uint32_t data) {
    tile_layer->tile_ram[addr & 0xFFFF] = (data >> 24) & 0xFF;
    tile_layer->tile_ram[(addr + 1) & 0xFFFF] = (data >> 16) & 0xFF;
    tile_layer->tile_ram[(addr + 2) & 0xFFFF] = (data >> 8) & 0xFF;
    tile_layer->tile_ram[(addr + 3) & 0xFFFF] = data & 0xFF;
}
uint8_t Video::read_tile8(uint32_t addr) {
    return tile_layer->tile_ram[addr & 0xFFFF];
}

void Video::write_sprite16(uint32_t* addr, const uint16_t data) {
    sprite_layer->write(*addr & 0xFFF, data);
    *addr += 2;
}

void Video::write_pal8(uint32_t* palAddr, const uint8_t data) {
    palette[*palAddr & 0x1FFF] = data;
    *palAddr += 1;
}
void Video::write_pal16(uint32_t* palAddr, const uint16_t data) {
    uint32_t adr = *palAddr & 0x1FFF;
    palette[adr]     = (data >> 8) & 0xFF;
    palette[adr + 1] = data & 0xFF;
    *palAddr += 2;
}
void Video::write_pal32(uint32_t* palAddr, const uint32_t data) {
    uint32_t adr = *palAddr & 0x1FFF;
    palette[adr]     = (data >> 24) & 0xFF;
    palette[adr + 1] = (data >> 16) & 0xFF;
    palette[adr + 2] = (data >> 8) & 0xFF;
    palette[adr + 3] = data & 0xFF;
    *palAddr += 4;
}
void Video::write_pal32(uint32_t adr, const uint32_t data) {
    adr &= 0x1FFF;
    palette[adr]     = (data >> 24) & 0xFF;
    palette[adr + 1] = (data >> 16) & 0xFF;
    palette[adr + 2] = (data >> 8) & 0xFF;
    palette[adr + 3] = data & 0xFF;
}
uint8_t Video::read_pal8(uint32_t palAddr) {
    return palette[palAddr & 0x1FFF];
}
uint16_t Video::read_pal16(uint32_t palAddr) {
    uint32_t adr = palAddr & 0x1FFF;
    return static_cast<uint16_t>((palette[adr] << 8) | palette[adr + 1]);
}
uint16_t Video::read_pal16(uint32_t* palAddr) {
    uint32_t adr = *palAddr & 0x1FFF;
    *palAddr += 2;
    return static_cast<uint16_t>((palette[adr] << 8) | palette[adr + 1]);
}
uint32_t Video::read_pal32(uint32_t* palAddr) {
    uint32_t adr = *palAddr & 0x1FFF;
    *palAddr += 4;
    return (static_cast<uint32_t>(palette[adr]) << 24) |
           (static_cast<uint32_t>(palette[adr + 1]) << 16) |
           (static_cast<uint32_t>(palette[adr + 2]) << 8) |
           static_cast<uint32_t>(palette[adr + 3]);
}
void Video::refresh_palette(uint32_t) {}

// =============================================================================
// 2. Boost-free RomLoader (IEEE CRC32 + std::filesystem, compiles with roms.cpp)
// =============================================================================

static std::unordered_map<uint32_t, fs::path> g_crc_map;
static bool g_crc_map_created = false;

static uint32_t compute_crc32(const uint8_t* data, size_t len) {
    static uint32_t table[256];
    static bool init = false;
    if (!init) {
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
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

RomLoader::RomLoader() : rom(nullptr), length(0), loaded(false), load(nullptr) {}

RomLoader::~RomLoader() {
    if (rom != nullptr) {
        delete[] rom;
        rom = nullptr;
    }
}

void RomLoader::init(const uint32_t len) {
    load = config.data.crc32 ? &RomLoader::load_crc32 : &RomLoader::load_rom;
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

int RomLoader::create_map() {
    g_crc_map_created = true;
    g_crc_map.clear();
    fs::path dir(config.data.rom_path);
    if (!fs::exists(dir) || !fs::is_directory(dir)) {
        std::cerr << "[cb_oracle] ROM directory not found: " << dir << "\n";
        return 1;
    }
    for (const auto& entry : fs::directory_iterator(dir)) {
        if (!entry.is_regular_file()) continue;
        auto sz = entry.file_size();
        if (sz == 0 || sz > 0x40000) continue;
        std::ifstream in(entry.path(), std::ios::binary);
        if (!in) continue;
        std::vector<uint8_t> buf(sz);
        in.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(sz));
        if (static_cast<size_t>(in.gcount()) != sz) continue;
        uint32_t crc = compute_crc32(buf.data(), buf.size());
        g_crc_map[crc] = entry.path();
    }
    return g_crc_map.empty() ? 1 : 0;
}

static int load_interleaved_file(
    const fs::path& file_path,
    uint8_t* dst_rom,
    uint32_t dst_cap,
    int offset,
    int len,
    uint8_t interleave,
    bool verbose
) {
    std::ifstream in(file_path, std::ios::binary);
    if (!in) {
        if (verbose) std::cerr << "[cb_oracle] Cannot open ROM: " << file_path << "\n";
        return 1;
    }
    std::vector<uint8_t> buf(static_cast<size_t>(len));
    in.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(len));
    if (in.gcount() != len) {
        if (verbose) std::cerr << "[cb_oracle] Short read on ROM: " << file_path << "\n";
        return 1;
    }
    for (int i = 0; i < len; ++i) {
        uint32_t dst_idx = static_cast<uint32_t>(i) * interleave + static_cast<uint32_t>(offset);
        if (dst_idx < dst_cap) {
            dst_rom[dst_idx] = buf[static_cast<size_t>(i)];
        }
    }
    return 0;
}

int RomLoader::load_rom(
    const char* filename,
    const int offset,
    const int len,
    const int expected_crc,
    const uint8_t mode,
    const bool verbose
) {
    fs::path chosen = fs::path(config.data.rom_path) / filename;
    if (!fs::exists(chosen)) {
        if (verbose) std::cerr << "[cb_oracle] Missing ROM: " << chosen << "\n";
        loaded = false;
        return 1;
    }
    std::ifstream in(chosen, std::ios::binary);
    if (!in) {
        loaded = false;
        return 1;
    }
    std::vector<uint8_t> buf(static_cast<size_t>(len));
    in.read(reinterpret_cast<char*>(buf.data()), static_cast<std::streamsize>(len));
    uint32_t actual = compute_crc32(buf.data(), static_cast<size_t>(in.gcount()));
    if (actual != static_cast<uint32_t>(expected_crc)) {
        if (verbose) {
            std::cerr << "[cb_oracle] CRC mismatch on " << filename
                      << " expected=0x" << std::hex << static_cast<uint32_t>(expected_crc)
                      << " got=0x" << actual << std::dec << "\n";
        }
        loaded = false;
        return 1;
    }
    for (int i = 0; i < len; ++i) {
        uint32_t dst_idx = static_cast<uint32_t>(i) * mode + static_cast<uint32_t>(offset);
        if (dst_idx < this->length) {
            rom[dst_idx] = buf[static_cast<size_t>(i)];
        }
    }
    loaded = true;
    return 0;
}

int RomLoader::load_crc32(
    const char* debug,
    const int offset,
    const int len,
    const int expected_crc,
    const uint8_t mode,
    const bool verbose
) {
    // Prefer exact filename if present and CRC matches; otherwise resolve via CRC32 map.
    fs::path direct = fs::path(config.data.rom_path) / debug;
    if (fs::exists(direct)) {
        if (load_rom(debug, offset, len, expected_crc, mode, false) == 0) {
            return 0;
        }
    }
    if (!g_crc_map_created) {
        create_map();
    }
    auto it = g_crc_map.find(static_cast<uint32_t>(expected_crc));
    if (it == g_crc_map.end()) {
        if (verbose) {
            std::cerr << "[cb_oracle] Unable to locate ROM " << debug
                      << " (crc32=0x" << std::hex << static_cast<uint32_t>(expected_crc)
                      << std::dec << ") in " << config.data.rom_path << "\n";
        }
        loaded = false;
        return 1;
    }
    if (load_interleaved_file(it->second, rom, this->length, offset, len, mode, verbose) != 0) {
        loaded = false;
        return 1;
    }
    loaded = true;
    return 0;
}

int RomLoader::load_binary(const char* filename) {
    std::ifstream in(filename, std::ios::binary);
    if (!in) {
        loaded = false;
        return 1;
    }
    int sz = filesize(filename);
    if (sz <= 0) {
        loaded = false;
        return 1;
    }
    if (rom != nullptr) delete[] rom;
    length = static_cast<uint32_t>(sz);
    rom = new uint8_t[length];
    in.read(reinterpret_cast<char*>(rom), sz);
    loaded = (in.gcount() == sz);
    return loaded ? 0 : 1;
}

int RomLoader::filesize(const char* filename) {
    std::ifstream in(filename, std::ios::binary | std::ios::ate);
    if (!in) return 0;
    return static_cast<int>(in.tellg());
}

// =============================================================================
// 3. Minimal Zero-Dependency JSON Parser for Scenario Files
// =============================================================================

struct JsonVal {
    enum Type { J_NULL, J_BOOL, J_INT, J_STR, J_ARRAY, J_OBJ } type = J_NULL;
    bool b = false;
    int64_t i = 0;
    std::string s;
    std::vector<JsonVal> arr;
    std::map<std::string, JsonVal> obj;

    bool has(const std::string& k) const {
        return type == J_OBJ && obj.find(k) != obj.end();
    }
    const JsonVal& get(const std::string& k) const {
        static const JsonVal nil;
        if (type != J_OBJ) return nil;
        auto it = obj.find(k);
        return (it == obj.end()) ? nil : it->second;
    }
};

class JsonParser {
public:
    explicit JsonParser(std::string src) : s_(std::move(src)), pos_(0) {}

    bool parse(JsonVal& out, std::string& err) {
        skip_ws();
        if (!parse_val(out, err)) return false;
        skip_ws();
        if (pos_ != s_.size()) {
            err = "trailing characters in JSON";
            return false;
        }
        return true;
    }

private:
    std::string s_;
    size_t pos_;

    void skip_ws() {
        while (pos_ < s_.size() && std::isspace(static_cast<unsigned char>(s_[pos_]))) pos_++;
    }

    bool parse_val(JsonVal& out, std::string& err) {
        skip_ws();
        if (pos_ >= s_.size()) { err = "unexpected EOF"; return false; }
        char c = s_[pos_];
        if (c == '{') return parse_obj(out, err);
        if (c == '[') return parse_arr(out, err);
        if (c == '"') {
            out.type = JsonVal::J_STR;
            return parse_str(out.s, err);
        }
        if (c == 't' && s_.compare(pos_, 4, "true") == 0) {
            pos_ += 4;
            out.type = JsonVal::J_BOOL;
            out.b = true;
            return true;
        }
        if (c == 'f' && s_.compare(pos_, 5, "false") == 0) {
            pos_ += 5;
            out.type = JsonVal::J_BOOL;
            out.b = false;
            return true;
        }
        if (c == 'n' && s_.compare(pos_, 4, "null") == 0) {
            pos_ += 4;
            out.type = JsonVal::J_NULL;
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            return parse_num(out, err);
        }
        err = std::string("unexpected char '") + c + "'";
        return false;
    }

    bool parse_str(std::string& out, std::string& err) {
        if (s_[pos_] != '"') { err = "expected '\"'"; return false; }
        pos_++;
        out.clear();
        while (pos_ < s_.size()) {
            char c = s_[pos_++];
            if (c == '"') return true;
            if (c == '\\') {
                if (pos_ >= s_.size()) { err = "unterminated escape"; return false; }
                char e = s_[pos_++];
                switch (e) {
                    case '"': case '\\': case '/': out.push_back(e); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    default: out.push_back(e); break;
                }
            } else {
                out.push_back(c);
            }
        }
        err = "unterminated string";
        return false;
    }

    bool parse_num(JsonVal& out, std::string& err) {
        size_t start = pos_;
        if (s_[pos_] == '-') pos_++;
        if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) {
            err = "invalid number";
            return false;
        }
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) pos_++;
        bool is_float = false;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            is_float = true;
            pos_++;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) pos_++;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            is_float = true;
            pos_++;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) pos_++;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) pos_++;
        }
        std::string tok = s_.substr(start, pos_ - start);
        out.type = JsonVal::J_INT;
        out.i = is_float ? static_cast<int64_t>(std::llround(std::stod(tok))) : std::stoll(tok);
        return true;
    }

    bool parse_arr(JsonVal& out, std::string& err) {
        pos_++; // '['
        out.type = JsonVal::J_ARRAY;
        out.arr.clear();
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == ']') { pos_++; return true; }
        while (true) {
            JsonVal elem;
            if (!parse_val(elem, err)) return false;
            out.arr.push_back(std::move(elem));
            skip_ws();
            if (pos_ >= s_.size()) { err = "unterminated array"; return false; }
            if (s_[pos_] == ']') { pos_++; return true; }
            if (s_[pos_] != ',') { err = "expected ',' or ']' in array"; return false; }
            pos_++;
        }
    }

    bool parse_obj(JsonVal& out, std::string& err) {
        pos_++; // '{'
        out.type = JsonVal::J_OBJ;
        out.obj.clear();
        skip_ws();
        if (pos_ < s_.size() && s_[pos_] == '}') { pos_++; return true; }
        while (true) {
            skip_ws();
            std::string key;
            if (!parse_str(key, err)) return false;
            skip_ws();
            if (pos_ >= s_.size() || s_[pos_] != ':') { err = "expected ':'"; return false; }
            pos_++;
            JsonVal val;
            if (!parse_val(val, err)) return false;
            out.obj[key] = std::move(val);
            skip_ws();
            if (pos_ >= s_.size()) { err = "unterminated object"; return false; }
            if (s_[pos_] == '}') { pos_++; return true; }
            if (s_[pos_] != ',') { err = "expected ',' or '}' in object"; return false; }
            pos_++;
        }
    }
};

// =============================================================================
// 4. Scenario Model, Input Playback, Warp & JSONL Telemetry
// =============================================================================

struct WarpSpec {
    bool enabled = false;
    int  stage_id = 0;
    int  road_pos = 0;
    int  game_state = GS_INGAME;
    int  car_speed = 0;
    int  car_x = 0;
    bool gear = false;
};

struct InputRange {
    int  start = 0;
    int  end = 0;
    bool coin = false;
    bool btn_start = false;
    bool accel = false;
    bool brake = false;
    bool gear = false;
    bool left = false;
    bool right = false;
    bool has_steer = false;
    int  steer = 0; // -127..127
};

struct Scenario {
    std::string name;
    int frames = 300;
    WarpSpec warp;
    std::vector<InputRange> inputs;
    std::vector<int> png_frames;
};

static int parse_game_state_val(const JsonVal& v) {
    if (v.type == JsonVal::J_INT) return static_cast<int>(v.i);
    if (v.type != JsonVal::J_STR) return GS_INGAME;
    const std::string& s = v.s;
    if (s == "GS_INIT")          return GS_INIT;
    if (s == "GS_ATTRACT")       return GS_ATTRACT;
    if (s == "GS_INIT_BEST1")    return GS_INIT_BEST1;
    if (s == "GS_BEST1")         return GS_BEST1;
    if (s == "GS_INIT_LOGO")     return GS_INIT_LOGO;
    if (s == "GS_LOGO")          return GS_LOGO;
    if (s == "GS_INIT_MUSIC")    return GS_INIT_MUSIC;
    if (s == "GS_MUSIC")         return GS_MUSIC;
    if (s == "GS_INIT_GAME")     return GS_INIT_GAME;
    if (s == "GS_START1")        return GS_START1;
    if (s == "GS_START2")        return GS_START2;
    if (s == "GS_START3")        return GS_START3;
    if (s == "GS_INGAME")        return GS_INGAME;
    if (s == "GS_INIT_BONUS")    return GS_INIT_BONUS;
    if (s == "GS_BONUS")         return GS_BONUS;
    if (s == "GS_INIT_GAMEOVER") return GS_INIT_GAMEOVER;
    if (s == "GS_GAMEOVER")      return GS_GAMEOVER;
    if (s == "GS_INIT_MAP")      return GS_INIT_MAP;
    if (s == "GS_MAP")           return GS_MAP;
    if (s == "GS_INIT_BEST2")    return GS_INIT_BEST2;
    if (s == "GS_BEST2")         return GS_BEST2;
    if (s == "GS_REINIT")        return GS_REINIT;
    return GS_INGAME;
}

static bool load_scenario(const fs::path& path, Scenario& sc, std::string& err) {
    std::ifstream in(path);
    if (!in) {
        err = "cannot open scenario file: " + path.string();
        return false;
    }
    std::stringstream ss;
    ss << in.rdbuf();
    JsonVal root;
    JsonParser parser(ss.str());
    if (!parser.parse(root, err)) return false;
    if (root.type != JsonVal::J_OBJ) {
        err = "scenario root must be a JSON object";
        return false;
    }
    if (root.has("name") && root.get("name").type == JsonVal::J_STR) {
        sc.name = root.get("name").s;
    } else {
        sc.name = path.stem().string();
    }
    if (root.has("frames") && root.get("frames").type == JsonVal::J_INT) {
        sc.frames = static_cast<int>(root.get("frames").i);
    }
    if (root.has("warp") && root.get("warp").type == JsonVal::J_OBJ) {
        const auto& w = root.get("warp");
        if (w.has("enabled") && w.get("enabled").type == JsonVal::J_BOOL)
            sc.warp.enabled = w.get("enabled").b;
        if (w.has("stage_id") && w.get("stage_id").type == JsonVal::J_INT)
            sc.warp.stage_id = static_cast<int>(w.get("stage_id").i);
        if (w.has("road_pos") && w.get("road_pos").type == JsonVal::J_INT)
            sc.warp.road_pos = static_cast<int>(w.get("road_pos").i);
        if (w.has("game_state"))
            sc.warp.game_state = parse_game_state_val(w.get("game_state"));
        if (w.has("car_speed") && w.get("car_speed").type == JsonVal::J_INT)
            sc.warp.car_speed = static_cast<int>(w.get("car_speed").i);
        if (w.has("car_x") && w.get("car_x").type == JsonVal::J_INT)
            sc.warp.car_x = static_cast<int>(w.get("car_x").i);
        if (w.has("gear")) {
            if (w.get("gear").type == JsonVal::J_BOOL) sc.warp.gear = w.get("gear").b;
            else if (w.get("gear").type == JsonVal::J_INT) sc.warp.gear = (w.get("gear").i != 0);
        }
    }
    if (root.has("inputs") && root.get("inputs").type == JsonVal::J_ARRAY) {
        for (const auto& item : root.get("inputs").arr) {
            if (item.type != JsonVal::J_OBJ) continue;
            InputRange r;
            if (item.has("start") && item.get("start").type == JsonVal::J_INT)
                r.start = static_cast<int>(item.get("start").i);
            if (item.has("end") && item.get("end").type == JsonVal::J_INT)
                r.end = static_cast<int>(item.get("end").i);
            if (item.has("buttons") && item.get("buttons").type == JsonVal::J_ARRAY) {
                for (const auto& b : item.get("buttons").arr) {
                    if (b.type != JsonVal::J_STR) continue;
                    if (b.s == "COIN")       r.coin = true;
                    else if (b.s == "START") r.btn_start = true;
                    else if (b.s == "ACCEL") r.accel = true;
                    else if (b.s == "BRAKE") r.brake = true;
                    else if (b.s == "GEAR")  r.gear = true;
                    else if (b.s == "LEFT")  r.left = true;
                    else if (b.s == "RIGHT") r.right = true;
                }
            }
            if (item.has("steer") && item.get("steer").type == JsonVal::J_INT) {
                r.has_steer = true;
                r.steer = std::clamp(static_cast<int>(item.get("steer").i), -127, 127);
            }
            sc.inputs.push_back(r);
        }
    }
    if (root.has("png_frames") && root.get("png_frames").type == JsonVal::J_ARRAY) {
        for (const auto& pf : root.get("png_frames").arr) {
            if (pf.type == JsonVal::J_INT) sc.png_frames.push_back(static_cast<int>(pf.i));
        }
    }
    return true;
}

static void apply_inputs_for_frame(const Scenario& sc, int frame_idx) {
    // Clear buttons first; keys_old is managed by input.frame_done() on tick_frame.
    std::memset(input.keys, 0, sizeof(input.keys));
    bool use_analog_steer = false;
    int steer_val = 0;

    for (const auto& r : sc.inputs) {
        if (frame_idx < r.start || frame_idx > r.end) continue;
        if (r.coin)      input.keys[Input::COIN]  = true;
        if (r.btn_start) input.keys[Input::START] = true;
        if (r.accel)     input.keys[Input::ACCEL] = true;
        if (r.brake)     input.keys[Input::BRAKE] = true;
        if (r.gear)      input.keys[Input::GEAR1] = true;
        if (r.left)      input.keys[Input::LEFT]  = true;
        if (r.right)     input.keys[Input::RIGHT] = true;
        if (r.has_steer && r.steer != 0) {
            use_analog_steer = true;
            steer_val = r.steer;
        }
    }

    if (use_analog_steer && !input.keys[Input::LEFT] && !input.keys[Input::RIGHT]) {
        // Analog wheel + digital pedals (OInputs::tick mode analog==2 with gamepad==true)
        int wheel = 0x80 + (steer_val * 0x38) / 127;
        wheel = std::clamp(wheel, 0x48, 0xB8);
        input.gamepad = true;
        input.analog  = 2;
        input.a_wheel = wheel;
    } else {
        input.gamepad = false;
        input.analog  = 0;
        input.a_wheel = 0x80;
    }
}

static void apply_warp(const WarpSpec& w) {
    static const int16_t STAGE_LOOKUPS[15] = {
        0x00,
        0x08, 0x09,
        0x10, 0x11, 0x12,
        0x18, 0x19, 0x1A, 0x1B,
        0x20, 0x21, 0x22, 0x23, 0x24
    };

    // Run GS_INIT_GAME cleanly once so jump table, HUD, palettes, and traffic are initialized.
    ostats.credits = 1;
    outrun.game_state = GS_INIT_GAME;
    outrun.tick(true);

    int stage_id = std::clamp(w.stage_id, 0, 14);
    int16_t lookup = STAGE_LOOKUPS[stage_id];
    if (stage_id > 0) {
        oroad.stage_lookup_off = lookup;
        ostats.cur_stage = static_cast<int8_t>(lookup / 8);
        oinitengine.init_road_seg_master();
        trackloader.init_path(static_cast<uint32_t>(lookup));
        oroad.road_ctrl  = ORoad::ROAD_BOTH_P0;
        oroad.road_width = 0xD4 << 16;
        otiles.init_tilemap_palette(static_cast<uint32_t>(lookup));
    }

    if (w.road_pos > 0) {
        if (w.road_pos > 0x40) {
            osprites.disable_sprites();
        }
        // Advance width/height table up to target road_pos
        for (int iter = 0; iter < 512; ++iter) {
            uint32_t addr = 0;
            int16_t pos = trackloader.read_width_height(&addr);
            if (pos < 0 || static_cast<uint16_t>(pos) > static_cast<uint16_t>(w.road_pos)) break;
            int16_t is_width = trackloader.read_width_height(&addr);
            int16_t val      = trackloader.read_width_height(&addr);
            if (is_width != 0) {
                oroad.road_width = static_cast<int32_t>(val) << 16;
                oinitengine.change_width = 0;
            }
            trackloader.wh_offset += 8;
        }
        // Advance curve table up to target road_pos
        for (int iter = 0; iter < 512; ++iter) {
            int16_t seg_pos = trackloader.read_curve(0);
            if (seg_pos == -1 || seg_pos > w.road_pos) break;
            oinitengine.road_curve = trackloader.read_curve(2);
            oinitengine.road_type  = trackloader.read_curve(4);
            oinitengine.road_curve_next = 0;
            oinitengine.road_type_next  = 0;
            trackloader.curve_offset += 6;
        }
        // Advance scenery table up to target road_pos
        for (int iter = 0; iter < 1024; ++iter) {
            uint16_t spos = trackloader.read_scenery_pos();
            if (spos == 0xFFFF || spos >= static_cast<uint16_t>(w.road_pos)) break;
            trackloader.scenery_offset += 4;
        }

        oroad.road_pos = static_cast<uint32_t>(w.road_pos) << 16;
        // Settle the 4-deep ORoad ring buffer (road_p0..road_p3)
        for (int k = 0; k < 4; ++k) {
            oroad.tick();
        }
    }

    outrun.game_state = static_cast<int8_t>(w.game_state);
    if (w.game_state == GS_INGAME) {
        oinitengine.ingame_engine  = true;
        oinitengine.ingame_counter = 0;
        oferrari.init_ingame();
        oferrari.car_ctrl_active = true;
        oferrari.torque_index    = w.gear ? 0x1F : 0x10;
        oferrari.torque          = w.gear ? 0x66C : 0x1000;
        oinputs.gear             = w.gear;
        if (w.car_speed > 0) {
            oinitengine.car_increment = static_cast<uint32_t>(w.car_speed) << 16;
            oferrari.car_inc_old      = static_cast<uint16_t>(w.car_speed);
            int32_t revs_hi = std::clamp((w.car_speed * static_cast<int>(oferrari.torque)) / 1916, 0, 0x13C);
            oferrari.revs             = revs_hi << 16;
            oinputs.input_acc         = 0xFF;
            oinputs.acc_adjust        = 0xFF;
        }
        if (w.car_x != 0) {
            oinitengine.car_x_pos = static_cast<int16_t>(w.car_x);
            oinitengine.car_x_old = static_cast<int16_t>(w.car_x);
            oroad.car_x_bak       = static_cast<int16_t>(w.car_x);
        }
    }
    // Reset tick phase so frame 0 of the scenario starts deterministically on tick_frame = true.
    cannonball::frame = 0;
    cannonball::tick_frame = true;
    std::memset(input.keys, 0, sizeof(input.keys));
    std::memset(input.keys_old, 0, sizeof(input.keys_old));
}

static void emit_telemetry_line(std::ostream& out, int frame_idx) {
    static const int SAMPLE_IDX[8] = {0, 32, 64, 96, 128, 160, 192, 223};

    int stage_id = -1;
    if (oroad.stage_lookup_off >= 0 && (oroad.stage_lookup_off / 8) < 5) {
        stage_id = trackloader.stage_offset_to_level(static_cast<uint32_t>(oroad.stage_lookup_off));
    }

    int scenery_active = 0;
    for (int i = 0; i < osprites.no_sprites; ++i) {
        if (osprites.jump_table[i].control & OSprites::ENABLE) {
            scenery_active++;
        }
    }

    int traffic_active = 0;
    std::vector<const oentry*> active_traffic;
    active_traffic.reserve(8);
    for (int i = OSprites::SPRITE_TRAFF1; i <= OSprites::SPRITE_TRAFF8; ++i) {
        const oentry& t = osprites.jump_table[i];
        if (t.control & OSprites::ENABLE) {
            traffic_active++;
            active_traffic.push_back(&t);
        }
    }

    int sprites_visible = 0;
    for (int i = 0; i < OSprites::JUMP_ENTRIES_TOTAL; ++i) {
        uint8_t ctrl = osprites.jump_table[i].control;
        if ((ctrl & OSprites::ENABLE) && (ctrl & OSprites::DRAW_SPRITE)) {
            sprites_visible++;
        }
    }

    out << "{"
        << "\"frame\":" << frame_idx
        << ",\"game_state\":" << static_cast<int>(outrun.game_state)
        << ",\"stage_id\":" << stage_id
        << ",\"stage_lookup\":" << static_cast<int>(oroad.stage_lookup_off)
        << ",\"road_pos\":" << static_cast<int>(oroad.road_pos >> 16)
        << ",\"road_pos_raw\":" << static_cast<uint32_t>(oroad.road_pos)
        << ",\"road_ctrl\":" << static_cast<int>(oroad.road_ctrl)
        << ",\"road_width\":" << static_cast<int>(oroad.road_width >> 16)
        << ",\"rd_split_state\":" << static_cast<int>(oinitengine.rd_split_state)
        << ",\"horizon_y\":" << static_cast<int>(oroad.horizon_y2)
        << ",\"horizon_base\":" << static_cast<int>(oroad.horizon_base)
        << ",\"car_x\":" << static_cast<int>(oinitengine.car_x_pos)
        << ",\"car_speed\":" << static_cast<int>(oinitengine.car_increment >> 16)
        << ",\"car_inc_old\":" << static_cast<int>(oferrari.car_inc_old)
        << ",\"car_gear\":" << (oinputs.gear ? 1 : 0)
        << ",\"car_revs\":" << static_cast<int>(oferrari.revs >> 16)
        << ",\"score\":" << static_cast<uint32_t>(ostats.score)
        << ",\"time_counter\":" << static_cast<int>(ostats.time_counter)
        << ",\"road0_h_sample\":[";
    for (int k = 0; k < 8; ++k) {
        if (k) out << ",";
        out << static_cast<int>(oroad.road0_h[SAMPLE_IDX[k]]);
    }
    out << "],\"road1_h_sample\":[";
    for (int k = 0; k < 8; ++k) {
        if (k) out << ",";
        out << static_cast<int>(oroad.road1_h[SAMPLE_IDX[k]]);
    }
    out << "],\"scenery_active\":" << scenery_active
        << ",\"traffic_active\":" << traffic_active
        << ",\"sprites_visible\":" << sprites_visible
        << ",\"traffic\":[";
    for (size_t k = 0; k < active_traffic.size(); ++k) {
        const oentry* t = active_traffic[k];
        if (k) out << ",";
        out << "{\"x\":" << static_cast<int>(t->x)
            << ",\"y\":" << static_cast<int>(t->y)
            << ",\"z\":" << static_cast<int>(t->z)
            << ",\"type\":" << static_cast<int>(t->type)
            << ",\"pal_src\":" << static_cast<int>(t->pal_src)
            << "}";
    }
    out << "]}\n";
}

// =============================================================================
// 5. CLI Entry Point
// =============================================================================

static void print_usage(const char* prog) {
    std::cerr << "Usage: " << prog
              << " --rom-dir <path> --scenario <json> --out <jsonl_path> [--frames N]\n";
}

int main(int argc, char* argv[]) {
    std::string rom_dir;
    std::string scenario_path;
    std::string out_path;
    int frames_override = -1;

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--rom-dir" && i + 1 < argc) {
            rom_dir = argv[++i];
        } else if (arg == "--scenario" && i + 1 < argc) {
            scenario_path = argv[++i];
        } else if (arg == "--out" && i + 1 < argc) {
            out_path = argv[++i];
        } else if (arg == "--frames" && i + 1 < argc) {
            frames_override = std::atoi(argv[++i]);
        } else if (arg == "-h" || arg == "--help") {
            print_usage(argv[0]);
            return 0;
        } else {
            std::cerr << "[cb_oracle] Unknown argument: " << arg << "\n";
            print_usage(argv[0]);
            return 2;
        }
    }

    if (rom_dir.empty() || scenario_path.empty() || out_path.empty()) {
        print_usage(argv[0]);
        return 2;
    }

    Scenario sc;
    std::string err;
    if (!load_scenario(scenario_path, sc, err)) {
        std::cerr << "[cb_oracle] Failed to load scenario: " << err << "\n";
        return 1;
    }
    if (frames_override > 0) {
        sc.frames = frames_override;
    }

    // Configure ROM path (with trailing separator for CannonBall conventions)
    config.data.rom_path = rom_dir;
    if (!config.data.rom_path.empty() && config.data.rom_path.back() != '/') {
        config.data.rom_path.push_back('/');
    }
    config.data.crc32 = 1;
    config.set_fps(2); // Authentic 60 Hz smooth mode (fps=60, tick_fps=60)

    if (!roms.load_revb_roms(false)) {
        std::cerr << "[cb_oracle] Failed to load USA Rev B ROM set from: " << rom_dir << "\n";
        return 1;
    }

    // Allocate empty widescreen patch RomLoader pointers so OMusic::enable() never dereferences nullptr
    omusic.load_widescreen_map("");

    // Initialize headless video hardware buffers (HWRoad, HWSprites, HWTiles)
    video.init(&roms, &config.video);

    // Initialize OutRun engine (USA Rev B, deterministic PRNG)
    outrun.cannonball_mode = Outrun::MODE_ORIGINAL;
    outrun.init();
    std::srand(0);

    if (sc.warp.enabled) {
        apply_warp(sc.warp);
    }

    std::ofstream out(out_path);
    if (!out) {
        std::cerr << "[cb_oracle] Cannot open output file: " << out_path << "\n";
        return 1;
    }

    // Exact authentic CannonBall 60 Hz tick loop (matches ref/cannonball/src/main/main.cpp)
    for (int f = 0; f < sc.frames; ++f) {
        cannonball::frame++;
        if (config.fps == 60) {
            cannonball::tick_frame = (cannonball::frame & 1) != 0;
        } else {
            cannonball::tick_frame = true;
        }

        apply_inputs_for_frame(sc, f);

        if (cannonball::tick_frame) {
            oinputs.tick();
            oinputs.do_gear();
        }

        outrun.tick(cannonball::tick_frame);

        if (cannonball::tick_frame) {
            input.frame_done();
        }
        osoundint.tick();

        emit_telemetry_line(out, f);
    }

    out.flush();
    if (!out) {
        std::cerr << "[cb_oracle] Write error on: " << out_path << "\n";
        return 1;
    }
    return 0;
}
