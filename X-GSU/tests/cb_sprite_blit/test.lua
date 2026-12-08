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

local CB_DESC_OFF   = 0x0200
local CB_OUT0_OFF   = 0x0600
local CB_OUT1_OFF   = 0x1100
local CB_CLIP_Y_OFF = 0x1C00
local CB_FB0_OFF    = 0x2000
local CB_FB1_OFF    = 0x6000
local CB_QUEUE_OFF  = 0xA200

local PREV_LO0      = 0xB200
local PREV_HI0      = 0xB204
local PREV_SENT     = 0xB208

local SPR_BANK_48   = 0x0048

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
    local shift = 7 - (gx & 7)
    local tile_addr = fb_base + (cx * 0x0200) + (ty * 32)
    local bp0 = emu.read(tile_addr + ry * 2 + 0,      emu.memType.gsuWorkRam, false)
    local bp1 = emu.read(tile_addr + ry * 2 + 1,      emu.memType.gsuWorkRam, false)
    local bp2 = emu.read(tile_addr + 16 + ry * 2 + 0, emu.memType.gsuWorkRam, false)
    local bp3 = emu.read(tile_addr + 16 + ry * 2 + 1, emu.memType.gsuWorkRam, false)
    return (((bp0 >> shift) & 1) << 0)
         | (((bp1 >> shift) & 1) << 1)
         | (((bp2 >> shift) & 1) << 2)
         | (((bp3 >> shift) & 1) << 3)
end

-- Read logical (lx in 0..127, sy in 0..191) from interleaved 256x96 surface
local function readLogicalPx(fb_base, lx, sy)
    local gx = (lx * 2) + (sy & 1)
    local gy = sy >> 1
    return readFbPixel4bpp(fb_base, gx, gy)
end

local function writeSceneDesc(opts)
    for off = 0, 0x3E, 2 do
        emu.writeWord(CB_DESC_OFF + off, 0, emu.memType.gsuWorkRam)
    end
    emu.writeWord(CB_DESC_OFF + 0x00, 0x0002,                      emu.memType.gsuWorkRam) -- CB_CMD_RENDER_FRAME
    emu.writeWord(CB_DESC_OFF + 0x02, u16(opts.flags or 0x000A),   emu.memType.gsuWorkRam) -- DRAW_SPRITES | CLEAR_FB
    emu.writeWord(CB_DESC_OFF + 0x04, u16(opts.frame_id or 1),     emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x06, u16(opts.back_buf or 0),     emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x0C, u16(opts.sprite_count or 0), emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x0E, u16(opts.z_player or 64),    emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x10, u16(opts.fmask_id or 0),     emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x12, u16(opts.fmask_x or 64),     emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x14, u16(opts.fmask_y or 164),    emu.memType.gsuWorkRam)
    emu.writeWord(CB_DESC_OFF + 0x16, u16(opts.fmask_fl or 0),     emu.memType.gsuWorkRam)
end

local function writeSpriteCmd(slot, c)
    local base = CB_QUEUE_OFF + slot * 32
    emu.writeWord(base + 0x00, 0,                       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x02, u16(c.z_bucket or 100),  emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x04, u16(c.screen_x or 0),    emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x06, u16(c.screen_y or 40),   emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x08, u16(c.dst_w or 4),       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0A, u16(c.dst_h or 4),       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0C, u16(c.src_bank or SPR_BANK_48), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0E, u16(c.src_addr or 0),    emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x10, u16(c.src_w or 4),       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x12, u16(c.src_h or 4),       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x14, u16(c.u_step or 0x0100), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x16, u16(c.v_step or 0x0100), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x18, u16(c.flags or 0x0080),  emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1A, u16(c.clip_bottom or 192), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1C, 0,                       emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x1E, 0,                       emu.memType.gsuWorkRam)
end

local step = 1
local fail_count = 0
local stopped = false
local TOTAL_STEPS = 9
local start_master_clock = 0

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
    if stopped then return end
    emu.writeWord(TEST_CASE_IDX, step, emu.memType.gsuWorkRam)

    if step == 1 then
        print("==================================================================")
        print(" Starting cb_sprite_blit Unit Test Suite (Bank $03 / FX3 --Werror)")
        print("==================================================================")
        emu.writeWord(PREV_SENT, 0x0000, emu.memType.gsuWorkRam) -- force full clear
        writeSceneDesc({ flags = 0x000A, frame_id = 1, back_buf = 0, sprite_count = 3 })
        -- Sprite 0: 1:1 4x4 at (lx=10, sy=40) -> N=20 (even=2, odd=3), N=21 (even=4, odd=5)
        writeSpriteCmd(0, {
            z_bucket = 120, screen_x = 10, screen_y = 40, dst_w = 4, dst_h = 4,
            src_addr = synth_spr_rows_4x4, src_w = 4, src_h = 4, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
        -- Sprite 1: Odd top sy=51, odd dst_h=3 (sy=51,52,53 -> rows 0,1,2 = colors 2,3,4)
        writeSpriteCmd(1, {
            z_bucket = 110, screen_x = 20, screen_y = 51, dst_w = 4, dst_h = 3,
            src_addr = synth_spr_rows_4x4, src_w = 4, src_h = 4, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
        -- Sprite 2: Straddles top HUD clip Y=24 (sy=22, dst_h=4 -> sy=22,23 clipped, sy=24,25 = colors 4,5!)
        writeSpriteCmd(2, {
            z_bucket = 100, screen_x = 30, screen_y = 22, dst_w = 4, dst_h = 4,
            src_addr = synth_spr_rows_4x4, src_w = 4, src_h = 4, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 2 then
        writeSceneDesc({ flags = 0x000A, frame_id = 2, back_buf = 0, sprite_count = 4 })
        -- Backdrop solid #6 at lx=8..23, sy=60..63 so texel 0 transparency is proven
        writeSpriteCmd(0, {
            z_bucket = 200, screen_x = 8, screen_y = 60, dst_w = 16, dst_h = 4,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
        -- Normal 2x horizontal zoom of [0,7,8,12] at lx=8..15, sy=60..61 -> [6,6, 7,7, 8,8, 12,12]
        writeSpriteCmd(1, {
            z_bucket = 100, screen_x = 8, screen_y = 60, dst_w = 8, dst_h = 2,
            src_addr = synth_spr_hgrad_4x2, src_w = 4, src_h = 2, u_step = 0x0080, v_step = 0x0100,
            flags = 0x0080,
        })
        -- HFLIP 2x horizontal zoom of [0,7,8,12] at lx=16..23, sy=60..61 -> [12,12, 8,8, 7,7, 6,6]
        writeSpriteCmd(2, {
            z_bucket = 90, screen_x = 16, screen_y = 60, dst_w = 8, dst_h = 2,
            src_addr = synth_spr_hgrad_4x2, src_w = 4, src_h = 2, u_step = 0x0080, v_step = 0x0100,
            flags = 0x0081, -- ENABLED | HFLIP
        })
        -- SHADOW 1x of [0,7,8,12] over solid #6 at lx=8..11, sy=62..63 -> [6, 1, 1, 1]
        writeSpriteCmd(3, {
            z_bucket = 80, screen_x = 8, screen_y = 62, dst_w = 4, dst_h = 2,
            src_addr = synth_spr_hgrad_4x2, src_w = 4, src_h = 2, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0082, -- ENABLED | SHADOW
        })
    elseif step == 3 then
        for y = 0, 191 do
            emu.write(CB_CLIP_Y_OFF + y, 192, emu.memType.gsuWorkRam)
        end
        -- Hill crest at foot scanline 105 (97 + 9 - 1 = 105) clips everything >= Y=101!
        emu.write(CB_CLIP_Y_OFF + 105, 101, emu.memType.gsuWorkRam)
        writeSceneDesc({ flags = 0x000A, frame_id = 3, back_buf = 0, sprite_count = 2 })
        -- Sprite 0: traffic_hill WITH CB_SPR_FLAG_CLIP_HILL ($0084) -> visible sy=97..100, clipped 101..105
        writeSpriteCmd(0, {
            z_bucket = 200, screen_x = 58, screen_y = 97, dst_w = 6, dst_h = 9,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x02AA, v_step = 0x01C7,
            flags = 0x0084, -- ENABLED | CLIP_HILL
        })
        -- Sprite 1: same foot scanline 105 WITHOUT CLIP_HILL ($0080), but cmd.clip_bottom = 103
        writeSpriteCmd(1, {
            z_bucket = 190, screen_x = 70, screen_y = 97, dst_w = 6, dst_h = 9,
            src_addr = synth_spr_arch14_16x16, src_w = 16, src_h = 16, u_step = 0x02AA, v_step = 0x01C7,
            flags = 0x0080, clip_bottom = 103,
        })
    elseif step == 4 then
        -- Far (z=127, color 6) -> Ferrari Mask 0 (normal, fl=2) -> Near (z=25, color 14)
        -- Mask 0 at (lx=64, sy=164), anchor=(-4,-2) -> base_gx=120 (lx=60..67), base_gy=80 (sy=160..167)
        writeSceneDesc({
            flags = 0x000E, -- DRAW_SPRITES | PUNCH_MASK | CLEAR_FB
            frame_id = 4, back_buf = 0, sprite_count = 2, z_player = 64,
            fmask_id = 0, fmask_x = 64, fmask_y = 164, fmask_fl = 0x0002, -- enable, no HFLIP
        })
        -- Far sprite (z=127 > 64): color #6 covering lx=56..71, sy=156..171
        writeSpriteCmd(0, {
            z_bucket = 127, screen_x = 56, screen_y = 156, dst_w = 16, dst_h = 16,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
        -- Near sprite (z=25 <= 64): color #14 overlapping right half of mask row 2 (lx=64..67, sy=164..165)
        writeSpriteCmd(1, {
            z_bucket = 25, screen_x = 64, screen_y = 164, dst_w = 4, dst_h = 2,
            src_addr = synth_spr_arch14_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 5 then
        -- Ferrari Mask 0 WITH HFLIP (fmask_fl = 3) over Far sprite (z=127, color #6)
        writeSceneDesc({
            flags = 0x000E, frame_id = 5, back_buf = 0, sprite_count = 1, z_player = 64,
            fmask_id = 0, fmask_x = 64, fmask_y = 164, fmask_fl = 0x0003, -- enable | HFLIP
        })
        writeSpriteCmd(0, {
            z_bucket = 127, screen_x = 56, screen_y = 156, dst_w = 16, dst_h = 16,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 6 then
        -- Differential Dirty Step A: cold reset sentinel, draw ONLY col 0 (lx=0..1) & col 31 (lx=126..127) on FB1!
        emu.writeWord(PREV_SENT, 0x0000, emu.memType.gsuWorkRam)
        writeSceneDesc({ flags = 0x000A, frame_id = 10, back_buf = 1, sprite_count = 2 })
        writeSpriteCmd(0, {
            z_bucket = 100, screen_x = 0, screen_y = 80, dst_w = 2, dst_h = 4,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
        writeSpriteCmd(1, {
            z_bucket = 90, screen_x = 126, screen_y = 80, dst_w = 4, dst_h = 4, -- right-clips at lx=127 (col 31)!
            src_addr = synth_spr_arch14_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 7 then
        -- Differential Dirty Step B on FB1: vacate cols 0 & 31, draw col 8 (lx=32..33)
        writeSceneDesc({ flags = 0x000A, frame_id = 11, back_buf = 1, sprite_count = 1 })
        writeSpriteCmd(0, {
            z_bucket = 100, screen_x = 32, screen_y = 80, dst_w = 2, dst_h = 4,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 8 then
        -- Differential Dirty Step C on FB1: steady col 8 -> ONLY col 8 dirty (dirty_cnt == 1)!
        writeSceneDesc({ flags = 0x000A, frame_id = 12, back_buf = 1, sprite_count = 1 })
        writeSpriteCmd(0, {
            z_bucket = 100, screen_x = 32, screen_y = 80, dst_w = 2, dst_h = 4,
            src_addr = synth_spr_solid6_16x16, src_w = 16, src_h = 16, u_step = 0x0100, v_step = 0x0100,
            flags = 0x0080,
        })
    elseif step == 9 then
        -- Realistic Stage 1 frame on FB1: 24 sprites (far/mid/near palms, traffic, arch) + 10x16 Ferrari mask
        for y = 0, 191 do
            emu.write(CB_CLIP_Y_OFF + y, 192, emu.memType.gsuWorkRam)
        end
        writeSceneDesc({
            flags = 0x000E, frame_id = 60, back_buf = 1, sprite_count = 24, z_player = 64,
            fmask_id = 1, fmask_x = 64, fmask_y = 168, fmask_fl = 0x0002,
        })
        for i = 0, 23 do
            local z = 240 - i * 10
            if z < 10 then z = 10 end
            -- Spread sprites realistically along left & right Stage 1 roadsides + center lane
            local side_lx = (i % 2 == 0) and (4 + (i % 3) * 2) or (104 + (i % 3) * 2)
            local scale_w = 6 + (i >> 1)        -- 6..17 logical px (12..34 screen px)
            local scale_h = 12 + i * 2          -- 12..58 screen scanlines
            local sy = 84 + (i * 3)
            writeSpriteCmd(i, {
                z_bucket = z,
                screen_x = side_lx,
                screen_y = sy,
                dst_w    = scale_w,
                dst_h    = scale_h,
                src_addr = synth_spr_stage1_32x32,
                src_w    = 32,
                src_h    = 32,
                u_step   = math.max(1, (32 * 256) // scale_w),
                v_step   = math.max(1, (32 * 256) // scale_h),
                flags    = 0x0084, -- ENABLED | CLIP_HILL
            })
        end
        local st = emu.getState()
        start_master_clock = st["masterClock"] or st["snes.masterClock"] or 0
    end
end

function onTestStop(address, value)
    if stopped then return end

    local passed = false
    local detail = ""

    if step == 1 then
        local cache_span = emu.readWord(TEST_RESULT + 0, emu.memType.gsuWorkRam, false)
        -- Sprite 0: sy=40->2, sy=41->3, sy=42->4, sy=43->5 at lx=10..13
        local p40 = readLogicalPx(CB_FB0_OFF, 10, 40)
        local p41 = readLogicalPx(CB_FB0_OFF, 10, 41)
        local p42 = readLogicalPx(CB_FB0_OFF, 13, 42)
        local p43 = readLogicalPx(CB_FB0_OFF, 13, 43)
        -- Sprite 1: odd top sy=51..53 -> sy=50==0, sy=51==2, sy=52==3, sy=53==4, sy=54==0
        local p50 = readLogicalPx(CB_FB0_OFF, 21, 50)
        local p51 = readLogicalPx(CB_FB0_OFF, 21, 51)
        local p52 = readLogicalPx(CB_FB0_OFF, 21, 52)
        local p53 = readLogicalPx(CB_FB0_OFF, 21, 53)
        local p54 = readLogicalPx(CB_FB0_OFF, 21, 54)
        -- Sprite 2: HUD clip Y<24 -> sy=22==0, sy=23==0, sy=24==4, sy=25==5
        local h22 = readLogicalPx(CB_FB0_OFF, 31, 22)
        local h23 = readLogicalPx(CB_FB0_OFF, 31, 23)
        local h24 = readLogicalPx(CB_FB0_OFF, 31, 24)
        local h25 = readLogicalPx(CB_FB0_OFF, 31, 25)

        passed = (cache_span > 0 and cache_span <= 512)
             and (p40 == 2 and p41 == 3 and p42 == 4 and p43 == 5)
             and (p50 == 0 and p51 == 2 and p52 == 3 and p53 == 4 and p54 == 0)
             and (h22 == 0 and h23 == 0 and h24 == 4 and h25 == 5)
        detail = string.format("cache=%dB(<=512) pair=[%d,%d,%d,%d] odd=[%d|%d,%d,%d|%d] hud=[%d,%d|%d,%d]",
            cache_span, p40, p41, p42, p43, p50, p51, p52, p53, p54, h22, h23, h24, h25)

    elseif step == 2 then
        -- Normal 2x at sy=60, lx=8..15: [6,6, 7,7, 8,8, 12,12]
        local exp_n = { 6, 6, 7, 7, 8, 8, 12, 12 }
        local exp_f = { 12, 12, 8, 8, 7, 7, 6, 6 }
        local exp_s = { 6, 1, 1, 1 }
        passed = true
        local gn, gf, gs = {}, {}, {}
        for i = 0, 7 do
            local vn = readLogicalPx(CB_FB0_OFF, 8 + i, 60)
            local vf = readLogicalPx(CB_FB0_OFF, 16 + i, 60)
            table.insert(gn, tostring(vn))
            table.insert(gf, tostring(vf))
            if vn ~= exp_n[i + 1] or vf ~= exp_f[i + 1] then passed = false end
        end
        for i = 0, 3 do
            local vs = readLogicalPx(CB_FB0_OFF, 8 + i, 62)
            table.insert(gs, tostring(vs))
            if vs ~= exp_s[i + 1] then passed = false end
        end
        detail = string.format("norm=[%s] hflip=[%s] shad=[%s]",
            table.concat(gn, ","), table.concat(gf, ","), table.concat(gs, ","))

    elseif step == 3 then
        -- Sprite 0 (CLIP_HILL, clip_y[105]=101): sy=97..100 == 6, sy=101..105 == 0
        local h97  = readLogicalPx(CB_FB0_OFF, 60, 97)
        local h100 = readLogicalPx(CB_FB0_OFF, 60, 100)
        local h101 = readLogicalPx(CB_FB0_OFF, 60, 101)
        local h105 = readLogicalPx(CB_FB0_OFF, 60, 105)
        -- Sprite 1 (no CLIP_HILL, clip_bottom=103): sy=102 == 14, sy=103 == 0
        local c102 = readLogicalPx(CB_FB0_OFF, 72, 102)
        local c103 = readLogicalPx(CB_FB0_OFF, 72, 103)
        passed = (h97 == 6 and h100 == 6 and h101 == 0 and h105 == 0)
             and (c102 == 14 and c103 == 0)
        detail = string.format("hill=[97:%d,100:%d,101:%d,105:%d] preclip=[102:%d,103:%d]",
            h97, h100, h101, h105, c102, c103)

    elseif step == 4 then
        -- Mask 0 normal at base_gx=120 (lx=60..67), base_gy=80 (sy=160..167):
        --   Outside mask (lx=58, sy=160): Far #6
        local out_far = readLogicalPx(CB_FB0_OFF, 58, 160)
        --   Row 0 ($AA,$00 -> gy=80, sy=160/161): lx=60 sy=160(even)==0, sy=161(odd)==6; lx=65 sy=160==6
        local r0_ev   = readLogicalPx(CB_FB0_OFF, 60, 160)
        local r0_od   = readLogicalPx(CB_FB0_OFF, 60, 161)
        local r0_rhs  = readLogicalPx(CB_FB0_OFF, 65, 160)
        --   Row 1 ($55,$00 -> gy=81, sy=162/163): lx=60 sy=162(even)==6, sy=163(odd)==0
        local r1_ev   = readLogicalPx(CB_FB0_OFF, 60, 162)
        local r1_od   = readLogicalPx(CB_FB0_OFF, 60, 163)
        --   Row 2 ($FF,$FF -> gy=82, sy=164/165): left lx=61==0 (punched!), right lx=65==14 (Near OVER mask!)
        local r2_pun  = readLogicalPx(CB_FB0_OFF, 61, 164)
        local r2_near = readLogicalPx(CB_FB0_OFF, 65, 164)
        local r2_no   = readLogicalPx(CB_FB0_OFF, 65, 165)
        --   Row 3 ($00,$FF -> gy=83, sy=166/167): left lx=61==6, right lx=65==0
        local r3_lhs  = readLogicalPx(CB_FB0_OFF, 61, 166)
        local r3_rhs  = readLogicalPx(CB_FB0_OFF, 65, 166)

        passed = (out_far == 6)
             and (r0_ev == 0 and r0_od == 6 and r0_rhs == 6)
             and (r1_ev == 6 and r1_od == 0)
             and (r2_pun == 0 and r2_near == 14 and r2_no == 14)
             and (r3_lhs == 6 and r3_rhs == 0)
        detail = string.format("out=%d r0=(%d,%d|r=%d) r1=(%d,%d) r2=(pun=%d,near=%d,%d) r3=(%d,%d)",
            out_far, r0_ev, r0_od, r0_rhs, r1_ev, r1_od, r2_pun, r2_near, r2_no, r3_lhs, r3_rhs)

    elseif step == 5 then
        -- Mask 0 HFLIP at base_gx=120 (lx=60..67), base_gy=80:
        --   Row 0 ($AA,$00 flipped -> $00 on left lx=60..63, EVEN-only punched on right lx=64..67!)
        local f0_lhs = readLogicalPx(CB_FB0_OFF, 61, 160)
        local f0_ev  = readLogicalPx(CB_FB0_OFF, 65, 160)
        local f0_od  = readLogicalPx(CB_FB0_OFF, 65, 161)
        --   Row 1 ($55,$00 flipped -> $00 on left lx=60..63, ODD-only punched on right lx=64..67!)
        local f1_ev  = readLogicalPx(CB_FB0_OFF, 65, 162)
        local f1_od  = readLogicalPx(CB_FB0_OFF, 65, 163)
        --   Row 3 ($00,$FF flipped -> $FF punched on left lx=60..63, $00 untouched on right lx=64..67!)
        local f3_lhs = readLogicalPx(CB_FB0_OFF, 61, 166)
        local f3_rhs = readLogicalPx(CB_FB0_OFF, 65, 166)

        passed = (f0_lhs == 6 and f0_ev == 0 and f0_od == 6)
             and (f1_ev == 6 and f1_od == 0)
             and (f3_lhs == 0 and f3_rhs == 6)
        detail = string.format("hflip: r0=(L:%d,R_ev:%d,R_od:%d) r1=(R_ev:%d,R_od:%d) r3=(L:%d,R:%d)",
            f0_lhs, f0_ev, f0_od, f1_ev, f1_od, f3_lhs, f3_rhs)

    elseif step == 6 then
        local dlo = emu.readWord(CB_OUT1_OFF + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(CB_OUT1_OFF + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(CB_OUT1_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(CB_OUT1_OFF + 0x0AE8, emu.memType.gsuWorkRam, false)
        local px0   = readLogicalPx(CB_FB1_OFF, 0,   81)
        local px127 = readLogicalPx(CB_FB1_OFF, 127, 81)
        passed = (dlo == 0xFFFF and dhi == 0xFFFF and cnt == 32 and spr == 2)
             and (px0 == 6 and px127 == 14)
        detail = string.format("dirty=%04X:%04X cnt=%d spr=%d px0=%d px127=%d",
            dhi, dlo, cnt, spr, px0, px127)

    elseif step == 7 then
        local dlo = emu.readWord(CB_OUT1_OFF + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(CB_OUT1_OFF + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(CB_OUT1_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(CB_OUT1_OFF + 0x0AE8, emu.memType.gsuWorkRam, false)
        local fid = emu.readWord(CB_OUT1_OFF + 0x0AE4, emu.memType.gsuWorkRam, false)
        local px0_erased   = readLogicalPx(CB_FB1_OFF, 0,   81)
        local px127_erased = readLogicalPx(CB_FB1_OFF, 127, 81)
        local px32_drawn   = readLogicalPx(CB_FB1_OFF, 32,  81)
        passed = (dlo == 0x0101 and dhi == 0x8000 and cnt == 3 and spr == 1 and fid == 11)
             and (px0_erased == 0 and px127_erased == 0 and px32_drawn == 6)
        detail = string.format("dirty=%04X:%04X(8000:0101) cnt=%d(3) erased=(%d,%d) col8=%d",
            dhi, dlo, cnt, px0_erased, px127_erased, px32_drawn)

    elseif step == 8 then
        local dlo = emu.readWord(CB_OUT1_OFF + 0x0AC0, emu.memType.gsuWorkRam, false)
        local dhi = emu.readWord(CB_OUT1_OFF + 0x0AC2, emu.memType.gsuWorkRam, false)
        local cnt = emu.readWord(CB_OUT1_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        passed = (dlo == 0x0100 and dhi == 0x0000 and cnt == 1)
        detail = string.format("dirty=%04X:%04X(0000:0100) cnt=%d(1)", dhi, dlo, cnt)

    elseif step == 9 then
        local st = emu.getState()
        local end_master_clock = st["masterClock"] or st["snes.masterClock"] or 0
        local master_cycles = end_master_clock - start_master_clock
        local ms_21mhz = master_cycles / 21477.272
        local cnt = emu.readWord(CB_OUT1_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        local spr = emu.readWord(CB_OUT1_OFF + 0x0AE8, emu.memType.gsuWorkRam, false)
        -- Budget check: <= 8.0 ms at 21.47 MHz (171,818 master cycles)
        passed = (spr == 24) and (cnt > 0 and cnt <= 24) and (master_cycles > 0 and ms_21mhz <= 8.0)
        detail = string.format("24 sprites + 10x16 Ferrari mask: %d cycles = %.2f ms @ 21.47 MHz (dirty_cols=%d)",
            master_cycles, ms_21mhz, cnt)
    end

    if passed then
        print(string.format("  [%d/%d] PASSED: %s", step, TOTAL_STEPS, step_names[step]))
        print(string.format("         Detail: %s", detail))
    else
        print(string.format("  [%d/%d] FAILED: %s", step, TOTAL_STEPS, step_names[step]))
        print(string.format("         Detail: %s", detail))
        fail_count = fail_count + 1
    end

    if step >= TOTAL_STEPS then
        stopped = true
        print("==================================================================")
        if fail_count == 0 then
            print(string.format("TEST PASSED: All %d cb_sprite_blit tests passed.", TOTAL_STEPS))
            emu.stop(0)
        else
            print(string.format("TEST FAILED: %d of %d tests failed.", fail_count, TOTAL_STEPS))
            emu.stop(1)
        end
        return
    end

    step = step + 1
end

emu.addMemoryCallback(onTestSetup, emu.callbackType.exec, 0x800000 + cpu_case_setup, 0x800000 + cpu_case_setup, emu.cpuType.snes)
emu.addMemoryCallback(onTestStop,  emu.callbackType.exec, 0x800000 + cpu_case_stop,  0x800000 + cpu_case_stop,  emu.cpuType.snes)
