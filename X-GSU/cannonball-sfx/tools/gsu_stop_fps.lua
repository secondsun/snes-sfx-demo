-- ==============================================================================
-- gsu_stop_fps.lua — CannonBall SuperFX (GSU) STOP-per-Second Monitor for Mesen
-- ==============================================================================
-- Purpose:
--   Counts how many times the single GSU `stop` instruction in cannonball-sfx
--   (`SuperFX.sgs` -> `@gsu_halt`) executes per second, and renders a real-time
--   On-Screen Display (OSD) modeled after `X-GSU/utilities/superfx-fps.lua`.
--
-- How it works:
--   1. Locates the 24-bit GSU execution address of the `stop` ($00) opcode in
--      ROM Bank $03 (`GSUCODE`):
--        - First resolves `@gsu_halt` from `CannonBall.cpu.sym` and scans
--          forward in `emu.memType.gsuMemory` for the `stop` ($00) instruction.
--        - Falls back to scanning from `cb_gsu_entry` (or Bank $03 `$038000..
--          $03FFFF`) for the `@gsu_halt` signature (`rpix; rpix; 8x nop; stop; nop`).
--   2. Attaches a GSU execution callback (`emu.cpuType.gsu`,
--      `emu.memType.gsuMemory`) directly on that single `stop` address.
--   3. Maintains a 1-second (60 SNES-frame) rolling window of `stop` hits,
--      master-clock interval timing between consecutive stops, session average,
--      and draws an OSD overlay via `emu.drawString()`.
--
-- Compatibility & Loading:
--   - Load interactively in Mesen:
--       Debug -> Script Window -> Open -> tools/gsu_stop_fps.lua -> Run
--   - Run headlessly in testrunner mode:
--       Mesen --testrunner --timeout=15 tools/gsu_stop_fps.lua CannonBall.sfc
--     Optional env vars:
--       CB_SYM_FILE    Path to CannonBall.cpu.sym
--       CB_MAX_FRAMES  Stop and exit after N SNES frames (default: 0 = run forever)
--
-- Interoperability for Agents & Tooling:
--   - Metrics are published to `_G.SuperFX_StopFPS`.
--   - Emits periodic `[GSU_STOP_FPS]` console logs for headless parsing.
-- ==============================================================================

local CONFIG = {
    -- Overlay screen position (in SNES 256x224 pixels)
    x = 8,
    y = 8,

    -- Display configuration
    show_details = true,         -- Show interval (ms), avg, and total stop/frame counts
    bg_color = 0x80000000,       -- Semi-transparent black background box

    -- Dynamic text colors based on GSU stops/sec
    color_high = 0x00FF66,       -- Green (>= 55 stops/s)
    color_med  = 0xFFFF00,       -- Yellow (>= 25 stops/s)
    color_low  = 0xFF4444,       -- Red (< 25 stops/s)
    color_sub  = 0xCCCCCC,       -- Light grey for secondary stats

    -- Performance thresholds (stops/sec)
    rate_high_threshold = 55.0,
    rate_med_threshold  = 25.0,

    -- Measurement parameters
    window_frames = 60,          -- Rolling window in SNES frames (~1.0s at NTSC 60.0988 Hz)
    console_log_interval = 60,   -- Emit console log every N SNES frames (~1s, 0 = disable)

    -- Optional headless frame cap (0 = run indefinitely)
    max_frames = tonumber(os.getenv("CB_MAX_FRAMES") or "0") or 0,

    -- GSU Bank $03 search range if .cpu.sym is unavailable
    gsucode_start = 0x038000,
    gsucode_end   = 0x03FFFF
}

-- SNES NTSC constants
local SNES_FPS      = 60.0988
local MASTER_CLK_HZ = 21477272.0

-- Exact assembled byte sequence of `@gsu_halt` in SuperFX.sgs:
--   rpix ($3D $4C), rpix ($3D $4C), 8x nop ($01), stop ($00), nop ($01)
local HALT_SIGNATURE = {
    0x3D, 0x4C,
    0x3D, 0x4C,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x00,
    0x01
}
local HALT_SIG_STOP_OFFSET = 12  -- 0-based offset of `stop` ($00) inside HALT_SIGNATURE

-- State variables
local gsu_stop_addr = nil
local stop_cb_handle = nil
local last_rom_path = nil
local initialized = false

local snes_frame_count = 0
local gsu_stop_count = 0
local stops_this_frame = 0

local first_stop_snes_frame = nil
local last_stop_mc = nil

-- Rolling window of SNES frame timestamps (0-based frame index when each `stop` executed)
local stop_history = {}

-- Metrics
local current_rolling_rate = 0.0
local instant_rate = 0.0
local instant_delta_ms = 0.0
local min_rate = nil
local max_rate = nil

-- Global export table for agent / script interoperability
_G.SuperFX_StopFPS = {
    stops_per_sec = 0.0,
    instant_stops_per_sec = 0.0,
    average_stops_per_sec = 0.0,
    interval_ms = 0.0,
    gsu_stop_count = 0,
    snes_frame_count = 0,
    stops_last_frame = 0,
    min_stops_per_sec = 0.0,
    max_stops_per_sec = 0.0,
    gsu_stop_addr = nil
}

-- ------------------------------------------------------------------------------
-- Logging & Timing Helpers
-- ------------------------------------------------------------------------------
local function log_msg(msg)
    print(msg)
    if emu.log then
        emu.log(msg)
    end
end

local function get_master_clock()
    local st = emu.getState()
    if not st then return 0 end
    return st["snes.masterClock"] or st["masterClock"] or 0
end

local function get_script_dir()
    local src = debug.getinfo(1, "S").source
    if src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    return src:match("(.*/)") or "./"
end

-- ------------------------------------------------------------------------------
-- GSU `stop` Address Resolution
-- ------------------------------------------------------------------------------
local function parse_sym_file(path)
    local f = io.open(path, "r")
    if not f then return nil end

    local syms = {}
    for line in f:lines() do
        local hex_addr, sym = line:match("^%s*al%s+([0-9A-Fa-f]+)%s+%.?([@%w_]+)")
        if hex_addr and sym then
            if sym == "@gsu_halt" or sym == "cb_gsu_entry" or sym == "cb_render_test_grid_function" then
                syms[sym] = tonumber(hex_addr, 16) & 0xFFFFFF
            end
        end
    end
    f:close()
    return syms
end

local function read_gsu_byte(addr)
    return emu.read(addr, emu.memType.gsuMemory, false)
end

local function find_signature_in_range(start_addr, end_addr)
    local sig_len = #HALT_SIGNATURE
    local limit = end_addr - sig_len + 1
    for addr = start_addr, limit do
        if read_gsu_byte(addr) == HALT_SIGNATURE[1] then
            local matched = true
            for i = 2, sig_len do
                if read_gsu_byte(addr + i - 1) ~= HALT_SIGNATURE[i] then
                    matched = false
                    break
                end
            end
            if matched then
                return addr + HALT_SIG_STOP_OFFSET
            end
        end
    end
    return nil
end

local function locate_stop_from_halt_label(halt_addr)
    -- Verify the exact signature first if present at @gsu_halt
    local sig_hit = find_signature_in_range(halt_addr, halt_addr + 32)
    if sig_hit then
        return sig_hit
    end
    -- Otherwise scan forward from @gsu_halt for the single `stop` ($00) opcode
    for off = 0, 31 do
        if read_gsu_byte(halt_addr + off) == 0x00 then
            return halt_addr + off
        end
    end
    return nil
end

local function collect_candidate_sym_paths()
    local paths = {}
    local env_sym = os.getenv("CB_SYM_FILE")
    if env_sym and env_sym ~= "" then
        table.insert(paths, env_sym)
    end

    local rom_info = (emu.getRomInfo and emu.getRomInfo()) or nil
    if rom_info and rom_info.path and rom_info.path ~= "" then
        local rom_dir = rom_info.path:match("(.*/)") or ""
        local rom_base = rom_info.path:match(".*/(.*)%.[^%.]+$") or "CannonBall"
        table.insert(paths, rom_dir .. rom_base .. ".cpu.sym")
        table.insert(paths, rom_dir .. "CannonBall.cpu.sym")
    end

    local script_dir = get_script_dir()
    table.insert(paths, script_dir .. "../CannonBall.cpu.sym")
    table.insert(paths, script_dir .. "CannonBall.cpu.sym")
    table.insert(paths, "CannonBall.cpu.sym")
    table.insert(paths, "snes-sfx-demo/X-GSU/cannonball-sfx/CannonBall.cpu.sym")
    return paths
end

local function resolve_gsu_stop_address()
    local syms = nil
    local sym_path = nil

    for _, path in ipairs(collect_candidate_sym_paths()) do
        local parsed = parse_sym_file(path)
        if parsed and (parsed["@gsu_halt"] or parsed["cb_gsu_entry"]) then
            syms = parsed
            sym_path = path
            break
        end
    end

    -- Tier 1: Resolve directly from `@gsu_halt` symbol + opcode verification
    if syms and syms["@gsu_halt"] then
        local addr = locate_stop_from_halt_label(syms["@gsu_halt"])
        if addr then
            log_msg(string.format(
                "[GSU-STOP] Resolved GSU `stop` at 0x%06X (@gsu_halt=0x%06X + %d, from %s)",
                addr, syms["@gsu_halt"], addr - syms["@gsu_halt"], sym_path
            ))
            return addr
        end
    end

    -- Tier 2: Scan from `cb_gsu_entry` forward for the `@gsu_halt` byte signature
    if syms and syms["cb_gsu_entry"] then
        local scan_end = syms["cb_render_test_grid_function"] or (syms["cb_gsu_entry"] + 512)
        local addr = find_signature_in_range(syms["cb_gsu_entry"], scan_end)
        if addr then
            log_msg(string.format(
                "[GSU-STOP] Resolved GSU `stop` at 0x%06X via signature from cb_gsu_entry (from %s)",
                addr, sym_path
            ))
            return addr
        end
    end

    -- Tier 3: Scan Bank $03 (`GSUCODE`) directly in GSU memory (works without .cpu.sym)
    local addr = find_signature_in_range(CONFIG.gsucode_start, CONFIG.gsucode_end)
    if addr then
        log_msg(string.format(
            "[GSU-STOP] Resolved GSU `stop` at 0x%06X via Bank $03 signature scan (no .cpu.sym required)",
            addr
        ))
        return addr
    end

    log_msg("[GSU-STOP] ERROR: Could not locate GSU `stop` instruction in Bank $03.")
    return nil
end

-- ------------------------------------------------------------------------------
-- State Reset & Callback Registration
-- ------------------------------------------------------------------------------
local function reset_metrics()
    snes_frame_count = 0
    gsu_stop_count = 0
    stops_this_frame = 0
    first_stop_snes_frame = nil
    last_stop_mc = nil
    stop_history = {}
    current_rolling_rate = 0.0
    instant_rate = 0.0
    instant_delta_ms = 0.0
    min_rate = nil
    max_rate = nil
end

local function onGsuStop(address, value)
    gsu_stop_count = gsu_stop_count + 1
    stops_this_frame = stops_this_frame + 1
    table.insert(stop_history, snes_frame_count)

    if first_stop_snes_frame == nil then
        first_stop_snes_frame = snes_frame_count
    end

    local now_mc = get_master_clock()
    if last_stop_mc ~= nil and now_mc > last_stop_mc then
        local delta_mc = now_mc - last_stop_mc
        instant_delta_ms = (delta_mc / MASTER_CLK_HZ) * 1000.0
        instant_rate = MASTER_CLK_HZ / delta_mc

        if min_rate == nil or instant_rate < min_rate then
            min_rate = instant_rate
        end
        if max_rate == nil or instant_rate > max_rate then
            max_rate = instant_rate
        end
    end
    last_stop_mc = now_mc
end

local function attach_stop_callback()
    if stop_cb_handle and emu.removeMemoryCallback then
        pcall(function()
            emu.removeMemoryCallback(stop_cb_handle, emu.callbackType.exec, gsu_stop_addr, gsu_stop_addr, emu.cpuType.gsu, emu.memType.gsuMemory)
        end)
        stop_cb_handle = nil
    end

    reset_metrics()
    gsu_stop_addr = resolve_gsu_stop_address()
    _G.SuperFX_StopFPS.gsu_stop_addr = gsu_stop_addr

    if gsu_stop_addr then
        local ok, handle_or_err = pcall(function()
            return emu.addMemoryCallback(
                onGsuStop,
                emu.callbackType.exec,
                gsu_stop_addr,
                gsu_stop_addr,
                emu.cpuType.gsu,
                emu.memType.gsuMemory
            )
        end)
        if ok then
            stop_cb_handle = handle_or_err
        else
            log_msg("[GSU-STOP] ERROR registering GSU exec callback: " .. tostring(handle_or_err))
        end
    end
end

-- ------------------------------------------------------------------------------
-- Per-Frame Update & Screen Overlay
-- ------------------------------------------------------------------------------
local function onEndFrame()
    -- Detect ROM load or ROM swap
    local rom_info = (emu.getRomInfo and emu.getRomInfo()) or nil
    local current_rom = rom_info and rom_info.path or nil
    if not initialized or current_rom ~= last_rom_path then
        last_rom_path = current_rom
        attach_stop_callback()
        initialized = true
    end

    snes_frame_count = snes_frame_count + 1
    local stops_last_frame = stops_this_frame
    stops_this_frame = 0

    -- Prune stops older than sliding window (strictly `<` keeps exact window_frames)
    local cutoff_frame = snes_frame_count - CONFIG.window_frames
    while #stop_history > 0 and stop_history[1] < cutoff_frame do
        table.remove(stop_history, 1)
    end

    -- Calculate rolling stops/sec over the sliding window
    if first_stop_snes_frame ~= nil and snes_frame_count > first_stop_snes_frame then
        local effective_span = math.min(snes_frame_count - first_stop_snes_frame, CONFIG.window_frames)
        if effective_span > 0 then
            current_rolling_rate = (#stop_history / effective_span) * SNES_FPS
        end
    else
        current_rolling_rate = 0.0
    end

    -- Calculate cumulative session average stops/sec
    local avg_rate = 0.0
    if first_stop_snes_frame ~= nil and snes_frame_count > first_stop_snes_frame then
        local total_span = snes_frame_count - first_stop_snes_frame
        avg_rate = (gsu_stop_count / total_span) * SNES_FPS
    end

    -- Update global interoperability structure
    _G.SuperFX_StopFPS.stops_per_sec = current_rolling_rate
    _G.SuperFX_StopFPS.instant_stops_per_sec = instant_rate
    _G.SuperFX_StopFPS.average_stops_per_sec = avg_rate
    _G.SuperFX_StopFPS.interval_ms = instant_delta_ms
    _G.SuperFX_StopFPS.gsu_stop_count = gsu_stop_count
    _G.SuperFX_StopFPS.snes_frame_count = snes_frame_count
    _G.SuperFX_StopFPS.stops_last_frame = stops_last_frame
    _G.SuperFX_StopFPS.min_stops_per_sec = min_rate or 0.0
    _G.SuperFX_StopFPS.max_stops_per_sec = max_rate or 0.0

    -- Pick color based on stops/sec
    local rate_color = CONFIG.color_low
    if current_rolling_rate >= CONFIG.rate_high_threshold then
        rate_color = CONFIG.color_high
    elseif current_rolling_rate >= CONFIG.rate_med_threshold then
        rate_color = CONFIG.color_med
    end

    -- Render On-Screen Display (OSD)
    local x = CONFIG.x
    local y = CONFIG.y

    local header_text
    if not gsu_stop_addr then
        header_text = "GSU STOP/s: ERR (stop addr not found)"
    elseif gsu_stop_count == 0 then
        header_text = "GSU STOP/s: -- (waiting for GSU)"
    else
        header_text = string.format("GSU STOP/s: %.1f", current_rolling_rate)
    end

    emu.drawString(x, y, header_text, rate_color, CONFIG.bg_color)

    if CONFIG.show_details and gsu_stop_count > 0 then
        local line2 = string.format("dt: %.2fms (%.1f/s) | Avg: %.1f",
                                    instant_delta_ms, instant_rate, avg_rate)
        local line3 = string.format("Stops: %d (%d/f) | SNES: %d",
                                    gsu_stop_count, stops_last_frame, snes_frame_count)

        emu.drawString(x, y + 10, line2, CONFIG.color_sub, CONFIG.bg_color)
        emu.drawString(x, y + 20, line3, CONFIG.color_sub, CONFIG.bg_color)
    end

    -- Periodic console output for headless testrunner / agents
    if CONFIG.console_log_interval > 0 and (snes_frame_count % CONFIG.console_log_interval == 0) then
        print(string.format(
            "[GSU_STOP_FPS] snes_f=%d stops=%d stop_fps=%.1f instant=%.1f dt=%.2fms avg=%.1f stops_last_f=%d",
            snes_frame_count, gsu_stop_count, current_rolling_rate,
            instant_rate, instant_delta_ms, avg_rate, stops_last_frame
        ))
    end

    -- Optional headless auto-exit
    if CONFIG.max_frames > 0 and snes_frame_count >= CONFIG.max_frames then
        print(string.format(
            "[GSU_STOP_FPS] SUMMARY snes_f=%d stops=%d stop_fps=%.1f avg=%.1f min=%.1f max=%.1f addr=0x%06X",
            snes_frame_count, gsu_stop_count, current_rolling_rate, avg_rate,
            min_rate or 0.0, max_rate or 0.0, gsu_stop_addr or 0
        ))
        emu.stop(0)
    end
end

-- ------------------------------------------------------------------------------
-- Initialize Immediately (if ROM already loaded) & Register Frame Callback
-- ------------------------------------------------------------------------------
local init_rom = (emu.getRomInfo and emu.getRomInfo()) or nil
if init_rom and init_rom.path and init_rom.path ~= "" then
    last_rom_path = init_rom.path
    attach_stop_callback()
    initialized = true
end

emu.addEventCallback(onEndFrame, emu.eventType.endFrame)
log_msg("[GSU-STOP] CannonBall GSU `stop` counter loaded.")
