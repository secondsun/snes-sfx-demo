-- test_unpack.lua - Mesen test script for RNC header parsing and bitstream buffer reads
test_stop_parse           = 0x0021
test_prepare_buffer_read  = 0x0048
test_validate_buffer_read = 0x0062
RNC_HEADER                = 0x1252
INPUT                     = 0x1424
OUTPUT                    = 0x1426

local UNCOMPRESSED = RNC_HEADER
local COMPRESSED   = RNC_HEADER + 4
local PACK_CHUNKS  = RNC_HEADER + 8

local expected = {0,1,25,0,0,3,2,0,4,2,0,24,0,0,48,2,0,64,4,0,18,3,0,1,0,0,0,0,0,12,4,0,0,0,0,61,5,1,123,0,1,10,2,1,21,3,0,16,1,0,87,6,1,82,5,1,88,5,0,3,2,0,115,0,1,45,6,1,1,1,0,51,7,1,6,7,1,64,0,1,90,2,1,107,6,0,112,2,1,12,1,1,1,1,1,55}
local input    = {3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7,3,1,7}

local TOTAL_READS = 95
local index = 1
local fail_count = 0

function checkHeader(address, value)
    local uncompressedHi  = emu.readWord(UNCOMPRESSED, emu.memType.gsuWorkRam, false)
    local uncompressedLow = emu.readWord(UNCOMPRESSED + 2, emu.memType.gsuWorkRam, false)
    local compressedHi    = emu.readWord(COMPRESSED, emu.memType.gsuWorkRam, false)
    local compressedLow   = emu.readWord(COMPRESSED + 2, emu.memType.gsuWorkRam, false)
    local packChunks      = emu.readWord(PACK_CHUNKS, emu.memType.gsuWorkRam, false)

    if compressedHi ~= 0x0000 then
        print(string.format("FAIL: compressedHi was 0x%X expected 0x0000", compressedHi))
        fail_count = fail_count + 1
    end
    if compressedLow ~= 0x007B then
        print(string.format("FAIL: compressedLow was 0x%X expected 0x007B", compressedLow))
        fail_count = fail_count + 1
    end
    if uncompressedHi ~= 0x0000 then
        print(string.format("FAIL: uncompressedHi was 0x%X expected 0x0000", uncompressedHi))
        fail_count = fail_count + 1
    end
    if uncompressedLow ~= 0x0156 then
        print(string.format("FAIL: uncompressedLow was 0x%X expected 0x0156", uncompressedLow))
        fail_count = fail_count + 1
    end
    if packChunks ~= 0x0001 then
        print(string.format("FAIL: packChunks was 0x%X expected 0x0001", packChunks))
        fail_count = fail_count + 1
    end
    if fail_count == 0 then
        print("PASS: RNC header parsed correctly")
    end
end

function setupBufferRead(address, value)
    emu.writeWord(INPUT, input[index], emu.memType.gsuWorkRam)
end

function checkBufferRead(address, value)
    local data = emu.readWord(OUTPUT, emu.memType.gsuWorkRam, false)
    if data ~= expected[index] then
        print(string.format("FAIL: read #%d read_buffer(%d) = 0x%X expected 0x%X",
            index, input[index], data, expected[index]))
        fail_count = fail_count + 1
    end

    if index >= TOTAL_READS then
        if fail_count == 0 then
            print(string.format("PASS: buffer_rnc (%d/%d reads matched)", TOTAL_READS, TOTAL_READS))
            emu.stop(0)
        else
            print(string.format("FAIL: buffer_rnc (%d failure(s))", fail_count))
            emu.stop(1)
        end
        return
    end
    index = index + 1
end

emu.addMemoryCallback(checkHeader,
    emu.callbackType.exec,
    test_stop_parse,
    test_stop_parse,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)

emu.addMemoryCallback(setupBufferRead,
    emu.callbackType.exec,
    test_prepare_buffer_read,
    test_prepare_buffer_read,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)

emu.addMemoryCallback(checkBufferRead,
    emu.callbackType.exec,
    test_validate_buffer_read,
    test_validate_buffer_read,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)
