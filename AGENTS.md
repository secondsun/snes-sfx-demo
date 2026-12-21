# Project AGENTS Guide: `snes-sfx-demo` Workspace

Subproject layout and tooling pointers for `snes-sfx-demo`. For workspace-wide architecture, FX3/65816 rules, and mandatory MCP routing, see root [`../AGENTS.md`](../AGENTS.md), [`../.agents/rules/sfx-assembly-rules.md`](../.agents/rules/sfx-assembly-rules.md), and [`../docs/agents/snes-65816-libsfx.md`](../docs/agents/snes-65816-libsfx.md).

---

## 1. Subprojects Architecture

1. **`libSFX`** (`libSFX/`): Bare-metal SNES SDK (`libSFX.make`, bootstrapper, memory maps, NMI/VBLANK, SMP runtime, bundled `ca65`/`ld65`/`superfamicheck`).
2. **`X-GSU`** (`X-GSU/` — see [`X-GSU/AGENTS.md`](X-GSU/AGENTS.md)): High-level `ca65` macro DSL (`common/`), math/rasterization libraries (`gsu_maths/`, `gsu_iso/`, `gsu_mesh/`), 65816 host asset loader (`scpu_assets/`), demos (`IsoEngine/`, `StarshipMap/`, `RamMapDemo/`, `IsoRPGDemo/`, `ProtagonistRoom/`, `cannonball-sfx/`), and automated Mesen CE tests (`tests/`).
3. **`SpriteScale`** (`SpriteScale/`): SuperFX polygon rasterization and sprite scaling demo.
4. **`edge-table`** (`edge-table/` and `docs/edgeTable.txt`): Scanline edge-table architecture (160 row buckets, front-to-back clipping, affine texture stepping).
5. **Companion Studio (`../sfx-studio/`)**: CLI/Desktop authoring backing `sfx_pack_textures` and `sfx_manage_level` on `retro-superfx_studio`.

---

## 2. MCP Tools & Skills

Always prioritize the workspace MCP servers (or `../tools/mcp-cli.py` inside `/swarm` workers) per root [`../AGENTS.md`](../AGENTS.md) §3:

- **`retro-superfx_mesen`**: `run_sfx_test`, `assert_sfx_math`, `capture_sfx_render`, `profile_sfx_execution`, `run_lua_probe`, `sfx_resolve_address`.
- **`retro-superfx_lsp`**: `sfx_audit_diagnostics`, `sfx_lookup_symbol` (batch `symbols` + `contextLines` + `outline`), `sfx_find_references`, `sfx_expand_macro`, `sfx_analyze_registers`.
- **`retro-superfx_studio`**: `sfx_pack_textures`, `sfx_manage_level`.

### Relevant Root Skills (`../.agents/skills/`)
- [`create-gsu-test`](../.agents/skills/create-gsu-test/SKILL.md): Scaffold and verify new unit tests from `X-GSU/tests/test_template`.
- [`sfx-test-runner`](../.agents/skills/sfx-test-runner/SKILL.md): Run single/batch tests, Lua probes, render captures, and `sync_test_labels.py`.
- [`sfx-macro-language`](../.agents/skills/sfx-macro-language/SKILL.md): X-GSU macro DSL and production `sfx-optimizer` integration.
- [`iso-level`](../.agents/skills/iso-level/SKILL.md) & [`texture-atlas`](../.agents/skills/texture-atlas/SKILL.md): `.sfxlevel` maps and `.sfxproj` texture atlases.

---

## 3. Technical References

- [FX3 Specifications](../.agents/skills/create-gsu-test/references/fx3_specifications.md)
- [SuperFX Instruction Set](../.agents/skills/create-gsu-test/references/superfx_instruction_set.md)
- [SuperFX Guide](../.agents/skills/create-gsu-test/references/superfx_guide.md)
- [Mesen CE Lua API Guide](../.agents/skills/create-gsu-test/references/mesen_lua_api.md)
