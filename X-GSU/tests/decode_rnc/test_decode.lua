-- test_decode.lua - Mesen test script for full RNC Method 1 decompression
test_stop = 0x002B
OUTPUT    = 0x13D4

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

function checkOutput(address, value)
    local fails = 0
    for i = 1, #expected do
        local actual = emu.read(OUTPUT + (i - 1), emu.memType.gsuWorkRam, false)
        if actual ~= expected[i] then
            if fails < 16 then
                print(string.format("FAIL: byte[%d] = 0x%02X (%d) expected 0x%02X (%d)",
                    i - 1, actual, actual, expected[i], expected[i]))
            end
            fails = fails + 1
        end
    end

    if fails == 0 then
        print(string.format("PASS: decode_rnc (%d/%d bytes matched)", #expected, #expected))
        emu.stop(0)
    else
        print(string.format("FAIL: decode_rnc (%d/%d bytes mismatched)", fails, #expected))
        emu.stop(1)
    end
end

emu.addMemoryCallback(checkOutput,
    emu.callbackType.exec,
    test_stop,
    test_stop,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)
