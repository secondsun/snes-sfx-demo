-- ==============================================================================
-- mesen_telemetry.lua — Standardized Headless Telemetry & Edge Audit for CannonBall
--
-- Auto-resolves all symbol addresses from CannonBall.cpu.sym (zero stale offsets!).
--
-- Environment variables (all optional):
--   CB_SYM_FILE    Path to CannonBall.cpu.sym (default: ./CannonBall.cpu.sym)
--   CB_FRAMES      Total frames to run before summary & exit (default: 340)
--   CB_PNG_FRAME   Frame index at which to check edges & save PNG (default: 60)
--   CB_PNG_OUT     If set, write raw PNG screenshot at CB_PNG_FRAME to this path
--   CB_EXPECT_MSU  "1" (default) requires cb_msu_detected==1; "0" tests MSU-1 halt
--
-- Example:
--   CB_SYM_FILE=CannonBall.cpu.sym CB_FRAMES=340 CB_PNG_FRAME=60 \
--     CB_PNG_OUT=/tmp/cb_f60.png Mesen --testrunner --timeout=15 \
--     tools/mesen_telemetry.lua CannonBall.sfc
-- ==============================================================================

local SYM_FILE       = os.getenv("CB_SYM_FILE") or "CannonBall.cpu.sym"
local MAX_FRAMES     = tonumber(os.getenv("CB_FRAMES") or "340") or 340
local PNG_FRAME      = tonumber(os.getenv("CB_PNG_FRAME") or "60") or 60
local PNG_OUT        = os.getenv("CB_PNG_OUT")
local EXPECT_MSU     = tonumber(os.getenv("CB_EXPECT_MSU") or "1") or 1
local PROFILE_STAGES = (tonumber(os.getenv("CB_PROFILE_STAGES") or "0") or 0) ~= 0
local ASSERT_BUDGET  = (tonumber(os.getenv("CB_ASSERT_BUDGET") or "0") or 0) ~= 0
if ASSERT_BUDGET then PROFILE_STAGES = true end

local function load_symbols(path)
    local syms = {}
    local f = io.open(path, "r")
    if not f then
        print("[telemetry] WARN: could not open symbol file: " .. tostring(path))
        return syms
    end
    for line in f:lines() do
        local addr_hex, name = line:match("^%s*al%s+([0-9A-Fa-f]+)%s+%.?([A-Za-z0-9_@]+)")
        if addr_hex and name then
            syms[name] = tonumber(addr_hex, 16)
        end
    end
    f:close()
    return syms
end

local SYMS = load_symbols(SYM_FILE)

local function read_u8(name)
    local a = SYMS[name]
    if not a then return nil end
    return emu.read(a, emu.memType.snesMemory)
end

local function read_u16(name)
    local a = SYMS[name]
    if not a then return nil end
    return emu.readWord(a, emu.memType.snesMemory)
end

local function set_to_sorted_str(t)
    local keys = {}
    for k in pairs(t) do table.insert(keys, k) end
    table.sort(keys)
    local out = {}
    for _, k in ipairs(keys) do table.insert(out, tostring(k)) end
    return "[" .. table.concat(out, ",") .. "]"
end

local frame = 0
local late_frames = 0
local max_post_wrap_v = 0
local seen_poses = {}
local seen_fbufs = {}
local seen_bg1bufs = {}
local edge_report = nil

-- Optional per-stage 60 Hz timing profiler (CB_PROFILE_STAGES=1)
local MASTER_CLK_HZ = 21477272.0
local stage_order = { "eng", "gsu", "oam", "mirror" }
local stage_syms = {
    eng    = "cb_engine_step_60hz",
    gsu    = "cb_launch_gsu_frame",
    oam    = "cb_latch_ferrari_oam",
    mirror = "cb_hdma_mirror_sram_to_wram",
}
local st_stats = {}
for _, k in ipairs(stage_order) do
    st_stats[k] = { count = 0, sum_mc = 0, max_mc = 0 }
end
local frame_main_sum_mc = 0
local frame_main_max_mc = 0
local frame_main_count  = 0
local cur_frame_mc      = 0
local active_stage      = nil
local active_start_mc   = 0
local active_ret_pc     = nil
local main_ticks_after_warmup = 0
local fc_at_warmup = nil

local function get_mc()
    local st = emu.getState()
    return st["snes.masterClock"] or st["masterClock"] or 0
end

local function close_active_stage(now_mc)
    if not active_stage then return end
    local dt = now_mc - active_start_mc
    if dt >= 0 and dt < 1000000 then
        local rec = st_stats[active_stage]
        rec.count  = rec.count + 1
        rec.sum_mc = rec.sum_mc + dt
        if dt > rec.max_mc then rec.max_mc = dt end
        cur_frame_mc = cur_frame_mc + dt
    end
    active_stage = nil
    active_ret_pc = nil
end

if PROFILE_STAGES then
    for _, key in ipairs(stage_order) do
        local addr = SYMS[stage_syms[key]]
        if addr then
            emu.addMemoryCallback(function()
                if frame <= 20 then return end
                local now_mc = get_mc()
                close_active_stage(now_mc)
                active_stage = key
                active_start_mc = now_mc
            end, emu.callbackType.exec, addr, addr, emu.cpuType.snes, emu.memType.snesMemory)
        end
    end
    local submit_addr = SYMS["cb_ppu_submit_bg1_frame"]
    if submit_addr then
        emu.addMemoryCallback(function()
            if frame <= 20 then return end
            close_active_stage(get_mc())
            if cur_frame_mc > 0 then
                frame_main_count  = frame_main_count + 1
                frame_main_sum_mc = frame_main_sum_mc + cur_frame_mc
                if cur_frame_mc > frame_main_max_mc then frame_main_max_mc = cur_frame_mc end
                cur_frame_mc = 0
            end
            main_ticks_after_warmup = main_ticks_after_warmup + 1
        end, emu.callbackType.exec, submit_addr, submit_addr, emu.cpuType.snes, emu.memType.snesMemory)
    end
end

local function audit_screen_edges()
    local buf = emu.getScreenBuffer()
    local sz = emu.getScreenSize()
    if not buf or not sz or sz.width <= 0 or sz.height <= 0 then
        return { error = "no screen buffer" }
    end
    local w, h = sz.width, sz.height
    -- Mesen's raw screen buffer may be 256x239 (7 top overscan lines before V=1) or 256x224
    local y_off = (h == 239) and 7 or 0
    local top_non_black = 0
    local bot_non_black = 0
    local win2_red_leak = 0
    local line16_non_black = 0
    local line207_non_black = 0

    for y = y_off, math.min(y_off + 15, h - 1) do
        local row = y * w
        for x = 0, w - 1 do
            local px = buf[row + x + 1] or 0
            if (px & 0x00FFFFFF) ~= 0 then top_non_black = top_non_black + 1 end
        end
    end
    for y = y_off + 208, h - 1 do
        local row = y * w
        for x = 0, w - 1 do
            local px = buf[row + x + 1] or 0
            if (px & 0x00FFFFFF) ~= 0 then bot_non_black = bot_non_black + 1 end
        end
    end
    if h > y_off + 16 then
        local row16 = (y_off + 16) * w
        for x = 0, w - 1 do
            if ((buf[row16 + x + 1] or 0) & 0x00FFFFFF) ~= 0 then
                line16_non_black = line16_non_black + 1
            end
        end
    end
    if h > y_off + 207 then
        local row207 = (y_off + 207) * w
        for x = 0, w - 1 do
            if ((buf[row207 + x + 1] or 0) & 0x00FFFFFF) ~= 0 then
                line207_non_black = line207_non_black + 1
            end
        end
    end
    if w >= 256 then
        for y = y_off + 16, math.min(y_off + 207, h - 1) do
            local row = y * w
            for x = 254, 255 do
                local px = buf[row + x + 1] or 0
                local r = (px >> 16) & 0xFF
                local g = (px >> 8) & 0xFF
                local b = px & 0xFF
                if r > 200 and g < 40 and b < 40 then
                    win2_red_leak = win2_red_leak + 1
                end
            end
        end
    end
    return {
        w = w, h = h,
        top_blank = top_non_black,
        bot_blank = bot_non_black,
        line16 = line16_non_black,
        line207 = line207_non_black,
        win2_red_leak = win2_red_leak,
    }
end

emu.addEventCallback(function()
    frame = frame + 1

    local fc_now = read_u16("cb_frame_counter") or 0
    if frame == 20 then fc_at_warmup = fc_now end
    local msu_now = read_u8("cb_msu_detected") or 0
    if frame > 20 and msu_now == 1 and fc_now > 0 and fc_now <= frame then
        local dma_end = read_u16("cb_dma_end_scanline")
        if dma_end and dma_end > 0 and dma_end < 200 then
            if dma_end > max_post_wrap_v then max_post_wrap_v = dma_end end
            if dma_end >= 16 then late_frames = late_frames + 1 end
        end

        local pose = read_u8("cb_ferrari_vram_pose")
        if pose then seen_poses[pose] = true end
        local fbuf = read_u8("cb_front_buf")
        if fbuf then seen_fbufs[fbuf] = true end
        local bg1b = read_u8("cb_bg1_front_buf")
        if bg1b then seen_bg1bufs[bg1b] = true end
    end

    if frame == PNG_FRAME then
        edge_report = audit_screen_edges()
        if PNG_OUT and PNG_OUT ~= "" then
            local png = emu.takeScreenshot()
            if png then
                local out = io.open(PNG_OUT, "wb")
                if out then
                    out:write(png)
                    out:close()
                    print("[telemetry] saved PNG: " .. PNG_OUT)
                end
            end
        end
    end

    if frame >= MAX_FRAMES then
        local msu      = read_u8("cb_msu_detected") or -1
        local track    = read_u8("cb_msu_cur_track") or -1
        local msu_stat = read_u8("cb_msu_status_snap") or -1
        local lmult    = read_u16("cb_lmult_result") or 0
        local tick     = read_u16("SFX_tick") or -1
        local fc       = read_u16("cb_frame_counter") or -1
        local vb       = read_u16("cb_virq_blank_count") or -1
        local vd       = read_u16("cb_virq_disp_count") or -1
        local splits   = read_u16("cb_dma_split_count") or -1
        local last_c   = read_u8("cb_dma_last_cols") or -1

        print(string.format(
            "[telemetry] frames=%d msu=%d track=%d msu_stat=$%02X lmult=$%04X tick=%d fc=%d vb=%d vd=%d last_cols=%d splits=%d late=%d max_end_post_wrap=%d poses=%s fbufs=%s bg1bufs=%s",
            frame, msu, track, msu_stat, lmult, tick, fc, vb, vd, last_c, splits, late_frames, max_post_wrap_v,
            set_to_sorted_str(seen_poses), set_to_sorted_str(seen_fbufs), set_to_sorted_str(seen_bg1bufs)
        ))
        if edge_report and not edge_report.error then
            print(string.format(
                "[telemetry] edges@f%d (%dx%d): top_blank=%d bot_blank=%d line16=%d line207=%d win2_red_leak=%d",
                PNG_FRAME, edge_report.w, edge_report.h,
                edge_report.top_blank, edge_report.bot_blank,
                edge_report.line16, edge_report.line207, edge_report.win2_red_leak
            ))
        end

        local ok = true
        if PROFILE_STAGES then
            local measured_frames = math.max(1, frame - 20)
            local lockstep_fps = ((fc - (fc_at_warmup or 0)) / measured_frames) * 60.0
            local bg1_fps = (main_ticks_after_warmup / measured_frames) * 60.0
            local function avg_ms(k)
                local r = st_stats[k]
                if r.count == 0 then return 0.0 end
                return (r.sum_mc / r.count) * 1000.0 / MASTER_CLK_HZ
            end
            local function max_ms(k)
                return st_stats[k].max_mc * 1000.0 / MASTER_CLK_HZ
            end
            local main_avg = (frame_main_count > 0) and ((frame_main_sum_mc / frame_main_count) * 1000.0 / MASTER_CLK_HZ) or 0.0
            local main_max = frame_main_max_mc * 1000.0 / MASTER_CLK_HZ
            print(string.format(
                "[telemetry] stages: main=%.2fms(max=%.2fms) eng=%.2fms gsu=%.2fms(max=%.2fms) oam=%.2fms mirror=%.2fms lockstep_fps=%.1f bg1_fps=%.1f",
                main_avg, main_max, avg_ms("eng"), avg_ms("gsu"), max_ms("gsu"), avg_ms("oam"), avg_ms("mirror"), lockstep_fps, bg1_fps
            ))
            if ASSERT_BUDGET then
                if late_frames > 0 then
                    print(string.format("[telemetry] BUDGET FAIL: late_frames=%d (>0)", late_frames))
                    ok = false
                end
                if main_max >= 16.64 then
                    print(string.format("[telemetry] BUDGET FAIL: main_max=%.2fms (>=16.64ms)", main_max))
                    ok = false
                end
                if max_ms("gsu") >= 12.0 then
                    print(string.format("[telemetry] BUDGET FAIL: gsu_max=%.2fms (>=12.0ms)", max_ms("gsu")))
                    ok = false
                end
                if lockstep_fps < 59.5 then
                    print(string.format("[telemetry] BUDGET FAIL: lockstep_fps=%.1f (<59.5)", lockstep_fps))
                    ok = false
                end
            end
        end

        if EXPECT_MSU == 1 then
            if msu ~= 1 then ok = false end
            if late_frames > 0 then ok = false end
            if edge_report and not edge_report.error then
                if edge_report.top_blank > 0 or edge_report.bot_blank > 0 or edge_report.win2_red_leak > 0 then
                    ok = false
                end
            end
        else
            if msu ~= 0 then ok = false end
        end

        print(ok and "[telemetry] PASS" or "[telemetry] FAIL")
        emu.stop(ok and 0 or 1)
    end
end, emu.eventType.endFrame)
