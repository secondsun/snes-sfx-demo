-- test.lua — Mesen CE headless unit test for `cb_sprite_proj` (cb_sprite_project_world)
-- Covers:
--   1. Perspective projection (dst_w, dst_h, ground_y, screen_x/y, z_bucket, u_step/v_step,
--      ZOOM2, NO_WIDE, FAST_2Y, PRECLIPPED, HFLIP, CLIP_HILL strip when fb_valid=1)
--   2. 9-mode anchor alignment (left/center/right x top/center/bottom) + wide-road X offset
--   3. Visibility culling (z_half < 12, invalid desc, off-screen X, hill-crest clip_y) & compaction
--   4. In-place Q8.8 Z-advance, despawn (>= $FF00), near collision list ($70:B280) & crest FB ($70:B290)
--   5. Preserving pre-existing CbSpriteCmd entries (start_cnt = 3) & appending scenery cleanly

io.stdout:setvbuf("no")

cpu_case_setup = 0x8017
cpu_case_stop  = 0x804D

local CB_DESC_OFF       = 0x0200
local CB_OUT0_OFF       = 0x0600
local CB_CLIP_Y_OFF     = 0x1C00
local CB_QUEUE_OFF      = 0xA200
local CB_COLL_LIST_OFF  = 0xB280
local CB_CREST_FB_OFF   = 0xB290
local CB_RAW_SCEN_OFF   = 0xB400
local CB_ROAD_CX_OFF    = 0xC000
local CB_ROAD_SROW_OFF  = 0xC180
local CB_SCR_MAGIC_OFF  = 0xC552
local CB_ROAD_ZCLIP_OFF = 0xC600
local CB_SCR_ROAD0_OFF  = 0xCC00
local CB_SCR_ROADY_OFF  = 0xD400

local FLAG_HFLIP      = 0x0001
local FLAG_SHADOW     = 0x0002
local FLAG_CLIP_HILL  = 0x0004
local FLAG_ZOOM2      = 0x0008
local FLAG_FAST_2Y    = 0x0008
local FLAG_NO_WIDE    = 0x0010
local FLAG_PRECLIPPED = 0x0010
local FLAG_COLLIDABLE = 0x0020
local FLAG_ENABLED    = 0x0080

local function u16(v)
    if v < 0 then return v + 65536 end
    return v & 0xFFFF
end

local function s16(v)
    v = v & 0xFFFF
    if v >= 32768 then return v - 65536 end
    return v
end

local function wr16(off, val)
    emu.writeWord(off, u16(val), emu.memType.gsuWorkRam)
end

local function wr8(off, val)
    emu.write(off, val & 0xFF, emu.memType.gsuWorkRam)
end

local function rd16(off)
    return emu.readWord(off, emu.memType.gsuWorkRam)
end

local function clearDescAndEnv(horizon_y, road_cx_val, clip_y_val, crest_y, crest_row)
    for off = 0, 126, 2 do wr16(CB_DESC_OFF + off, 0) end
    wr16(CB_SCR_MAGIC_OFF, 0)                      -- Disable live CB_SCR_ROAD_Y cache for fallback cases
    wr16(CB_DESC_OFF + 0x2C, horizon_y)           -- horizon_y
    wr16(CB_OUT0_OFF + 0x0AEA, horizon_y)         -- CB_OUT0::horizon_y
    for y = 0, 175 do
        wr16(CB_ROAD_CX_OFF + y * 2, road_cx_val)
        wr8(CB_CLIP_Y_OFF + y, clip_y_val)
        if crest_y and y >= crest_y then
            wr8(CB_ROAD_SROW_OFF + y, crest_row)
        else
            wr8(CB_ROAD_SROW_OFF + y, 0xFF)
        end
    end
    for off = 0, 14, 2 do wr16(CB_COLL_LIST_OFF + off, 0) end
    for off = 0, 6, 2 do wr16(CB_CREST_FB_OFF + off, 0) end
    for i = 0, 15 do
        local base = CB_RAW_SCEN_OFF + i * 16
        for off = 0, 14, 2 do wr16(base + off, 0) end
    end
end

local function writeWorldSprite(idx, desc_id, xw, yw, z_half, flags, draw_props, z_val, bumped)
    local base = CB_RAW_SCEN_OFF + idx * 16
    wr16(base + 0x00, desc_id)
    wr16(base + 0x02, xw)
    wr16(base + 0x04, yw)
    wr16(base + 0x06, z_half)
    wr16(base + 0x08, flags)
    wr16(base + 0x0A, draw_props)
    wr16(base + 0x0C, z_val or (z_half * 256))
    wr16(base + 0x0E, bumped or 0)
end

local function readCmd(idx)
    local b = CB_QUEUE_OFF + idx * 32
    return {
        z_bucket    = rd16(b + 0x02),
        screen_x    = s16(rd16(b + 0x04)),
        screen_y    = s16(rd16(b + 0x06)),
        dst_w       = rd16(b + 0x08),
        dst_h       = rd16(b + 0x0A),
        src_bank    = rd16(b + 0x0C),
        src_addr    = rd16(b + 0x0E),
        src_w       = rd16(b + 0x10),
        src_h       = rd16(b + 0x12),
        u_step      = rd16(b + 0x14),
        v_step      = rd16(b + 0x16),
        flags       = rd16(b + 0x18),
        clip_bottom = rd16(b + 0x1A),
    }
end

local step = 1
local fail_count = 0
local stopped = false
local TOTAL_STEPS = 6

local function assertEq(label, got, exp)
    if got ~= exp then
        print(string.format("  FAIL: %s (got=%s, exp=%s)", label, tostring(got), tostring(exp)))
        fail_count = fail_count + 1
    end
end

local function assertNear(label, got, exp, tol)
    if math.abs(got - exp) > tol then
        print(string.format("  FAIL: %s (got=%d, exp=%d +/- %d)", label, got, exp, tol))
        fail_count = fail_count + 1
    end
end

function onTestSetup(address, value)
    if stopped then return end
    if step == 1 then
        print("==================================================================")
        print(" Starting cb_sprite_proj Unit Test Suite (Bank $03 / FX3 --Werror)")
        print("==================================================================")
        -- Case 1: Perspective projection + ZOOM2 + FAST_2Y + PRECLIPPED + u_step/v_step
        clearDescAndEnv(104, 140, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x0C, 0)    -- sprite_count = 0
        wr16(CB_DESC_OFF + 0x1C, 2)    -- raw_scenery_cnt = 2
        wr16(CB_DESC_OFF + 0x1E, 0)    -- scenery_z_speed = 0 (static)
        wr16(CB_DESC_OFF + 0x28, 0xD4) -- road_width = $D4 (rw_half = 106)
        -- [0]: Palm (88x167), z_half=128 (zb=127), xw=-60, yw=0, HFLIP|CLIP_HILL, bot-center (8)
        writeWorldSprite(0, 0, -60, 0, 128, FLAG_HFLIP | FLAG_CLIP_HILL, 8)
        -- [1]: Banner (240x60), z_half=64 (zb=191 -> FAST_2Y!), xw=0, yw=48, ZOOM2|NO_WIDE, bot-center (8)
        writeWorldSprite(1, 1, 0, 48, 64, FLAG_ZOOM2 | FLAG_NO_WIDE, 8)
    elseif step == 2 then
        -- Case 2: 9-mode anchors (Left+Top=5, Right+Bottom=10, Center+Center=0) with road_cx=128
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x0C, 0)
        wr16(CB_DESC_OFF + 0x1C, 3)
        wr16(CB_DESC_OFF + 0x1E, 0)
        wr16(CB_DESC_OFF + 0x28, 0)
        -- Spectator (32x64) at z_half=128 (z_w=100) -> dst_w=12, dst_h=50, ground_y=139, logical_cx=64
        writeWorldSprite(0, 2, 0, 0, 128, 0, 5)  -- Left ($01) + Top ($04)    -> lx=64, y=139
        writeWorldSprite(1, 2, 0, 0, 128, 0, 10) -- Right ($02) + Bot ($08)   -> lx=52, y=89
        writeWorldSprite(2, 2, 0, 0, 128, 0, 0)  -- Center ($00) + Ctr ($00)  -> lx=58, y=114
    elseif step == 3 then
        -- Case 3: Culling & Compaction (4 culled, 2 surviving -> compacted to [0..1])
        clearDescAndEnv(104, 128, 176, 104, 2)
        -- Set clip_y[138] = 85 (foot_y = screen_y + dst_h - 1 = 89 + 50 - 1 = 138) so slot 3 is occluded!
        wr8(CB_CLIP_Y_OFF + 138, 85)
        wr16(CB_DESC_OFF + 0x0C, 0)
        wr16(CB_DESC_OFF + 0x1C, 6)
        wr16(CB_DESC_OFF + 0x1E, 0)
        writeWorldSprite(0, 2, 0, 0, 8,   0, 8)  -- CULLED: z_half < 12
        writeWorldSprite(1, 3, 0, 0, 128, 0, 8)  -- CULLED: desc 3 has 0x0 size
        writeWorldSprite(2, 2, 0, 0, 100, 0, 8)  -- SURVIVES [0]: ground_y=131 (clip_y=176), visible
        writeWorldSprite(3, 2, 0, 0, 128, FLAG_CLIP_HILL, 8) -- CULLED: ground_y=139, screen_y=107 >= clip_y[139]=100
        writeWorldSprite(4, 2, 600, 0, 200, 0, 8)-- CULLED: far off-screen right (lx >= 128)
        writeWorldSprite(5, 0, 0, 0, 100, 0, 8)  -- SURVIVES [1]: palm at z_half=100, visible
    elseif step == 4 then
        -- Case 4: In-place Z-advance, despawn (>= $FF00), near collision list & crest feedback
        clearDescAndEnv(104, 128, 176, 96, 40)
        wr16(CB_DESC_OFF + 0x0C, 0)
        wr16(CB_DESC_OFF + 0x1C, 3)
        wr16(CB_DESC_OFF + 0x1E, 160) -- scenery_z_speed = 160
        -- [0]: normal advance (z_val=$4000, z_half=64 -> dz=(160*64)>>4 = 640 = $0280 -> $4280, z_half=66)
        writeWorldSprite(0, 2, -80, 0, 64,  FLAG_COLLIDABLE, 8, 0x4000, 0)
        -- [1]: near collidable (z_val=$E000, z_half=224 -> dz=(160*224)>>4 = 2240 = $08C0 -> $E8C0, z_half=232 -> in [222..247]!)
        writeWorldSprite(1, 2,  40, 0, 224, FLAG_COLLIDABLE, 8, 0xE000, 0)
        -- [2]: despawn (z_val=$F800, z_half=248 -> dz=2480 -> wraps >= $FF00 -> despawns to 0!)
        writeWorldSprite(2, 2, -40, 0, 248, FLAG_COLLIDABLE, 8, 0xF800, 0)
    elseif step == 5 then
        -- Case 5: Append after pre-existing sprite_count = 3 (must not overwrite [0..2])
        clearDescAndEnv(104, 128, 176, 104, 2)
        for i = 0, 2 do
            wr16(CB_QUEUE_OFF + i * 32 + 0x02, 0x00A0 + i)
            wr16(CB_QUEUE_OFF + i * 32 + 0x0E, 0xBEE0 + i)
        end
        wr16(CB_DESC_OFF + 0x0C, 3) -- start_cnt = 3
        wr16(CB_DESC_OFF + 0x1C, 1) -- raw_scenery_cnt = 1
        wr16(CB_DESC_OFF + 0x1E, 0)
        writeWorldSprite(0, 2, 0, 0, 128, 0, 8)
    elseif step == 6 then
        -- Case 6: Live hill-curved CB_SCR_ROAD_Y + CB_ROAD_Z_CLIP_Y + CB_SCR_ROAD0_H ($CB77)
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_SCR_MAGIC_OFF, 0xCB77)
        wr16(CB_DESC_OFF + 0x0C, 0)
        wr16(CB_DESC_OFF + 0x1C, 2)
        wr16(CB_DESC_OFF + 0x1E, 0)
        wr16(CB_DESC_OFF + 0x28, 0)
        -- z_half=128 -> y_bg2=(128*7)>>3=112 -> ROAD0_H[112*2] at +112*4: set r0_h = -20 -> road_cx = 148 -> lx = 74
        -- ROAD_Y[128*2] at +128*4: set road_y = 60*16 = 960 -> ground_y = 176 - 60 = 116; Spectator dst_h=50 -> sy = 66
        wr16(CB_SCR_ROAD0_OFF + 112 * 4, -20)
        wr16(CB_SCR_ROADY_OFF + 128 * 4, 60 * 16)
        wr8(CB_ROAD_ZCLIP_OFF + 128, 176)
        -- z_half=64 (far behind crest): road_y = 50*16 -> ground_y = 126, Spectator dst_h=25 -> sy = 101 >= z_clip_y[64]=95 -> CULLED!
        wr16(CB_SCR_ROAD0_OFF + 56 * 4, 0)
        wr16(CB_SCR_ROADY_OFF + 64 * 4, 50 * 16)
        wr8(CB_ROAD_ZCLIP_OFF + 64, 95)
        writeWorldSprite(0, 2, 0, 0, 128, FLAG_CLIP_HILL, 8) -- SURVIVES: lx=74-6=68, sy=66, clip_bottom=176
        writeWorldSprite(1, 2, 0, 0, 64,  FLAG_CLIP_HILL, 8) -- CULLED behind hill crest (sy=101 >= clip=95)
    end
end

function onTestStop(address, value)
    if stopped then return end
    local before_fails = fail_count

    if step == 1 then
        print("[Case 1] Perspective Projection, ZOOM2, FAST_2Y, PRECLIPPED & u_step/v_step")
        assertEq("sprite_count", rd16(CB_DESC_OFF + 0x0C), 2)
        local c0 = readCmd(0)
        assertEq("c0.z_bucket", c0.z_bucket, 127)
        assertEq("c0.src_bank", c0.src_bank, 0x48)
        assertEq("c0.src_addr", c0.src_addr, 0x1000)
        assertEq("c0.src_w", c0.src_w, 88)
        assertEq("c0.src_h", c0.src_h, 167)
        assertEq("c0.dst_w", c0.dst_w, 34)       -- (88*100)>>8 = 34
        assertEq("c0.dst_h", c0.dst_h, 130)      -- (167*100)>>7 = 130
        assertEq("c0.screen_y", c0.screen_y, 9)  -- ground_y = 139; 139 - 130 = 9 (<24 -> clipped!)
        assertEq("c0.screen_x (xw<0 untouched)", c0.screen_x, 41)
        assertEq("c0.flags", c0.flags, FLAG_ENABLED | FLAG_HFLIP)
        assertNear("c0.u_step", c0.u_step, 662, 6)  -- 88/34 = 2.588 -> ~662
        assertNear("c0.v_step", c0.v_step, 328, 6)  -- 167/130 = 1.285 -> ~328

        local c1 = readCmd(1)
        assertEq("c1.z_bucket", c1.z_bucket, 191)
        assertEq("c1.dst_w (ZOOM2)", c1.dst_w, 23)  -- (240*25)>>8 = 23
        assertEq("c1.dst_h (ZOOM2)", c1.dst_h, 11)  -- (60*25)>>7 = 11
        -- ground_y = 121; elev = (48*50)>>7 = 18; screen_y = 121-18-11 = 92
        assertEq("c1.screen_y (elev)", c1.screen_y, 92)
        -- NO_WIDE -> xw=0 -> road_cx[121]=140 -> lx=70 -> center: 70 - (23>>1) = 59
        assertEq("c1.screen_x (NO_WIDE)", c1.screen_x, 59)
        assertEq("c1.flags (FAST_2Y|PRECLIPPED)", c1.flags, FLAG_ENABLED | FLAG_FAST_2Y | FLAG_PRECLIPPED)
    elseif step == 2 then
        print("[Case 2] 9-Mode Anchor Modes (Left+Top, Right+Bot, Center+Center)")
        assertEq("sprite_count", rd16(CB_DESC_OFF + 0x0C), 3)
        local c0 = readCmd(0)
        assertEq("left+top screen_x", c0.screen_x, 64)
        assertEq("left+top screen_y", c0.screen_y, 139)
        local c1 = readCmd(1)
        assertEq("right+bot screen_x", c1.screen_x, 52)
        assertEq("right+bot screen_y", c1.screen_y, 89)
        local c2 = readCmd(2)
        assertEq("ctr+ctr screen_x", c2.screen_x, 58)
        assertEq("ctr+ctr screen_y", c2.screen_y, 114)
    elseif step == 3 then
        print("[Case 3] Visibility Culling (z<12, 0x0, clip_y, offscreen X) & Compaction")
        assertEq("compacted sprite_count", rd16(CB_DESC_OFF + 0x0C), 2)
        local c0 = readCmd(0)
        local c1 = readCmd(1)
        assertEq("survivor[0].src_addr (desc 2)", c0.src_addr, 0x3000)
        assertEq("survivor[1].src_addr (desc 0)", c1.src_addr, 0x1000)
    elseif step == 4 then
        print("[Case 4] In-Place Q8.8 Z-Advance, Despawn, Collision List & Crest Feedback")
        -- Slot 0: z_val = $4000 + $0280 = $4280 -> z_half = 66
        assertEq("slot0 z_val",  rd16(CB_RAW_SCEN_OFF + 0 * 16 + 0x0C), 0x4280)
        assertEq("slot0 z_half", rd16(CB_RAW_SCEN_OFF + 0 * 16 + 0x06), 66)
        -- Slot 1: z_val = $E000 + $08C0 = $E8C0 -> z_half = 232 (collidable!)
        assertEq("slot1 z_val",  rd16(CB_RAW_SCEN_OFF + 1 * 16 + 0x0C), 0xE8C0)
        assertEq("slot1 z_half", rd16(CB_RAW_SCEN_OFF + 1 * 16 + 0x06), 232)
        -- Slot 2: despawned -> z_val = 0, z_half = 0
        assertEq("slot2 despawn z_val",  rd16(CB_RAW_SCEN_OFF + 2 * 16 + 0x0C), 0)
        assertEq("slot2 despawn z_half", rd16(CB_RAW_SCEN_OFF + 2 * 16 + 0x06), 0)
        -- Collision candidate list at $70:B280: count=1, entry[0]=slot 1 byte offset = 16
        assertEq("coll_cnt", rd16(CB_COLL_LIST_OFF + 0), 1)
        assertEq("coll[0] slot_off", rd16(CB_COLL_LIST_OFF + 2), 16)
        -- Crest feedback at $70:B290: crest_top=96, crest_row=40, fb_valid=1
        assertEq("crest_top", rd16(CB_CREST_FB_OFF + 0), 96)
        assertEq("crest_row", rd16(CB_CREST_FB_OFF + 2), 40)
        assertEq("fb_valid",  rd16(CB_CREST_FB_OFF + 4), 1)
    elseif step == 5 then
        print("[Case 5] Queue Append Preservation (start_cnt = 3)")
        assertEq("total sprite_count", rd16(CB_DESC_OFF + 0x0C), 4)
        for i = 0, 2 do
            assertEq("preserved["..i.."].z_bucket", rd16(CB_QUEUE_OFF + i * 32 + 0x02), 0x00A0 + i)
            assertEq("preserved["..i.."].src_addr", rd16(CB_QUEUE_OFF + i * 32 + 0x0E), 0xBEE0 + i)
        end
        local c3 = readCmd(3)
        assertEq("appended[3].src_addr", c3.src_addr, 0x3000)
        assertEq("appended[3].z_bucket", c3.z_bucket, 127)
    elseif step == 6 then
        print("[Case 6] Live CB_SCR_ROAD_Y + CB_ROAD_Z_CLIP_Y + CB_SCR_ROAD0_H ($CB77)")
        assertEq("live sprite_count (1 culled behind crest)", rd16(CB_DESC_OFF + 0x0C), 1)
        local c0 = readCmd(0)
        assertEq("live c0.screen_y (176-60-50)", c0.screen_y, 66)
        assertEq("live c0.screen_x (148/2 - 6)", c0.screen_x, 68)
        assertEq("live c0.clip_bottom", c0.clip_bottom, 176)
    end

    if fail_count == before_fails then
        print(string.format("  -> PASS (Step %d/%d)", step, TOTAL_STEPS))
    end

    step = step + 1
    if step > TOTAL_STEPS then
        stopped = true
        print("==================================================================")
        if fail_count == 0 then
            print(string.format("TEST PASSED: All %d cb_sprite_proj tests passed.", TOTAL_STEPS))
            emu.stop(0)
        else
            print(string.format("TEST FAILED: %d assertion failures.", fail_count))
            emu.stop(1)
        end
    end
end

emu.addMemoryCallback(onTestSetup, emu.callbackType.exec, 0x800000 + cpu_case_setup, 0x800000 + cpu_case_setup, emu.cpuType.snes)
emu.addMemoryCallback(onTestStop,  emu.callbackType.exec, 0x800000 + cpu_case_stop,  0x800000 + cpu_case_stop,  emu.cpuType.snes)
