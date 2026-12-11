-- test.lua — Mesen CE headless unit test for `cb_obj_mode`
-- Verifies FX3 SCMR = $3D (HT=11 OBJ 4bpp mode) with SCBR = $36 ($70:D800):
--   Tile $00 ($70:D800): (0,0)=$5, (7,0)=$A, (0,7)=$3
--   Tile $01 ($70:D820): (8,0)=$9
--   Tile $10 ($70:DA00): (0,8)=$C (16-tile / 512 B row-major OBJ stride)
--   Tile $11 ($70:DA20): (8,8)=$6 (16x16 OAM quad layout)

io.stdout:setvbuf("no")

cpu_case_setup = 0x800D
cpu_case_stop  = 0x8058

local lua_stopped = false

local function verifyTile(lua_name, lua_base, lua_expected_nonzero)
    local lua_mismatches = {}
    for lua_off = 0, 31 do
        local lua_exp = lua_expected_nonzero[lua_off] or 0x00
        local lua_got = emu.read(lua_base + lua_off, emu.memType.gsuWorkRam, false)
        if lua_got ~= lua_exp then
            table.insert(lua_mismatches, string.format(
                "+0x%02X: got $%02X exp $%02X", lua_off, lua_got, lua_exp))
        end
    end
    if #lua_mismatches == 0 then
        print(string.format("  PASS: %s ($70:%04X) — all 32 bitplane bytes exact", lua_name, lua_base))
        return true
    else
        print(string.format("  FAIL: %s ($70:%04X) — %d byte mismatch(es): %s",
            lua_name, lua_base, #lua_mismatches, table.concat(lua_mismatches, ", ")))
        return false
    end
end

function onTestStop(address, value)
    if lua_stopped then return end
    lua_stopped = true

    print("==================================================================")
    print(" cb_obj_mode Unit Test: FX3 SCMR=$3D (HT=11 OBJ 4bpp) SCBR=$36")
    print("==================================================================")

    local lua_ok = true

    -- Tile $00 ($70:D800):
    --   (0,0)=$5 (0b0101) -> bit 7 ($80) in bp0 (+0) and bp2 (+16)
    --   (7,0)=$A (0b1010) -> bit 0 ($01) in bp1 (+1) and bp3 (+17)
    --   (0,7)=$3 (0b0011) -> bit 7 ($80) in bp0 (+14) and bp1 (+15)
    lua_ok = verifyTile("Tile $00 (0,0)=$5,(7,0)=$A,(0,7)=$3", 0xD800, {
        [0]  = 0x80,
        [1]  = 0x01,
        [14] = 0x80,
        [15] = 0x80,
        [16] = 0x80,
        [17] = 0x01,
    }) and lua_ok

    -- Tile $01 ($70:D820):
    --   (8,0)=$9 (0b1001) -> local (0,0) -> bit 7 ($80) in bp0 (+0) and bp3 (+17)
    lua_ok = verifyTile("Tile $01 (8,0)=$9", 0xD820, {
        [0]  = 0x80,
        [17] = 0x80,
    }) and lua_ok

    -- Tile $10 ($70:DA00):
    --   (0,8)=$C (0b1100) -> local (0,0) -> bit 7 ($80) in bp2 (+16) and bp3 (+17)
    lua_ok = verifyTile("Tile $10 (0,8)=$C [16-tile/512B stride]", 0xDA00, {
        [16] = 0x80,
        [17] = 0x80,
    }) and lua_ok

    -- Tile $11 ($70:DA20):
    --   (8,8)=$6 (0b0110) -> local (0,0) -> bit 7 ($80) in bp1 (+1) and bp2 (+16)
    lua_ok = verifyTile("Tile $11 (8,8)=$6 [16x16 OAM quad]", 0xDA20, {
        [1]  = 0x80,
        [16] = 0x80,
    }) and lua_ok

    -- Verify tiles $02..$0F ($70:D840..$70:D9FF) remain untouched ($00),
    -- proving no column-major bleed between row 0 and row 1.
    local lua_bleed = 0
    for lua_addr = 0xD840, 0xD9FF do
        if emu.read(lua_addr, emu.memType.gsuWorkRam, false) ~= 0 then
            lua_bleed = lua_bleed + 1
        end
    end
    if lua_bleed == 0 then
        print("  PASS: Gap tiles $02..$0F ($70:D840..$70:D9FF) clean ($00, zero column-major bleed)")
    else
        print(string.format("  FAIL: Gap tiles $02..$0F had %d non-zero bytes (layout mismatch!)", lua_bleed))
        lua_ok = false
    end

    print("==================================================================")
    if lua_ok then
        print("TEST PASSED: FX3 SCMR=$3D OBJ mode matches 16-tile (512 B) row-major 4bpp layout.")
        emu.stop(0)
    else
        print("TEST FAILED: FX3 SCMR=$3D OBJ mode layout mismatch.")
        emu.stop(1)
    end
end

emu.addMemoryCallback(onTestStop, emu.callbackType.exec, 0x800000 + cpu_case_stop, 0x800000 + cpu_case_stop, emu.cpuType.snes)
