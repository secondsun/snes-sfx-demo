; ==============================================================================
; gsu_iso_map.i - Unified SuperFX Isometric Map Grid, Archetype Compiler & Renderer
;
; Supports:
;   - Direct-ROM 32 KB scenes (`GSU_ISO_USE_ROM_TEXTURES = 1` + `gsu_iso_init_rom`
;     + `draw_cached_trap`) and Bank-$71 RAM scenes (`gsu_iso_import_bank71` +
;     `draw_cached_trap_ram`) from one shared codebase with zero traversal `.ifdef`s
;   - Configurable `GSU_ISO_MAX_MAP_BYTES` and `GSU_ISO_MAX_TAB_BYTES` via `.ifndef`
;   - Dynamic runtime `stride_shift` (e.g. 5=32px, 6=64px, 7=128px, 8=256px)
;   - All 12 isometric shape archetypes, 4 rotations, 4-way skirts, 1h/2h panels
; ==============================================================================
.ifndef __GSU_ISO_MAP_DEFINED__
__GSU_ISO_MAP_DEFINED__ = 1

.include "libSFX.i"
.include "../common/stack.i"
.include "../common/function.i"
.include "../common/control.i"
.include "../common/structs.i"
.include "../common/var.i"
.include "../common/util.i"

; Viewport width config (default 256 for IsoEngine/RamMapDemo; 192 for IsoRPGDemo)
.ifndef GSU_ISO_VIEWPORT_W
    GSU_ISO_VIEWPORT_W = 256
.endif
.if GSU_ISO_VIEWPORT_W = 192
    .ifndef GSU_ISO_CENTER_X
        GSU_ISO_CENTER_X = 96
    .endif
.endif
.ifndef GSU_TRAP_PASS1_MAX_X
    GSU_TRAP_PASS1_MAX_X = (GSU_ISO_VIEWPORT_W - 128)
.endif

.include "../gsu_maths/gsu_iso_camera.i"
.include "../IsoEngine/triangle/cached_trap.i"
.include "../IsoEngine/triangle/compile_face_traps_def.i"
.include "../IsoEngine/triangle/compile_face_traps.i"
.include "../common/bank71_layout.i"
.include "../common/scene_descriptor.i"

.ifndef GSU_ISO_SCREEN_H
    GSU_ISO_SCREEN_H = 160
.endif

; Configurable tactical Cell Highlight BG1 palette indices (Issue #35)
.ifndef GSU_HL_COLOR_MOVE
    GSU_HL_COLOR_MOVE   = 12
.endif
.ifndef GSU_HL_COLOR_ATTACK
    GSU_HL_COLOR_ATTACK = 13
.endif
.ifndef GSU_HL_COLOR_CURSOR
    GSU_HL_COLOR_CURSOR = 14
.endif

.ifndef GSU_ISO_USE_ROM_TEXTURES
_GSU_SKIP_ROM_TRAP_INST .set 1
.endif
.include "draw_cached_trap.i"
_GSU_SKIP_ROM_TRAP_INST .set 0
.ifndef GSU_ISO_USE_ROM_TEXTURES
.include "draw_cached_trap_ram.i"
.endif

; 1-line rasterizer dispatch seam (selects ROM vs Bank-$71 leaf at assemble time
; so 32 KB direct-ROM targets never link unused Bank-$71 code and vice versa)
.macro _gsu_iso_draw_trap
.ifdef GSU_ISO_USE_ROM_TEXTURES
    call draw_cached_trap
.else
    call draw_cached_trap_ram
.endif
.endmacro

.macro _gsu_iso_draw_trap_batch
.ifdef GSU_ISO_USE_ROM_TEXTURES
    call draw_cached_trap_batch
.else
    call draw_cached_trap_ram_batch
.endif
.endmacro

GSU_ISO_MAX_COLS        = 16
GSU_ISO_MAX_ROWS        = 16
GSU_ISO_MAX_CELLS       = 256
.ifndef GSU_ISO_MAX_MAP_BYTES
GSU_ISO_MAX_MAP_BYTES   = 2056      ; 8B map_header + 256 * 8B map_cell
.endif
.ifndef GSU_ISO_MAX_TAB_BYTES
GSU_ISO_MAX_TAB_BYTES   = 2048      ; 256 * 8B descriptors in Bank $70
.endif

; ==============================================================================
; Binary Map Structures (ca65)
; ==============================================================================

.ifndef __ISO_MAP_STRUCTS_DEFINED__
__ISO_MAP_STRUCTS_DEFINED__ = 1
.struct map_header
    cols            .byte   ; +0: Grid width in cells (4..16)
    rows            .byte   ; +1: Grid depth in cells (4..16)
    origin_x        .word   ; +2: Screen X anchor for cell (0,0,h=0) (signed 16-bit)
    origin_z        .word   ; +4: Screen Y anchor for cell (0,0,h=0) (signed 16-bit)
    reserved        .word   ; +6: Alignment padding ($0000)
.endstruct

.struct map_cell
    base_height     .byte   ; +0: Lowest opaque floor height (1h = 16 world units = 14px)
    archetype_id    .byte   ; +1: [7:6] rot (0..3), [5:0] shape archetype (0..63)
    top_tex_id      .byte   ; +2: Top/cap surface texture ID
    skirt_tex_id    .byte   ; +3: Skirt/cliff/riser/riverbed texture ID
    panel_tex_id    .byte   ; +4: Edge panel / foliage cutout texture ID
    panel_flags     .byte   ; +5: [3:0] W/S/E/N mask, [4] 2h tall flag, [7:5] reserved
    drop_ns         .byte   ; +6: Baked North/South skirt drop in 1h units
    drop_ew         .byte   ; +7: Baked East/West skirt drop in 1h units
.endstruct

; Helper authoring macro for map_cell
.macro def_cell h, arch, top_tex, skirt_tex, panel_tex, pflags, drop_ns, drop_ew
    .byte h, arch, top_tex, skirt_tex, panel_tex, pflags, drop_ns, drop_ew
.endmacro

; Archetype IDs (bits [5:0] of archetype_id)
PRIM_FLAT              = 0
PRIM_WEDGE_STRAIGHT    = 1
PRIM_WEDGE_STRAIGHT_2H = 2
PRIM_WEDGE_OUTER       = 3
PRIM_WEDGE_OUTER_2H    = 4
PRIM_WEDGE_INNER       = 5
PRIM_WEDGE_INNER_2H    = 6
PRIM_STAIRS            = 7
PRIM_LIQUID_SHALLOW    = 8
PRIM_LIQUID_DEEP       = 9
PRIM_PILLAR            = 10
PRIM_FOLIAGE_CROSS     = 11

; Rotation encodings for archetype_id bits [7:6]
ROT_0               = (0 << 6)
ROT_90              = (1 << 6)
ROT_180             = (2 << 6)
ROT_270             = (3 << 6)

; Edge Panel flags for panel_flags
PANEL_NONE          = $00
PANEL_N             = (1 << 0)  ; North edge (j - 1 boundary)
PANEL_E             = (1 << 1)  ; East edge  (i + 1 boundary)
PANEL_S             = (1 << 2)  ; South edge (j + 1 boundary)
PANEL_W             = (1 << 3)  ; West edge  (i - 1 boundary)
PANEL_TALL_2H       = (1 << 4)  ; 0 = 1h (16-unit) parapet, 1 = 2h (32-unit) facade

; ==============================================================================
; Pre-Compiled Archetype Trapezoid Cache Table
; ==============================================================================
.struct arch_traps_table
    flat_count      .word   ; +0:   Number of cached_traps for PRIM_FLAT (0..4)
    flat_traps      .res 4 * .sizeof(cached_trap) ; +2: 104 bytes
    skirt_ns_count  .word   ; +106: Number of cached_traps for ARCH_SKIRT_NS (0..4)
    skirt_ns_traps  .res 4 * .sizeof(cached_trap) ; +108: 104 bytes
    skirt_ew_count  .word   ; +212: Number of cached_traps for ARCH_SKIRT_EW (0..4)
    skirt_ew_traps  .res 4 * .sizeof(cached_trap) ; +214: 104 bytes
    bbox_xmin       .word   ; +318: Min X offset relative to anchor across corners
    bbox_xmax       .word   ; +320: Max X offset relative to anchor across corners
    bbox_ymin       .word   ; +322: Min Y offset relative to anchor across corners
    bbox_ymax       .word   ; +324: Max Y offset relative to anchor across corners
    arch_lut        .res 64 * 2 ; +326: 128 bytes (offsets for (archetype << 2) | rot)
    arch_buf        .res 10240   ; +454: storage buffer for compiled cached_traps
.endstruct

; Merged vertical skirt cache (compiled once per yaw for drop >= 2 cliffs)
.struct merged_skirt_cache
    valid           .word   ; +0:  0 = culled/edge-on, 1 = valid
    dy_slope        .word   ; +2:  |y1 - y0| (0..16)
    top_trap        .tag cached_trap ; +4:  Top sloped cap triangle (if dy_slope > 0)
    mid_trap        .tag cached_trap ; +30: Middle vertical strip (line_count = 14*drop - dy_slope)
    bot_trap        .tag cached_trap ; +56: Bottom sloped cap triangle (shifted by (drop-1)*14)
.endstruct

; ==============================================================================
; Dedicated GSURAM State & Working Frames
; ==============================================================================
.struct map_render_frame
    map_ptr         .word ; +0
    cam_ptr         .word ; +2
    basis_ptr       .word ; +4
    arch_traps_ptr  .word ; +6
    frame_half      .word ; +8
    debug_order_ptr .word ; +10
    debug_count     .word ; +12

    cols            .word ; +14
    rows            .word ; +16
    origin_x        .word ; +18
    origin_z        .word ; +20

    j_start         .word ; +22
    j_step          .word ; +24
    j_count         .word ; +26
    j_cur           .word ; +28
    j_rem           .word ; +30

    i_start         .word ; +32
    i_step          .word ; +34
    i_count         .word ; +36
    i_cur           .word ; +38
    i_rem           .word ; +40

    anchor_x        .word ; +42
    anchor_y        .word ; +44

    base_height     .word ; +46
    archetype_id    .word ; +48
    top_tex_id      .word ; +50
    skirt_tex_id    .word ; +52
    drop_ns         .word ; +54
    drop_ew         .word ; +56

    u_offset        .word ; +58
    v_offset        .word ; +60
    step_y          .word ; +62

    compile_out_ptr .word ; +64: current output pointer in arch_buf
    arch_trap_count .word ; +66: trap count for current shape
    elev_midpoints  .res 32 ; +68..+99: 8 points (MN, ME, MS, MW at +1h and +2h, 4 bytes each)
    v_ptrs          .res 24 ; +100..+123: B0..B3, E1_0..E1_3, E2_0..E2_3 (12 words)
    m_ptrs          .res 16 ; +124..+139: MB_W, MB_E, M1_W, M1_E, M2_W, M2_E (8 words)
    cur_rot         .word ; +140: current rotation (0..3)
    panel_tex_id    .word ; +142: panel/foliage cutout texture ID
    k_bot           .res 4 ; +144: center bottom point (x, y)
    k_top           .res 4 ; +148: center top point (x, y)
    cur_entry_ptr   .word ; +152: entry pointer for current shape
    panel_flags     .word ; +154: cell panel_flags
    back_ns_mask    .word ; +156: PANEL_N or PANEL_S
    back_ns_edge    .word ; +158: 0 or 2
    back_ew_mask    .word ; +160: PANEL_W or PANEL_E
    back_ew_edge    .word ; +162: 3 or 1
    front_ns_mask   .word ; +164: PANEL_S or PANEL_N
    front_ns_edge   .word ; +166: 2 or 0
    front_ew_mask   .word ; +168: PANEL_E or PANEL_W
    front_ew_edge   .word ; +170: 1 or 3
    panel_lut       .res 8 * 2 ; +172..+187: offsets in arch_traps_ptr for the 8 panel templates
    sx_x_q5         .word ; +188
    sx_y_q5         .word ; +190
    sz_x_q5         .word ; +192
    sz_y_q5         .word ; +194
    origin_x_q5     .word ; +196
    origin_z_q5     .word ; +198
    quad_table      .res 64 ; +200..+263: active quadrant cell index sequence
    is_8x8          .word ; +264: 1 if cols==8 and rows==8, else 0
    cell_idx        .word ; +266: current cell index in 8x8 mode (0..63)
.endstruct

.endif ; __ISO_MAP_STRUCTS_DEFINED__

.segment "GSURAM"
.align 2
gsu_iso_render_frame:       .res .sizeof(map_render_frame)
gsu_iso_face_def:           .res .sizeof(face_def)
gsu_iso_active_arch_mask:   .res 2
.export gsu_iso_active_arch_mask
gsu_iso_effective_arch_mask:.res 2
gsu_iso_is_prebaked:        .res 2
gsu_iso_row_anchor_x_q5:    .res 2
gsu_iso_row_anchor_z_q5:    .res 2
gsu_iso_row_cell_offset:    .res 2

; Merged vertical skirt templates (Fix 1: 164B + 22B scratch)
gsu_merged_skirt_ns:        .tag merged_skirt_cache
gsu_merged_skirt_ew:        .tag merged_skirt_cache
gsu_ms_out_ptr:             .res 2
gsu_ms_x0:                  .res 2
gsu_ms_y0:                  .res 2
gsu_ms_x1:                  .res 2
gsu_ms_y1:                  .res 2
gsu_ms_du_dx:               .res 2
gsu_ms_dv_dx:               .res 2
gsu_ms_dv_dy:               .res 2
gsu_ms_dy:                  .res 2
gsu_ms_drop:                .res 2
gsu_ms_u_off:               .res 2
gsu_ms_tex_id:              .res 2

; Dynamic runtime atlas stride parameters populated from Bank-$71 `.tab` header
gsu_runtime_stride_shift:   .res 2
.export gsu_runtime_stride_shift
gsu_runtime_atlas_width:    .res 2
.export gsu_runtime_atlas_width
gsu_runtime_tab_count:      .res 2
.export gsu_runtime_tab_count
gsu_v16_shifted:            .res 2  ; 16 << gsu_runtime_stride_shift
.export gsu_v16_shifted
gsu_v32_shifted:            .res 2  ; 32 << gsu_runtime_stride_shift
.export gsu_v32_shifted
gsu_iso_active_desc_ptr:    .res 2  ; Pointer to active gsu_scene_descriptor (0 when unused)
.export gsu_iso_active_desc_ptr
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
gsu_iso_hl_enabled:         .res 2  ; Cached desc->highlights_enabled (0 = skip highlight pass)
gsu_hl_lines_left:          .res 2  ; Scratch: highlight trap scanlines remaining
gsu_hl_xL:                  .res 2  ; Scratch: highlight trap left X in Q8.8
gsu_hl_xR:                  .res 2  ; Scratch: highlight trap right X in Q8.8
gsu_hl_trap_ptr:            .res 2  ; Scratch: highlight trap pointer
gsu_hl_max_x:               .res 2  ; Scratch: active frame half max local X (128 or VIEWPORT_W-128)
gsu_hl_color:               .res 2  ; Scratch: resolved BG1 highlight palette color index
.endif

.ifndef GSU_ISO_NO_DEFAULT_BUFFERS
TEXTURE_TABLE_RAM:          .res GSU_ISO_MAX_TAB_BYTES
.export TEXTURE_TABLE_RAM
MAP_BUF:                    .res GSU_ISO_MAX_MAP_BYTES
.export MAP_BUF
GSU_INIT_FLAG:              .res 2
.export GSU_INIT_FLAG
GSU_LOAD_MODE:              .res 2
.export GSU_LOAD_MODE
GSU_IMPORT_ERROR:           .res 2
.export GSU_IMPORT_ERROR
GSU_FRAME_HALF:             .res 2
.export GSU_FRAME_HALF
GSU_JOYPAD:                 .res 2
.export GSU_JOYPAD
ISO_CAM:                    .tag iso_camera
.export ISO_CAM
ISO_BASIS:                  .tag iso_basis
.export ISO_BASIS
LATTICE_V2:                 .res 28 * .sizeof(vector2)
.export LATTICE_V2
ARCH_TRAPS:                 .tag arch_traps_table
.export ARCH_TRAPS
CACHED_YAW:                 .res 2
.export CACHED_YAW
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
.align 2
GSU_SCENE_DESC:             .tag gsu_scene_descriptor
.export GSU_SCENE_DESC
.endif
.endif

; Helper macro: dst_reg = (r0 * 16) << gsu_runtime_stride_shift
; Uses hardware 8x8 unsigned `umult` against `gsu_v16_shifted >> 8` (12B, 12 cycles;
; supports stride_shift 4..10, including 32px..256px atlases).
; Requires: dst_reg in R1..R15, scratch_reg in R0..R11, r0 in 0..255
; Clobbers: r0, dst_reg, scratch_reg
.macro _gsu_iso_v_offset_16 dst_reg, scratch_reg
    move dst_reg, r0
    iwt scratch_reg, #gsu_v16_shifted
    ldw (scratch_reg)
    hib
    umult dst_reg
    lob
    to dst_reg
    swap
.endmacro

; Helper macro: dst_reg = (r0 * 32) << gsu_runtime_stride_shift
; Uses hardware 8x8 unsigned `umult` against `gsu_v32_shifted >> 8` (12B, 12 cycles;
; supports stride_shift 4..10, including 32px..256px atlases).
; Requires: dst_reg in R1..R15, scratch_reg in R0..R11, r0 in 0..255
; Clobbers: r0, dst_reg, scratch_reg
.macro _gsu_iso_v_offset_32 dst_reg, scratch_reg
    move dst_reg, r0
    iwt scratch_reg, #gsu_v32_shifted
    ldw (scratch_reg)
    hib
    umult dst_reg
    lob
    to dst_reg
    swap
.endmacro

.segment "GSUCODE"

; ==============================================================================
; gsu_iso_set_stride_shift
; Updates `gsu_runtime_stride_shift`, `gsu_v16_shifted` (16 << shift), and
; `gsu_v32_shifted` (32 << shift) in Bank $70 GSURAM.
;
; In:
;   shift_val = r1: log2(atlas_width), e.g. 5 (32px), 6 (64px), 7 (128px), 8 (256px)
; Clobbers:
;   r0, r1, r2, r3
; ==============================================================================
function gsu_iso_set_stride_shift shift_val
    ; Log2 Texture Atlas row width (e.g. 5=32px..8=256px), saved to gsu_runtime_stride_shift (ABI input, r1)
    register shift_val = r1
    ; Shift accumulator starting at 16, doubled shift_val times for gsu_v16_shifted and once more for gsu_v32_shifted
    register v16
    ; Remaining left-shift loop down-counter initialized from shift_val
    register cnt

    sm (gsu_runtime_stride_shift), shift_val
    iwt v16, #16
    move cnt, shift_val
    moves cnt, cnt
    beq @shift_done
    nop
@shift_loop:
    with v16
    add v16
    dec cnt
    bne @shift_loop
    nop
@shift_done:
    sm (gsu_v16_shifted), v16
    from v16
    add v16
    sm (gsu_v32_shifted), r0
    return
endfunction

.ifndef GSU_ISO_NO_DEFAULT_BUFFERS

; ==============================================================================
; gsu_iso_init_rom
; Direct-ROM boot initializer for 32 KB Bank-$70 isometric scenes (`IsoEngine`,
; `StarshipMap`, and ROM tests). Copies the ROM Texture Table (`TEXTURE_TABLE`)
; into `TEXTURE_TABLE_RAM`, copies the ROM Map Grid (`.map` / `def_cell` table)
; into `MAP_BUF`, sets dynamic `gsu_runtime_stride_shift`, pre-bakes 4-way
; neighbor skirt drops (`$BACE`), initializes `ISO_CAM` (`yaw=1`, `center=(128,80)`,
; `cam=(0,0)`), marks `CACHED_YAW = $FFFF`, and sets `GSU_INIT_FLAG = 1`.
;
; In:
;   map_rom_ptr      = r1: 16-bit ROM offset of map header in Bank $04 (`GSUDATA`)
;   map_byte_size    = r2: Byte length of map header + cells
;   tab_rom_ptr      = r3: 16-bit ROM offset of `TEXTURE_TABLE` in Bank $04 (`GSUDATA`)
;   tab_byte_size    = r4: Byte length of `TEXTURE_TABLE` (`entry_count * 8`)
;   stride_shift_val = r5: log2(atlas_width), e.g. 5 (32px), 6 (64px), 7 (128px), 8 (256px)
; Postconditions:
;   - `RAMBR == 0` ($70) and `ROMBR == $04` on return
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_init_rom map_rom_ptr, map_byte_size, tab_rom_ptr, tab_byte_size, stride_shift_val
    ; 16-bit Bank-$04 (GSUDATA) ROM byte offset of source Map Grid (map_header + map_cell[]) (ABI input, r1)
    register map_rom_ptr = r1
    ; Total byte length of ROM Map Grid copied into Bank-$70 MAP_BUF (ABI input, r2)
    register map_byte_size = r2
    ; 16-bit Bank-$04 (GSUDATA) ROM byte offset of source Texture Table (ABI input, r3)
    register tab_rom_ptr = r3
    ; Total byte length of ROM Texture Table (entry_count*8), shifted >> 3 for gsu_runtime_tab_count (ABI input, r4)
    register tab_byte_size = r4
    ; Log2 Texture Atlas row width (e.g. 5=32px..8=256px), passed to gsu_iso_set_stride_shift (ABI input, r5)
    register stride_shift_val = r5
    ; Bank-$70 byte write cursor populating TEXTURE_TABLE_RAM and then MAP_BUF
    register dst_ptr
    ; Bank-$70 pointer to MAP_BUF (map_header) passed to gsu_iso_prebake_map
    register map_buf_ptr
    ; Bank-$70 pointer to ISO_CAM (iso_camera) for iso_camera_set_yaw and center/cam translation init
    register cam_ptr
    ; Initial Isometric Camera yaw angle index (1, 3 deg/step) passed to iso_camera_set_yaw
    register init_yaw

    ibt r0, #$04
    romb
    ibt r0, #0
    ramb

    ; 1. Copy ROM TEXTURE_TABLE (tab_rom_ptr, tab_byte_size bytes) -> Bank-$70 TEXTURE_TABLE_RAM
    move r14, tab_rom_ptr
    move r12, tab_byte_size
    iwt dst_ptr, #TEXTURE_TABLE_RAM
    iwt r13, #@copy_tab_rom
@copy_tab_rom:
    getb
    inc r14
    stb (dst_ptr)
    nop
    loop
    inc dst_ptr

    ; 2. Copy ROM .map (map_rom_ptr, map_byte_size bytes) -> Bank-$70 MAP_BUF
    move r14, map_rom_ptr
    move r12, map_byte_size
    iwt dst_ptr, #MAP_BUF
    iwt r13, #@copy_map_rom
@copy_map_rom:
    getb
    inc r14
    stb (dst_ptr)
    nop
    loop
    inc dst_ptr

    ; 3. Store runtime tab count (tab_byte_size >> 3), stride shift & atlas width
    move r0, tab_byte_size
    lsr
    lsr
    lsr
    sm (gsu_runtime_tab_count), r0

    call gsu_iso_set_stride_shift stride_shift_val

    lm r0, (gsu_v16_shifted)
    lsr
    lsr
    lsr
    lsr
    sm (gsu_runtime_atlas_width), r0

    ; 4. Pre-bake 4-way skirt drops & active archetype mask in $70:MAP_BUF
    iwt map_buf_ptr, #MAP_BUF
    call gsu_iso_prebake_map map_buf_ptr

    ; 5. Initialize ISO_CAM: yaw = 1, center = (GSU_ISO_CENTER_X, GSU_ISO_CENTER_Y), cam = (0, 0)
    iwt cam_ptr, #ISO_CAM
    iwt init_yaw, #1
    call iso_camera_set_yaw cam_ptr, init_yaw

    iwt cam_ptr, #(ISO_CAM + 6)
    iwt r0, #GSU_ISO_CENTER_X
    stw (cam_ptr)           ; center_x (128 for 256px, 96 for 192px)
    inc cam_ptr
    inc cam_ptr
    iwt r0, #GSU_ISO_CENTER_Y
    stw (cam_ptr)           ; center_y (default 80)
    inc cam_ptr
    inc cam_ptr
    ibt r0, #0
    stw (cam_ptr)           ; cam_x = 0
    inc cam_ptr
    inc cam_ptr
    stw (cam_ptr)           ; cam_z = 0

    ; 6. Force archetype recompilation on first Pass 0 & mark scene initialized
    iwt r0, #$FFFF
    sm (CACHED_YAW), r0
    iwt r0, #1
    sm (GSU_INIT_FLAG), r0
    ibt r0, #0
    sm (GSU_IMPORT_ERROR), r0
    return
endfunction

.ifndef GSU_ISO_USE_ROM_TEXTURES
; ==============================================================================
; gsu_iso_import_bank71
; Imports the active Texture Table (`.tab` at `$71:8000`) and Map Grid (`.map` at
; `$71:8808`) from Game Pak RAM Bank $71 into Bank $70 working buffers
; (`TEXTURE_TABLE_RAM` and `MAP_BUF`), validates headers, computes runtime stride
; shifts, pre-bakes 4-way neighbor skirt drops, applies `GSU_LOAD_MODE` camera
; rules, marks `CACHED_YAW = $FFFF`, and sets `GSU_INIT_FLAG = 1`.
;
; Out:
;   r3 = SFX_IMPORT_OK (0) or SFX_IMPORT_ERR_* (1..3); also written to GSU_IMPORT_ERROR
; Postconditions:
;   - `RAMBR == 0` ($70) and `ROMBR == $04` on all exit paths
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_import_bank71 : status_code
    ; Import result (SFX_IMPORT_OK or SFX_IMPORT_ERR_*), also stored in GSU_IMPORT_ERROR (ABI return, r3)
    register status_code = r3
    ; Bank-$71 (Asset Staging Bank) read cursor across .tab header/descriptors and .map dimensions/records
    register src_ptr
    ; Bank-$70 word write cursor populating TEXTURE_TABLE_RAM and then MAP_BUF
    register dst_ptr
    ; 16-bit header magic word read from $71:8000 (sfx_tab_header::magic) validated against SFX_TAB_MAGIC ($5453)
    register magic
    ; Texture Descriptor count (1..256) from .tab header (+2), stored to gsu_runtime_tab_count and copy loop count
    register entry_count
    ; Packed Texture Atlas pixel width (e.g. 64, 128, 256) from .tab header (+4), stored to gsu_runtime_atlas_width
    register atlas_width
    ; Log2 Texture Atlas row stride from .tab header (+6), passed to gsu_iso_set_stride_shift
    register stride_shift
    ; Validation comparator holding SFX_TAB_MAGIC ($5453), then exclusive upper bounds 257 and 17
    register expected
    ; Word 0 (+0) of 8-byte staging buffer across Bank $71 -> Bank $70 RAMBR switch (Texture Descriptor / Map Grid)
    register w0
    ; Word 1 (+2) of 8-byte staging buffer across Bank $71 -> Bank $70 RAMBR switch (Texture Descriptor / Map Grid)
    register w1
    ; Word 2 (+4) of 8-byte staging buffer across Bank $71 -> Bank $70 RAMBR switch (Texture Descriptor / Map Grid)
    register w2
    ; Word 3 (+6) of 8-byte staging buffer across Bank $71 -> Bank $70 RAMBR switch (Texture Descriptor / Map Grid)
    register w3
    ; Map Grid column count (map_header::cols at $71:8808, validated 4..16), multiplied with rows for copy length
    register cols
    ; Map Grid row count (map_header::rows at $71:8809, validated 4..16), multiplied with cols for copy length
    register rows
    ; Bank-$70 pointer to MAP_BUF (map_header) passed to gsu_iso_prebake_map
    register map_buf_ptr
    ; Stage reload policy from GSU_LOAD_MODE (SFX_LOAD_MODE_MAP preserves existing Isometric Camera yaw)
    register load_mode
    ; Cached ISO_CAM::sin_yaw (+2, Q2.14) OR'd with cos_val to check prior Isometric Camera initialization
    register sin_val
    ; Cached ISO_CAM::cos_yaw (+4, Q2.14) OR'd with sin_val to check prior Isometric Camera initialization
    register cos_val
    ; Bank-$70 pointer to ISO_CAM (+0 for iso_camera_set_yaw, then +6..+12 for center/cam translation reset)
    register cam_ptr
    ; Default Isometric Camera yaw angle index (1, 3 deg/step) passed to iso_camera_set_yaw on full reset
    register init_yaw

    ; Ensure ROMBR = $04 for trig/reciprocal LUTs in GSUDATA
    ibt r0, #$04
    romb

    ; 1. Read 8-byte .tab header from Bank $71 ($71:8000)
    ibt r0, #1
    ramb
    iwt src_ptr, #BANK71_TAB_ADDR
    to magic
    ldw (src_ptr)           ; magic (+0)
    inc src_ptr
    inc src_ptr
    to entry_count
    ldw (src_ptr)           ; entry_count (+2)
    inc src_ptr
    inc src_ptr
    to atlas_width
    ldw (src_ptr)           ; atlas_width (+4)
    inc src_ptr
    inc src_ptr
    to stride_shift
    ldw (src_ptr)           ; stride_shift (+6)
    ibt r0, #0
    ramb

    ; Validate magic == SFX_TAB_MAGIC ($5453)
    iwt expected, #SFX_TAB_MAGIC
    from magic
    cmp expected
    beq @magic_ok
    nop
    iwt status_code, #SFX_IMPORT_ERR_BAD_MAGIC
    sm (GSU_IMPORT_ERROR), status_code
    return
@magic_ok:

    ; Validate 1 <= entry_count <= 256
    from entry_count
    sub #1
    bge :+
    nop
    iwt status_code, #SFX_IMPORT_ERR_BAD_COUNT
    sm (GSU_IMPORT_ERROR), status_code
    return
:
    iwt expected, #257
    from entry_count
    cmp expected
    blt @count_ok
    nop
    iwt status_code, #SFX_IMPORT_ERR_BAD_COUNT
    sm (GSU_IMPORT_ERROR), status_code
    return
@count_ok:

    ; Store runtime .tab metadata & compute shifted 16/32 texel heights
    sm (gsu_runtime_tab_count), entry_count
    sm (gsu_runtime_atlas_width), atlas_width
    call gsu_iso_set_stride_shift stride_shift

    ; 2. Copy `entry_count` 8-byte descriptors from $71:8008 -> $70:TEXTURE_TABLE_RAM
    iwt src_ptr, #(BANK71_TAB_ADDR + SFX_TAB_HEADER_BYTES)
    iwt dst_ptr, #TEXTURE_TABLE_RAM
    move r12, entry_count
    iwt r13, #@copy_tab_loop
@copy_tab_loop:
    ibt r0, #1
    ramb
    to w0
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w1
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w2
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w3
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr

    ibt r0, #0
    ramb
    from w0
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w1
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w2
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w3
    stw (dst_ptr)
    inc dst_ptr
    loop
    inc dst_ptr

    ; 3. Read & validate .map dimensions at $71:8808
    ibt r0, #1
    ramb
    iwt src_ptr, #BANK71_MAP_ADDR
    ldb (src_ptr)
    lob
    move cols, r0
    inc src_ptr
    ldb (src_ptr)
    lob
    move rows, r0
    ibt r0, #0
    ramb

    from cols
    sub #4
    bge :+
    nop
    bra @bad_map_dim
    nop
:
    iwt expected, #17
    from cols
    cmp expected
    blt :+
    nop
    bra @bad_map_dim
    nop
:
    from rows
    sub #4
    bge :+
    nop
    bra @bad_map_dim
    nop
:
    from rows
    cmp expected
    blt @map_dim_ok
    nop
@bad_map_dim:
    iwt status_code, #SFX_IMPORT_ERR_BAD_DIM
    sm (GSU_IMPORT_ERROR), status_code
    return
@map_dim_ok:

    ; Copy (1 + cols * rows) 8-byte records from $71:8808 -> $70:MAP_BUF
    from cols
    umult rows              ; r0 = cols * rows (16..256)
    inc r0                  ; +1 for 8-byte map_header -> 17..257 chunks
    move r12, r0
    iwt src_ptr, #BANK71_MAP_ADDR
    iwt dst_ptr, #MAP_BUF
    iwt r13, #@copy_map_loop
@copy_map_loop:
    ibt r0, #1
    ramb
    to w0
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w1
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w2
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to w3
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr

    ibt r0, #0
    ramb
    from w0
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w1
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w2
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    from w3
    stw (dst_ptr)
    inc dst_ptr
    loop
    inc dst_ptr

    ; 4. Pre-bake 4-way skirt drops & active archetype mask in $70:MAP_BUF
    iwt map_buf_ptr, #MAP_BUF
    call gsu_iso_prebake_map map_buf_ptr

    ; 5. Apply camera initialization policy from GSU_LOAD_MODE:
    ;    SFX_LOAD_MODE_MAP (2) preserves yaw if camera was already initialized;
    ;    otherwise full reset sets yaw = 1. Both reset focus=(128,80), cam=(0,0).
    lm load_mode, (GSU_LOAD_MODE)
    from load_mode
    sub #SFX_LOAD_MODE_MAP
    bne @full_cam_init
    nop
    ; Check that ISO_CAM sin_yaw/cos_yaw is non-zero (already initialized)
    lm sin_val, (ISO_CAM + 2)
    lm cos_val, (ISO_CAM + 4)
    from sin_val
    or cos_val
    beq @full_cam_init
    nop
    bra @reset_cam_translation
    nop

@full_cam_init:
    iwt cam_ptr, #ISO_CAM
    iwt init_yaw, #1
    call iso_camera_set_yaw cam_ptr, init_yaw

@reset_cam_translation:
    iwt cam_ptr, #(ISO_CAM + 6)
    iwt r0, #GSU_ISO_CENTER_X
    stw (cam_ptr)           ; center_x
    inc cam_ptr
    inc cam_ptr
    iwt r0, #GSU_ISO_CENTER_Y
    stw (cam_ptr)           ; center_y
    inc cam_ptr
    inc cam_ptr
    iwt r0, #0
    stw (cam_ptr)           ; cam_x = 0
    inc cam_ptr
    inc cam_ptr
    stw (cam_ptr)           ; cam_z = 0

    ; 6. Force archetype recompilation on next Pass 0 & mark scene initialized
    iwt r0, #$FFFF
    sm (CACHED_YAW), r0
    iwt r0, #1
    sm (GSU_INIT_FLAG), r0
    iwt status_code, #SFX_IMPORT_OK
    sm (GSU_IMPORT_ERROR), status_code
    return
endfunction
.endif ; !GSU_ISO_USE_ROM_TEXTURES

.endif ; !GSU_ISO_NO_DEFAULT_BUFFERS

; ==============================================================================
; gsu_iso_update_origin
; Computes the centered screen-space grid origin (`origin_x`, `origin_z` at
; `map_ptr + 2` and `map_ptr + 4`) so the geometric center `(cols/2, rows/2)`
; lands at `(cam_ptr->center_x, cam_ptr->center_y)`. Supports 4x4..16x16 maps.
;
; In:
;   map_ptr = r1: Pointer to map_header in Bank $70 GSURAM
;   cam_ptr = r2: Pointer to iso_camera in Bank $70 GSURAM
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9
; ==============================================================================
function gsu_iso_update_origin map_ptr, cam_ptr
    ; Bank-$70 pointer to map_header (reads cols/rows at +0/+1, writes origin_x/origin_z at +2/+4) (ABI input, r1)
    register map_ptr = r1
    ; Bank-$70 pointer to iso_camera (reads sin_yaw/cos_yaw at +2/+4 and center_x/center_y at +6/+8) (ABI input, r2)
    register cam_ptr = r2
    ; Multiplier operand for lmult holding Map Grid cols (4..16) then rows (4..16) (hardware-pinned r6)
    register mul_b = r6
    ; Signed 16-bit low product from lmult receiving Q11.5 cols*sx_* and rows*sz_* terms (hardware-pinned r4)
    register mul_lo = r4
    ; Bank-$70 struct cursor reading iso_camera trig/center fields, map_header::rows, and writing origin_x/origin_z
    register ptr
    ; Isometric Camera sin_yaw in Q2.14 ($4000 = 1.0) loaded from iso_camera::sin_yaw (+2)
    register sin_yaw
    ; Isometric Camera cos_yaw in Q2.14 (+4), then shifted >> 5 in-place to hold sz_y_q5 (Q11.5 row-step Y delta)
    register cos_yaw
    ; Screen X midpoint offset accumulator in Q11.5, rounded (+16 >> 5) to signed integer pixel off_x
    register off_x_q5
    ; Screen Y midpoint offset accumulator in Q11.5, rounded (+16 >> 5) to signed integer pixel off_y
    register off_y_q5
    ; Row-step screen X basis delta -(sin_yaw >> 4) in Q11.5, multiplied by rows via lmult
    register sz_x_q5
    ; Computed signed 16-bit screen X anchor (center_x - off_x) for Map Cell (0,0,h=0), stored at map_header +2
    register origin_x
    ; Computed signed 16-bit screen Y anchor (center_y - off_y) for Map Cell (0,0,h=0), stored at map_header +4
    register origin_z

    move ptr, cam_ptr
    inc ptr
    inc ptr
    to sin_yaw
    ldw (ptr)               ; sin_yaw (Q2.14)
    inc ptr
    inc ptr
    to cos_yaw
    ldw (ptr)               ; cos_yaw (Q2.14)

    ; sx_x_q5 = cos_yaw >> 4
    move off_x_q5, cos_yaw
    with off_x_q5
    asr
    with off_x_q5
    asr
    with off_x_q5
    asr
    with off_x_q5
    asr

    ; sx_y_q5 = sin_yaw >> 5
    move off_y_q5, sin_yaw
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr

    ; cols
    ldb (map_ptr)
    lob
    move mul_b, r0          ; mul_b = cols

    from off_x_q5
    lmult
    move off_x_q5, mul_lo   ; off_x_q5 = cols * sx_x_q5

    from off_y_q5
    lmult
    move off_y_q5, mul_lo   ; off_y_q5 = cols * sx_y_q5

    ; sz_x_q5 = -(sin_yaw >> 4)
    move sz_x_q5, sin_yaw
    with sz_x_q5
    asr
    with sz_x_q5
    asr
    with sz_x_q5
    asr
    with sz_x_q5
    asr
    with sz_x_q5
    not
    inc sz_x_q5

    ; sz_y_q5 = cos_yaw >> 5
    with cos_yaw
    asr
    with cos_yaw
    asr
    with cos_yaw
    asr
    with cos_yaw
    asr
    with cos_yaw
    asr

    ; rows
    move ptr, map_ptr
    inc ptr
    ldb (ptr)
    lob
    move mul_b, r0          ; mul_b = rows

    from sz_x_q5
    lmult
    with off_x_q5
    add mul_lo              ; off_x_q5 += rows * sz_x_q5

    from cos_yaw
    lmult
    with off_y_q5
    add mul_lo              ; off_y_q5 += rows * sz_y_q5

    ; Divide by 2 for midpoint (cols/2, rows/2) and round (+16, >> 5)
    with off_x_q5
    asr
    with off_y_q5
    asr

    iwt r0, #16
    with off_x_q5
    add r0
    with off_x_q5
    asr
    with off_x_q5
    asr
    with off_x_q5
    asr
    with off_x_q5
    asr
    with off_x_q5
    asr                     ; off_x (pixels)

    with off_y_q5
    add r0
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr
    with off_y_q5
    asr                     ; off_y (pixels)

    ; Read center_x (+6) and center_y (+8)
    from cam_ptr
    to ptr
    add #6
    ldw (ptr)               ; r0 = center_x
    sub off_x_q5
    move origin_x, r0       ; origin_x = center_x - off_x

    inc ptr
    inc ptr
    ldw (ptr)               ; r0 = center_y
    sub off_y_q5            ; r0 = origin_z = center_y - off_y

    ; Store origin_x (+2) and origin_z (+4) into map_ptr
    move ptr, map_ptr
    inc ptr
    inc ptr
    move origin_z, r0
    from origin_x
    stw (ptr)
    inc ptr
    inc ptr
    from origin_z
    stw (ptr)

    return
endfunction

; ==============================================================================
; gsu_iso_compile_quad_face
; Compiles a quad face into cached_traps at compile_out_ptr (+64).
; In:
;   r1 = v0_ptr
;   r2 = v1_ptr
;   r3 = v2_ptr
;   r4 = v3_ptr
;   r5 = uv_mode
;   r6 = tex_id
; Modifies:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    ; Bank-$70 pointer to quad vertex 0 vector2 (top-left, UV (0, 0)) (ABI input, r1)
    register v0_p = r1
    ; Bank-$70 pointer to quad vertex 1 vector2 (top-right, UV ($2000, 0)) (ABI input, r2)
    register v1_p = r2
    ; Bank-$70 pointer to quad vertex 2 vector2 (bottom-right, UV ($2000, gsu_v32_shifted)) (ABI input, r3)
    register v2_p = r3
    ; Bank-$70 pointer to quad vertex 3 vector2 (bottom-left, UV (0, gsu_v32_shifted)) (ABI input, r4)
    register v3_p = r4
    ; UV_MODE_* gradient mode (0=horizontal, 1=NS wall, 2=EW wall, 3=slope) (ABI input, r5)
    register uv_m = r5
    ; Logical texture slot (0=top_tex_id, 1=skirt_tex_id, 2=panel_tex_id) (ABI input, r6)
    register tex_i = r6
    ; Bank-$70 pointer populating gsu_iso_face_def for compile_face_traps, then updating gsu_iso_render_frame +64/+66
    register fd_ptr
    ; Bank-$70 pointer resolving iso_camera from gsu_iso_render_frame +0 to read sin_yaw (+2) and cos_yaw (+4)
    register cam_ptr
    ; Temporary holding iso_camera::sin_yaw (Q2.14) while cos_yaw is written to face_def +8, then stored at +10
    register sin_yaw
    ; Current compile_out_ptr write address in arch_traps_table::arch_buf passed to compile_face_traps
    register out_ptr
    ; Emitted Scanline Trapezoid count (0..4) from compile_face_traps, added to arch_trap_count and scaled by 26B
    register trap_cnt
    ; Shift-and-add byte-offset accumulator computing trap_cnt * 26 (sizeof(cached_trap)) to advance compile_out_ptr
    register b_acc
    ; Partial product trap_cnt * 2 summed into b_acc when computing trap_cnt * 26
    register b_2
    ; Partial product trap_cnt * 8 summed into b_acc when computing trap_cnt * 26
    register b_8

    iwt fd_ptr, #gsu_iso_face_def
    iwt r0, #(FACE_DEF_FLAG_QUAD | FACE_DEF_FLAG_PTRS)
    stw (fd_ptr)        ; flags (+0)
    inc fd_ptr
    inc fd_ptr
    from uv_m
    stw (fd_ptr)        ; uv_mode (+2)
    inc fd_ptr
    inc fd_ptr
    from tex_i
    stw (fd_ptr)        ; tex_id (+4)
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_runtime_stride_shift)
    stw (fd_ptr)        ; stride_shift (+6)
    inc fd_ptr
    inc fd_ptr

    ; Read cos_yaw and sin_yaw from cam_ptr (gsu_iso_render_frame + 0)
    iwt cam_ptr, #gsu_iso_render_frame
    ldw (cam_ptr)
    inc r0
    inc r0
    move cam_ptr, r0
    ldw (cam_ptr)       ; sin_yaw
    move sin_yaw, r0
    inc cam_ptr
    inc cam_ptr
    ldw (cam_ptr)       ; cos_yaw
    from r0
    stw (fd_ptr)        ; cos_yaw (+8)
    inc fd_ptr
    inc fd_ptr
    from sin_yaw
    stw (fd_ptr)        ; sin_yaw (+10)
    inc fd_ptr
    inc fd_ptr

    ; V0
    from v0_p
    stw (fd_ptr)        ; v0.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; u0 = 0
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; v0 = 0
    inc fd_ptr
    inc fd_ptr

    ; V1
    from v1_p
    stw (fd_ptr)        ; v1.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #$2000      ; 32 << 8
    stw (fd_ptr)        ; u1
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; v1 = 0
    inc fd_ptr
    inc fd_ptr

    ; V2
    from v2_p
    stw (fd_ptr)        ; v2.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #$2000      ; 32 << 8
    stw (fd_ptr)        ; u2
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_v32_shifted)
    stw (fd_ptr)        ; v2
    inc fd_ptr
    inc fd_ptr

    ; V3
    from v3_p
    stw (fd_ptr)        ; v3.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; u3 = 0
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_v32_shifted)
    stw (fd_ptr)        ; v3

    ; Call compile_face_traps:
    iwt fd_ptr, #gsu_iso_render_frame + 64
    to out_ptr
    ldw (fd_ptr)        ; compile_out_ptr
    iwt fd_ptr, #gsu_iso_face_def
    call compile_face_traps fd_ptr, out_ptr : trap_cnt

    ; If trap_cnt == 0 (culled): return
    moves trap_cnt, trap_cnt
    beq @quad_done
    nop

    ; Add trap_cnt to arch_trap_count (+66)
    iwt fd_ptr, #gsu_iso_render_frame + 66
    ldw (fd_ptr)
    with r0
    add trap_cnt
    from r0
    stw (fd_ptr)

    ; Advance compile_out_ptr by trap_cnt * 26:
    ; 26 = (n << 4) + (n << 3) + (n << 1)
    move b_acc, trap_cnt
    with b_acc
    add b_acc           ; * 2
    move b_2, b_acc     ; * 2
    with b_acc
    add b_acc           ; * 4
    with b_acc
    add b_acc           ; * 8
    move b_8, b_acc     ; * 8
    with b_acc
    add b_acc           ; * 16
    with b_acc
    add b_8             ; * 24
    with b_acc
    add b_2             ; * 26
    iwt fd_ptr, #gsu_iso_render_frame + 64
    ldw (fd_ptr)
    with r0
    add b_acc
    from r0
    stw (fd_ptr)        ; compile_out_ptr += trap_cnt * 26

@quad_done:
    return
endfunction

; ==============================================================================
; gsu_iso_compile_panel_quad
; Compiles a vertical edge panel quad face into cached_traps at compile_out_ptr (+64).
; In:
;   r1 = v0_ptr
;   r2 = v1_ptr
;   r3 = v2_ptr
;   r4 = v3_ptr
;   r5 = uv_mode
;   r6 = v_height (16 << gsu_runtime_stride_shift for 1h, 32 << gsu_runtime_stride_shift for 2h)
; Modifies:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_compile_panel_quad v0_p, v1_p, v2_p, v3_p, uv_m, v_ht
    ; Bank-$70 pointer to Edge Panel top-left vector2 (UV (0, 0)) (ABI input, r1)
    register v0_p = r1
    ; Bank-$70 pointer to Edge Panel top-right vector2 (UV ($2000, 0)) (ABI input, r2)
    register v1_p = r2
    ; Bank-$70 pointer to Edge Panel bottom-right vector2 (UV ($2000, v_ht)) (ABI input, r3)
    register v2_p = r3
    ; Bank-$70 pointer to Edge Panel bottom-left vector2 (UV (0, v_ht)) (ABI input, r4)
    register v3_p = r4
    ; Vertical wall UV mode (UV_MODE_WALL_NS or UV_MODE_WALL_EW) (ABI input, r5)
    register uv_m = r5
    ; Bottom-edge V height in Q(16-S).S (gsu_v16_shifted for 1h parapet, gsu_v32_shifted for 2h facade) (ABI input, r6)
    register v_ht = r6
    ; Bank-$70 pointer populating gsu_iso_face_def (tex_id=2) for compile_face_traps, then updating frame +64/+66
    register fd_ptr
    ; Bank-$70 pointer resolving iso_camera from gsu_iso_render_frame +0 to read sin_yaw (+2) and cos_yaw (+4)
    register cam_ptr
    ; Temporary holding iso_camera::sin_yaw (Q2.14) while cos_yaw is written to face_def +8, then stored at +10
    register sin_yaw
    ; Current compile_out_ptr write address in arch_traps_table::arch_buf passed to compile_face_traps
    register out_ptr
    ; Emitted Edge Panel Scanline Trapezoid count (0..4) from compile_face_traps, added to arch_trap_count
    register trap_cnt
    ; Shift-and-add byte-offset accumulator computing trap_cnt * 26 (sizeof(cached_trap)) to advance compile_out_ptr
    register b_acc
    ; Partial product trap_cnt * 2 summed into b_acc when computing trap_cnt * 26
    register b_2
    ; Partial product trap_cnt * 8 summed into b_acc when computing trap_cnt * 26
    register b_8

    iwt fd_ptr, #gsu_iso_face_def
    iwt r0, #(FACE_DEF_FLAG_QUAD | FACE_DEF_FLAG_PTRS)
    stw (fd_ptr)        ; flags (+0)
    inc fd_ptr
    inc fd_ptr
    from uv_m
    stw (fd_ptr)        ; uv_mode (+2)
    inc fd_ptr
    inc fd_ptr
    iwt r0, #2          ; tex_id = 2 (panel_tex_id slot)
    stw (fd_ptr)        ; tex_id (+4)
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_runtime_stride_shift)
    stw (fd_ptr)        ; stride_shift (+6)
    inc fd_ptr
    inc fd_ptr

    ; Read cos_yaw and sin_yaw from cam_ptr (gsu_iso_render_frame + 0)
    iwt cam_ptr, #gsu_iso_render_frame
    ldw (cam_ptr)
    inc r0
    inc r0
    move cam_ptr, r0
    ldw (cam_ptr)       ; sin_yaw
    move sin_yaw, r0
    inc cam_ptr
    inc cam_ptr
    ldw (cam_ptr)       ; cos_yaw
    from r0
    stw (fd_ptr)        ; cos_yaw (+8)
    inc fd_ptr
    inc fd_ptr
    from sin_yaw
    stw (fd_ptr)        ; sin_yaw (+10)
    inc fd_ptr
    inc fd_ptr

    ; V0: Top-Left (u0=0, v0=0)
    from v0_p
    stw (fd_ptr)        ; v0.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; u0 = 0
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; v0 = 0
    inc fd_ptr
    inc fd_ptr

    ; V1: Top-Right (u1=32<<8, v1=0)
    from v1_p
    stw (fd_ptr)        ; v1.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #$2000      ; 32 << 8
    stw (fd_ptr)        ; u1
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; v1 = 0
    inc fd_ptr
    inc fd_ptr

    ; V2: Bottom-Right (u2=32<<8, v2=v_ht)
    from v2_p
    stw (fd_ptr)        ; v2.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #$2000      ; 32 << 8
    stw (fd_ptr)        ; u2
    inc fd_ptr
    inc fd_ptr
    from v_ht
    stw (fd_ptr)        ; v2 = v_ht
    inc fd_ptr
    inc fd_ptr

    ; V3: Bottom-Left (u3=0, v3=v_ht)
    from v3_p
    stw (fd_ptr)        ; v3.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; u3 = 0
    inc fd_ptr
    inc fd_ptr
    from v_ht
    stw (fd_ptr)        ; v3 = v_ht

    ; Call compile_face_traps:
    iwt fd_ptr, #gsu_iso_render_frame + 64
    to out_ptr
    ldw (fd_ptr)        ; compile_out_ptr
    iwt fd_ptr, #gsu_iso_face_def
    call compile_face_traps fd_ptr, out_ptr : trap_cnt

    ; If trap_cnt == 0 (culled): return
    moves trap_cnt, trap_cnt
    beq @panel_quad_done
    nop

    ; Add trap_cnt to arch_trap_count (+66)
    iwt fd_ptr, #gsu_iso_render_frame + 66
    ldw (fd_ptr)
    with r0
    add trap_cnt
    from r0
    stw (fd_ptr)

    ; Advance compile_out_ptr by trap_cnt * 26:
    move b_acc, trap_cnt
    with b_acc
    add b_acc           ; * 2
    move b_2, b_acc     ; * 2
    with b_acc
    add b_acc           ; * 4
    with b_acc
    add b_acc           ; * 8
    move b_8, b_acc     ; * 8
    with b_acc
    add b_acc           ; * 16
    with b_acc
    add b_8             ; * 24
    with b_acc
    add b_2             ; * 26
    iwt fd_ptr, #gsu_iso_render_frame + 64
    ldw (fd_ptr)
    with r0
    add b_acc
    from r0
    stw (fd_ptr)        ; compile_out_ptr += trap_cnt * 26

@panel_quad_done:
    return
endfunction

; ==============================================================================
; gsu_iso_compile_fin_quad
; Compiles a 16x32 vertical foliage cutout fin quad face into cached_traps
; at compile_out_ptr (+64).
; In:
;   r1 = v0_ptr
;   r2 = v1_ptr
;   r3 = v2_ptr
;   r4 = v3_ptr
;   r5 = uv_mode
;   r6 = tex_id (2 for panel_tex_id slot)
; Modifies:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_compile_fin_quad v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    ; Bank-$70 pointer to foliage fin top-left vector2 (k_top or M*_top), tested against k_top to orient U (ABI input, r1)
    register v0_p = r1
    ; Bank-$70 pointer to foliage fin top-right vector2 (UV (u_right, 0)) (ABI input, r2)
    register v1_p = r2
    ; Bank-$70 pointer to foliage fin bottom-right vector2 (UV (u_right, gsu_v32_shifted)) (ABI input, r3)
    register v2_p = r3
    ; Bank-$70 pointer to foliage fin bottom-left vector2 (UV (u_left, gsu_v32_shifted)) (ABI input, r4)
    register v3_p = r4
    ; Vertical wall UV mode (UV_MODE_WALL_NS or UV_MODE_WALL_EW) (ABI input, r5)
    register uv_m = r5
    ; Logical texture slot (2 = panel_tex_id foliage cutout slot) (ABI input, r6)
    register tex_i = r6
    ; Bank-$70 pointer populating gsu_iso_face_def for compile_face_traps, then updating gsu_iso_render_frame +64/+66
    register fd_ptr
    ; Bank-$70 pointer resolving iso_camera from gsu_iso_render_frame +0 to read sin_yaw (+2) and cos_yaw (+4)
    register cam_ptr
    ; Temporary holding iso_camera::sin_yaw (Q2.14) while cos_yaw is written to face_def +8, then stored at +10
    register sin_yaw
    ; Comparator holding &k_top (+148) for v0_p check, then left-edge Q8.8 U (0 or $1000 = 16 texels)
    register u_left
    ; Right-edge Q8.8 U ($1000 or 0, opposite u_left) anchoring u=0 at the center stem K
    register u_right
    ; Current compile_out_ptr write address in arch_traps_table::arch_buf passed to compile_face_traps
    register out_ptr
    ; Emitted foliage fin Scanline Trapezoid count (0..4) from compile_face_traps, added to arch_trap_count
    register trap_cnt
    ; Shift-and-add byte-offset accumulator computing trap_cnt * 26 (sizeof(cached_trap)) to advance compile_out_ptr
    register b_acc
    ; Partial product trap_cnt * 2 summed into b_acc when computing trap_cnt * 26
    register b_2
    ; Partial product trap_cnt * 8 summed into b_acc when computing trap_cnt * 26
    register b_8

    iwt fd_ptr, #gsu_iso_face_def
    iwt r0, #(FACE_DEF_FLAG_QUAD | FACE_DEF_FLAG_PTRS)
    stw (fd_ptr)        ; flags (+0)
    inc fd_ptr
    inc fd_ptr
    from uv_m
    stw (fd_ptr)        ; uv_mode (+2)
    inc fd_ptr
    inc fd_ptr
    from tex_i
    stw (fd_ptr)        ; tex_id (+4)
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_runtime_stride_shift)
    stw (fd_ptr)        ; stride_shift (+6)
    inc fd_ptr
    inc fd_ptr

    ; Read cos_yaw and sin_yaw from cam_ptr (gsu_iso_render_frame + 0)
    iwt cam_ptr, #gsu_iso_render_frame
    ldw (cam_ptr)
    inc r0
    inc r0
    move cam_ptr, r0
    ldw (cam_ptr)       ; sin_yaw
    move sin_yaw, r0
    inc cam_ptr
    inc cam_ptr
    ldw (cam_ptr)       ; cos_yaw
    from r0
    stw (fd_ptr)        ; cos_yaw (+8)
    inc fd_ptr
    inc fd_ptr
    from sin_yaw
    stw (fd_ptr)        ; sin_yaw (+10)
    inc fd_ptr
    inc fd_ptr

    ; Determine if v0_p is K_top (+148)
    iwt u_left, #gsu_iso_render_frame + 148
    from v0_p
    cmp u_left
    bne @fin_rev_uv
    nop

    ; Normal: K at v0/v3 (u=0), M at v1/v2 (u=16<<8)
    iwt u_left, #0
    iwt u_right, #$1000
    bra @fin_uv_set
    nop

@fin_rev_uv:
    ; Reversed: M at v0/v3 (u=16<<8), K at v1/v2 (u=0)
    iwt u_left, #$1000
    iwt u_right, #0

@fin_uv_set:
    ; V0: Top-Left
    from v0_p
    stw (fd_ptr)        ; v0.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    from u_left
    stw (fd_ptr)        ; u0
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; v0 = 0
    inc fd_ptr
    inc fd_ptr

    ; V1: Top-Right
    from v1_p
    stw (fd_ptr)        ; v1.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    from u_right
    stw (fd_ptr)        ; u1
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; v1 = 0
    inc fd_ptr
    inc fd_ptr

    ; V2: Bottom-Right
    from v2_p
    stw (fd_ptr)        ; v2.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    from u_right
    stw (fd_ptr)        ; u2
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_v32_shifted)
    stw (fd_ptr)        ; v2
    inc fd_ptr
    inc fd_ptr

    ; V3: Bottom-Left
    from v3_p
    stw (fd_ptr)        ; v3.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    from u_left
    stw (fd_ptr)        ; u3
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_v32_shifted)
    stw (fd_ptr)        ; v3

    ; Call compile_face_traps:
    iwt fd_ptr, #gsu_iso_render_frame + 64
    to out_ptr
    ldw (fd_ptr)        ; compile_out_ptr
    iwt fd_ptr, #gsu_iso_face_def
    call compile_face_traps fd_ptr, out_ptr : trap_cnt

    ; If trap_cnt == 0 (culled): return
    moves trap_cnt, trap_cnt
    beq @fin_done
    nop

    ; Add trap_cnt to arch_trap_count (+66)
    iwt fd_ptr, #gsu_iso_render_frame + 66
    ldw (fd_ptr)
    with r0
    add trap_cnt
    from r0
    stw (fd_ptr)

    ; Advance compile_out_ptr by trap_cnt * 26:
    ; 26 = (n << 4) + (n << 3) + (n << 1)
    move b_acc, trap_cnt
    with b_acc
    add b_acc           ; * 2
    move b_2, b_acc     ; * 2
    with b_acc
    add b_acc           ; * 4
    with b_acc
    add b_acc           ; * 8
    move b_8, b_acc     ; * 8
    with b_acc
    add b_acc           ; * 16
    with b_acc
    add b_8             ; * 24
    with b_acc
    add b_2             ; * 26
    iwt fd_ptr, #gsu_iso_render_frame + 64
    ldw (fd_ptr)
    with r0
    add b_acc
    from r0
    stw (fd_ptr)        ; compile_out_ptr += trap_cnt * 26

@fin_done:
    return
endfunction

; ==============================================================================
; gsu_iso_compile_tri_face
; Compiles a triangular face into cached_traps at compile_out_ptr (+64).
; In:
;   r1 = v0_ptr
;   r2 = v1_ptr
;   r3 = v2_ptr
;   r4 = uv_mode
;   r5 = tex_id
; Modifies:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_m, tex_i
    ; Bank-$70 pointer to triangle vertex 0 vector2 (UV (0, 0)) (ABI input, r1)
    register v0_p = r1
    ; Bank-$70 pointer to triangle vertex 1 vector2 (UV ($2000, 0)) (ABI input, r2)
    register v1_p = r2
    ; Bank-$70 pointer to triangle vertex 2 vector2 (UV (0, gsu_v32_shifted)) (ABI input, r3)
    register v2_p = r3
    ; UV_MODE_* gradient mode (0=horizontal, 1=NS wall, 2=EW wall, 3=slope) (ABI input, r4)
    register uv_m = r4
    ; Logical texture slot (0=top_tex_id, 1=skirt_tex_id, 2=panel_tex_id) (ABI input, r5)
    register tex_i = r5
    ; Bank-$70 pointer populating gsu_iso_face_def for compile_face_traps, then updating gsu_iso_render_frame +64/+66
    register fd_ptr
    ; Bank-$70 pointer resolving iso_camera from gsu_iso_render_frame +0 to read sin_yaw (+2) and cos_yaw (+4)
    register cam_ptr
    ; Temporary holding iso_camera::sin_yaw (Q2.14) while cos_yaw is written to face_def +8, then stored at +10
    register sin_yaw
    ; Current compile_out_ptr write address in arch_traps_table::arch_buf passed to compile_face_traps
    register out_ptr
    ; Emitted triangle Scanline Trapezoid count (0..2) from compile_face_traps, added to arch_trap_count
    register trap_cnt
    ; Shift-and-add byte-offset accumulator computing trap_cnt * 26 (sizeof(cached_trap)) to advance compile_out_ptr
    register b_acc
    ; Partial product trap_cnt * 2 summed into b_acc when computing trap_cnt * 26
    register b_2
    ; Partial product trap_cnt * 8 summed into b_acc when computing trap_cnt * 26
    register b_8

    iwt fd_ptr, #gsu_iso_face_def
    iwt r0, #FACE_DEF_FLAG_PTRS
    stw (fd_ptr)        ; flags (+0)
    inc fd_ptr
    inc fd_ptr
    from uv_m
    stw (fd_ptr)        ; uv_mode (+2)
    inc fd_ptr
    inc fd_ptr
    from tex_i
    stw (fd_ptr)        ; tex_id (+4)
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_runtime_stride_shift)
    stw (fd_ptr)        ; stride_shift (+6)
    inc fd_ptr
    inc fd_ptr
    ; Read cos_yaw and sin_yaw from cam_ptr (gsu_iso_render_frame + 0)
    iwt cam_ptr, #gsu_iso_render_frame
    ldw (cam_ptr)
    inc r0
    inc r0
    move cam_ptr, r0
    ldw (cam_ptr)       ; sin_yaw
    move sin_yaw, r0
    inc cam_ptr
    inc cam_ptr
    ldw (cam_ptr)       ; cos_yaw
    from r0
    stw (fd_ptr)        ; cos_yaw (+8)
    inc fd_ptr
    inc fd_ptr
    from sin_yaw
    stw (fd_ptr)        ; sin_yaw (+10)
    inc fd_ptr
    inc fd_ptr

    ; V0
    from v0_p
    stw (fd_ptr)        ; v0.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; u0 = 0
    inc fd_ptr
    inc fd_ptr
    stw (fd_ptr)        ; v0 = 0
    inc fd_ptr
    inc fd_ptr

    ; V1
    from v1_p
    stw (fd_ptr)        ; v1.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #$2000      ; 32 << 8
    stw (fd_ptr)        ; u1
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; v1 = 0
    inc fd_ptr
    inc fd_ptr

    ; V2
    from v2_p
    stw (fd_ptr)        ; v2.x_or_ptr
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; pad
    inc fd_ptr
    inc fd_ptr
    iwt r0, #0
    stw (fd_ptr)        ; u2 = 0
    inc fd_ptr
    inc fd_ptr
    lm r0, (gsu_v32_shifted)
    stw (fd_ptr)        ; v2

    ; Call compile_face_traps:
    iwt fd_ptr, #gsu_iso_render_frame + 64
    to out_ptr
    ldw (fd_ptr)        ; compile_out_ptr
    iwt fd_ptr, #gsu_iso_face_def
    call compile_face_traps fd_ptr, out_ptr : trap_cnt

    ; If trap_cnt == 0 (culled): return
    moves trap_cnt, trap_cnt
    beq @tri_done
    nop

    ; Add trap_cnt to arch_trap_count (+66)
    iwt fd_ptr, #gsu_iso_render_frame + 66
    ldw (fd_ptr)
    with r0
    add trap_cnt
    from r0
    stw (fd_ptr)

    ; Advance compile_out_ptr by trap_cnt * 26:
    move b_acc, trap_cnt
    with b_acc
    add b_acc           ; * 2
    move b_2, b_acc
    with b_acc
    add b_acc           ; * 4
    with b_acc
    add b_acc           ; * 8
    move b_8, b_acc     ; * 8
    with b_acc
    add b_acc           ; * 16
    with b_acc
    add b_8             ; * 24
    with b_acc
    add b_2             ; * 26
    iwt fd_ptr, #gsu_iso_render_frame + 64
    ldw (fd_ptr)
    with r0
    add b_acc
    from r0
    stw (fd_ptr)        ; compile_out_ptr += trap_cnt * 26

@tri_done:
    return
endfunction

; ==============================================================================
; Foliage Cutout Fin Helpers (PRIM_FOLIAGE_CROSS)
; Emits single 16x32 vertical fin with camera-facing winding & UV_MODE_WALL_*
; ==============================================================================
function gsu_iso_compile_fin_n
    ; Bank-$70 pointer reading iso_camera::sin_yaw (+2 via frame+0), then Canonical Lattice base (frame+4)
    register ptr
    ; Byte offset 64 (LATTICE_MID_N * 4) added to Canonical Lattice base for North base midpoint MN_bot
    register off_val
    ; Pointer to North foliage fin top-left vector2 (k_top when sin_yaw >= 0, else MN_top)
    register v0_p
    ; Pointer to North foliage fin top-right vector2 (MN_top when sin_yaw >= 0, else k_top)
    register v1_p
    ; Pointer to North foliage fin bottom-right vector2 (MN_bot when sin_yaw >= 0, else k_bot)
    register v2_p
    ; Pointer to North foliage fin bottom-left vector2 (k_bot when sin_yaw >= 0, else MN_bot)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_NS passed to gsu_iso_compile_fin_quad
    register uv_m
    ; Logical texture slot 2 (panel_tex_id foliage cutout slot) passed to gsu_iso_compile_fin_quad
    register tex_i

    ; Read sin_yaw from cam_ptr (frame + 0) + 2
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @fin_n_west
    nop

    ; sin_yaw >= 0 (looking from East):
    ; V0 = K_top (+148), V1 = MN_top (+84), V2 = MN_bot (lat + 64), V3 = K_bot (+144)
    iwt v0_p, #gsu_iso_render_frame + 148
    iwt v1_p, #gsu_iso_render_frame + 84
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #64
    with r0
    add off_val
    move v2_p, r0
    iwt v3_p, #gsu_iso_render_frame + 144
    bra @fin_n_compile
    nop

@fin_n_west:
    ; sin_yaw < 0 (looking from West):
    ; V0 = MN_top (+84), V1 = K_top (+148), V2 = K_bot (+144), V3 = MN_bot (lat + 64)
    iwt v0_p, #gsu_iso_render_frame + 84
    iwt v1_p, #gsu_iso_render_frame + 148
    iwt v2_p, #gsu_iso_render_frame + 144
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #64
    with r0
    add off_val
    move v3_p, r0

@fin_n_compile:
    iwt uv_m, #UV_MODE_WALL_NS
    iwt tex_i, #2       ; panel_tex_id
    call gsu_iso_compile_fin_quad v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    return
endfunction

function gsu_iso_compile_fin_s
    ; Bank-$70 pointer reading iso_camera::sin_yaw (+2 via frame+0), then Canonical Lattice base (frame+4)
    register ptr
    ; Byte offset 72 (LATTICE_MID_S * 4) added to Canonical Lattice base for South base midpoint MS_bot
    register off_val
    ; Pointer to South foliage fin top-left vector2 (MS_top when sin_yaw >= 0, else k_top)
    register v0_p
    ; Pointer to South foliage fin top-right vector2 (k_top when sin_yaw >= 0, else MS_top)
    register v1_p
    ; Pointer to South foliage fin bottom-right vector2 (k_bot when sin_yaw >= 0, else MS_bot)
    register v2_p
    ; Pointer to South foliage fin bottom-left vector2 (MS_bot when sin_yaw >= 0, else k_bot)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_NS passed to gsu_iso_compile_fin_quad
    register uv_m
    ; Logical texture slot 2 (panel_tex_id foliage cutout slot) passed to gsu_iso_compile_fin_quad
    register tex_i

    ; Read sin_yaw from cam_ptr (frame + 0) + 2
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @fin_s_west
    nop

    ; sin_yaw >= 0 (looking from East):
    ; V0 = MS_top (+92), V1 = K_top (+148), V2 = K_bot (+144), V3 = MS_bot (lat + 72)
    iwt v0_p, #gsu_iso_render_frame + 92
    iwt v1_p, #gsu_iso_render_frame + 148
    iwt v2_p, #gsu_iso_render_frame + 144
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #72
    with r0
    add off_val
    move v3_p, r0
    bra @fin_s_compile
    nop

@fin_s_west:
    ; sin_yaw < 0 (looking from West):
    ; V0 = K_top (+148), V1 = MS_top (+92), V2 = MS_bot (lat + 72), V3 = K_bot (+144)
    iwt v0_p, #gsu_iso_render_frame + 148
    iwt v1_p, #gsu_iso_render_frame + 92
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #72
    with r0
    add off_val
    move v2_p, r0
    iwt v3_p, #gsu_iso_render_frame + 144

@fin_s_compile:
    iwt uv_m, #UV_MODE_WALL_NS
    iwt tex_i, #2       ; panel_tex_id
    call gsu_iso_compile_fin_quad v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    return
endfunction

function gsu_iso_compile_fin_e
    ; Bank-$70 pointer reading iso_camera::cos_yaw (+4 via frame+0), then Canonical Lattice base (frame+4)
    register ptr
    ; Byte offset constant (4 for iso_camera::cos_yaw, then 68 = LATTICE_MID_E * 4 for East base midpoint ME_bot)
    register off_val
    ; Pointer to East foliage fin top-left vector2 (k_top when cos_yaw >= 0, else ME_top)
    register v0_p
    ; Pointer to East foliage fin top-right vector2 (ME_top when cos_yaw >= 0, else k_top)
    register v1_p
    ; Pointer to East foliage fin bottom-right vector2 (ME_bot when cos_yaw >= 0, else k_bot)
    register v2_p
    ; Pointer to East foliage fin bottom-left vector2 (k_bot when cos_yaw >= 0, else ME_bot)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_EW passed to gsu_iso_compile_fin_quad
    register uv_m
    ; Logical texture slot 2 (panel_tex_id foliage cutout slot) passed to gsu_iso_compile_fin_quad
    register tex_i

    ; Read cos_yaw from cam_ptr (frame + 0) + 4
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    iwt off_val, #4
    with r0
    add off_val
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @fin_e_north
    nop

    ; cos_yaw >= 0 (looking from South):
    ; V0 = K_top (+148), V1 = ME_top (+88), V2 = ME_bot (lat + 68), V3 = K_bot (+144)
    iwt v0_p, #gsu_iso_render_frame + 148
    iwt v1_p, #gsu_iso_render_frame + 88
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #68
    with r0
    add off_val
    move v2_p, r0
    iwt v3_p, #gsu_iso_render_frame + 144
    bra @fin_e_compile
    nop

@fin_e_north:
    ; cos_yaw < 0 (looking from North):
    ; V0 = ME_top (+88), V1 = K_top (+148), V2 = K_bot (+144), V3 = ME_bot (lat + 68)
    iwt v0_p, #gsu_iso_render_frame + 88
    iwt v1_p, #gsu_iso_render_frame + 148
    iwt v2_p, #gsu_iso_render_frame + 144
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #68
    with r0
    add off_val
    move v3_p, r0

@fin_e_compile:
    iwt uv_m, #UV_MODE_WALL_EW
    iwt tex_i, #2       ; panel_tex_id
    call gsu_iso_compile_fin_quad v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    return
endfunction

function gsu_iso_compile_fin_w
    ; Bank-$70 pointer reading iso_camera::cos_yaw (+4 via frame+0), then Canonical Lattice base (frame+4)
    register ptr
    ; Byte offset constant (4 for iso_camera::cos_yaw, then 76 = LATTICE_MID_W * 4 for West base midpoint MW_bot)
    register off_val
    ; Pointer to West foliage fin top-left vector2 (MW_top when cos_yaw >= 0, else k_top)
    register v0_p
    ; Pointer to West foliage fin top-right vector2 (k_top when cos_yaw >= 0, else MW_top)
    register v1_p
    ; Pointer to West foliage fin bottom-right vector2 (k_bot when cos_yaw >= 0, else MW_bot)
    register v2_p
    ; Pointer to West foliage fin bottom-left vector2 (MW_bot when cos_yaw >= 0, else k_bot)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_EW passed to gsu_iso_compile_fin_quad
    register uv_m
    ; Logical texture slot 2 (panel_tex_id foliage cutout slot) passed to gsu_iso_compile_fin_quad
    register tex_i

    ; Read cos_yaw from cam_ptr (frame + 0) + 4
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    iwt off_val, #4
    with r0
    add off_val
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @fin_w_north
    nop

    ; cos_yaw >= 0 (looking from South):
    ; V0 = MW_top (+96), V1 = K_top (+148), V2 = K_bot (+144), V3 = MW_bot (lat + 76)
    iwt v0_p, #gsu_iso_render_frame + 96
    iwt v1_p, #gsu_iso_render_frame + 148
    iwt v2_p, #gsu_iso_render_frame + 144
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #76
    with r0
    add off_val
    move v3_p, r0
    bra @fin_w_compile
    nop

@fin_w_north:
    ; cos_yaw < 0 (looking from North):
    ; V0 = K_top (+148), V1 = MW_top (+96), V2 = MW_bot (lat + 76), V3 = K_bot (+144)
    iwt v0_p, #gsu_iso_render_frame + 148
    iwt v1_p, #gsu_iso_render_frame + 96
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt off_val, #76
    with r0
    add off_val
    move v2_p, r0
    iwt v3_p, #gsu_iso_render_frame + 144

@fin_w_compile:
    iwt uv_m, #UV_MODE_WALL_EW
    iwt tex_i, #2       ; panel_tex_id
    call gsu_iso_compile_fin_quad v0_p, v1_p, v2_p, v3_p, uv_m, tex_i
    return
endfunction

; ==============================================================================
; gsu_iso_compile_panel_n
; Compiles North Edge Panel template (1h or 2h).
; In: r1 = is_2h (0 or 1)
; ==============================================================================
function gsu_iso_compile_panel_n is_2h
    ; Edge Panel height flag (0=1h parapet, 1=2h facade), selects panel_lut slot, elevation offset, and V height (ABI input, r1)
    register is_2h = r1
    ; Bank-$70 Canonical Lattice (LATTICE_V2) base pointer (pinned to r14 to avoid spill pressure before 6-arg call)
    register lat_ptr = r14
    ; Bank-$70 pointer reading gsu_iso_render_frame slots (+4, +64, +66, +6, panel_lut, +0) and iso_camera::cos_yaw (+4)
    register ptr
    ; Pointer to reserved 2-byte trap-count header for this North Edge Panel in arch_buf, backfilled after compilation
    register cur_entry_ptr
    ; Byte offset (cur_entry_ptr - arch_traps_ptr) within arch_traps_table stored to map_render_frame::panel_lut
    register entry_off
    ; Byte offset into map_render_frame::panel_lut (is_2h * 2: 0 for North-1h, 2 for North-2h)
    register lut_off
    ; Canonical Lattice byte offset to elevated corner group (32 = +1h LATTICE_ELEV1_C0*4, 48 = +2h LATTICE_ELEV2_C0*4)
    register elev_off
    ; Pointer to North Edge Panel top-left vector2 (E0 when cos_yaw >= 0, else E1)
    register v0_p
    ; Pointer to North Edge Panel top-right vector2 (E1 when cos_yaw >= 0, else E0)
    register v1_p
    ; Pointer to North Edge Panel bottom-right vector2 (B1 when cos_yaw >= 0, else B0)
    register v2_p
    ; Pointer to North Edge Panel bottom-left vector2 (B0 when cos_yaw >= 0, else B1)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_NS passed to gsu_iso_compile_panel_quad
    register uv_m
    ; Bottom-edge V height in Q(16-S).S (gsu_v16_shifted for 1h or gsu_v32_shifted for 2h)
    register v_ht

    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0

    ; Reserve word for trap_count
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move cur_entry_ptr, r0
    inc r0
    inc r0
    stw (ptr)           ; compile_out_ptr += 2

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    stw (ptr)           ; arch_trap_count = 0

    ; entry_offset = cur_entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from cur_entry_ptr
    sub r0
    move entry_off, r0

    ; panel_idx = 0 | is_2h
    from is_2h
    to lut_off
    add is_2h           ; is_2h * 2
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_lut
    with ptr
    add lut_off
    from entry_off
    stw (ptr)

    moves is_2h, is_2h
    bne :+
    nop
    iwt elev_off, #32   ; 1h elev
    lm v_ht, (gsu_v16_shifted)
    bra :++
    nop
:
    iwt elev_off, #48   ; 2h elev
    lm v_ht, (gsu_v32_shifted)
:

    iwt uv_m, #UV_MODE_WALL_NS
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @north_rev
    nop
    ; cos_yaw >= 0: V0=E0, V1=E1, V2=B1, V3=B0
    move v0_p, lat_ptr
    with v0_p
    add elev_off        ; E0
    move v1_p, v0_p
    inc v1_p
    inc v1_p
    inc v1_p
    inc v1_p            ; E1
    move v2_p, lat_ptr
    inc v2_p
    inc v2_p
    inc v2_p
    inc v2_p            ; B1
    move v3_p, lat_ptr  ; B0
    bra @north_do
    nop
@north_rev:
    ; cos_yaw < 0: V0=E1, V1=E0, V2=B0, V3=B1
    move v1_p, lat_ptr
    with v1_p
    add elev_off        ; E0
    move v0_p, v1_p
    inc v0_p
    inc v0_p
    inc v0_p
    inc v0_p            ; E1
    move v2_p, lat_ptr  ; B0
    move v3_p, lat_ptr
    inc v3_p
    inc v3_p
    inc v3_p
    inc v3_p            ; B1
@north_do:
    call gsu_iso_compile_panel_quad v0_p, v1_p, v2_p, v3_p, uv_m, v_ht

    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    from r0
    stw (cur_entry_ptr)
    return
endfunction

; ==============================================================================
; gsu_iso_compile_panel_e
; Compiles East Edge Panel template (1h or 2h).
; In: r1 = is_2h (0 or 1)
; ==============================================================================
function gsu_iso_compile_panel_e is_2h
    ; Edge Panel height flag (0=1h parapet, 1=2h facade), selects panel_lut slot, elevation offset, and V height (ABI input, r1)
    register is_2h = r1
    ; Bank-$70 Canonical Lattice (LATTICE_V2) base pointer (pinned to r14 to avoid spill pressure before 6-arg call)
    register lat_ptr = r14
    ; Bank-$70 pointer reading gsu_iso_render_frame slots (+4, +64, +66, +6, panel_lut, +0) and iso_camera::sin_yaw (+2)
    register ptr
    ; Pointer to reserved 2-byte trap-count header for this East Edge Panel in arch_buf, backfilled after compilation
    register cur_entry_ptr
    ; Byte offset (cur_entry_ptr - arch_traps_ptr) within arch_traps_table stored to map_render_frame::panel_lut
    register entry_off
    ; Byte offset into map_render_frame::panel_lut (4 + is_2h * 2: 4 for East-1h, 6 for East-2h)
    register lut_off
    ; Canonical Lattice byte offset to elevated corner group (32 = +1h LATTICE_ELEV1_C0*4, 48 = +2h LATTICE_ELEV2_C0*4)
    register elev_off
    ; Pointer to East Edge Panel top-left vector2 (E2 when sin_yaw >= 0, else E1)
    register v0_p
    ; Pointer to East Edge Panel top-right vector2 (E1 when sin_yaw >= 0, else E2)
    register v1_p
    ; Pointer to East Edge Panel bottom-right vector2 (B1 when sin_yaw >= 0, else B2)
    register v2_p
    ; Pointer to East Edge Panel bottom-left vector2 (B2 when sin_yaw >= 0, else B1)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_EW passed to gsu_iso_compile_panel_quad
    register uv_m
    ; Bottom-edge V height in Q(16-S).S (gsu_v16_shifted for 1h or gsu_v32_shifted for 2h)
    register v_ht

    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move cur_entry_ptr, r0
    inc r0
    inc r0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from cur_entry_ptr
    sub r0
    move entry_off, r0

    ; panel_idx = 2 | is_2h -> byte offset = 4 + is_2h * 2
    from is_2h
    to lut_off
    add is_2h
    iwt r0, #4
    with lut_off
    add r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_lut
    with ptr
    add lut_off
    from entry_off
    stw (ptr)

    moves is_2h, is_2h
    bne :+
    nop
    iwt elev_off, #32
    lm v_ht, (gsu_v16_shifted)
    bra :++
    nop
:
    iwt elev_off, #48
    lm v_ht, (gsu_v32_shifted)
:

    iwt uv_m, #UV_MODE_WALL_EW
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @east_rev
    nop
    ; sin_yaw >= 0: V0=E2, V1=E1, V2=B1, V3=B2
    move v0_p, lat_ptr
    with v0_p
    add elev_off
    iwt r0, #8
    with v0_p
    add r0              ; E2
    move v1_p, lat_ptr
    with v1_p
    add elev_off
    inc v1_p
    inc v1_p
    inc v1_p
    inc v1_p            ; E1
    move v2_p, lat_ptr
    inc v2_p
    inc v2_p
    inc v2_p
    inc v2_p            ; B1
    move v3_p, lat_ptr
    iwt r0, #8
    with v3_p
    add r0              ; B2
    bra @east_do
    nop
@east_rev:
    ; sin_yaw < 0: V0=E1, V1=E2, V2=B2, V3=B1
    move v0_p, lat_ptr
    with v0_p
    add elev_off
    inc v0_p
    inc v0_p
    inc v0_p
    inc v0_p            ; E1
    move v1_p, lat_ptr
    with v1_p
    add elev_off
    iwt r0, #8
    with v1_p
    add r0              ; E2
    move v2_p, lat_ptr
    iwt r0, #8
    with v2_p
    add r0              ; B2
    move v3_p, lat_ptr
    inc v3_p
    inc v3_p
    inc v3_p
    inc v3_p            ; B1
@east_do:
    call gsu_iso_compile_panel_quad v0_p, v1_p, v2_p, v3_p, uv_m, v_ht

    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    from r0
    stw (cur_entry_ptr)
    return
endfunction

; ==============================================================================
; gsu_iso_compile_panel_s
; Compiles South Edge Panel template (1h or 2h).
; In: r1 = is_2h (0 or 1)
; ==============================================================================
function gsu_iso_compile_panel_s is_2h
    ; Edge Panel height flag (0=1h parapet, 1=2h facade), selects panel_lut slot, elevation offset, and V height (ABI input, r1)
    register is_2h = r1
    ; Bank-$70 Canonical Lattice (LATTICE_V2) base pointer (pinned to r14 to avoid spill pressure before 6-arg call)
    register lat_ptr = r14
    ; Bank-$70 pointer reading gsu_iso_render_frame slots (+4, +64, +66, +6, panel_lut, +0) and iso_camera::cos_yaw (+4)
    register ptr
    ; Pointer to reserved 2-byte trap-count header for this South Edge Panel in arch_buf, backfilled after compilation
    register cur_entry_ptr
    ; Byte offset (cur_entry_ptr - arch_traps_ptr) within arch_traps_table stored to map_render_frame::panel_lut
    register entry_off
    ; Byte offset into map_render_frame::panel_lut (8 + is_2h * 2: 8 for South-1h, 10 for South-2h)
    register lut_off
    ; Canonical Lattice byte offset to elevated corner group (32 = +1h LATTICE_ELEV1_C0*4, 48 = +2h LATTICE_ELEV2_C0*4)
    register elev_off
    ; Pointer to South Edge Panel top-left vector2 (E3 when cos_yaw >= 0, else E2)
    register v0_p
    ; Pointer to South Edge Panel top-right vector2 (E2 when cos_yaw >= 0, else E3)
    register v1_p
    ; Pointer to South Edge Panel bottom-right vector2 (B2 when cos_yaw >= 0, else B3)
    register v2_p
    ; Pointer to South Edge Panel bottom-left vector2 (B3 when cos_yaw >= 0, else B2)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_NS passed to gsu_iso_compile_panel_quad
    register uv_m
    ; Bottom-edge V height in Q(16-S).S (gsu_v16_shifted for 1h or gsu_v32_shifted for 2h)
    register v_ht

    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move cur_entry_ptr, r0
    inc r0
    inc r0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from cur_entry_ptr
    sub r0
    move entry_off, r0

    ; panel_idx = 4 | is_2h -> byte offset = 8 + is_2h * 2
    from is_2h
    to lut_off
    add is_2h
    iwt r0, #8
    with lut_off
    add r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_lut
    with ptr
    add lut_off
    from entry_off
    stw (ptr)

    moves is_2h, is_2h
    bne :+
    nop
    iwt elev_off, #32
    lm v_ht, (gsu_v16_shifted)
    bra :++
    nop
:
    iwt elev_off, #48
    lm v_ht, (gsu_v32_shifted)
:

    iwt uv_m, #UV_MODE_WALL_NS
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @south_rev
    nop
    ; cos_yaw >= 0: V0=E3, V1=E2, V2=B2, V3=B3
    move v0_p, lat_ptr
    with v0_p
    add elev_off
    iwt r0, #12
    with v0_p
    add r0              ; E3
    move v1_p, lat_ptr
    with v1_p
    add elev_off
    iwt r0, #8
    with v1_p
    add r0              ; E2
    move v2_p, lat_ptr
    iwt r0, #8
    with v2_p
    add r0              ; B2
    move v3_p, lat_ptr
    iwt r0, #12
    with v3_p
    add r0              ; B3
    bra @south_do
    nop
@south_rev:
    ; cos_yaw < 0: V0=E2, V1=E3, V2=B3, V3=B2
    move v0_p, lat_ptr
    with v0_p
    add elev_off
    iwt r0, #8
    with v0_p
    add r0              ; E2
    move v1_p, lat_ptr
    with v1_p
    add elev_off
    iwt r0, #12
    with v1_p
    add r0              ; E3
    move v2_p, lat_ptr
    iwt r0, #12
    with v2_p
    add r0              ; B3
    move v3_p, lat_ptr
    iwt r0, #8
    with v3_p
    add r0              ; B2
@south_do:
    call gsu_iso_compile_panel_quad v0_p, v1_p, v2_p, v3_p, uv_m, v_ht

    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    from r0
    stw (cur_entry_ptr)
    return
endfunction

; ==============================================================================
; gsu_iso_compile_panel_w
; Compiles West Edge Panel template (1h or 2h).
; In: r1 = is_2h (0 or 1)
; ==============================================================================
function gsu_iso_compile_panel_w is_2h
    ; Edge Panel height flag (0=1h parapet, 1=2h facade), selects panel_lut slot, elevation offset, and V height (ABI input, r1)
    register is_2h = r1
    ; Bank-$70 Canonical Lattice (LATTICE_V2) base pointer (pinned to r14 to avoid spill pressure before 6-arg call)
    register lat_ptr = r14
    ; Bank-$70 pointer reading gsu_iso_render_frame slots (+4, +64, +66, +6, panel_lut, +0) and iso_camera::sin_yaw (+2)
    register ptr
    ; Pointer to reserved 2-byte trap-count header for this West Edge Panel in arch_buf, backfilled after compilation
    register cur_entry_ptr
    ; Byte offset (cur_entry_ptr - arch_traps_ptr) within arch_traps_table stored to map_render_frame::panel_lut
    register entry_off
    ; Byte offset into map_render_frame::panel_lut (12 + is_2h * 2: 12 for West-1h, 14 for West-2h)
    register lut_off
    ; Canonical Lattice byte offset to elevated corner group (32 = +1h LATTICE_ELEV1_C0*4, 48 = +2h LATTICE_ELEV2_C0*4)
    register elev_off
    ; Pointer to West Edge Panel top-left vector2 (E3 when sin_yaw >= 0, else E0)
    register v0_p
    ; Pointer to West Edge Panel top-right vector2 (E0 when sin_yaw >= 0, else E3)
    register v1_p
    ; Pointer to West Edge Panel bottom-right vector2 (B0 when sin_yaw >= 0, else B3)
    register v2_p
    ; Pointer to West Edge Panel bottom-left vector2 (B3 when sin_yaw >= 0, else B0)
    register v3_p
    ; Vertical wall UV mode UV_MODE_WALL_EW passed to gsu_iso_compile_panel_quad
    register uv_m
    ; Bottom-edge V height in Q(16-S).S (gsu_v16_shifted for 1h or gsu_v32_shifted for 2h)
    register v_ht

    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move cur_entry_ptr, r0
    inc r0
    inc r0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from cur_entry_ptr
    sub r0
    move entry_off, r0

    ; panel_idx = 6 | is_2h -> byte offset = 12 + is_2h * 2
    from is_2h
    to lut_off
    add is_2h
    iwt r0, #12
    with lut_off
    add r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_lut
    with ptr
    add lut_off
    from entry_off
    stw (ptr)

    moves is_2h, is_2h
    bne :+
    nop
    iwt elev_off, #32
    lm v_ht, (gsu_v16_shifted)
    bra :++
    nop
:
    iwt elev_off, #48
    lm v_ht, (gsu_v32_shifted)
:

    iwt uv_m, #UV_MODE_WALL_EW
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @west_rev
    nop
    ; sin_yaw >= 0: V0=E3, V1=E0, V2=B0, V3=B3
    move v0_p, lat_ptr
    with v0_p
    add elev_off
    iwt r0, #12
    with v0_p
    add r0              ; E3
    move v1_p, lat_ptr
    with v1_p
    add elev_off        ; E0
    move v2_p, lat_ptr  ; B0
    move v3_p, lat_ptr
    iwt r0, #12
    with v3_p
    add r0              ; B3
    bra @west_do
    nop
@west_rev:
    ; sin_yaw < 0: V0=E0, V1=E3, V2=B3, V3=B0
    move v0_p, lat_ptr
    with v0_p
    add elev_off        ; E0
    move v1_p, lat_ptr
    with v1_p
    add elev_off
    iwt r0, #12
    with v1_p
    add r0              ; E3
    move v2_p, lat_ptr
    iwt r0, #12
    with v2_p
    add r0              ; B3
    move v3_p, lat_ptr  ; B0
@west_do:
    call gsu_iso_compile_panel_quad v0_p, v1_p, v2_p, v3_p, uv_m, v_ht

    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    from r0
    stw (cur_entry_ptr)
    return
endfunction

; ==============================================================================
; gsu_iso_compile_edge_panels
; Compiles all 8 canonical Edge Panel templates into arch_buf.
; ==============================================================================
function gsu_iso_compile_edge_panels
    ; Edge Panel height flag (0=1h parapet, 1=2h facade) passed to gsu_iso_compile_panel_{n,e,s,w}
    register is_2h

    iwt is_2h, #0
    call gsu_iso_compile_panel_n is_2h
    iwt is_2h, #1
    call gsu_iso_compile_panel_n is_2h

    iwt is_2h, #0
    call gsu_iso_compile_panel_e is_2h
    iwt is_2h, #1
    call gsu_iso_compile_panel_e is_2h

    iwt is_2h, #0
    call gsu_iso_compile_panel_s is_2h
    iwt is_2h, #1
    call gsu_iso_compile_panel_s is_2h

    iwt is_2h, #0
    call gsu_iso_compile_panel_w is_2h
    iwt is_2h, #1
    call gsu_iso_compile_panel_w is_2h
    return
endfunction

; ==============================================================================
; mg_cover_round src, kind, neg
; Converts a Q2.14 trig value to a template basis component rounded AWAY from
; zero (ceil of magnitude) and stores it at (r3), then advances r3 by 2.
;   kind = 1: value = src / 2^9  (32 * trig)
;   kind = 2: value = src / 2^10 (16 * trig)
;   neg  = 1: store the negated result
; Clobbers: r0, r4
; ==============================================================================
.macro mg_cover_round src, kind, neg
    from src
    add #0
    bpl :+
    nop
    ; negative: -ceil(-src / 2^k)
    not
    inc r0
    iwt r4, #((1 << (8 + kind)) - 1)
    add r4
    hib
    lsr
  .if kind = 2
    lsr
  .endif
    not
    inc r0
    bra :++
    nop
:
    ; non-negative: ceil(src / 2^k)
    iwt r4, #((1 << (8 + kind)) - 1)
    add r4
    hib
    lsr
  .if kind = 2
    lsr
  .endif
:
  .if neg
    not
    inc r0
  .endif
    stw (r3)
    inc r3
    inc r3
.endmacro

; ==============================================================================
; gsu_iso_compile_archetypes
; Compares cam_ptr->yaw with cached_yaw_ptr.
; When unchanged: returns 0 immediately (zero compilation cycles).
; When changed:
;   - Updates cached_yaw_ptr
;   - Updates basis_ptr (Sx, Sz, Sy)
;   - Populates lattice_ptr (LATTICE_V2)
;   - Computes archetype screen bounding box relative to anchor
;   - Compiles PRIM_FLAT, ARCH_SKIRT_NS, and ARCH_SKIRT_EW into arch_traps_ptr
;   - Returns 1 (dirty recompiled)
; ==============================================================================
; ==============================================================================
; gsu_iso_compile_merged_skirt
; Pre-compiles a 3-trapezoid vertical skirt template (top cap, stretchable middle
; vertical strip, bottom cap) so any drop >= 2 cliff renders in <= 3 traps total
; instead of drop * 3..4 traps.
;
; In:
;   r1 = v0_ptr         (left-top corner vector2 in LATTICE_V2)
;   r2 = v1_ptr         (right-top corner vector2 in LATTICE_V2)
;   r3 = ref_trap_ptr   (skirt_ns_traps or skirt_ew_traps for du_dx/dv_dx)
;   r4 = out_merged_ptr (gsu_merged_skirt_ns or gsu_merged_skirt_ew)
;   r5 = ref_count      (0 if face is culled/edge-on)
; ==============================================================================
function gsu_iso_compile_merged_skirt
    ; Bank-$70 pointer to left-top Canonical Lattice vector2 (x0, y0) in LATTICE_V2 (ABI input, r1)
    register v0_ptr = r1
    ; Bank-$70 pointer to right-top Canonical Lattice vector2 (x1, y1) in LATTICE_V2 (ABI input, r2)
    register v1_ptr = r2
    ; Bank-$70 pointer to reference 1h Cell Skirt cached_trap for copying du_dx (+20) and dv_dx (+22) (ABI input, r3)
    register ref_trap_ptr = r3
    ; Bank-$70 pointer to output merged_skirt_cache, spilled to gsu_ms_out_ptr before r4 is reused (ABI input, r4)
    register out_merged_ptr = r4
    ; Reference 1h Cell Skirt Scanline Trapezoid count (0..4; 0 writes valid=0 and returns) (ABI input, r5)
    register ref_count = r5
    ; Multiplier operand for fmult (Q0.16 reciprocals 1/14, 1/dy) and lmult (dv_dy) (hardware-pinned r6)
    register mul_b = r6
    ; Signed 16-bit low product from lmult receiving dy * dv_dy in Q(16-S).S, aliased with out_merged_ptr (hardware-pinned r4)
    register mul_lo = r4
    ; Bank-$70 word cursor reading ref_trap du_dx/dv_dx and writing merged_skirt_cache header and top/mid/bot traps
    register ptr
    ; Left-top Canonical Lattice corner screen Y (gsu_ms_y0, signed pixels) used to classify slope and |y1 - y0|
    register y0_val
    ; Right-top Canonical Lattice corner screen Y (gsu_ms_y1, signed pixels) compared with y0_val for slope case
    register y1_val
    ; Positive vertical scanline delta (integer pixels): #14 for dv_dy lookup, then top-edge slope span |y1 - y0| (1..16)
    register dy_val
    ; Right-top Canonical Lattice corner screen X (gsu_ms_x1, signed pixels) for sloped cap dx_slope calculation
    register x1_val
    ; Left-top Canonical Lattice corner screen X (gsu_ms_x0, signed pixels) for sloped cap dx_slope calculation
    register x0_val
    ; Sloped cap edge X-step per scanline (signed Q8.8) written to top_trap and bot_trap edge slopes
    register dx_slope
    ; Sloped cap left-edge U-step per scanline (+/-$2000/dy, signed Q8.8 across 32 texels) for bot_trap/top_trap du_dy
    register du_slope
    ; Vertical Texture Atlas V advance across dy_val scanlines (dy_val * dv_dy in Q(16-S).S) for mid_trap/bot_trap vL_start
    register v_dy

    sm (gsu_ms_out_ptr), out_merged_ptr
    moves ref_count, ref_count
    bne @ms_not_culled
    nop
    ibt r0, #0
    stw (out_merged_ptr)    ; valid = 0
    return

@ms_not_culled:
    ; Load (x0, y0) from v0_ptr and (x1, y1) from v1_ptr
    ldw (v0_ptr)
    sm (gsu_ms_x0), r0
    inc v0_ptr
    inc v0_ptr
    ldw (v0_ptr)
    sm (gsu_ms_y0), r0

    ldw (v1_ptr)
    sm (gsu_ms_x1), r0
    inc v1_ptr
    inc v1_ptr
    ldw (v1_ptr)
    sm (gsu_ms_y1), r0

    ; Copy exact du_dx (+20) and dv_dx (+22) from compiled 1h reference trap
    iwt r0, #20
    from ref_trap_ptr
    to ptr
    add r0
    ldw (ptr)
    sm (gsu_ms_du_dx), r0
    inc ptr
    inc ptr
    ldw (ptr)
    sm (gsu_ms_dv_dx), r0

    ; dv_dy_wall = fmult(gsu_v16_shifted, recip[14])
    ibt dy_val, #14
    reciprocal_lookup_rom dy_val, mul_b
    lm r0, (gsu_v16_shifted)
    fmult
    sm (gsu_ms_dv_dy), r0

    ; Mark valid = 1
    lm ptr, (gsu_ms_out_ptr)
    ibt r0, #1
    stw (ptr)

    ; Compare y1 vs y0
    lm y0_val, (gsu_ms_y0)
    lm y1_val, (gsu_ms_y1)
    from y1_val
    sub y0_val
    bne @ms_sloped
    nop

    ; --- Case 0: Flat top/bottom (y0 == y1, dy_slope = 0, mid_trap only!) ---
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; dy_slope = 0

    lm ptr, (gsu_ms_out_ptr)
    iwt r0, #merged_skirt_cache::mid_trap
    with ptr
    add r0
    lm r0, (gsu_ms_y0)
    stw (ptr)               ; +0: dy_start
    inc ptr
    inc ptr
    ibt r0, #14
    stw (ptr)               ; +2: line_count (patched at render time)
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +8: dxL_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +10: dxR_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +14: vL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +16: du_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dy)
    stw (ptr)               ; +18: dv_dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    return

@ms_sloped:
    ; r0 = y1 - y0 (non-zero)
    moves r0, r0
    bpl @ms_case_down
    nop
    iwt r15, #@ms_case_up
    nop

; --- Case 1: y0 < y1 (top edge slopes DOWN to the right, dy = y1 - y0 > 0) ---
@ms_case_down:
    move dy_val, r0         ; dy > 0
    sm (gsu_ms_dy), dy_val
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; dy_slope = dy

    ; Compute dx_slope = ((x1 - x0) << 8) / dy, du_slope = $2000 / dy
    lm x1_val, (gsu_ms_x1)
    lm x0_val, (gsu_ms_x0)
    from x1_val
    sub x0_val
    cft_to_q88
    move dx_slope, r0       ; (x1 - x0) << 8
    iwt du_slope, #$2000

    from dy_val
    sub #1
    beq @ms_d_slopes_ok
    nop
    from dy_val
    sub #2
    beq @ms_d_div2
    nop
    reciprocal_lookup_rom dy_val, mul_b
    from dx_slope
    to dx_slope
    fmult
    from du_slope
    to du_slope
    fmult
    bra @ms_d_slopes_ok
    nop
@ms_d_div2:
    with dx_slope
    asr
    with du_slope
    asr
@ms_d_slopes_ok:
    ; v_dy = dy * dv_dy_wall
    lm mul_b, (gsu_ms_dv_dy)
    from dy_val
    lmult                   ; mul_lo = dy * dv_dy_wall
    move v_dy, mul_lo

    ; Write top_trap (+4): [y0, y1), xL=x0, xR=x0, dxL=0, dxR=dx_slope, uL=0, vL=0, du_dy=0, dv_dy=dv_dy_wall
    lm ptr, (gsu_ms_out_ptr)
    iwt r0, #merged_skirt_cache::top_trap
    with ptr
    add r0
    lm r0, (gsu_ms_y0)
    stw (ptr)               ; +0: dy_start
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; +2: line_count = dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +8: dxL_dy = 0
    inc ptr
    inc ptr
    from dx_slope
    stw (ptr)               ; +10: dxR_dy = dx_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +14: vL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +16: du_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dy)
    stw (ptr)               ; +18: dv_dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    inc ptr
    inc ptr

    ; Write mid_trap (+30): dy_start=y1, xL=x0, xR=x1, dxL=0, dxR=0, uL=0, vL=v_dy, du_dy=0, dv_dy=dv_dy_wall
    lm r0, (gsu_ms_y1)
    stw (ptr)               ; +0: dy_start
    inc ptr
    inc ptr
    ibt r0, #14
    stw (ptr)               ; +2: line_count (patched at render time)
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +8: dxL_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +10: dxR_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    from v_dy
    stw (ptr)               ; +14: vL_start = v_dy
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +16: du_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dy)
    stw (ptr)               ; +18: dv_dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    inc ptr
    inc ptr

    ; Write bot_trap (+56): dy_start=y0+14, line_count=dy, xL=x0, xR=x1, dxL=dx_slope, dxR=0, uL=0, vL=v16, du_dy=du_slope, dv_dy=0
    lm r0, (gsu_ms_y0)
    add #14
    stw (ptr)               ; +0: dy_start = y0 + 14
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; +2: line_count = dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    from dx_slope
    stw (ptr)               ; +8: dxL_dy = dx_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +10: dxR_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted)
    stw (ptr)               ; +14: vL_start = v16
    inc ptr
    inc ptr
    from du_slope
    stw (ptr)               ; +16: du_dy = du_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +18: dv_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    return

; --- Case 2: y0 > y1 (top edge slopes UP to the right, dy = y0 - y1 > 0) ---
@ms_case_up:
    from y0_val
    sub y1_val
    move dy_val, r0         ; dy = y0 - y1 > 0
    sm (gsu_ms_dy), dy_val
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; dy_slope = dy

    ; Compute dx_slope = ((x0 - x1) << 8) / dy (neg), du_slope = (-$2000) / dy (neg)
    lm x0_val, (gsu_ms_x0)
    lm x1_val, (gsu_ms_x1)
    from x0_val
    sub x1_val
    cft_to_q88
    move dx_slope, r0       ; (x0 - x1) << 8 (negative)
    iwt du_slope, #$E000    ; -$2000

    from dy_val
    sub #1
    beq @ms_u_slopes_ok
    nop
    from dy_val
    sub #2
    beq @ms_u_div2
    nop
    reciprocal_lookup_rom dy_val, mul_b
    from dx_slope
    to dx_slope
    fmult
    from du_slope
    to du_slope
    fmult
    bra @ms_u_slopes_ok
    nop
@ms_u_div2:
    with dx_slope
    asr
    with du_slope
    asr
@ms_u_slopes_ok:
    ; v_dy = dy * dv_dy_wall
    lm mul_b, (gsu_ms_dv_dy)
    from dy_val
    lmult
    move v_dy, mul_lo

    ; Write top_trap (+4): [y1, y0), xL=x1, xR=x1, dxL=dx_slope, dxR=0, uL=$2000, vL=0, du_dy=du_slope, dv_dy=0
    lm ptr, (gsu_ms_out_ptr)
    iwt r0, #merged_skirt_cache::top_trap
    with ptr
    add r0
    lm r0, (gsu_ms_y1)
    stw (ptr)               ; +0: dy_start
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; +2: line_count = dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    from dx_slope
    stw (ptr)               ; +8: dxL_dy = dx_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +10: dxR_dy = 0
    inc ptr
    inc ptr
    iwt r0, #$2000
    stw (ptr)               ; +12: uL_start = $2000
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +14: vL_start = 0
    inc ptr
    inc ptr
    from du_slope
    stw (ptr)               ; +16: du_dy = du_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +18: dv_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    inc ptr
    inc ptr

    ; Write mid_trap (+30): dy_start=y0, xL=x0, xR=x1, dxL=0, dxR=0, uL=0, vL=0, du_dy=0, dv_dy=dv_dy_wall
    lm r0, (gsu_ms_y0)
    stw (ptr)               ; +0: dy_start
    inc ptr
    inc ptr
    ibt r0, #14
    stw (ptr)               ; +2: line_count (patched at render time)
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +8: dxL_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +10: dxR_dy = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +14: vL_start = 0
    inc ptr
    inc ptr
    stw (ptr)               ; +16: du_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dy)
    stw (ptr)               ; +18: dv_dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    inc ptr
    inc ptr

    ; Write bot_trap (+56): dy_start=y1+14, line_count=dy, xL=x0, xR=x1, dxL=0, dxR=dx_slope, uL=0, vL=v16-v_dy, du_dy=0, dv_dy=dv_dy_wall
    lm r0, (gsu_ms_y1)
    add #14
    stw (ptr)               ; +0: dy_start = y1 + 14
    inc ptr
    inc ptr
    from dy_val
    stw (ptr)               ; +2: line_count = dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x0)
    cft_to_q88
    stw (ptr)               ; +4: xL_start
    inc ptr
    inc ptr
    lm r0, (gsu_ms_x1)
    cft_to_q88
    stw (ptr)               ; +6: xR_start
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +8: dxL_dy = 0
    inc ptr
    inc ptr
    from dx_slope
    stw (ptr)               ; +10: dxR_dy = dx_slope
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +12: uL_start = 0
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted)
    sub v_dy
    stw (ptr)               ; +14: vL_start = v16 - v_dy
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +16: du_dy = 0
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dy)
    stw (ptr)               ; +18: dv_dy
    inc ptr
    inc ptr
    lm r0, (gsu_ms_du_dx)
    stw (ptr)               ; +20: du_dx
    inc ptr
    inc ptr
    lm r0, (gsu_ms_dv_dx)
    stw (ptr)               ; +22: dv_dx
    inc ptr
    inc ptr
    ibt r0, #0
    stw (ptr)               ; +24: tex_id
    return
endfunction

; ==============================================================================
; gsu_iso_flush_trap_batch
; Flushes all queued trapezoids in `gsu_trap_batch_buf` in a single 512B-cached
; rasterizer pass, then resets `gsu_trap_batch_count = 0` and `gsu_trap_batch_ptr`.
; ==============================================================================
function gsu_iso_flush_trap_batch
    ; Bank-$70 base pointer to gsu_trap_batch_buf (14-byte trap_batch_entry queue) (callee ABI arg, r1)
    register batch_buf = r1
    ; Queued Scanline Trapezoid count from gsu_trap_batch_count (0..GSU_TRAP_BATCH_CAP) (callee ABI arg, r2)
    register batch_cnt = r2
    ; Active Frame Half (0=Pass 0 left, 1=Pass 1 right) from map_render_frame::frame_half (callee ABI arg, r7)
    register frame_half = r7

    lm batch_cnt, (gsu_trap_batch_count)
    moves batch_cnt, batch_cnt
    bne :+
    nop
    return
:
    iwt batch_buf, #gsu_trap_batch_buf
    lm frame_half, (gsu_iso_render_frame + map_render_frame::frame_half)
    lm r0, (gsu_trap_batch_mode)
    moves r0, r0
    bne @fl_flat_batch
    nop
    _gsu_iso_draw_trap_batch
    bra @fl_reset
    nop
@fl_flat_batch:
    call draw_flat_trap_batch
@fl_reset:
    ibt r0, #0
    sm (gsu_trap_batch_count), r0
    iwt r0, #gsu_trap_batch_buf
    sm (gsu_trap_batch_ptr), r0
    return
endfunction

; ==============================================================================
; gsu_iso_queue_trap
; Appends one trapezoid to `gsu_trap_batch_buf` and auto-flushes when full or
; when switching between textured (`tex_id < $F0`) and flat-color (`tex_id >= $F0`).
; Preserves r1..r9, r12, r14 across the call (clobbers only r0, r11, r13).
;
; In:
;   r1 = trap_ptr
;   r2 = line_count (0 = read from trap_ptr + 2)
;   r3 = anchor_x
;   r4 = anchor_y
;   r5 = u_offset
;   r6 = v_offset
;   r7 = tex_id ($00..$EF = texture atlas ID, $F0..$FF = solid palette color)
; ==============================================================================
function gsu_iso_queue_trap
    ; Bank-$70 pointer to pre-compiled cached_trap Scanline Trapezoid template (ABI input, r1, preserved)
    register trap_ptr = r1
    ; Scanline count override (0 uses cached_trap::line_count from trap_ptr + 2) (ABI input, r2, preserved)
    register line_count = r2
    ; Signed 16-bit Map Cell screen anchor X (pixels), biased by -128*frame_half to Q8.8 anchor_x_eff (ABI input, r3, preserved)
    register anchor_x = r3
    ; Signed 16-bit Map Cell screen anchor Y (pixels) stored to trap_batch_entry::anchor_y (ABI input, r4, preserved)
    register anchor_y = r4
    ; World-space Texture Atlas U offset in signed Q8.8 stored to trap_batch_entry::u_offset (ABI input, r5, preserved)
    register u_offset = r5
    ; World-space Texture Atlas V offset in Q(16-S).S stored to trap_batch_entry::v_offset (ABI input, r6, preserved)
    register v_offset = r6
    ; Texture Table ID ($00..$EF = Texture Descriptor, $F0..$FF = flat palette color) (ABI input, r7, preserved)
    register tex_id = r7
    ; Batch write cursor and threshold scratch ($00F0, gsu_trap_batch_mode/ptr/cap) (pinned to r11 to preserve r1..r9, r12, r14)
    register batch_ptr = r11
    ; Target render mode (0=textured, 1=flat-color), triggers flush on mode switch (pinned to r13 to preserve r1..r9, r12, r14)
    register target_mode = r13

    .align 16, $01
@qt_cbr_start:
    cache

    ; Determine target batch mode: 0 if tex_id < $F0, 1 if tex_id >= $F0
    iwt batch_ptr, #$00F0
    from tex_id
    cmp batch_ptr
    blt @qt_mode_tex
    nop
    ibt target_mode, #1
    bra @qt_mode_chk
    nop
@qt_mode_tex:
    ibt target_mode, #0
@qt_mode_chk:
    lm r0, (gsu_trap_batch_count)
    moves r0, r0
    beq @qt_set_mode
    nop
    lm batch_ptr, (gsu_trap_batch_mode)
    from target_mode
    cmp batch_ptr
    beq @qt_mode_ok
    nop
    ; Mode transition: flush pending homogeneous batch before queuing new mode
    ; (sfx-optimizer auto-saves live trap_ptr..tex_id & target_mode; preserve caller r8,r9,r12,r14)
    gsu_stack_push r8
    gsu_stack_push r9
    gsu_stack_push r12
    gsu_stack_push r14
    call gsu_iso_flush_trap_batch
    gsu_stack_pop r14
    gsu_stack_pop r12
    gsu_stack_pop r9
    gsu_stack_pop r8
@qt_set_mode:
    sm (gsu_trap_batch_mode), target_mode
@qt_mode_ok:
    lm batch_ptr, (gsu_trap_batch_ptr)
    from trap_ptr
    stw (batch_ptr)         ; +0: trap_ptr
    inc batch_ptr
    inc batch_ptr

    moves line_count, line_count
    bne @qt_lc_ready
    nop
    from trap_ptr
    add #2
    ldw (r0)                ; read trap_ptr->line_count
    bra @qt_lc_store
    nop
@qt_lc_ready:
    move r0, line_count
@qt_lc_store:
    stw (batch_ptr)         ; +2: line_count
    inc batch_ptr
    inc batch_ptr

    ; Pre-bias anchor_x_eff = ((anchor_x - 128 * frame_half) & $FF) << 8
    lm r0, (gsu_iso_render_frame + map_render_frame::frame_half)
    moves r0, r0
    beq @qt_x_pass0
    nop
    ibt r0, #$80            ; -128
    add anchor_x
    bra @qt_x_pack
    nop
@qt_x_pass0:
    move r0, anchor_x
@qt_x_pack:
    lob
    swap
    stw (batch_ptr)         ; +4: anchor_x_eff
    inc batch_ptr
    inc batch_ptr

    from anchor_y
    stw (batch_ptr)         ; +6: anchor_y
    inc batch_ptr
    inc batch_ptr
    from u_offset
    stw (batch_ptr)         ; +8: u_offset
    inc batch_ptr
    inc batch_ptr
    from v_offset
    stw (batch_ptr)         ; +10: v_offset
    inc batch_ptr
    inc batch_ptr
    from tex_id
    stw (batch_ptr)         ; +12: tex_id
    inc batch_ptr
    inc batch_ptr
    sm (gsu_trap_batch_ptr), batch_ptr

    lm r0, (gsu_trap_batch_count)
    inc r0
    sm (gsu_trap_batch_count), r0
    iwt batch_ptr, #GSU_TRAP_BATCH_CAP
    cmp batch_ptr
    blt @qt_done
    nop

    ; Rare auto-flush (1 in GSU_TRAP_BATCH_CAP traps): preserve caller registers r1..r9, r12, r14
    gsu_stack_push r1
    gsu_stack_push r2
    gsu_stack_push r3
    gsu_stack_push r4
    gsu_stack_push r5
    gsu_stack_push r6
    gsu_stack_push r7
    gsu_stack_push r8
    gsu_stack_push r9
    gsu_stack_push r12
    gsu_stack_push r14
    call gsu_iso_flush_trap_batch
    gsu_stack_pop r14
    gsu_stack_pop r12
    gsu_stack_pop r9
    gsu_stack_pop r8
    gsu_stack_pop r7
    gsu_stack_pop r6
    gsu_stack_pop r5
    gsu_stack_pop r4
    gsu_stack_pop r3
    gsu_stack_pop r2
    gsu_stack_pop r1
@qt_done:
    return
endfunction

; ==============================================================================
; gsu_iso_stamp_merged_skirt
; Queues a merged vertical skirt of height drop >= 2 in <= 3 batch entries.
;
; In:
;   r1 = merged_ptr (gsu_merged_skirt_ns or gsu_merged_skirt_ew)
;   r2 = drop (>= 2)
;   r3 = skirt_tex_id
;   r5 = u_offset (Q8.8)
; ==============================================================================
function gsu_iso_stamp_merged_skirt
    ; Bank-$70 pointer to pre-compiled merged_skirt_cache (gsu_merged_skirt_ns/ew), spilled to gsu_ms_out_ptr (ABI input, r1)
    register merged_ptr = r1
    ; Cell Skirt drop height in 1h Base Elevation steps (2..15), spilled to gsu_ms_drop (ABI input, r2)
    register drop_in = r2
    ; Cell Skirt Texture Table ID (0..255; $F0..$FF = flat color), spilled to gsu_ms_tex_id (ABI input, r3)
    register tex_in = r3
    ; World-space Texture Atlas U offset in signed Q8.8, spilled to gsu_ms_u_off (ABI input, r5)
    register u_in = r5
    ; Scratch Cell Skirt drop count for 14*drop and drop-1 math (pinned to r8; r3..r7 hold live gsu_iso_queue_trap args)
    register drop_val = r8
    ; Scratch 2*drop term subtracted from 16*drop for mid_trap line_count (pinned to r9, aliased with bot_dy across disjoint phases)
    register tmp_2d = r9
    ; Bottom-cap vertical pixel shift 14*(drop - 1) added to anchor_y (pinned to r9, aliased with tmp_2d across disjoint phases)
    register bot_dy = r9

    ldw (merged_ptr)        ; valid (+0)
    moves r0, r0
    bne :+
    nop
    return
:
    sm (gsu_ms_out_ptr), merged_ptr
    sm (gsu_ms_drop), drop_in
    sm (gsu_ms_u_off), u_in
    sm (gsu_ms_tex_id), tex_in

    inc merged_ptr
    inc merged_ptr
    ldw (merged_ptr)        ; dy_slope (+2)
    sm (gsu_ms_dy), r0

    ; Keep queue_trap ABI regs (r3=anchor_x, r4=anchor_y, r5=u_offset, r6=v_offset, r7=tex_id)
    ; live in hardware regs across callee-saving gsu_iso_queue_trap calls.
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r4, (gsu_iso_render_frame + map_render_frame::anchor_y)
    lm r5, (gsu_ms_u_off)
    lm r7, (gsu_ms_tex_id)
    ibt r6, #0

    moves r0, r0
    beq @ms_stamp_mid
    nop

    ; 1. Top sloped cap triangle (+4)
    lm r1, (gsu_ms_out_ptr)
    with r1
    add #merged_skirt_cache::top_trap
    ibt r2, #0              ; use trap->line_count
    call gsu_iso_queue_trap

@ms_stamp_mid:
    ; 2. Middle vertical strip (+30): line_count = drop * 14 - dy_slope
    lm drop_val, (gsu_ms_drop)
    with drop_val
    add drop_val            ; 2 * drop
    move tmp_2d, drop_val
    with drop_val
    add drop_val            ; 4
    with drop_val
    add drop_val            ; 8
    with drop_val
    add drop_val            ; 16
    with drop_val
    sub tmp_2d              ; 14 * drop
    lm r0, (gsu_ms_dy)
    from drop_val
    to r2
    sub r0                  ; r2 = mid_h = 14 * drop - dy_slope

    lm r1, (gsu_ms_out_ptr)
    iwt r0, #merged_skirt_cache::mid_trap
    with r1
    add r0
    call gsu_iso_queue_trap

    ; 3. Bottom sloped cap triangle (+56), shifted down by (drop - 1) * 14
    lm r0, (gsu_ms_dy)
    moves r0, r0
    bne :+
    nop
    return
:
    lm drop_val, (gsu_ms_drop)
    dec drop_val            ; drop - 1
    move r0, drop_val
    _gsu_iso_v_offset_16 r6, r2 ; r6 = (drop - 1) * 16 << stride_shift

    from drop_val
    to bot_dy
    add drop_val            ; 2*(drop-1)
    move r2, bot_dy
    with bot_dy
    add bot_dy              ; 4
    with bot_dy
    add bot_dy              ; 8
    with bot_dy
    add bot_dy              ; 16
    with bot_dy
    sub r2                  ; 14*(drop-1)

    with r4
    add bot_dy              ; bot_y = anchor_y + 14 * (drop - 1)
    lm r1, (gsu_ms_out_ptr)
    iwt r0, #merged_skirt_cache::bot_trap
    with r1
    add r0
    ibt r2, #0
    call gsu_iso_queue_trap
    return
endfunction

function gsu_iso_compile_archetypes cam_ptr, basis_ptr, lattice_ptr, arch_traps_ptr, cached_yaw_ptr : recompiled_flag
    ; Bank-$70 pointer to Isometric Camera (iso_camera), cached at gsu_iso_render_frame+0 (ABI input, r1)
    register cam_ptr = r1
    ; Bank-$70 pointer to iso_basis (Sx/Sz/Sy pixel vectors), cached at gsu_iso_render_frame+2 (ABI input, r2)
    register basis_ptr = r2
    ; Bank-$70 pointer to 28-point Canonical Lattice (LATTICE_V2), cached at gsu_iso_render_frame+4 (ABI input, r3)
    register lattice_ptr = r3
    ; Bank-$70 pointer to arch_traps_table Scanline Trapezoid cache, cached at gsu_iso_render_frame+6 (ABI input, r4)
    register arch_traps_ptr = r4
    ; Bank-$70 pointer to cached Isometric Camera yaw word (CACHED_YAW) (ABI input, r5)
    register cached_yaw_ptr = r5
    ; Return flag (0=yaw unchanged, 1=recompiled Shape Archetypes and Edge Panels) (ABI return, r3)
    register recompiled_flag = r3
    ; Current Isometric Camera yaw index (1..120, 3 deg/step) from iso_camera::yaw, checked/cached and passed to iso_compute_basis
    register cur_yaw
    ; General Bank-$70 address pointer across gsu_iso_render_frame, gsu_iso_face_def, iso_basis, iso_camera, and arch_traps_table
    register ptr
    ; Multi-phase read pointer for iso_camera sin/cos (PRIM_FLAT/Cell Skirts) and LATTICE_V2 midpoints MN..MW
    register src_ptr
    ; Destination pointer in arch_traps_table for PRIM_FLAT (+2), NS/EW Cell Skirts (+108/+214), and initial arch_buf (+64)
    register dst_p
    ; Multi-phase 16-bit scratch for struct/lattice byte offsets, archetype bitmasks, rotation wrap (& 3), and height deltas (14/28 px)
    register tmp
    ; Emitted Scanline Trapezoid count from compile_face_traps (PRIM_FLAT/Cell Skirts) and arch_trap_count (+66) for arch_buf headers
    register trap_cnt
    ; Reloaded iso_basis pointer (gsu_iso_render_frame+2) passed as arg 1 to iso_populate_lattice
    register b_arg
    ; Reloaded Canonical Lattice (LATTICE_V2) pointer (gsu_iso_render_frame+4) passed as arg 2 to iso_populate_lattice
    register l_arg
    ; Reloaded Canonical Lattice (LATTICE_V2) base pointer indexing vertices for PRIM_FLAT, Cell Skirts, rotations, and PRIM_PILLAR
    register lat_ptr
    ; Isometric Camera sin_yaw (Q2.14, $4000=1.0) written to face_def (+10) for PRIM_FLAT and sign-tested for East vs West Cell Skirt
    register sin_yaw
    ; Isometric Camera cos_yaw (Q2.14, $4000=1.0) written to face_def (+8) for PRIM_FLAT and sign-tested for South vs North Cell Skirt
    register cos_yaw
    ; Cover-rounded iso_basis::sx.xPos (signed screen px, corner C1.x) for Shape Archetype bbox X extent and c2_x
    register sx_x
    ; Cover-rounded iso_basis::sx.yPos (signed screen px, corner C1.y) for Shape Archetype bbox Y extent and c2_y
    register sx_y
    ; Cover-rounded iso_basis::sz.xPos (signed screen px, corner C3.x) for Shape Archetype bbox X extent and c2_x
    register sz_x
    ; Cover-rounded iso_basis::sz.yPos (signed screen px, corner C3.y) for Shape Archetype bbox Y extent and c2_y
    register sz_y
    ; Projected far corner C2.x = Sx.x + Sz.x (signed screen px) for Shape Archetype bbox X extent
    register c2_x
    ; Projected far corner C2.y = Sx.y + Sz.y (signed screen px) for Shape Archetype bbox Y extent
    register c2_y
    ; Minimum corner screen X offset across C0..C3 (signed px), stored to arch_traps_table::bbox_xmin (+318)
    register min_x
    ; Maximum corner screen X offset across C0..C3 (signed px), stored to arch_traps_table::bbox_xmax (+320)
    register max_x
    ; Minimum corner screen Y offset across C0..C3 (signed px), shifted -28 px (2h headroom) and stored to bbox_ymin (+322)
    register min_y
    ; Maximum corner screen Y offset across C0..C3 (signed px), stored to arch_traps_table::bbox_ymax (+324)
    register max_y
    ; Vertex 0 vector2 pointer for Cell Skirts, rotation setup (&B_k and stair m_ptrs), and quad/tri face compiler arg 1
    register v0_p
    ; Vertex 1 vector2 pointer for Cell Skirts, rotation setup (&E1_k in v_ptrs), and quad/tri face compiler arg 2
    register v1_p
    ; Vertex 2 vector2 pointer for Cell Skirts, rotation setup (&E2_k in v_ptrs), and quad/tri face compiler arg 3
    register v2_p
    ; Vertex 3 vector2 pointer for Cell Skirts and gsu_iso_compile_quad_face arg 4
    register v3_p
    ; Face UV_MODE_* selector (HORIZONTAL/WALL_NS/WALL_EW/SLOPE) passed to gsu_iso_compile_quad_face/tri_face
    register uv_arg
    ; Face logical texture slot (0=top_tex_id, 1=skirt_tex_id) passed to gsu_iso_compile_quad_face/tri_face
    register tex_arg
    ; Pointer to gsu_iso_face_def (face_def) passed as arg 1 to compile_face_traps for PRIM_FLAT and Cell Skirts
    register fd_arg
    ; Countdown loop counter (60..0) zero-initializing arch_traps_table::arch_lut[4..63]
    register cnt
    ; Loop index (0..3) for edge midpoints MN..MW in @elev_mid_loop and local corners in @corner_setup_loop
    register k_idx
    ; Byte offset from k_idx: k*4 into elev_midpoints (+68/+84), then k*2 into v_ptrs (+100/+108/+116)
    register k_off
    ; Canonical Lattice edge midpoint X (MN..MW, signed screen px) copied into +1h/+2h elev_midpoints
    register mx
    ; Canonical Lattice edge midpoint Y (MN..MW, signed screen px), shifted -14/-28 px into +1h/+2h elev_midpoints
    register my
    ; Current Shape Archetype rotation R (0..3 from map_render_frame::cur_rot at +140) permuting corners and stair midpoints
    register rot_r
    ; Rotated corner byte offset ((k_idx + rot_r) & 3) * 4 into LATTICE_V2 (C0..C3) for map_render_frame::v_ptrs
    register ik_off
    ; Rotated west midpoint byte offset ((rot_r + 3) & 3) * 4 for PRIM_STAIRS MB_W/M1_W/M2_W in m_ptrs
    register mw_off
    ; Rotated east midpoint byte offset ((rot_r + 1) & 3) * 4 for PRIM_STAIRS MB_E/M1_E/M2_E in m_ptrs
    register me_off
    ; Byte offset (((arch << 2) | R) * 2) into arch_traps_table::arch_lut (+326) for rotated Shape Archetypes (arch 1..7)
    register lut_off
    ; Current Shape Archetype header pointer in arch_buf (compile_out_ptr +64), saved to cur_entry_ptr (+152) and advanced +2
    register entry_p
    ; Relative byte offset (entry_p - arch_traps_ptr) stored into arch_lut (arch 1..11) and reloaded to backfill trap_cnt
    register entry_off
    ; Cell center screen X (MN.x + MW.x, signed px) for PRIM_FOLIAGE_CROSS, stored to k_bot.x (+144) and k_top.x (+148)
    register kx
    ; Cell center screen Y (MN.y + MW.y, signed px) for PRIM_FOLIAGE_CROSS, stored to k_bot.y (+146) and -28 px for k_top.y (+150)
    register ky

    ; 1. Load current yaw from cam_ptr (+0)
    ldw (cam_ptr)       ; r0 = cur_yaw
    move cur_yaw, r0

    ; 2. Compare against cached_yaw
    ldw (cached_yaw_ptr) ; r0 = cached_yaw
    from cur_yaw
    sub r0
    bne @do_recompile
    nop

    ; Not dirty: zero compilation cycles!
    iwt recompiled_flag, #0
    return

@do_recompile:
    ; Update cached_yaw
    from cur_yaw
    stw (cached_yaw_ptr)

    ; Default runtime stride_shift to 6 if uninitialized in standalone unit tests
    lm r0, (gsu_v32_shifted)
    moves r0, r0
    bne @stride_ready
    nop
    iwt r0, #6
    sm (gsu_runtime_stride_shift), r0
    iwt r0, #(16 << 6)
    sm (gsu_v16_shifted), r0
    iwt r0, #(32 << 6)
    sm (gsu_v32_shifted), r0
@stride_ready:

    ; Load active archetype mask. If 0 (uninitialized / standalone test), treat as $FFFF (compile all)
    iwt ptr, #gsu_iso_active_arch_mask
    ldw (ptr)
    from r0
    sub #0
    bne :+
    nop
    iwt r0, #$FFFF
:
    iwt ptr, #gsu_iso_effective_arch_mask
    stw (ptr)

    ; Save inputs in frame
    iwt ptr, #gsu_iso_render_frame
    from cam_ptr
    stw (ptr)           ; frame.map_ptr (reused for cam_ptr)
    inc ptr
    inc ptr
    from basis_ptr
    stw (ptr)           ; basis_ptr
    inc ptr
    inc ptr
    from lattice_ptr
    stw (ptr)           ; lattice_ptr
    inc ptr
    inc ptr
    from arch_traps_ptr
    stw (ptr)           ; arch_traps_ptr

    ; Compute basis vectors (Sx, Sz, Sy) into basis_ptr
    call iso_compute_basis cur_yaw, basis_ptr

    ; --------------------------------------------------------------------------
    ; Re-round the template basis away from zero (ceil of magnitude).
    ;   gsu_iso_render places cell anchors at round(exact position) (Q11.5), so
    ;   the spacing between neighboring anchors is floor(a) or ceil(a) of the
    ;   exact step a. A template edge of round(a) can be 1px shorter than the
    ;   spacing and leave a crack; ceil(|a|) is never shorter, so neighbors
    ;   overlap by < 1px instead and painter's order resolves the overlap.
    ;     Sx = ( cm(32 cos), cm(16 sin) ),  Sz = ( -cm(32 sin), cm(16 cos) )
    ;   Note: mg_cover_round is a ca65 macro using raw r3 and clobbering r0, r4.
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)           ; r0 = cam_ptr
    add #2
    move ptr, r0
    to r1
    ldw (ptr)           ; r1 = sin_yaw (Q2.14)
    inc ptr
    inc ptr
    to r2
    ldw (ptr)           ; r2 = cos_yaw (Q2.14)
    iwt ptr, #gsu_iso_render_frame + 2
    to r3
    ldw (ptr)           ; r3 = basis_ptr
    mg_cover_round r2, 1, 0   ; Sx.x = cm(cos >> 9)
    mg_cover_round r1, 2, 0   ; Sx.y = cm(sin >> 10)
    mg_cover_round r1, 1, 1   ; Sz.x = -cm(sin >> 9)
    mg_cover_round r2, 2, 0   ; Sz.y = cm(cos >> 10)

    ; Populate 28-point canonical lattice into lattice_ptr
    iwt ptr, #gsu_iso_render_frame
    inc ptr
    inc ptr
    ldw (ptr)           ; basis_ptr
    move b_arg, r0
    inc ptr
    inc ptr
    ldw (ptr)           ; lattice_ptr
    move l_arg, r0
    call iso_populate_lattice b_arg, l_arg

    ; --------------------------------------------------------------------------
    ; 3. Compute Archetype Screen Bounding Box:
    ;    Corners relative to anchor:
    ;      C0 = (0, 0)
    ;      C1 = Sx
    ;      C2 = Sx + Sz
    ;      C3 = Sz
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame
    inc ptr
    inc ptr
    ldw (ptr)           ; r0 = basis_ptr
    move ptr, r0

    to sx_x
    ldw (ptr)
    inc ptr
    inc ptr
    to sx_y
    ldw (ptr)
    inc ptr
    inc ptr
    to sz_x
    ldw (ptr)
    inc ptr
    inc ptr
    to sz_y
    ldw (ptr)

    ; C2.x = Sx.x + Sz.x, C2.y = Sx.y + Sz.y
    move c2_x, sx_x
    with c2_x
    add sz_x
    move c2_y, sx_y
    with c2_y
    add sz_y

    ; 1. min_x = min(0, Sx.x, Sz.x, C2.x)
    iwt min_x, #0
    from sx_x
    sub min_x
    bge :+
    nop
    move min_x, sx_x
:
    from sz_x
    sub min_x
    bge :+
    nop
    move min_x, sz_x
:
    from c2_x
    sub min_x
    bge :+
    nop
    move min_x, c2_x
:

    ; 2. max_x = max(0, Sx.x, Sz.x, C2.x)
    iwt max_x, #0
    from sx_x
    sub max_x
    blt :+
    nop
    move max_x, sx_x
:
    from sz_x
    sub max_x
    blt :+
    nop
    move max_x, sz_x
:
    from c2_x
    sub max_x
    blt :+
    nop
    move max_x, c2_x
:

    ; 3. min_y = min(0, Sx.y, Sz.y, C2.y)
    iwt min_y, #0
    from sx_y
    sub min_y
    bge :+
    nop
    move min_y, sx_y
:
    from sz_y
    sub min_y
    bge :+
    nop
    move min_y, sz_y
:
    from c2_y
    sub min_y
    bge :+
    nop
    move min_y, c2_y
:

    ; 4. max_y = max(0, Sx.y, Sz.y, C2.y)
    iwt max_y, #0
    from sx_y
    sub max_y
    blt :+
    nop
    move max_y, sx_y
:
    from sz_y
    sub max_y
    blt :+
    nop
    move max_y, sz_y
:
    from c2_y
    sub max_y
    blt :+
    nop
    move max_y, c2_y
:

    ; Store all 4 bounding box offsets into arch_traps_ptr + bbox_xmin
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)           ; r0 = arch_traps_ptr
    iwt tmp, #arch_traps_table::bbox_xmin
    with r0
    add tmp
    move ptr, r0
    from min_x
    stw (ptr)           ; bbox_xmin
    inc ptr
    inc ptr
    from max_x
    stw (ptr)           ; bbox_xmax
    inc ptr
    inc ptr
    iwt r0, #28
    with min_y
    sub r0
    from min_y
    stw (ptr)           ; bbox_ymin (includes up to 2h elevation headroom)
    inc ptr
    inc ptr
    from max_y
    stw (ptr)           ; bbox_ymax

    ; --------------------------------------------------------------------------
    ; 4. Compile PRIM_FLAT (Horizontal 32x32 quad at y=0)
    ;    Vertices: C0, C1, C2, C3 (Clockwise)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)           ; r0 = cam_ptr
    inc r0
    inc r0
    move src_ptr, r0
    to sin_yaw
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    to cos_yaw
    ldw (src_ptr)

    iwt ptr, #gsu_iso_render_frame + 4
    to lat_ptr
    ldw (ptr)

    iwt ptr, #gsu_iso_face_def

    iwt r0, #(FACE_DEF_FLAG_QUAD | FACE_DEF_FLAG_PTRS)
    stw (ptr)           ; flags (+0)
    inc ptr
    inc ptr
    iwt r0, #UV_MODE_HORIZONTAL
    stw (ptr)           ; uv_mode (+2)
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; tex_id (+4)
    inc ptr
    inc ptr
    lm r0, (gsu_runtime_stride_shift)
    stw (ptr)           ; stride_shift (+6)
    inc ptr
    inc ptr
    from cos_yaw
    stw (ptr)           ; cos_yaw (+8)
    inc ptr
    inc ptr
    from sin_yaw
    stw (ptr)           ; sin_yaw (+10)
    inc ptr
    inc ptr

    ; V0: pointer to LATTICE_C0 (lattice_ptr + 0), u=0, v=0
    from lat_ptr
    stw (ptr)           ; v0.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u0 = 0
    inc ptr
    inc ptr
    stw (ptr)           ; v0 = 0
    inc ptr
    inc ptr

    ; V1: pointer to LATTICE_C1 (lattice_ptr + 4), u=32<<8, v=0
    move r0, lat_ptr
    iwt tmp, #4
    with r0
    add tmp
    stw (ptr)           ; v1.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u1
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; v1 = 0
    inc ptr
    inc ptr

    ; V2: pointer to LATTICE_C2 (lattice_ptr + 8), u=32<<8, v=32<<6 ($0800)
    move r0, lat_ptr
    iwt tmp, #8
    with r0
    add tmp
    stw (ptr)           ; v2.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u2
    inc ptr
    inc ptr
    lm r0, (gsu_v32_shifted)
    stw (ptr)           ; v2
    inc ptr
    inc ptr

    ; V3: pointer to LATTICE_C3 (lattice_ptr + 12), u=0, v=32<<6 ($0800)
    move r0, lat_ptr
    iwt tmp, #12
    with r0
    add tmp
    stw (ptr)           ; v3.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u3 = 0
    inc ptr
    inc ptr
    lm r0, (gsu_v32_shifted)
    stw (ptr)           ; v3

    ; Compile PRIM_FLAT into arch_traps_ptr + flat_traps (+2)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)           ; r0 = arch_traps_ptr
    inc r0
    inc r0
    move dst_p, r0
    iwt fd_arg, #gsu_iso_face_def
    call compile_face_traps fd_arg, dst_p : trap_cnt

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)           ; r0 = arch_traps_ptr
    move ptr, r0
    from trap_cnt
    stw (ptr)           ; store flat_count (+0)

    ; --------------------------------------------------------------------------
    ; 5. Compile ARCH_SKIRT_NS (Vertical 1h Skirt)
    ;    uv_mode = UV_MODE_WALL_NS (1)
    ;    If cos_yaw >= 0: South face (C3 -> C2 -> SKIRT_C2 -> SKIRT_C3)
    ;    If cos_yaw < 0:  North face (C1 -> C0 -> SKIRT_C0 -> SKIRT_C1)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)           ; r0 = cam_ptr
    add #4
    move src_ptr, r0
    to cos_yaw
    ldw (src_ptr)

    iwt ptr, #gsu_iso_render_frame + 4
    to lat_ptr
    ldw (ptr)

    iwt ptr, #gsu_iso_face_def
    inc ptr
    inc ptr
    iwt r0, #UV_MODE_WALL_NS
    stw (ptr)           ; uv_mode (+2)

    with cos_yaw
    add #0
    blt @skirt_north
    nop

    ; South Face: V0=C3(12), V1=C2(8), V2=SKIRT_C2(24), V3=SKIRT_C3(28)
    move v0_p, lat_ptr
    iwt tmp, #12
    with v0_p
    add tmp             ; C3
    move v1_p, lat_ptr
    iwt tmp, #8
    with v1_p
    add tmp             ; C2
    move v2_p, lat_ptr
    iwt tmp, #24
    with v2_p
    add tmp             ; SKIRT_C2
    move v3_p, lat_ptr
    iwt tmp, #28
    with v3_p
    add tmp             ; SKIRT_C3
    bra @skirt_ns_setup
    nop

@skirt_north:
    ; North Face: V0=C1(4), V1=C0(0), V2=SKIRT_C0(16), V3=SKIRT_C1(20)
    move v0_p, lat_ptr
    iwt tmp, #4
    with v0_p
    add tmp             ; C1
    move v1_p, lat_ptr  ; C0
    move v2_p, lat_ptr
    iwt tmp, #16
    with v2_p
    add tmp             ; SKIRT_C0
    move v3_p, lat_ptr
    iwt tmp, #20
    with v3_p
    add tmp             ; SKIRT_C1

@skirt_ns_setup:
    iwt ptr, #gsu_iso_face_def + 12 ; ptr -> v0
    from v0_p
    stw (ptr)           ; v0.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u0 = 0
    inc ptr
    inc ptr
    stw (ptr)           ; v0 = 0
    inc ptr
    inc ptr

    from v1_p
    stw (ptr)           ; v1.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u1
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; v1 = 0
    inc ptr
    inc ptr

    from v2_p
    stw (ptr)           ; v2.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u2
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted) ; 1h = 16 texels
    stw (ptr)           ; v2
    inc ptr
    inc ptr

    from v3_p
    stw (ptr)           ; v3.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u3 = 0
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted)
    stw (ptr)           ; v3

    ; Compile ARCH_SKIRT_NS into arch_traps_ptr + skirt_ns_traps (+108)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)           ; r0 = arch_traps_ptr
    iwt tmp, #108
    with r0
    add tmp
    move dst_p, r0
    iwt fd_arg, #gsu_iso_face_def
    call compile_face_traps fd_arg, dst_p : trap_cnt

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #106
    with r0
    add tmp
    move ptr, r0
    from trap_cnt
    stw (ptr)           ; store skirt_ns_count (+106)

    ; Compile merged NS vertical skirt template for drop >= 2 cliffs (raw ABI)
    move r5, trap_cnt
    lm r1, (gsu_iso_face_def + 12)  ; v0_ptr
    lm r2, (gsu_iso_face_def + 20)  ; v1_ptr
    lm r3, (gsu_iso_render_frame + 6)
    iwt r0, #108
    with r3
    add r0                          ; ref_trap_ptr = arch_traps_ptr + 108
    iwt r4, #gsu_merged_skirt_ns
    call gsu_iso_compile_merged_skirt

    ; --------------------------------------------------------------------------
    ; 6. Compile ARCH_SKIRT_EW (Vertical 1h Skirt)
    ;    uv_mode = UV_MODE_WALL_EW (2)
    ;    If sin_yaw >= 0: East face (C2 -> C1 -> SKIRT_C1 -> SKIRT_C2)
    ;    If sin_yaw < 0:  West face (C0 -> C3 -> SKIRT_C3 -> SKIRT_C0)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)           ; r0 = cam_ptr
    inc r0
    inc r0
    move src_ptr, r0
    to sin_yaw
    ldw (src_ptr)

    iwt ptr, #gsu_iso_render_frame + 4
    to lat_ptr
    ldw (ptr)

    iwt ptr, #gsu_iso_face_def
    inc ptr
    inc ptr
    iwt r0, #UV_MODE_WALL_EW
    stw (ptr)           ; uv_mode (+2)

    with sin_yaw
    add #0
    blt @skirt_west
    nop

    ; East Face: V0=C2(8), V1=C1(4), V2=SKIRT_C1(20), V3=SKIRT_C2(24)
    move v0_p, lat_ptr
    iwt tmp, #8
    with v0_p
    add tmp             ; C2
    move v1_p, lat_ptr
    iwt tmp, #4
    with v1_p
    add tmp             ; C1
    move v2_p, lat_ptr
    iwt tmp, #20
    with v2_p
    add tmp             ; SKIRT_C1
    move v3_p, lat_ptr
    iwt tmp, #24
    with v3_p
    add tmp             ; SKIRT_C2
    bra @skirt_ew_setup
    nop

@skirt_west:
    ; West Face: V0=C0(0), V1=C3(12), V2=SKIRT_C3(28), V3=SKIRT_C0(16)
    move v0_p, lat_ptr  ; C0
    move v1_p, lat_ptr
    iwt tmp, #12
    with v1_p
    add tmp             ; C3
    move v2_p, lat_ptr
    iwt tmp, #28
    with v2_p
    add tmp             ; SKIRT_C3
    move v3_p, lat_ptr
    iwt tmp, #16
    with v3_p
    add tmp             ; SKIRT_C0

@skirt_ew_setup:
    iwt ptr, #gsu_iso_face_def + 12 ; ptr -> v0
    from v0_p
    stw (ptr)           ; v0.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u0 = 0
    inc ptr
    inc ptr
    stw (ptr)           ; v0 = 0
    inc ptr
    inc ptr

    from v1_p
    stw (ptr)           ; v1.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u1
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; v1 = 0
    inc ptr
    inc ptr

    from v2_p
    stw (ptr)           ; v2.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    iwt r0, #$2000      ; 32 << 8
    stw (ptr)           ; u2
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted)
    stw (ptr)           ; v2
    inc ptr
    inc ptr

    from v3_p
    stw (ptr)           ; v3.x_or_ptr
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; pad
    inc ptr
    inc ptr
    stw (ptr)           ; u3 = 0
    inc ptr
    inc ptr
    lm r0, (gsu_v16_shifted)
    stw (ptr)           ; v3

    ; Compile ARCH_SKIRT_EW into arch_traps_ptr + skirt_ew_traps (+214)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)           ; r0 = arch_traps_ptr
    iwt tmp, #214
    with r0
    add tmp
    move dst_p, r0
    iwt fd_arg, #gsu_iso_face_def
    call compile_face_traps fd_arg, dst_p : trap_cnt

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #212
    with r0
    add tmp
    move ptr, r0
    from trap_cnt
    stw (ptr)           ; store skirt_ew_count (+212)

    ; Compile merged EW vertical skirt template for drop >= 2 cliffs (raw ABI)
    move r5, trap_cnt
    lm r1, (gsu_iso_face_def + 12)  ; v0_ptr
    lm r2, (gsu_iso_face_def + 20)  ; v1_ptr
    lm r3, (gsu_iso_render_frame + 6)
    iwt r0, #214
    with r3
    add r0                          ; ref_trap_ptr = arch_traps_ptr + 214
    iwt r4, #gsu_merged_skirt_ew
    call gsu_iso_compile_merged_skirt

    ; --------------------------------------------------------------------------
    ; 7. Initialize Dynamic Archetype Lookup Table (arch_lut at +326):
    ; --------------------------------------------------------------------------
    ; Offset 0..3: PRIM_FLAT (all rotations point to flat_count at offset 0)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    move ptr, r0        ; ptr = &arch_lut[0]
    iwt r0, #0
    stw (ptr)           ; lut[0] = 0 (PRIM_FLAT rot 0)
    inc ptr
    inc ptr
    stw (ptr)           ; lut[1] = 0 (rot 1)
    inc ptr
    inc ptr
    stw (ptr)           ; lut[2] = 0 (rot 2)
    inc ptr
    inc ptr
    stw (ptr)           ; lut[3] = 0 (rot 3)
    inc ptr
    inc ptr

    ; Initialize remaining 60 entries (4..63) to 0 (default: 0 traps)
    iwt cnt, #60
@init_lut_loop:
    iwt r0, #0
    stw (ptr)
    inc ptr
    inc ptr
    dec cnt
    bne @init_lut_loop
    nop

    ; Initialize compile_out_ptr (+64) = arch_traps_ptr + arch_traps_table::arch_buf
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #arch_traps_table::arch_buf
    with r0
    add tmp
    move dst_p, r0
    iwt ptr, #gsu_iso_render_frame + 64
    from dst_p
    stw (ptr)

    ; --------------------------------------------------------------------------
    ; 8. Precompute Elevated Midpoints at +1h and +2h in frame (+68):
    ;    MN (64), ME (68), MS (72), MW (76) in lattice_ptr (frame + 4)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move src_ptr, r0    ; src_ptr = lattice_ptr
    iwt r0, #64
    with src_ptr
    add r0              ; src_ptr = &lattice_ptr[16] (MN)

    iwt k_idx, #0       ; k = 0..3
@elev_mid_loop:
    ; Read M_k.x
    ldw (src_ptr)
    move mx, r0
    inc src_ptr
    inc src_ptr
    ; Read M_k.y
    ldw (src_ptr)
    move my, r0
    inc src_ptr
    inc src_ptr

    ; k * 4:
    move k_off, k_idx
    with k_off
    add k_off
    with k_off
    add k_off           ; k_off = k * 4

    ; Store M_k at +1h (x, y - 14) in frame + 68 + k * 4:
    iwt ptr, #gsu_iso_render_frame + 68
    with ptr
    add k_off
    from mx
    stw (ptr)           ; x
    inc ptr
    inc ptr
    move r0, my
    iwt tmp, #14
    with r0
    sub tmp             ; y - 14
    from r0
    stw (ptr)           ; y - 14

    ; Store M_k at +2h (x, y - 28) in frame + 84 + k * 4:
    iwt ptr, #gsu_iso_render_frame + 84
    with ptr
    add k_off
    from mx
    stw (ptr)           ; x
    inc ptr
    inc ptr
    move r0, my
    iwt tmp, #28
    with r0
    sub tmp             ; y - 28
    from r0
    stw (ptr)           ; y - 28

    inc k_idx
    iwt r0, #4
    from k_idx
    sub r0
    blt @elev_mid_loop
    nop

    ; --------------------------------------------------------------------------
    ; 9. Compile Wedge & Stair Archetypes across Rotations R = 0..3:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #$00FE
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@compile_universal_archetypes
    nop
:

    iwt ptr, #gsu_iso_render_frame + 140
    iwt r0, #0
    from r0
    stw (ptr)           ; frame::cur_rot = 0

@rot_compile_loop:
    ; Load lattice_ptr from frame + 4
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0

    ; Read R from frame + 140
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    move rot_r, r0      ; R (0..3)

    ; Setup corner vertex pointers in frame::v_ptrs (+100..+123):
    ; For corner k in 0..3:
    ;   ik = (k + R) & 3
    ;   B_k  = lattice_ptr + ik * 4
    ;   E1_k = lattice_ptr + (ik + 8) * 4
    ;   E2_k = lattice_ptr + (ik + 12) * 4
    iwt k_idx, #0       ; k = 0..3
@corner_setup_loop:
    from k_idx
    add rot_r
    move ik_off, r0
    iwt tmp, #3
    with ik_off
    and tmp             ; ik = (k + R) & 3

    ; ik * 4:
    with ik_off
    add ik_off
    with ik_off
    add ik_off          ; ik * 4

    ; B_k = lattice_ptr + ik * 4:
    move v0_p, lat_ptr
    with v0_p
    add ik_off          ; &B_k

    ; E1_k = B_k + 32 (8 * 4):
    move v1_p, v0_p
    iwt r0, #32
    with v1_p
    add r0              ; &E1_k

    ; E2_k = B_k + 48 (12 * 4):
    move v2_p, v0_p
    iwt r0, #48
    with v2_p
    add r0              ; &E2_k

    ; Store in frame::v_ptrs:
    ; B_k at +100 + k * 2:
    move k_off, k_idx
    with k_off
    add k_off           ; k * 2
    iwt ptr, #gsu_iso_render_frame + 100
    with ptr
    add k_off
    from v0_p
    stw (ptr)           ; &B_k

    ; E1_k at +108 + k * 2:
    iwt ptr, #gsu_iso_render_frame + 108
    with ptr
    add k_off
    from v1_p
    stw (ptr)           ; &E1_k

    ; E2_k at +116 + k * 2:
    iwt ptr, #gsu_iso_render_frame + 116
    with ptr
    add k_off
    from v2_p
    stw (ptr)           ; &E2_k

    inc k_idx
    iwt r0, #4
    from k_idx
    sub r0
    blt @corner_setup_loop
    nop

    ; Setup midpoint pointers for PRIM_STAIRS in frame::m_ptrs (+124..+139):
    ; mW:
    move r0, rot_r
    iwt tmp, #3
    with r0
    add tmp
    with r0
    and tmp             ; r0 = mW = (R + 3) & 3
    with r0
    add r0
    with r0
    add r0              ; r0 = mW * 4
    move mw_off, r0

    ; mE:
    move r0, rot_r
    inc r0
    with r0
    and tmp             ; r0 = mE = (R + 1) & 3
    with r0
    add r0
    with r0
    add r0              ; r0 = mE * 4
    move me_off, r0

    ; MB_W = lattice_ptr + 64 + mW * 4
    move v0_p, lat_ptr
    iwt r0, #64
    with v0_p
    add r0
    with v0_p
    add mw_off
    iwt ptr, #gsu_iso_render_frame + 124
    from v0_p
    stw (ptr)           ; MB_W (+124)

    ; MB_E = lattice_ptr + 64 + mE * 4
    move v0_p, lat_ptr
    iwt r0, #64
    with v0_p
    add r0
    with v0_p
    add me_off
    inc ptr
    inc ptr
    from v0_p
    stw (ptr)           ; MB_E (+126)

    ; M1_W = frame + 68 + mW * 4
    iwt v0_p, #gsu_iso_render_frame + 68
    with v0_p
    add mw_off
    inc ptr
    inc ptr
    from v0_p
    stw (ptr)           ; M1_W (+128)

    ; M1_E = frame + 68 + mE * 4
    iwt v0_p, #gsu_iso_render_frame + 68
    with v0_p
    add me_off
    inc ptr
    inc ptr
    from v0_p
    stw (ptr)           ; M1_E (+130)

    ; M2_W = frame + 84 + mW * 4
    iwt v0_p, #gsu_iso_render_frame + 84
    with v0_p
    add mw_off
    inc ptr
    inc ptr
    from v0_p
    stw (ptr)           ; M2_W (+132)

    ; M2_E = frame + 84 + mE * 4
    iwt v0_p, #gsu_iso_render_frame + 84
    with v0_p
    add me_off
    inc ptr
    inc ptr
    from v0_p
    stw (ptr)           ; M2_E (+134)

    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_STRAIGHT (1h: arch=1) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_STRAIGHT)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_straight
    nop
:
    ; lut index = (1 << 2) | R = 4 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #4
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0    ; lut byte offset for arch 1

    ; entry_ptr = compile_out_ptr (+64)
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)           ; cur_entry_ptr = entry_ptr

    ; entry_offset = entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)           ; arch_lut[(1 << 2) | R] = entry_offset

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Face 1: Top sloped quad: E1_0, E1_1, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0       ; E1_0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0       ; E1_1
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0       ; B_2
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0       ; B_3
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Face 2: Back quad: E1_1, E1_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 110
    ldw (ptr)
    move v0_p, r0       ; E1_1
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v1_p, r0       ; E1_0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0       ; B_0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0       ; B_1
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Face 3: Left (west-side) cheek tri: E1_0, B_3, B_0
    ;   Wound like every other vertical face (top-near, bottom-far, bottom-near)
    ;   so it survives backface culling when it faces the camera.
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0       ; E1_0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v1_p, r0       ; B_3
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0       ; B_0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Face 4: Right (east-side) cheek tri: E1_1, B_1, B_2 (same winding as other walls)
    iwt ptr, #gsu_iso_render_frame + 110
    ldw (ptr)
    move v0_p, r0       ; E1_1
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0       ; B_1
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0       ; B_2
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count at (entry_ptr):
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_straight:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_STRAIGHT_2H (2h: arch=2) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_STRAIGHT_2H)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_straight_2h
    nop
:
    ; lut index = (2 << 2) | R = 8 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #8
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Top sloped quad: E2_0, E2_1, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Back quad: E2_1, E2_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Left (west-side) cheek tri: E2_0, B_3, B_0
    ;   Wound like every other vertical face (top-near, bottom-far, bottom-near)
    ;   so it survives backface culling when it faces the camera.
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0       ; E2_0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v1_p, r0       ; B_3
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0       ; B_0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Right (east-side) cheek tri: E2_1, B_1, B_2 (same winding as other walls)
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_straight_2h:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_OUTER (1h: arch=3) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_OUTER)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_outer
    nop
:
    ; lut index = (3 << 2) | R = 12 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #12
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Tri 1 (sloped): E1_0, B_1, B_3
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Tri 2 (low base): B_1, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Cheek 1: E1_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v1_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Cheek 2: E1_0, B_3, B_0
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_outer:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_OUTER_2H (2h: arch=4) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_OUTER_2H)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_outer_2h
    nop
:
    ; lut index = (4 << 2) | R = 16 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #16
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Tri 1 (sloped): E2_0, B_1, B_3
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Tri 2 (low base): B_1, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Cheek 1: E2_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v1_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Cheek 2: E2_0, B_3, B_0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_outer_2h:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_INNER (1h: arch=5) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_INNER)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_inner
    nop
:
    ; lut index = (5 << 2) | R = 20 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #20
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Tri 1 (high horizontal): E1_0, E1_1, E1_3
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Tri 2 (sloped down): E1_1, B_2, E1_3
    iwt ptr, #gsu_iso_render_frame + 110
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Back wall 1: E1_1, E1_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 110
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Back wall 2: E1_0, E1_3, B_3, B_0
    iwt ptr, #gsu_iso_render_frame + 108
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Low-side cheek (south face, corner 3 high -> corner 2 low): E1_3, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v0_p, r0       ; E1_3
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0       ; B_2
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0       ; B_3
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Low-side cheek (east face, corner 1 high -> corner 2 low): E1_1, B_1, B_2
    iwt ptr, #gsu_iso_render_frame + 110
    ldw (ptr)
    move v0_p, r0       ; E1_1
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0       ; B_1
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0       ; B_2
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_inner:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_WEDGE_INNER_2H (2h: arch=6) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_WEDGE_INNER_2H)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_wedge_inner_2h
    nop
:
    ; lut index = (6 << 2) | R = 24 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #24
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Tri 1 (high horizontal): E2_0, E2_1, E2_3
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 122
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Tri 2 (sloped down): E2_1, B_2, E2_3
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 122
    ldw (ptr)
    move v2_p, r0
    iwt uv_arg, #UV_MODE_SLOPE
    ibt tex_arg, #0
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Back wall 1: E2_1, E2_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Back wall 2: E2_0, E2_3, B_3, B_0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 122
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Low-side cheek (south face, corner 3 high -> corner 2 low): E2_3, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 122
    ldw (ptr)
    move v0_p, r0       ; E2_3
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v1_p, r0       ; B_2
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0       ; B_3
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Low-side cheek (east face, corner 1 high -> corner 2 low): E2_1, B_1, B_2
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0       ; E2_1
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0       ; B_1
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0       ; B_2
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_tri_face v0_p, v1_p, v2_p, uv_arg, tex_arg

    ; Store trap count
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_wedge_inner_2h:
    ; --------------------------------------------------------------------------
    ; Compile PRIM_STAIRS (arch=7) for rotation R:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_STAIRS)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_stairs
    nop
:
    ; lut index = (7 << 2) | R = 28 + R
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    iwt tmp, #28
    with r0
    add tmp
    with r0
    add r0
    move lut_off, r0

    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #326
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    from entry_off
    stw (ptr)

    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Step 1 Lower Tread (+1h): M1_W, M1_E, E1_2, E1_3
    iwt ptr, #gsu_iso_render_frame + 128
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 112
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Riser 1 (0 to +1h): E1_3, E1_2, B_2, B_3
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 112
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Step 2 Upper Tread (+2h): E2_0, E2_1, M2_E, M2_W
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 134
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 132
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Riser 2 (+1h to +2h): M2_W, M2_E, M1_E, M1_W
    iwt ptr, #gsu_iso_render_frame + 132
    ldw (ptr)
    move v0_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 130
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 128
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Back Wall (0 to +2h): E2_1, E2_0, B_0, B_1
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v2_p, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; West Cheek Lower Quad: M1_W, E1_3, B_3, MB_W
    ;   (full rectangle under the lower tread; a triangle left half of it open)
    iwt ptr, #gsu_iso_render_frame + 128
    ldw (ptr)
    move v0_p, r0       ; M1_W
    iwt ptr, #gsu_iso_render_frame + 114
    ldw (ptr)
    move v1_p, r0       ; E1_3
    iwt ptr, #gsu_iso_render_frame + 106
    ldw (ptr)
    move v2_p, r0       ; B_3
    iwt ptr, #gsu_iso_render_frame + 124
    ldw (ptr)
    move v3_p, r0       ; MB_W
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; West Cheek Upper Quad: E2_0, M2_W, MB_W, B_0
    iwt ptr, #gsu_iso_render_frame + 116
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 132
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 124
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 100
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; East Cheek Lower Quad: E1_2, M1_E, MB_E, B_2
    iwt ptr, #gsu_iso_render_frame + 112
    ldw (ptr)
    move v0_p, r0       ; E1_2
    iwt ptr, #gsu_iso_render_frame + 130
    ldw (ptr)
    move v1_p, r0       ; M1_E
    iwt ptr, #gsu_iso_render_frame + 126
    ldw (ptr)
    move v2_p, r0       ; MB_E
    iwt ptr, #gsu_iso_render_frame + 104
    ldw (ptr)
    move v3_p, r0       ; B_2
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; East Cheek Upper Quad: E2_1, B_1, MB_E, M2_E
    iwt ptr, #gsu_iso_render_frame + 118
    ldw (ptr)
    move v0_p, r0
    iwt ptr, #gsu_iso_render_frame + 102
    ldw (ptr)
    move v1_p, r0
    iwt ptr, #gsu_iso_render_frame + 126
    ldw (ptr)
    move v2_p, r0
    iwt ptr, #gsu_iso_render_frame + 134
    ldw (ptr)
    move v3_p, r0
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Store trap count for PRIM_STAIRS:
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 152
    ldw (ptr)
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_stairs:
    ; Next rotation R = R + 1
    iwt ptr, #gsu_iso_render_frame + 140
    ldw (ptr)
    inc r0
    from r0
    stw (ptr)
    iwt tmp, #4
    from r0
    sub tmp
    blt @rot_loop_cont
    nop
    iwt r15, #@compile_universal_archetypes
    nop
@rot_loop_cont:
    iwt r15, #@rot_compile_loop
    nop

@compile_universal_archetypes:

    ; ==========================================================================
    ; 10. Compile PRIM_LIQUID_SHALLOW (arch=8):
    ; ==========================================================================
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_LIQUID_SHALLOW)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_liquid_shallow
    nop
:
    ; entry_ptr = compile_out_ptr (+64)
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)           ; cur_entry_ptr = entry_ptr

    ; entry_offset = entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    ; Store entry_offset in arch_lut for all 4 rotations (A=8: 8 * 4 * 2 = 64)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 8 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    from entry_off
    stw (ptr)           ; rot 0
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 1
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 2
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 3

    ; Reserve word for trap_count:
    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    ; Reset arch_trap_count = 0
    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Submerged Riverbed Quad at y=0 (C0, C1, C2, C3, uv_mode=0, tex_id=1 [skirt_tex_id])
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move v0_p, r0       ; C0 (lattice_ptr + 0)
    inc r0
    inc r0
    inc r0
    inc r0
    move v1_p, r0       ; C1 (lattice_ptr + 4)
    inc r0
    inc r0
    inc r0
    inc r0
    move v2_p, r0       ; C2 (lattice_ptr + 8)
    inc r0
    inc r0
    inc r0
    inc r0
    move v3_p, r0       ; C3 (lattice_ptr + 12)
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Translucent Water Surface Quad at +1h (ELEV1_C0..C3, uv_mode=0, tex_id=0 [top_tex_id])
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt tmp, #32        ; LATTICE_ELEV1_C0 = 8 * 4 = 32
    with r0
    add tmp
    move v0_p, r0       ; ELEV1_C0
    inc r0
    inc r0
    inc r0
    inc r0
    move v1_p, r0       ; ELEV1_C1
    inc r0
    inc r0
    inc r0
    inc r0
    move v2_p, r0       ; ELEV1_C2
    inc r0
    inc r0
    inc r0
    inc r0
    move v3_p, r0       ; ELEV1_C3
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Store trap count for PRIM_LIQUID_SHALLOW:
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 8 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)
    move entry_off, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    with r0
    add entry_off
    move ptr, r0
    from trap_cnt
    stw (ptr)           ; store trap count at entry_ptr

@skip_liquid_shallow:
    ; ==========================================================================
    ; 11. Compile PRIM_LIQUID_DEEP (arch=9):
    ; ==========================================================================
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_LIQUID_DEEP)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_liquid_deep
    nop
:
    ; entry_ptr = compile_out_ptr (+64)
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)           ; cur_entry_ptr = entry_ptr

    ; entry_offset = entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    ; Store entry_offset in arch_lut for all 4 rotations (A=9: 9 * 4 * 2 = 72)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 9 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    from entry_off
    stw (ptr)           ; rot 0
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 1
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 2
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 3

    ; Reserve word for trap_count:
    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    ; Reset arch_trap_count = 0
    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; Submerged Riverbed Quad at y=0 (C0, C1, C2, C3, uv_mode=0, tex_id=1 [skirt_tex_id])
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move v0_p, r0       ; C0 (lattice_ptr + 0)
    inc r0
    inc r0
    inc r0
    inc r0
    move v1_p, r0       ; C1 (lattice_ptr + 4)
    inc r0
    inc r0
    inc r0
    inc r0
    move v2_p, r0       ; C2 (lattice_ptr + 8)
    inc r0
    inc r0
    inc r0
    inc r0
    move v3_p, r0       ; C3 (lattice_ptr + 12)
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Translucent Water Surface Quad at +2h (ELEV2_C0..C3, uv_mode=0, tex_id=0 [top_tex_id])
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt tmp, #48        ; LATTICE_ELEV2_C0 = 12 * 4 = 48
    with r0
    add tmp
    move v0_p, r0       ; ELEV2_C0
    inc r0
    inc r0
    inc r0
    inc r0
    move v1_p, r0       ; ELEV2_C1
    inc r0
    inc r0
    inc r0
    inc r0
    move v2_p, r0       ; ELEV2_C2
    inc r0
    inc r0
    inc r0
    inc r0
    move v3_p, r0       ; ELEV2_C3
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Store trap count for PRIM_LIQUID_DEEP:
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 9 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)
    move entry_off, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    with r0
    add entry_off
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_liquid_deep:
    ; ==========================================================================
    ; 12. Compile PRIM_PILLAR (arch=10):
    ; ==========================================================================
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_PILLAR)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_pillar
    nop
:
    ; entry_ptr = compile_out_ptr (+64)
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    ; entry_offset = entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    ; Store entry_offset in arch_lut for all 4 rotations (A=10: 10 * 4 * 2 = 80)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 10 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    from entry_off
    stw (ptr)           ; rot 0
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 1
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 2
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 3

    ; Reserve word for trap_count:
    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    ; Reset arch_trap_count = 0
    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; 2. Camera-Facing NS Column Wall:
    ; P0 = lat + 80 (20*4), P1 = +84, P2 = +88, P3 = +92
    ; T0 = lat + 96 (24*4), T1 = +100, T2 = +104, T3 = +108
    ; Read cos_yaw from cam_ptr (frame + 0) + 4
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    iwt tmp, #4
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)           ; r0 = cos_yaw
    with r0
    add #0
    blt @pillar_wall_north
    nop

    ; South Wall: T3(108), T2(104), P2(88), P3(92)
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0
    iwt tmp, #108
    with r0
    add tmp
    move v0_p, r0       ; T3
    move r0, lat_ptr
    iwt tmp, #104
    with r0
    add tmp
    move v1_p, r0       ; T2
    move r0, lat_ptr
    iwt tmp, #88
    with r0
    add tmp
    move v2_p, r0       ; P2
    move r0, lat_ptr
    iwt tmp, #92
    with r0
    add tmp
    move v3_p, r0       ; P3
    bra @pillar_ns_wall_done
    nop

@pillar_wall_north:
    ; North Wall: T1(100), T0(96), P0(80), P1(84)
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0
    iwt tmp, #100
    with r0
    add tmp
    move v0_p, r0       ; T1
    move r0, lat_ptr
    iwt tmp, #96
    with r0
    add tmp
    move v1_p, r0       ; T0
    move r0, lat_ptr
    iwt tmp, #80
    with r0
    add tmp
    move v2_p, r0       ; P0
    move r0, lat_ptr
    iwt tmp, #84
    with r0
    add tmp
    move v3_p, r0       ; P1

@pillar_ns_wall_done:
    iwt uv_arg, #UV_MODE_WALL_NS
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; 3. Camera-Facing EW Column Wall:
    ; Read sin_yaw from cam_ptr (frame + 0) + 2
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; r0 = sin_yaw
    with r0
    add #0
    blt @pillar_wall_west
    nop

    ; East Wall: T2(104), T1(100), P1(84), P2(88)
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0
    iwt tmp, #104
    with r0
    add tmp
    move v0_p, r0       ; T2
    move r0, lat_ptr
    iwt tmp, #100
    with r0
    add tmp
    move v1_p, r0       ; T1
    move r0, lat_ptr
    iwt tmp, #84
    with r0
    add tmp
    move v2_p, r0       ; P1
    move r0, lat_ptr
    iwt tmp, #88
    with r0
    add tmp
    move v3_p, r0       ; P2
    bra @pillar_ew_wall_done
    nop

@pillar_wall_west:
    ; West Wall: T0(96), T3(108), P3(92), P0(80)
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    move lat_ptr, r0
    iwt tmp, #96
    with r0
    add tmp
    move v0_p, r0       ; T0
    move r0, lat_ptr
    iwt tmp, #108
    with r0
    add tmp
    move v1_p, r0       ; T3
    move r0, lat_ptr
    iwt tmp, #92
    with r0
    add tmp
    move v2_p, r0       ; P3
    move r0, lat_ptr
    iwt tmp, #80
    with r0
    add tmp
    move v3_p, r0       ; P0

@pillar_ew_wall_done:
    iwt uv_arg, #UV_MODE_WALL_EW
    ibt tex_arg, #1
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; 4. Column Top Cap (16x16) at +2h: T0(96), T1(100), T2(104), T3(108)
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt tmp, #96
    with r0
    add tmp
    move v0_p, r0       ; T0
    inc r0
    inc r0
    inc r0
    inc r0
    move v1_p, r0       ; T1
    inc r0
    inc r0
    inc r0
    inc r0
    move v2_p, r0       ; T2
    inc r0
    inc r0
    inc r0
    inc r0
    move v3_p, r0       ; T3
    iwt uv_arg, #UV_MODE_HORIZONTAL
    ibt tex_arg, #0
    call gsu_iso_compile_quad_face v0_p, v1_p, v2_p, v3_p, uv_arg, tex_arg

    ; Store trap count for PRIM_PILLAR:
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 10 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)
    move entry_off, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    with r0
    add entry_off
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_pillar:
    ; ==========================================================================
    ; 13. Compile PRIM_FOLIAGE_CROSS (arch=11):
    ; ==========================================================================
    iwt ptr, #gsu_iso_effective_arch_mask
    ldw (ptr)
    iwt tmp, #(1 << PRIM_FOLIAGE_CROSS)
    from r0
    and tmp
    bne :+
    nop
    iwt r15, #@skip_foliage_cross
    nop
:
    ; Precompute Center points K_bot and K_top:
    ; K_bot.x = MN.x + MW.x
    ; K_bot.y = MN.y + MW.y
    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt tmp, #64
    with r0
    add tmp
    move src_ptr, r0    ; &MN
    ldw (src_ptr)       ; MN.x
    move kx, r0
    inc src_ptr
    inc src_ptr
    ldw (src_ptr)       ; MN.y
    move ky, r0

    iwt ptr, #gsu_iso_render_frame + 4
    ldw (ptr)
    iwt tmp, #76
    with r0
    add tmp
    move src_ptr, r0    ; &MW
    ldw (src_ptr)       ; MW.x
    with kx
    add r0              ; K_bot.x = MN.x + MW.x
    inc src_ptr
    inc src_ptr
    ldw (src_ptr)       ; MW.y
    with ky
    add r0              ; K_bot.y = MN.y + MW.y

    ; Store K_bot at frame + 144
    iwt ptr, #gsu_iso_render_frame + 144
    from kx
    stw (ptr)           ; K_bot.x
    inc ptr
    inc ptr
    from ky
    stw (ptr)           ; K_bot.y

    ; Store K_top at frame + 148: (K_bot.x, K_bot.y - 28)
    inc ptr
    inc ptr
    from kx
    stw (ptr)           ; K_top.x
    inc ptr
    inc ptr
    move r0, ky
    iwt tmp, #28
    with r0
    sub tmp
    from r0
    stw (ptr)           ; K_top.y

    ; entry_ptr = compile_out_ptr (+64)
    iwt ptr, #gsu_iso_render_frame + 64
    ldw (ptr)
    move entry_p, r0
    iwt ptr, #gsu_iso_render_frame + 152
    from entry_p
    stw (ptr)

    ; entry_offset = entry_ptr - arch_traps_ptr
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    from entry_p
    sub r0
    move entry_off, r0

    ; Store entry_offset in arch_lut for all 4 rotations (A=11: 11 * 4 * 2 = 88)
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 11 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    from entry_off
    stw (ptr)           ; rot 0
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 1
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 2
    inc ptr
    inc ptr
    from entry_off
    stw (ptr)           ; rot 3

    ; Reserve word for trap_count:
    inc entry_p
    inc entry_p
    iwt ptr, #gsu_iso_render_frame + 64
    from entry_p
    stw (ptr)

    ; Reset arch_trap_count = 0
    iwt ptr, #gsu_iso_render_frame + 66
    iwt r0, #0
    from r0
    stw (ptr)

    ; 2. Emit 4 fins in Yaw-Quadrant Back-to-Front order:
    ; (The 2 receding fins first, then the 2 camera-facing fins)
    ; Step A: Receding NS fin (Fin_N if cos_yaw >= 0, else Fin_S)
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    iwt tmp, #4
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @foliage_fin_step_a_alt
    nop
    call gsu_iso_compile_fin_n
    bra @foliage_fin_step_a_done
    nop
@foliage_fin_step_a_alt:
    call gsu_iso_compile_fin_s
@foliage_fin_step_a_done:

    ; Step B: Receding EW fin (Fin_W if sin_yaw >= 0, else Fin_E)
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @foliage_fin_step_b_alt
    nop
    call gsu_iso_compile_fin_w
    bra @foliage_fin_step_b_done
    nop
@foliage_fin_step_b_alt:
    call gsu_iso_compile_fin_e
@foliage_fin_step_b_done:

    ; Step C: Camera-facing NS fin (Fin_S if cos_yaw >= 0, else Fin_N)
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    iwt tmp, #4
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)           ; cos_yaw
    with r0
    add #0
    blt @foliage_fin_step_c_alt
    nop
    call gsu_iso_compile_fin_s
    bra @foliage_fin_step_c_done
    nop
@foliage_fin_step_c_alt:
    call gsu_iso_compile_fin_n
@foliage_fin_step_c_done:

    ; Step D: Camera-facing EW fin (Fin_E if sin_yaw >= 0, else Fin_W)
    iwt ptr, #gsu_iso_render_frame
    ldw (ptr)
    inc r0
    inc r0
    move ptr, r0
    ldw (ptr)           ; sin_yaw
    with r0
    add #0
    blt @foliage_fin_step_d_alt
    nop
    call gsu_iso_compile_fin_e
    bra @foliage_fin_step_d_done
    nop
@foliage_fin_step_d_alt:
    call gsu_iso_compile_fin_w
@foliage_fin_step_d_done:

    ; Store trap count for PRIM_FOLIAGE_CROSS:
    iwt ptr, #gsu_iso_render_frame + 66
    ldw (ptr)
    move trap_cnt, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    iwt tmp, #(arch_traps_table::arch_lut + 11 * 4 * 2)
    with r0
    add tmp
    move ptr, r0
    ldw (ptr)
    move entry_off, r0
    iwt ptr, #gsu_iso_render_frame + 6
    ldw (ptr)
    with r0
    add entry_off
    move ptr, r0
    from trap_cnt
    stw (ptr)

@skip_foliage_cross:
    ; Compile 8 canonical Edge Panel templates into arch_buf:
    call gsu_iso_compile_edge_panels

@rot_compile_done:
    ; Restore ROMBR to bank 4 for texture atlas
    ibt r0, #4
    romb

    ; Return 1 (recompiled)
    iwt recompiled_flag, #1
    return
endfunction

; ==============================================================================
; gsu_iso_prebake_map
; Pre-computes 4-way static neighbor skirt drops into cell bytes +6 (drop_ns)
; and +7 (drop_ew) for all cells in map_ptr, and records the active archetype
; bitmask into gsu_iso_active_arch_mask. Marks map_header::reserved (+6) as $BACE.
;
; In:
;   map_ptr = r1: Pointer to map struct in GSURAM
;
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_prebake_map map_ptr
    ; Bank-$70 pointer to Map Grid map_header (+0 cols, +1 rows, +6 reserved=$BACE, +8 map_cell[]) (ABI input, r1)
    register map_ptr = r1
    ; Bank-$70 current map_cell pointer advancing +8B per cell (pinned to r14; no ROM prefetch occurs)
    register cell_ptr = r14
    ; Internal @get_nb_height helper return PC (@ret_s/@ret_n/@ret_e/@ret_w) (pinned to r12 for jmp r8..r13)
    register ret_pc = r12
    ; Map Grid width in Map Cells (map_header::cols, 4..16) for loop bounds, OOB checks, and j_nb*cols indexing
    register cols
    ; Map Grid depth in Map Cells (map_header::rows, 4..16) for outer loop bounds and OOB checks
    register rows
    ; 16-bit bitmask of Shape Archetypes present on the Map Grid (seeded with PRIM_FLAT, stored to gsu_iso_active_arch_mask)
    register active_mask
    ; Outer-loop Map Grid row index j (0..rows - 1)
    register j_idx
    ; Inner-loop Map Grid column index i (0..cols - 1)
    register i_idx
    ; Multi-phase Bank-$70 pointer and constant temp (header/cell/neighbor cursor, 1<<arch bit, #15 drop clamp, liquid checks)
    register ptr
    ; Current Map Cell solid column height in 1h Base Elevation steps (0 for liquids) for 4-way Cell Skirt drops
    register cell_solid_h
    ; Reused temp holding $1F mask and Shape Archetype ID (0..31), then signed neighbor row (j +/- 1 or j) for @get_nb_height
    register j_nb
    ; Signed neighbor column (i +/- 1 or i) input to @get_nb_height, then reused to accumulate neighbor surface elevation
    register i_nb
    ; Low 4-bit nibble (0..15) of packed Cell Skirt drop byte: clamped South drop for drop_ns (+6), then East drop for drop_ew (+7)
    register drop_lo

    ; cols = ldb(map_ptr + 0)
    move ptr, map_ptr
    ldb (ptr)
    lob
    move cols, r0

    ; rows = ldb(map_ptr + 1)
    inc ptr
    ldb (ptr)
    lob
    move rows, r0

    ; active_mask = 1 (PRIM_FLAT is always active)
    iwt active_mask, #1

    ; cell_ptr = map_ptr + 8
    move cell_ptr, map_ptr
    iwt r0, #8
    with cell_ptr
    add r0

    ; Outer loop: j = 0..rows-1
    iwt j_idx, #0
@j_loop:
    ; Inner loop: i = 0..cols-1
    iwt i_idx, #0
@i_loop:
    ; Read cell base_height (cell_ptr + 0)
    move ptr, cell_ptr
    ldb (ptr)
    lob
    move cell_solid_h, r0   ; base_height

    ; Read cell archetype_id (cell_ptr + 1)
    inc ptr
    ldb (ptr)
    lob
    iwt j_nb, #$001F
    with r0
    and j_nb
    move j_nb, r0           ; arch (0..31)

    ; Accumulate into active_mask: active_mask |= (1 << arch)
    iwt ptr, #1
    from j_nb
    sub #0
    beq @shift_done
    nop
    move r0, j_nb
@shift_loop:
    with ptr
    add ptr
    dec r0
    bne @shift_loop
    nop
@shift_done:
    with active_mask
    or ptr                  ; active_mask |= (1 << arch)

    ; cell_solid_h: if arch == PRIM_LIQUID_SHALLOW or PRIM_LIQUID_DEEP -> 0, else base_height
    iwt r0, #PRIM_LIQUID_SHALLOW
    from j_nb
    cmp r0
    beq @cell_is_liquid
    nop
    iwt r0, #PRIM_LIQUID_DEEP
    from j_nb
    cmp r0
    bne @cell_not_liquid
    nop
@cell_is_liquid:
    iwt cell_solid_h, #0
@cell_not_liquid:

    ; 1. South neighbor (j + 1, i): drop_s
    move j_nb, j_idx
    inc j_nb                ; j_nb = j + 1
    move i_nb, i_idx        ; i_nb = i
    iwt ret_pc, #@ret_s
    iwt r15, #@get_nb_height
    nop
@ret_s:
    from cell_solid_h
    sub r0                  ; cell_solid_h - nb_h
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #15
    from ptr
    cmp r0
    bge :+
    nop
    move r0, ptr
:
    move drop_lo, r0        ; drop_s (0..15)

    ; 2. North neighbor (j - 1, i): drop_n
    move j_nb, j_idx
    dec j_nb                ; j_nb = j - 1
    move i_nb, i_idx        ; i_nb = i
    iwt ret_pc, #@ret_n
    iwt r15, #@get_nb_height
    nop
@ret_n:
    from cell_solid_h
    sub r0                  ; cell_solid_h - nb_h
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #15
    from ptr
    cmp r0
    bge :+
    nop
    move r0, ptr
:
    ; pack drop_ns = drop_s | (drop_n << 4)
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0                  ; drop_n << 4
    with r0
    or drop_lo              ; r0 = drop_s | (drop_n << 4)
    from cell_ptr
    to ptr
    add #6
    from r0
    stb (ptr)               ; cell_ptr + 6 = drop_ns

    ; 3. East neighbor (j, i + 1): drop_e
    move j_nb, j_idx        ; j_nb = j
    move i_nb, i_idx
    inc i_nb                ; i_nb = i + 1
    iwt ret_pc, #@ret_e
    iwt r15, #@get_nb_height
    nop
@ret_e:
    from cell_solid_h
    sub r0                  ; cell_solid_h - nb_h
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #15
    from ptr
    cmp r0
    bge :+
    nop
    move r0, ptr
:
    move drop_lo, r0        ; drop_e (0..15)

    ; 4. West neighbor (j, i - 1): drop_w
    move j_nb, j_idx        ; j_nb = j
    move i_nb, i_idx
    dec i_nb                ; i_nb = i - 1
    iwt ret_pc, #@ret_w
    iwt r15, #@get_nb_height
    nop
@ret_w:
    from cell_solid_h
    sub r0                  ; cell_solid_h - nb_h
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #15
    from ptr
    cmp r0
    bge :+
    nop
    move r0, ptr
:
    ; pack drop_ew = drop_e | (drop_w << 4)
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0                  ; drop_w << 4
    with r0
    or drop_lo              ; r0 = drop_e | (drop_w << 4)
    from cell_ptr
    to ptr
    add #7
    from r0
    stb (ptr)               ; cell_ptr + 7 = drop_ew

    ; Advance cell_ptr += 8
    iwt r0, #8
    with cell_ptr
    add r0

    ; Advance i:
    inc i_idx
    from i_idx
    cmp cols                ; i < cols?
    bge :+
    nop
    iwt r15, #@i_loop
    nop
:

    ; Advance j:
    inc j_idx
    from j_idx
    cmp rows                ; j < rows?
    bge :+
    nop
    iwt r15, #@j_loop
    nop
:

    ; Store accumulated active_mask into gsu_iso_active_arch_mask:
    iwt ptr, #gsu_iso_active_arch_mask
    from active_mask
    stw (ptr)

    ; Mark map as pre-baked: store $BACE in map_header::reserved (map_ptr + 6)
    from map_ptr
    to ptr
    add #6
    iwt r0, #$BACE
    stw (ptr)

    return

; Internal helper: reads neighbor surface elevation at (i_nb, j_nb)
; Returns surface height in r0 (0 if OOB). Returns via jmp ret_pc.
@get_nb_height:
    from j_nb
    add #0
    bmi @nb_oob
    nop
    from j_nb
    cmp rows                ; j_nb >= rows?
    bge @nb_oob
    nop
    from i_nb
    add #0
    bmi @nb_oob
    nop
    from i_nb
    cmp cols                ; i_nb >= cols?
    bge @nb_oob
    nop

    ; in bounds: offset = (j_nb * cols + i_nb) * 8
    from j_nb
    mult cols               ; r0 = j_nb * cols
    add i_nb                ; + i_nb
    add r0
    add r0
    add r0                  ; * 8
    move ptr, map_ptr
    with ptr
    add #8                  ; skip header
    with ptr
    add r0                  ; nb cell_ptr

    ldb (ptr)               ; nb base_height
    lob
    move i_nb, r0           ; nb base_height
    inc ptr
    ldb (ptr)               ; nb arch
    lob
    iwt ptr, #$001F
    with r0
    and ptr                 ; r0 = nb arch
    iwt ptr, #PRIM_LIQUID_SHALLOW
    from r0
    cmp ptr
    bne :+
    nop
    inc i_nb                ; shallow liquid surface = base_height + 1
    bra @nb_ret
    nop
:
    iwt ptr, #PRIM_LIQUID_DEEP
    from r0
    cmp ptr
    bne @nb_ret
    nop
    inc i_nb
    inc i_nb                ; deep liquid surface = base_height + 2
@nb_ret:
    move r0, i_nb
    jmp ret_pc
    nop

@nb_oob:
    iwt r0, #0
    jmp ret_pc
    nop
endfunction

; ==============================================================================
; gsu_iso_stamp_edge_panel
; Stamps pre-compiled Edge Panel trapezoids for a given compass edge (0..3).
; In:
;   r1 = edge_idx (0=North, 1=East, 2=South, 3=West)
; Modifies:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r14
; ==============================================================================
function gsu_iso_stamp_edge_panel edge_idx
    ; Compass edge index (0=North, 1=East, 2=South, 3=West) selecting Edge Panel template and U axis (ABI input, r1)
    register edge_idx = r1
    ; Bank-$70 scratch pointer loading map_render_frame fields (panel_flags, panel_lut, arch_traps_ptr, i_cur/j_cur, base_height)
    register ptr
    ; Edge Panel height selector (0=1h parapet, 1=2h tall facade) extracted from panel_flags bit PANEL_TALL_2H
    register is_2h
    ; Byte offset (0..14, ((edge_idx << 1) | is_2h) * 2) into map_render_frame::panel_lut
    register panel_off
    ; Byte offset within ARCH_TRAPS (arch_traps_ptr) locating the selected Edge Panel's [trap_count, cached_trap...] record
    register entry_off
    ; Scanline Trapezoid count for the selected Edge Panel (0 exits early; handed off to r14 as queue loop counter)
    register trap_cnt
    ; Bank-$70 pointer into ARCH_TRAPS at the Edge Panel's trap_count word, then +2 to first cached_trap (handed off to r1)
    register trap_ptr
    ; World-space Texture Atlas U offset in Q8.8 (i_cur << 13 for NS, j_cur << 13 for EW), handed off to r5
    register u_off
    ; World-space Texture Atlas V offset in Q(16-S).S ((base_height * 16) << gsu_runtime_stride_shift), handed off to r6
    register v_off
    ; Scratch register passed to _gsu_iso_v_offset_16 to address Bank-$70 gsu_v16_shifted while computing v_off
    register shift_tmp

    ; Determine is_2h (0 for 1h, 1 for 2h):
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    ldw (ptr)
    iwt is_2h, #PANEL_TALL_2H
    with r0
    and is_2h
    beq :+
    nop
    iwt is_2h, #1           ; is_2h = 1
    bra :++
    nop
:
    iwt is_2h, #0           ; is_2h = 0
:

    ; panel_idx = (edge_idx << 1) | is_2h
    from edge_idx
    to panel_off
    add edge_idx            ; edge_idx << 1
    with panel_off
    or is_2h                ; panel_idx (0..7)
    with panel_off
    add panel_off           ; byte offset in panel_lut (panel_idx * 2)

    ; Read entry_offset from panel_lut:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_lut
    with ptr
    add panel_off
    ldw (ptr)
    move entry_off, r0

    ; Read trap_count from arch_traps_ptr + entry_offset:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    with r0
    add entry_off
    move trap_ptr, r0       ; entry_ptr
    ldw (trap_ptr)
    move trap_cnt, r0
    moves trap_cnt, trap_cnt
    bne @panel_has_traps
    nop
    return
@panel_has_traps:
    inc trap_ptr
    inc trap_ptr            ; pointer to first cached_trap

    ; Determine UV offsets (u_off, v_off):
    ; If edge_idx & 1 == 0 (North=0, South=2): u_off = i_cur << 13
    ; If edge_idx & 1 != 0 (East=1, West=3):   u_off = j_cur << 13
    from edge_idx
    to r0
    and #1
    bne @panel_ew_uv
    nop

    ; NS UV:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    ldw (ptr)
    swap
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    move u_off, r0
    bra @panel_v_uv
    nop

@panel_ew_uv:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    ldw (ptr)
    swap
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    with r0
    add r0
    move u_off, r0

@panel_v_uv:
    ; v_off = (base_height * 16) << gsu_runtime_stride_shift:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::base_height
    ldw (ptr)
    _gsu_iso_v_offset_16 v_off, shift_tmp

    ; Hand off all symbolic results to raw gsu_iso_queue_trap ABI regs (r1..r7, r14)
    ; in a single conflict-free block immediately before the trap loop.
    move r14, trap_cnt
    move r5, u_off
    move r6, v_off
    move r1, trap_ptr
    lm r7, (gsu_iso_render_frame + map_render_frame::panel_tex_id)
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r4, (gsu_iso_render_frame + map_render_frame::anchor_y)
    ibt r2, #0
@panel_trap_loop:
    call gsu_iso_queue_trap
    iwt r0, #.sizeof(cached_trap)
    with r1
    add r0
    dec r14
    bne @panel_trap_loop
    nop
    return
endfunction

.segment "GSUDATA"

; 256-byte quadrant diagonal index tables (each entry is (j << 3) | i)
.export gsu_iso_quadrant_tables
gsu_iso_quadrant_tables:
    ; Q0: cos >= 0, sin >= 0
    .byte $00, $08, $01, $10, $09, $02, $18, $11
    .byte $0A, $03, $20, $19, $12, $0B, $04, $28
    .byte $21, $1A, $13, $0C, $05, $30, $29, $22
    .byte $1B, $14, $0D, $06, $38, $31, $2A, $23
    .byte $1C, $15, $0E, $07, $39, $32, $2B, $24
    .byte $1D, $16, $0F, $3A, $33, $2C, $25, $1E
    .byte $17, $3B, $34, $2D, $26, $1F, $3C, $35
    .byte $2E, $27, $3D, $36, $2F, $3E, $37, $3F
    ; Q1: cos >= 0, sin < 0
    .byte $07, $0F, $06, $17, $0E, $05, $1F, $16
    .byte $0D, $04, $27, $1E, $15, $0C, $03, $2F
    .byte $26, $1D, $14, $0B, $02, $37, $2E, $25
    .byte $1C, $13, $0A, $01, $3F, $36, $2D, $24
    .byte $1B, $12, $09, $00, $3E, $35, $2C, $23
    .byte $1A, $11, $08, $3D, $34, $2B, $22, $19
    .byte $10, $3C, $33, $2A, $21, $18, $3B, $32
    .byte $29, $20, $3A, $31, $28, $39, $30, $38
    ; Q2: cos < 0, sin >= 0
    .byte $38, $30, $39, $28, $31, $3A, $20, $29
    .byte $32, $3B, $18, $21, $2A, $33, $3C, $10
    .byte $19, $22, $2B, $34, $3D, $08, $11, $1A
    .byte $23, $2C, $35, $3E, $00, $09, $12, $1B
    .byte $24, $2D, $36, $3F, $01, $0A, $13, $1C
    .byte $25, $2E, $37, $02, $0B, $14, $1D, $26
    .byte $2F, $03, $0C, $15, $1E, $27, $04, $0D
    .byte $16, $1F, $05, $0E, $17, $06, $0F, $07
    ; Q3: cos < 0, sin < 0
    .byte $3F, $37, $3E, $2F, $36, $3D, $27, $2E
    .byte $35, $3C, $1F, $26, $2D, $34, $3B, $17
    .byte $1E, $25, $2C, $33, $3A, $0F, $16, $1D
    .byte $24, $2B, $32, $39, $07, $0E, $15, $1C
    .byte $23, $2A, $31, $38, $06, $0D, $14, $1B
    .byte $22, $29, $30, $05, $0C, $13, $1A, $21
    .byte $28, $04, $0B, $12, $19, $20, $03, $0A
    .byte $11, $18, $02, $09, $10, $01, $08, $00

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
.include "sprite_mask.i"

.segment "GSUCODE"

; ==============================================================================
; gsu_draw_highlight_trap
; Lightweight checkerboard flat-color trapezoid rasterizer for Tactical Cell
; Highlights (Issue #35). Stamps a 50% 1x1 checkerboard (`(x ^ y) & 1 == 0`)
; over a pre-compiled `cached_trap` using `color_idx`, allowing underlying
; terrain texture to show through while conforming pixel-for-pixel to Base
; Elevation, Shape Archetype (Flat/Stairs/Wedge/Liquid), and camera yaw.
;
; In:
;   trap_ptr   = r1: Pointer to `cached_trap` in Bank $70 GSURAM
;   anchor_x   = r2: Cell screen anchor X (signed 16-bit)
;   anchor_y   = r3: Cell screen anchor Y (signed 16-bit)
;   frame_half = r4: Active frame half (0 = Pass 0, non-zero = Pass 1)
;   color_idx  = r5: BG1 palette color index (1..15)
; Postconditions:
;   - `CMODE == 0`, `RAMBR == 0`
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13
; ==============================================================================
function gsu_draw_highlight_trap trap_ptr, anchor_x, anchor_y, frame_half, color_idx
    ; Bank-$70 pointer to pre-compiled cached_trap Scanline Trapezoid, saved to gsu_hl_trap_ptr before r1 plots X (ABI input, r1)
    register trap_ptr = r1
    ; Signed 16-bit Map Cell screen anchor X (pixels), copied to anchor_x_eff before r2 plots Y (ABI input, r2)
    register anchor_x = r2
    ; Signed 16-bit Map Cell screen anchor Y (pixels), offset by +dy_start and top-clipped before moving to r2 (ABI input, r3)
    register anchor_y = r3
    ; Active Frame Half (0=Pass 0 left [0..127], non-zero=Pass 1 right [128..viewport_w-1]) (ABI input, r4)
    register frame_half = r4
    ; BG1 Cell Highlight palette color index (1..15) latched into hardware COLR for 1x1 checkerboard plot (ABI input, r5)
    register color_idx = r5
    ; Bank-$70 scratch pointer addressing cached_trap fields (line_count, xL_start/xR_start, dxL_dy/dxR_dy)
    register ptr
    ; Visible scanline count of the Scanline Trapezoid (top/bottom-clipped to [0, GSU_ISO_SCREEN_H), saved to gsu_hl_lines_left)
    register line_cnt
    ; Count of clipped top scanlines above y=0 (max(0, -y)), passed to hardware r12 loop to pre-advance xL/xR
    register skip_lines
    ; Vertical viewport ceiling #GSU_ISO_SCREEN_H (default 160 px) for off-screen rejection and bottom clipping
    register limit_val
    ; Frame Half-local screen anchor X in Q8.8 (((anchor_x - 128 * frame_half) & $FF) << 8), added to xL_start/xR_start
    register anchor_x_eff
    ; Left-edge horizontal slope cached_trap::dxL_dy (+8, signed Q8.8) accumulated across skipped and rendered scanlines
    register dxL_val
    ; Right-edge horizontal slope cached_trap::dxR_dy (+10, signed Q8.8) accumulated across skipped and rendered scanlines
    register dxR_val
    ; Current left-edge X: signed Q8.8 during clipping/step, then Frame Half-local pixel X aligned to checkerboard parity
    register xL_val
    ; Current right-edge X: signed Q8.8 during clipping/step, then Frame Half-local pixel X clamped to gsu_hl_max_x
    register xR_val
    ; Constant byte mask #$00FF used after swap to extract unsigned integer pixel X from non-negative Q8.8 xL/xR
    register mask_ff

    ; Set normal opaque color plotting and highlight color
    ibt r0, #0
    cmode
    from color_idx
    color

    ; y = anchor_y + dy_start (+0)
    ldw (trap_ptr)
    with anchor_y
    add r0

    ; line_count (+2)
    from trap_ptr
    to ptr
    add #2
    to line_cnt
    ldw (ptr)

    ; Early exit if line_count <= 0
    from line_cnt
    sub #1
    blt @hl_early_exit
    nop

    ; Vertical bounds check against [0 .. GSU_ISO_SCREEN_H - 1]
    from anchor_y
    add line_cnt
    sub #1
    blt @hl_early_exit
    nop

    iwt limit_val, #GSU_ISO_SCREEN_H
    from anchor_y
    cmp limit_val
    bge @hl_early_exit
    nop

    ; Top clipping: if y < 0, skip = -y, y = 0, line_count -= skip
    moves anchor_y, anchor_y
    bpl @hl_no_top_clip
    nop
    ibt r0, #0
    sub anchor_y
    move skip_lines, r0
    from skip_lines
    cmp line_cnt
    bge @hl_early_exit
    nop
    with line_cnt
    sub skip_lines
    ibt anchor_y, #0
    bra @hl_top_clip_done
    nop
@hl_no_top_clip:
    ibt skip_lines, #0
@hl_top_clip_done:
    ; Bottom clipping: if y + line_count > GSU_ISO_SCREEN_H, clamp
    from anchor_y
    add line_cnt
    from limit_val
    cmp r0
    bge @hl_bottom_ok
    nop
    from limit_val
    to line_cnt
    sub anchor_y
@hl_bottom_ok:
    from line_cnt
    sub #1
    bge @hl_bounds_ok
    nop
@hl_early_exit:
    return

@hl_bounds_ok:
    sm (gsu_hl_lines_left), line_cnt
    sm (gsu_hl_trap_ptr), trap_ptr

    ; Compute anchor_x_eff in Q8.8 (matches draw_cached_trap.i) and max_x
    move anchor_x_eff, anchor_x
    moves frame_half, frame_half
    beq @hl_pass0_x
    nop
    ibt r0, #$80
    with anchor_x_eff
    add r0                      ; anchor_x - 128
    iwt r0, #(GSU_ISO_VIEWPORT_W - 128)
    bra @hl_store_max_x
    nop
@hl_pass0_x:
    iwt r0, #128
@hl_store_max_x:
    sm (gsu_hl_max_x), r0
    with anchor_x_eff
    lob
    with anchor_x_eff
    swap                        ; anchor_x_eff << 8 (Q8.8)

    ; Initialize xL (+4) and xR (+6)
    from trap_ptr
    to ptr
    add #4
    ldw (ptr)
    add anchor_x_eff
    sm (gsu_hl_xL), r0

    inc ptr
    inc ptr
    ldw (ptr)
    add anchor_x_eff
    sm (gsu_hl_xR), r0

    ; Advance xL, xR by top-clip skip lines if skip_lines > 0
    moves skip_lines, skip_lines
    beq @hl_skip_done
    nop
    move r12, skip_lines
    from trap_ptr
    to ptr
    add #8                      ; &dxL_dy (+8)
    to dxL_val
    ldw (ptr)
    inc ptr
    inc ptr
    to dxR_val
    ldw (ptr)
    lm xL_val, (gsu_hl_xL)
    lm xR_val, (gsu_hl_xR)
    iwt r13, #@hl_skip_loop
@hl_skip_loop:
    with xL_val
    add dxL_val
    with xR_val
    add dxR_val
    loop
    nop
    sm (gsu_hl_xL), xL_val
    sm (gsu_hl_xR), xR_val
@hl_skip_done:

    ; r2 = hardware PLOT Y coordinate (anchor_y)
    move r2, anchor_y

@hl_scanline_loop:
    lm xL_val, (gsu_hl_xL)
    lm xR_val, (gsu_hl_xR)

    ; If both xL and xR have bit 15 set (both < 0 or both >= 128): skip
    from xL_val
    and xR_val
    bmi @hl_skip_scanline
    nop

    iwt mask_ff, #$00FF

    ; Extract integer xR (clamped to 128 if bit 15 set)
    moves xR_val, xR_val
    bpl @hl_xR_pos
    nop
    iwt xR_val, #128
    bra @hl_xR_ready
    nop
@hl_xR_pos:
    with xR_val
    swap
    with xR_val
    and mask_ff
@hl_xR_ready:

    ; Extract signed integer xL
    moves xL_val, xL_val
    bpl @hl_xL_pos
    nop
    with xL_val
    swap
    with xL_val
    sex
    bra @hl_xL_ready
    nop
@hl_xL_pos:
    with xL_val
    swap
    with xL_val
    and mask_ff
@hl_xL_ready:

    ; Clamp xR against active half's max_x
    lm r0, (gsu_hl_max_x)
    from xR_val
    cmp r0
    blt @hl_xR_clamped
    nop
    move xR_val, r0
@hl_xR_clamped:

    ; Clamp xL against 0
    moves xL_val, xL_val
    bpl @hl_xL_clamped
    nop
    ibt xL_val, #0
@hl_xL_clamped:

    ; Align xL to 1x1 checkerboard parity: plot where (x ^ y) & 1 == 0
    from xL_val
    xor r2
    and #1
    beq @hl_parity_ok
    nop
    inc xL_val
@hl_parity_ok:

    ; Skip if xL >= xR
    from xL_val
    cmp xR_val
    bge @hl_skip_scanline
    nop

    ; count = ((xR - xL) + 1) >> 1
    from xR_val
    sub xL_val
    add #1
    lsr
    move r12, r0
    move r1, xL_val             ; hardware PLOT X = xL
    iwt r13, #@hl_px_loop
@hl_px_loop:
    plot                        ; plots color_idx at (r1, r2), r1 += 1
    loop
    inc r1                      ; delay slot: r1 += 1 again -> stride = +2

@hl_skip_scanline:
    ; Advance xL += dxL_dy, xR += dxR_dy
    lm ptr, (gsu_hl_trap_ptr)
    with ptr
    add #8
    to dxL_val
    ldw (ptr)
    inc ptr
    inc ptr
    to dxR_val
    ldw (ptr)

    lm r0, (gsu_hl_xL)
    add dxL_val
    sm (gsu_hl_xL), r0

    lm r0, (gsu_hl_xR)
    add dxR_val
    sm (gsu_hl_xR), r0

    inc r2                      ; y++
    lm r0, (gsu_hl_lines_left)
    dec r0
    sm (gsu_hl_lines_left), r0
    moves r0, r0
    beq @hl_scanlines_done
    nop
    iwt r15, #@hl_scanline_loop
    nop
@hl_scanlines_done:

    return
endfunction

; ==============================================================================
; gsu_iso_stamp_cell_highlight
; Stamps a checkerboard highlight across the current cell's projected top face
; (Step 3B, between Step 3 Archetype and Step 4 `@step_4_unit_hook`).
;
; In:
;   hl_code = r1: Tactical highlight code (1=Move, 2=Attack, 3=Cursor)
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_stamp_cell_highlight hl_code
    ; Cell Highlight code from Scene Render Descriptor cell_highlights[] (1=Move, 2=Attack, 3=Cursor) (ABI input, r1)
    register hl_code = r1
    ; Bank-$70 scratch pointer (map_render_frame, arch_lut, cached_trap::tex_id) and .sizeof(cached_trap) stride temp
    register ptr
    ; Packed Map Cell archetype_id word ([7:6] rotation 0..3, [5:0] Shape Archetype ID) from map_render_frame
    register arch_id
    ; Multi-phase constant/mask temp (#$001F archetype mask, #3 rotation mask, #326 arch_lut offset, #24 tex_id offset)
    register mask_val
    ; Base Shape Archetype index (0..31), then arch_lut byte offset ((A << 2) | R) * 2 (0..126, bounds-checked < 128)
    register arch_idx
    ; Bank-$70 base pointer to ARCH_TRAPS (map_render_frame::arch_traps_ptr) added to arch_lut entry offset
    register arch_base
    ; Bank-$70 pointer walking Shape Archetype cached_trap entries (+26B/iter, live across gsu_draw_highlight_trap)
    register trap_ptr
    ; Remaining Scanline Trapezoid count for the active Shape Archetype (live across gsu_draw_highlight_trap)
    register trap_rem
    ; Signed 16-bit Map Cell screen anchor X (pixels) loaded from map_render_frame::anchor_x for gsu_draw_highlight_trap
    register ax_val
    ; Signed 16-bit Map Cell screen anchor Y (pixels) loaded from map_render_frame::anchor_y for gsu_draw_highlight_trap
    register ay_val
    ; Active Frame Half (0=Pass 0 left, 1=Pass 1 right) loaded from map_render_frame::frame_half for gsu_draw_highlight_trap
    register cur_half
    ; Resolved BG1 Cell Highlight palette index (GSU_HL_COLOR_MOVE/ATTACK/CURSOR, 1..15) passed to gsu_draw_highlight_trap
    register hl_col

    ; Map highlight code (1..3) -> BG1 palette color index
    from hl_code
    sub #GSU_HIGHLIGHT_MOVE
    beq @hl_col_move
    nop
    from hl_code
    sub #GSU_HIGHLIGHT_ATTACK
    beq @hl_col_attack
    nop
    from hl_code
    sub #GSU_HIGHLIGHT_CURSOR
    beq @hl_col_cursor
    nop
    return

@hl_col_move:
    iwt r0, #GSU_HL_COLOR_MOVE
    bra @hl_col_ready
    nop
@hl_col_attack:
    iwt r0, #GSU_HL_COLOR_ATTACK
    bra @hl_col_ready
    nop
@hl_col_cursor:
    iwt r0, #GSU_HL_COLOR_CURSOR
@hl_col_ready:
    sm (gsu_hl_color), r0

    ; Inspect cell archetype_id
    iwt ptr, #gsu_iso_render_frame + map_render_frame::archetype_id
    ldw (ptr)
    move arch_id, r0
    iwt mask_val, #$001F
    from arch_id
    to arch_idx
    and mask_val                ; base archetype A

    ; PRIM_FLAT (0), PRIM_PILLAR (10), PRIM_FOLIAGE_CROSS (11) highlight flat_traps
    moves arch_idx, arch_idx
    bne @hl_chk_pillar
    nop
    iwt r15, #@hl_use_flat
    nop
@hl_chk_pillar:
    iwt r0, #PRIM_PILLAR
    from arch_idx
    cmp r0
    bne @hl_chk_foliage
    nop
    iwt r15, #@hl_use_flat
    nop
@hl_chk_foliage:
    iwt r0, #PRIM_FOLIAGE_CROSS
    from arch_idx
    cmp r0
    bne @hl_non_flat
    nop
    iwt r15, #@hl_use_flat
    nop
@hl_non_flat:

    ; Non-flat archetype (Wedge, Stairs, Liquid): lookup arch_lut[(A << 2) | R]
    with arch_idx
    add arch_idx
    with arch_idx
    add arch_idx                ; A << 2
    move r0, arch_id
    with r0
    add r0
    with r0
    add r0
    swap
    iwt mask_val, #3
    with r0
    and mask_val                ; r0 = R (0..3)
    with arch_idx
    add r0                      ; (A << 2) | R
    with arch_idx
    add arch_idx                ; byte offset (* 2)

    iwt r0, #128
    from arch_idx
    cmp r0
    blt @hl_lut_ok
    nop
    return
@hl_lut_ok:

    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    move arch_base, r0
    iwt mask_val, #326          ; offset of arch_lut
    with r0
    add mask_val
    with r0
    add arch_idx
    move ptr, r0
    ldw (ptr)                   ; r0 = entry_offset
    with r0
    add arch_base
    move trap_ptr, r0           ; &trap_count
    ldw (trap_ptr)
    move trap_rem, r0
    moves trap_rem, trap_rem
    bne @hl_arch_has_traps
    nop
    return
@hl_arch_has_traps:
    inc trap_ptr
    inc trap_ptr                ; first cached_trap

    ; Loop over archetype traps, stamping only top-surface traps (tex_id == 0)
    ; (sfx-optimizer automatically saves live trap_ptr & trap_rem across call)
@hl_arch_loop:
    move ptr, trap_ptr
    iwt mask_val, #24
    with ptr
    add mask_val
    ldw (ptr)                   ; original template surface type (0=top, 1=skirt, 2=panel)
    moves r0, r0
    bne @hl_arch_next
    nop

    iwt ptr, #gsu_iso_render_frame + map_render_frame::anchor_x
    to ax_val
    ldw (ptr)
    inc ptr
    inc ptr
    to ay_val
    ldw (ptr)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::frame_half
    to cur_half
    ldw (ptr)
    lm hl_col, (gsu_hl_color)
    call gsu_draw_highlight_trap trap_ptr, ax_val, ay_val, cur_half, hl_col

@hl_arch_next:
    iwt ptr, #.sizeof(cached_trap)
    with trap_ptr
    add ptr
    dec trap_rem
    bne @hl_arch_loop
    nop
    return

@hl_use_flat:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    move trap_ptr, r0
    ldw (trap_ptr)
    move trap_rem, r0           ; flat_count
    moves trap_rem, trap_rem
    beq @hl_done
    nop
    inc trap_ptr
    inc trap_ptr                ; &flat_traps[0]

@hl_flat_loop:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::anchor_x
    to ax_val
    ldw (ptr)
    inc ptr
    inc ptr
    to ay_val
    ldw (ptr)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::frame_half
    to cur_half
    ldw (ptr)
    lm hl_col, (gsu_hl_color)
    call gsu_draw_highlight_trap trap_ptr, ax_val, ay_val, cur_half, hl_col

    iwt ptr, #.sizeof(cached_trap)
    with trap_ptr
    add ptr
    dec trap_rem
    bne @hl_flat_loop
    nop

@hl_done:
    return
endfunction
.endif ; GSU_ISO_USE_SCENE_DESCRIPTOR

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
; Looks up `cell_entity_lut[j_cur * cols + i_cur]` and branches to `none_label`
; if entities are inactive or the cell has no entity (`GSU_ENTITY_NONE`).
; Out: r0 = entity slot index (0..7). Clobbers: r0, r1, r7.
.macro _gsu_iso_lookup_cell_entity none_label
    lm r0, (gsu_entity_lut_active)
    moves r0, r0
    beq none_label
    nop
    iwt r7, #gsu_iso_render_frame + map_render_frame::cols
    ldw (r7)
    iwt r7, #gsu_iso_render_frame + map_render_frame::j_cur
    to r1
    ldw (r7)
    umult r1                    ; r0 = j_cur * cols
    iwt r7, #gsu_iso_render_frame + map_render_frame::i_cur
    to r1
    ldw (r7)
    add r1                      ; r0 = cell_idx
    iwt r7, #cell_entity_lut
    with r7
    add r0
    ldb (r7)
    lob
    iwt r1, #GSU_ENTITY_NONE
    cmp r1
    beq none_label
    nop
.endmac
.endif ; GSU_ISO_USE_SCENE_DESCRIPTOR

.segment "GSUCODE"

; ==============================================================================
; gsu_iso_render
; Renders the Map Grid in back-to-front yaw-quadrant Painter's order,
; performing per-cell bounding box culling against active Frame Half and screen bounds.
; ==============================================================================
function gsu_iso_render map_ptr, cam_ptr, basis_ptr, arch_traps_ptr, frame_half, debug_order_ptr
    ; Bank-$70 pointer to Map Grid (map_header + map_cell[]), saved to map_render_frame::map_ptr (ABI input, r1)
    register map_ptr = r1
    ; Bank-$70 pointer to Isometric Camera (iso_camera), saved to map_render_frame::cam_ptr (ABI input, r2)
    register cam_ptr = r2
    ; Bank-$70 pointer to iso_basis screen-basis vectors, saved to map_render_frame::basis_ptr (ABI input, r3)
    register basis_ptr = r3
    ; Bank-$70 pointer to arch_traps_table Shape Archetype Scanline Trapezoid cache (ABI input, r4)
    register arch_traps_ptr = r4
    ; Active Frame Half (0=left [0,128), 1=right [128,VIEWPORT_W), <0=unclipped) (ABI input, r5)
    register frame_half = r5
    ; Optional Bank-$70 buffer pointer for (i<<8)|j traversal trace (0=normal stamping) (ABI input, r6)
    register debug_order_ptr = r6
    ; Hardware lmult multiplier holding j_cur or i_cur during row setup and 8x8 Q11.5 projection (hardware-pinned r6)
    register mul_b = r6
    ; Hardware lmult low-16-bit product receiving j*cols cell index and Q11.5 i*sx / j*sz products (hardware-pinned r4)
    register mul_lo = r4
    ; General Bank-$70 pointer across map_render_frame, map_header, map_cell, iso_camera, arch_traps_table, and descriptor
    register ptr
    ; Secondary Bank-$70 pointer into map_render_frame and gsu_iso_is_prebaked paired with ptr during unpack and stepping
    register frame_ptr
    ; Bank-$70 byte cursor stepping sequentially across the active 8-byte map_cell (+0 base_height..+7 drop_ew)
    register cell_ptr
    ; Multi-phase scratch for masks ($001F/$000F/$00FF), $BACE magic, struct offsets, cull bounds, and sx_*_q5 deltas
    register tmp
    ; Intermediate accumulator for Q11.5 row-anchor partial sums (origin_*_q5 + j*sz_*_q5) and debug trace packing
    register acc
    ; Map Grid width in Map Cells (map_header::cols, 4..16), stored to map_render_frame and passed to sprite mask LUT build
    register cols_v
    ; Map Grid depth in Map Cells (map_header::rows, 4..16), stored to map_render_frame::rows
    register rows_v
    ; Signed 16-bit screen X pixel origin for Map Cell (0,0,h=0) (map_header::origin_x)
    register orig_x
    ; Signed 16-bit screen Y pixel origin for Map Cell (0,0,h=0) (map_header::origin_z)
    register orig_z
    ; Isometric Camera sin_yaw (Q2.14) governing I-loop order, EW Edge Panel partition, Q11.5 basis, and 8x8 quadrant bit 0
    register sin_yaw
    ; Isometric Camera cos_yaw (Q2.14) governing J-loop order, NS Edge Panel partition, Q11.5 basis, and 8x8 quadrant bit 1
    register cos_yaw
    ; Back-to-front starting Map Grid index (0 or rows-1 / cols-1) stored to map_render_frame::j_start then i_start
    register start_v
    ; Signed Map Grid traversal step (+1 or -1) stored to map_render_frame::j_step then i_step
    register step_v
    ; Map Grid axis iteration count (rows then cols) stored to map_render_frame::j_count and i_count
    register cnt_v
    ; Receding-edge panel_flags bitmask (PANEL_N/S then PANEL_W/E) stored to map_render_frame::back_ns/ew_mask
    register back_m
    ; Receding compass edge index (0=N/2=S then 3=W/1=E) stored to map_render_frame::back_ns/ew_edge
    register back_e
    ; Camera-facing panel_flags bitmask (PANEL_S/N then PANEL_E/W) stored to map_render_frame::front_ns/ew_mask
    register front_m
    ; Camera-facing compass edge index (2=S/0=N then 1=E/3=W) stored to map_render_frame::front_ns/ew_edge
    register front_e
    ; Q11.5 fixed-point scratch computing sx_x/y_q5, sz_x/y_q5, and origin_x/z_q5 in map_render_frame
    register q5_val
    ; Yaw quadrant index (0..3, (cos_neg<<1)|sin_neg) shifted << 6 to copy the 64B 8x8 traversal table from ROM Bank $04
    register quad_idx
    ; Current 8x8 diagonal traversal step (0..63, from map_render_frame::cell_idx) indexing map_render_frame::quad_table
    register cell_idx
    ; Packed 8x8 Map Cell index (j<<3)|i (0..63) from quad_table[cell_idx], unpacked to i_cur/j_cur and cell_ptr offset
    register packed_idx
    ; Active Map Grid column index i (0..cols-1) synced with map_render_frame::i_cur
    register i_cur
    ; Active Map Grid row index j (0..rows-1) synced with map_render_frame::j_cur
    register j_cur
    ; Remaining column count (cols..1) in generic inner I-loop synced with map_render_frame::i_rem
    register i_rem
    ; Remaining row count (rows..1) in generic outer J-loop synced with map_render_frame::j_rem
    register j_rem
    ; Pre-baked map_cell::drop_ns (+6) byte packing South (low nibble) and North (high nibble) Cell Skirt drops ($BACE fast path)
    register drop_ns_b
    ; Pre-baked map_cell::drop_ew (+7) byte packing East (low nibble) and West (high nibble) Cell Skirt drops ($BACE fast path)
    register drop_ew_b
    ; Active Map Cell solid Base Elevation in Half-Block steps (0 for liquids) for fallback Cell Skirt drop calculation
    register solid_h
    ; Camera-facing neighbor Map Grid index (j_cur +/- 1 for NS, i_cur +/- 1 for EW) checked in fallback skirt path
    register nb_coord
    ; Neighbor Map Cell surface elevation in Half-Block steps (0 out of bounds) and temporary neighbor byte offset
    register nb_h
    ; Map Cell screen X anchor accumulated in Q11.5, rounded (+16 >> 5) to signed pixels for anchor_x and bbox culling
    register ax
    ; Map Cell screen Y anchor accumulated in Q11.5 with -448*base_height shift, rounded (+16 >> 5) to signed pixels for anchor_y
    register ay
    ; base_height << 6 (64*h in Q11.5), combined with h_sh9 for (h<<6)-(h<<9) = -448*h (-14 px/Half-Block step)
    register h_sh6
    ; base_height << 9 (512*h in Q11.5), subtracted from h_sh6 to yield -448*base_height without lmult
    register h_sh9
    ; Map Cell screen-space bbox left X (anchor_x + bbox_xmin, signed px) tested against Frame Half and VIEWPORT_W
    register xmin
    ; Map Cell screen-space bbox right X (anchor_x + bbox_xmax, signed px) tested against Frame Half left bound (0 or 128)
    register xmax
    ; Map Cell screen-space bbox top Y (anchor_y + bbox_ymin, signed px) tested against GSU_ISO_SCREEN_H (160)
    register ymin
    ; Map Cell screen-space bbox bottom Y (anchor_y + bbox_ymax + drop_px, signed px) tested < 0 for vertical culling
    register ymax
    ; Largest Cell Skirt drop max(drop_ns, drop_ew) in Half-Block steps, scaled by 14 px/step to extend ymax
    register max_drop
    ; map_render_frame::drop_ew (Half-Block steps) compared against drop_ns to compute max_drop
    register drop_ew_v
    ; Bank-$70 write cursor synced with map_render_frame::debug_order_ptr when recording traversal trace
    register dbg_ptr
    ; Packed 16-bit Map Cell coordinate (i_cur << 8) | j_cur written to (dbg_ptr) in debug trace mode
    register packed_ij
    ; Active Cell Skirt drop height (drop_ns in Step 9A, drop_ew in Step 9B, Half-Block steps) choosing merged vs 1h stamping
    register drop_val
    ; Pre-compiled cached_trap Scanline Trapezoid count queued in Steps 9A/9B (skirts), Step 1B (floor), and Step 3 (archetype)
    register trap_cnt
    ; Bank-$70 pointer into arch_traps_table (flat_traps in Step 1B, then active Shape Archetype cached_trap[] in Step 3)
    register trap_ptr
    ; World-space Texture Atlas U offset in Q8.8 (i_cur << 13 for NS/floors/archetypes, j_cur << 13 for EW skirts)
    register u_off
    ; Stride-shifted Texture Atlas V offset ((j_cur * 32) << gsu_runtime_stride_shift) for Step 1B floor and Step 3 archetype
    register v_off
    ; map_render_frame::skirt_tex_id Texture Table index passed to gsu_iso_stamp_merged_skirt in Steps 9A and 9B
    register tex_id
    ; Raw map_render_frame::archetype_id byte in Step 3 packing rotation ([7:6]) and Shape Archetype ID ([5:0])
    register arch_id
    ; Masked base Shape Archetype ID (archetype_id & $1F) for Step 1B floor checks and Step 3 arch_lut indexing
    register arch_a
    ; Byte offset (((arch_a << 2) | rot) << 1) (0..126, checked < 128) into arch_traps_table::arch_lut (+326)
    register lut_off
    ; 16-bit byte offset from arch_traps_ptr read from arch_lut locating the Shape Archetype's [trap_count, cached_trap...] block
    register entry_off
    ; map_render_frame::panel_flags compass bitmask tested against receding (Step 2) and camera-facing (Step 5) Edge Panel masks
    register panel_f
    ; Compass edge index (0=N, 1=E, 2=S, 3=W) passed to gsu_iso_stamp_edge_panel in Steps 2 and 5
    register edge_arg
    ; Bank-$70 pointer to active gsu_scene_descriptor (Scene Render Descriptor) loaded from gsu_iso_active_desc_ptr
    register desc_p
    ; Tactical Cell Highlight code (1=Move, 2=Attack, 3=Cursor) from desc->cell_highlights[cell_idx], live across batch flush
    register hl_code
    ; Active entity slot index (0..7) from cell_entity_lut[cell_idx] for Pass-0 pre-projection and Step 4 Sprite Mask stamping
    register ent_slot

    ; Ensure ROMBR is bank 4 for texture atlas and TEXTURE_TABLE
    ibt r0, #4
    romb

    ; Initialize streaming trapezoid batch buffer
    ibt r0, #0
    sm (gsu_trap_batch_count), r0
    iwt r0, #gsu_trap_batch_buf
    sm (gsu_trap_batch_ptr), r0

    iwt ptr, #gsu_iso_render_frame

    ; Store function arguments in frame
    from map_ptr
    stw (ptr)           ; frame.map_ptr (+0)
    inc ptr
    inc ptr
    from cam_ptr
    stw (ptr)           ; frame.cam_ptr (+2)
    inc ptr
    inc ptr
    from basis_ptr
    stw (ptr)           ; frame.basis_ptr (+4)
    inc ptr
    inc ptr
    from arch_traps_ptr
    stw (ptr)           ; frame.arch_traps_ptr (+6)
    inc ptr
    inc ptr
    from frame_half
    stw (ptr)           ; frame.frame_half (+8)
    inc ptr
    inc ptr
    from debug_order_ptr
    stw (ptr)           ; frame.debug_order_ptr (+10)
    inc ptr
    inc ptr
    iwt r0, #0
    stw (ptr)           ; frame.debug_count (+12) = 0

    ; 1. Read header fields: cols (+0), rows (+1), origin_x (+2), origin_z (+4)
    move ptr, map_ptr
    ldb (ptr)
    lob
    move cols_v, r0
    inc ptr
    ldb (ptr)
    lob
    move rows_v, r0
    inc ptr
    ldw (ptr)
    move orig_x, r0
    inc ptr
    inc ptr
    ldw (ptr)
    move orig_z, r0
    inc ptr
    inc ptr
    ldw (ptr)           ; r0 = reserved (+6)
    iwt tmp, #$BACE
    from r0
    cmp tmp
    beq :+
    nop
    iwt r0, #0
:
    iwt frame_ptr, #gsu_iso_is_prebaked
    stw (frame_ptr)

    ; Store cols, rows, origin_x, origin_z in frame
    iwt frame_ptr, #gsu_iso_render_frame + map_render_frame::cols
    from cols_v
    stw (frame_ptr)
    inc frame_ptr
    inc frame_ptr
    from rows_v
    stw (frame_ptr)
    inc frame_ptr
    inc frame_ptr
    from orig_x
    stw (frame_ptr)
    inc frame_ptr
    inc frame_ptr
    from orig_z
    stw (frame_ptr)

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    ; Sync Scene Render Descriptor per-frame hooks (#34 entity LUT + #35 highlights)
    lm desc_p, (gsu_iso_active_desc_ptr)
    moves desc_p, desc_p
    beq @desc_hooks_inactive
    nop
    ; Cache highlights_enabled (+12)
    from desc_p
    to ptr
    add #gsu_scene_descriptor::highlights_enabled
    ldw (ptr)
    sm (gsu_iso_hl_enabled), r0
    ; On Pass 0 (frame_half == 0), rebuild O(1) cell_entity_lut and clear entity_out[].visible
    iwt ptr, #gsu_iso_render_frame + map_render_frame::frame_half
    ldw (ptr)
    moves r0, r0
    bne @desc_hooks_ready
    nop
    call gsu_sprite_mask_build_lut desc_p, cols_v
    bra @desc_hooks_ready
    nop
@desc_hooks_inactive:
    ibt r0, #0
    sm (gsu_iso_hl_enabled), r0
    sm (gsu_entity_lut_active), r0
@desc_hooks_ready:
.endif

    ; 2. Determine Yaw Quadrant loop directions from cos_yaw (+4) and sin_yaw (+2)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cam_ptr
    to ptr
    ldw (ptr)
    inc ptr
    inc ptr
    to sin_yaw
    ldw (ptr)
    inc ptr
    inc ptr
    to cos_yaw
    ldw (ptr)

    ; Determine j loop parameters (North/South depth axis):
    ; If cos_yaw >= 0: j goes 0 .. rows-1 (start=0, step=1)
    ; If cos_yaw < 0:  j goes rows-1 .. 0 (start=rows-1, step=-1)
    with cos_yaw
    add #0
    blt @j_decreasing
    nop
    iwt start_v, #0     ; j_start = 0
    iwt step_v, #1      ; j_step = 1
    bra @j_done
    nop
@j_decreasing:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::rows
    ldw (ptr)
    dec r0
    move start_v, r0    ; j_start = rows - 1
    iwt step_v, #$FFFF  ; j_step = -1
@j_done:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::rows
    ldw (ptr)
    move cnt_v, r0      ; j_count = rows

    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_start
    from start_v
    stw (ptr)
    inc ptr
    inc ptr
    from step_v
    stw (ptr)
    inc ptr
    inc ptr
    from cnt_v
    stw (ptr)           ; j_count = rows

    ; Determine i loop parameters (East/West width axis):
    ; If sin_yaw >= 0: i goes 0 .. cols-1 (start=0, step=1)
    ; If sin_yaw < 0:  i goes cols-1 .. 0 (start=cols-1, step=-1)
    with sin_yaw
    add #0
    blt @i_decreasing
    nop
    iwt start_v, #0     ; i_start = 0
    iwt step_v, #1      ; i_step = 1
    bra @i_done
    nop
@i_decreasing:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)
    dec r0
    move start_v, r0    ; i_start = cols - 1
    iwt step_v, #$FFFF  ; i_step = -1
@i_done:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)
    move cnt_v, r0      ; i_count = cols

    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_start
    from start_v
    stw (ptr)
    inc ptr
    inc ptr
    from step_v
    stw (ptr)
    inc ptr
    inc ptr
    from cnt_v
    stw (ptr)           ; i_count = cols

    ; --------------------------------------------------------------------------
    ; 2B. Partition compass edges by camera yaw quadrant:
    ;     Step 2: Back Edge Panels (receding edges)
    ;     Step 5: Front Edge Panels (camera-facing edges)
    ; --------------------------------------------------------------------------
    ; Check cos_yaw
    with cos_yaw
    add #0
    blt @cos_quad_neg
    nop
    ; cos_yaw >= 0:
    ; Back NS: North (PANEL_N = $01, edge = 0)
    ; Front NS: South (PANEL_S = $04, edge = 2)
    iwt back_m, #PANEL_N
    iwt back_e, #0
    iwt front_m, #PANEL_S
    iwt front_e, #2
    bra @cos_quad_done
    nop
@cos_quad_neg:
    ; cos_yaw < 0:
    ; Back NS: South (PANEL_S = $04, edge = 2)
    ; Front NS: North (PANEL_N = $01, edge = 0)
    iwt back_m, #PANEL_S
    iwt back_e, #2
    iwt front_m, #PANEL_N
    iwt front_e, #0
@cos_quad_done:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ns_mask
    from back_m
    stw (ptr)
    inc ptr
    inc ptr
    from back_e
    stw (ptr)           ; back_ns_edge
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ns_mask
    from front_m
    stw (ptr)
    inc ptr
    inc ptr
    from front_e
    stw (ptr)           ; front_ns_edge

    ; Check sin_yaw
    with sin_yaw
    add #0
    blt @sin_quad_neg
    nop
    ; sin_yaw >= 0:
    ; Back EW: West (PANEL_W = $08, edge = 3)
    ; Front EW: East (PANEL_E = $02, edge = 1)
    iwt back_m, #PANEL_W
    iwt back_e, #3
    iwt front_m, #PANEL_E
    iwt front_e, #1
    bra @sin_quad_done
    nop
@sin_quad_neg:
    ; sin_yaw < 0:
    ; Back EW: East (PANEL_E = $02, edge = 1)
    ; Front EW: West (PANEL_W = $08, edge = 3)
    iwt back_m, #PANEL_E
    iwt back_e, #1
    iwt front_m, #PANEL_W
    iwt front_e, #3
@sin_quad_done:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ew_mask
    from back_m
    stw (ptr)
    inc ptr
    inc ptr
    from back_e
    stw (ptr)           ; back_ew_edge
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ew_mask
    from front_m
    stw (ptr)
    inc ptr
    inc ptr
    from front_e
    stw (ptr)           ; front_ew_edge

    ; --------------------------------------------------------------------------
    ; 2C. Compute Q11.5 basis vectors and screen origins:
    ;     Sx.x_q5 = cos_yaw >> 4,  Sx.y_q5 = sin_yaw >> 5
    ;     Sz.x_q5 = -(sin_yaw >> 4), Sz.y_q5 = cos_yaw >> 5
    ;     origin_x_q5 = origin_x << 5, origin_z_q5 = origin_z << 5
    ; --------------------------------------------------------------------------
    ; Sx.x_q5 = cos_yaw >> 4
    move q5_val, cos_yaw
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sx_x_q5
    from q5_val
    stw (ptr)

    ; Sx.y_q5 = sin_yaw >> 5
    move q5_val, sin_yaw
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    inc ptr
    inc ptr
    from q5_val
    stw (ptr)

    ; Sz.x_q5 = - (sin_yaw >> 4)
    move q5_val, sin_yaw
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    not
    inc q5_val
    inc ptr
    inc ptr
    from q5_val
    stw (ptr)

    ; Sz.y_q5 = cos_yaw >> 5
    move q5_val, cos_yaw
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    with q5_val
    asr
    inc ptr
    inc ptr
    from q5_val
    stw (ptr)

    ; origin_x_q5 = origin_x << 5
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_x
    ldw (ptr)
    move q5_val, r0
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_x_q5
    from q5_val
    stw (ptr)

    ; origin_z_q5 = origin_z << 5
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_z
    ldw (ptr)
    move q5_val, r0
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    with q5_val
    add q5_val
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_z_q5
    from q5_val
    stw (ptr)

    ; Check if map is 8x8:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)
    with r0
    sub #8
    bne @setup_generic_loops
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::rows
    ldw (ptr)
    with r0
    sub #8
    bne @setup_generic_loops
    nop

    ; --- 8x8 Grid Fast Path: Setup 64-byte diagonal quadrant table ---
    iwt ptr, #gsu_iso_render_frame + map_render_frame::is_8x8
    iwt r0, #1
    from r0
    stw (ptr)

    ; Determine quad_idx = (cos_neg << 1) | sin_neg
    iwt quad_idx, #0
    with cos_yaw
    add #0
    bge :+
    nop
    iwt quad_idx, #2    ; bit 1 = 1
:
    with sin_yaw
    add #0
    bge :+
    nop
    inc quad_idx        ; bit 0 = 1
:
    ; Table ROM address = gsu_iso_quadrant_tables + (quad_idx << 6)
    move r0, quad_idx
    with r0
    add r0              ; << 1
    with r0
    add r0              ; << 2
    with r0
    add r0              ; << 3
    with r0
    add r0              ; << 4
    with r0
    add r0              ; << 5
    with r0
    add r0              ; << 6
    iwt r14, #gsu_iso_quadrant_tables
    with r14
    add r0              ; r14 = table source in ROM (bank 4)

    iwt ptr, #gsu_iso_render_frame + map_render_frame::quad_table
    iwt r12, #64
    cache
    move r13, r15
    getb
    inc r14
    from r0
    stb (ptr)
    nop
    loop
    inc ptr
    nop

    ; Reset cell_idx = 0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cell_idx
    iwt r0, #0
    from r0
    stw (ptr)
    iwt r15, #@loop_8x8_top
    nop

@setup_generic_loops:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::is_8x8
    iwt r0, #0
    from r0
    stw (ptr)
    iwt r15, #@generic_loops_start
    nop

@loop_8x8_top:
    ; Read cell_idx (0..63)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cell_idx
    ldw (ptr)
    move cell_idx, r0

    ; Read packed_index from quad_table + cell_idx
    iwt ptr, #gsu_iso_render_frame + map_render_frame::quad_table
    with ptr
    add cell_idx
    ldb (ptr)
    lob
    move packed_idx, r0 ; packed_index = (j << 3) | i

    ; i_cur = packed_index & 7
    move i_cur, packed_idx
    with i_cur
    and #7

    ; j_cur = packed_index >> 3
    move j_cur, packed_idx
    with j_cur
    asr
    with j_cur
    asr
    with j_cur
    asr

    ; Save i_cur and j_cur in frame
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    from i_cur
    stw (ptr)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    from j_cur
    stw (ptr)

    ; cell_offset = packed_index << 3
    move tmp, packed_idx
    with tmp
    add tmp
    with tmp
    add tmp
    with tmp
    add tmp             ; tmp = packed_index << 3

    ; cell_ptr = map_ptr + 8 + tmp
    iwt ptr, #gsu_iso_render_frame + map_render_frame::map_ptr
    ldw (ptr)
    with r0
    add #8
    with r0
    add tmp
    move cell_ptr, r0
    iwt r15, #@read_cell_fields
    nop

    ; --------------------------------------------------------------------------
    ; 3. Outer J Loop (Rows)
    ; --------------------------------------------------------------------------
@generic_loops_start:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_start
    ldw (ptr)
    move j_cur, r0      ; j_cur = j_start
    inc ptr
    inc ptr
    inc ptr
    inc ptr
    ldw (ptr)
    move j_rem, r0      ; j_rem = j_count

@j_loop_top:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    from j_cur
    stw (ptr)
    inc ptr
    inc ptr
    from j_rem
    stw (ptr)           ; save j_rem

    ; Load i_start into i_cur and i_count into i_rem for row initialization:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_start
    ldw (ptr)
    move i_cur, r0      ; i_cur = i_start
    inc ptr
    inc ptr
    inc ptr
    inc ptr
    ldw (ptr)
    move i_rem, r0      ; i_rem = i_count

    ; Initialize cur_cell_ptr = map_ptr + 8 + ((j * cols + i_start) << 3)
    move mul_b, j_cur   ; mul_b (r6) = j_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)           ; r0 = cols
    to tmp
    lmult               ; mul_lo (r4) = j * cols
    from mul_lo
    to tmp
    add i_cur           ; tmp = j * cols + i_start
    with tmp
    add tmp
    with tmp
    add tmp
    with tmp
    add tmp             ; tmp = (j * cols + i_start) << 3
    iwt ptr, #gsu_iso_render_frame + map_render_frame::map_ptr
    ldw (ptr)
    add #8
    add tmp             ; r0 = map_ptr + 8 + ((j * cols + i_start) << 3)
    iwt ptr, #gsu_iso_row_cell_offset
    stw (ptr)

    ; Initialize cur_anchor_x_q5 = origin_x_q5 + j * sz_x_q5 + i_start * sx_x_q5
    move mul_b, j_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sz_x_q5
    ldw (ptr)
    to tmp
    lmult
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_x_q5
    ldw (ptr)
    to acc
    add mul_lo          ; acc = origin_x_q5 + j * sz_x_q5
    move mul_b, i_cur   ; mul_b = i_start
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sx_x_q5
    ldw (ptr)
    to tmp
    lmult
    from acc
    add mul_lo          ; r0 = origin_x_q5 + j * sz_x_q5 + i_start * sx_x_q5
    iwt ptr, #gsu_iso_row_anchor_x_q5
    stw (ptr)

    ; Initialize cur_anchor_z_q5 = origin_z_q5 + j * sz_y_q5 + i_start * sx_y_q5
    move mul_b, j_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sz_y_q5
    ldw (ptr)
    to tmp
    lmult
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_z_q5
    ldw (ptr)
    to acc
    add mul_lo          ; acc = origin_z_q5 + j * sz_y_q5
    move mul_b, i_cur   ; mul_b = i_start
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sx_y_q5
    ldw (ptr)
    to tmp
    lmult
    from acc
    add mul_lo          ; r0 = origin_z_q5 + j * sz_y_q5 + i_start * sx_y_q5
    iwt ptr, #gsu_iso_row_anchor_z_q5
    stw (ptr)

    ; --------------------------------------------------------------------------
    ; 4. Inner I Loop (Cols)
    ; --------------------------------------------------------------------------
@i_loop_top:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    from i_cur
    stw (ptr)
    inc ptr
    inc ptr
    from i_rem
    stw (ptr)           ; save i_rem

    ; --------------------------------------------------------------------------
    ; 5. Read Map Cell Record from stepped gsu_iso_row_cell_offset
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_row_cell_offset
    to cell_ptr
    ldw (ptr)

@read_cell_fields:

    ; Read cell fields:
    ; base_height (+0)
    ldb (cell_ptr)
    lob
    iwt frame_ptr, #gsu_iso_render_frame + map_render_frame::base_height
    stw (frame_ptr)

    ; archetype_id (+1)
    inc cell_ptr
    ldb (cell_ptr)
    lob
    inc frame_ptr
    inc frame_ptr
    stw (frame_ptr)

    ; top_tex_id (+2)
    inc cell_ptr
    ldb (cell_ptr)
    lob
    inc frame_ptr
    inc frame_ptr
    stw (frame_ptr)

    ; skirt_tex_id (+3)
    inc cell_ptr
    ldb (cell_ptr)
    lob
    inc frame_ptr
    inc frame_ptr
    stw (frame_ptr)

    ; panel_tex_id (+4)
    inc cell_ptr
    ldb (cell_ptr)
    lob
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_tex_id
    stw (ptr)

    ; panel_flags (+5)
    inc cell_ptr
    ldb (cell_ptr)
    lob
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    stw (ptr)

    ; --------------------------------------------------------------------------
    ; Derive camera-facing skirt drops from neighbor floor heights.
    ;   Skirt templates (ARCH_SKIRT_NS / ARCH_SKIRT_EW) are compiled for the
    ;   camera-facing face only (S or N, E or W, chosen by yaw quadrant), so the
    ;   drop must be measured against the neighbor on that same face:
    ;     drop = max(0, base_height - neighbor.surface_height)
    ;   If pre-baked drops are present ($BACE), read them directly from cell_ptr + 6
    ;   and cell_ptr + 7 (cell_ptr is currently cell_ptr + 5).
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_is_prebaked
    ldw (ptr)
    from r0
    sub #0
    beq @fallback_calc_skirt_drops
    nop

    ; Fast path: read prebaked drop_ns from cell_ptr + 6
    inc cell_ptr
    ldb (cell_ptr)
    lob
    move drop_ns_b, r0  ; drop_s | (drop_n << 4)

    ; Read prebaked drop_ew from cell_ptr + 7
    inc cell_ptr
    ldb (cell_ptr)
    lob
    move drop_ew_b, r0  ; drop_e | (drop_w << 4)

    ; Determine camera-facing NS drop:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ns_edge
    ldw (ptr)           ; 2 = South, 0 = North
    from r0
    sub #0
    beq @read_drop_north
    nop
    ; South: byte6 & $0F
    from drop_ns_b
    and #$0F
    bra @store_drop_ns
    nop
@read_drop_north:
    from drop_ns_b
    to r0
    lsr
    with r0
    lsr
    with r0
    lsr
    with r0
    lsr
    and #$0F
@store_drop_ns:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ns
    stw (ptr)

    ; Determine camera-facing EW drop:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ew_edge
    ldw (ptr)           ; 1 = East, 3 = West
    sub #1
    bne @read_drop_west
    nop
    ; East: byte7 & $0F
    from drop_ew_b
    and #$0F
    bra @store_drop_ew
    nop
@read_drop_west:
    from drop_ew_b
    to r0
    lsr
    with r0
    lsr
    with r0
    lsr
    with r0
    lsr
    and #$0F
@store_drop_ew:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ew
    stw (ptr)
    iwt r15, #@skirt_drops_done
    nop

@fallback_calc_skirt_drops:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::base_height
    to solid_h
    ldw (ptr)           ; solid_h = h

    ; If current cell is a liquid archetype, liquid has no side walls / skirts (force h=0):
    iwt ptr, #gsu_iso_render_frame + map_render_frame::archetype_id
    ldw (ptr)
    iwt tmp, #$001F
    with r0
    and tmp
    iwt tmp, #PRIM_LIQUID_SHALLOW
    from r0
    cmp tmp
    beq @cell_is_liquid
    nop
    iwt tmp, #PRIM_LIQUID_DEEP
    from r0
    cmp tmp
    bne :+
    nop
@cell_is_liquid:
    iwt solid_h, #0     ; liquid cells have 0 solid height for skirts
:

    ; --- NS neighbor: j_nb = j + 1 (front = South) or j - 1 (front = North) ---
    move nb_coord, j_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ns_edge
    ldw (ptr)           ; 2 = South, 0 = North
    add #0
    bne :+
    nop
    dec nb_coord
    dec nb_coord
:
    inc nb_coord        ; nb_coord = j_nb
    iwt nb_h, #0        ; neighbor height (0 when out of bounds)
    from nb_coord
    add #0
    bmi @ns_nb_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::rows
    ldw (ptr)
    from nb_coord
    sub r0              ; j_nb - rows
    bge @ns_nb_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)           ; r0 = cols
    mult nb_coord       ; r0 = cols * j_nb
    add i_cur           ; + i_cur
    add r0
    add r0
    add r0              ; * 8 (sizeof map_cell)
    move nb_h, r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::map_ptr
    ldw (ptr)
    add #8              ; skip map_header
    add nb_h
    move ptr, r0
    ldb (ptr)           ; neighbor base_height
    lob
    move nb_h, r0
    inc ptr
    ldb (ptr)           ; neighbor archetype_id
    lob
    iwt tmp, #$001F
    with r0
    and tmp
    iwt tmp, #PRIM_LIQUID_SHALLOW
    from r0
    cmp tmp
    bne :+
    nop
    inc nb_h            ; shallow liquid surface is base_height + 1
    bra @ns_nb_done
    nop
:
    iwt tmp, #PRIM_LIQUID_DEEP
    from r0
    cmp tmp
    bne :+
    nop
    inc nb_h
    inc nb_h            ; deep liquid surface is base_height + 2
:
@ns_nb_done:
    from solid_h
    sub nb_h            ; h - h_nb
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ns
    stw (ptr)

    ; --- EW neighbor: i_nb = i + 1 (front = East) or i - 1 (front = West) ---
    move nb_coord, i_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ew_edge
    ldw (ptr)           ; 1 = East, 3 = West
    sub #1
    beq :+
    nop
    dec nb_coord
    dec nb_coord
:
    inc nb_coord        ; nb_coord = i_nb
    iwt nb_h, #0
    from nb_coord
    add #0
    bmi @ew_nb_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)
    from nb_coord
    sub r0              ; i_nb - cols
    bge @ew_nb_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)           ; r0 = cols
    mult j_cur          ; r0 = cols * j_cur
    add nb_coord        ; + i_nb
    add r0
    add r0
    add r0              ; * 8
    move nb_h, r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::map_ptr
    ldw (ptr)
    add #8
    add nb_h
    move ptr, r0
    ldb (ptr)
    lob
    move nb_h, r0
    inc ptr
    ldb (ptr)           ; neighbor archetype_id
    lob
    iwt tmp, #$001F
    with r0
    and tmp
    iwt tmp, #PRIM_LIQUID_SHALLOW
    from r0
    cmp tmp
    bne :+
    nop
    inc nb_h            ; shallow liquid surface is base_height + 1
    bra @ew_nb_done
    nop
:
    iwt tmp, #PRIM_LIQUID_DEEP
    from r0
    cmp tmp
    bne :+
    nop
    inc nb_h
    inc nb_h            ; deep liquid surface is base_height + 2
:
@ew_nb_done:
    from solid_h
    sub nb_h
    bpl :+
    nop
    iwt r0, #0
:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ew
    stw (ptr)

@skirt_drops_done:

    ; --------------------------------------------------------------------------
    ; 6. Calculate 2D Screen Anchor(i, j, base_height) using Q11.5 fixed point:
    ;    Anchor.x = (origin_x_q5 + i * sx_x_q5 + j * sz_x_q5 + 16) >> 5
    ;    Anchor.y = (origin_z_q5 + i * sx_y_q5 + j * sz_y_q5 + base_height * (-448) + 16) >> 5
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::is_8x8
    ldw (ptr)
    from r0
    sub #0
    bne @calc_anchor_8x8
    nop

    ; Generic loop anchor: gsu_row_anchor_x/z_q5 is already stepped across i!
    iwt ptr, #gsu_iso_row_anchor_x_q5
    to ax
    ldw (ptr)           ; ax = cur_anchor_x_q5
    inc ptr
    inc ptr
    to ay
    ldw (ptr)           ; ay = cur_anchor_z_q5
    bra @add_height_to_anchor
    nop

@calc_anchor_8x8:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::origin_x_q5
    to ax
    ldw (ptr)           ; ax = anchor_x_q5
    inc ptr
    inc ptr
    to ay
    ldw (ptr)           ; ay = anchor_y_q5

    ; + i * sx:
    move mul_b, i_cur   ; mul_b (r6) = i_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::sx_x_q5
    ldw (ptr)           ; sx_x_q5
    to tmp
    lmult
    with ax
    add mul_lo

    inc ptr
    inc ptr
    ldw (ptr)           ; sx_y_q5
    to tmp
    lmult
    with ay
    add mul_lo

    ; + j * sz:
    move mul_b, j_cur   ; mul_b (r6) = j_cur
    inc ptr
    inc ptr
    ldw (ptr)           ; sz_x_q5
    to tmp
    lmult
    with ax
    add mul_lo

    inc ptr
    inc ptr
    ldw (ptr)           ; sz_y_q5
    to tmp
    lmult
    with ay
    add mul_lo

@add_height_to_anchor:
    ; + base_height * (-448) = (h << 6) - (h << 9) without lmult
    iwt ptr, #gsu_iso_render_frame + map_render_frame::base_height
    ldw (ptr)           ; r0 = base_height
    from r0
    sub #0
    beq @height_offset_done
    nop
    move h_sh6, r0
    with h_sh6
    add h_sh6
    with h_sh6
    add h_sh6
    with h_sh6
    add h_sh6
    with h_sh6
    add h_sh6
    with h_sh6
    add h_sh6
    with h_sh6
    add h_sh6           ; h_sh6 = h << 6
    move h_sh9, h_sh6
    with h_sh9
    add h_sh9
    with h_sh9
    add h_sh9
    with h_sh9
    add h_sh9           ; h_sh9 = h << 9
    from h_sh6
    sub h_sh9           ; r0 = (h << 6) - (h << 9) = -448 * h
    with ay
    add r0
@height_offset_done:

    ; Round to integer screen pixels (+16, asr 5):
    iwt r0, #16
    with ax
    add r0
    with ax
    asr
    with ax
    asr
    with ax
    asr
    with ax
    asr
    with ax
    asr

    with ay
    add r0
    with ay
    asr
    with ay
    asr
    with ay
    asr
    with ay
    asr
    with ay
    asr

    ; Save anchor_x and anchor_y in frame
    iwt ptr, #gsu_iso_render_frame + map_render_frame::anchor_x
    from ax
    stw (ptr)
    inc ptr
    inc ptr
    from ay
    stw (ptr)

    ; --------------------------------------------------------------------------
    ; 7. Per-Cell Bounding-Box Culling:
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    iwt tmp, #318
    with r0
    add tmp
    move ptr, r0        ; ptr = arch_traps_ptr + bbox_xmin

    ; cell_xmin = anchor_x + bbox_xmin (+318)
    ldw (ptr)           ; r0 = bbox_xmin
    with r0
    add ax              ; r0 = bbox_xmin + anchor_x
    move xmin, r0

    ; cell_xmax = anchor_x + bbox_xmax (+320)
    inc ptr
    inc ptr
    ldw (ptr)           ; r0 = bbox_xmax
    with r0
    add ax              ; r0 = bbox_xmax + anchor_x
    move xmax, r0

    ; cell_ymin = anchor_y + bbox_ymin (+322)
    inc ptr
    inc ptr
    ldw (ptr)           ; r0 = bbox_ymin
    with r0
    add ay              ; r0 = bbox_ymin + anchor_y
    move ymin, r0

    ; max_drop = max(drop_ns, drop_ew)
    iwt frame_ptr, #gsu_iso_render_frame + map_render_frame::drop_ns
    to max_drop
    ldw (frame_ptr)
    inc frame_ptr
    inc frame_ptr
    to drop_ew_v
    ldw (frame_ptr)
    from drop_ew_v
    sub max_drop
    blt @skip_max_drop
    nop
    move max_drop, drop_ew_v
@skip_max_drop:
    ; drop_px = max_drop * 14 = (max_drop << 4) - (max_drop << 1)
    with max_drop
    add max_drop        ; max_drop * 2
    move tmp, max_drop
    with max_drop
    add max_drop        ; * 4
    with max_drop
    add max_drop        ; * 8
    with max_drop
    add max_drop        ; * 16
    with max_drop
    sub tmp             ; * 14

    ; cell_ymax = anchor_y + bbox_ymax (+324) + drop_px
    inc ptr
    inc ptr
    ldw (ptr)           ; r0 = bbox_ymax
    with r0
    add ay
    with r0
    add max_drop
    move ymax, r0

    ; --- Vertical Screen Culling [0, 160) ---
    ; If ymax < 0: cull
    with ymax
    add #0
    blt :+
    nop
    bra @vert_y_ok
    nop
:
    iwt r15, #@cull_cell
    nop

@vert_y_ok:
    ; If ymin >= GSU_ISO_SCREEN_H: cull
    iwt tmp, #GSU_ISO_SCREEN_H
    from ymin
    sub tmp
    blt :+
    nop
    iwt r15, #@cull_cell
    nop
:
    ; --- Horizontal Frame Half Culling ---
    iwt ptr, #gsu_iso_render_frame + map_render_frame::frame_half
    ldw (ptr)
    with r0
    add #0
    bpl :+
    nop
    iwt r15, #@cell_visible
    nop
:
    bne @check_half_1
    nop

    ; Pass 0 (Half 0): screen X in [0, 128)
    ; If xmax < 0: cull
    with xmax
    add #0
    blt :+
    nop
    bra @pass0_xmax_ok
    nop
:
    iwt r15, #@cull_cell
    nop

@pass0_xmax_ok:
    ; If xmin >= 128: cull
    iwt tmp, #128
    from xmin
    sub tmp
    blt :+
    nop
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    ; Pass-1-only cell [128..VIEWPORT_W-1]: project entity_out[] during Pass 0
    ; so 65816 can stage Tier-1 OAM before Pass 1 completes.
    iwt tmp, #GSU_ISO_VIEWPORT_W
    from xmin
    cmp tmp
    bge @pass0_cull
    nop
    _gsu_iso_lookup_cell_entity @pass0_cull
    move ent_slot, r0
    lm desc_p, (gsu_iso_active_desc_ptr)
    call gsu_sprite_mask_project_cell desc_p, ent_slot
@pass0_cull:
.endif
    iwt r15, #@cull_cell
    nop
:
    iwt r15, #@cell_visible
    nop

@check_half_1:
    ; Pass 1 (Half 1): screen X in [128, GSU_ISO_VIEWPORT_W)
    ; If xmax < 128: cull
    iwt tmp, #128
    from xmax
    sub tmp
    bge :+
    nop
    iwt r15, #@cull_cell
    nop
:
    ; If xmin >= GSU_ISO_VIEWPORT_W: cull
    iwt tmp, #GSU_ISO_VIEWPORT_W
    from xmin
    sub tmp
    blt :+
    nop
    iwt r15, #@cull_cell
    nop
:

@cell_visible:
    ; --------------------------------------------------------------------------
    ; 8. Optional Trace Recording for Traversal & Culling Verification
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::debug_order_ptr
    ldw (ptr)
    with r0
    add #0
    beq @do_stamping
    nop
    move dbg_ptr, r0

    ; Write (i_cur << 8) | j_cur to debug_order_ptr
    from i_cur
    to packed_ij
    swap
    iwt tmp, #$00FF
    from j_cur
    to acc
    and tmp
    with packed_ij
    or acc
    from packed_ij
    stw (dbg_ptr)
    inc dbg_ptr
    inc dbg_ptr
    iwt ptr, #gsu_iso_render_frame + map_render_frame::debug_order_ptr
    from dbg_ptr
    stw (ptr)           ; update debug_order_ptr in frame

    ; Increment debug_count (+12)
    inc ptr
    inc ptr
    ldw (ptr)
    inc r0
    stw (ptr)

    ; When debug_order_ptr is non-zero, skip trapezoid stamping for pure traversal tests
    iwt r15, #@cull_cell
    nop

@do_stamping:
    ; --------------------------------------------------------------------------
    ; 9. Intra-Cell Stamping:
    ;    Step 1: Exposed Cell Skirts (drop_ns and drop_ew)
    ;    Step 3: Shape Archetype (PRIM_FLAT)
    ; --------------------------------------------------------------------------

    ; --- 9A: Stamp ARCH_SKIRT_NS (drop_ns steps) ---
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ns
    ldw (ptr)
    with r0
    add #0
    bne @skirt_ns_drop_nonzero
    nop
    iwt r15, #@skirt_ns_done
    nop
@skirt_ns_drop_nonzero:
    move drop_val, r0   ; drop_ns (camera-facing NS face, derived above)

@skirt_ns_drop_ok:

    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    iwt tmp, #106
    with r0
    add tmp             ; skirt_ns_count
    move ptr, r0
    ldw (ptr)
    with r0
    add #0
    bne @skirt_ns_count_ok
    nop
    iwt r15, #@skirt_ns_done
    nop
@skirt_ns_count_ok:
    move trap_cnt, r0   ; skirt_ns_count

    ; U offset for NS skirt = (i_cur * 32) << 8 = i_cur << 13:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    ldw (ptr)
    swap                ; r0 = i_cur << 8
    with r0
    add r0              ; << 9
    with r0
    add r0              ; << 10
    with r0
    add r0              ; << 11
    with r0
    add r0              ; << 12
    with r0
    add r0              ; << 13
    move u_off, r0      ; u_offset in Q8.8

    ; Skirt texture ID
    iwt ptr, #gsu_iso_render_frame + map_render_frame::skirt_tex_id
    to tex_id
    ldw (ptr)

    ; Fast path: merged vertical skirt for drop_ns >= 2 (<= 3 traps total!)
    from drop_val
    sub #2
    blt @ns_1h_fallback
    nop
    ; Hand off to gsu_iso_stamp_merged_skirt raw ABI (r1, r2, r3, r5)
    move r5, u_off
    move r2, drop_val
    move r3, tex_id
    iwt r1, #gsu_merged_skirt_ns
    call gsu_iso_stamp_merged_skirt
    iwt r15, #@skirt_ns_done
    nop
@ns_1h_fallback:
    ; Hand off to raw loop/queue-trap ABI (r8=drop, r9=trap_cnt, r5=u_off; preserved by gsu_iso_queue_trap)
    move r8, drop_val
    move r9, trap_cnt
    move r5, u_off

    ; Loop over vertical steps s = 0 .. drop_ns - 1
    iwt r12, #0         ; r12 = s = 0
@ns_step_loop:
    ; step_y = anchor_y + s * 14
    iwt r7, #gsu_iso_render_frame + map_render_frame::anchor_y
    ldw (r7)
    move r4, r0         ; r4 = anchor_y
    from r12
    to r14
    add r12             ; s * 2
    move r7, r14
    with r14
    add r14
    with r14
    add r14
    with r14
    add r14             ; s * 16
    with r14
    sub r7              ; s * 14
    with r4
    add r14             ; r4 = anchor_y + s * 14

    ; v_offset = (s * 16) << gsu_runtime_stride_shift:
    move r0, r12
    _gsu_iso_v_offset_16 r6, r2

    ; Stamp each cached_trap in skirt_ns_traps:
    lm r1, (gsu_iso_render_frame + map_render_frame::arch_traps_ptr)
    iwt r2, #108
    with r1
    add r2              ; r1 = skirt_ns_traps
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r7, (gsu_iso_render_frame + map_render_frame::skirt_tex_id)
    ibt r2, #0
    move r14, r9        ; r14 = trap counter
@ns_trap_loop:
    call gsu_iso_queue_trap
    iwt r0, #.sizeof(cached_trap)
    with r1
    add r0
    dec r14
    bne @ns_trap_loop
    nop

    inc r12
    from r12
    sub r8
    bge @skirt_ns_done
    nop
    iwt r15, #@ns_step_loop
    nop

@skirt_ns_done:

    ; --- 9B: Stamp ARCH_SKIRT_EW (drop_ew steps) ---
    iwt ptr, #gsu_iso_render_frame + map_render_frame::drop_ew
    ldw (ptr)
    with r0
    add #0
    bne @skirt_ew_drop_nonzero
    nop
    iwt r15, #@skirt_ew_done
    nop
@skirt_ew_drop_nonzero:
    move drop_val, r0   ; drop_ew (camera-facing EW face, derived above)

@skirt_ew_drop_ok:

    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    iwt tmp, #212
    with r0
    add tmp             ; skirt_ew_count
    move ptr, r0
    ldw (ptr)
    with r0
    add #0
    bne @skirt_ew_count_ok
    nop
    iwt r15, #@skirt_ew_done
    nop
@skirt_ew_count_ok:
    move trap_cnt, r0   ; skirt_ew_count

    ; U offset for EW skirt = (j_cur * 32) << 8 = j_cur << 13:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    ldw (ptr)
    swap                ; r0 = j_cur << 8
    with r0
    add r0              ; << 9
    with r0
    add r0              ; << 10
    with r0
    add r0              ; << 11
    with r0
    add r0              ; << 12
    with r0
    add r0              ; << 13
    move u_off, r0      ; u_offset in Q8.8

    ; Skirt texture ID
    iwt ptr, #gsu_iso_render_frame + map_render_frame::skirt_tex_id
    to tex_id
    ldw (ptr)

    ; Fast path: merged vertical skirt for drop_ew >= 2 (<= 3 traps total!)
    from drop_val
    sub #2
    blt @ew_1h_fallback
    nop
    ; Hand off to gsu_iso_stamp_merged_skirt raw ABI (r1, r2, r3, r5)
    move r5, u_off
    move r2, drop_val
    move r3, tex_id
    iwt r1, #gsu_merged_skirt_ew
    call gsu_iso_stamp_merged_skirt
    iwt r15, #@skirt_ew_done
    nop
@ew_1h_fallback:
    ; Hand off to raw loop/queue-trap ABI (r8=drop, r9=trap_cnt, r5=u_off; preserved by gsu_iso_queue_trap)
    move r8, drop_val
    move r9, trap_cnt
    move r5, u_off

    ; Loop over vertical steps s = 0 .. drop_ew - 1
    iwt r12, #0         ; r12 = s = 0
@ew_step_loop:
    ; step_y = anchor_y + s * 14
    iwt r7, #gsu_iso_render_frame + map_render_frame::anchor_y
    ldw (r7)
    move r4, r0         ; r4 = anchor_y
    from r12
    to r14
    add r12             ; s * 2
    move r7, r14
    with r14
    add r14
    with r14
    add r14
    with r14
    add r14             ; s * 16
    with r14
    sub r7              ; s * 14
    with r4
    add r14             ; r4 = anchor_y + s * 14

    ; v_offset = (s * 16) << gsu_runtime_stride_shift:
    move r0, r12
    _gsu_iso_v_offset_16 r6, r2

    ; Stamp each cached_trap in skirt_ew_traps:
    lm r1, (gsu_iso_render_frame + map_render_frame::arch_traps_ptr)
    iwt r2, #214
    with r1
    add r2              ; r1 = skirt_ew_traps
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r7, (gsu_iso_render_frame + map_render_frame::skirt_tex_id)
    ibt r2, #0
    move r14, r9
@ew_trap_loop:
    call gsu_iso_queue_trap
    iwt r0, #.sizeof(cached_trap)
    with r1
    add r0
    dec r14
    bne @ew_trap_loop
    nop

    inc r12
    from r12
    sub r8
    bge @skirt_ew_done
    nop
    iwt r15, #@ew_step_loop
    nop

@skirt_ew_done:

    ; --------------------------------------------------------------------------
    ; Step 1B: Flat Cell Floor (PRIM_FLAT, PRIM_PILLAR, PRIM_FOLIAGE_CROSS)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::archetype_id
    ldw (ptr)
    iwt tmp, #$001F
    with r0
    and tmp             ; r0 = base archetype A
    beq @stamp_step_1b_floor
    nop
    move arch_a, r0     ; preserve base archetype A for non-destructive comparisons
    iwt tmp, #PRIM_PILLAR
    from arch_a
    sub tmp
    beq @stamp_step_1b_floor
    nop
    iwt tmp, #PRIM_FOLIAGE_CROSS
    from arch_a
    sub tmp
    beq @stamp_step_1b_floor
    nop
    iwt r15, #@step_1b_done
    nop

@stamp_step_1b_floor:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    move trap_ptr, r0   ; trap_ptr = arch_traps_ptr
    ldw (trap_ptr)
    move trap_cnt, r0   ; trap_cnt = flat_count
    with trap_cnt
    add #0
    bne @flat_count_ok
    nop
    iwt r15, #@step_1b_done
    nop
@flat_count_ok:

    ; Pointer to first cached_trap in flat_traps:
    inc trap_ptr
    inc trap_ptr        ; trap_ptr = arch_traps_ptr + flat_traps (+2)

    ; u_offset = (i_cur * 32) << 8 = i_cur << 13:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    ldw (ptr)
    swap                ; r0 = i_cur << 8
    with r0
    add r0              ; << 9
    with r0
    add r0              ; << 10
    with r0
    add r0              ; << 11
    with r0
    add r0              ; << 12
    with r0
    add r0              ; << 13
    move u_off, r0      ; u_offset in Q8.8

    ; v_offset = (j_cur * 32) << gsu_runtime_stride_shift:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    ldw (ptr)
    _gsu_iso_v_offset_32 v_off, ptr

    ; Hand off to raw gsu_iso_queue_trap ABI (r1..r7, r14)
    move r1, trap_ptr
    move r5, u_off
    move r6, v_off
    move r14, trap_cnt
    lm r7, (gsu_iso_render_frame + map_render_frame::top_tex_id)
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r4, (gsu_iso_render_frame + map_render_frame::anchor_y)
    ibt r2, #0
@flat_trap_loop:
    call gsu_iso_queue_trap
    iwt r0, #.sizeof(cached_trap)
    with r1
    add r0
    dec r14
    bne @flat_trap_loop
    nop

@step_1b_done:

    ; --------------------------------------------------------------------------
    ; Step 2: Back Edge Panels (receding edges in current yaw quadrant)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    ldw (ptr)
    move panel_f, r0
    iwt tmp, #$000F
    with r0
    and tmp
    beq @step_2_done
    nop

    ; Check Back NS edge:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ns_mask
    ldw (ptr)
    with r0
    and panel_f
    beq @check_back_ew
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ns_edge
    ldw (ptr)
    move edge_arg, r0
    call gsu_iso_stamp_edge_panel edge_arg

@check_back_ew:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    ldw (ptr)
    move panel_f, r0    ; reload panel_flags (not kept live across call)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ew_mask
    ldw (ptr)
    with r0
    and panel_f
    beq @step_2_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::back_ew_edge
    ldw (ptr)
    move edge_arg, r0
    call gsu_iso_stamp_edge_panel edge_arg

@step_2_done:

    ; --- Step 3: Stamp Archetype (Top Cap & Faces) ---
    iwt ptr, #gsu_iso_render_frame + map_render_frame::archetype_id
    ldw (ptr)
    move arch_id, r0

    ; base archetype A = arch_id & $1F
    move arch_a, arch_id
    iwt tmp, #$001F
    with arch_a
    and tmp

    ; If PRIM_FLAT (A == 0), skip Step 3 (already stamped in Step 1B before Step 2)
    with arch_a
    add #0
    bne @step_3_not_flat
    nop
    iwt r15, #@step_3b_cell_highlight
    nop
@step_3_not_flat:

    move lut_off, arch_a
    with lut_off
    add lut_off
    with lut_off
    add lut_off         ; lut_off = A << 2

    ; rot R = (arch_id >> 6) & 3
    move r0, arch_id
    with r0
    add r0
    with r0
    add r0
    swap
    iwt tmp, #3
    with r0
    and tmp             ; r0 = R

    with lut_off
    add r0              ; lut_index = (A << 2) | R
    with lut_off
    add lut_off         ; lut_byte_offset = lut_index * 2

    ; Check bounds: lut_byte_offset < 128 (64 entries * 2)
    iwt r0, #128
    from lut_off
    sub r0
    blt @arch_lut_bounds_ok
    nop
    iwt r15, #@cull_cell
    nop
@arch_lut_bounds_ok:

    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    iwt tmp, #326       ; offset of arch_lut
    with r0
    add tmp
    with r0
    add lut_off
    move ptr, r0
    ldw (ptr)
    move entry_off, r0  ; entry_offset from arch_traps_ptr

    iwt ptr, #gsu_iso_render_frame + map_render_frame::arch_traps_ptr
    ldw (ptr)
    with r0
    add entry_off
    move trap_ptr, r0   ; &arch_traps_ptr[entry_offset] = ptr to trap_count
    ldw (trap_ptr)
    move trap_cnt, r0
    with trap_cnt
    add #0
    bne @arch_trap_count_ok
    nop
    iwt r15, #@step_3b_cell_highlight
    nop
@arch_trap_count_ok:

    ; Pointer to first cached_trap
    inc trap_ptr
    inc trap_ptr

    ; u_offset = (i_cur * 32) << 8 = i_cur << 13:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    ldw (ptr)
    swap                ; r0 = i_cur << 8
    with r0
    add r0              ; << 9
    with r0
    add r0              ; << 10
    with r0
    add r0              ; << 11
    with r0
    add r0              ; << 12
    with r0
    add r0              ; << 13
    move u_off, r0      ; u_offset in Q8.8

    ; v_offset = (j_cur * 32) << gsu_runtime_stride_shift:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    ldw (ptr)
    _gsu_iso_v_offset_32 v_off, ptr

    ; Hand off to raw gsu_iso_queue_trap ABI (r1..r8, r12, r14)
    move r1, trap_ptr
    move r5, u_off
    move r6, v_off
    move r14, trap_cnt
    lm r8, (gsu_iso_render_frame + map_render_frame::top_tex_id)
    lm r12, (gsu_iso_render_frame + map_render_frame::skirt_tex_id)
    lm r3, (gsu_iso_render_frame + map_render_frame::anchor_x)
    lm r4, (gsu_iso_render_frame + map_render_frame::anchor_y)
    ibt r2, #0
@archetype_trap_loop:
    ; Read compiled surface type (+24) without mutating ARCH_TRAPS!
    iwt r0, #24
    from r1
    to r7
    add r0
    ldw (r7)            ; r0 = template surface type (0 = top, 1 = skirt, 2 = panel)
    moves r0, r0
    beq @use_top_tex
    nop
    sub #1
    beq @use_skirt_tex
    nop
    lm r7, (gsu_iso_render_frame + map_render_frame::panel_tex_id)
    bra @tex_applied
    nop
@use_skirt_tex:
    move r7, r12
    bra @tex_applied
    nop
@use_top_tex:
    move r7, r8
@tex_applied:
    call gsu_iso_queue_trap
    iwt r0, #.sizeof(cached_trap)
    with r1
    add r0
    dec r14
    bne @archetype_trap_loop
    nop

@step_3b_cell_highlight:
    ; --------------------------------------------------------------------------
    ; Step 3B: Per-Cell Tactical Highlight Pass (Issue #35)
    ; Runs after Step 3 terrain and BEFORE Step 4 units & Step 5 front panels.
    ; Zero overhead when `GSU_ISO_USE_SCENE_DESCRIPTOR` is undefined or
    ; `desc->highlights_enabled == 0`.
    ; --------------------------------------------------------------------------
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    lm r0, (gsu_iso_hl_enabled)
    moves r0, r0
    beq @step_4_unit_hook
    nop
    ; Compute cell_idx = j_cur * cols + i_cur
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cols
    ldw (ptr)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    to tmp
    ldw (ptr)
    umult tmp                   ; r0 = j_cur * cols
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    to tmp
    ldw (ptr)
    add tmp                     ; r0 = cell_idx
    ; Read desc->cell_highlights[cell_idx] (+208)
    iwt tmp, #gsu_scene_descriptor::cell_highlights
    lm ptr, (gsu_iso_active_desc_ptr)
    with ptr
    add tmp
    with ptr
    add r0
    ldb (ptr)
    lob
    moves r0, r0
    beq @step_4_unit_hook
    nop
    move hl_code, r0            ; live across flush call (auto caller-saved)
    call gsu_iso_flush_trap_batch
    call gsu_iso_stamp_cell_highlight hl_code
.endif

@step_4_unit_hook:
    ; --------------------------------------------------------------------------
    ; Step 4: On-Cell Unit / Sprite Mask Cutout Hook (ADR 0005 / Issue #34)
    ; Runs after terrain & highlights, BEFORE Step 5 front Edge Panels.
    ; O(1) `cell_entity_lut[cell_idx]` check skips empty cells immediately.
    ; --------------------------------------------------------------------------
@unit_hook:
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    _gsu_iso_lookup_cell_entity @step_4_unit_done
    move ent_slot, r0           ; live across flush call (auto caller-saved)
    call gsu_iso_flush_trap_batch
    lm desc_p, (gsu_iso_active_desc_ptr)
    call gsu_sprite_mask_stamp_cell desc_p, ent_slot
@step_4_unit_done:
.else
    nop
.endif

    ; --------------------------------------------------------------------------
    ; Step 5: Front Edge Panels (camera-facing edges in current yaw quadrant)
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    ldw (ptr)
    move panel_f, r0
    iwt tmp, #$000F
    with r0
    and tmp
    beq @step_5_done
    nop

    ; Check Front NS edge:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ns_mask
    ldw (ptr)
    with r0
    and panel_f
    beq @check_front_ew
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ns_edge
    ldw (ptr)
    move edge_arg, r0
    call gsu_iso_stamp_edge_panel edge_arg

@check_front_ew:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::panel_flags
    ldw (ptr)
    move panel_f, r0    ; reload panel_flags (not kept live across call)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ew_mask
    ldw (ptr)
    with r0
    and panel_f
    beq @step_5_done
    nop
    iwt ptr, #gsu_iso_render_frame + map_render_frame::front_ew_edge
    ldw (ptr)
    move edge_arg, r0
    call gsu_iso_stamp_edge_panel edge_arg

@step_5_done:
    iwt r15, #@cull_cell
    nop

@cull_cell:
    iwt ptr, #gsu_iso_render_frame + map_render_frame::is_8x8
    ldw (ptr)
    with r0
    add #0
    beq @advance_generic_i_loop
    nop

    ; 8x8 Mode: Advance cell_idx
    iwt ptr, #gsu_iso_render_frame + map_render_frame::cell_idx
    ldw (ptr)
    inc r0
    stw (ptr)
    iwt tmp, #64
    from r0
    sub tmp
    beq @render_done
    nop
    iwt r15, #@loop_8x8_top
    nop

@advance_generic_i_loop:
    ; --------------------------------------------------------------------------
    ; 10. Advance I Loop
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_rem
    ldw (ptr)
    dec r0
    beq @i_loop_done
    nop
    move i_rem, r0

    ; Advance i_cur += i_step, and step cur_cell_ptr and cur_anchor_x/z_q5
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_cur
    to i_cur
    ldw (ptr)
    iwt ptr, #gsu_iso_render_frame + map_render_frame::i_step
    ldw (ptr)
    with i_cur
    add r0
    from r0
    sub #0
    bmi @step_i_neg
    nop

    ; i_step == +1:
    iwt ptr, #gsu_iso_row_cell_offset
    ldw (ptr)
    add #8
    stw (ptr)

    iwt frame_ptr, #gsu_iso_render_frame + map_render_frame::sx_x_q5
    to tmp
    ldw (frame_ptr)
    iwt ptr, #gsu_iso_row_anchor_x_q5
    ldw (ptr)
    add tmp
    stw (ptr)

    inc frame_ptr
    inc frame_ptr
    to tmp
    ldw (frame_ptr)     ; sx_y_q5
    inc ptr
    inc ptr
    ldw (ptr)
    add tmp
    stw (ptr)
    bra @step_i_done
    nop

@step_i_neg:
    ; i_step == -1:
    iwt ptr, #gsu_iso_row_cell_offset
    ldw (ptr)
    sub #8
    stw (ptr)

    iwt frame_ptr, #gsu_iso_render_frame + map_render_frame::sx_x_q5
    to tmp
    ldw (frame_ptr)
    iwt ptr, #gsu_iso_row_anchor_x_q5
    ldw (ptr)
    sub tmp
    stw (ptr)

    inc frame_ptr
    inc frame_ptr
    to tmp
    ldw (frame_ptr)     ; sx_y_q5
    inc ptr
    inc ptr
    ldw (ptr)
    sub tmp
    stw (ptr)

@step_i_done:
    ; Reload j_cur for next i_loop_top
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    to j_cur
    ldw (ptr)

    iwt r15, #@i_loop_top
    nop

@i_loop_done:
    ; --------------------------------------------------------------------------
    ; 11. Advance J Loop
    ; --------------------------------------------------------------------------
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_rem
    ldw (ptr)
    dec r0
    beq @render_done
    nop
    move j_rem, r0

    ; Advance j_cur += j_step
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_cur
    ldw (ptr)
    move j_cur, r0
    iwt ptr, #gsu_iso_render_frame + map_render_frame::j_step
    ldw (ptr)
    with j_cur
    add r0

    iwt r15, #@j_loop_top
    nop

@render_done:
    call gsu_iso_flush_trap_batch
    return
endfunction

.ifndef GSU_ISO_NO_DEFAULT_BUFFERS
; ==============================================================================
; gsu_iso_render_from_descriptor
; Pure-renderer entry point (ADR 0006) driven by a 65816-written
; `gsu_scene_descriptor` in Bank $70 GSURAM. Never polls `GSU_JOYPAD` or calls
; `iso_camera_update_controls`.
;
; Behavior:
;   - Pass 0 (`frame_half == 0`):
;       1. Reads `cam_yaw`, `cam_center_x`, `cam_center_y` from `desc_ptr`.
;       2. Updates `ISO_CAM::center_x` (+6) and `ISO_CAM::center_y` (+8).
;       3. If `cam_yaw != CACHED_YAW`, updates `ISO_CAM` trig via
;          `iso_camera_set_yaw` and recompiles archetypes via
;          `gsu_iso_compile_archetypes`.
;       4. Recomputes grid screen origin via `gsu_iso_update_origin`.
;       5. Calls `gsu_iso_render` for Pass 0 (`X in [0..127]`).
;   - Pass 1 (`frame_half != 0`):
;       Calls `gsu_iso_render` for Pass 1 (`X in [128..GSU_ISO_VIEWPORT_W-1]`)
;       reusing the Pass-0 cached archetypes and grid origin.
;
; In:
;   desc_ptr   = r1: Pointer to `gsu_scene_descriptor` in Bank $70 GSURAM
;   frame_half = r2: Active frame half (0 = Pass 0, 1 = Pass 1)
; Postconditions:
;   - `RAMBR == 0` ($70) and `ROMBR == $04` on return
;   - `gsu_iso_active_desc_ptr` records `desc_ptr` for intra-cell hooks
;   - Caller flushes plot caches (`rpix; rpix`), 8 NOPs, and `stop`
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_iso_render_from_descriptor desc_ptr, frame_half
    ; Bank-$70 pointer to gsu_scene_descriptor (Scene Render Descriptor), published to gsu_iso_active_desc_ptr (ABI input, r1)
    register desc_ptr = r1
    ; Active Frame Half (0=Pass 0 left + camera/archetype sync, non-zero=Pass 1 right) (ABI input, r2)
    register frame_half = r2
    ; Bank-$70 word cursor reading cam_yaw/cam_center_x/cam_center_y from descriptor and writing center_x/center_y to ISO_CAM
    register ptr
    ; Isometric Camera yaw index (1..120, 3 deg/step) from desc->cam_yaw (+0), checked against CACHED_YAW
    register cam_yaw
    ; Isometric Camera screen X focal center (96 or 128 px) copied from desc->cam_center_x (+2) to ISO_CAM (+6)
    register cam_cx
    ; Isometric Camera screen Y focal center (default 80 px) copied from desc->cam_center_y (+4) to ISO_CAM (+8)
    register cam_cy
    ; Previously compiled yaw index from CACHED_YAW used to skip iso_camera_set_yaw and archetype recompilation when unchanged
    register cached_yaw
    ; Call arg 1 scratch holding #ISO_CAM (yaw/archetypes), then #MAP_BUF (gsu_iso_update_origin/gsu_iso_render)
    register a1
    ; Call arg 2 scratch holding #ISO_BASIS (gsu_iso_compile_archetypes), then #ISO_CAM (origin/render)
    register a2
    ; Call arg 3 scratch holding #LATTICE_V2 (Canonical Lattice for archetype compile), then #ISO_BASIS (gsu_iso_render)
    register a3
    ; Call arg 4 scratch holding #ARCH_TRAPS (arch_traps_table) for gsu_iso_compile_archetypes and gsu_iso_render
    register a4
    ; Call arg 5 scratch holding #CACHED_YAW (archetype compile), then Frame Half immediate (#0 Pass 0, #1 Pass 1)
    register a5
    ; Call arg 6 scratch holding #0 (debug_order_ptr=0, normal rendering) for gsu_iso_render on Pass 0 and Pass 1
    register a6

    ; Ensure ROMBR = $04 (trig/reciprocal LUTs) and RAMBR = 0 ($70 working RAM)
    ibt r0, #$04
    romb
    ibt r0, #0
    ramb

    ; Publish active descriptor pointer for intra-cell hooks (#34/#35)
    sm (gsu_iso_active_desc_ptr), desc_ptr

    ; Pass 1 skips camera sync, archetype compilation & origin update
    moves frame_half, frame_half
    beq :+
    nop
    iwt r15, #@desc_pass1
    nop
:

    ; --- Pass 0: Read camera state from Scene Render Descriptor ---
    ; desc_ptr + 0 = cam_yaw, +2 = cam_center_x, +4 = cam_center_y
    move ptr, desc_ptr
    to cam_yaw
    ldw (ptr)                   ; desc.cam_yaw
    inc ptr
    inc ptr
    to cam_cx
    ldw (ptr)                   ; desc.cam_center_x
    inc ptr
    inc ptr
    to cam_cy
    ldw (ptr)                   ; desc.cam_center_y

    ; Write center_x (+6) and center_y (+8) into ISO_CAM
    iwt ptr, #(ISO_CAM + 6)
    from cam_cx
    stw (ptr)                   ; ISO_CAM.center_x = cam_center_x
    inc ptr
    inc ptr
    from cam_cy
    stw (ptr)                   ; ISO_CAM.center_y = cam_center_y

    ; Recompile archetypes only when cam_yaw != CACHED_YAW
    lm cached_yaw, (CACHED_YAW)
    from cam_yaw
    cmp cached_yaw
    beq @desc_yaw_clean
    nop

    iwt a1, #ISO_CAM
    call iso_camera_set_yaw a1, cam_yaw
    iwt a1, #ISO_CAM
    iwt a2, #ISO_BASIS
    iwt a3, #LATTICE_V2
    iwt a4, #ARCH_TRAPS
    iwt a5, #CACHED_YAW
    call gsu_iso_compile_archetypes a1, a2, a3, a4, a5

@desc_yaw_clean:
    ; Recompute grid screen origin from ISO_CAM
    iwt a1, #MAP_BUF
    iwt a2, #ISO_CAM
    call gsu_iso_update_origin a1, a2

    ; Render Pass 0 (left half X in [0..127])
    iwt a1, #MAP_BUF
    iwt a2, #ISO_CAM
    iwt a3, #ISO_BASIS
    iwt a4, #ARCH_TRAPS
    ibt a5, #0
    ibt a6, #0
    call gsu_iso_render a1, a2, a3, a4, a5, a6
    return

@desc_pass1:
    ; Render Pass 1 (right half X in [128..GSU_ISO_VIEWPORT_W-1])
    iwt a1, #MAP_BUF
    iwt a2, #ISO_CAM
    iwt a3, #ISO_BASIS
    iwt a4, #ARCH_TRAPS
    ibt a5, #1
    ibt a6, #0
    call gsu_iso_render a1, a2, a3, a4, a5, a6
    return
endfunction
.endif ; !GSU_ISO_NO_DEFAULT_BUFFERS

.endif ; __GSU_ISO_MAP_DEFINED__
