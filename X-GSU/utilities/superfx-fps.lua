-- ==============================================================================
-- superfx-fps.lua — SuperFX (GSU) Engine FPS Monitor & Screen Overlay for Mesen
-- ==============================================================================
-- Purpose:
--   Monitors the render frame rate of the SuperFX RISC coprocessor for games and
--   demos powered by the X-GSU library (e.g., IsoEngine, StarshipMap, SpriteScale).
--
-- How it works:
--   In X-GSU / SuperFX double-buffered rendering architectures, the SNES CPU's
--   VBlank interrupt swaps display buffers by toggling the zero-page flag
--   `VRAM_screen_select` (alternating between 0 and 1) once a full SuperFX frame
--   has been computed and DMA'd into VRAM.
--   This script tracks writes and transitions to `VRAM_screen_select`, calculates
--   both a 1-second rolling FPS and instantaneous frame latency, and renders a
--   real-time On-Screen Display (OSD) directly onto the game screen via
--   Mesen's `emu.drawString()`.
--
-- Compatibility & Loading:
--   - Load interactively at runtime in Mesen via:
--       Debug -> Script Window -> New / Open -> Run
--   - Run headlessly in testrunner mode:
--       Mesen --testrunner utilities/superfx-fps.lua IsoEngine/SuperFX.sfc
--
-- Interoperability for Agents & Tooling:
--   - Performance metrics are published to the global table `_G.SuperFX_FPS`
--     so external scripts, profilers, and agent MCP tools can inspect them.
--   - Emits structured console logs for headless parsing and automated analysis.
-- ==============================================================================

local CONFIG = {
    -- Overlay screen position (in SNES 256x224 pixels)
    x = 8,
    y = 8,

    -- Display configuration
    show_details = true,         -- Show latency (ms, frames) and total frame counts
    bg_color = 0x80000000,       -- Semi-transparent black background box (or 0xFF000000)

    -- Dynamic text colors based on FPS performance
    color_high = 0x00FF66,       -- Green (>= 20 FPS)
    color_med  = 0xFFFF00,       -- Yellow (>= 12 FPS)
    color_low  = 0xFF4444,       -- Red (< 12 FPS)
    color_sub  = 0xCCCCCC,       -- Light grey for secondary stats

    -- Thresholds
    fps_high_threshold = 20.0,
    fps_med_threshold  = 12.0,

    -- Measurement parameters
    window_frames = 60,          -- Rolling window in SNES frames (~1.0s at NTSC 60.0988 Hz)
    active_window_swaps = 12,    -- Rolling window of active SuperFX frames for render-rate FPS
    idle_detect_frames = 15,     -- Mark engine IDLE after N SNES frames with no active render
    idle_gap_frames = 30,        -- Fallback idle gap threshold when SFX_buffer_position is absent
    console_log_interval = 60,   -- Emit console log every N SNES frames (~1s, 0 = disable)
    fallback_addr = 0x003C       -- Default address for VRAM_screen_select if sym missing
}

-- SNES NTSC Master Refresh Rate
local SNES_FPS = 60.0988

-- State variables
local vram_screen_select_addr = nil
local buf_pos_addr = nil
local gsu_render_enabled_addr = nil
local last_rom_path = nil
local initialized = false

local snes_frame_count = 0
local sfx_frame_count = 0

local last_vram_val = nil
local last_buf_pos = nil
local active_render_origin = nil
local last_swap_snes_frame = nil
local first_swap_snes_frame = nil

-- Rolling window of SNES frame timestamps where buffer swaps occurred (for wall-clock throughput)
local swap_history = {}
-- Rolling window of active SuperFX frame durations (in SNES frames) for true render-rate FPS
local active_duration_history = {}
local total_active_snes_frames = 0
local measured_active_frames = 0

-- Metrics
local current_rolling_fps = 0.0
local throughput_fps = 0.0
local instant_fps = 0.0
local instant_delta_frames = 0
local instant_delta_ms = 0.0
local is_idle = false
local min_fps = nil
local max_fps = nil

-- Global export table for agent / script interoperability
_G.SuperFX_FPS = {
    current_fps = 0.0,
    throughput_fps = 0.0,
    instant_fps = 0.0,
    average_fps = 0.0,
    frame_time_ms = 0.0,
    sfx_frame_count = 0,
    snes_frame_count = 0,
    is_idle = false,
    min_fps = 0.0,
    max_fps = 0.0,
    vram_select_addr = nil
}

-- ------------------------------------------------------------------------------
-- Symbol Resolution Helper
-- ------------------------------------------------------------------------------
local function get_script_dir()
    local src = debug.getinfo(1, "S").source
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    return src:match("(.*/)") or "./"
end

local function parse_sym_file(path)
    local f = io.open(path, "r")
    if not f then return nil end

    local syms = {}
    for line in f:lines() do
        local hex_addr, sym = line:match("^al (%x+) %.([%w_]+)")
        if hex_addr and (sym == "VRAM_screen_select" or sym == "SFX_buffer_position" or sym == "gsu_render_enabled") then
            syms[sym] = tonumber(hex_addr, 16) & 0xFFFF
        end
    end
    f:close()
    if syms.VRAM_screen_select then
        return syms
    end
    return nil
end

local function resolve_vram_screen_select()
    local resolved_syms = nil
    local resolved_path = nil

    -- 1. Try reading path of loaded ROM from Mesen API
    local rom_info = (emu.getRomInfo and emu.getRomInfo()) or nil
    if rom_info and rom_info.path and rom_info.path ~= "" then
        local rom_dir = rom_info.path:match("(.*/)") or ""
        local rom_base = rom_info.path:match(".*/(.*)%.[^%.]+$") or "SuperFX"

        local candidate_syms = {
            rom_dir .. rom_base .. ".cpu.sym",
            rom_dir .. "SuperFX.cpu.sym",
            rom_dir .. "Test.cpu.sym"
        }
        for _, path in ipairs(candidate_syms) do
            local s = parse_sym_file(path)
            if s then
                resolved_syms = s
                resolved_path = path
                break
            end
        end
    end

    -- 2. Try candidate paths relative to this script / project structure
    if not resolved_syms then
        local script_dir = get_script_dir()
        local fallback_syms = {
            script_dir .. "../IsoEngine/SuperFX.cpu.sym",
            script_dir .. "../IsoRPGDemo/SuperFX.cpu.sym",
            script_dir .. "../StarshipMap/SuperFX.cpu.sym",
            script_dir .. "../../SpriteScale/SuperFX.cpu.sym",
            script_dir .. "SuperFX.cpu.sym",
            "SuperFX.cpu.sym",
            "snes-sfx-demo/X-GSU/IsoEngine/SuperFX.cpu.sym",
            "snes-sfx-demo/X-GSU/IsoRPGDemo/SuperFX.cpu.sym",
            "snes-sfx-demo/X-GSU/StarshipMap/SuperFX.cpu.sym",
            "snes-sfx-demo/SpriteScale/SuperFX.cpu.sym"
        }
        for _, path in ipairs(fallback_syms) do
            local s = parse_sym_file(path)
            if s then
                resolved_syms = s
                resolved_path = path
                break
            end
        end
    end

    if resolved_syms then
        vram_screen_select_addr = resolved_syms.VRAM_screen_select
        buf_pos_addr = resolved_syms.SFX_buffer_position
        gsu_render_enabled_addr = resolved_syms.gsu_render_enabled
        local msg = string.format("[SFX-FPS] Resolved VRAM_screen_select at 0x%04X (from %s)",
                                  vram_screen_select_addr, resolved_path)
        print(msg)
        emu.log(msg)
    else
        vram_screen_select_addr = CONFIG.fallback_addr
        buf_pos_addr = nil
        gsu_render_enabled_addr = nil
        local msg = string.format("[SFX-FPS] Could not locate .cpu.sym; defaulting VRAM_screen_select to 0x%04X",
                                  vram_screen_select_addr)
        print(msg)
        emu.log(msg)
    end

    _G.SuperFX_FPS.vram_select_addr = vram_screen_select_addr
end

-- ------------------------------------------------------------------------------
-- Core Measurement Logic
-- ------------------------------------------------------------------------------
local function record_buffer_swap(new_val)
    sfx_frame_count = sfx_frame_count + 1
    table.insert(swap_history, snes_frame_count)
    is_idle = false

    if not first_swap_snes_frame then
        first_swap_snes_frame = snes_frame_count
    end

    local measured_delta = nil
    if active_render_origin ~= nil then
        measured_delta = snes_frame_count - active_render_origin
    elseif last_swap_snes_frame ~= nil then
        local gap = snes_frame_count - last_swap_snes_frame
        -- Without SFX_buffer_position, treat long silent gaps as waking from idle
        if buf_pos_addr ~= nil or gap <= CONFIG.idle_gap_frames then
            measured_delta = gap
        end
    end

    if measured_delta and measured_delta > 0 then
        instant_delta_frames = measured_delta
        instant_fps = SNES_FPS / measured_delta
        instant_delta_ms = (measured_delta / SNES_FPS) * 1000.0

        total_active_snes_frames = total_active_snes_frames + measured_delta
        measured_active_frames = measured_active_frames + 1

        table.insert(active_duration_history, measured_delta)
        while #active_duration_history > CONFIG.active_window_swaps do
            table.remove(active_duration_history, 1)
        end

        if min_fps == nil or instant_fps < min_fps then
            min_fps = instant_fps
        end
        if max_fps == nil or instant_fps > max_fps then
            max_fps = instant_fps
        end
    end

    active_render_origin = nil
    last_swap_snes_frame = snes_frame_count
    last_vram_val = new_val
end

local function onBufPosWrite(address, value)
    local v = value & 0xFF
    -- Transition 0 -> 1 marks Pass 0A DMA after GSU Pass 0 was kicked 1 frame earlier
    if v == 1 and (last_buf_pos == nil or last_buf_pos == 0) then
        -- Render pipeline origin is 2 frames before Pass 0A VBlank (matches Pass 1B -> Pass 1B span)
        active_render_origin = snes_frame_count - 1
    end
    last_buf_pos = v
end

local function onVramSelectWrite(address, value)
    -- VRAM_screen_select is a binary toggle between screen 0 and screen 1
    local v = value & 0xFF
    if v == 0 or v == 1 then
        if last_vram_val ~= nil and v ~= last_vram_val then
            record_buffer_swap(v)
        else
            last_vram_val = v
        end
    end
end

-- ------------------------------------------------------------------------------
-- Per-Frame Update & Screen Overlay
-- ------------------------------------------------------------------------------
local function onEndFrame()
    snes_frame_count = snes_frame_count + 1

    -- Detect ROM load or ROM swap
    local rom_info = (emu.getRomInfo and emu.getRomInfo()) or nil
    local current_rom = rom_info and rom_info.path or nil
    if not initialized or current_rom ~= last_rom_path then
        resolve_vram_screen_select()
        last_rom_path = current_rom

        -- Register memory callback on VRAM_screen_select (and SFX_buffer_position if present)
        if vram_screen_select_addr then
            pcall(function()
                emu.addMemoryCallback(onVramSelectWrite,
                                      emu.callbackType.write,
                                      vram_screen_select_addr,
                                      vram_screen_select_addr,
                                      emu.cpuType.snes,
                                      emu.memType.snesMemory)
            end)
        end
        if buf_pos_addr then
            pcall(function()
                emu.addMemoryCallback(onBufPosWrite,
                                      emu.callbackType.write,
                                      buf_pos_addr,
                                      buf_pos_addr,
                                      emu.cpuType.snes,
                                      emu.memType.snesMemory)
            end)
        end
        initialized = true
    end

    -- Fallback polling check in case memory callback is delayed or missed
    if vram_screen_select_addr then
        local current_val = emu.read(vram_screen_select_addr, emu.memType.snesMemory, false)
        if (current_val == 0 or current_val == 1) then
            if last_vram_val ~= nil and current_val ~= last_vram_val then
                record_buffer_swap(current_val)
            else
                last_vram_val = current_val
            end
        end
    end

    local current_buf_pos = 0
    if buf_pos_addr then
        current_buf_pos = emu.read(buf_pos_addr, emu.memType.snesMemory, false)
        if current_buf_pos == 1 and (last_buf_pos == nil or last_buf_pos == 0) and active_render_origin == nil then
            active_render_origin = snes_frame_count - 2
        end
        last_buf_pos = current_buf_pos
    end

    local render_enabled = true
    if gsu_render_enabled_addr then
        render_enabled = (emu.read(gsu_render_enabled_addr, emu.memType.snesMemory, false) & 0xFF) ~= 0
    end

    -- Detect static/cached idle state vs active rendering
    if not render_enabled then
        is_idle = true
    elseif last_swap_snes_frame ~= nil then
        local frames_since_swap = snes_frame_count - last_swap_snes_frame
        if buf_pos_addr ~= nil then
            is_idle = (current_buf_pos == 0) and (frames_since_swap > CONFIG.idle_detect_frames)
        else
            is_idle = frames_since_swap > CONFIG.idle_gap_frames
        end
    else
        is_idle = false
    end

    -- Prune swaps older than sliding window (CONFIG.window_frames) for wall-clock throughput
    local cutoff_frame = snes_frame_count - CONFIG.window_frames
    while #swap_history > 0 and swap_history[1] <= cutoff_frame do
        table.remove(swap_history, 1)
    end

    if first_swap_snes_frame and snes_frame_count > first_swap_snes_frame then
        local effective_span = math.min(snes_frame_count - first_swap_snes_frame, CONFIG.window_frames)
        if effective_span > 0 then
            throughput_fps = (#swap_history / effective_span) * SNES_FPS
        end
    else
        throughput_fps = 0.0
    end

    -- Calculate true active SuperFX render FPS (unaffected by idle/static frame skipping)
    if #active_duration_history > 0 then
        local sum_frames = 0
        for _, d in ipairs(active_duration_history) do
            sum_frames = sum_frames + d
        end
        current_rolling_fps = (#active_duration_history / sum_frames) * SNES_FPS
    elseif sfx_frame_count > 0 then
        current_rolling_fps = throughput_fps
    else
        current_rolling_fps = 0.0
    end

    -- Calculate cumulative active session average
    local avg_fps = 0.0
    if total_active_snes_frames > 0 and measured_active_frames > 0 then
        avg_fps = (measured_active_frames / total_active_snes_frames) * SNES_FPS
    elseif first_swap_snes_frame and snes_frame_count > first_swap_snes_frame then
        local total_span = snes_frame_count - first_swap_snes_frame
        avg_fps = (sfx_frame_count / total_span) * SNES_FPS
    end

    -- Update global interoperability structure
    _G.SuperFX_FPS.current_fps = current_rolling_fps
    _G.SuperFX_FPS.throughput_fps = throughput_fps
    _G.SuperFX_FPS.instant_fps = instant_fps
    _G.SuperFX_FPS.average_fps = avg_fps
    _G.SuperFX_FPS.frame_time_ms = instant_delta_ms
    _G.SuperFX_FPS.sfx_frame_count = sfx_frame_count
    _G.SuperFX_FPS.snes_frame_count = snes_frame_count
    _G.SuperFX_FPS.is_idle = is_idle
    _G.SuperFX_FPS.min_fps = min_fps or 0.0
    _G.SuperFX_FPS.max_fps = max_fps or 0.0

    -- Pick color based on performance
    local fps_color = CONFIG.color_low
    if is_idle and sfx_frame_count == 0 then
        fps_color = CONFIG.color_sub
    elseif current_rolling_fps >= CONFIG.fps_high_threshold then
        fps_color = CONFIG.color_high
    elseif current_rolling_fps >= CONFIG.fps_med_threshold then
        fps_color = CONFIG.color_med
    end

    -- Render on-screen display (OSD)
    local x = CONFIG.x
    local y = CONFIG.y

    local fps_text
    if sfx_frame_count == 0 then
        fps_text = is_idle and "SFX FPS: IDLE (60Hz UI)" or "SFX FPS: -- (waiting for engine)"
    elseif is_idle then
        fps_text = string.format("SFX FPS: %.1f (IDLE)", current_rolling_fps)
    else
        fps_text = string.format("SFX FPS: %.1f", current_rolling_fps)
    end

    -- Main FPS Header
    emu.drawString(x, y, fps_text, fps_color, CONFIG.bg_color)

    -- Secondary Metrics
    if CONFIG.show_details and sfx_frame_count > 0 then
        local line2 = string.format("Time: %.1fms (%df) | Avg: %.1f",
                                    instant_delta_ms, instant_delta_frames, avg_fps)
        local line3 = string.format("Frames: %d SFX / %d SNES",
                                    sfx_frame_count, snes_frame_count)

        emu.drawString(x, y + 10, line2, CONFIG.color_sub, CONFIG.bg_color)
        emu.drawString(x, y + 20, line3, CONFIG.color_sub, CONFIG.bg_color)
    end

    -- Periodic console output for headless testrunner / agents
    if CONFIG.console_log_interval > 0 and (snes_frame_count % CONFIG.console_log_interval == 0) then
        print(string.format("[SFX_FPS] snes_f=%d sfx_f=%d fps=%.1f instant_fps=%.1f latency=%.1fms avg=%.1f idle=%s",
                            snes_frame_count, sfx_frame_count, current_rolling_fps,
                            instant_fps, instant_delta_ms, avg_fps, tostring(is_idle)))
    end
end

-- ------------------------------------------------------------------------------
-- Register Mesen Event Callbacks
-- ------------------------------------------------------------------------------
emu.addEventCallback(onEndFrame, emu.eventType.endFrame)

local init_msg = "[SFX-FPS] SuperFX FPS monitor loaded. Listening for VRAM_screen_select swaps..."
print(init_msg)
emu.log(init_msg)
