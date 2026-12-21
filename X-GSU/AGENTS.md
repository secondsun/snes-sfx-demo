# X-GSU Agent Reference Manual

Developer and agent guidance for **`X-GSU`** within `snes-sfx-demo`. For authoritative FX3 hardware rules and 65816 `libSFX` rules, see [`../../.agents/rules/sfx-assembly-rules.md`](../../.agents/rules/sfx-assembly-rules.md) and [`../../docs/agents/snes-65816-libsfx.md`](../../docs/agents/snes-65816-libsfx.md).

---

## 1. Subproject Architecture & Directory Structure

```
X-GSU/
├── common/           # function.i, control.i, stack.i, structs.i, util.i, var.i, bank71_layout.i, scene_descriptor.i
├── gsu_iso/          # draw_cached_trap*.i, gsu_iso_map.i, sprite_mask.i (Bank-$71 isometric runtime)
├── gsu_mesh/         # mesh_layout.i, compile_flat_tri.i, draw_flat_trap.i, gsu_mesh.i (hybrid 3D meshes)
├── gsu_maths/        # gsu_camera.i, gsu_iso_camera.i, gsu_recip.i, gsu_sqrt.i, gsu_trig.i, gsu_vector.i
├── scpu_assets/      # 65816 host loader (cpu_asset_loader.i, asset_source_rom.i, asset_source_msu1.i)
├── snes_ui/          # Reusable 65816 BG3 window/font/menu/status bar & under-BG1 OAM library (snes_ui/README.md)
├── IsoEngine/        # ROM-resident 3D isometric engine (Bank 4 textures & procedural terrain)
├── StarshipMap/      # ROM-resident 3D starship interior showcase built on gsu_iso
├── RamMapDemo/       # Bank-$71 RAM-staged multi-level / hybrid-mesh showcase
├── IsoRPGDemo/       # Playable 192x160 isometric tactical RPG demo (65816 gameplay/UI + GSU pure renderer)
├── ProtagonistRoom/  # Scene/room showcase
├── cannonball-sfx/   # OutRun Rev B port on X-GSU & FX3 (see cannonball-sfx/AGENTS.md)
├── rnc/              # Rob Northen Compression (RNC Method 1/2) decompressor
└── tests/            # Automated Mesen CE headless unit tests
```

### Architecture Context Pointers
- **Under-`BG1` OAM & 1-bit Sprite Mask cutouts**: [`../docs/adr/0005-bg1-sprite-mask-cutouts-for-under-bg1-oam.md`](../docs/adr/0005-bg1-sprite-mask-cutouts-for-under-bg1-oam.md)
- **65816 Gameplay Owner & `192×160` GSU Pure Renderer**: [`../docs/adr/0006-65816-gameplay-owner-and-gsu-pure-renderer.md`](../docs/adr/0006-65816-gameplay-owner-and-gsu-pure-renderer.md)
- **SNES VRAM / CGRAM / OAM contracts & VBlank budgets**: [`snes_ui/README.md`](snes_ui/README.md)
- **CannonBall FX3 contracts & visual gate**: [`cannonball-sfx/AGENTS.md`](cannonball-sfx/AGENTS.md) · [`cannonball-sfx/docs/gsu-contracts.md`](cannonball-sfx/docs/gsu-contracts.md)

---

## 2. Mathematical Functions & Calling Conventions

Calling convention: `R0` primary input pointer, `R1`/`R2`/`R3` secondary args, `R3` output scalar or GSURAM pointer, `R10` software stack pointer, `R15` PC.

| Function | Source File | Input Registers | Output | GSURAM Output Symbol | Description |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `gsu_sqrt32` | `gsu_maths/gsu_sqrt.i` | `R0` = low, `R1` = high | `R3` = $\lfloor\sqrt{X}\rfloor$ | Register `R3` | 32-bit square root |
| `reciprocal` | `gsu_maths/gsu_recip.i` | `R0` = scalar | `R3` = 0.16 fixed | Register `R3` | 16-bit reciprocal ($1/x$) |
| `vector3_add` | `gsu_maths/gsu_vector.i` | `R0` = `&A`, `R1` = `&B` | `R3` = `&VECTOR_ADD_OUT` | `VECTOR_ADD_OUT` | 3D vector addition |
| `vector3_subtract` | `gsu_maths/gsu_vector.i` | `R0` = `&A`, `R3` = `&B` | `R3` = `&VECTOR_SUBTRACT_OUT` | `VECTOR_SUBTRACT_OUT` | 3D vector subtraction |
| `vector3_negate` | `gsu_maths/gsu_vector.i` | `R0` = `&in` | `R3` = `&VECTOR_NEGATE_OUT` | `VECTOR_NEGATE_OUT` | 3D vector negation |
| `vector3_dot` | `gsu_maths/gsu_vector.i` | `R0` = `&A`, `R1` = `&B` | `R3` = Q8.8 dot | Register `R3` | 3D dot product |
| `vector3_cross` | `gsu_maths/gsu_vector.i` | `R0` = `&A`, `R1` = `&B` | `R3` = `&VECTOR_CROSS_OUT` | `VECTOR_CROSS_OUT` | 3D cross product |
| `vector3_length` | `gsu_maths/gsu_vector.i` | `R0` = `&in` | `R3` = u16 length | Register `R3` | Euclidean magnitude |
| `vector3_normalize` | `gsu_maths/gsu_vector.i` | `R0` = `&in` | `R3` = `&vector_normalize_out` | `vector_normalize_out` | Unit-length normalize |
| `vector3_copy` | `gsu_maths/gsu_vector.i` | `R0` = `&src`, `R2` = `&dest` | `R3` = `&dest` | Dest buffer | Copies 3 words |
| `vector3_transform` | `gsu_maths/gsu_vector.i` | `R0` = `&matrix4`, `R1` = `&vector3` | `R3` = `&VECTOR_TRANSFORM_OUT` | `VECTOR_TRANSFORM_OUT` | 4x4 matrix * vector |
| `camera_lookAt` | `gsu_maths/gsu_camera.i` | `R0` = `&camera` | `R3` = `&LOOKAT_MATRIX` | `LOOKAT_MATRIX` | 4x4 LookAt view matrix |

---

## 3. Test Suite Execution

Run active suites via `retro-superfx_mesen:run_sfx_test` (via `call_mcp_tool`, or `../../tools/mcp-cli.py mesen run_sfx_test` in `/swarm` workers). WIP RNC suites (`buffer_rnc`, `decode_rnc`, `hufftable_rnc`) are skipped automatically.

```json
{ "ServerName": "retro-superfx_mesen", "ToolName": "run_sfx_test",
  "Arguments": { "test_name": "all", "timeout_seconds": 15 } }
```

Emergency CLI fallback (only if MCP and `mcp-cli.py` are unavailable):
```bash
./tools/run-sfx-test.sh <test_name|all> 15
```

Note: ensure each test's `Map.cfg` keeps `GSURAM: load = SRAM, type = bss, define = yes, align = $2;`.
