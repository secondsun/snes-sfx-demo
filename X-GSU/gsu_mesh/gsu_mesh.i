; ==============================================================================
; gsu_mesh.i - SuperFX Bank-$71 Hybrid 3D Mesh Importer, Sorter & Renderer
;
; Renders `.msh` scenes staged at `$71:9030` alongside a `256 x 128` hero sheet
; at `$71:0000` (`RAMBR = 1`). Uses exact `ISO_CAM` 30-deg orbital projection,
; 256-bucket ordering table (OT) back-to-front painter's sort, `compile_flat_tri`
; + `draw_flat_trap` for fast solid-colored faces, and `compile_face_traps` +
; `draw_cached_trap_ram` for distinct unlit hero UV regions.
; ==============================================================================

.ifndef __GSU_MESH_ENGINE_DEFINED__
__GSU_MESH_ENGINE_DEFINED__ = 1

.include "libSFX.i"
.include "../common/stack.i"
.include "../common/function.i"
.include "../gsu_iso/gsu_iso_map.i"
.include "mesh_layout.i"
.include "draw_flat_trap.i"
.include "compile_flat_tri.i"

.segment "GSUCODE"

; ==============================================================================
; gsu_mesh_import_bank71
; Imports `.tab` (`$71:8000` -> `$70:TEXTURE_TABLE_RAM`) and 16-byte `sfx_mesh_header`
; (`$71:9030` -> `$70:MESH_HDR_CACHE`), configures `ISO_CAM`, and sets `GSU_INIT_FLAG = 1`.
;
; Out:
;   r3 = SFX_IMPORT_OK (0) or SFX_IMPORT_ERR_*; also stored in GSU_IMPORT_ERROR
; Postconditions:
;   - `RAMBR == 0` ($70) and `ROMBR == $04` on all exit paths
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_mesh_import_bank71
    ; Return status code (SFX_IMPORT_OK or SFX_IMPORT_ERR_*), also stored in GSU_IMPORT_ERROR (ABI return, r3)
    register status_out = r3
    ; Bank-$71 (Asset Staging Bank) read pointer for .tab, sfx_mesh_header, and companion sfx_mesh_grid
    register src_ptr
    ; Bank-$70 GSURAM destination pointer (TEXTURE_TABLE_RAM, MESH_HDR_CACHE, MAP_BUF)
    register dst_ptr
    ; Magic header word read from Bank $71 for .tab, mesh (SFX_MESH_MAGIC), and grid (SFX_MGRID_MAGIC) validation
    register magic
    ; Texture Table descriptor count (1..256), then reused to validate mesh vertex_count and face_count (1..640)
    register entry_count
    ; Texture Atlas pixel width from .tab header (+4), stored in gsu_runtime_atlas_width
    register atlas_width
    ; Log2 Texture Atlas row stride from .tab header (+6), passed to gsu_iso_set_stride_shift
    register stride_shift
    ; Expected constant or exclusive upper bound for magic and range checks (257, MESH_MAX_VERTS + 1, 17)
    register expected
    ; First 16-bit word of an 8-byte Texture Descriptor copied from Bank $71 to TEXTURE_TABLE_RAM
    register w0
    ; Second 16-bit word of an 8-byte Texture Descriptor copied from Bank $71 to TEXTURE_TABLE_RAM
    register w1
    ; Third 16-bit word of an 8-byte Texture Descriptor copied from Bank $71 to TEXTURE_TABLE_RAM
    register w2
    ; Fourth 16-bit word of an 8-byte Texture Descriptor copied from Bank $71 to TEXTURE_TABLE_RAM
    register w3
    ; Temporary 16-bit word transferred from Bank $71 to Bank $70 during header and floor grid copies
    register word_val
    ; Packed companion floor grid dimensions word (cols in low byte, rows in high byte) from $71:880A
    register cols_rows
    ; Companion tactical floor grid width in cells (1..16), unpacked from low byte of cols_rows
    register cols
    ; Companion tactical floor grid depth in cells (1..16), unpacked from high byte of cols_rows
    register rows
    ; Packed Cell Highlight palette word (cursor<<8 | attack<<4 | move) from sfx_mesh_grid_header
    register packed_hl
    ; 4-bit palette slot mask ($000F) used to unpack packed_hl indices
    register nibble_mask
    ; Stage reload policy read from GSU_LOAD_MODE (SFX_LOAD_MODE_MAP preserves existing camera yaw)
    register load_mode
    ; Existing ISO_CAM sin_yaw (Q2.14) checked to test whether the Isometric Camera is already initialized
    register sin_val
    ; Existing ISO_CAM cos_yaw (Q2.14) OR'd with sin_val to test prior camera initialization
    register cos_val
    ; Pointer into Bank-$70 ISO_CAM (+0 for iso_camera_set_yaw, then +6 for center_x/center_y/cam_x/cam_z)
    register cam_ptr
    ; Initial Isometric Camera yaw angle index (0..119) loaded from MESH_HDR_CACHE::default_yaw
    register default_yaw

    ibt r0, #$04
    romb

    ; 1. Read & validate 8-byte `.tab` header from $71:8000
    ibt r0, #1
    ramb
    iwt src_ptr, #BANK71_TAB_ADDR
    to magic
    ldw (src_ptr)           ; magic
    inc src_ptr
    inc src_ptr
    to entry_count
    ldw (src_ptr)           ; entry_count
    inc src_ptr
    inc src_ptr
    to atlas_width
    ldw (src_ptr)           ; atlas_width
    inc src_ptr
    inc src_ptr
    to stride_shift
    ldw (src_ptr)           ; stride_shift
    ibt r0, #0
    ramb

    iwt expected, #SFX_TAB_MAGIC
    from magic
    cmp expected
    beq @tab_magic_ok
    nop
    iwt status_out, #SFX_IMPORT_ERR_BAD_MAGIC
    sm (GSU_IMPORT_ERROR), status_out
    return
@tab_magic_ok:

    from entry_count
    sub #1
    bge :+
    nop
    bra @bad_tab_count
    nop
:
    iwt expected, #257
    from entry_count
    cmp expected
    blt @tab_count_ok
    nop
@bad_tab_count:
    iwt status_out, #SFX_IMPORT_ERR_BAD_COUNT
    sm (GSU_IMPORT_ERROR), status_out
    return
@tab_count_ok:

    sm (gsu_runtime_tab_count), entry_count
    sm (gsu_runtime_atlas_width), atlas_width
    call gsu_iso_set_stride_shift stride_shift

    ; Copy `entry_count` 8-byte descriptors ($71:8008 -> $70:TEXTURE_TABLE_RAM)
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

    ; 2. Copy 16-byte `sfx_mesh_header` from $71:9030 -> $70:MESH_HDR_CACHE
    iwt src_ptr, #BANK71_MESH_ADDR
    iwt dst_ptr, #MESH_HDR_CACHE
    ibt r12, #8
    iwt r13, #@copy_hdr_loop
@copy_hdr_loop:
    ibt r0, #1
    ramb
    to word_val
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    ibt r0, #0
    ramb
    from word_val
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    loop
    nop

    ; Validate mesh magic == SFX_MESH_MAGIC ($4D53) and 1 <= verts/faces <= 640
    lm magic, (MESH_HDR_CACHE + sfx_mesh_header::magic)
    iwt expected, #SFX_MESH_MAGIC
    from magic
    cmp expected
    beq @mesh_magic_ok
    nop
    iwt status_out, #SFX_IMPORT_ERR_BAD_MAGIC
    sm (GSU_IMPORT_ERROR), status_out
    return
@mesh_magic_ok:

    lm entry_count, (MESH_HDR_CACHE + sfx_mesh_header::vertex_count)
    from entry_count
    sub #1
    bge :+
    nop
    bra @bad_mesh_count
    nop
:
    iwt expected, #(MESH_MAX_VERTS + 1)
    from entry_count
    cmp expected
    blt :+
    nop
    bra @bad_mesh_count
    nop
:
    lm entry_count, (MESH_HDR_CACHE + sfx_mesh_header::face_count)
    from entry_count
    sub #1
    bge :+
    nop
    bra @bad_mesh_count
    nop
:
    from entry_count
    cmp expected
    blt @mesh_counts_ok
    nop
@bad_mesh_count:
    iwt status_out, #SFX_IMPORT_ERR_BAD_COUNT
    sm (GSU_IMPORT_ERROR), status_out
    return
@mesh_counts_ok:

    ; 2b. Optional companion tactical floor grid at $71:BANK71_MAP_ADDR ($71:8808)
    ibt r0, #1
    ramb
    iwt src_ptr, #BANK71_MAP_ADDR
    to magic
    ldw (src_ptr)           ; magic
    inc src_ptr
    inc src_ptr
    to cols_rows
    ldw (src_ptr)           ; low byte = cols, high byte = rows
    ibt r0, #0
    ramb

    iwt expected, #SFX_MGRID_MAGIC
    from magic
    cmp expected
    bne @no_mesh_grid
    nop

    ; Validate 1 <= cols <= 16 and 1 <= rows <= 16
    from cols_rows
    lob
    move cols, r0           ; cols
    from cols_rows
    hib
    move rows, r0           ; rows
    from cols
    sub #1
    blt @no_mesh_grid
    nop
    from rows
    sub #1
    blt @no_mesh_grid
    nop
    iwt expected, #17
    from cols
    cmp expected
    bge @no_mesh_grid
    nop
    from rows
    cmp expected
    bge @no_mesh_grid
    nop

    ; total_words = 6 (12B header) + cols * rows (Y words)
    from cols
    umult rows              ; r0 = cols * rows (1..256)
    add #6
    move r12, r0
    iwt src_ptr, #BANK71_MAP_ADDR
    iwt dst_ptr, #MAP_BUF
    iwt r13, #@copy_mgrid_loop
@copy_mgrid_loop:
    ibt r0, #1
    ramb
    to word_val
    ldw (src_ptr)
    inc src_ptr
    inc src_ptr
    ibt r0, #0
    ramb
    from word_val
    stw (dst_ptr)
    inc dst_ptr
    inc dst_ptr
    loop
    nop
    ibt r0, #1
    sm (MESH_HAS_GRID), r0
    bra @mgrid_done
    nop

@no_mesh_grid:
    ibt r0, #0
    sm (MESH_HAS_GRID), r0
@mgrid_done:
.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    ; Initialize tactical highlight palette slots from sfx_mesh_grid::hl_palette_packed
    ; (0 or no grid -> default GSU_HL_COLOR_MOVE/ATTACK/CURSOR)
    lm r0, (MESH_HAS_GRID)
    moves r0, r0
    beq @hl_use_defaults
    nop
    lm packed_hl, (MAP_BUF + sfx_mesh_grid_header::hl_palette_packed)
    moves packed_hl, packed_hl
    beq @hl_use_defaults
    nop
    iwt nibble_mask, #$000F
    from packed_hl
    and nibble_mask
    sm (MESH_HL_COLOR_MOVE), r0
    from packed_hl
    lsr
    lsr
    lsr
    lsr
    and nibble_mask
    sm (MESH_HL_COLOR_ATTACK), r0
    from packed_hl
    hib
    and nibble_mask
    sm (MESH_HL_COLOR_CURSOR), r0
    bra @hl_cols_ready
    nop
@hl_use_defaults:
    iwt r0, #GSU_HL_COLOR_MOVE
    sm (MESH_HL_COLOR_MOVE), r0
    iwt r0, #GSU_HL_COLOR_ATTACK
    sm (MESH_HL_COLOR_ATTACK), r0
    iwt r0, #GSU_HL_COLOR_CURSOR
    sm (MESH_HL_COLOR_CURSOR), r0
@hl_cols_ready:
.endif

    ; 3. Initialize ISO_CAM according to GSU_LOAD_MODE
    lm load_mode, (GSU_LOAD_MODE)
    from load_mode
    sub #SFX_LOAD_MODE_MAP
    bne @full_cam_init
    nop
    lm sin_val, (ISO_CAM + 2)
    lm cos_val, (ISO_CAM + 4)
    from sin_val
    or cos_val
    bne @reset_cam_pos
    nop

@full_cam_init:
    iwt cam_ptr, #ISO_CAM
    lm default_yaw, (MESH_HDR_CACHE + sfx_mesh_header::default_yaw)
    call iso_camera_set_yaw cam_ptr, default_yaw

@reset_cam_pos:
    iwt cam_ptr, #(ISO_CAM + 6)
    iwt r0, #GSU_ISO_CENTER_X
    stw (cam_ptr)
    inc cam_ptr
    inc cam_ptr
    lm r0, (MESH_HDR_CACHE + sfx_mesh_header::default_center_y)
    stw (cam_ptr)
    inc cam_ptr
    inc cam_ptr
    ibt r0, #0
    stw (cam_ptr)           ; cam_x = 0
    inc cam_ptr
    inc cam_ptr
    stw (cam_ptr)           ; cam_z = 0

    iwt r0, #1
    sm (GSU_INIT_FLAG), r0
    iwt status_out, #SFX_IMPORT_OK
    sm (GSU_IMPORT_ERROR), status_out
    return
endfunction

; ==============================================================================
; gsu_mesh_build_scene
; Pass-0 front-end: projects all mesh vertices via `ISO_CAM`, clears the
; 256-bucket ordering table, frustum/backface-culls visible faces, and links
; them back-to-front by integer depth into `MESH_OT_HEADS` / `MESH_OT_NEXT`.
;
; Postconditions:
;   - `RAMBR == 0` ($70)
; Clobbers:
;   r0, r1, r2, r3, r4, r5, r6, r7, r8, r9, r11, r12, r13, r14
; ==============================================================================
function gsu_mesh_build_scene
    ; Multiplier operand for fmult/lmult, also reused for ISO_CAM center_x/center_y adds (hardware-pinned r6)
    register mul_b = r6
    ; Signed 16-bit low product from lmult during screen-space backface cross-product tests (hardware-pinned r4)
    register mul_lo = r4
    ; Bank-$71 read pointer stepping through 6-byte (vx, vy, vz) Indexed Mesh vertices
    register vert_src
    ; Bank-$70 write pointer into MESH_PROJ_VERTS (Projected Vertex Cache, 4 bytes per (sx, sy) entry)
    register proj_dst
    ; Bank-$70 write pointer into MESH_VERT_DEPTH (2 bytes per signed integer vertex depth)
    register depth_dst
    ; Current mesh vertex world X coordinate in signed Q10.6 fixed-point
    register vx
    ; Current mesh vertex world Y (elevation) coordinate in signed Q10.6 fixed-point
    register vy
    ; Current mesh vertex world Z coordinate in signed Q10.6 fixed-point
    register vz
    ; Yaw-rotated depth (vx*sin + vz*cos) in Q12.4 fixed-point used for sy and OT depth calculation
    register rz_q4
    ; Yaw-rotated horizontal coordinate (vx*cos - vz*sin) in Q12.4 fixed-point used for sx
    register rx_q4
    ; Scratch intermediate for vz*sin, projected ry_q4, and (7/8)*rz_q4 depth arithmetic
    register tmp
    ; Bank-$70 pointer walking MESH_OT_HEADS, MESH_FACE_HALFMASK, and MESH_OT_NEXT
    register ot_ptr
    ; Bank-$71 read pointer into the current 20-byte mesh_face_entry record
    register face_ptr
    ; Face flags_color word ([9]=TEX, [8]=QUAD, [7:0]=flat palette slot)
    register flags
    ; Vertex 0 byte offset into MESH_PROJ_VERTS (idx*4), later halved to MESH_VERT_DEPTH offset (idx*2)
    register v0_off
    ; Vertex 1 byte offset into MESH_PROJ_VERTS (idx*4), later halved to MESH_VERT_DEPTH offset (idx*2)
    register v1_off
    ; Vertex 2 byte offset into MESH_PROJ_VERTS (idx*4), later halved to MESH_VERT_DEPTH offset (idx*2)
    register v2_off
    ; Vertex 3 byte offset into MESH_PROJ_VERTS (idx*4, equals v2_off for tris), halved for quad depth sum
    register v3_off
    ; Base address of Bank-$70 MESH_PROJ_VERTS (Projected Vertex Cache)
    register proj_base
    ; Element pointer into MESH_PROJ_VERTS or MESH_VERT_DEPTH for the current face vertex
    register vert_ptr
    ; Minimum projected screen X across the current face's vertices (frustum cull and Frame Half overlap)
    register min_x
    ; Maximum projected screen X across the current face's vertices (frustum cull and Frame Half overlap)
    register max_x
    ; Minimum projected screen Y across the current face's vertices (frustum cull and span guard)
    register min_y
    ; Maximum projected screen Y across the current face's vertices (frustum cull and span guard)
    register max_y
    ; Comparison constant/mask (MESH_FACE_FLAG_QUAD, viewport bounds, 120 span guard, 128, 256)
    register cmp_val
    ; Base address of Bank-$70 MESH_VERT_DEPTH table
    register depth_base
    ; Sum of integer vertex depths (d0 + d1 + d2) for the current face
    register sum3
    ; Projected screen X of vertex V0 used as origin for Backface Culling edge vectors
    register x0
    ; Projected screen Y of vertex V0 used as origin for Backface Culling edge vectors
    register y0
    ; First triangle edge X delta (x1 - x0 for tri0, or x2 - x0 for quad tri1)
    register dx1
    ; First triangle edge Y delta (y1 - y0 for tri0, or y2 - y0 for quad tri1)
    register dy1
    ; Second triangle edge X delta (x2 - x0 for tri0, or x3 - x0 for quad tri1)
    register dx2
    ; Second triangle edge Y delta (y2 - y0 for tri0, or y3 - y0 for quad tri1)
    register dy2
    ; Signed 16-bit first cross-product term (dx1 * dy2) compared against (dy1 * dx2) for CW Winding Order
    register cross1
    ; Previous head node index at MESH_OT_HEADS[bucket] chained into MESH_OT_NEXT[face_idx]
    register old_head
    ; Current face index (0..face_count-1) loaded from MESH_CUR_FACE_IDX for OT linking and half-mask storage
    register face_idx

    ; --- 1. Project all vertices ($71:verts_offset -> $70:MESH_PROJ_VERTS & MESH_VERT_DEPTH) ---
    ; Execute inside 512B GSU instruction cache (474+ vertices + 256 OT bucket clears)
    ibt r0, #0
    ramb
    lm vert_src, (MESH_HDR_CACHE + sfx_mesh_header::verts_offset)
    iwt proj_dst, #MESH_PROJ_VERTS
    iwt depth_dst, #MESH_VERT_DEPTH
    lm r12, (MESH_HDR_CACHE + sfx_mesh_header::vertex_count)

    .align 16, $01
@proj_cbr_start:
    cache
    iwt r13, #@proj_vert_loop

@proj_vert_loop:
    ibt r0, #1
    ramb
    to vx
    ldw (vert_src)          ; vx (Q10.6)
    inc vert_src
    inc vert_src
    to vy
    ldw (vert_src)          ; vy (Q10.6)
    inc vert_src
    inc vert_src
    to vz
    ldw (vert_src)          ; vz (Q10.6)
    inc vert_src
    inc vert_src

    ibt r0, #0
    ramb

    lm mul_b, (ISO_CAM + 2) ; sin_yaw (Q2.14)
    from vx
    to rz_q4
    fmult                   ; rz_q4 = vx * sin
    from vz
    to tmp
    fmult                   ; tmp = vz * sin

    lm mul_b, (ISO_CAM + 4) ; cos_yaw (Q2.14)
    from vx
    to rx_q4
    fmult                   ; rx_q4 = vx * cos
    from vz
    fmult                   ; r0 = vz * cos
    with rz_q4
    add r0                  ; rz_q4 = vx * sin + vz * cos
    with rx_q4
    sub tmp                 ; rx_q4 = vx * cos - vz * sin

    ; sx = ((rx_q4 + 8) >> 4) + center_x   [using fmult(., $1000) for >> 4]
    with rx_q4
    add #8
    iwt mul_b, #$1000
    from rx_q4
    fmult
    lm mul_b, (ISO_CAM + 6) ; center_x
    add mul_b
    stw (proj_dst)
    inc proj_dst
    inc proj_dst

    ; sy = ((((rz_q4 >> 1) - fmult(vy, $376D)) + 8) >> 4) + center_y
    iwt mul_b, #$376D
    from vy
    fmult                   ; r0 = vy * cos(30 deg) in Q12.4
    move tmp, rz_q4
    with tmp
    asr
    with tmp
    sub r0                  ; tmp = ry_q4
    with tmp
    add #8
    iwt mul_b, #$1000
    from tmp
    fmult
    lm mul_b, (ISO_CAM + 8) ; center_y
    add mul_b
    stw (proj_dst)
    inc proj_dst
    inc proj_dst

    ; depth = (((rz_q4 - (rz_q4 >> 3)) + fmult(vy, $2000)) >> 6)  [1 OT bucket = 4 depth px]
    move tmp, rz_q4
    with tmp
    asr
    with tmp
    asr
    with tmp
    asr
    from rz_q4
    sub tmp
    move tmp, r0            ; tmp = 7/8 * rz_q4
    iwt mul_b, #$2000
    from vy
    fmult                   ; r0 = 0.5 * vy in Q12.4
    with tmp
    add r0
    iwt mul_b, #$0400
    from tmp
    fmult
    stw (depth_dst)
    inc depth_dst
    loop
    inc depth_dst

    ; --- 2. Clear 256-bucket Ordering Table ($FFFF = empty) ---
    iwt ot_ptr, #MESH_OT_HEADS
    iwt r12, #MESH_OT_BUCKETS
    iwt r0, #$FFFF
    move r13, r15
        stw (ot_ptr)
        inc ot_ptr
        loop
        inc ot_ptr
@proj_cbr_end:
    .assert (@proj_cbr_end - @proj_cbr_start) <= 512, error, "gsu_mesh @proj_vert_loop exceeds 512B GSU cache!"

    ; --- 3. Classify, frustum/backface cull, and bucket faces into MESH_OT_HEADS ---
    ibt r0, #0
    sm (MESH_CUR_FACE_IDX), r0
    lm r0, (MESH_HDR_CACHE + sfx_mesh_header::faces_offset)
    sm (MESH_CUR_FACE_PTR), r0
    lm r0, (MESH_HDR_CACHE + sfx_mesh_header::face_count)
    sm (MESH_BLD_FACE_REM), r0

    .align 16, $01
@bld_cbr_start:
    cache

@bld_face_loop:
    lm face_ptr, (MESH_CUR_FACE_PTR)
    ibt r0, #1
    ramb
    to flags
    ldw (face_ptr)          ; flags_color
    inc face_ptr
    inc face_ptr
    to v0_off
    ldw (face_ptr)          ; v0_off
    inc face_ptr
    inc face_ptr
    to v1_off
    ldw (face_ptr)          ; v1_off
    inc face_ptr
    inc face_ptr
    to v2_off
    ldw (face_ptr)          ; v2_off
    inc face_ptr
    inc face_ptr
    to v3_off
    ldw (face_ptr)          ; v3_off
    ibt r0, #0
    ramb

    ; Advance MESH_CUR_FACE_PTR by 20 for next iteration (face_ptr is already ptr + 8)
    with face_ptr
    add #12
    sm (MESH_CUR_FACE_PTR), face_ptr

    sm (MESH_FACE_FLAGS), flags

    ; Load projected vertex coordinates (x0..x3, y0..y3) into scratch GSURAM & compute bbox
    iwt proj_base, #MESH_PROJ_VERTS
    from proj_base
    to vert_ptr
    add v0_off
    ldw (vert_ptr)
    sm (MESH_FACE_X0), r0
    move min_x, r0
    move max_x, r0
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y0), r0
    move min_y, r0
    move max_y, r0

    from proj_base
    to vert_ptr
    add v1_off
    ldw (vert_ptr)
    sm (MESH_FACE_X1), r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y1), r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:
    from max_y
    cmp r0
    bge :+
    nop
    move max_y, r0
:

    from proj_base
    to vert_ptr
    add v2_off
    ldw (vert_ptr)
    sm (MESH_FACE_X2), r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y2), r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:
    from max_y
    cmp r0
    bge :+
    nop
    move max_y, r0
:

    ; V3 (for quads only; tris reuse V2)
    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    from flags
    and cmp_val
    beq @bbox_ready
    nop
    from proj_base
    to vert_ptr
    add v3_off
    ldw (vert_ptr)
    sm (MESH_FACE_X3), r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y3), r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:
    from max_y
    cmp r0
    bge :+
    nop
    move max_y, r0
:

@bbox_ready:
    ; Frustum cull: max_x < 0 || min_x >= VIEWPORT_W || max_y <= 0 || min_y >= 160
    moves max_x, max_x
    bmi @bld_cull_tramp
    nop
    iwt cmp_val, #GSU_ISO_VIEWPORT_W
    from min_x
    cmp cmp_val
    bge @bld_cull_tramp
    nop
    from max_y
    sub #1
    blt @bld_cull_tramp
    nop
    iwt cmp_val, #160
    from min_y
    cmp cmp_val
    bge @bld_cull_tramp
    nop
    ; Span guard: (max_x - min_x) < 120 && (max_y - min_y) < 120
    ; Also guarantees |dx|, |dy| <= 119 so |dx*dy| <= 14161 (exact signed 16-bit cross!)
    iwt cmp_val, #120
    from max_x
    sub min_x
    cmp cmp_val
    bge @bld_cull_tramp
    nop
    from max_y
    sub min_y
    cmp cmp_val
    blt @span_ok
    nop
@bld_cull_tramp:
    iwt r15, #@bld_next_face
    nop
@span_ok:

    ; Compute 2-bit half-screen overlap mask while min_x, max_x are live:
    ;   bit 0: overlaps Pass 0 [0..127] (min_x < 128)
    ;   bit 1: overlaps Pass 1 [128..viewport_w-1] (max_x >= 128)
    ibt r0, #0
    iwt cmp_val, #128
    from min_x
    cmp cmp_val
    bge :+
    nop
    inc r0
:
    from max_x
    cmp cmp_val
    blt :+
    nop
    add #2
:
    sm (MESH_FACE_BASE_X), r0 ; temp hold halfmask until @face_visible

    ; Compute sum3 = d0 + d1 + d2 and stash d3_off before lmult
    with v0_off
    lsr                     ; d0_off = v0_off >> 1
    with v1_off
    lsr                     ; d1_off = v1_off >> 1
    with v2_off
    lsr                     ; d2_off = v2_off >> 1
    from v3_off
    lsr
    sm (MESH_U0_Q88), r0    ; temp hold d3_off
    iwt depth_base, #MESH_VERT_DEPTH
    from depth_base
    to vert_ptr
    add v0_off
    to sum3
    ldw (vert_ptr)
    from depth_base
    to vert_ptr
    add v1_off
    ldw (vert_ptr)
    with sum3
    add r0
    from depth_base
    to vert_ptr
    add v2_off
    ldw (vert_ptr)
    add sum3
    sm (MESH_V0_Q88), r0    ; sum3 = d0 + d1 + d2

    ; Exact signed 16-bit CW backface cull on tri0 = (V0, V1, V2):
    ;   |dx|,|dy| <= 119 => |dx1*dy2|, |dy1*dx2| <= 14161, diff <= 28322 < 32767
    lm x0, (MESH_FACE_X0)
    lm y0, (MESH_FACE_Y0)
    lm dx1, (MESH_FACE_X1)
    with dx1
    sub x0
    lm dy1, (MESH_FACE_Y1)
    with dy1
    sub y0
    lm dx2, (MESH_FACE_X2)
    with dx2
    sub x0
    lm dy2, (MESH_FACE_Y2)
    with dy2
    sub y0

    move mul_b, dy2
    from dx1
    lmult                   ; mul_lo = signed16(dx1 * dy2)
    move cross1, mul_lo
    move mul_b, dx2
    from dy1
    lmult                   ; mul_lo = signed16(dy1 * dx2)
    from mul_lo
    cmp cross1              ; dy1*dx2 < dx1*dy2  <=>  dx1*dy2 > dy1*dx2
    blt @face_visible
    nop
    iwt r15, #@try_quad_tri1
    nop

@face_visible:
    ; Compute avg_d: quads = (d0+d1+d2+d3) >> 2, tris = fmult(d0+d1+d2, $5555)
    lm sum3, (MESH_V0_Q88)
    lm r0, (MESH_FACE_FLAGS)
    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    and cmp_val
    beq @avg_d_tri
    nop
    lm r0, (MESH_U0_Q88)    ; d3_off
    iwt depth_base, #MESH_VERT_DEPTH
    add depth_base
    move vert_ptr, r0
    ldw (vert_ptr)
    add sum3
    asr
    asr
    bra @bucket_calc
    nop
@avg_d_tri:
    iwt mul_b, #$5555
    from sum3
    fmult
@bucket_calc:
    iwt cmp_val, #128
    add cmp_val
    moves r0, r0
    bpl :+
    nop
    ibt r0, #0
:
    iwt cmp_val, #256
    cmp cmp_val
    blt :+
    nop
    iwt r0, #255
:
    ; Prepend MESH_CUR_FACE_IDX onto MESH_OT_HEADS[bucket * 2]
    add r0
    iwt ot_ptr, #MESH_OT_HEADS
    add ot_ptr
    move ot_ptr, r0         ; &MESH_OT_HEADS[bucket]
    to old_head
    ldw (ot_ptr)            ; old_head
    lm face_idx, (MESH_CUR_FACE_IDX)
    from face_idx
    stw (ot_ptr)            ; MESH_OT_HEADS[bucket] = face_idx

    ; Store MESH_FACE_HALFMASK[face_idx] (1 byte) for O(1) per-pass rejection
    iwt ot_ptr, #MESH_FACE_HALFMASK
    from face_idx
    add ot_ptr
    move ot_ptr, r0
    lm r0, (MESH_FACE_BASE_X)
    stb (ot_ptr)

    from face_idx
    add face_idx
    iwt ot_ptr, #MESH_OT_NEXT
    add ot_ptr
    move ot_ptr, r0         ; &MESH_OT_NEXT[face_idx]
    from old_head
    stw (ot_ptr)            ; MESH_OT_NEXT[face_idx] = old_head

@bld_next_face:
    lm r0, (MESH_CUR_FACE_IDX)
    inc r0
    sm (MESH_CUR_FACE_IDX), r0
    lm r0, (MESH_BLD_FACE_REM)
    dec r0
    sm (MESH_BLD_FACE_REM), r0
    beq :+
    nop
    iwt r15, #@bld_face_loop
    nop
:
    return
@bld_cbr_end:
    .assert (@bld_cbr_end - @bld_cbr_start) <= 512, error, "gsu_mesh @bld_face_loop exceeds 512B GSU cache!"

; Out-of-line fallback when quad tri0 is backfacing (keeps hot @bld_face_loop <= 512B cache!)
@try_quad_tri1:
    lm r0, (MESH_FACE_FLAGS)
    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    and cmp_val
    bne :+
    nop
    iwt r15, #@bld_next_face
    nop
:
    ; Check tri1 = (V0, V2, V3) using exact signed 16-bit cross-product
    lm x0, (MESH_FACE_X0)
    lm y0, (MESH_FACE_Y0)
    lm dx1, (MESH_FACE_X2)
    with dx1
    sub x0
    lm dy1, (MESH_FACE_Y2)
    with dy1
    sub y0
    lm dx2, (MESH_FACE_X3)
    with dx2
    sub x0
    lm dy2, (MESH_FACE_Y3)
    with dy2
    sub y0

    move mul_b, dy2
    from dx1
    lmult
    move cross1, mul_lo
    move mul_b, dx2
    from dy1
    lmult
    from mul_lo
    cmp cross1
    bge :+
    nop
    iwt r15, #@face_visible
    nop
:
    iwt r15, #@bld_next_face
    nop
endfunction

; ==============================================================================
; gsu_mesh_render_pass
; Walks `MESH_OT_HEADS[0..255]` back-to-front and rasterizes all visible faces
; overlapping `frame_half` (`0` = X in `[0..127]`, `1` = X in `[128..255]`).
;
; In:
;   r1 = frame_half (0 or 1)
; Postconditions:
;   - `RAMBR == 0` ($70) on return
; Clobbers:
;   r0..r14
; ==============================================================================
function gsu_mesh_render_pass
    ; Active Frame Half (0 = Pass 0 X in [0..127], 1 = Pass 1 X in [128..VIEWPORT_W-1]) (ABI input, r1)
    register frame_half_in = r1
    ; Bank-$70 pointer into MESH_OT_HEADS, MESH_OT_NEXT, MESH_FACE_HALFMASK, and MESH_ENT_* tables
    register ot_ptr
    ; Current OT node ID (0..639 mesh face, 640..703 Cell Highlight, 704..711 entity Sprite Mask, $FFFF end)
    register node_idx
    ; Comparison constant/mask (MESH_OT_*, MESH_FACE_FLAG_*, Frame Half clip bounds, $00FF, MESH_OT_BUCKETS)
    register cmp_val
    ; Scratch intermediate for face_idx*20 stride, hl_idx*6 stride, and GSU_ISO_VIEWPORT_W clip bound
    register tmp
    ; Active Frame Half overlap test bit (1 for Pass 0, 2 for Pass 1) masked against MESH_FACE_HALFMASK
    register half_mask_bit
    ; Bank-$71 read pointer to the current 20-byte mesh_face_entry (faces_offset + face_idx*20)
    register face_ptr
    ; Face flags_color word ([9]=TEX, [8]=QUAD, [7:0]=flat palette slot)
    register flags
    ; Vertex 0 byte offset (idx*4) into MESH_PROJ_VERTS (Projected Vertex Cache)
    register v0_off
    ; Vertex 1 byte offset (idx*4) into MESH_PROJ_VERTS (Projected Vertex Cache)
    register v1_off
    ; Vertex 2 byte offset (idx*4) into MESH_PROJ_VERTS (Projected Vertex Cache)
    register v2_off
    ; Vertex 3 byte offset (idx*4) into MESH_PROJ_VERTS (unused for triangles)
    register v3_off
    ; Packed vertex 0 texel coordinates (v<<8 | u) in the 256x128 Bank-$71 hero Texture Atlas
    register uv0
    ; Packed vertex 1 texel coordinates (v<<8 | u) in the 256x128 Bank-$71 hero Texture Atlas
    register uv1
    ; Packed vertex 2 texel coordinates (v<<8 | u) in the 256x128 Bank-$71 hero Texture Atlas
    register uv2
    ; Packed vertex 3 texel coordinates (v<<8 | u) in the 256x128 Bank-$71 hero Texture Atlas
    register uv3
    ; Base address of Bank-$70 MESH_PROJ_VERTS (Projected Vertex Cache)
    register proj_base
    ; Pointer into MESH_PROJ_VERTS when unpacking vertex coords, then into MESH_TRI_PTS for flat-tri assembly
    register vert_ptr
    ; Minimum projected screen X across the face's vertices (Frame Half clip and base_x anchor)
    register min_x
    ; Maximum projected screen X across the face's vertices (Frame Half clip)
    register max_x
    ; Minimum projected screen Y across the face's vertices (clamped into base_y anchor)
    register min_y
    ; Clamped local anchor X (MESH_FACE_BASE_X) keeping relative vertex X overflow-free during compilation
    register base_x
    ; Clamped local anchor Y (MESH_FACE_BASE_Y, 0..159) for relative vertex Y and trapezoid stamping
    register base_y
    ; Pointer stepping through compiled flat_trap or cached_trap Scanline Trapezoids (MESH_TMP_* / MESH_HL_TRAPS)
    register trap_ptr
    ; Remaining Scanline Trapezoid count for the current flat triangle, textured face, or Cell Highlight
    register trap_rem
    ; Bank-$70 pointer populating MESH_TMP_FACEDEF (face_def) for compile_face_traps Mode 3
    register facedef_ptr
    ; Bank-$70 output buffer pointer (MESH_TMP_TEX_TRAPS) passed to compile_face_traps
    register out_traps_ptr
    ; Texel U extraction mask ($00FF, range 0..255) for the 256-wide hero Texture Atlas
    register u_mask
    ; Texel V extraction mask ($007F, range 0..127) for the 128-tall hero Texture Atlas
    register v_mask
    ; Current vertex packed UV word (v<<8 | u) being unpacked into relative Q8.8 du/dv offsets
    register uv_word
    ; Base vertex V0 integer U texel coordinate (0..255) subtracted from V1..V3 U values
    register u0
    ; Base vertex V0 integer V texel coordinate (0..127) subtracted from V1..V3 V values
    register v0
    ; Bank-$70 pointer to the active 6-byte MESH_HL_POOL[k] Cell Highlight entry (cx, cy, color)
    register hl_ptr
    ; Cell Highlight projected floor center screen X loaded from MESH_HL_POOL[k]
    register floor_cx
    ; Cell Highlight projected floor center screen Y loaded from MESH_HL_POOL[k]
    register floor_cy
    ; Cell Highlight BG1 palette color index passed to gsu_draw_highlight_trap
    register hl_color
    ; Horizontal half-span MESH_HL_HALF_SPAN_X used to reject off-half Cell Highlights before Q8.8 math
    register half_span
    ; Active Frame Half (MESH_CUR_FRAME_HALF) passed to gsu_draw_highlight_trap and gsu_punch_sprite_mask
    register cur_half
    ; Word-indexed byte offset (slot*2) into MESH_ENT_SLOT_PTR, MESH_ENT_SX, and MESH_ENT_SY
    register slot_off
    ; Pointer to the entity's gsu_entity_mask_slot descriptor passed to gsu_punch_sprite_mask
    register slot_ptr
    ; Projected top-left screen X of the entity Sprite Mask passed to gsu_punch_sprite_mask
    register ent_sx
    ; Projected top-left screen Y of the entity Sprite Mask passed to gsu_punch_sprite_mask
    register ent_sy

    sm (MESH_CUR_FRAME_HALF), frame_half_in
    ibt r0, #0
    sm (MESH_CUR_BUCKET), r0

@bucket_loop:
    lm r0, (MESH_CUR_BUCKET)
    add r0
    iwt ot_ptr, #MESH_OT_HEADS
    add ot_ptr
    move ot_ptr, r0
    ldw (ot_ptr)            ; r0 = head face_idx ($FFFF if empty)
    sm (MESH_CUR_FACE_IDX), r0

@chain_loop:
    lm node_idx, (MESH_CUR_FACE_IDX)
    moves node_idx, node_idx
    bpl :+
    nop
    iwt r15, #@next_bucket
    nop
:
    ; Read MESH_OT_NEXT[node * 2] before anything clobbers node_idx
    from node_idx
    add node_idx
    iwt ot_ptr, #MESH_OT_NEXT
    add ot_ptr
    move ot_ptr, r0
    ldw (ot_ptr)
    sm (MESH_CUR_NEXT_FACE), r0

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
    ; Dispatch tagged OT nodes: 0..639 = mesh face, 640..703 = cell highlight, 704..711 = entity mask
    iwt cmp_val, #MESH_OT_HL_BASE
    from node_idx
    cmp cmp_val
    blt @r_is_mesh_face
    nop
    iwt cmp_val, #MESH_OT_ENT_BASE
    from node_idx
    cmp cmp_val
    blt @r_dispatch_hl
    nop
    iwt r15, #@r_do_entity_mask
    nop
@r_dispatch_hl:
    iwt r15, #@r_do_highlight
    nop
@r_is_mesh_face:
.endif

    ; O(1) half-screen rejection via MESH_FACE_HALFMASK[face_idx] (skips Bank-$71 read + bbox)
    iwt ot_ptr, #MESH_FACE_HALFMASK
    from node_idx
    add ot_ptr
    move ot_ptr, r0
    ldb (ot_ptr)
    lm half_mask_bit, (MESH_CUR_FRAME_HALF)
    inc half_mask_bit       ; 1 for Pass 0 (bit 0), 2 for Pass 1 (bit 1)
    and half_mask_bit
    bne :+
    nop
    iwt r15, #@next_face
    nop
:

    ; face_ptr = faces_offset + face_idx * 20  (16-bit safe for face_idx 0..639)
    from node_idx
    add node_idx            ; x2
    add r0                  ; x4
    move tmp, r0
    add r0                  ; x8
    add r0                  ; x16
    add tmp                 ; x20
    lm face_ptr, (MESH_HDR_CACHE + sfx_mesh_header::faces_offset)
    add face_ptr
    move face_ptr, r0

    ; Read 18 bytes of mesh_face_entry from $71 into registers/GSURAM
    ibt r0, #1
    ramb
    to flags
    ldw (face_ptr)          ; flags_color
    inc face_ptr
    inc face_ptr
    to v0_off
    ldw (face_ptr)          ; v0_off
    inc face_ptr
    inc face_ptr
    to v1_off
    ldw (face_ptr)          ; v1_off
    inc face_ptr
    inc face_ptr
    to v2_off
    ldw (face_ptr)          ; v2_off
    inc face_ptr
    inc face_ptr
    to v3_off
    ldw (face_ptr)          ; v3_off
    inc face_ptr
    inc face_ptr
    to uv0
    ldw (face_ptr)          ; uv0
    inc face_ptr
    inc face_ptr
    to uv1
    ldw (face_ptr)          ; uv1
    inc face_ptr
    inc face_ptr
    to uv2
    ldw (face_ptr)          ; uv2
    inc face_ptr
    inc face_ptr
    to uv3
    ldw (face_ptr)          ; uv3
    ibt r0, #0
    ramb

    sm (MESH_FACE_FLAGS), flags
    sm (MESH_FACE_UV0), uv0
    sm (MESH_FACE_UV1), uv1
    sm (MESH_FACE_UV2), uv2
    sm (MESH_FACE_UV3), uv3

    ; Unpack projected (sx, sy) for V0..V3 and compute min_x, max_x, min_y
    iwt proj_base, #MESH_PROJ_VERTS
    from proj_base
    add v0_off
    move vert_ptr, r0
    ldw (vert_ptr)
    sm (MESH_FACE_X0), r0
    move min_x, r0
    move max_x, r0
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y0), r0
    move min_y, r0

    from proj_base
    add v1_off
    move vert_ptr, r0
    ldw (vert_ptr)
    sm (MESH_FACE_X1), r0
    from r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y1), r0
    from r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:

    from proj_base
    add v2_off
    move vert_ptr, r0
    ldw (vert_ptr)
    sm (MESH_FACE_X2), r0
    from r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y2), r0
    from r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:

    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    from flags
    and cmp_val
    beq @r_bbox_done
    nop
    from proj_base
    add v3_off
    move vert_ptr, r0
    ldw (vert_ptr)
    sm (MESH_FACE_X3), r0
    from r0
    cmp min_x
    bge :+
    nop
    move min_x, r0
:
    from max_x
    cmp r0
    bge :+
    nop
    move max_x, r0
:
    inc vert_ptr
    inc vert_ptr
    ldw (vert_ptr)
    sm (MESH_FACE_Y3), r0
    from r0
    cmp min_y
    bge :+
    nop
    move min_y, r0
:

@r_bbox_done:
    ; Half-screen X rejection & overflow-free relative anchor selection:
    ;   Pass 0: skip if max_x < 0 || min_x >= 128; base_x = clamp(min_x, 0, 120)
    ;   Pass 1: skip if max_x < 128 || min_x >= 256; base_x = clamp(min_x, 128, 248)
    lm r0, (MESH_CUR_FRAME_HALF)
    moves r0, r0
    bne @r_pass1_clip
    nop

    moves max_x, max_x
    bpl :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt cmp_val, #128
    from min_x
    cmp cmp_val
    blt :+
    nop
    iwt r15, #@next_face
    nop
:
    ; base_x = clamp(min_x, 0, 120)
    move r0, min_x
    moves r0, r0
    bpl :+
    nop
    ibt r0, #0
:
    iwt cmp_val, #120
    cmp cmp_val
    blt :+
    nop
    move r0, cmp_val
:
    bra @r_base_x_set
    nop

@r_pass1_clip:
    iwt cmp_val, #128
    from max_x
    cmp cmp_val
    bge :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt tmp, #GSU_ISO_VIEWPORT_W
    from min_x
    cmp tmp
    blt :+
    nop
    iwt r15, #@next_face
    nop
:
    ; base_x = clamp(min_x, 128, GSU_ISO_VIEWPORT_W - 8)
    move r0, min_x
    cmp cmp_val
    bge :+
    nop
    move r0, cmp_val
:
    iwt cmp_val, #(GSU_ISO_VIEWPORT_W - 8)
    cmp cmp_val
    blt :+
    nop
    move r0, cmp_val
:

@r_base_x_set:
    sm (MESH_FACE_BASE_X), r0

    ; base_y = clamp(min_y, 0, 159)
    move r0, min_y
    moves r0, r0
    bpl :+
    nop
    ibt r0, #0
:
    iwt cmp_val, #159
    cmp cmp_val
    blt :+
    nop
    move r0, cmp_val
:
    sm (MESH_FACE_BASE_Y), r0

    ; Dispatch textured vs flat face
    lm flags, (MESH_FACE_FLAGS)
    iwt cmp_val, #MESH_FACE_FLAG_TEX
    from flags
    and cmp_val
    beq @r_do_flat
    nop
    iwt r15, #@r_do_textured
    nop

; ------------------------------------------------------------------------------
; Flat-Shaded Path (Tri0 and optional Tri1 = (V0, V2, V3))
; ------------------------------------------------------------------------------
@r_do_flat:
    iwt cmp_val, #$00FF
    from flags
    and cmp_val
    sm (MESH_CUR_COLOR), r0

    lm base_x, (MESH_FACE_BASE_X)
    lm base_y, (MESH_FACE_BASE_Y)
    iwt vert_ptr, #MESH_TRI_PTS
    lm r0, (MESH_FACE_X0)
    sub base_x
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_Y0)
    sub base_y
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_X1)
    sub base_x
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_Y1)
    sub base_y
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_X2)
    sub base_x
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_Y2)
    sub base_y
    stw (vert_ptr)

    iwt r1, #MESH_TRI_PTS
    iwt r2, #MESH_TMP_FLAT_TRAPS
    call compile_flat_tri
    moves trap_rem, r0
    beq @r_flat_tri1
    nop

    iwt trap_ptr, #MESH_TMP_FLAT_TRAPS
@r_flat0_trap_loop:
    sm (MESH_TRAP_PTR), trap_ptr
    sm (MESH_TRAP_REM), trap_rem
    move r1, trap_ptr
    lm r3, (MESH_FACE_BASE_X)
    lm r4, (MESH_FACE_BASE_Y)
    lm r5, (MESH_CUR_COLOR)
    lm r7, (MESH_CUR_FRAME_HALF)
    call draw_flat_trap
    lm trap_rem, (MESH_TRAP_REM)
    dec trap_rem
    beq @r_flat_tri1
    nop
    lm trap_ptr, (MESH_TRAP_PTR)
    ibt r0, #.sizeof(flat_trap)
    with trap_ptr
    add r0
    bra @r_flat0_trap_loop
    nop

@r_flat_tri1:
    lm flags, (MESH_FACE_FLAGS)
    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    from flags
    and cmp_val
    bne :+
    nop
    iwt r15, #@next_face
    nop
:
    lm base_x, (MESH_FACE_BASE_X)
    lm base_y, (MESH_FACE_BASE_Y)
    iwt vert_ptr, #(MESH_TRI_PTS + 4) ; keep V0 at +0,+2; overwrite V1 slot with V2, V2 slot with V3
    lm r0, (MESH_FACE_X2)
    sub base_x
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_Y2)
    sub base_y
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_X3)
    sub base_x
    stw (vert_ptr)
    inc vert_ptr
    inc vert_ptr
    lm r0, (MESH_FACE_Y3)
    sub base_y
    stw (vert_ptr)

    iwt r1, #MESH_TRI_PTS
    iwt r2, #MESH_TMP_FLAT_TRAPS
    call compile_flat_tri
    moves trap_rem, r0
    bne :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt trap_ptr, #MESH_TMP_FLAT_TRAPS
@r_flat1_trap_loop:
    sm (MESH_TRAP_PTR), trap_ptr
    sm (MESH_TRAP_REM), trap_rem
    move r1, trap_ptr
    lm r3, (MESH_FACE_BASE_X)
    lm r4, (MESH_FACE_BASE_Y)
    lm r5, (MESH_CUR_COLOR)
    lm r7, (MESH_CUR_FRAME_HALF)
    call draw_flat_trap
    lm trap_rem, (MESH_TRAP_REM)
    dec trap_rem
    beq @r_flat1_done
    nop
    lm trap_ptr, (MESH_TRAP_PTR)
    ibt r0, #.sizeof(flat_trap)
    with trap_ptr
    add r0
    bra @r_flat1_trap_loop
    nop
@r_flat1_done:
    iwt r15, #@next_face
    nop

; ------------------------------------------------------------------------------
; Textured Hero Path (compile_face_traps Mode 3 + draw_cached_trap_ram)
; ------------------------------------------------------------------------------
@r_do_textured:
    iwt facedef_ptr, #MESH_TMP_FACEDEF
    ; +0: flags (QUAD ? 1 : 0)
    lm flags, (MESH_FACE_FLAGS)
    iwt cmp_val, #MESH_FACE_FLAG_QUAD
    from flags
    and cmp_val
    beq :+
    nop
    ibt r0, #FACE_DEF_FLAG_QUAD
    bra :++
    nop
:
    ibt r0, #FACE_DEF_FLAG_TRI
:
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    ibt r0, #UV_MODE_SLOPE
    stw (facedef_ptr)       ; +2: uv_mode = 3
    inc facedef_ptr
    inc facedef_ptr
    ibt r0, #0
    stw (facedef_ptr)       ; +4: tex_id = 0
    inc facedef_ptr
    inc facedef_ptr
    ibt r0, #8
    stw (facedef_ptr)       ; +6: stride_shift = 8 (256-wide hero sheet)
    inc facedef_ptr
    inc facedef_ptr
    ibt r0, #0
    stw (facedef_ptr)       ; +8: cos_yaw
    inc facedef_ptr
    inc facedef_ptr
    stw (facedef_ptr)       ; +10: sin_yaw
    inc facedef_ptr
    inc facedef_ptr

    ; Compute base UV0 (u0, v0) and save (u0 << 8, v0 << 8)
    iwt u_mask, #$00FF
    iwt v_mask, #$007F
    lm uv_word, (MESH_FACE_UV0)
    from uv_word
    and u_mask
    move u0, r0             ; u0 (0..255)
    swap
    sm (MESH_U0_Q88), r0
    from uv_word
    hib
    and v_mask
    move v0, r0             ; v0 (0..127)
    swap
    sm (MESH_V0_Q88), r0

    lm base_x, (MESH_FACE_BASE_X)
    lm base_y, (MESH_FACE_BASE_Y)

    ; V0 (rel coords, uv = 0,0)
    lm r0, (MESH_FACE_X0)
    sub base_x
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm r0, (MESH_FACE_Y0)
    sub base_y
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    ibt r0, #0
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr

    ; V1
    lm r0, (MESH_FACE_X1)
    sub base_x
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm r0, (MESH_FACE_Y1)
    sub base_y
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm uv_word, (MESH_FACE_UV1)
    from uv_word
    and u_mask
    sub u0
    swap                    ; du1 << 8
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    from uv_word
    hib
    and v_mask
    sub v0
    swap                    ; dv1 << 8
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr

    ; V2
    lm r0, (MESH_FACE_X2)
    sub base_x
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm r0, (MESH_FACE_Y2)
    sub base_y
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm uv_word, (MESH_FACE_UV2)
    from uv_word
    and u_mask
    sub u0
    swap                    ; du2 << 8
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    from uv_word
    hib
    and v_mask
    sub v0
    swap                    ; dv2 << 8
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr

    ; V3 (always populate cleanly)
    lm r0, (MESH_FACE_X3)
    sub base_x
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm r0, (MESH_FACE_Y3)
    sub base_y
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    lm uv_word, (MESH_FACE_UV3)
    from uv_word
    and u_mask
    sub u0
    swap                    ; du3 << 8
    stw (facedef_ptr)
    inc facedef_ptr
    inc facedef_ptr
    from uv_word
    hib
    and v_mask
    sub v0
    swap                    ; dv3 << 8
    stw (facedef_ptr)

    iwt facedef_ptr, #MESH_TMP_FACEDEF
    iwt out_traps_ptr, #MESH_TMP_TEX_TRAPS
    call compile_face_traps facedef_ptr, out_traps_ptr
    moves trap_rem, r0
    bne :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt trap_ptr, #MESH_TMP_TEX_TRAPS
@r_tex_trap_loop:
    sm (MESH_TRAP_PTR), trap_ptr
    sm (MESH_TRAP_REM), trap_rem
    move r1, trap_ptr
    lm r3, (MESH_FACE_BASE_X)
    lm r4, (MESH_FACE_BASE_Y)
    lm r5, (MESH_U0_Q88)
    lm r6, (MESH_V0_Q88)
    lm r7, (MESH_CUR_FRAME_HALF)
    call draw_cached_trap_ram
    lm trap_rem, (MESH_TRAP_REM)
    dec trap_rem
    bne :+
    nop
    iwt r15, #@next_face
    nop
:
    lm trap_ptr, (MESH_TRAP_PTR)
    iwt r0, #.sizeof(cached_trap)
    with trap_ptr
    add r0
    bra @r_tex_trap_loop
    nop

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
; ------------------------------------------------------------------------------
; Interleaved OT Node: Tactical Cell Highlight (`MESH_OT_HL_BASE + k`, k=0..63)
; ------------------------------------------------------------------------------
@r_do_highlight:
    iwt cmp_val, #MESH_OT_HL_BASE
    from node_idx
    sub cmp_val             ; r0 = k (0..63)
    add r0                  ; 2*k
    move tmp, r0
    add r0                  ; 4*k
    add tmp                 ; 6*k
    iwt cmp_val, #MESH_HL_POOL
    add cmp_val
    move hl_ptr, r0         ; &MESH_HL_POOL[k]
    to floor_cx
    ldw (hl_ptr)            ; floor_cx
    inc hl_ptr
    inc hl_ptr
    to floor_cy
    ldw (hl_ptr)            ; floor_cy
    inc hl_ptr
    inc hl_ptr
    to hl_color
    ldw (hl_ptr)            ; color_idx

    ; Half-screen X reject to prevent Q8.8 wrap in gsu_draw_highlight_trap
    lm half_span, (MESH_HL_HALF_SPAN_X)
    lm r0, (MESH_CUR_FRAME_HALF)
    moves r0, r0
    bne @r_hl_pass1_chk
    nop
    from floor_cx
    add half_span           ; max_x = cx + half_span
    moves r0, r0
    bpl :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt cmp_val, #128
    from floor_cx
    sub half_span           ; min_x = cx - half_span
    cmp cmp_val
    blt @r_hl_draw
    nop
    iwt r15, #@next_face
    nop

@r_hl_pass1_chk:
    iwt cmp_val, #128
    from floor_cx
    add half_span           ; max_x = cx + half_span
    cmp cmp_val
    bge :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt cmp_val, #GSU_ISO_VIEWPORT_W
    from floor_cx
    sub half_span           ; min_x = cx - half_span
    cmp cmp_val
    blt @r_hl_draw
    nop
    iwt r15, #@next_face
    nop

@r_hl_draw:
    sm (MESH_FACE_BASE_X), floor_cx
    sm (MESH_FACE_BASE_Y), floor_cy
    sm (MESH_CUR_COLOR), hl_color
    lm trap_rem, (MESH_HL_TRAP_COUNT)
    moves trap_rem, trap_rem
    bne :+
    nop
    iwt r15, #@next_face
    nop
:
    iwt trap_ptr, #MESH_HL_TRAPS
@r_hl_trap_loop:
    sm (MESH_TRAP_PTR), trap_ptr
    sm (MESH_TRAP_REM), trap_rem
    lm base_x, (MESH_FACE_BASE_X)
    lm base_y, (MESH_FACE_BASE_Y)
    lm cur_half, (MESH_CUR_FRAME_HALF)
    lm hl_color, (MESH_CUR_COLOR)
    call gsu_draw_highlight_trap trap_ptr, base_x, base_y, cur_half, hl_color
    lm trap_rem, (MESH_TRAP_REM)
    dec trap_rem
    beq @r_hl_done
    nop
    lm trap_ptr, (MESH_TRAP_PTR)
    ibt r0, #.sizeof(flat_trap)
    with trap_ptr
    add r0
    bra @r_hl_trap_loop
    nop
@r_hl_done:
    iwt r15, #@next_face
    nop

; ------------------------------------------------------------------------------
; Interleaved OT Node: Entity 1-Bit Sprite Mask Cutout (`MESH_OT_ENT_BASE + slot`)
; ------------------------------------------------------------------------------
@r_do_entity_mask:
    iwt cmp_val, #MESH_OT_ENT_BASE
    from node_idx
    sub cmp_val             ; r0 = slot (0..7)
    add r0                  ; r0 = slot * 2
    move slot_off, r0

    iwt ot_ptr, #MESH_ENT_SLOT_PTR
    from ot_ptr
    add slot_off
    move ot_ptr, r0
    to slot_ptr
    ldw (ot_ptr)            ; slot_ptr

    iwt ot_ptr, #MESH_ENT_SX
    from ot_ptr
    add slot_off
    move ot_ptr, r0
    to ent_sx
    ldw (ot_ptr)            ; sx

    iwt ot_ptr, #MESH_ENT_SY
    from ot_ptr
    add slot_off
    move ot_ptr, r0
    to ent_sy
    ldw (ot_ptr)            ; sy

    lm cur_half, (MESH_CUR_FRAME_HALF)
    call gsu_punch_sprite_mask slot_ptr, ent_sx, ent_sy, cur_half
    iwt r15, #@next_face
    nop
.endif

@next_face:
    lm r0, (MESH_CUR_NEXT_FACE)
    sm (MESH_CUR_FACE_IDX), r0
    iwt r15, #@chain_loop
    nop

@next_bucket:
    lm r0, (MESH_CUR_BUCKET)
    inc r0
    sm (MESH_CUR_BUCKET), r0
    iwt cmp_val, #MESH_OT_BUCKETS
    cmp cmp_val
    beq :+
    nop
    iwt r15, #@bucket_loop
    nop
:
    ibt r0, #0
    ramb
    return
endfunction

.ifdef GSU_ISO_USE_SCENE_DESCRIPTOR
; ==============================================================================
; _gsu_mesh_project_pt
; Projects one Q10.6 world point `(r3, r4, r5)` using `ISO_CAM` with the exact
; same fixed-point formula as `gsu_mesh_build_scene`.
;
; In:
;   r3 = vx (Q10.6), r4 = vy (Q10.6), r5 = vz (Q10.6)
; Out:
;   MESH_PROJ_OUT_SX     = screen X (signed 16-bit)
;   MESH_PROJ_OUT_SY     = screen Y (signed 16-bit)
;   MESH_PROJ_OUT_BUCKET = OT bucket index (0..255)
; Clobbers:
;   r0, r6, r7, r8, r9
; ==============================================================================
function _gsu_mesh_project_pt
    ; Input world X coordinate in signed Q10.6 fixed-point (ABI input, r3)
    register vx = r3
    ; Input world Y (elevation) coordinate in signed Q10.6 fixed-point (ABI input, r4)
    register vy = r4
    ; Input world Z coordinate in signed Q10.6 fixed-point (ABI input, r5)
    register vz = r5
    ; Multiplier operand for fmult, also reused for camera offsets and bucket clamp bounds (hardware-pinned r6)
    register mul_b = r6
    ; Yaw-rotated depth (vx*sin + vz*cos) in Q12.4 fixed-point used for sy and OT bucket calculation
    register rz_q4
    ; Scratch intermediate for vz*sin, projected ry_q4, and (7/8)*rz_q4 + 0.5*vy depth sum
    register tmp
    ; Yaw-rotated horizontal coordinate (vx*cos - vz*sin) in Q12.4 fixed-point used for sx
    register rx_q4

    lm mul_b, (ISO_CAM + 2) ; sin_yaw (Q2.14)
    from vx
    to rz_q4
    fmult                   ; rz_q4 = vx * sin
    from vz
    to tmp
    fmult                   ; tmp = vz * sin

    lm mul_b, (ISO_CAM + 4) ; cos_yaw (Q2.14)
    from vx
    to rx_q4
    fmult                   ; rx_q4 = vx * cos
    from vz
    fmult                   ; r0 = vz * cos
    with rz_q4
    add r0                  ; rz_q4 = vx * sin + vz * cos
    with rx_q4
    sub tmp                 ; rx_q4 = vx * cos - vz * sin

    ; sx = ((rx_q4 + 8) >> 4) + center_x
    with rx_q4
    add #8
    iwt mul_b, #$1000
    from rx_q4
    fmult
    lm mul_b, (ISO_CAM + 6)
    add mul_b
    sm (MESH_PROJ_OUT_SX), r0

    ; sy = ((((rz_q4 >> 1) - fmult(vy, $376D)) + 8) >> 4) + center_y
    iwt mul_b, #$376D
    from vy
    fmult
    move tmp, rz_q4
    with tmp
    asr
    with tmp
    sub r0
    with tmp
    add #8
    iwt mul_b, #$1000
    from tmp
    fmult
    lm mul_b, (ISO_CAM + 8)
    add mul_b
    sm (MESH_PROJ_OUT_SY), r0

    ; bucket = clamp((((7/8)*rz_q4 + 0.5*vy) >> 6) + 128, 0, 255)
    move tmp, rz_q4
    with tmp
    asr
    with tmp
    asr
    with tmp
    asr
    from rz_q4
    sub tmp
    move tmp, r0
    iwt mul_b, #$2000
    from vy
    fmult
    with tmp
    add r0
    iwt mul_b, #$0400
    from tmp
    fmult
    iwt mul_b, #128
    add mul_b
    moves r0, r0
    bpl :+
    nop
    ibt r0, #0
:
    iwt mul_b, #256
    cmp mul_b
    blt :+
    nop
    iwt r0, #255
:
    sm (MESH_PROJ_OUT_BUCKET), r0
    return
endfunction

; ==============================================================================
; gsu_mesh_insert_descriptor_items
; Pass-0 descriptor bridge: projects active `desc->entities[]` and non-zero
; `desc->cell_highlights[]` against `sfx_mesh_grid` in `MAP_BUF`, writes
; `(sx, sy, visible)` to `desc->entity_out[]`, pre-compiles the frame's flat
; highlight diamond trapezoids, and links both into the 256-bucket OT so
; 3D mesh geometry naturally occludes both highlights and under-BG1 OAM cutouts.
;
; In:
;   desc_ptr = r1: Pointer to `gsu_scene_descriptor` in Bank $70 GSURAM
; Clobbers:
;   r0..r14
; ==============================================================================
function gsu_mesh_insert_descriptor_items desc_ptr
    ; Pointer to Bank-$70 gsu_scene_descriptor (Scene Render Descriptor) (ABI input, r1)
    register desc_ptr = r1
    ; Multiplier operand for lmult (cell_step_q106) and fmult (half-cell basis vectors) (hardware-pinned r6)
    register mul_b = r6
    ; Signed 16-bit low product from lmult for cell_i*step and cell_j*step (hardware-pinned r4)
    register mul_lo = r4
    ; General Bank-$70 pointer into gsu_scene_descriptor, MAP_BUF floor grid, MESH_ENT_*, MESH_TRI_PTS, and MESH_HL_POOL
    register ptr
    ; Pointer to the current 16-byte gsu_entity_mask_slot in desc->entities[]
    register slot_ptr
    ; Current Map Cell column index (0..cols-1) for entity or Cell Highlight projection
    register cell_i
    ; Current Map Cell row index (0..rows-1) for entity or Cell Highlight projection
    register cell_j
    ; Companion tactical floor grid width (MESH_INS_COLS) used for bounds checking and row-major stride
    register cols
    ; Companion tactical floor grid depth (MESH_INS_ROWS) used for entity row bounds checking
    register rows
    ; Signed Q10.6 floor Y elevation from MAP_BUF (SFX_MGRID_VOID_Y marks impassable/void cell)
    register y_q106
    ; Comparison constant/limit (GSU_SCENE_MAX_ENTITIES, SFX_MGRID_VOID_Y, 256, MESH_MAX_HIGHLIGHTS, grid bounds)
    register cmp_val
    ; Floor grid world X origin in Q10.6 (MESH_INS_OX) for cell (0, 0) corner
    register origin_x
    ; Floor grid world Z origin in Q10.6 (MESH_INS_OZ) for cell (0, 0) corner
    register origin_z
    ; Half of cell_step_q106 (MESH_INS_HALF_STEP) added to reach cell center and build highlight diamond basis
    register half_step
    ; Computed world X center of (cell_i, cell_j) in Q10.6 held across the cell_j*step lmult
    register cx_q106
    ; Entity Sprite Mask width in pixels (gsu_entity_mask_slot::mask_w, defaults to 16 when 0)
    register mask_w
    ; Entity Sprite Mask height in pixels (gsu_entity_mask_slot::mask_h, defaults to 24 when 0)
    register mask_h
    ; Computed projected top-left screen X of the entity Sprite Mask (signed 16-bit)
    register ent_sx
    ; Computed projected top-left screen Y of the entity Sprite Mask (signed 16-bit)
    register ent_sy
    ; Viewport visibility flag (0 = culled, 1 = visible) written to desc->entity_out[slot].visible
    register visible
    ; Current entity slot index (0..7) loaded from MESH_INS_IDX
    register slot_idx
    ; Byte offset into desc->entity_out[] (slot*8), then into MESH_ENT_* arrays (slot*2)
    register slot_off
    ; Bank-$70 pointer into MESH_OT_HEADS[bucket] and MESH_OT_NEXT[node_id] for OT prepend
    register ot_ptr
    ; Previous head node index at MESH_OT_HEADS[bucket] chained into MESH_OT_NEXT[node_id]
    register old_head
    ; Tagged OT node ID (MESH_OT_ENT_BASE + slot for entities, MESH_OT_HL_BASE + hl_idx for highlights)
    register node_id
    ; Intermediate fmult(half_step, cos_yaw) in Q12.4 for Cell Highlight diamond half-vectors
    register hs_cos
    ; Intermediate fmult(half_step, sin_yaw) in Q12.4 for Cell Highlight diamond half-vectors
    register hs_sin
    ; Projected screen-space X component of the +X half-cell basis vector for the highlight diamond
    register hx_x
    ; Projected screen-space Y component of the +X half-cell basis vector for the highlight diamond
    register hx_y
    ; Projected screen-space X component of the +Z half-cell basis vector for the highlight diamond
    register hz_x
    ; Projected screen-space Y component of the +Z half-cell basis vector for the highlight diamond
    register hz_y
    ; Absolute value |hx_x| summed with abs_hz to compute MESH_HL_HALF_SPAN_X
    register abs_hx
    ; Absolute value |hz_x| summed with abs_hx to compute MESH_HL_HALF_SPAN_X
    register abs_hz
    ; Per-cell tactical highlight code (0..3: none, move, attack, cursor) from desc->cell_highlights[]
    register hl_code
    ; Compiled highlight trap count (Tri1 offset), then active highlight pool index (MESH_HL_COUNT, 0..63)
    register hl_idx
    ; Scratch intermediate for count*12 (flat_trap stride) and hl_idx*6 (MESH_HL_POOL stride)
    register tmp

    sm (MESH_ACTIVE_DESC_PTR), desc_ptr

    ; 1. Always clear desc->entity_out[0..7].visible = 0 and reset highlight counts
    iwt r0, #(gsu_scene_descriptor::entity_out + gsu_entity_screen_pos::visible)
    from desc_ptr
    to ptr
    add r0
    ibt r0, #0
    ibt r12, #GSU_SCENE_MAX_ENTITIES
    iwt r13, #@clr_ent_out
@clr_ent_out:
    stw (ptr)
    with ptr
    add #GSU_ENTITY_POS_BYTES
    loop
    nop

    ibt r0, #0
    sm (MESH_HL_COUNT), r0
    sm (MESH_HL_TRAP_COUNT), r0

    ; Abort cleanly if no companion sfx_mesh_grid was staged
    lm r0, (MESH_HAS_GRID)
    moves r0, r0
    bne :+
    nop
    return
:
    ; 2. Read sfx_mesh_grid_header from Bank-$70 MAP_BUF
    iwt ptr, #(MAP_BUF + sfx_mesh_grid_header::cols)
    ldb (ptr)
    lob
    sm (MESH_INS_COLS), r0
    inc ptr
    ldb (ptr)
    lob
    sm (MESH_INS_ROWS), r0
    inc ptr
    ldw (ptr)
    sm (MESH_INS_OX), r0
    inc ptr
    inc ptr
    ldw (ptr)
    sm (MESH_INS_OZ), r0
    inc ptr
    inc ptr
    ldw (ptr)
    sm (MESH_INS_STEP), r0
    asr
    sm (MESH_INS_HALF_STEP), r0

    ; 3. Project and OT-insert active entities (0..min(entity_count, 8)-1)
    lm ptr, (MESH_ACTIVE_DESC_PTR)
    with ptr
    add #gsu_scene_descriptor::entity_count
    ldw (ptr)
    from r0
    sub #1
    bge :+
    nop
    iwt r15, #@ins_highlights_stage
    nop
:
    iwt cmp_val, #GSU_SCENE_MAX_ENTITIES
    cmp cmp_val
    blt :+
    nop
    ibt r0, #GSU_SCENE_MAX_ENTITIES
:
    sm (MESH_INS_CNT), r0

    ibt r0, #0
    sm (MESH_INS_IDX), r0
    lm ptr, (MESH_ACTIVE_DESC_PTR)
    iwt r0, #gsu_scene_descriptor::entities
    add ptr
    sm (MESH_INS_PTR), r0

@ins_ent_loop:
    lm slot_ptr, (MESH_INS_PTR)
    ldb (slot_ptr)
    lob
    moves r0, r0
    bne :+
    nop
    iwt r15, #@ins_ent_next
    nop
:
    ; Read cell_i (+1) and cell_j (+2)
    from slot_ptr
    to ptr
    add #1
    to cell_i
    ldb (ptr)
    with cell_i
    lob
    inc ptr
    to cell_j
    ldb (ptr)
    with cell_j
    lob

    ; Bounds check: 0 <= cell_i < cols && 0 <= cell_j < rows
    lm cols, (MESH_INS_COLS)
    from cell_i
    cmp cols
    blt :+
    nop
    iwt r15, #@ins_ent_next
    nop
:
    lm rows, (MESH_INS_ROWS)
    from cell_j
    cmp rows
    blt :+
    nop
    iwt r15, #@ins_ent_next
    nop
:
    ; Lookup y_q106 = MAP_BUF[12 + (cell_j * cols + cell_i) * 2]
    from cell_j
    umult cols                  ; r0 = cell_j * cols
    add cell_i                  ; r0 = cell_idx
    add r0                      ; * 2
    iwt ptr, #(MAP_BUF + .sizeof(sfx_mesh_grid_header))
    add ptr
    move ptr, r0
    to y_q106
    ldw (ptr)
    iwt cmp_val, #SFX_MGRID_VOID_Y
    from y_q106
    cmp cmp_val
    bne :+
    nop
    iwt r15, #@ins_ent_next
    nop
:
    ; Compute cell center world X/Z in Q10.6:
    ;   cx = origin_x + (cell_i * step) + half_step
    ;   cz = origin_z + (cell_j * step) + half_step
    ; (y_q106 stays in a non-r4 allocated register across lmult!)
    lm mul_b, (MESH_INS_STEP)
    from cell_i
    lmult                       ; mul_lo = cell_i * step
    lm origin_x, (MESH_INS_OX)
    lm half_step, (MESH_INS_HALF_STEP)
    from mul_lo
    add origin_x
    add half_step
    move cx_q106, r0

    from cell_j
    lmult                       ; mul_lo = cell_j * step
    lm origin_z, (MESH_INS_OZ)
    from mul_lo
    add origin_z
    add half_step
    move r5, r0                 ; vz = cz_q106
    move r3, cx_q106            ; vx = cx_q106
    move r4, y_q106             ; vy = y_q106

    call _gsu_mesh_project_pt

    ; Read mask_w (+12), mask_h (+13) with defaults 16, 24
    lm slot_ptr, (MESH_INS_PTR)
    from slot_ptr
    to ptr
    add #gsu_entity_mask_slot::mask_w
    ldb (ptr)
    lob
    moves r0, r0
    bne :+
    nop
    iwt r0, #16
:
    move mask_w, r0
    inc ptr
    ldb (ptr)
    lob
    moves r0, r0
    bne :+
    nop
    iwt r0, #24
:
    move mask_h, r0

    ; sx = floor_cx - (mask_w >> 1) + sub_x_offset (+6)
    lm ent_sx, (MESH_PROJ_OUT_SX)
    from mask_w
    lsr
    with ent_sx
    sub r0
    from slot_ptr
    to ptr
    add #gsu_entity_mask_slot::sub_x_offset
    ldw (ptr)
    with ent_sx
    add r0

    ; sy = floor_cy - mask_h + sub_y_offset (+8) + anchor_y_offset (+10)
    lm ent_sy, (MESH_PROJ_OUT_SY)
    with ent_sy
    sub mask_h
    inc ptr
    inc ptr
    ldw (ptr)
    with ent_sy
    add r0
    inc ptr
    inc ptr
    ldw (ptr)
    with ent_sy
    add r0

    ; Viewport visibility test: (sx + mask_w > 0) && (sx < VIEWPORT_W) && (sy + mask_h > 0) && (sy < SCREEN_H)
    ibt visible, #0
    from ent_sx
    add mask_w
    sub #1
    blt @ins_ent_write_out
    nop
    iwt r0, #GSU_ISO_VIEWPORT_W
    from ent_sx
    cmp r0
    bge @ins_ent_write_out
    nop
    from ent_sy
    add mask_h
    sub #1
    blt @ins_ent_write_out
    nop
    iwt r0, #GSU_ISO_SCREEN_H
    from ent_sy
    cmp r0
    bge @ins_ent_write_out
    nop
    ibt visible, #1

@ins_ent_write_out:
    ; Write desc->entity_out[slot] = (sx, sy, visible)
    lm slot_idx, (MESH_INS_IDX)
    move slot_off, slot_idx
    with slot_off
    add slot_off
    with slot_off
    add slot_off
    with slot_off
    add slot_off                ; slot * 8
    lm ptr, (MESH_ACTIVE_DESC_PTR)
    iwt r0, #gsu_scene_descriptor::entity_out
    add ptr
    add slot_off
    move ptr, r0
    from ent_sx
    stw (ptr)                   ; +0: sx
    inc ptr
    inc ptr
    from ent_sy
    stw (ptr)                   ; +2: sy
    inc ptr
    inc ptr
    from visible
    stw (ptr)                   ; +4: visible

    ; Skip OT link if off-screen
    moves visible, visible
    beq @ins_ent_next
    nop

    ; Save (sx, sy, slot_ptr) in MESH_ENT_*[slot * 2]
    from slot_idx
    add slot_idx
    move slot_off, r0           ; slot * 2
    iwt ptr, #MESH_ENT_SX
    with ptr
    add slot_off
    from ent_sx
    stw (ptr)
    iwt ptr, #MESH_ENT_SY
    with ptr
    add slot_off
    from ent_sy
    stw (ptr)
    iwt ptr, #MESH_ENT_SLOT_PTR
    with ptr
    add slot_off
    from slot_ptr
    stw (ptr)

    ; Link node (MESH_OT_ENT_BASE + slot) into OT bucket min(255, bucket + 6)
    ; (+6 buckets = 24 depth px: clears multi-tile bridge/viaduct slabs and adjacent
    ;  same-level floor highlights while nearer walls/towers still cleanly occlude)
    lm r0, (MESH_PROJ_OUT_BUCKET)
    add #6
    iwt cmp_val, #256
    cmp cmp_val
    blt :+
    nop
    iwt r0, #255
:
    add r0                      ; bucket * 2
    iwt ot_ptr, #MESH_OT_HEADS
    add ot_ptr
    move ot_ptr, r0             ; &MESH_OT_HEADS[bucket]
    to old_head
    ldw (ot_ptr)
    iwt r0, #MESH_OT_ENT_BASE
    add slot_idx                ; r0 = node_id
    move node_id, r0
    from node_id
    stw (ot_ptr)                ; MESH_OT_HEADS[bucket] = node_id
    from node_id
    add node_id
    iwt ot_ptr, #MESH_OT_NEXT
    add ot_ptr
    move ot_ptr, r0
    from old_head
    stw (ot_ptr)                ; MESH_OT_NEXT[node_id] = old_head

@ins_ent_next:
    lm r0, (MESH_INS_PTR)
    iwt cmp_val, #GSU_ENTITY_SLOT_BYTES
    add cmp_val
    sm (MESH_INS_PTR), r0
    lm r0, (MESH_INS_IDX)
    inc r0
    sm (MESH_INS_IDX), r0
    lm cmp_val, (MESH_INS_CNT)
    cmp cmp_val
    bge :+
    nop
    iwt r15, #@ins_ent_loop
    nop
:

; ------------------------------------------------------------------------------
; 4. Pre-compile flat cell highlight diamond & OT-insert highlighted cells
; ------------------------------------------------------------------------------
@ins_highlights_stage:
    lm ptr, (MESH_ACTIVE_DESC_PTR)
    with ptr
    add #gsu_scene_descriptor::highlights_enabled
    ldw (ptr)
    moves r0, r0
    bne :+
    nop
    return
:
    ; Compute half-cell basis pixel vectors (Hx_x, Hx_y) and (Hz_x, Hz_y) from half_step
    ;   Hx_x = ((fmult(half_step, cos_yaw) + 8) >> 4)
    ;   Hx_y = (((fmult(half_step, sin_yaw) >> 1) + 8) >> 4)
    ;   Hz_x = (((-fmult(half_step, sin_yaw)) + 8) >> 4)
    ;   Hz_y = (((fmult(half_step, cos_yaw) >> 1) + 8) >> 4)
    lm half_step, (MESH_INS_HALF_STEP)
    lm mul_b, (ISO_CAM + 4)     ; cos_yaw
    from half_step
    to hs_cos
    fmult                       ; half_step * cos_yaw (Q12.4)
    lm mul_b, (ISO_CAM + 2)     ; sin_yaw
    from half_step
    to hs_sin
    fmult                       ; half_step * sin_yaw (Q12.4)

    ; Hx_x
    from hs_cos
    add #8
    iwt mul_b, #$1000
    to hx_x
    fmult
    ; Hx_y
    move r0, hs_sin
    asr
    add #8
    iwt mul_b, #$1000
    to hx_y
    fmult
    ; Hz_x
    ibt r0, #0
    sub hs_sin
    add #8
    iwt mul_b, #$1000
    to hz_x
    fmult
    ; Hz_y
    move r0, hs_cos
    asr
    add #8
    iwt mul_b, #$1000
    to hz_y
    fmult

    ; MESH_HL_HALF_SPAN_X = |Hx_x| + |Hz_x| + 2
    move abs_hx, hx_x
    moves abs_hx, abs_hx
    bpl :+
    nop
    ibt r0, #0
    sub abs_hx
    move abs_hx, r0
:
    move abs_hz, hz_x
    moves abs_hz, abs_hz
    bpl :+
    nop
    ibt r0, #0
    sub abs_hz
    move abs_hz, r0
:
    from abs_hx
    add abs_hz
    add #2
    sm (MESH_HL_HALF_SPAN_X), r0

    ; Build 4 CW diamond corners relative to (0,0) in MESH_FACE_X0..Y3:
    ;   V0 = (-Hx - Hz), V1 = (+Hx - Hz), V2 = (+Hx + Hz), V3 = (-Hx + Hz)
    ibt r0, #0
    sub hx_x
    sub hz_x
    sm (MESH_FACE_X0), r0
    ibt r0, #0
    sub hx_y
    sub hz_y
    sm (MESH_FACE_Y0), r0

    from hx_x
    sub hz_x
    sm (MESH_FACE_X1), r0
    from hx_y
    sub hz_y
    sm (MESH_FACE_Y1), r0

    from hx_x
    add hz_x
    sm (MESH_FACE_X2), r0
    from hx_y
    add hz_y
    sm (MESH_FACE_Y2), r0

    from hz_x
    sub hx_x
    sm (MESH_FACE_X3), r0
    from hz_y
    sub hx_y
    sm (MESH_FACE_Y3), r0

    ; Compile Tri0 = (V0, V1, V2) -> MESH_HL_TRAPS[0..]
    iwt ptr, #MESH_TRI_PTS
    lm r0, (MESH_FACE_X0)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_Y0)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_X1)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_Y1)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_X2)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_Y2)
    stw (ptr)

    iwt r1, #MESH_TRI_PTS
    iwt r2, #MESH_HL_TRAPS
    call compile_flat_tri
    sm (MESH_HL_TRAP_COUNT), r0

    ; Compile Tri1 = (V0, V2, V3) -> MESH_HL_TRAPS[count..]
    iwt ptr, #(MESH_TRI_PTS + 4)
    lm r0, (MESH_FACE_X2)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_Y2)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_X3)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_FACE_Y3)
    stw (ptr)

    ; dst = MESH_HL_TRAPS + count * 12
    lm hl_idx, (MESH_HL_TRAP_COUNT)
    from hl_idx
    add hl_idx                  ; 2*c
    add r0                      ; 4*c
    move tmp, r0
    add r0                      ; 8*c
    add tmp                     ; 12*c
    iwt r2, #MESH_HL_TRAPS
    with r2
    add r0
    iwt r1, #MESH_TRI_PTS
    call compile_flat_tri
    lm hl_idx, (MESH_HL_TRAP_COUNT)
    add hl_idx
    sm (MESH_HL_TRAP_COUNT), r0

    ; Scan cell_highlights[0 .. rows*cols - 1]
    lm ptr, (MESH_ACTIVE_DESC_PTR)
    iwt r0, #gsu_scene_descriptor::cell_highlights
    add ptr
    sm (MESH_INS_HL_PTR), r0
    iwt r0, #(MAP_BUF + .sizeof(sfx_mesh_grid_header))
    sm (MESH_INS_GRID_PTR), r0
    ibt r0, #0
    sm (MESH_INS_ROW), r0

@hl_row_loop:
    ibt r0, #0
    sm (MESH_INS_COL), r0
@hl_col_loop:
    ; Read cell_highlights byte
    lm ptr, (MESH_INS_HL_PTR)
    ldb (ptr)
    lob
    inc ptr
    sm (MESH_INS_HL_PTR), ptr
    move hl_code, r0            ; hl_code (0..3)

    ; Read y_q106 word (always advance grid pointer)
    lm ptr, (MESH_INS_GRID_PTR)
    to y_q106
    ldw (ptr)
    inc ptr
    inc ptr
    sm (MESH_INS_GRID_PTR), ptr

    moves hl_code, hl_code
    bne :+
    nop
    iwt r15, #@hl_col_next
    nop
:
    iwt cmp_val, #SFX_MGRID_VOID_Y
    from y_q106
    cmp cmp_val
    bne :+
    nop
    iwt r15, #@hl_col_next
    nop
:
    ; Check pool capacity (< MESH_MAX_HIGHLIGHTS)
    lm r0, (MESH_HL_COUNT)
    iwt cmp_val, #MESH_MAX_HIGHLIGHTS
    cmp cmp_val
    blt :+
    nop
    return
:
    ; Map hl_code (1..3) -> BG1 palette slot
    from hl_code
    sub #GSU_HIGHLIGHT_MOVE
    beq @hl_use_move
    nop
    from hl_code
    sub #GSU_HIGHLIGHT_ATTACK
    beq @hl_use_atk
    nop
    from hl_code
    sub #GSU_HIGHLIGHT_CURSOR
    beq @hl_use_cur
    nop
    iwt r15, #@hl_col_next
    nop
@hl_use_move:
    lm r0, (MESH_HL_COLOR_MOVE)
    bra @hl_color_set
    nop
@hl_use_atk:
    lm r0, (MESH_HL_COLOR_ATTACK)
    bra @hl_color_set
    nop
@hl_use_cur:
    lm r0, (MESH_HL_COLOR_CURSOR)
@hl_color_set:
    sm (MESH_CUR_COLOR), r0

    ; Project cell center (cx_q106, y_q106, cz_q106)
    ; (y_q106 stays in a non-r4 allocated register across lmult!)
    lm cell_i, (MESH_INS_COL)
    lm cell_j, (MESH_INS_ROW)
    lm mul_b, (MESH_INS_STEP)
    from cell_i
    lmult                       ; mul_lo = col * step
    lm origin_x, (MESH_INS_OX)
    lm half_step, (MESH_INS_HALF_STEP)
    from mul_lo
    add origin_x
    add half_step
    move cx_q106, r0

    from cell_j
    lmult                       ; mul_lo = row * step
    lm origin_z, (MESH_INS_OZ)
    from mul_lo
    add origin_z
    add half_step
    move r5, r0                 ; vz = cz_q106
    move r3, cx_q106            ; vx = cx_q106
    move r4, y_q106             ; vy = y_q106

    call _gsu_mesh_project_pt

    ; Store (cx, cy, color) in MESH_HL_POOL[k * 6]
    lm hl_idx, (MESH_HL_COUNT)
    from hl_idx
    add hl_idx                  ; 2*k
    move tmp, r0
    add r0                      ; 4*k
    add tmp                     ; 6*k
    iwt ptr, #MESH_HL_POOL
    add ptr
    move ptr, r0
    lm r0, (MESH_PROJ_OUT_SX)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_PROJ_OUT_SY)
    stw (ptr)
    inc ptr
    inc ptr
    lm r0, (MESH_CUR_COLOR)
    stw (ptr)

    ; Link node (MESH_OT_HL_BASE + k) into OT bucket min(255, bucket + 1)
    lm r0, (MESH_PROJ_OUT_BUCKET)
    inc r0
    iwt cmp_val, #256
    cmp cmp_val
    blt :+
    nop
    iwt r0, #255
:
    add r0
    iwt ot_ptr, #MESH_OT_HEADS
    add ot_ptr
    move ot_ptr, r0
    to old_head
    ldw (ot_ptr)
    iwt r0, #MESH_OT_HL_BASE
    add hl_idx                  ; node_id
    move node_id, r0
    from node_id
    stw (ot_ptr)
    from node_id
    add node_id
    iwt ot_ptr, #MESH_OT_NEXT
    add ot_ptr
    move ot_ptr, r0
    from old_head
    stw (ot_ptr)

    ; Increment MESH_HL_COUNT
    from hl_idx
    add #1
    sm (MESH_HL_COUNT), r0

@hl_col_next:
    lm r0, (MESH_INS_COL)
    inc r0
    sm (MESH_INS_COL), r0
    lm cmp_val, (MESH_INS_COLS)
    cmp cmp_val
    bge :+
    nop
    iwt r15, #@hl_col_loop
    nop
:
    lm r0, (MESH_INS_ROW)
    inc r0
    sm (MESH_INS_ROW), r0
    lm cmp_val, (MESH_INS_ROWS)
    cmp cmp_val
    bge :+
    nop
    iwt r15, #@hl_row_loop
    nop
:
    return
endfunction

; ==============================================================================
; gsu_mesh_render_from_descriptor
; Pure-renderer entry point (ADR 0006) for Bank-$71 Hybrid 3D Meshes, driven
; strictly by a 65816-written `gsu_scene_descriptor` in Bank $70 GSURAM.
;
; Behavior:
;   - Pass 0 (`frame_half == 0`):
;       1. Syncs `ISO_CAM` yaw, `center_x`, and `center_y` from `desc_ptr`.
;       2. Projects mesh vertices & builds 256-bucket OT (`gsu_mesh_build_scene`).
;       3. Projects entities -> `desc->entity_out[]` and interleaves Sprite Mask
;          cutouts + tactical cell highlights into the OT.
;       4. Rasterizes Pass 0 (`X in [0..127]`).
;   - Pass 1 (`frame_half != 0`):
;       Rasterizes Pass 1 (`X in [128..GSU_ISO_VIEWPORT_W-1]`) reusing Pass 0 OT.
;
; In:
;   desc_ptr   = r1: Pointer to `gsu_scene_descriptor` in Bank $70 GSURAM
;   frame_half = r2: Active frame half (0 = Pass 0, 1 = Pass 1)
; Postconditions:
;   - `RAMBR == 0` ($70) and `ROMBR == $04` on return
; Clobbers:
;   r0..r14
; ==============================================================================
function gsu_mesh_render_from_descriptor desc_ptr, frame_half
    ; Pointer to Bank-$70 gsu_scene_descriptor (Scene Render Descriptor) (ABI input, r1)
    register desc_ptr = r1
    ; Active Frame Half (0 = Pass 0 build + left half, 1 = Pass 1 right half) (ABI input, r2)
    register frame_half = r2
    ; Bank-$70 pointer reading gsu_scene_descriptor camera header, writing ISO_CAM + 6, and reloading MESH_ACTIVE_DESC_PTR
    register ptr
    ; Isometric Camera yaw angle index (1..120) loaded from desc->cam_yaw
    register cam_yaw
    ; Isometric Camera screen X focal center (96 or 128) loaded from desc->cam_center_x
    register cam_cx
    ; Isometric Camera screen Y focal center (default 80) loaded from desc->cam_center_y
    register cam_cy
    ; Pointer to Bank-$70 ISO_CAM struct passed to iso_camera_set_yaw
    register cam_ptr

    ibt r0, #$04
    romb
    ibt r0, #0
    ramb

    sm (MESH_ACTIVE_DESC_PTR), desc_ptr

    moves frame_half, frame_half
    bne @mesh_desc_pass1
    nop

    ; Pass 0: sync ISO_CAM from descriptor (+0=yaw, +2=center_x, +4=center_y)
    move ptr, desc_ptr
    to cam_yaw
    ldw (ptr)                   ; cam_yaw
    inc ptr
    inc ptr
    to cam_cx
    ldw (ptr)                   ; cam_center_x
    inc ptr
    inc ptr
    to cam_cy
    ldw (ptr)                   ; cam_center_y

    iwt ptr, #(ISO_CAM + 6)
    from cam_cx
    stw (ptr)
    inc ptr
    inc ptr
    from cam_cy
    stw (ptr)

    iwt cam_ptr, #ISO_CAM
    call iso_camera_set_yaw cam_ptr, cam_yaw

    call gsu_mesh_build_scene

    lm ptr, (MESH_ACTIVE_DESC_PTR)
    call gsu_mesh_insert_descriptor_items ptr

    iwt r1, #0
    call gsu_mesh_render_pass
    return

@mesh_desc_pass1:
    iwt r1, #1
    call gsu_mesh_render_pass
    return
endfunction
.endif ; GSU_ISO_USE_SCENE_DESCRIPTOR

.endif ; __GSU_MESH_ENGINE_DEFINED__
