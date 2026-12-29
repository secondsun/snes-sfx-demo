-- test.lua - Mesen test script for Bad Apple RNC Method 1 bank-boundary,
-- 32-bit out_counter, multi-pack animation, and speed benchmark test.
test_frame_start = 0x0035
test_frame_done  = 0x0049
test_stop        = 0x005B
FRAME_PRODUCED   = 0x1938
RING_BUF         = 0x193A

local RING_SIZE        = 0x4000
local FRAME_BYTES      = 2048
local TOTAL_BYTES      = 386561
local EXPECTED_CRC32   = 0x2E614E44
local EXPECTED_NONZERO = 2816

-- Standard IEEE CRC32 lookup table
local crc_table = {}
for i = 0, 255 do
    local c = i
    for _ = 1, 8 do
        if (c & 1) ~= 0 then
            c = 0xEDB88320 ~ (c >> 1)
        else
            c = c >> 1
        end
    end
    crc_table[i] = c
end

local crc = 0xFFFFFFFF
local total_produced = 0
local non_zero = 0
local write_cursor = 0
local frame_count = 0
local fails = 0
local saw_zero_eof = false
local frame_start_clk = nil
local total_cycles = 0
local anim_cycles = 0
local anim_bytes = 0

local function get_clk()
    local st = emu.getState()
    if st and st["gsu.cycleCount"] ~= nil then
        return st["gsu.cycleCount"]
    end
    if st and st["masterClock"] ~= nil then
        return st["masterClock"]
    end
    return 0
end

function onFrameStart(address, value)
    frame_start_clk = get_clk()
end

function onFrameDone(address, value)
    local clk = get_clk()
    local dt = 0
    if frame_start_clk ~= nil then
        dt = clk - frame_start_clk
        total_cycles = total_cycles + dt
    end

    local produced = emu.readWord(FRAME_PRODUCED, emu.memType.gsuWorkRam, false)
    frame_count = frame_count + 1

    local remaining = TOTAL_BYTES - total_produced
    local expected_produced = remaining < FRAME_BYTES and remaining or FRAME_BYTES
    if produced ~= expected_produced then
        print(string.format("FAIL: frame %d produced %d (0x%04X) expected %d (remaining=%d)",
            frame_count, produced, produced, expected_produced, remaining))
        emu.stop(1)
        return
    end

    if produced == 0 then
        saw_zero_eof = true
        return
    end

    local frame_nz = 0
    for i = 0, produced - 1 do
        local ring_idx = (write_cursor + i) % RING_SIZE
        local b = emu.read(RING_BUF + ring_idx, emu.memType.gsuWorkRam, false)
        crc = crc_table[(crc ~ b) & 0xFF] ~ (crc >> 8)
        if b ~= 0 then
            frame_nz = frame_nz + 1
        end
    end
    non_zero = non_zero + frame_nz
    total_produced = total_produced + produced
    write_cursor = (write_cursor + produced) % RING_SIZE

    if frame_nz > 0 then
        anim_cycles = anim_cycles + dt
        anim_bytes = anim_bytes + produced
    end
end

function onStop(address, value)
    local final_crc = (crc ~ 0xFFFFFFFF) & 0xFFFFFFFF
    if not saw_zero_eof then
        print("FAIL: did not observe final produced == 0 EOF frame")
        fails = fails + 1
    end
    if total_produced ~= TOTAL_BYTES then
        print(string.format("FAIL: produced %d bytes expected %d", total_produced, TOTAL_BYTES))
        fails = fails + 1
    end
    if non_zero ~= EXPECTED_NONZERO then
        print(string.format("FAIL: non_zero=%d expected %d", non_zero, EXPECTED_NONZERO))
        fails = fails + 1
    end
    if final_crc ~= EXPECTED_CRC32 then
        print(string.format("FAIL: CRC32=0x%08X expected 0x%08X", final_crc, EXPECTED_CRC32))
        fails = fails + 1
    end

    local avg_clk = total_produced > 0 and (total_cycles / total_produced) or 0
    local anim_clk = anim_bytes > 0 and (anim_cycles / anim_bytes) or 0
    if fails == 0 then
        print(string.format(
            "PASS: badapple_rnc (%d B / %d frames, 32 packs, CRC32=0x%08X, non_zero=%d, avg=%.1f clk/B, anim=%.1f clk/B over %d B)",
            total_produced, frame_count, final_crc, non_zero, avg_clk, anim_clk, anim_bytes))
        emu.stop(0)
    else
        print(string.format("FAIL: badapple_rnc (%d failure(s))", fails))
        emu.stop(1)
    end
end

emu.addMemoryCallback(onFrameStart,
    emu.callbackType.exec,
    test_frame_start,
    test_frame_start,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)

emu.addMemoryCallback(onFrameDone,
    emu.callbackType.exec,
    test_frame_done,
    test_frame_done,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)

emu.addMemoryCallback(onStop,
    emu.callbackType.exec,
    test_stop,
    test_stop,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)
