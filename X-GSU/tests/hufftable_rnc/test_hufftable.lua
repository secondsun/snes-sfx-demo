-- test_hufftable.lua - Mesen test script for RNC Huffman table construction
test_stop     = 0x004D
literalTable  = 0x0DD6
lengthTable   = 0x0E58
positionTable = 0x0EDA

local expected_literal = {
    node_count = 6,
    nodes = { {3, 3}, {0, 0}, {3, 7}, {0, 0}, {1, 0}, {2, 1} }
}

local expected_length = {
    node_count = 8,
    nodes = { {0, 0}, {3, 3}, {0, 0}, {0, 0}, {3, 7}, {1, 0}, {0, 0}, {2, 1} }
}

local expected_position = {
    node_count = 9,
    nodes = { {2, 1}, {3, 3}, {1, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {3, 7} }
}

local function verifyTable(name, baseAddr, expected)
    local fails = 0
    local actualCount = emu.readWord(baseAddr, emu.memType.gsuWorkRam, false)
    if actualCount ~= expected.node_count then
        print(string.format("FAIL: %s nodeCount = %d expected %d", name, actualCount, expected.node_count))
        fails = fails + 1
    end
    for i = 1, #expected.nodes do
        local nodeAddr = baseAddr + 2 + (i - 1) * 4
        local depth    = emu.readWord(nodeAddr, emu.memType.gsuWorkRam, false)
        local encoding = emu.readWord(nodeAddr + 2, emu.memType.gsuWorkRam, false)
        local expDepth = expected.nodes[i][1]
        local expEnc   = expected.nodes[i][2]
        if depth ~= expDepth or encoding ~= expEnc then
            print(string.format("FAIL: %s node[%d] = (depth=%d, enc=%d) expected (depth=%d, enc=%d)",
                name, i - 1, depth, encoding, expDepth, expEnc))
            fails = fails + 1
        end
    end
    if fails == 0 then
        print(string.format("PASS: %s (%d nodes matched)", name, expected.node_count))
    end
    return fails
end

function checkTables(address, value)
    local totalFails = 0
    totalFails = totalFails + verifyTable("literalTable", literalTable, expected_literal)
    totalFails = totalFails + verifyTable("lengthTable", lengthTable, expected_length)
    totalFails = totalFails + verifyTable("positionTable", positionTable, expected_position)

    if totalFails == 0 then
        print("PASS: hufftable_rnc")
        emu.stop(0)
    else
        print(string.format("FAIL: hufftable_rnc (%d failure(s))", totalFails))
        emu.stop(1)
    end
end

emu.addMemoryCallback(checkTables,
    emu.callbackType.exec,
    test_stop,
    test_stop,
    emu.cpuType.gsu,
    emu.memType.gsuWorkRam)
