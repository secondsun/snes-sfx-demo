-- test.lua - Mesen test script for resumable streaming RNC Method 1 decompression
-- Placeholder addresses updated by sync_test_labels.py after build.
test_frame_done = 0x003E
test_stop       = 0x0050
FRAME_PRODUCED  = 0x1938
RING_BUF        = 0x193A

local RING_SIZE   = 192
local FRAME_BYTES = 29
local TOTAL_BYTES = 342

local expected = {
    84, 104, 101, 32, 113, 117, 105, 99, 107, 32, 115, 108, 121, 32, 102, 111,
    120, 32, 106, 117, 109, 112, 101, 100, 32, 111, 118, 101, 114, 32, 116, 104,
    101, 32, 108, 97, 122, 121, 32, 98, 114, 111, 119, 110, 32, 100, 111, 103,
    13, 10, 13, 10, 49, 50, 51, 52, 53, 54, 55, 56, 57, 48, 46, 13,
    10, 13, 10, 33, 95, 64, 41, 36, 40, 37, 42, 37, 38, 94, 37, 94,
    13, 10, 13, 10, 80, 81, 79, 87, 73, 69, 85, 82, 89, 84, 76, 65,
    75, 83, 74, 68, 72, 70, 71, 90, 77, 88, 78, 67, 66, 86, 13, 10,
    13, 10, 84, 104, 101, 32, 113, 117, 105, 99, 107, 32, 115, 108, 121, 32,
    102, 111, 120, 32, 106, 117, 109, 112, 101, 100, 32, 111, 118, 101, 114, 32,
    116, 104, 101, 32, 108, 97, 122, 121, 32, 98, 114, 111, 119, 110, 32, 100,
    111, 103, 13, 10, 13, 10, 49, 50, 51, 52, 53, 54, 55, 56, 57, 48,
    46, 13, 10, 13, 10, 33, 95, 64, 41, 36, 40, 37, 42, 37, 38, 94,
    37, 94, 13, 10, 13, 10, 80, 81, 79, 87, 73, 69, 85, 82, 89, 84,
    76, 65, 75, 83, 74, 68, 72, 70, 71, 90, 77, 88, 78, 67, 66, 86,
    13, 10, 13, 10, 84, 104, 101, 32, 113, 117, 105, 99, 107, 32, 115, 108,
    121, 32, 102, 111, 120, 32, 106, 117, 109, 112, 101, 100, 32, 111, 118, 101,
    114, 32, 116, 104, 101, 32, 108, 97, 122, 121, 32, 98, 114, 111, 119, 110,
    32, 100, 111, 103, 13, 10, 13, 10, 49, 50, 51, 52, 53, 54, 55, 56,
    57, 48, 46, 13, 10, 13, 10, 33, 95, 64, 41, 36, 40, 37, 42, 37,
    38, 94, 37, 94, 13, 10, 13, 10, 80, 81, 79, 87, 73, 69, 85, 82,
    89, 84, 76, 65, 75, 83, 74, 68, 72, 70, 71, 90, 77, 88, 78, 67,
    66, 86, 13, 10, 13, 10,
}

local collected = {}
local write_cursor = 0
local frame_count = 0
local fails = 0
local saw_zero_eof = false

function onFrameDone(address, value)
    local produced = emu.readWord(FRAME_PRODUCED, emu.memType.gsuWorkRam, false)
    frame_count = frame_count + 1

    local remaining = TOTAL_BYTES - #collected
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

    for i = 0, produced - 1 do
        local ring_idx = (write_cursor + i) % RING_SIZE
        local b = emu.read(RING_BUF + ring_idx, emu.memType.gsuWorkRam, false)
        collected[#collected + 1] = b
    end
    write_cursor = (write_cursor + produced) % RING_SIZE
end

function onStop(address, value)
    if not saw_zero_eof then
        print("FAIL: did not observe final produced == 0 EOF frame")
        fails = fails + 1
    end
    if #collected ~= #expected then
        print(string.format("FAIL: collected %d bytes expected %d", #collected, #expected))
        fails = fails + 1
    else
        local byte_fails = 0
        for i = 1, #expected do
            if collected[i] ~= expected[i] then
                if byte_fails < 16 then
                    print(string.format("FAIL: byte[%d] = 0x%02X expected 0x%02X",
                        i - 1, collected[i], expected[i]))
                end
                byte_fails = byte_fails + 1
            end
        end
        fails = fails + byte_fails
    end

    if fails == 0 then
        print(string.format("PASS: decompress_stream_rnc (%d/%d bytes across %d frames, ring=%d)",
            #collected, #expected, frame_count, RING_SIZE))
        emu.stop(0)
    else
        print(string.format("FAIL: decompress_stream_rnc (%d failure(s))", fails))
        emu.stop(1)
    end
end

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
