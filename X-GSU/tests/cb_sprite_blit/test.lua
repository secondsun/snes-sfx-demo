-- test.lua — Mesen CE headless unit test for `cb_sprite_blit`
-- Covers full `cb_sprite_render_frame` in Bank $03 (GSU_PBR=$03, sfx-optimizer --Werror):
--   1. Paired-scanline (2N / 2N+1) interleaving parity, odd y0/y1 boundaries & top Y=24 HUD clip
--   2. Q8.8 2x zoom scaling, transparency, CB_SPR_FLAG_HFLIP & CB_SPR_FLAG_SHADOW
--   3. Hill-crest clip_y[192] ($70:1C00) & cmd.clip_bottom clipping (osprites_vectors traffic_hill)
--   4. Single-pass cb_punch_ferrari_mask (2N/2N+1 parity) + Far (z=127) -> Mask -> Near (z=25) sandwich
--   5. cb_punch_ferrari_mask HFLIP (reversing logical pairs while preserving 2N even / 2N+1 odd parity)
--   6. 32-bit dirty_col_mask across cols 0..31 & multi-frame differential clear (zero ghosting)
--   7. Stage 1 realistic 24-sprite + 10x16 Ferrari mask benchmark (verifies <= 6..8 ms GSU budget)

io.stdout:setvbuf("no")

cpu_case_setup         = 0x8017
cpu_case_stop          = 0x8059
TEST_CASE_IDX          = 0x0000
TEST_RESULT            = 0x0002
synth_spr_rows_4x4     = 0x0000
synth_spr_hgrad_4x2    = 0x0010
synth_spr_solid6_16x16 = 0x0018
synth_spr_arch14_16x16 = 0x0118
synth_spr_stage1_32x32 = 0x0218

local lua_desc_off   = 0x0200
local lua_out0_off   = 0x0600
local lua_out1_off   = 0x1100
local lua_clip_y_off = 0x1C00
local lua_fb0_off    = 0x2000
local lua_fb1_off    = 0x6000
local lua_queue_off  = 0xA200

local lua_prev_sent  = 0xB208
local lua_spr_bank48 = 0x0048

local function u16(v)
    if v < 0 then return v + 65536 end
    return v & 0xFFFF
end

-- Decodes exact 4bpp planar pixel at GSU surface (gx in 0..255, gy in 0..95)
-- matching cb_ppu_virq_dma.s (32 cols x 512 B stride, 12 visible tiles x 32 B)
local function readFbPixel4bpp(fb_base, gx, gy)
    local cx = gx >> 3
    local ty = gy >> 3
    local ry = gy & 7
    local lua_shift = 7 - (gx & 7)
    local tile_addr = fb_base + (cx * 0x0200) + (ty * 32)
    local bp0 = emu.read(tile_addr + ry * 2 + 0,      emu.memType.gsuWorkRam, false)
    local bp1 = emu.read(tile_addr + ry * 2 + 1,      emu.memType.gsuWorkRam, false)
    local bp2 = emu.read(tile_addr + 16 + ry * 2 + 0, emu.memType.gsuWorkRam, false)
    local bp3 = emu.read(tile_addr + 16 + ry * 2 + 1, emu.memType.gsuWorkRam, false)
    return (((bp0 >> lua_shift) & 1) << 0)
         | (((bp1 >> lua_shift) & 1) << 1)
         | (((bp2 >> lua_shift) & 1) << 2)
         | (((bp3 >> lua_shift) & 1) << 3)
end

-- Read logical (lx in 0..127, sy in 0..191) from interleaved 256x96 surface
local function readLogicalPx(fb_base, lx, sy)
    local gx = (lx * 2) + (sy & 1)
    local gy = sy >> 1
    return readFbPixel4bpp(fb_base, gx, gy)
end

local function writeSceneDesc(opts)
    for off = 0, 0x3E, 2 do
        emu.writeWord(lua_desc_off + off, 0, emu.memType.gsuWorkRam)
    end
    emu.writeWord(lua_desc_off + 0x00, 0x0002,                      emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x02, u16(opts.lua_dfl or 0x000A), emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x04, u16(opts.lua_fid or 1),      emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x06, u16(opts.lua_buf or 0),      emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x0C, u16(opts.lua_scnt or 0),     emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x0E, u16(opts.lua_zpl or 64),     emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x10, u16(opts.lua_fmid or 0),     emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x12, u16(opts.lua_fmx or 64),     emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x14, u16(opts.lua_fmy or 164),    emu.memType.gsuWorkRam)
    emu.writeWord(lua_desc_off + 0x16, u16(opts.lua_fmfl or 0),     emu.memType.gsuWorkRam)
end

local function writeSpriteCmd(slot, c)
    local base = lua_queue_off + slot * 32
    emu.writeWord(base + 0x00, 0,                               emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x02, u16(c.lua_zb or 100),            emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x04, u16(c.lua_sx or 0),              emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x06, u16(c.lua_sy or 40),             emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x08, u16(c.lua_dw or 4),              emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0A, u16(c.lua_dh or 4),              emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0C, u16(c.lua_sbk or lua_spr_bank48), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0E, u16(c.lua_sad or 0),             emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x10, u16(c.lua_sw or 4),              emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x12, u16(c.lua_sh or 4),              emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x14, u16(c.lua_ust or 0x0100),        emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x16, u16(c.lua_vst or 0x0100),        emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x18, u16(c.lua_fl or 0x0080),         emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1A, u16(c.lua_cbt or 192),           emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1C, 0,                               emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1E, 0,                               emu.memType.gsuWorkRam)
end

local lua_step = 1
local lua_fail_count = 0
local lua_stopped = false
local lua_total_steps = 9
local lua_start_mclk = 0

local step_names = {
    [1] = "512B Cache Span Audit + Paired 2N/2N+1 Parity + Odd y0/y1 + Top Y=24 HUD Clip",
    [2] = "Q8.8 2x Zoom + Transparency + CB_SPR_FLAG_HFLIP + CB_SPR_FLAG_SHADOW",
    [3] = "Hill-Crest clip_y[192] ($70:1C00) & pre-clip clip_bottom (traffic_hill)",
    [4] = "Far (z=127) -> cb_punch_ferrari_mask (2N/2N+1 parity) -> Near (z=25) Sandwich",
    [5] = "cb_punch_ferrari_mask HFLIP (reversing logical pairs while preserving 2N/2N+1 parity)",
    [6] = "Differential Dirty Mask Step A: Cold Boot Full Wipe -> Draws Cols 0 & 31 Only",
    [7] = "Differential Dirty Mask Step B: Vacates Cols 0 & 31, Draws Col 8 -> dirty_cnt == 3",
    [8] = "Differential Dirty Mask Step C: Steady Col 8 -> dirty_cnt == 1 (0x0100 / 0x0000)",
    [9] = "Stage 1 Scene Benchmark (24 Sprites + 10x16 Ferrari Cutout Mask <= 6..8 ms Budget)",
}

function onTestSetup(address, value)
    if lua_stopped then return end
    emu.writeWord(TEST_CASE_IDX, lua_step, emu.memType.gsuWorkRam)

    if lua_step == 1 then
        print("==================================================================")
        print(" Starting cb_sprite_blit Unit Test Suite (Bank $03 / FX3 --Werror)")
        print("==================================================================")
        emu.writeWord(lua_prev_sent, 0x0000, emu.memType.gsuWorkRam)
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 1, lua_buf = 0, lua_scnt = 3 })
        writeSpriteCmd(0, {
            lua_zb = 120, lua_sx = 10, lua_sy = 40, lua_dw = 4, lua_dh = 4,
            lua_sad = synth_spr_rows_4x4, lua_sw = 4, lua_sh = 4, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(1, {
            lua_zb = 110, lua_sx = 20, lua_sy = 51, lua_dw = 4, lua_dh = 3,
            lua_sad = synth_spr_rows_4x4, lua_sw = 4, lua_sh = 4, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(2, {
            lua_zb = 100, lua_sx = 30, lua_sy = 22, lua_dw = 4, lua_dh = 4,
            lua_sad = synth_spr_rows_4x4, lua_sw = 4, lua_sh = 4, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 2 then
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 2, lua_buf = 0, lua_scnt = 4 })
        writeSpriteCmd(0, {
            lua_zb = 200, lua_sx = 8, lua_sy = 60, lua_dw = 16, lua_dh = 4,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(1, {
            lua_zb = 100, lua_sx = 8, lua_sy = 60, lua_dw = 8, lua_dh = 2,
            lua_sad = synth_spr_hgrad_4x2, lua_sw = 4, lua_sh = 2, lua_ust = 0x0080, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(2, {
            lua_zb = 90, lua_sx = 16, lua_sy = 60, lua_dw = 8, lua_dh = 2,
            lua_sad = synth_spr_hgrad_4x2, lua_sw = 4, lua_sh = 2, lua_ust = 0x0080, lua_vst = 0x0100,
            lua_fl = 0x0081,
        })
        writeSpriteCmd(3, {
            lua_zb = 80, lua_sx = 8, lua_sy = 62, lua_dw = 4, lua_dh = 2,
            lua_sad = synth_spr_hgrad_4x2, lua_sw = 4, lua_sh = 2, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0082,
        })
    elseif lua_step == 3 then
        for y = 0, 191 do
            emu.write(lua_clip_y_off + y, 192, emu.memType.gsuWorkRam)
        end
        emu.write(lua_clip_y_off + 105, 101, emu.memType.gsuWorkRam)
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 3, lua_buf = 0, lua_scnt = 2 })
        writeSpriteCmd(0, {
            lua_zb = 200, lua_sx = 58, lua_sy = 97, lua_dw = 6, lua_dh = 9,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x02AA, lua_vst = 0x01C7,
            lua_fl = 0x0084,
        })
        writeSpriteCmd(1, {
            lua_zb = 190, lua_sx = 70, lua_sy = 97, lua_dw = 6, lua_dh = 9,
            lua_sad = synth_spr_arch14_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x02AA, lua_vst = 0x01C7,
            lua_fl = 0x0080, lua_cbt = 103,
        })
    elseif lua_step == 4 then
        writeSceneDesc({
            lua_dfl = 0x000E, lua_fid = 4, lua_buf = 0, lua_scnt = 2, lua_zpl = 64,
            lua_fmid = 0, lua_fmx = 64, lua_fmy = 164, lua_fmfl = 0x0002,
        })
        writeSpriteCmd(0, {
            lua_zb = 127, lua_sx = 56, lua_sy = 156, lua_dw = 16, lua_dh = 16,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(1, {
            lua_zb = 25, lua_sx = 64, lua_sy = 164, lua_dw = 4, lua_dh = 2,
            lua_sad = synth_spr_arch14_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 5 then
        writeSceneDesc({
            lua_dfl = 0x000E, lua_fid = 5, lua_buf = 0, lua_scnt = 1, lua_zpl = 64,
            lua_fmid = 0, lua_fmx = 64, lua_fmy = 164, lua_fmfl = 0x0003,
        })
        writeSpriteCmd(0, {
            lua_zb = 127, lua_sx = 56, lua_sy = 156, lua_dw = 16, lua_dh = 16,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 6 then
        emu.writeWord(lua_prev_sent, 0x0000, emu.memType.gsuWorkRam)
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 10, lua_buf = 1, lua_scnt = 2 })
        writeSpriteCmd(0, {
            lua_zb = 100, lua_sx = 0, lua_sy = 80, lua_dw = 2, lua_dh = 4,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
        writeSpriteCmd(1, {
            lua_zb = 90, lua_sx = 126, lua_sy = 80, lua_dw = 4, lua_dh = 4,
            lua_sad = synth_spr_arch14_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 7 then
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 11, lua_buf = 1, lua_scnt = 1 })
        writeSpriteCmd(0, {
            lua_zb = 100, lua_sx = 32, lua_sy = 80, lua_dw = 2, lua_dh = 4,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 8 then
        writeSceneDesc({ lua_dfl = 0x000A, lua_fid = 12, lua_buf = 1, lua_scnt = 1 })
        writeSpriteCmd(0, {
            lua_zb = 100, lua_sx = 32, lua_sy = 80, lua_dw = 2, lua_dh = 4,
            lua_sad = synth_spr_solid6_16x16, lua_sw = 16, lua_sh = 16, lua_ust = 0x0100, lua_vst = 0x0100,
            lua_fl = 0x0080,
        })
    elseif lua_step == 9 then
        for y = 0, 191 do
            emu.write(lua_clip_y_off + y, 192, emu.memType.gsuWorkRam)
        end
        writeSceneDesc({
            lua_dfl = 0x000E, lua_fid = 60, lua_buf = 1, lua_scnt = 24, lua_zpl = 64,
            lua_fmid = 1, lua_fmx = 64, lua_fmy = 168, lua_fmfl = 0x0002,
        })
        for i = 0, 23 do
            local lua_z = 240 - i * 10
            if lua_z < 10 then lua_z = 10 end
            local lua_side_lx = (i % 2 == 0) and (4 + (i % 3) * 2) or (104 + (i % 3) * 2)
            local lua_scale_w = 6 + (i >> 1)
            local lua_scale_h = 12 + i * 2
            local lua_pos_sy = 84 + (i * 3)
            writeSpriteCmd(i, {
                lua_zb  = lua_z,
                lua_sx  = lua_side_lx,
                lua_sy  = lua_pos_sy,
                lua_dw  = lua_scale_w,
                lua_dh  = lua_scale_h,
                lua_sad = synth_spr_stage1_32x32,
                lua_sw  = 32,
                lua_sh  = 32,
                lua_ust = math.max(1, (32 * 256) // lua_scale_w),
                lua_vst = math.max(1, (32 * 256) // lua_scale_h),
                lua_fl  = 0x0084,
            })
        end
        local st = emu.getState()
        lua_start_mclk = st["masterClock"] or st["snes.masterClock"] or 0
    end
end

function onTestStop(address, value)
    if lua_stopped then return end

    local passed = false
    local detail = ""

    if lua_step == 1 then
        local cache_span = emu.readWord(TEST_RESULT + 0, emu.memType.gsuWorkRam, false)
        local p40 = readLogicalPx(lua_fb0_off, 10, 40)
        local p41 = readLogicalPx(lua_fb0_off, 10, 41)
        local p42 = readLogicalPx(lua_fb0_off, 13, 42)
        local p43 = readLogicalPx(lua_fb0_off, 13, 43)
        local p50 = readLogicalPx(lua_fb0_off, 21, 50)
        local p51 = readLogicalPx(lua_fb0_off, 21, 51)
        local p52 = readLogicalPx(lua_fb0_off, 21, 52)
        local p53 = readLogicalPx(lua_fb0_off, 21, 53)
        local p54 = readLogicalPx(lua_fb0_off, 21, 54)
        local h22 = readLogicalPx(lua_fb0_off, 31, 22)
        local h23 = readLogicalPx(lua_fb0_off, 31, 23)
        local h24 = readLogicalPx(lua_fb0_off, 31, 24)
        local h25 = readLogicalPx(lua_fb0_off, 31, 25)

        passed = (cache_span > 0 and cache_span <= 512)
             and (p40 == 2 and p41 == 3 and p42 == 4 and p43 == 5)
             and (p50 == 0 and p51 == 2 and p52 == 3 and p53 == 4 and p54 == 0)
             and (h22 == 0 and h23 == 0 and h24 == 4 and h25 == 5)
        detail = string.format("cache=%dB(<=512) pair=[%d,%d,%d,%d] odd=[%d|%d,%d,%d|%d] hud=[%d,%d|%d,%d]",
            cache_span, p40, p41, p42, p43, p50, p51, p52, p53, p54, h22, h23, h24, h25)

    elseif lua_step == 2 then
        local exp_n = { 6, 6, 7, 7, 8, 8, 12, 12 }
        local exp_f = { 12, 12, 8, 8, 7, 7, 6, 6 }
        local exp_s = { 6, 1, 1, 1 }
        passed = true
        local gn, gf, gs = {}, {}, {}
        for i = 0, 7 do
            local vn = readLogicalPx(lua_fb0_off, 8 + i, 60)
            local vf = readLogicalPx(lua_fb0_off, 16 + i, 60)
            table.insert(gn, tostring(vn))
            table.insert(gf, tostring(vf))
            if vn ~= exp_n[i + 1] or vf ~= exp_f[i + 1] then passed = false end
        end
        for i = 0, 3 do
            local vs = readLogicalPx(lua_fb0_off, 8 + i, 62)
            table.insert(gs, tostring(vs))
            if vs ~= exp_s[i + 1] then passed = false end
        end
        detail = string.format("norm=[%s] hflip=[%s] shad=[%s]",
            table.concat(gn, ","), table.concat(gf, ","), table.concat(gs, ","))

    elseif lua_step == 3 then
        local h97  = readLogicalPx(lua_fb0_off, 60, 97)
        local h100 = readLogicalPx(lua_fb0_off, 60, 100)
        local h101 = readLogicalPx(lua_fb0_off, 60, 101)
        local h105 = readLogicalPx(lua_fb0_off, 60, 105)
        local c102 = readLogicalPx(lua_fb0_off, 72, 102)
        local c103 = readLogicalPx(lua_fb0_off, 72, 103)
        passed = (h97 == 6 and h100 == 6 and h101 == 0 and h105 == 0)
             and (c102 == 14 and c103 == 0)
        detail = string.format("hill=[97:%d,100:%d,101:%d,105:%d] preclip=[102:%d,103:%d]",
            h97, h100, h101, h105, c102, c103)

    elseif lua_step == 4 then
        local out_far = readLogicalPx(lua_fb0_off, 58, 160)
        local r0_ev   = readLogicalPx(lua_fb0_off, 60, 160)
        local r0_od   = readLogicalPx(lua_fb0_off, 60, 161)
        local r0_rhs  = readLogicalPx(lua_fb0_off, 65, 160)
        local r1_ev   = readLogicalPx(lua_fb0_off, 60, 162)
        local r1_od   = readLogicalPx(lua_fb0_off, 60, 163)
        local r2_pun  = readLogicalPx(lua_fb0_off, 61, 164)
        local r2_near = readLogicalPx(lua_fb0_off, 65, 164)
        local r2_no   = readLogicalPx(lua_fb0_off, 65, 165)
        local r3_lhs  = readLogicalPx(lua_fb0_off, 61, 166)
        local r3_rhs  = readLogicalPx(lua_fb0_off, 65, 166)

        passed = (out_far == 6)
             and (r0_ev == 0 and r0_od == 6 and r0_rhs == 6)
             and (r1_ev == 6 and r1_od == 0)
             and (r2_pun == 0 and r2_near == 14 and r2_no == 14)
             and (r3_lhs == 6 and r3_rhs == 0)
        detail = string.format("out=%d r0=(%d,%d|r=%d) r1=(%d,%d) r2=(pun=%d,near=%d,%d) r3=(%d,%d)",
            out_far, r0_ev, r0_od, r0_rhs, r1_ev, r1_od, r2_pun, r2_near, r2_no, r3_lhs, r3_rhs)

    elseif lua_step == 5 then
        local f0_lhs = readLogicalPx(lua_fb0_off, 61, 160)
        local f0_ev  = readLogicalPx(lua_fb0_off, 65, 160)
        local f0_od  = readLogicalPx(lua_fb0_off, 65, 161)
        local f1_ev  = readLogicalPx(lua_fb0_off, 65, 162)
        local f1_od  = readLogicalPx(lua_fb0_off, 65, 163)
        local f3_lhs = readLogicalPx(lua_fb0_off, 61, 166)
        local f3_rhs = readLogicalPx(lua_fb0_off, 65, 166)

        passed = (f0_lhs == 6 and f0_ev == 0 and f0_od == 6)
             and (f1_ev == 6 and f1_od == 0)
             and (f3_lhs == 0 and f3_rhs == 6)
        detail = string.format("hflip: r0=(L:%d,R_ev:%d,R_od:%d) r1=(R_ev:%d,R_od:%d) r3=(L:%d,R:%d)",
            f0_lhs, f0_ev, f0_od, f1_ev, f1_od, f3_lhs, f3_rhs)

    elseif lua_step == 6 then
        local dlo = emu.readWord(lua_out1_off + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(lua_out1_off + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(lua_out1_off + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(lua_out1_off + 0x0AE8, emu.memType.gsuWorkRam, false)
        local px0   = readLogicalPx(lua_fb1_off, 0,   81)
        local px127 = readLogicalPx(lua_fb1_off, 127, 81)
        passed = (dlo == 0xFFFF and dhi == 0xFFFF and cnt == 32 and spr == 2)
             and (px0 == 6 and px127 == 14)
        detail = string.format("dirty=%04X:%04X cnt=%d spr=%d px0=%d px127=%d",
            dhi, dlo, cnt, spr, px0, px127)

    elseif lua_step == 7 then
        local dlo = emu.readWord(lua_out1_off + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(lua_out1_off + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(lua_out1_off + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(lua_out1_off + 0x0AE8, emu.memType.gsuWorkRam, false)
        local fid = emu.readWord(lua_out1_off + 0x0AE4, emu.memType.gsuWorkRam, false)
        local px0_erased   = readLogicalPx(lua_fb1_off, 0,   81)
        local px127_erased = readLogicalPx(lua_fb1_off, 127, 81)
        local px32_drawn   = readLogicalPx(lua_fb1_off, 32,  81)
        passed = (dlo == 0x0101 and dhi == 0x8000 and cnt == 3 and spr == 1 and fid == 11)
             and (px0_erased == 0 and px127_erased == 0 and px32_drawn == 6)
        detail = string.format("dirty=%04X:%04X(8000:0101) cnt=%d(3) erased=(%d,%d) col8=%d",
            dhi, dlo, cnt, px0_erased, px127_erased, px32_drawn)

    elseif lua_step == 8 then
        local dlo = emu.readWord(lua_out1_off + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(lua_out1_off + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(lua_out1_off + 0x0AE6, emu.memType.gsuWorkRam, false)
        passed = (dlo == 0x0100 and dhi == 0x0000 and cnt == 1)
        detail = string.format("dirty=%04X:%04X(0000:0100) cnt=%d(1)", dhi, dlo, cnt)

    elseif lua_step == 9 then
        local st = emu.getState()
        local end_master_clock = st["masterClock"] or st["snes.masterClock"] or 0
        local master_cycles = end_master_clock - lua_start_mclk
        local ms_21mhz = master_cycles / 21477.272
        local cnt = emu.readWord(lua_out1_off + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(lua_out1_off + 0x0AE8, emu.memType.gsuWorkRam, false)
        passed = (spr == 24) and (cnt > 0 and cnt <= 24) and (master_cycles > 0 and ms_21mhz <= 8.0)
        detail = string.format("24 sprites + 10x16 Ferrari mask: %d cycles = %.2f ms @ 21.47 MHz (dirty_cols=%d)",
            master_cycles, ms_21mhz, cnt)
    end

    if passed then
        print(string.format("  [%d/%d] PASSED: %s", lua_step, lua_total_steps, step_names[lua_step]))
        print(string.format("         Detail: %s", detail))
    else
        print(string.format("  [%d/%d] FAILED: %s", lua_step, lua_total_steps, step_names[lua_step]))
        print(string.format("         Detail: %s", detail))
        lua_fail_count = lua_fail_count + 1
    end

    if lua_step >= lua_total_steps then
        lua_stopped = true
        print("==================================================================")
        if lua_fail_count == 0 then
            print(string.format("TEST PASSED: All %d cb_sprite_blit tests passed.", lua_total_steps))
            emu.stop(0)
        else
            print(string.format("TEST FAILED: %d of %d tests failed.", lua_fail_count, lua_total_steps))
            emu.stop(1)
        end
        return
    end

    lua_step = lua_step + 1
end

emu.addMemoryCallback(onTestSetup, emu.callbackType.exec, 0x800000 + cpu_case_setup, 0x800000 + cpu_case_setup, emu.cpuType.snes)
emu.addMemoryCallback(onTestStop,  emu.callbackType.exec, 0x800000 + cpu_case_stop,  0x800000 + cpu_case_stop,  emu.cpuType.snes)
