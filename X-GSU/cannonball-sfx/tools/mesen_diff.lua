-- ==============================================================================
-- mesen_diff.lua — Lockstep Differential Telemetry & Input Replay Runner
--
-- Drives CannonBall.sfc headlessly in Mesen CE, replaying scenario inputs,
-- optionally injecting WRAM warp state when `cb_warp_magic` is present in
-- `.cpu.sym`, capturing per-frame JSONL telemetry (including hardware-accurate
-- 224-scanline SNES OAM 8x8 sliver counts and GSU execution ms), and saving
-- PNG screenshots at selected frames.
--
-- Environment variables:
--   CB_SYM_FILE       Path to CannonBall.cpu.sym (default: CannonBall.cpu.sym)
--   CB_SCENARIO_JSON  Optional path to scenario JSON (inputs, warp, frames, png_frames)
--   CB_FRAMES         Total frames to run (overrides scenario.frames; default: 340)
--   CB_OUT_JSONL      Path to output JSONL file (optional)
--   CB_PNG_DIR        Directory for PNG screenshots (optional)
--   CB_PNG_FRAMES     Comma-separated frame numbers for PNG capture (optional)
-- ==============================================================================

io.stdout:setvbuf("no")

local SYM_FILE      = os.getenv("CB_SYM_FILE") or "CannonBall.cpu.sym"
local SCENARIO_PATH = os.getenv("CB_SCENARIO_JSON") or ""
local ENV_FRAMES    = os.getenv("CB_FRAMES")
local OUT_JSONL     = os.getenv("CB_OUT_JSONL") or ""
local PNG_DIR       = os.getenv("CB_PNG_DIR") or ""
local ENV_PNG_FRAMES = os.getenv("CB_PNG_FRAMES") or ""

local MASTER_CLK_HZ = 21477272.0

-- ==============================================================================
-- 1. Minimal Pure-Lua JSON Parser (RFC 8259 subset sufficient for scenarios)
-- ==============================================================================
local function json_decode(str)
    local pos = 1
    local len = #str

    local function skip_ws()
        while pos <= len do
            local b = str:byte(pos)
            if b == 32 or b == 9 or b == 10 or b == 13 then
                pos = pos + 1
            else
                break
            end
        end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1 -- skip opening '"'
        local out = {}
        while pos <= len do
            local ch = str:sub(pos, pos)
            if ch == '"' then
                pos = pos + 1
                return table.concat(out)
            elseif ch == "\\" then
                pos = pos + 1
                local esc = str:sub(pos, pos)
                if esc == '"' or esc == "\\" or esc == "/" then
                    table.insert(out, esc)
                elseif esc == "b" then table.insert(out, "\b")
                elseif esc == "f" then table.insert(out, "\f")
                elseif esc == "n" then table.insert(out, "\n")
                elseif esc == "r" then table.insert(out, "\r")
                elseif esc == "t" then table.insert(out, "\t")
                elseif esc == "u" then
                    local hex = str:sub(pos + 1, pos + 4)
                    local cp = tonumber(hex, 16) or 32
                    table.insert(out, (cp < 128) and string.char(cp) or "?")
                    pos = pos + 4
                else
                    table.insert(out, esc)
                end
                pos = pos + 1
            else
                table.insert(out, ch)
                pos = pos + 1
            end
        end
        error("unterminated JSON string")
    end

    local function parse_number()
        local s = pos
        if str:sub(pos, pos) == "-" then pos = pos + 1 end
        while pos <= len and str:sub(pos, pos):match("[0-9]") do pos = pos + 1 end
        if str:sub(pos, pos) == "." then
            pos = pos + 1
            while pos <= len and str:sub(pos, pos):match("[0-9]") do pos = pos + 1 end
        end
        local e = str:sub(pos, pos)
        if e == "e" or e == "E" then
            pos = pos + 1
            local sg = str:sub(pos, pos)
            if sg == "+" or sg == "-" then pos = pos + 1 end
            while pos <= len and str:sub(pos, pos):match("[0-9]") do pos = pos + 1 end
        end
        return tonumber(str:sub(s, pos - 1))
    end

    local function parse_array()
        pos = pos + 1 -- skip '['
        local arr = {}
        skip_ws()
        if str:sub(pos, pos) == "]" then
            pos = pos + 1
            return arr
        end
        while pos <= len do
            skip_ws()
            table.insert(arr, parse_value())
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "," then
                pos = pos + 1
            elseif ch == "]" then
                pos = pos + 1
                return arr
            else
                error("expected ',' or ']' in JSON array at pos " .. pos)
            end
        end
        error("unterminated JSON array")
    end

    local function parse_object()
        pos = pos + 1 -- skip '{'
        local obj = {}
        skip_ws()
        if str:sub(pos, pos) == "}" then
            pos = pos + 1
            return obj
        end
        while pos <= len do
            skip_ws()
            if str:sub(pos, pos) ~= '"' then
                error("expected string key in JSON object at pos " .. pos)
            end
            local k = parse_string()
            skip_ws()
            if str:sub(pos, pos) ~= ":" then
                error("expected ':' after key at pos " .. pos)
            end
            pos = pos + 1
            skip_ws()
            obj[k] = parse_value()
            skip_ws()
            local ch = str:sub(pos, pos)
            if ch == "," then
                pos = pos + 1
            elseif ch == "}" then
                pos = pos + 1
                return obj
            else
                error("expected ',' or '}' in JSON object at pos " .. pos)
            end
        end
        error("unterminated JSON object")
    end

    parse_value = function()
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == '"' then return parse_string()
        elseif ch == "{" then return parse_object()
        elseif ch == "[" then return parse_array()
        elseif ch == "t" and str:sub(pos, pos + 3) == "true" then pos = pos + 4; return true
        elseif ch == "f" and str:sub(pos, pos + 4) == "false" then pos = pos + 5; return false
        elseif ch == "n" and str:sub(pos, pos + 3) == "null" then pos = pos + 4; return nil
        elseif ch == "-" or ch:match("[0-9]") then return parse_number()
        else error("unexpected JSON token at pos " .. pos .. ": " .. ch)
        end
    end

    return parse_value()
end

-- ==============================================================================
-- 2. Symbol Table, Scenario Loading & Configuration
-- ==============================================================================
local function get_script_dir()
    local src = debug.getinfo(1, "S").source
    if src and src:sub(1, 1) == "@" then
        src = src:sub(2)
    end
    return (src and src:match("^(.*[/\\])")) or "./"
end

local SCRIPT_DIR = get_script_dir()

local function open_with_fallback(path, mode, extra_cands)
    if not path or path == "" then return nil, nil end
    local cands = { path }
    if path:sub(1, 1) ~= "/" then
        table.insert(cands, SCRIPT_DIR .. path)
        table.insert(cands, SCRIPT_DIR .. "../" .. path)
        table.insert(cands, SCRIPT_DIR .. "../../../" .. path)
        table.insert(cands, SCRIPT_DIR .. "../../../../" .. path)
    end
    if extra_cands then
        for _, c in ipairs(extra_cands) do
            table.insert(cands, c)
        end
    end
    for _, c in ipairs(cands) do
        local f = io.open(c, mode)
        if f then return f, c end
    end
    return nil, nil
end

local function load_symbols(path)
    local syms = {}
    local f, resolved = open_with_fallback(path, "r", {
        SCRIPT_DIR .. "../CannonBall.cpu.sym",
    })
    if not f then
        print("[mesen_diff] WARN: could not open symbol file: " .. tostring(path))
        return syms
    end
    local count = 0
    for line in f:lines() do
        local addr_hex, name = line:match("^%s*al%s+([0-9A-Fa-f]+)%s+%.?([A-Za-z0-9_@]+)")
        if addr_hex and name then
            syms[name] = tonumber(addr_hex, 16)
            count = count + 1
        end
    end
    f:close()
    print(string.format("[mesen_diff] loaded %d symbols from %s", count, tostring(resolved)))
    return syms
end

local SYMS = load_symbols(SYM_FILE)

local SCENARIO = nil
if SCENARIO_PATH ~= "" then
    local sf, sresolved = open_with_fallback(SCENARIO_PATH, "r")
    if sf then
        local raw = sf:read("*a")
        sf:close()
        local ok, parsed = pcall(json_decode, raw)
        if ok and type(parsed) == "table" then
            SCENARIO = parsed
            print("[mesen_diff] loaded scenario: " .. tostring(sresolved))
        else
            print("[mesen_diff] WARN: failed to parse CB_SCENARIO_JSON: " .. tostring(parsed))
        end
    else
        print("[mesen_diff] WARN: could not open CB_SCENARIO_JSON: " .. SCENARIO_PATH)
    end
end

local MAX_FRAMES = tonumber(ENV_FRAMES)
    or (SCENARIO and tonumber(SCENARIO.frames))
    or 340

-- Build set of PNG capture frames
local PNG_FRAME_SET = {}
if ENV_PNG_FRAMES ~= "" then
    for tok in ENV_PNG_FRAMES:gmatch("[^,%s]+") do
        local n = tonumber(tok)
        if n then PNG_FRAME_SET[n] = true end
    end
elseif SCENARIO then
    local pf = SCENARIO.png_frames or SCENARIO.capture_frames
    if type(pf) == "table" then
        for _, v in ipairs(pf) do
            local n = tonumber(v)
            if n then PNG_FRAME_SET[n] = true end
        end
    end
end

-- ==============================================================================
-- 3. Input Replay Normalization
--    Maps OutRun canonical actions to SNES joypad keys:
--      START -> start, ACCEL -> b, BRAKE -> y, GEAR -> a,
--      LEFT -> left, RIGHT -> right, COIN -> select
--    Also accepts direct SNES button names (A, B, X, Y, L, R, UP, DOWN, SELECT).
-- ==============================================================================
local BUTTON_MAP = {
    START  = "start",
    ACCEL  = "b",
    GAS    = "b",
    BRAKE  = "y",
    GEAR   = "a",
    SHIFT  = "a",
    LEFT   = "left",
    RIGHT  = "right",
    COIN   = "select",
    SELECT = "select",
    UP     = "up",
    DOWN   = "down",
    A      = "a",
    B      = "b",
    X      = "x",
    Y      = "y",
    L      = "l",
    R      = "r",
}

local INPUT_RANGES = {}
if SCENARIO and type(SCENARIO.inputs) == "table" then
    for _, entry in ipairs(SCENARIO.inputs) do
        if type(entry) == "table" then
            local f0 = tonumber(entry.start or entry.from or entry.start_frame or entry.f0 or entry.frame)
            local f1 = tonumber(entry["end"] or entry.to or entry.end_frame or entry.f1)
            if f0 and not f1 then
                local dur = tonumber(entry.duration or entry.frames) or 1
                f1 = f0 + dur - 1
            end
            if f0 and f1 then
                local mapped = {}
                local list = entry.buttons or entry.keys or entry.hold or entry.press
                if type(list) == "table" then
                    for _, bname in ipairs(list) do
                        local snes_k = BUTTON_MAP[tostring(bname):upper()]
                        if snes_k then mapped[snes_k] = true end
                    end
                elseif type(list) == "string" then
                    for bname in list:gmatch("[^,%s+]+") do
                        local snes_k = BUTTON_MAP[bname:upper()]
                        if snes_k then mapped[snes_k] = true end
                    end
                end
                local single = entry.button or entry.key or entry.action
                if type(single) == "string" then
                    local snes_k = BUTTON_MAP[single:upper()]
                    if snes_k then mapped[snes_k] = true end
                end
                -- Also allow inline boolean button fields: { start=10, end=60, ACCEL=true }
                for k, v in pairs(entry) do
                    if v == true or v == 1 then
                        local snes_k = BUTTON_MAP[tostring(k):upper()]
                        if snes_k then mapped[snes_k] = true end
                    end
                end
                if next(mapped) ~= nil then
                    table.insert(INPUT_RANGES, { f0 = f0, f1 = f1, buttons = mapped })
                end
            end
        end
    end
end

local current_inputs = {}
local function compute_inputs_for_frame(f)
    local out = {}
    for _, r in ipairs(INPUT_RANGES) do
        if f >= r.f0 and f <= r.f1 then
            for k, v in pairs(r.buttons) do
                out[k] = v
            end
        end
    end
    return out
end

-- ==============================================================================
-- 4. Memory Read/Write Helpers
-- ==============================================================================
local function read_u8(name)
    local a = SYMS[name]
    if not a then return nil end
    return emu.read(a, emu.memType.snesMemory, false)
end

local function read_u16(name)
    local a = SYMS[name]
    if not a then return nil end
    return emu.readWord(a, emu.memType.snesMemory, false)
end

local function to_s16(v)
    if not v then return 0 end
    v = v & 0xFFFF
    if v >= 0x8000 then return v - 0x10000 end
    return v
end

local function write_sym_u8(name, val)
    local a = SYMS[name]
    if not a then return false end
    emu.write(a, val & 0xFF, emu.memType.snesMemory)
    return true
end

local function write_sym_u16(name, val)
    local a = SYMS[name]
    if not a then return false end
    local u = val
    if u < 0 then u = u + 65536 end
    emu.writeWord(a, u & 0xFFFF, emu.memType.snesMemory)
    return true
end

-- ==============================================================================
-- 5. Optional WRAM Warp Injector (`cb_warp_magic` + `scenario.warp.enabled`)
-- ==============================================================================
local warp_enabled = (SYMS["cb_warp_magic"] ~= nil)
    and (SCENARIO ~= nil)
    and (type(SCENARIO.warp) == "table")
    and (SCENARIO.warp.enabled == true)

local WARP_STATE_MAP = {
    GS_INIT = 0, GS_ATTRACT = 0, ATTRACT = 0, TITLE = 0,
    GS_INIT_MUSIC = 1, GS_MUSIC = 1, MUSIC = 1, MUSIC_SELECT = 1,
    GS_INIT_GAME = 2, GS_START1 = 2, GS_START2 = 2, GS_START3 = 2, COUNTDOWN = 2,
    GS_INGAME = 3, RACE = 3, INGAME = 3,
    GS_INIT_BONUS = 4, GS_BONUS = 4, GOAL = 4, BONUS = 4,
    GS_INIT_GAMEOVER = 5, GS_GAMEOVER = 5, GAMEOVER = 5,
    GS_INIT_BEST1 = 6, GS_BEST1 = 6, GS_INIT_BEST2 = 6, GS_BEST2 = 6, NAME_ENTRY = 6,
}

local function to_warp_int(val, default)
    if val == nil then return default end
    if type(val) == "boolean" then return val and 1 or 0 end
    if type(val) == "number" then return math.floor(val) end
    local s = tostring(val):upper()
    if WARP_STATE_MAP[s] ~= nil then return WARP_STATE_MAP[s] end
    return tonumber(s) or default
end

local function apply_warp()
    if not warp_enabled then return end
    local w = SCENARIO.warp
    local magic = to_warp_int(w.magic, SYMS["CB_WARP_MAGIC"] or 0xCB57)

    -- Named aliases -> candidate WRAM symbols
    if w.stage_id ~= nil or w.stage ~= nil then
        local v = to_warp_int(w.stage_id ~= nil and w.stage_id or w.stage, 0)
        if not write_sym_u16("cb_warp_stage", v) then
            write_sym_u16("cb_warp_stage_id", v)
        end
    end
    if w.game_state ~= nil or w.state ~= nil then
        local v = to_warp_int(w.game_state ~= nil and w.game_state or w.state, 0)
        if not write_sym_u16("cb_warp_game_state", v) then
            write_sym_u16("cb_warp_state", v)
        end
    end
    if w.road_pos ~= nil then
        local v = to_warp_int(w.road_pos, 0)
        if SYMS["cb_warp_road_pos_lo"] and SYMS["cb_warp_road_pos_hi"] then
            write_sym_u16("cb_warp_road_pos_lo", v & 0xFFFF)
            write_sym_u16("cb_warp_road_pos_hi", (v >> 16) & 0xFFFF)
        elseif SYMS["cb_warp_road_pos"] then
            if v > 0xFFFF then
                emu.writeWord(SYMS["cb_warp_road_pos"], v & 0xFFFF, emu.memType.snesMemory)
                emu.writeWord(SYMS["cb_warp_road_pos"] + 2, (v >> 16) & 0xFFFF, emu.memType.snesMemory)
            else
                write_sym_u16("cb_warp_road_pos", v)
            end
        end
    end
    if w.road_seg ~= nil then
        write_sym_u16("cb_warp_road_seg", to_warp_int(w.road_seg, 0))
    end
    if w.road_ctrl ~= nil then
        write_sym_u16("cb_warp_road_ctrl", to_warp_int(w.road_ctrl, 0))
    end
    if w.road_width ~= nil then
        write_sym_u16("cb_warp_road_width", to_warp_int(w.road_width, 0))
    end
    if w.car_x ~= nil then
        write_sym_u16("cb_warp_car_x", to_warp_int(w.car_x, 0))
    end
    if w.car_speed ~= nil or w.speed ~= nil then
        local v = to_warp_int(w.car_speed ~= nil and w.car_speed or w.speed, 0)
        if not write_sym_u16("cb_warp_speed", v) then
            write_sym_u16("cb_warp_car_speed", v)
        end
    end
    if w.car_gear ~= nil or w.gear ~= nil then
        local raw_g = (w.car_gear ~= nil) and w.car_gear or w.gear
        local v = to_warp_int(raw_g, 0)
        if not write_sym_u8("cb_warp_gear", v) then
            write_sym_u8("cb_warp_car_gear", v)
        end
    end
    if w.time_counter ~= nil or w.time ~= nil then
        local v = to_warp_int(w.time_counter ~= nil and w.time_counter or w.time, 0)
        if not write_sym_u16("cb_warp_time", v) then
            write_sym_u16("cb_warp_time_counter", v)
        end
    end
    if w.route_bits ~= nil or w.route ~= nil then
        local v = to_warp_int(w.route_bits ~= nil and w.route_bits or w.route, 0)
        if not write_sym_u16("cb_warp_route", v) then
            write_sym_u16("cb_warp_route_bits", v)
        end
    end
    if w.track ~= nil or w.selected_track ~= nil then
        write_sym_u16("cb_warp_track", to_warp_int(w.track ~= nil and w.track or w.selected_track, 1))
    end
    -- Generic fallback: poke any cb_warp_<key> present in SYMS
    for k, v in pairs(w) do
        if k ~= "enabled" and k ~= "magic" and (type(v) == "number" or type(v) == "boolean") then
            local sym = "cb_warp_" .. tostring(k)
            if SYMS[sym] then
                write_sym_u16(sym, to_warp_int(v, 0))
            end
        end
    end

    -- Write magic last so warp struct is fully populated when ROM observes it
    write_sym_u16("cb_warp_magic", magic)
    print(string.format("[mesen_diff] warp injected (cb_warp_magic=$%04X)", magic & 0xFFFF))
end

if warp_enabled then
    emu.addEventCallback(apply_warp, emu.eventType.reset)
    if SYMS["Main"] then
        -- libSFX Runtime.s clears WRAM before jumping to Main; re-poke right at Main entry
        emu.addMemoryCallback(apply_warp, emu.callbackType.exec,
            SYMS["Main"], SYMS["Main"], emu.cpuType.snes, emu.memType.snesMemory)
    end
end

-- ==============================================================================
-- 6. GSU Execution Time Profiler, BG1 Submit Counter & OBSEL Tracker
-- ==============================================================================
local frame = 0
local gsu_active = false
local gsu_start_mc = 0
local last_frame_gsu_mc = 0
local bg1_submits = 0
local obsel_size_mode = 0 -- default Mode 0: 8x8 / 16x16 (matches cb_ppu_init.s)

local function get_mc()
    local st = emu.getState()
    return st["snes.masterClock"] or st["masterClock"] or 0
end

local function close_gsu_sample()
    if not gsu_active then return end
    local dt = get_mc() - gsu_start_mc
    if dt >= 0 and dt < 2000000 then
        last_frame_gsu_mc = dt
    end
    gsu_active = false
end

if SYMS["cb_launch_gsu_frame"] then
    emu.addMemoryCallback(function()
        local fc_now = read_u16("cb_frame_counter") or 0
        if fc_now == 0 or fc_now > frame + 2 then return end
        gsu_start_mc = get_mc()
        gsu_active = true
    end, emu.callbackType.exec,
        SYMS["cb_launch_gsu_frame"], SYMS["cb_launch_gsu_frame"],
        emu.cpuType.snes, emu.memType.snesMemory)
end

-- Exact hardware end-of-GSU hook: cb_launch_gsu_frame clears GSU_SCMR ($303A) = $00
-- immediately when GSU_SFR & $20 == 0 (works for both boot and 60 Hz frames).
for _, scmr_addr in ipairs({ 0x00303A, 0x80303A }) do
    emu.addMemoryCallback(function(_, val)
        if gsu_active and (val & 0xFF) == 0 then
            close_gsu_sample()
        end
    end, emu.callbackType.write, scmr_addr, scmr_addr, emu.cpuType.snes, emu.memType.snesMemory)
end

for _, end_sym in ipairs({ "cb_latch_ferrari_oam", "cb_hdma_mirror_sram_to_wram", "cb_ppu_submit_bg1_frame" }) do
    local addr = SYMS[end_sym]
    if addr then
        emu.addMemoryCallback(function()
            close_gsu_sample()
        end, emu.callbackType.exec, addr, addr, emu.cpuType.snes, emu.memType.snesMemory)
    end
end

if SYMS["cb_ppu_submit_bg1_frame"] then
    local addr = SYMS["cb_ppu_submit_bg1_frame"]
    emu.addMemoryCallback(function()
        bg1_submits = bg1_submits + 1
    end, emu.callbackType.exec, addr, addr, emu.cpuType.snes, emu.memType.snesMemory)
end

-- Track OBSEL ($2101) writes so OAM sliver sizing stays accurate if OBSEL changes
for _, obsel_addr in ipairs({ 0x002101, 0x802101 }) do
    emu.addMemoryCallback(function(_, val)
        obsel_size_mode = (val >> 5) & 0x07
    end, emu.callbackType.write, obsel_addr, obsel_addr, emu.cpuType.snes, emu.memType.snesMemory)
end

-- ==============================================================================
-- 7. Hardware-Accurate 224-Scanline SNES OAM 8x8 Sliver Counter & Bottom Blank Audit
-- ==============================================================================
local OBSEL_SIZES = {
    [0] = { { 8,  8 }, { 16, 16 } },
    [1] = { { 8,  8 }, { 32, 32 } },
    [2] = { { 8,  8 }, { 64, 64 } },
    [3] = { { 16, 16 }, { 32, 32 } },
    [4] = { { 16, 16 }, { 64, 64 } },
    [5] = { { 32, 32 }, { 64, 64 } },
    [6] = { { 16, 32 }, { 32, 64 } },
    [7] = { { 16, 32 }, { 32, 32 } },
}

local function compute_max_oam_slivers()
    local mode_tbl = OBSEL_SIZES[obsel_size_mode] or OBSEL_SIZES[0]
    local line_slivers = {}
    for sl = 0, 223 do
        line_slivers[sl] = 0
    end

    -- Read 32-byte high table once
    local hi_tbl = {}
    for b = 0, 31 do
        hi_tbl[b] = emu.read(0x200 + b, emu.memType.snesSpriteRam, false)
    end

    for i = 0, 127 do
        local base = i * 4
        local x_lo = emu.read(base + 0, emu.memType.snesSpriteRam, false)
        local y    = emu.read(base + 1, emu.memType.snesSpriteRam, false)
        local hi   = hi_tbl[i >> 2]
        local sh   = (i & 3) * 2
        local x_msb = (hi >> sh) & 1
        local sz    = (hi >> (sh + 1)) & 1

        local dims = mode_tbl[sz + 1]
        local w, h = dims[1], dims[2]

        local x = x_lo | (x_msb << 8)
        if x >= 256 then x = x - 512 end

        -- Count visible 8x8 tile slivers horizontally on screen [0..255]
        local vis_tiles = 0
        if x == -256 then
            -- SNES PPU quirk: x == -256 passes range check and fetches full sprite width
            vis_tiles = w >> 3
        elseif (x + w) > 0 and x < 256 then
            local cols = w >> 3
            for tx = 0, cols - 1 do
                local tile_x = x + (tx * 8)
                if (tile_x + 8) > 0 and tile_x < 256 then
                    vis_tiles = vis_tiles + 1
                end
            end
        end

        if vis_tiles > 0 then
            for dy = 0, h - 1 do
                local sl = (y + dy) & 0xFF
                if sl < 224 then
                    line_slivers[sl] = line_slivers[sl] + vis_tiles
                end
            end
        end
    end

    local max_slivers = 0
    for sl = 0, 223 do
        if line_slivers[sl] > max_slivers then
            max_slivers = line_slivers[sl]
        end
    end
    return max_slivers
end

local function count_bot_blank_nonblack()
    local buf = emu.getScreenBuffer()
    local sz = emu.getScreenSize()
    if not buf or not sz or sz.width <= 0 or sz.height <= 0 then
        return 0
    end
    local w, h = sz.width, sz.height
    local y_off = (h == 239) and 7 or 0
    local bot_non_black = 0
    for y = y_off + 208, h - 1 do
        local row = y * w
        for x = 0, w - 1 do
            local px = buf[row + x + 1] or 0
            if (px & 0x00FFFFFF) ~= 0 then
                bot_non_black = bot_non_black + 1
            end
        end
    end
    return bot_non_black
end

-- ==============================================================================
-- 8. Output File Setup & Frame Loop
-- ==============================================================================
local out_fh = nil
if OUT_JSONL ~= "" then
    out_fh = io.open(OUT_JSONL, "w")
    if not out_fh then
        print("[mesen_diff] ERROR: could not open CB_OUT_JSONL for write: " .. OUT_JSONL)
        emu.stop(1)
        return
    end
end

local worst_oam_slivers = 0
local worst_bot_blank = 0
local worst_gsu_ms = 0.0
local pngs_saved = 0

current_inputs = compute_inputs_for_frame(1)

emu.addEventCallback(function()
    emu.setInput(current_inputs)
end, emu.eventType.inputPolled)

emu.addEventCallback(function()
    frame = frame + 1

    local game_state   = read_u16("cb_game_state") or 0
    local stage_id     = read_u16("cb_eng_stage") or 0
    local road_seg     = read_u16("cb_eng_road_seg") or 0
    local road_pos_lo  = read_u16("cb_eng_road_pos_lo") or 0
    local road_pos
    if SYMS["cb_eng_road_pos_hi"] then
        road_pos = ((read_u16("cb_eng_road_pos_hi") or 0) * 65536) + road_pos_lo
    elseif SYMS["cb_oroad_pos_hi"] and SYMS["cb_oroad_pos_lo"] then
        road_pos = ((read_u16("cb_oroad_pos_hi") or 0) * 65536) + (read_u16("cb_oroad_pos_lo") or 0)
    else
        road_pos = road_seg
    end

    local road_ctrl    = read_u16("cb_eng_road_ctrl") or 0
    local road_width   = read_u16("cb_eng_road_width") or 0
    local horizon_y    = read_u16("cb_eng_horizon_y") or 0
    local car_x        = to_s16(read_u16("cb_car_x") or 0)
    local car_speed    = read_u16("cb_ferrari_speed") or 0
    local car_gear     = read_u8("cb_ferrari_gear") or 0
    local score_lo     = read_u16("cb_eng_score_lo") or 0
    local score_hi     = read_u16("cb_eng_score_hi") or 0
    local score        = (score_hi * 65536) + score_lo
    local time_counter = read_u16("cb_eng_timer_sec") or 0
    local spr_cnt      = read_u16("cb_eng_spr_count") or 0

    -- Active CB_OUT dirty_cnt from Bank $70 GSURAM (safe regardless of SCMR)
    local front_buf = (read_u8("cb_front_buf") or 0) & 1
    local out_off   = (front_buf == 1) and 0x1100 or 0x0600
    local dirty_cnt = emu.readWord(out_off + 0x0AE6, emu.memType.gsuWorkRam, false) or 0

    local splits    = read_u16("cb_dma_split_count") or 0
    local vb        = read_u16("cb_virq_blank_count") or 0
    local vd        = read_u16("cb_virq_disp_count") or 0
    local fc        = read_u16("cb_frame_counter") or 0
    local rd_split_state
    if SYMS["cb_rd_split_state"] then
        rd_split_state = read_u16("cb_rd_split_state") or 0
    else
        rd_split_state = (road_ctrl >= 5) and 1 or 0
    end
    local road0_h
    if SYMS["cb_road0_h"] then
        road0_h = to_s16(read_u16("cb_road0_h") or 0)
    else
        road0_h = to_s16(read_u16("cb_eng_cur_curve") or 0)
    end

    local bot_blank       = count_bot_blank_nonblack()
    local max_oam_slivers = compute_max_oam_slivers()
    local gsu_ms          = (last_frame_gsu_mc * 1000.0) / MASTER_CLK_HZ
    last_frame_gsu_mc     = 0

    if max_oam_slivers > worst_oam_slivers then worst_oam_slivers = max_oam_slivers end
    if bot_blank > worst_bot_blank then worst_bot_blank = bot_blank end
    if gsu_ms > worst_gsu_ms then worst_gsu_ms = gsu_ms end

    local line = string.format(
        '{"frame":%d,"game_state":%d,"stage_id":%d,"road_pos":%d,"road_seg":%d,"road_ctrl":%d,"rd_split_state":%d,"road_width":%d,"horizon_y":%d,"road0_h":%d,"car_x":%d,"car_speed":%d,"car_gear":%d,"score":%d,"time_counter":%d,"spr_cnt":%d,"dirty_cnt":%d,"splits":%d,"vb":%d,"vd":%d,"fc":%d,"bot_blank":%d,"max_oam_slivers":%d,"gsu_ms":%.3f,"bg1_submits":%d}',
        frame, game_state, stage_id, road_pos, road_seg, road_ctrl, rd_split_state,
        road_width, horizon_y, road0_h, car_x, car_speed, car_gear, score,
        time_counter, spr_cnt, dirty_cnt, splits, vb, vd, fc,
        bot_blank, max_oam_slivers, gsu_ms, bg1_submits
    )

    if out_fh then
        out_fh:write(line, "\n")
    end

    if PNG_DIR ~= "" and PNG_FRAME_SET[frame] then
        local png = emu.takeScreenshot()
        if png then
            local path = string.format("%s/frame_%04d.png", PNG_DIR:gsub("/+$", ""), frame)
            local pf = io.open(path, "wb")
            if pf then
                pf:write(png)
                pf:close()
                pngs_saved = pngs_saved + 1
            else
                print("[mesen_diff] WARN: failed to write PNG: " .. path)
            end
        end
    end

    -- Prepare inputs for next frame (aligned to post-boot active frame index fc
    -- so scenario ranges starting at frame 0 are not consumed during forced-blank boot)
    if fc > 0 and fc <= frame + 2 then
        current_inputs = compute_inputs_for_frame(fc)
    else
        current_inputs = {}
    end

    if frame >= MAX_FRAMES then
        if out_fh then
            out_fh:flush()
            out_fh:close()
            out_fh = nil
        end
        print(string.format(
            "[mesen_diff] DONE frames=%d fc=%d vb=%d vd=%d splits=%d max_oam_slivers=%d max_bot_blank=%d max_gsu_ms=%.2f bg1_submits=%d pngs=%d",
            frame, fc, vb, vd, splits, worst_oam_slivers, worst_bot_blank, worst_gsu_ms, bg1_submits, pngs_saved
        ))
        emu.stop(0)
    end
end, emu.eventType.endFrame)
