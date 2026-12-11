-- @sfx-test status=active
-- Unit test for Pass 2 SuperFX OBJ Vehicle Plotter (cb_obj_render_vehicles, SCMR=$3D)
local script_info = debug.getinfo(1, "S")
local script_path = script_info and script_info.source:match("^@?(.*)$") or ""
local script_dir = script_path:match("^(.*[/\\])") or "./"

test_setup = 0x0403
test_start = 0x0405
test_stop  = 0x0416

local function read_sram(addr)
    return emu.read(addr, emu.memType.gsuWorkRam)
end

-- Verify a single 8x8 4bpp SNES tile (32 bytes) against expected 8 rows of {bp0, bp1, bp2, bp3}
local function check_tile(name, base_addr, expected_rows)
    for y = 0, 7 do
        local exp = expected_rows[y + 1]
        local bp0 = read_sram(base_addr + y * 2)
        local bp1 = read_sram(base_addr + y * 2 + 1)
        local bp2 = read_sram(base_addr + 16 + y * 2)
        local bp3 = read_sram(base_addr + 16 + y * 2 + 1)
        if bp0 ~= exp[1] or bp1 ~= exp[2] or bp2 ~= exp[3] or bp3 ~= exp[4] then
            print(string.format("[FAIL] %s row %d @ $%04X: got (%02X,%02X,%02X,%02X) expected (%02X,%02X,%02X,%02X)",
                name, y, base_addr, bp0, bp1, bp2, bp3, exp[1], exp[2], exp[3], exp[4]))
            return false
        end
    end
    print(string.format("[PASS] %s @ $%04X verified 32/32 4bpp bytes", name, base_addr))
    return true
end

local done = false
function onTestStop(address, value)
    if done then return end
    done = true
    local ok = true

    -- 1. Tile (tx=0, ty=0) at $D800: must be cleared to $00 (within obj_tile_rows=2)
    for i = 0, 31 do
        local b = read_sram(0xD800 + i)
        if b ~= 0 then
            print(string.format("[FAIL] Row 0 clear @ $%04X: got $%02X expected $00", 0xD800 + i, b))
            ok = false
            break
        end
    end
    if ok then print("[PASS] Row 0 tile (0,0) cleared to $00") end

    -- 2. Row 2 ($DC00..$DC1F): beyond obj_tile_rows=2 -> MUST remain untouched $AA!
    local row2_ok = true
    for i = 0, 31 do
        local b = read_sram(0xDC00 + i)
        if b ~= 0xAA then
            print(string.format("[FAIL] Row 2 preservation @ $%04X: got $%02X expected $AA", 0xDC00 + i, b))
            row2_ok = false
            ok = false
            break
        end
    end
    if row2_ok then print("[PASS] Row 2 ($DC00) preserved untouched $AA (partial row clear verified)") end

    -- 3. Vehicle 0: Normal 2x scale (4x4 -> 8x8) at (arena_x=8, arena_y=0) -> Tile (tx=1, ty=0) = $D820
    local veh0_exp = {
        { 0x30, 0x0C, 0x00, 0x00 }, -- y=0: [0,0,1,1,2,2,0,0]
        { 0x30, 0x0C, 0x00, 0x00 }, -- y=1: [0,0,1,1,2,2,0,0]
        { 0xF3, 0xCF, 0x33, 0x0F }, -- y=2: [3,3,5,5,10,10,15,15]
        { 0xF3, 0xCF, 0x33, 0x0F }, -- y=3: [3,3,5,5,10,10,15,15]
        { 0xC0, 0x00, 0x00, 0x03 }, -- y=4: [1,1,0,0,0,0,8,8] (interior color-0 skip!)
        { 0xC0, 0x00, 0x00, 0x03 }, -- y=5: [1,1,0,0,0,0,8,8]
        { 0x0C, 0x30, 0xF3, 0x0F }, -- y=6: [4,4,6,6,9,9,12,12]
        { 0x0C, 0x30, 0xF3, 0x0F }, -- y=7: [4,4,6,6,9,9,12,12]
    }
    if not check_tile("Vehicle0 (Normal 2x @ 8,0)", 0xD820, veh0_exp) then ok = false end

    -- 4. Vehicle 1: HFLIP 1x1 scale (4x4 -> 4x4) at (arena_x=16, arena_y=8) -> Tile (tx=2, ty=1) = $DA40
    local veh1_exp = {
        { 0x20, 0x40, 0x00, 0x00 }, -- y=0: [0,2,1,0, 0,0,0,0]
        { 0xB0, 0xD0, 0xA0, 0xC0 }, -- y=1: [15,10,5,3, 0,0,0,0]
        { 0x10, 0x00, 0x00, 0x80 }, -- y=2: [8,0,0,1, 0,0,0,0]
        { 0x40, 0x20, 0xB0, 0xC0 }, -- y=3: [12,9,6,4, 0,0,0,0]
        { 0x00, 0x00, 0x00, 0x00 }, -- y=4..7: untouched zero
        { 0x00, 0x00, 0x00, 0x00 },
        { 0x00, 0x00, 0x00, 0x00 },
        { 0x00, 0x00, 0x00, 0x00 },
    }
    if not check_tile("Vehicle1 (HFLIP 1x1 @ 16,8)", 0xDA40, veh1_exp) then ok = false end

    if ok then
        print("[PASS] cb_obj_blit unit test PASSED (SCMR=$3D, partial clear, 2x zoom, HFLIP, color-0 skip)")
        emu.stop(0)
    else
        print("[FAIL] cb_obj_blit unit test FAILED")
        emu.stop(1)
    end
end

emu.addMemoryCallback(onTestStop,
    emu.callbackType.exec,
    test_stop,
    test_stop,
    4,
    emu.memType.gsuWorkRam)
