-- test.lua — Clean-Room Mesen CE Golden Vector & HDMA Suite for cb_road_render_frame
io.stdout:setvbuf("no")

test_setup = 0x02A2
test_stop  = 0x02D4
test_synth_canonical_spline = 0x8000
test_synth_outscale_spline  = 0x8640

-- Frozen include/cb_abi.i & cb_road_proj.i Bank $70 SRAM offsets
local CB_SRAM_DESC_OFF        = 0x0200
local CB_SRAM_OUT0_OFF        = 0x0600
local CB_SRAM_OUT1_OFF        = 0x1100
local CB_SRAM_CLIP_Y_OFF      = 0x1C00
local CB_ROAD_SCREEN_CX_OFF   = 0xC000
local CB_ROAD_SCAN_ROWS_OFF   = 0xC180
local CB_SCR_ROAD_X           = 0xC800
local CB_SCR_ROAD0_H          = 0xCC00
local CB_SCR_ROAD1_H          = 0xD000

local CB_OUT_CH1_OFF          = 0x0000
local CB_OUT_CH2_OFF          = 0x0310
local CB_OUT_CH3_OFF          = 0x0620
local CB_OUT_CH4_OFF          = 0x0930
local CB_OUT_HORIZON_Y_OFF    = 0x0AEA

local SAMPLE_INDICES = { 0, 16, 32, 64, 128, 192, 256, 320, 384, 447, 511 }

local CASES = {
    {
        name = "Canon-1: Straight 6-Lane Merge + CH4 WH0/WH1 (synth_canonical)",
        sp_kind = "canonical",
        sp_len = 400,
        seg_idx = 4,
        rc_mode = 3,
        rw_val = 212,
        cx_val = 0,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 12816, 12816, 12816, 12816, 12816, 12816, 4, 0, 0, 0, 12816 },
        exp_r0 = { -160, -160, -160, -160, -160, -160, 96, 121, 145, 169, -160 },
        exp_r1 = { -160, -160, -160, -160, -160, -160, -97, -122, -146, -170, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 0, wh1 = 255 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 128, wh1 = 255 }, { sy = 175, row = 252, wh0 = 128, wh1 = 255 } },
    },
    {
        name = "Canon-2: Gentle Right Curve 3-Lane (synth_canonical)",
        sp_kind = "canonical",
        sp_len = 400,
        seg_idx = 72,
        rc_mode = 1,
        rw_val = 0,
        cx_val = 48,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 12816, 12816, 12816, 12816, 12816, 12816, 12816, 1005, 210, -3, 12816 },
        exp_r0 = { -160, -160, -160, -160, -160, -160, -160, 15, 29, 39, -160 },
        exp_r1 = { -160, -160, -160, -160, -160, -160, -160, 15, 29, 39, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 0, wh1 = 255 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 255, wh1 = 0 } },
    },
    {
        name = "Canon-3: Left Curve Off-Center (synth_canonical)",
        sp_kind = "canonical",
        sp_len = 400,
        seg_idx = 175,
        rc_mode = 1,
        rw_val = 0,
        cx_val = -72,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 12816, 12816, 12816, 12816, 12816, 12816, 12816, -767, -177, 0, 12816 },
        exp_r0 = { -160, -160, -160, -160, -160, -160, -160, -32, -47, -58, -160 },
        exp_r1 = { -160, -160, -160, -160, -160, -160, -160, -32, -47, -58, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 0, wh1 = 255 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 255, wh1 = 0 } },
    },
    {
        name = "Canon-4: Split Fork Inverted Road 1 (synth_canonical)",
        sp_kind = "canonical",
        sp_len = 400,
        seg_idx = 96,
        rc_mode = 5,
        rw_val = 288,
        cx_val = -32,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 12816, 12816, 12816, 12816, 12816, 12816, 12816, 1015, 211, 0, 12816 },
        exp_r0 = { -160, -160, -160, -160, -160, -160, -160, 134, 172, 204, -160 },
        exp_r1 = { 160, 160, 160, 160, 160, 160, 160, -171, -217, -256, 160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 0, wh1 = 255 }, { sy = 136, row = 113, wh0 = 128, wh1 = 255 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 242, wh1 = 255 } },
    },
    {
        name = "Canon-5: Hill Crest + clip_y[192] (synth_canonical)",
        sp_kind = "canonical",
        sp_len = 400,
        seg_idx = 20,
        rc_mode = 3,
        rw_val = 128,
        cx_val = 16,
        hb_val = 608,
        hd_vals = { 48, 32, -64, -80, -32, 0 },
        hs_val = 384,
        bb_idx = 0,
        exp_horizon = 100,
        exp_rx = { 12816, 12816, 12816, 12816, 12816, 12816, 261, 0, 0, 0, 12816 },
        exp_r0 = { -160, -160, -160, -160, -160, -160, 62, 82, 98, 114, -160 },
        exp_r1 = { -160, -160, -160, -160, -160, -160, -55, -64, -77, -90, -160 },
        exp_cy8 = { 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 100, row = 0, wh0 = 0, wh1 = 255 }, { sy = 132, row = 105, wh0 = 255, wh1 = 0 }, { sy = 164, row = 212, wh0 = 118, wh1 = 255 }, { sy = 175, row = 252, wh0 = 115, wh1 = 255 } },
    },
    {
        name = "OutScale-6: Exact oroad_vectors.json Sc1 6-Lane Merge (0..447)",
        sp_kind = "outscale",
        sp_len = 150,
        seg_idx = 0,
        rc_mode = 3,
        rw_val = 212,
        cx_val = 0,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 12816 },
        exp_r0 = { 0, 6, 12, 24, 48, 72, 96, 121, 145, 169, -160 },
        exp_r1 = { 0, -7, -13, -25, -49, -73, -97, -122, -146, -170, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 128, wh1 = 255 }, { sy = 136, row = 113, wh0 = 128, wh1 = 255 }, { sy = 168, row = 227, wh0 = 128, wh1 = 255 }, { sy = 175, row = 252, wh0 = 128, wh1 = 255 } },
    },
    {
        name = "OutScale-7: Exact oroad_vectors.json Sc2 3-Lane Offset (0..447)",
        sp_kind = "outscale",
        sp_len = 150,
        seg_idx = 0,
        rc_mode = 1,
        rw_val = 0,
        cx_val = 48,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 12816 },
        exp_r0 = { 0, 1, 2, 5, 10, 16, 21, 27, 32, 38, -160 },
        exp_r1 = { 0, 1, 2, 5, 10, 16, 21, 27, 32, 38, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 255, wh1 = 0 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 255, wh1 = 0 } },
    },
    {
        name = "OutScale-8: Exact oroad_vectors.json Sc4 Inverted Fork (0..447)",
        sp_kind = "outscale",
        sp_len = 150,
        seg_idx = 0,
        rc_mode = 5,
        rw_val = 288,
        cx_val = -32,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 0,
        exp_horizon = 104,
        exp_rx = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 12816 },
        exp_r0 = { 0, 7, 14, 29, 58, 87, 117, 146, 175, 204, -160 },
        exp_r1 = { 0, -10, -19, -37, -74, -110, -147, -183, -220, -256, 160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 128, wh1 = 255 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 242, wh1 = 255 } },
    },
    {
        name = "OutScale-9: Exact oroad_vectors.json Sc5 Hill Crest + CH4",
        sp_kind = "outscale",
        sp_len = 150,
        seg_idx = 0,
        rc_mode = 3,
        rw_val = 128,
        cx_val = 16,
        hb_val = 608,
        hd_vals = { 48, 32, -64, -80, -32, 0 },
        hs_val = 384,
        bb_idx = 0,
        exp_horizon = 100,
        exp_rx = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 12816 },
        exp_r0 = { 0, 4, 8, 16, 32, 49, 65, 82, 98, 114, -160 },
        exp_r1 = { 0, -4, -7, -13, -26, -39, -52, -64, -77, -90, -160 },
        exp_cy8 = { 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 101, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 100, row = 0, wh0 = 128, wh1 = 255 }, { sy = 132, row = 105, wh0 = 123, wh1 = 255 }, { sy = 164, row = 212, wh0 = 118, wh1 = 255 }, { sy = 175, row = 252, wh0 = 115, wh1 = 255 } },
    },
    {
        name = "OutScale-10: Full-Depth Left Curve + CB_OUT1 Double-Buffer + Spline Clamp",
        sp_kind = "outscale",
        sp_len = 130,
        seg_idx = 70,
        rc_mode = 1,
        rw_val = 0,
        cx_val = -72,
        hb_val = 576,
        hd_vals = { 0, 0, 0, 0, 0, 0 },
        hs_val = 256,
        bb_idx = 1,
        exp_horizon = 104,
        exp_rx = { -1823, -1375, -1079, -691, -298, -105, -5, 0, 0, 0, 12816 },
        exp_r0 = { 23, 15, 9, 0, -13, -23, -32, -42, -50, -58, -160 },
        exp_r1 = { 23, 15, 9, 0, -13, -23, -32, -42, -50, -58, -160 },
        exp_cy8 = { 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 106, 176, 176, 176, 176, 176, 176, 176, 176, 176 },
        exp_ch4 = { { sy = 104, row = 0, wh0 = 255, wh1 = 0 }, { sy = 136, row = 113, wh0 = 255, wh1 = 0 }, { sy = 168, row = 227, wh0 = 255, wh1 = 0 }, { sy = 175, row = 252, wh0 = 255, wh1 = 0 } },
    }
}

local index = 1
local fail_count = 0
local TOTAL_CASES = #CASES
local start_master_clock = nil
local finished = false
local total_clks = 0
local timed_runs = 0

local function get_master_clock()
    local ok, st = pcall(emu.getState)
    if ok and type(st) == "table" then
        return st["masterClock"] or st["snes.masterClock"] or st["cpu.cycleCount"]
    end
    return nil
end

local function write_s16_gsu(addr, val)
    if val < 0 then
        val = val + 65536
    end
    emu.write16(addr, val & 0xFFFF, emu.memType.gsuWorkRam)
end

local function read_s16_gsu(addr)
    local v = emu.read16(addr, emu.memType.gsuWorkRam, false)
    if v >= 32768 then
        return v - 65536
    end
    return v
end

local function read_u16_gsu(addr)
    return emu.read16(addr, emu.memType.gsuWorkRam, false)
end

local function read_u8_gsu(addr)
    return emu.read(addr, emu.memType.gsuWorkRam, false)
end

local function asr1(v)
    if v >= 0 then
        return math.floor(v / 2)
    else
        return -math.floor((-v + 1) / 2)
    end
end

local function mode3_line_off(y)
    if y < 88 then
        return 6 + y * 4
    else
        return 359 + (y - 88) * 4
    end
end

local function mode1_line_off(y)
    if y < 88 then
        return 4 + y * 2
    else
        return 181 + (y - 88) * 2
    end
end

local function setup_case(tc)
    -- Zero CannonballSceneDesc ($70:0200..$70:027F)
    for off = 0, 126, 2 do
        emu.write16(CB_SRAM_DESC_OFF + off, 0, emu.memType.gsuWorkRam)
    end

    -- Write sentinel in inactive CB_OUT buffer to verify double-buffer isolation
    local inactive_out = (tc.bb_idx == 0) and CB_SRAM_OUT1_OFF or CB_SRAM_OUT0_OFF
    emu.write16(inactive_out + 0, 0xBEEF, emu.memType.gsuWorkRam)
    emu.write16(inactive_out + CB_OUT_HORIZON_Y_OFF, 0xCAFE, emu.memType.gsuWorkRam)

    local sp_addr = (tc.sp_kind == "canonical") and test_synth_canonical_spline or test_synth_outscale_spline

    write_s16_gsu(CB_SRAM_DESC_OFF + 0x00, 0x0002)          -- CB_CMD_RENDER_FRAME
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x02, 0x0001)          -- CB_FLAG_DRAW_ROAD
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x04, index)           -- frame_id
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x06, tc.bb_idx)     -- back_buf (0 or 1)

    write_s16_gsu(CB_SRAM_DESC_OFF + 0x20, 0x0024)          -- road_pos_lo
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x24, 0x0004)          -- road_pos_fine
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x26, tc.rc_mode)    -- road_ctrl
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x28, tc.rw_val)   -- road_width
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x2A, tc.cx_val)        -- car_x
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x2C, 80)              -- horizon_y
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x2E, tc.hb_val) -- horizon_base
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x32, tc.seg_idx) -- road_data_off (spline seg)
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x34, 0x0155)          -- sky_hscroll
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x36, 0x0000)          -- sky_vscroll
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x38, 0x0085)          -- spline_bank ($85 -> &$7F -> $05)
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x3A, sp_addr)         -- spline_addr

    -- Distinct BGR555 colors for 5-band sky gradient & alternating ground verification
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x3C, 0x7C02)          -- sky_col_top
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x3E, 0x7E08)          -- sky_col_mid
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x40, 0x7F10)          -- sky_col_horizon
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x42, 0x42F8)          -- gnd_col_light
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x44, 0x3272)          -- gnd_col_dark

    for k = 1, 6 do
        write_s16_gsu(CB_SRAM_DESC_OFF + 0x46 + (k - 1) * 2, tc.hd_vals[k])
    end
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x52, tc.hs_val) -- height_start
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x54, 0x0100)          -- height_end
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x56, 0x7D04)          -- sky_col_upper_mid
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x58, 0x7E8C)          -- sky_col_lower_mid
    write_s16_gsu(CB_SRAM_DESC_OFF + 0x5A, tc.sp_len)   -- spline_len
end

local function verify_case(tc)
    local errs = {}
    local function check_eq(label, got, exp)
        if got ~= exp then
            if #errs < 8 then
                table.insert(errs, string.format("%s: got %d, exp %d", label, got, exp))
            end
        end
    end

    local out_base = (tc.bb_idx == 0) and CB_SRAM_OUT0_OFF or CB_SRAM_OUT1_OFF
    local inactive_out = (tc.bb_idx == 0) and CB_SRAM_OUT1_OFF or CB_SRAM_OUT0_OFF

    -- 1. Double-buffer isolation & horizon_snes_y
    check_eq("inactive_hdr_sentinel", read_u16_gsu(inactive_out + 0), 0xBEEF)
    check_eq("inactive_horz_sentinel", read_u16_gsu(inactive_out + CB_OUT_HORIZON_Y_OFF), 0xCAFE)
    local horz = read_u16_gsu(out_base + CB_OUT_HORIZON_Y_OFF)
    check_eq("horizon_snes_y", horz, tc.exp_horizon)

    -- 2. road_x, road0_h, road1_h golden samples
    for k, sidx in ipairs(SAMPLE_INDICES) do
        check_eq("road_x[" .. sidx .. "]", read_s16_gsu(CB_SCR_ROAD_X + sidx * 2), tc.exp_rx[k])
        check_eq("road0_h[" .. sidx .. "]", read_s16_gsu(CB_SCR_ROAD0_H + sidx * 2), tc.exp_r0[k])
        check_eq("road1_h[" .. sidx .. "]", read_s16_gsu(CB_SCR_ROAD1_H + sidx * 2), tc.exp_r1[k])
    end

    -- 3. clip_y[176] golden stride-8 samples & bounds [0..176]
    for k = 1, 22 do
        local y = (k - 1) * 8
        check_eq("clip_y[" .. y .. "]", read_u8_gsu(CB_SRAM_CLIP_Y_OFF + y), tc.exp_cy8[k])
    end
    for y = 0, 175 do
        local cy = read_u8_gsu(CB_SRAM_CLIP_Y_OFF + y)
        if cy > 176 and #errs < 8 then
            table.insert(errs, string.format("clip_y[%d]=%d out of range", y, cy))
        end
    end

    -- 4. cb_road_scan_rows[176] ($70:C180) & cb_road_screen_cx[176] ($70:C000)
    for y = 0, 175 do
        local sr = read_u8_gsu(CB_ROAD_SCAN_ROWS_OFF + y)
        if y < tc.exp_horizon then
            check_eq("scan_rows_sky[" .. y .. "]", sr, 0xFF)
        end
        local row_idx = (sr == 0xFF) and 0 or sr
        local y_bg2 = math.floor((row_idx * 7) / 8)
        local r0_cx = 128 - read_s16_gsu(CB_SCR_ROAD0_H + y_bg2 * 4)
        local r1_cx = 128 - read_s16_gsu(CB_SCR_ROAD1_H + y_bg2 * 4)
        local exp_cx = r0_cx
        if tc.rc_mode == 2 or tc.rc_mode == 8 then
            exp_cx = r1_cx
        end
        check_eq("screen_cx[" .. y .. "]", read_s16_gsu(CB_ROAD_SCREEN_CX_OFF + y * 2), exp_cx)
    end

    -- 5. Mode 3 (CH1, CH2, CH3) & Mode 1 (CH4) HDMA block headers & terminators
    for _, ch_off in ipairs({ CB_OUT_CH1_OFF, CB_OUT_CH2_OFF, CB_OUT_CH3_OFF }) do
        local base = out_base + ch_off
        check_eq("m3_hdr0@" .. ch_off, read_u8_gsu(base + 0), 24)
        check_eq("m3_hdr5@" .. ch_off, read_u8_gsu(base + 5), 0xD8)
        check_eq("m3_hdr358@" .. ch_off, read_u8_gsu(base + 358), 0xD8)
        check_eq("m3_end711@" .. ch_off, read_u8_gsu(base + 711), 0x00)
    end
    local ch4_base = out_base + CB_OUT_CH4_OFF
    check_eq("ch4_hdr0", read_u8_gsu(ch4_base + 0), 24)
    check_eq("ch4_hdr1", read_u8_gsu(ch4_base + 1), 0xFF)
    check_eq("ch4_hdr2", read_u8_gsu(ch4_base + 2), 0x00)
    check_eq("ch4_hdr3", read_u8_gsu(ch4_base + 3), 0xD8)
    check_eq("ch4_hdr180", read_u8_gsu(ch4_base + 180), 0xD8)
    check_eq("ch4_end357", read_u8_gsu(ch4_base + 357), 0x00)

    -- 6. CH4 golden WH0/WH1 merge window samples + skybox anti-streak mask check
    for y = 0, tc.exp_horizon - 1 do
        local off = ch4_base + mode1_line_off(y)
        local raw_sky_row = 64 - (tc.exp_horizon - y)
        if raw_sky_row < 0 then
            -- Above 64px skybox: Window 1 masks BG2 ($FF00: WH0=0, WH1=255)
            check_eq("ch4_sky_mask_wh0[" .. y .. "]", read_u8_gsu(off + 0), 0)
            check_eq("ch4_sky_mask_wh1[" .. y .. "]", read_u8_gsu(off + 1), 255)
        else
            -- Within 64px skybox: Window 1 disabled ($00FF: WH0=255, WH1=0)
            check_eq("ch4_sky_off_wh0[" .. y .. "]", read_u8_gsu(off + 0), 255)
            check_eq("ch4_sky_off_wh1[" .. y .. "]", read_u8_gsu(off + 1), 0)
        end
    end
    for _, s in ipairs(tc.exp_ch4) do
        local off = ch4_base + mode1_line_off(s.sy)
        check_eq("ch4_wh0[" .. s.sy .. "]", read_u8_gsu(off + 0), s.wh0)
        check_eq("ch4_wh1[" .. s.sy .. "]", read_u8_gsu(off + 1), s.wh1)
    end

    -- 7. Per-scanline CH1, CH2, CH3 register verification + bottom-8 anti-snap check
    local saw_gnd_lt = false
    local saw_gnd_dk = false
    local r1_on = (tc.rc_mode >= 2 and tc.rc_mode <= 8)
    local prev_r0_hofs = nil

    for y = 0, 175 do
        local m3 = mode3_line_off(y)
        local ch1_hofs = read_u16_gsu(out_base + CB_OUT_CH1_OFF + m3 + 0)
        local ch2_hofs = read_u16_gsu(out_base + CB_OUT_CH2_OFF + m3 + 0)
        local ch2_vofs = read_u16_gsu(out_base + CB_OUT_CH2_OFF + m3 + 2)
        local ch3_cgad = read_u16_gsu(out_base + CB_OUT_CH3_OFF + m3 + 0)
        local ch3_col  = read_u16_gsu(out_base + CB_OUT_CH3_OFF + m3 + 2)

        check_eq("ch3_cgadd[" .. y .. "]", ch3_cgad, 0)

        if y < tc.exp_horizon then
            check_eq("ch1_sky_hofs[" .. y .. "]", ch1_hofs, 0x0155)
            check_eq("ch2_sky_hofs[" .. y .. "]", ch2_hofs, 0)
            if y < 24 then
                check_eq("ch2_hud_vofs[" .. y .. "]", ch2_vofs, (65536 - 25) & 0x03FF)
            else
                check_eq("ch2_blank_vofs[" .. y .. "]", ch2_vofs, (223 - y) & 0x03FF)
            end
            local dist = tc.exp_horizon - y
            local exp_sky = 0x7C02
            if dist < 12 then exp_sky = 0x7F10
            elseif dist < 26 then exp_sky = 0x7E8C
            elseif dist < 42 then exp_sky = 0x7E08
            elseif dist < 58 then exp_sky = 0x7D04
            end
            check_eq("ch3_sky_col[" .. y .. "]", ch3_col, exp_sky)
        else
            local sr = read_u8_gsu(CB_ROAD_SCAN_ROWS_OFF + y)
            local row_idx = (sr == 0xFF) and 0 or sr
            local y_bg2 = math.floor((row_idx * 7) / 8)
            if y_bg2 * 2 > 446 and #errs < 8 then
                table.insert(errs, string.format("y_bg2*2=%d hit sentinel range at Y=%d", y_bg2 * 2, y))
            end
            local r0_val = read_s16_gsu(CB_SCR_ROAD0_H + y_bg2 * 4)
            local exp_r0_hofs = (128 + r0_val) & 0x03FF
            check_eq("ch1_r0_hofs[" .. y .. "]", ch1_hofs, exp_r0_hofs)

            -- Bottom scanlines Y=164..175 must stay smooth (never snap ~192 px into $3210 sentinel!)
            if y >= 164 and prev_r0_hofs ~= nil then
                local dh = math.abs(ch1_hofs - prev_r0_hofs)
                if dh > 512 then
                    dh = 1024 - dh
                end
                if dh > 8 and #errs < 8 then
                    table.insert(errs, string.format("bottom snap at Y=%d: dHOFS=%d (prev=%d, cur=%d)", y, dh, prev_r0_hofs, ch1_hofs))
                end
            end
            prev_r0_hofs = ch1_hofs

            if r1_on then
                local r1_val = read_s16_gsu(CB_SCR_ROAD1_H + y_bg2 * 4)
                local r1_cx = 128 - r1_val
                local half_w = 2 + math.floor((row_idx * 2 * 0x6364) / 65536)
                if (r1_cx + half_w < 0) or (r1_cx - half_w >= 256) then
                    check_eq("ch2_r1_wrap_blank_hofs[" .. y .. "]", ch2_hofs, 0)
                    check_eq("ch2_r1_wrap_blank_vofs[" .. y .. "]", ch2_vofs, (223 - y) & 0x03FF)
                else
                    local exp_r1_hofs = (128 + r1_val) & 0x03FF
                    check_eq("ch2_r1_hofs[" .. y .. "]", ch2_hofs, exp_r1_hofs)
                end
            else
                check_eq("ch2_off_hofs[" .. y .. "]", ch2_hofs, 0)
                check_eq("ch2_off_vofs[" .. y .. "]", ch2_vofs, (223 - y) & 0x03FF)
            end

            if ch3_col == 0x42F8 then
                saw_gnd_lt = true
            elseif ch3_col == 0x3272 then
                saw_gnd_dk = true
            elseif #errs < 8 then
                table.insert(errs, string.format("ch3_gnd_col[%d]=0x%04X invalid", y, ch3_col))
            end
        end
    end

    if (not saw_gnd_lt or not saw_gnd_dk) and #errs < 8 then
        table.insert(errs, "CH3 ground stripes did not alternate both light and dark colors")
    end

    return errs
end

function onTestSetup(address, value)
    if finished then
        return
    end
    if index == 1 then
        print("==================================================================")
        print(" Starting cb_road_proj Bank-$03 FX3 Golden Vector & HDMA Suite")
        print("==================================================================")
    end
    setup_case(CASES[index])
    start_master_clock = get_master_clock()
end

function onTestStop(address, value)
    if finished then
        return
    end
    local end_clock = get_master_clock()
    local timing_str = ""
    if start_master_clock and end_clock and end_clock > start_master_clock then
        local mclks = end_clock - start_master_clock
        local ms = mclks / 21477.272
        timing_str = string.format(" [~%d GSU/21.47MHz clks = %.2f ms]", mclks, ms)
        total_clks = total_clks + mclks
        timed_runs = timed_runs + 1
    end

    local tc = CASES[index]
    local errs = verify_case(tc)
    if #errs == 0 then
        print(string.format("  [%d/%d] PASSED: %s%s", index, TOTAL_CASES, tc.name, timing_str))
    else
        print(string.format("  [%d/%d] FAILED: %s%s", index, TOTAL_CASES, tc.name, timing_str))
        for _, e in ipairs(errs) do
            print("         -> " .. e)
        end
        fail_count = fail_count + 1
    end

    if index >= TOTAL_CASES then
        finished = true
        print("==================================================================")
        if timed_runs > 0 then
            local avg_clks = math.floor(total_clks / timed_runs)
            print(string.format(" Average FX3 frame time: %d clks = %.2f ms @ 21.47 MHz", avg_clks, avg_clks / 21477.272))
        end
        if fail_count == 0 then
            print(string.format("TEST PASSED: All %d cb_road_proj scenarios passed (0 errors).", TOTAL_CASES))
            emu.stop(0)
        else
            print(string.format("TEST FAILED: %d of %d scenarios failed.", fail_count, TOTAL_CASES))
            emu.stop(1)
        end
        return
    end

    index = index + 1
end

emu.addMemoryCallback(onTestSetup, emu.callbackType.exec, test_setup, test_setup, 0, emu.memType.snesMemory)
emu.addMemoryCallback(onTestStop,  emu.callbackType.exec, test_stop,  test_stop,  0, emu.memType.snesMemory)
