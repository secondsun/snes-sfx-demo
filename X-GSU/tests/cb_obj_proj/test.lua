-- test.lua — Mesen CE headless unit test for `cb_obj_proj` (cb_obj_project_traffic)
-- Covers:
--   1. 3 active vehicles at depths z_half = 40, 140, 90 -> nearest-first depth sort
--      (z_bucket = 115, 165, 215), accurate dst_w/dst_h/u_step/v_step/sx/sy/punch,
--      non-overlapping OBJ arena (arena_x, arena_y), obj_veh_count == 3,
--      obj_tile_rows == 4, and exact CbObjOamOut mirror at $70:F200!
--   2. Hill-crest clip_y[ground_y] clipping -> dst_h/h clipped while v_step uses
--      UNCLIPPED dst_h (no vertical squash!), and fully occluded car is culled!
--   3. Offscreen horizontal culls (sx >= 256, sx+w <= 0), inactive (z_half < 4),
--      and invalid 0x0 descriptor -> obj_veh_count == 0, obj_tile_rows == 0!
--   4. raw_cnt == 0 fast early exit -> obj_veh_count == 0, obj_tile_rows == 0!
--   5. Road 1 split anchor (road_side == 1 via $70:D000 road1_h) + 6-car peak
--      depth-sort & non-overlapping OBJ arena pack!

io.stdout:setvbuf("no")

cpu_case_setup = 0x8017
cpu_case_stop  = 0x804D

local CB_DESC_OFF         = 0x0200
local CB_OUT0_OFF         = 0x0600
local CB_CLIP_Y_OFF       = 0x1C00
local CB_ROAD_CX_OFF      = 0xC000
local CB_ROAD_SROW_OFF    = 0xC180
local CB_Y_MAGIC_OFF      = 0xC552
local CB_ROAD_Z_CLIP_OFF  = 0xC600
local CB_SCR_ROAD0_H_OFF  = 0xCC00
local CB_SCR_ROAD1_H_OFF  = 0xD000
local CB_SCR_ROAD_Y_OFF   = 0xD400
local CB_OBJ_QUEUE_OFF    = 0xF000
local CB_RAW_TRAFFIC_OFF  = 0xF100
local CB_OBJ_OAM_OUT_OFF  = 0xF200

local FLAG_HFLIP   = 0x0001
local FLAG_ENABLED = 0x0080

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
    wr16(CB_DESC_OFF + 0x2C, horizon_y)
    wr16(CB_OUT0_OFF + 0x0AEA, horizon_y)
    for y = 0, 175 do
        wr16(CB_ROAD_CX_OFF + y * 2, road_cx_val)
        wr8(CB_CLIP_Y_OFF + y, clip_y_val)
        if crest_y and y >= crest_y then
            wr8(CB_ROAD_SROW_OFF + y, crest_row)
        else
            wr8(CB_ROAD_SROW_OFF + y, 0xFF)
        end
    end
    wr16(CB_Y_MAGIC_OFF, 0) -- default to linear unit-test fallback unless Case 8 enables live road_y
    for off = 0, 254, 2 do wr16(CB_OBJ_QUEUE_OFF + off, 0) end
    for off = 0, 126, 2 do wr16(CB_RAW_TRAFFIC_OFF + off, 0) end
    for off = 0, 126, 2 do wr16(CB_OBJ_OAM_OUT_OFF + off, 0) end
end

local function writeRawTraffic(idx, desc_id, xw, z_half, flags, pal_idx, veh_type, road_side)
    local b = CB_RAW_TRAFFIC_OFF + idx * 16
    wr16(b + 0x00, desc_id)
    wr16(b + 0x02, xw)
    wr16(b + 0x04, z_half)
    wr16(b + 0x06, flags or 0)
    wr16(b + 0x08, pal_idx or 0)
    wr16(b + 0x0A, veh_type or 0)
    wr16(b + 0x0C, road_side or 0)
    wr16(b + 0x0E, 0)
end

local function readVehCmd(idx)
    local b = CB_OBJ_QUEUE_OFF + idx * 32
    return {
        arena_x   = rd16(b + 0x00),
        arena_y   = rd16(b + 0x02),
        dst_w     = rd16(b + 0x04),
        dst_h     = rd16(b + 0x06),
        src_bank  = rd16(b + 0x08),
        src_addr  = rd16(b + 0x0A),
        src_w     = rd16(b + 0x0C),
        src_h     = rd16(b + 0x0E),
        u_step    = rd16(b + 0x10),
        v_step    = rd16(b + 0x12),
        flags     = rd16(b + 0x14),
        z_bucket  = rd16(b + 0x16),
        screen_lx = s16(rd16(b + 0x18)),
        screen_y  = s16(rd16(b + 0x1A)),
        punch_lw  = rd16(b + 0x1C),
    }
end

local function readOamOut(idx)
    local b = CB_OBJ_OAM_OUT_OFF + idx * 16
    return {
        sx       = s16(rd16(b + 0x00)),
        sy       = s16(rd16(b + 0x02)),
        w        = rd16(b + 0x04),
        h        = rd16(b + 0x06),
        z_bucket = rd16(b + 0x08),
        tile_off = rd16(b + 0x0A),
        pal_idx  = rd16(b + 0x0C),
        veh_type = rd16(b + 0x0E),
    }
end

local step = 1
local fail_count = 0
local stopped = false
local TOTAL_STEPS = 8
local t_start_mc = 0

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

local function assertNoArenaOverlap(count)
    local occ = {}
    for i = 0, count - 1 do
        local c = readVehCmd(i)
        local o = readOamOut(i)
        assertEq("arena_x%8==0["..i.."]", c.arena_x % 8, 0)
        assertEq("arena_y%8==0["..i.."]", c.arena_y % 8, 0)
        local tx = math.floor(c.arena_x / 8)
        local ty = math.floor(c.arena_y / 8)
        local tw = math.floor((c.dst_w + 7) / 8)
        local th = math.floor((c.dst_h + 7) / 8)
        assertEq("oam.tile_off["..i.."]", o.tile_off, (ty * 16) + tx)
        if tx + tw > 16 or ty + th > 5 then
            print(string.format("  FAIL: arena bounds[%d] tx=%d tw=%d ty=%d th=%d", i, tx, tw, ty, th))
            fail_count = fail_count + 1
        end
        for dy = 0, th - 1 do
            for dx = 0, tw - 1 do
                local key = (ty + dy) * 16 + (tx + dx)
                if occ[key] then
                    print(string.format("  FAIL: arena overlap at tile %d between car %d and car %d", key, occ[key], i))
                    fail_count = fail_count + 1
                end
                occ[key] = i
            end
        end
    end
end

function onTestSetup(address, value)
    if stopped then return end
    if step == 1 then
        print("==================================================================")
        print(" Starting cb_obj_proj Unit Test Suite (Bank $03 / FX3 --Werror)")
        print("==================================================================")
        -- Case 1: 3 active vehicles at depths z_half = 40, 140, 90 (out-of-order!)
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x5C, 3) -- CB_DESC_RAW_TRAFFIC_CNT = 3
        writeRawTraffic(0, 0, -40,  40, FLAG_HFLIP, 11, 5, 0) -- Porsche, z_bucket=215
        writeRawTraffic(1, 2,  60, 140, 0,           7, 4, 0) -- Corvette, z_bucket=115
        writeRawTraffic(2, 1,   0,  90, 0,           3, 2, 0) -- Beetle, z_bucket=165
    elseif step == 2 then
        -- Case 2: Hill-crest clip_y[ground_y] clipping & full occlusion cull
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr8(CB_CLIP_Y_OFF + 142, 126) -- Car 0: ground_y=142, sy=109, dst_h=33 -> vis_h=17!
        wr8(CB_CLIP_Y_OFF + 128, 100) -- Car 1: ground_y=128, sy=103 >= clip=100 -> CULLED!
        wr16(CB_DESC_OFF + 0x5C, 2)
        writeRawTraffic(0, 2, 0, 140, 0, 7, 4, 0)
        writeRawTraffic(1, 1, 0,  90, 0, 3, 2, 0)
    elseif step == 3 then
        -- Case 3: Offscreen horizontal culls + inactive (z<4) + invalid 0x0 desc
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x5C, 4)
        writeRawTraffic(0, 0,    0,   2, 0, 0, 0, 0) -- CULLED: z_half < 4
        writeRawTraffic(1, 2,  500, 140, 0, 0, 0, 0) -- CULLED: sx >= 256
        writeRawTraffic(2, 2, -500, 140, 0, 0, 0, 0) -- CULLED: sx + dst_w <= 0
        writeRawTraffic(3, 3,    0, 100, 0, 0, 0, 0) -- CULLED: 0x0 descriptor
    elseif step == 4 then
        -- Case 4: raw_cnt == 0 (with stale non-zero counts pre-seeded)
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x18, 5) -- stale obj_veh_count
        wr16(CB_DESC_OFF + 0x1A, 4) -- stale obj_tile_rows
        wr16(CB_DESC_OFF + 0x5C, 0) -- raw_cnt = 0
        writeRawTraffic(0, 2, 0, 140, 0, 7, 4, 0)
    elseif step == 5 then
        -- Case 5: road_side == 1 split anchor ($70:D000 road1_h) + 6-car peak pack
        clearDescAndEnv(104, 128, 176, 104, 160) -- scan_rows=160 -> y_bg2=140 -> off=560
        -- Note: crest_row=160 would trigger crest occlusion for z<160, so set scan_rows[104]=2 (flat)
        -- and scan_rows[128]=160 for ground_y=128 (car at z_half=90)!
        wr8(CB_ROAD_SROW_OFF + 104, 2)
        wr8(CB_ROAD_SROW_OFF + 128, 160)
        wr16(CB_SCR_ROAD1_H_OFF + 140 * 4, -80) -- r1_cx = 128 - (-80) = 208!
        wr16(CB_DESC_OFF + 0x5C, 6)
        writeRawTraffic(0, 1,   0,  90, 0,          2, 2, 1) -- road_side=1 -> sx = 208 - 16 = 192!
        writeRawTraffic(1, 0, -60, 100, FLAG_HFLIP, 5, 5, 0) -- nearest (zb=155)
        writeRawTraffic(2, 2,  40,  64, 0,          4, 4, 0) -- zb=191
        writeRawTraffic(3, 0, -20,  42, 0,          1, 0, 0) -- zb=213
        writeRawTraffic(4, 1,  80,  34, 0,          3, 1, 0) -- zb=221
        writeRawTraffic(5, 0, -80,  22, 0,          6, 3, 0) -- farthest (zb=233)
    elseif step == 6 then
        -- Case 6: 8-car peak stress test (realistic near/mid/far mix, all 8 fit in 5 rows!)
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x5C, 8)
        writeRawTraffic(0, 0, -96,  14, 0,          0, 5, 0)
        writeRawTraffic(1, 1,  96,  22, FLAG_HFLIP, 1, 1, 0)
        writeRawTraffic(2, 2, -64,  30, 0,          2, 2, 0)
        writeRawTraffic(3, 0,  64,  40, FLAG_HFLIP, 3, 3, 0)
        writeRawTraffic(4, 1, -32,  52, 0,          4, 4, 0)
        writeRawTraffic(5, 2,  32,  68, FLAG_HFLIP, 5, 5, 0)
        writeRawTraffic(6, 0, -48,  84, 0,          6, 3, 0)
        writeRawTraffic(7, 1,  48, 104, FLAG_HFLIP, 7, 1, 0)
    elseif step == 7 then
        -- Case 7: Arena overflow graceful skip (8 large close cars -> partial fit, smaller far cars still pack!)
        clearDescAndEnv(104, 128, 176, 104, 2)
        wr16(CB_DESC_OFF + 0x5C, 8)
        writeRawTraffic(0, 0, -96,  30, 0,          0, 0, 0)
        writeRawTraffic(1, 1,  96,  45, FLAG_HFLIP, 1, 1, 0)
        writeRawTraffic(2, 2, -64,  60, 0,          2, 2, 0)
        writeRawTraffic(3, 0,  64,  75, FLAG_HFLIP, 3, 3, 0)
        writeRawTraffic(4, 1, -32,  95, 0,          4, 4, 0)
        writeRawTraffic(5, 2,  32, 115, FLAG_HFLIP, 5, 5, 0)
        writeRawTraffic(6, 0, -48, 135, 0,          6, 0, 0)
        writeRawTraffic(7, 1,  48, 155, FLAG_HFLIP, 7, 1, 0)
    elseif step == 8 then
        -- Case 8: Live CB_SCR_ROAD_Y + CB_ROAD_Z_CLIP_Y hill-crest clipping & distant curve X
        clearDescAndEnv(160, 128, 176, 140, 120)
        wr16(CB_Y_MAGIC_OFF, 0xCB77) -- enable live road_y / z_clip_y / road0_h path
        wr16(CB_DESC_OFF + 0x26, 1)  -- road_ctrl = CB_ROAD_R0
        for z = 0, 255 do wr8(CB_ROAD_Z_CLIP_OFF + z, 176) end
        -- Car 0 (z=140, in front of crest): road_y=32<<4 -> gy=144, z_clip=176 (unclipped!), road0_h=-20 -> cx=148
        wr16(CB_SCR_ROAD_Y_OFF + (140 * 2) * 2, 32 << 4)
        wr8(CB_ROAD_Z_CLIP_OFF + 140, 176)
        local ybg0 = (140 * 7) >> 3
        wr16(CB_SCR_ROAD0_H_OFF + ybg0 * 4, -20)
        -- Car 1 (z=90, peeking over hill crest at Y=140): road_y=28<<4 -> gy=148, sy=148-25=123, z_clip=140 -> vis_h=17!
        wr16(CB_SCR_ROAD_Y_OFF + (90 * 2) * 2, 28 << 4)
        wr8(CB_ROAD_Z_CLIP_OFF + 90, 140)
        local ybg1 = (90 * 7) >> 3
        wr16(CB_SCR_ROAD0_H_OFF + ybg1 * 4, 30) -- cx = 128 - 30 = 98
        -- Car 2 (z=40, deep in valley behind crest at Y=140): road_y=16<<4 -> gy=160, sy=160-7=153 >= 140 -> CULLED!
        wr16(CB_SCR_ROAD_Y_OFF + (40 * 2) * 2, 16 << 4)
        wr8(CB_ROAD_Z_CLIP_OFF + 40, 140)
        wr16(CB_DESC_OFF + 0x5C, 3)
        writeRawTraffic(0, 2, 0, 140, 0, 7, 4, 0) -- Corvette 64x33 @ gy=144, sy=111, cx=148 -> sx=116
        writeRawTraffic(1, 1, 0,  90, 0, 3, 2, 0) -- Beetle   32x25 @ gy=148, sy=123, vis_h=17, cx=98 -> sx=82
        writeRawTraffic(2, 0, 0,  40, 0, 5, 5, 0) -- Porsche  11x7  @ gy=160, sy=153 >= 140 -> CULLED!
    end
    t_start_mc = emu.getState().masterClock
end

function onTestStop(address, value)
    if stopped then return end
    local dt_mc = emu.getState().masterClock - t_start_mc
    local dt_ms = dt_mc / 21477.272
    local before_fails = fail_count

    if step == 1 then
        print("[Case 1] 3 Cars (z=40,140,90): Nearest-First Sort, CannonBall Zoom Scale, Arena Pack & OAM Mirror")
        assertEq("obj_veh_count", rd16(CB_DESC_OFF + 0x18), 3)
        assertEq("obj_tile_rows", rd16(CB_DESC_OFF + 0x1A), 5)

        -- Sorted [0]: Corvette (z_half=140, z_bucket=115, 64x33)
        local c0, o0 = readVehCmd(0), readOamOut(0)
        assertEq("c0.z_bucket", c0.z_bucket, 115)
        assertEq("c0.src_bank", c0.src_bank, 0x48)
        assertEq("c0.src_addr", c0.src_addr, 0x3000)
        assertEq("c0.src_w", c0.src_w, 96)
        assertEq("c0.src_h", c0.src_h, 48)
        assertEq("c0.dst_w", c0.dst_w, 64)
        assertEq("c0.dst_h", c0.dst_h, 33)
        assertEq("c0.screen_y", c0.screen_y, 109)
        assertEq("c0.screen_lx", c0.screen_lx, 61) -- 122 >> 1 = 61
        assertEq("c0.punch_lw", c0.punch_lw, 32)   -- (64+1)>>1 = 32
        assertEq("c0.flags", c0.flags, FLAG_ENABLED)
        assertNear("c0.u_step", c0.u_step, 384, 4)
        assertNear("c0.v_step", c0.v_step, 372, 4)
        assertEq("o0.sx", o0.sx, 122)
        assertEq("o0.sy", o0.sy, 109)
        assertEq("o0.w", o0.w, 64)
        assertEq("o0.h", o0.h, 33)
        assertEq("o0.z_bucket", o0.z_bucket, 115)
        assertEq("o0.pal_idx", o0.pal_idx, 7)
        assertEq("o0.veh_type", o0.veh_type, 4)

        -- Sorted [1]: Beetle (z_half=90, z_bucket=165, 32x25)
        local c1, o1 = readVehCmd(1), readOamOut(1)
        assertEq("c1.z_bucket", c1.z_bucket, 165)
        assertEq("c1.dst_w", c1.dst_w, 32)
        assertEq("c1.dst_h", c1.dst_h, 25)
        assertEq("c1.screen_y", c1.screen_y, 103)
        assertNear("c1.u_step", c1.u_step, 576, 6)
        assertNear("c1.v_step", c1.v_step, 573, 6)
        assertEq("o1.sx", o1.sx, 112)
        assertEq("o1.sy", o1.sy, 103)
        assertEq("o1.pal_idx", o1.pal_idx, 3)
        assertEq("o1.veh_type", o1.veh_type, 2)

        -- Sorted [2]: Porsche (z_half=40, z_bucket=215, 11x7 sub-8px far scale, HFLIP)
        local c2, o2 = readVehCmd(2), readOamOut(2)
        assertEq("c2.z_bucket", c2.z_bucket, 215)
        assertEq("c2.dst_w", c2.dst_w, 11)
        assertEq("c2.dst_h", c2.dst_h, 7)
        assertEq("c2.flags", c2.flags, FLAG_ENABLED | FLAG_HFLIP)
        assertNear("c2.u_step", c2.u_step, 1861, 8)
        assertNear("c2.v_step", c2.v_step, 1755, 8)
        assertEq("o2.sx", o2.sx, 118)
        assertEq("o2.sy", o2.sy, 108)
        assertEq("o2.pal_idx", o2.pal_idx, 11)
        assertEq("o2.veh_type", o2.veh_type, 5)

        assertNoArenaOverlap(3)
    elseif step == 2 then
        print("[Case 2] Hill-Crest clip_y[ground_y] Partial Clip (Unclipped v_step) & Full Cull")
        assertEq("obj_veh_count", rd16(CB_DESC_OFF + 0x18), 1)
        assertEq("obj_tile_rows", rd16(CB_DESC_OFF + 0x1A), 3) -- vis_h=17 -> th=3
        local c0, o0 = readVehCmd(0), readOamOut(0)
        assertEq("c0.dst_h (clipped vis_h)", c0.dst_h, 17)
        assertEq("o0.h (clipped vis_h)", o0.h, 17)
        assertEq("o0.sy", o0.sy, 109)
        assertNear("c0.v_step (UNCLIPPED dst_h=33!)", c0.v_step, 372, 4)
        assertNoArenaOverlap(1)
    elseif step == 3 then
        print("[Case 3] Offscreen Horizontal Culls, Inactive z<4 & 0x0 Descriptor")
        assertEq("obj_veh_count", rd16(CB_DESC_OFF + 0x18), 0)
        assertEq("obj_tile_rows", rd16(CB_DESC_OFF + 0x1A), 0)
    elseif step == 4 then
        print("[Case 4] raw_cnt == 0 Early Exit")
        assertEq("obj_veh_count", rd16(CB_DESC_OFF + 0x18), 0)
        assertEq("obj_tile_rows", rd16(CB_DESC_OFF + 0x1A), 0)
    elseif step == 5 then
        print("[Case 5] Road 1 Split Anchor (road_side==1) & 6-Car Peak Sort + Arena Pack")
        local cnt = rd16(CB_DESC_OFF + 0x18)
        local rows = rd16(CB_DESC_OFF + 0x1A)
        assertEq("obj_veh_count", cnt, 6)
        if rows < 1 or rows > 5 then
            print(string.format("  FAIL: obj_tile_rows out of [1..5] (got=%d)", rows))
            fail_count = fail_count + 1
        end
        -- Verify strictly ascending z_bucket and locate the road_side==1 car (z_bucket=165)
        local prev_zb = -1
        local found_r1 = false
        for i = 0, cnt - 1 do
            local c, o = readVehCmd(i), readOamOut(i)
            assertEq("cmd/oam z_bucket["..i.."]", c.z_bucket, o.z_bucket)
            if c.z_bucket < prev_zb then
                print(string.format("  FAIL: unsorted z_bucket[%d]=%d < prev=%d", i, c.z_bucket, prev_zb))
                fail_count = fail_count + 1
            end
            prev_zb = c.z_bucket
            if o.z_bucket == 165 then
                found_r1 = true
                assertEq("road_side==1 sx (r1_cx=208, w=32)", o.sx, 192)
            end
        end
        assertEq("found road_side==1 car", found_r1, true)
        assertNoArenaOverlap(cnt)
    elseif step == 6 then
        print("[Case 6] 8-Car Peak Stress Test (All 8 Fit, Nearest-First Sort + Arena Pack)")
        local cnt = rd16(CB_DESC_OFF + 0x18)
        local rows = rd16(CB_DESC_OFF + 0x1A)
        assertEq("obj_veh_count", cnt, 8)
        if rows < 1 or rows > 5 then
            print(string.format("  FAIL: obj_tile_rows out of [1..5] (got=%d)", rows))
            fail_count = fail_count + 1
        end
        local prev_zb = -1
        for i = 0, cnt - 1 do
            local c, o = readVehCmd(i), readOamOut(i)
            assertEq("cmd/oam z_bucket["..i.."]", c.z_bucket, o.z_bucket)
            if c.z_bucket < prev_zb then
                print(string.format("  FAIL: unsorted z_bucket[%d]=%d < prev=%d", i, c.z_bucket, prev_zb))
                fail_count = fail_count + 1
            end
            prev_zb = c.z_bucket
        end
        assertNoArenaOverlap(cnt)
    elseif step == 7 then
        print("[Case 7] Arena Overflow Graceful Skip (Smaller Far Cars Still Pack)")
        local cnt = rd16(CB_DESC_OFF + 0x18)
        local rows = rd16(CB_DESC_OFF + 0x1A)
        if cnt < 3 or cnt > 7 then
            print(string.format("  FAIL: overflow cnt out of [3..7] (got=%d)", cnt))
            fail_count = fail_count + 1
        end
        assertEq("obj_tile_rows", rows, 5)
        local prev_zb = -1
        for i = 0, cnt - 1 do
            local c, o = readVehCmd(i), readOamOut(i)
            assertEq("cmd/oam z_bucket["..i.."]", c.z_bucket, o.z_bucket)
            if c.z_bucket < prev_zb then
                print(string.format("  FAIL: unsorted z_bucket[%d]=%d < prev=%d", i, c.z_bucket, prev_zb))
                fail_count = fail_count + 1
            end
            prev_zb = c.z_bucket
        end
        assertNoArenaOverlap(cnt)
    elseif step == 8 then
        print("[Case 8] Live CB_SCR_ROAD_Y + CB_ROAD_Z_CLIP_Y Hill-Crest Clip & Curve X")
        assertEq("obj_veh_count (car 2 culled behind crest)", rd16(CB_DESC_OFF + 0x18), 2)
        local c0, o0 = readVehCmd(0), readOamOut(0)
        assertEq("c0.z_bucket", c0.z_bucket, 115)
        assertEq("o0.sy (gy=144, dh=33)", o0.sy, 111)
        assertEq("o0.h (unclipped)", o0.h, 33)
        assertEq("o0.sx (r0_cx=148, w=64)", o0.sx, 116)
        local c1, o1 = readVehCmd(1), readOamOut(1)
        assertEq("c1.z_bucket", c1.z_bucket, 165)
        assertEq("o1.sy (gy=148, dh=25)", o1.sy, 123)
        assertEq("o1.h (clipped at crest Y=140 -> 17)", o1.h, 17)
        assertNear("c1.v_step (UNCLIPPED dh=25!)", c1.v_step, 573, 6)
        assertEq("o1.sx (distant curve r0_cx=98, w=32)", o1.sx, 82)
        assertNoArenaOverlap(2)
    end

    if fail_count == before_fails then
        print(string.format("  -> PASS (Step %d/%d) [%d master cycles = %.3f ms]", step, TOTAL_STEPS, dt_mc, dt_ms))
    end

    step = step + 1
    if step > TOTAL_STEPS then
        stopped = true
        print("==================================================================")
        if fail_count == 0 then
            print(string.format("TEST PASSED: All %d cb_obj_proj tests passed.", TOTAL_STEPS))
            emu.stop(0)
        else
            print(string.format("TEST FAILED: %d assertion failures.", fail_count))
            emu.stop(1)
        end
    end
end

emu.addMemoryCallback(onTestSetup, emu.callbackType.exec, 0x800000 + cpu_case_setup, 0x800000 + cpu_case_setup, emu.cpuType.snes)
emu.addMemoryCallback(onTestStop,  emu.callbackType.exec, 0x800000 + cpu_case_stop,  0x800000 + cpu_case_stop,  emu.cpuType.snes)
