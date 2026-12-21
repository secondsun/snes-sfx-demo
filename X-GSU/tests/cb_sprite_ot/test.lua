-- test.lua — Mesen CE headless unit test for `cb_sprite_ot`
-- Covers:
--   1. All 9 cb_lmult Q8.8 golden vectors from osprites_vectors.json
--   2. 256-bucket Z-radix OT painter's order (8 canonical sprites from osprites_vectors.json)
--   3. Far/Near z_player = 64 split (6 Far sprites before mask, 2 Near sprites after mask)
--   4. OT filtering (ENABLED=0, dst_w=0, dst_h=0) & z_bucket clamping (<0 -> 0, >255 -> 255)
--   5. Cold-boot sentinel ($CB52) & differential per-buffer cb_sprite_clear_fb (384B visible stride)

io.stdout:setvbuf("no")

cpu_case_setup = 0x8017
cpu_case_stop  = 0x8059
TEST_CASE_IDX  = 0x0000
TEST_RESULT    = 0x0002

local CB_DESC_OFF  = 0x0200
local CB_OUT0_OFF  = 0x0600
local CB_OUT1_OFF  = 0x1100
local CB_FB0_OFF   = 0x2000
local CB_FB1_OFF   = 0x6000
local CB_QUEUE_OFF = 0xA200

local PREV_LO0     = 0xB200
local PREV_LO1     = 0xB202
local PREV_HI0     = 0xB204
local PREV_HI1     = 0xB206
local PREV_SENT    = 0xB208

-- All 9 cb_lmult Q8.8 golden vectors from osprites_vectors.json
local lmult_vectors = {
    { a =   256, b =  256, exp = 0x0100 },
    { a =   384, b =  512, exp = 0x0300 },
    { a =   960, b =  512, exp = 0x0780 },
    { a =  -384, b =  512, exp = 0xFD00 },
    { a =  -576, b = -320, exp = 0x02D0 },
    { a =   128, b =  128, exp = 0x0040 },
    { a =  1024, b =   64, exp = 0x0100 },
    { a = 32512, b =   16, exp = 0x07F0 },
    { a =  -255, b =  768, exp = 0xFD03 },
}

-- All 8 canonical sprite_projection_vectors from osprites_vectors.json
local canonical_sprites = {
    [0] = { id = "palm_far",       z_bucket = 231, dst_w =  3, dst_h =  10, flags = 0x0080 },
    [1] = { id = "palm_mid",       z_bucket = 175, dst_w = 10, dst_h =  35, flags = 0x0080 },
    [2] = { id = "palm_near",      z_bucket =  65, dst_w = 23, dst_h =  83, flags = 0x0080 },
    [3] = { id = "billboard_r",    z_bucket = 150, dst_w = 19, dst_h =  26, flags = 0x0080 },
    [4] = { id = "traffic_center", z_bucket = 127, dst_w = 16, dst_h =  21, flags = 0x0080 },
    [5] = { id = "traffic_hill",   z_bucket = 200, dst_w =  6, dst_h =   9, flags = 0x0080 },
    [6] = { id = "arch_near",      z_bucket =  25, dst_w = 57, dst_h = 111, flags = 0x0080 },
    [7] = { id = "rock_behind",    z_bucket =   0, dst_w = 23, dst_h =  47, flags = 0x0080 },
}

local function u16(v)
    if v < 0 then return v + 65536 end
    return v & 0xFFFF
end

local function writeCmd(slot_idx, z_bucket, dst_w, dst_h, flags)
    local base = CB_QUEUE_OFF + slot_idx * 32
    for off = 0, 30, 2 do
        emu.writeWord(base + off, 0, emu.memType.gsuWorkRam)
    end
    emu.writeWord(base + 0x02, u16(z_bucket), emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x08, u16(dst_w),    emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x0A, u16(dst_h),    emu.memType.gsuWorkRam)
    emu.writeWord(base + 0x18, u16(flags),    emu.memType.gsuWorkRam)
end

local function populateCanonicalQueue()
    emu.writeWord(CB_DESC_OFF + 0x0C, 8, emu.memType.gsuWorkRam)  -- sprite_count = 8
    emu.writeWord(CB_DESC_OFF + 0x0E, 64, emu.memType.gsuWorkRam) -- z_player = 64
    for i = 0, 7 do
        local sp = canonical_sprites[i]
        writeCmd(i, sp.z_bucket, sp.dst_w, sp.dst_h, sp.flags)
    end
end

-- Sub-steps:
--   1: Case 1 (9 cb_lmult vectors)
--   2: Case 2 (256-bucket OT full painter's order)
--   3: Case 3 (Far/Near z_player=64 split)
--   4: Case 4 (OT filtering & clamping)
--   5: Case 5A (Cold-boot sentinel $CB52 full FB0 clear; FB1 + >384B tail preserved)
--   6: Case 5B (Differential FB0 clear: clears col 5 only, preserves col 10 & prev_dirty[0])
local step = 1
local fail_count = 0
local stopped = false
local TOTAL_STEPS = 6

local step_names = {
    [1] = "All 9 cb_lmult Q8.8 Fixed-Point Golden Vectors (osprites_vectors.json)",
    [2] = "256-Bucket Z-Radix OT Painter's Order (osprites_vectors.json 8 Sprites)",
    [3] = "Far (255..65) vs Near (64..0) z_player=64 Split (osprites_vectors.json)",
    [4] = "OT Filtering (disabled / zero-size) & z_bucket Clamping (<0 / >255 / same-bucket)",
    [5] = "Cold-Boot Sentinel ($CB52) Full 32-Col Clear (352B/col visible Tiles 1..10, >=352B & FB1 untouched)",
    [6] = "Differential Dirty-Col FB Clear (clears prev_dirty col 5 only, preserves col 10 & mask)",
}

function onTestSetup(address, value)
    if stopped then return end
    if step == 1 then
        print("==================================================================")
        print(" Starting cb_sprite_ot Unit Test Suite (Bank $03 / FX3 --Werror)")
        print("==================================================================")
        emu.writeWord(TEST_CASE_IDX, 1, emu.memType.gsuWorkRam)
        for i, vec in ipairs(lmult_vectors) do
            local off = TEST_RESULT + 32 + (i - 1) * 4
            emu.writeWord(off + 0, u16(vec.a), emu.memType.gsuWorkRam)
            emu.writeWord(off + 2, u16(vec.b), emu.memType.gsuWorkRam)
        end
    elseif step == 2 then
        emu.writeWord(TEST_CASE_IDX, 2, emu.memType.gsuWorkRam)
        populateCanonicalQueue()
    elseif step == 3 then
        emu.writeWord(TEST_CASE_IDX, 3, emu.memType.gsuWorkRam)
        populateCanonicalQueue()
    elseif step == 4 then
        emu.writeWord(TEST_CASE_IDX, 4, emu.memType.gsuWorkRam)
        emu.writeWord(CB_DESC_OFF + 0x0C, 7, emu.memType.gsuWorkRam) -- sprite_count = 7
        writeCmd(0, 100, 16, 16, 0x0000) -- disabled -> skip
        writeCmd(1, 100,  0, 16, 0x0080) -- dst_w == 0 -> skip
        writeCmd(2, 100, 16,  0, 0x0080) -- dst_h == 0 -> skip
        writeCmd(3, -15, 12, 12, 0x0080) -- clamped to bucket 0
        writeCmd(4, 400, 12, 12, 0x0080) -- clamped to bucket 255
        writeCmd(5, 100, 12, 12, 0x0080) -- bucket 100 (first inserted)
        writeCmd(6, 100, 12, 12, 0x0080) -- bucket 100 (prepended ahead of slot 5!)
    elseif step == 5 then
        emu.writeWord(TEST_CASE_IDX, 5, emu.memType.gsuWorkRam)
        -- Invalidate sentinel so cold-boot initializes prev_dirty[0..1] = $FFFF/$FFFF
        emu.writeWord(PREV_SENT, 0x0000, emu.memType.gsuWorkRam)
        emu.writeWord(CB_DESC_OFF + 0x04, 0x0042, emu.memType.gsuWorkRam) -- frame_id
        emu.writeWord(CB_DESC_OFF + 0x06, 0x0000, emu.memType.gsuWorkRam) -- back_buf = 0
        for _, col in ipairs({ 0, 5, 16, 31 }) do
            local fb0_col = CB_FB0_OFF + col * 0x0200
            local fb1_col = CB_FB1_OFF + col * 0x0200
            emu.writeWord(fb0_col + 0,   0xDEAD, emu.memType.gsuWorkRam) -- Tile 0 under HUD untouched!
            emu.writeWord(fb0_col + 32,  0xAAAA, emu.memType.gsuWorkRam) -- first cleared word (Tile 1)
            emu.writeWord(fb0_col + 350, 0x5555, emu.memType.gsuWorkRam) -- last visible word (Tile 10)
            emu.writeWord(fb0_col + 352, 0xBEEF, emu.memType.gsuWorkRam) -- invisible >=352B tail!
            emu.writeWord(fb1_col + 32,  0xCAFE, emu.memType.gsuWorkRam) -- FB1 must remain untouched!
        end
    elseif step == 6 then
        emu.writeWord(TEST_CASE_IDX, 5, emu.memType.gsuWorkRam)
        -- Sentinel is now $CB52; set prev_dirty[0] to ONLY col 5 (lo = 0x0020, hi = 0x0000)
        emu.writeWord(PREV_LO0, 0x0020, emu.memType.gsuWorkRam)
        emu.writeWord(PREV_HI0, 0x0000, emu.memType.gsuWorkRam)
        emu.writeWord(CB_DESC_OFF + 0x04, 0x0043, emu.memType.gsuWorkRam) -- frame_id
        emu.writeWord(CB_DESC_OFF + 0x06, 0x0000, emu.memType.gsuWorkRam) -- back_buf = 0
        -- Dirty both col 5 and col 10 in FB0: ONLY col 5 should be cleared!
        emu.writeWord(CB_FB0_OFF +  5 * 0x0200 + 32,  0x1234, emu.memType.gsuWorkRam)
        emu.writeWord(CB_FB0_OFF +  5 * 0x0200 + 350, 0x5678, emu.memType.gsuWorkRam)
        emu.writeWord(CB_FB0_OFF + 10 * 0x0200 + 32,  0x9ABC, emu.memType.gsuWorkRam)
    end
end

function onTestStop(address, value)
    if stopped then return end
    local passed = false
    local detail = ""

    if step == 1 then
        passed = true
        local parts = {}
        for i, vec in ipairs(lmult_vectors) do
            local act = emu.readWord(TEST_RESULT + (i - 1) * 2, emu.memType.gsuWorkRam, false)
            if act ~= vec.exp then
                passed = false
            end
            table.insert(parts, string.format("0x%04X", act))
        end
        detail = "products=[" .. table.concat(parts, ",") .. "]"
    elseif step == 2 then
        -- Expected order: palm_far(0), traffic_hill(5), palm_mid(1), billboard_r(3),
        --                 traffic_center(4), palm_near(2), arch_near(6), rock_behind(7)
        local exp_ids = { 0, 5, 1, 3, 4, 2, 6, 7 }
        local cnt = emu.readWord(TEST_RESULT + 0, emu.memType.gsuWorkRam, false)
        passed = (cnt == 8)
        local got = {}
        for i = 1, 8 do
            local id = emu.readWord(TEST_RESULT + i * 2, emu.memType.gsuWorkRam, false)
            table.insert(got, tostring(id))
            if id ~= exp_ids[i] then passed = false end
        end
        detail = string.format("cnt=%d order=[%s] (exp [0,5,1,3,4,2,6,7])", cnt, table.concat(got, ","))
    elseif step == 3 then
        local far_exp  = { 0, 5, 1, 3, 4, 2 }
        local near_exp = { 6, 7 }
        local far_cnt  = emu.readWord(TEST_RESULT + 0,  emu.memType.gsuWorkRam, false)
        local near_cnt = emu.readWord(TEST_RESULT + 16, emu.memType.gsuWorkRam, false)
        passed = (far_cnt == 6) and (near_cnt == 2)
        local far_got, near_got = {}, {}
        for i = 1, 6 do
            local id = emu.readWord(TEST_RESULT + i * 2, emu.memType.gsuWorkRam, false)
            table.insert(far_got, tostring(id))
            if id ~= far_exp[i] then passed = false end
        end
        for i = 1, 2 do
            local id = emu.readWord(TEST_RESULT + 16 + i * 2, emu.memType.gsuWorkRam, false)
            table.insert(near_got, tostring(id))
            if id ~= near_exp[i] then passed = false end
        end
        detail = string.format("far(%d)=[%s] near(%d)=[%s]",
            far_cnt, table.concat(far_got, ","), near_cnt, table.concat(near_got, ","))
    elseif step == 4 then
        -- Active slots: 4 (z=255), 6 (z=100, prepended), 5 (z=100), 3 (z=0)
        local exp_ids = { 4, 6, 5, 3 }
        local cnt = emu.readWord(TEST_RESULT + 0, emu.memType.gsuWorkRam, false)
        passed = (cnt == 4)
        local got = {}
        for i = 1, 4 do
            local id = emu.readWord(TEST_RESULT + i * 2, emu.memType.gsuWorkRam, false)
            table.insert(got, tostring(id))
            if id ~= exp_ids[i] then passed = false end
        end
        detail = string.format("cnt=%d order=[%s] (exp [4,6,5,3])", cnt, table.concat(got, ","))
    elseif step == 5 then
        local sent = emu.readWord(PREV_SENT, emu.memType.gsuWorkRam, false)
        local plo1 = emu.readWord(PREV_LO1,  emu.memType.gsuWorkRam, false)
        local phi1 = emu.readWord(PREV_HI1,  emu.memType.gsuWorkRam, false)
        local dcnt = emu.readWord(CB_OUT0_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        passed = (sent == 0xCB52) and (plo1 == 0xFFFF) and (phi1 == 0xFFFF) and (dcnt == 32)
        for _, col in ipairs({ 0, 5, 16, 31 }) do
            local fb0_col = CB_FB0_OFF + col * 0x0200
            local fb1_col = CB_FB1_OFF + col * 0x0200
            local whud = emu.readWord(fb0_col + 0,   emu.memType.gsuWorkRam, false)
            local w32  = emu.readWord(fb0_col + 32,  emu.memType.gsuWorkRam, false)
            local w350 = emu.readWord(fb0_col + 350, emu.memType.gsuWorkRam, false)
            local tail = emu.readWord(fb0_col + 352, emu.memType.gsuWorkRam, false)
            local fb1w = emu.readWord(fb1_col + 32,  emu.memType.gsuWorkRam, false)
            if whud ~= 0xDEAD or w32 ~= 0 or w350 ~= 0 or tail ~= 0xBEEF or fb1w ~= 0xCAFE then
                passed = false
            end
        end
        detail = string.format("sentinel=0x%04X dirty_cnt=%d fb1_prev=0x%04X/0x%04X", sent, dcnt, plo1, phi1)
    elseif step == 6 then
        local c5_0  = emu.readWord(CB_FB0_OFF +  5 * 0x0200 + 32,  emu.memType.gsuWorkRam, false)
        local c5_e  = emu.readWord(CB_FB0_OFF +  5 * 0x0200 + 350, emu.memType.gsuWorkRam, false)
        local c10_0 = emu.readWord(CB_FB0_OFF + 10 * 0x0200 + 32,  emu.memType.gsuWorkRam, false)
        local plo0  = emu.readWord(PREV_LO0, emu.memType.gsuWorkRam, false)
        local dcnt  = emu.readWord(CB_OUT0_OFF + 0x0AE6, emu.memType.gsuWorkRam, false)
        local fid   = emu.readWord(CB_OUT0_OFF + 0x0AE4, emu.memType.gsuWorkRam, false)
        passed = (c5_0 == 0) and (c5_e == 0) and (c10_0 == 0x9ABC)
             and (plo0 == 0x0020) and (dcnt == 1) and (fid == 0x0043)
        detail = string.format("col5=(%04X,%04X) col10=%04X(9ABC) prev_lo0=%04X(0020) cnt=%d fid=%04X",
            c5_0, c5_e, c10_0, plo0, dcnt, fid)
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
            print(string.format("TEST PASSED: All %d cb_sprite_ot tests passed.", TOTAL_STEPS))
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
