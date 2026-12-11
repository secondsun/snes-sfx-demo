; ==============================================================================
; cb_sprite_ot.i — Differential Dirty-Column FB Clear & 256-Bucket Z-Radix OT
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with RAMBR = $70 (0 spills under --Werror).
;
; Responsibilities:
;   1. Per-buffer previous dirty-column state at $70:B200..$70:B209 (sentinel
;      $CB52 at $70:B208 initializes both buffers to $FFFFFFFF on first render).
;   2. cb_sprite_clear_fb: 512B-cached leaf loop clearing ONLY the visible
;      bytes of columns marked in prev_dirty[back_buf], preserving
;      prev_dirty[back_buf] to OR with cur_dirty for zero-ghosting VBlank DMA.
;   3. cb_sprite_ot_build: O(N) 256-bucket Z-radix Ordering Table insertion into
;      CB_SRAM_OT_HEAD_OFF ($70:A000..$70:A1FF) from cb_render_queue ($70:A200).
; ==============================================================================

.ifndef ::__CB_SPRITE_OT_I__
::__CB_SPRITE_OT_I__ = 1

.include "../../include/cb_abi.i"

; ==============================================================================
; Bank $70 Sprite Engine Persistent & Frame-Local State ($70:B200..$70:B23E)
; (All offsets strictly 16-bit word-aligned, situated immediately after CB_OTRAM
;  $70:A000..$70:B1FF and below CB_SRAM_ROAD_SCR_OFF $70:C000..$70:FFFF)
; ==============================================================================
CB_SPR_PREV_DIRTY_LO0   = $B200         ; FB0 previous frame dirty cols  0..15
CB_SPR_PREV_DIRTY_LO1   = $B202         ; FB1 previous frame dirty cols  0..15
CB_SPR_PREV_DIRTY_HI0   = $B204         ; FB0 previous frame dirty cols 16..31
CB_SPR_PREV_DIRTY_HI1   = $B206         ; FB1 previous frame dirty cols 16..31
CB_SPR_PREV_SENTINEL    = $B208         ; Cold-init sentinel ($CB52 when valid)
CB_SPR_SENTINEL_MAGIC   = $CB52
CB_SPR_PREV_MAXY0       = $B2A0         ; FB0 per-column previous max bottom Y (32 B)
CB_SPR_PREV_MAXY1       = $B2C0         ; FB1 per-column previous max bottom Y (32 B)

; Frame-local accumulators & scratch words
CB_SPR_CUR_DIRTY_LO     = $B20A         ; Current frame touched cols  0..15
CB_SPR_CUR_DIRTY_HI     = $B20C         ; Current frame touched cols 16..31
CB_SPR_BLIT_COUNT       = $B20E         ; Number of sprites blitted this frame

CB_SPR_OT_BUCKET_CUR    = $B210         ; Current Z-bucket index during OT walk
CB_SPR_OT_BUCKET_END    = $B212         ; End Z-bucket bound during OT walk
CB_SPR_OT_NODE_NEXT     = $B214         ; Saved CbSpriteCmd::next_ptr during walk
CB_SPR_OT_MIN_BKT       = $B236         ; Lowest non-empty Z-bucket inserted (0..255, or 256)
CB_SPR_OT_MAX_BKT       = $B238         ; Highest non-empty Z-bucket inserted (0..255, or -1)

CB_SPR_SCR_VFP          = $B216         ; Blitter running Q8.8 vertical texel coord
CB_SPR_SCR_VSTEP        = $B218         ; Blitter Q8.8 vertical step
CB_SPR_SCR_USTEP        = $B21A         ; Blitter signed Q8.8 horizontal step
CB_SPR_SCR_SRC_ADDR     = $B21C         ; Blitter 16-bit ROM base addr
CB_SPR_SCR_SRC_W        = $B21E         ; Blitter source row stride (texels/bytes)
CB_SPR_SCR_SRC_H_M1     = $B220         ; Blitter (src_h - 1) row clamp bound
CB_SPR_SCR_PAIR_CNT     = $B222         ; Blitter remaining (2N, 2N+1) row pairs
CB_SPR_SCR_FLAGS        = $B224         ; Blitter CbSpriteCmd::flags
CB_SPR_SCR_TRAIL        = $B226         ; Blitter trailing even scanline flag (0/1)
CB_SPR_SCR_Y0           = $B228         ; Blitter clipped inclusive top scanline
CB_SPR_SCR_Y1           = $B22A         ; Blitter clipped exclusive bottom scanline
CB_SPR_SCR_LX0          = $B22C         ; Blitter clipped inclusive left logical X

CB_SPR_SCR_MASK_W       = $B22E         ; Ferrari mask width_bytes
CB_SPR_SCR_MASK_H       = $B230         ; Ferrari mask remaining GSU rows
CB_SPR_SCR_MASK_STARTX  = $B232         ; Ferrari mask row start GSU X (even)
CB_SPR_SCR_MASK_STEPX   = $B234         ; Ferrari mask logical-pair X step (+2/-2)

; Pass 1 Conditional OBJ Vehicle Silhouette Punch Proxy Nodes ($70:B240..$70:B27F, 8 x 8 B)
;   +0: next_ptr (OT intrusive link)
;   +2: veh_cmd_ptr ($F000 + i*32)
;   +4: col_mask_lo (16-bit dirty column overlap mask cols 0..15)
;   +6: col_mask_hi (16-bit dirty column overlap mask cols 16..31)
CB_OBJ_PUNCH_NODES      = $B240
CB_OBJ_PUNCH_STRIDE     = 8

; Fast Bank $70 ZP scratch ($70:0000..$70:0034, ephemeral after cb_road_render_frame)
CB_SPR_ZP_VFP           = $0000
CB_SPR_ZP_VSTEP         = $0002
CB_SPR_ZP_USTEP         = $0004
CB_SPR_ZP_SRC_ADDR      = $0006
CB_SPR_ZP_SRC_W         = $0008
CB_SPR_ZP_SRC_H_M1      = $000A
CB_SPR_ZP_PAIR_CNT      = $000C
CB_SPR_ZP_FLAGS         = $000E
CB_SPR_ZP_TRAIL         = $0010
CB_SPR_ZP_Y0            = $0012
CB_SPR_ZP_Y1            = $0014
CB_SPR_ZP_LX0           = $0016
CB_SPR_ZP_PREV_VINT     = $0018
CB_SPR_ZP_PREV_RPTR     = $001A
CB_SPR_ZP_TMP0          = $001C
CB_SPR_ZP_TMP1          = $001E
CB_SPR_ZP_DIRTY_LO      = $0020
CB_SPR_ZP_DIRTY_HI      = $0022
CB_SPR_ZP_BLIT_CNT      = $0024
CB_SPR_ZP_SRC_BANK      = $0026
CB_SPR_ZP_SCREEN_X      = $0028
CB_SPR_ZP_DST_W         = $002A
CB_SPR_ZP_LX1           = $002C
CB_SPR_ZP_SPLIT_V       = $002E         ; 1-shot trunk switch row ($FFFF = disabled)
CB_SPR_ZP_TRUNK_UFP     = $0030         ; Precomputed trunk u_fp_start
CB_SPR_ZP_TRUNK_GX      = $0032         ; Precomputed trunk gx_start (2 * trunk_lx0)
CB_SPR_ZP_TRUNK_W       = $0034         ; Precomputed trunk width (0 = clipped -> early exit!)

; Per-column max bottom Y (32 bytes at $70:0040..$005F, disjoint from proj which finishes first)
; Enables exact 1-scanline 2D overlap culling for OBJ vehicle & Ferrari cutout punches!
CB_SPR_COL_MAX_Y        = $0040         ; 32 bytes: max clipped y1 (0..176) drawn in cols 0..31

; Active BG1 top clip scanline (preserves top 3 tile rows Y=0..23 for BG3 HUD)
CB_SPR_TOP_CLIP_Y       = 24
CB_SPR_TOP_CLIP_GY      = 12

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; cb_sprite_init_dirty_if_needed
; Initializes per-buffer prev_dirty_lo[0..1] and prev_dirty_hi[0..1] to $FFFF
; when sentinel at $70:B208 != $CB52 so the first render on each back-buffer
; clears all 32 visible columns cleanly.
; In:       None (sets RAMBR = $00)
; Out:      $70:B200..$70:B209 initialized if needed
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_init_dirty_if_needed
        register ptr

        ibt     r0, #$00
        ramb

        lm      r0, (CB_SPR_PREV_SENTINEL)
        iwt     ptr, #CB_SPR_SENTINEL_MAGIC
        cmp     ptr
        beq     @sentinel_ok
        nop

        iwt     r0, #$FFFF
        sm      (CB_SPR_PREV_DIRTY_LO0), r0
        sm      (CB_SPR_PREV_DIRTY_LO1), r0
        sm      (CB_SPR_PREV_DIRTY_HI0), r0
        sm      (CB_SPR_PREV_DIRTY_HI1), r0
        sm      (CB_SPR_PREV_SENTINEL), ptr

        ; Cold-init per-column prev_max_y[0..1][0..31] = 176 ($B0) so first clear zeroes all 8 tiles
        iwt     r0, #$B0B0
        iwt     ptr, #CB_SPR_PREV_MAXY0
        ibt     r12, #32                        ; 32 words = 64 bytes (FB0 + FB1)
        move    r13, r15
        stw     (ptr)
        inc     ptr
        loop
        inc     ptr

@sentinel_ok:
        return
endfunction

; O(1) 16-bit column bitmask LUTs in GSUCODE (Bank $03)
_cb_col_mask_ge:
        .word $FFFF, $FFFE, $FFFC, $FFF8, $FFF0, $FFE0, $FFC0, $FF80
        .word $FF00, $FE00, $FC00, $F800, $F000, $E000, $C000, $8000
_cb_col_mask_le:
        .word $0001, $0003, $0007, $000F, $001F, $003F, $007F, $00FF
        .word $01FF, $03FF, $07FF, $0FFF, $1FFF, $3FFF, $7FFF, $FFFF

; ------------------------------------------------------------------------------
; cb_sprite_mark_dirty_cols
; O(1) bitmask union marking columns [cx_first .. cx_last] (0..31) in
; CB_SPR_CUR_DIRTY_LO (cols 0..15) and CB_SPR_CUR_DIRTY_HI (cols 16..31).
; In:       cx_first (0..31), cx_last (0..31)
; Out:      CB_SPR_CUR_DIRTY_LO / CB_SPR_CUR_DIRTY_HI updated
; Clobbers: r0, r14, allocated registers, flags (sets ROMBR = CB_GSU_PBR)
; ------------------------------------------------------------------------------
function cb_sprite_mark_dirty_cols cx_first, cx_last
        register m_ge, m_le, cur, tmp

        ibt     r0, #CB_GSU_PBR
        romb

        ; Load _cb_col_mask_ge[cx_first & 15] -> m_ge
        from    cx_first
        and     #15
        add     r0
        iwt     tmp, #.loword(_cb_col_mask_ge)
        to      r14
        add     tmp
        to      m_ge
        getb
        inc     r14
        with    m_ge
        getbh

        ; Load _cb_col_mask_le[cx_last & 15] -> m_le
        from    cx_last
        and     #15
        add     r0
        iwt     tmp, #.loword(_cb_col_mask_le)
        to      r14
        add     tmp
        to      m_le
        getb
        inc     r14
        with    m_le
        getbh

        ibt     tmp, #16
        from    cx_last
        cmp     tmp
        bge     @mark_has_hi
        nop

        ; Case 1: both cx_first, cx_last in 0..15 (lo word only)
        from    m_ge
        and     m_le
        lm      cur, (CB_SPR_CUR_DIRTY_LO)
        or      cur
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        return

@mark_has_hi:
        from    cx_first
        cmp     tmp
        bge     @mark_hi_only
        nop

        ; Case 3: spans lo (cx_first..15) and hi (16..cx_last)
        lm      cur, (CB_SPR_CUR_DIRTY_LO)
        from    cur
        or      m_ge
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        lm      cur, (CB_SPR_CUR_DIRTY_HI)
        from    cur
        or      m_le
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        return

@mark_hi_only:
        ; Case 2: both cx_first, cx_last in 16..31 (hi word only)
        from    m_ge
        and     m_le
        lm      cur, (CB_SPR_CUR_DIRTY_HI)
        or      cur
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_popcount32
; Counts set bits across a 32-bit column mask (mask_lo, mask_hi).
; In:       mask_lo, mask_hi = 32-bit column mask
; Out:      bit_cnt = total set bits (0..32)
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_popcount32 mask_lo, mask_hi : bit_cnt
        ibt     bit_cnt, #0

        ibt     r12, #16
        cache
        move    r13, r15
        with    mask_lo
        lsr
        with    bit_cnt
        adc     #0
        loop
        nop

        ibt     r12, #16
        move    r13, r15
        with    mask_hi
        lsr
        with    bit_cnt
        adc     #0
        loop
        nop

        return  bit_cnt
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_clear_fb
; Clears ONLY the visible bytes of columns marked in prev_dirty[back_buf] inside
; the active back-buffer (0 -> $70:2000, 1 -> $70:6000) using a single 512B-cached
; leaf loop. Preserves prev_dirty[back_buf] so cb_sprite_render_frame can OR
; prev_dirty[back_buf] | cur_dirty into CB_OUT.
; In:       CannonballSceneDesc::back_buf at $70:0206
; Out:      Dirty columns in active FB zeroed; prev_dirty[back_buf] preserved
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_clear_fb
        register fb_base, out_base, mask_lo, mask_hi, dirty_cnt, ptr
        register maxy_ptr, col_ptr, stride, half_cnt, col_cnt, cap_t, wr_ptr

        call    cb_sprite_init_dirty_if_needed

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @use_fb1
        nop

        iwt     fb_base, #CB_SRAM_FB0_OFF
        lm      mask_lo, (CB_SPR_PREV_DIRTY_LO0)
        lm      mask_hi, (CB_SPR_PREV_DIRTY_HI0)
        iwt     out_base, #CB_SRAM_OUT0_OFF
        bra     @have_buf
        nop

@use_fb1:
        iwt     fb_base, #CB_SRAM_FB1_OFF
        lm      mask_lo, (CB_SPR_PREV_DIRTY_LO1)
        lm      mask_hi, (CB_SPR_PREV_DIRTY_HI1)
        iwt     out_base, #CB_SRAM_OUT1_OFF

@have_buf:
        ; Write prev_lo / prev_hi, popcount, and frame_id to CB_OUT[back_buf]
        ; BEFORE entering the 512B-cached leaf loop
        iwt     ptr, #CB_OUT_DIRTY_LO_OFF
        with    ptr
        add     out_base
        from    mask_lo
        stw     (ptr)
        inc     ptr
        inc     ptr
        from    mask_hi
        stw     (ptr)

        call    cb_sprite_popcount32 mask_lo, mask_hi : dirty_cnt

        iwt     ptr, #CB_OUT_DIRTY_CNT_OFF
        with    ptr
        add     out_base
        from    dirty_cnt
        stw     (ptr)

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::frame_id)
        iwt     ptr, #CB_OUT_FRAME_ID_OFF
        with    ptr
        add     out_base
        stw     (ptr)

        ; Reload masks, fb_base + $0020, and &prev_max_y[back_buf][0]
        ; In 2x1 HDMA Mosaic mode each 8x8 tile covers 16 screen scanlines (8 GSU rows):
        ;   - Tile 0 ($0000..$001F): Y = 0..15  (permanently under BG3 HUD -> always 0)
        ;   - Tiles 1..10 ($0020..$015F): Y = 16..175 (covers ALL visible Y = 24..175!)
        iwt     maxy_ptr, #CB_SPR_PREV_MAXY0
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        beq     @clr_my0
        nop
        iwt     maxy_ptr, #CB_SPR_PREV_MAXY1
@clr_my0:
        iwt     ptr, #CB_OUT_DIRTY_LO_OFF
        with    ptr
        add     out_base
        to      mask_lo
        ldw     (ptr)
        inc     ptr
        inc     ptr
        to      mask_hi
        ldw     (ptr)
        iwt     r0, #$0020
        from    fb_base
        to      col_ptr
        add     r0

        ; Single 512B-cached adaptive differential column clear leaf loop (4x unrolled!)
        ; Clears Tiles 1 .. ((prev_max_y[col]-1) >> 4) (0..10 tiles = 0..320 B) per dirty column!
        iwt     stride, #CB_COL_GSU_STRIDE
        ibt     half_cnt, #2

        cache
@clr_half_loop:
        ibt     col_cnt, #16
@clr_col_loop:
        with    mask_lo
        lsr
        bcc     @clr_skip_col
        nop

        ; Adaptive tile count = clamp((prev_max_y[col] - 1) >> 4, 0, 10)
        ldb     (maxy_ptr)
        moves   r0, r0
        beq     @clr_skip_col
        nop
        dec     r0
        lsr
        lsr
        lsr
        lsr
        beq     @clr_skip_col
        nop
        ibt     cap_t, #10
        cmp     cap_t
        blt     @clr_t_ok
        nop
        move    r0, cap_t
@clr_t_ok:
        add     r0
        add     r0                              ; r0 = tiles * 4 (4..40 iters x 4 words = 16..160 words)
        move    r12, r0
        move    wr_ptr, col_ptr
        ibt     r0, #0
        move    r13, r15
        stw     (wr_ptr)
        inc     wr_ptr
        inc     wr_ptr
        stw     (wr_ptr)
        inc     wr_ptr
        inc     wr_ptr
        stw     (wr_ptr)
        inc     wr_ptr
        inc     wr_ptr
        stw     (wr_ptr)
        inc     wr_ptr
        loop
        inc     wr_ptr

@clr_skip_col:
        inc     maxy_ptr
        with    col_ptr
        add     stride
        dec     col_cnt
        bne     @clr_col_loop
        nop

        move    mask_lo, mask_hi
        dec     half_cnt
        bne     @clr_half_loop
        nop

        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_ot_build
; Clears CB_SRAM_OT_HEAD_OFF ($70:A000..$70:A1FF, 256 words = 512 B) to 0 and
; inserts up to CB_MAX_SPRITES (128) enabled non-empty CbSpriteCmd nodes from
; cb_render_queue ($70:A200, 32 B stride) into ot_head[clamp(z_bucket, 0..255)]
; via O(1) head prepend (CbSpriteCmd::next_ptr).
; In:       CannonballSceneDesc::sprite_count at $70:020C, queue at $70:A200
; Out:      256 Z-bucket head pointers populated at $70:A000..$70:A1FF
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_ot_build
        register ptr, rem_cnt, cmd_ptr, aux_ptr, ot_base, stride, val_a, val_b
        register mask_lo, mask_hi

        ibt     r0, #$00
        ramb

        ; 1. Zero all 256 Z-bucket head pointers ($70:A000..$70:A1FF) & reset min/max bounds
        iwt     r0, #256
        sm      (CB_SPR_OT_MIN_BKT), r0
        ibt     r0, #<(-1)
        sm      (CB_SPR_OT_MAX_BKT), r0

        iwt     ptr, #CB_SRAM_OT_HEAD_OFF
        iwt     r12, #CB_OT_BUCKETS
        ibt     r0, #0
        cache
        move    r13, r15
        stw     (ptr)
        inc     ptr
        loop
        inc     ptr

        ; 2. Load and clamp sprite_count to [0 .. CB_MAX_SPRITES (128)]
        lm      rem_cnt, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count)
        moves   rem_cnt, rem_cnt
        bmi     @ot_skip_spr_tramp
        nop
        bne     @ot_has_spr
        nop
@ot_skip_spr_tramp:
        iwt     r15, #@ot_insert_obj_veh
        nop
@ot_has_spr:

        iwt     ptr, #CB_MAX_SPRITES
        from    rem_cnt
        cmp     ptr
        blt     @cnt_clamped
        nop
        move    rem_cnt, ptr
@cnt_clamped:

        ; 3. Walk cb_render_queue ($70:A200, stride 32 B) and prepend active nodes
        iwt     cmd_ptr, #CB_SRAM_QUEUE_OFF
        iwt     aux_ptr, #CB_SPR_FLAG_ENABLED
        iwt     ot_base, #CB_SRAM_OT_HEAD_OFF
        ibt     stride, #.sizeof(CbSpriteCmd)

@ot_ins_loop:
        ; Check flags (+24) & CB_SPR_FLAG_ENABLED ($0080)
        ibt     ptr, #CbSpriteCmd::flags
        with    ptr
        add     cmd_ptr
        ldw     (ptr)
        and     aux_ptr
        beq     @ot_skip_cmd
        nop

        ; Check dst_w (+8) > 0
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::dst_w
        ldw     (ptr)
        moves   r0, r0
        bmi     @ot_skip_cmd
        nop
        beq     @ot_skip_cmd
        nop

        ; Check dst_h (+10) > 0
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::dst_h
        ldw     (ptr)
        moves   r0, r0
        bmi     @ot_skip_cmd
        nop
        beq     @ot_skip_cmd
        nop

        ; Load and clamp z_bucket (+2) to [0 .. 255]
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::z_bucket
        to      val_a
        ldw     (ptr)
        moves   val_a, val_a
        bpl     @zb_nonneg
        nop
        ibt     val_a, #0
        bra     @zb_clamped
        nop
@zb_nonneg:
        from    val_a
        hib
        beq     @zb_clamped
        nop
        iwt     val_a, #255
@zb_clamped:
        ; Update OT min/max active bucket bounds for O(1) empty-pass skipping!
        lm      r0, (CB_SPR_OT_MIN_BKT)
        from    val_a
        cmp     r0
        bge     @zb_chk_max
        nop
        sm      (CB_SPR_OT_MIN_BKT), val_a
@zb_chk_max:
        lm      r0, (CB_SPR_OT_MAX_BKT)
        from    r0
        cmp     val_a
        bge     @zb_bounds_ok
        nop
        sm      (CB_SPR_OT_MAX_BKT), val_a
@zb_bounds_ok:

        ; Compute ot_slot = CB_SRAM_OT_HEAD_OFF + (z_bucket << 1) in val_b
        from    val_a
        add     val_a
        to      val_b
        add     ot_base

        ; Prepend cmd_ptr into ot_head[z_bucket]:
        ;   cmd->next_ptr (+0) = ot_head[z_bucket]
        ;   ot_head[z_bucket]  = cmd
        ldw     (val_b)
        stw     (cmd_ptr)
        from    cmd_ptr
        stw     (val_b)

@ot_skip_cmd:
        with    cmd_ptr
        add     stride
        dec     rem_cnt
        bne     @ot_ins_loop
        nop

@ot_insert_obj_veh:
        ; 4. Insert Pass 1 conditional BG1 silhouette punch proxy nodes for active
        ;    CbObjVehicleCmd entries ($70:F000, up to CB_MAX_OBJ_VEHICLES = 8)
        lm      rem_cnt, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count)
        moves   rem_cnt, rem_cnt
        bmi     @obj_done_tramp
        nop
        beq     @obj_done_tramp
        nop
        ibt     ptr, #CB_MAX_OBJ_VEHICLES
        from    rem_cnt
        cmp     ptr
        blt     @obj_cnt_ok
        nop
        move    rem_cnt, ptr
@obj_cnt_ok:
        iwt     cmd_ptr, #CB_SRAM_OBJ_QUEUE_OFF ; CbObjVehicleCmd ptr ($F000)
        iwt     aux_ptr, #CB_OBJ_PUNCH_NODES    ; proxy node ptr ($B240)
        bra     @obj_ins_loop
        nop

@obj_done_tramp:
        iwt     r15, #@ot_done
        nop
@obj_skip_tramp:
        iwt     r15, #@obj_skip_cmd
        nop

@obj_ins_loop:
        ; Check flags (+20) & CB_SPR_FLAG_ENABLED ($0080)
        ibt     ptr, #CbObjVehicleCmd::flags
        with    ptr
        add     cmd_ptr
        ldw     (ptr)
        iwt     val_a, #CB_SPR_FLAG_ENABLED
        and     val_a
        beq     @obj_skip_tramp
        nop

        ; Validate punch_lw (+28) > 0 and dst_h (+6) > 0
        ibt     ptr, #CbObjVehicleCmd::punch_lw
        with    ptr
        add     cmd_ptr
        to      val_b
        ldw     (ptr)                           ; val_b = punch_lw
        moves   val_b, val_b
        bmi     @obj_skip_tramp
        nop
        beq     @obj_skip_tramp
        nop

        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::dst_h
        ldw     (ptr)
        moves   r0, r0
        bmi     @obj_skip_tramp
        nop
        beq     @obj_skip_tramp
        nop

        ; Clip horizontal logical span [screen_lx .. screen_lx + punch_lw) to [0..128)
        ibt     ptr, #CbObjVehicleCmd::screen_lx
        with    ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)                           ; val_a = screen_lx
        with    val_b
        add     val_a                           ; val_b = lx1_excl = screen_lx + punch_lw
        moves   val_a, val_a
        bpl     @obj_lx0_ok
        nop
        ibt     val_a, #0
@obj_lx0_ok:
        iwt     ptr, #CB_LOGICAL_W
        from    val_b
        cmp     ptr
        blt     @obj_lx1_ok
        nop
        move    val_b, ptr
@obj_lx1_ok:
        from    val_a
        cmp     val_b
        bge     @obj_skip_tramp
        nop

        ; Compute 32-bit column overlap bitmask for [lx0>>2 .. (lx1-1)>>2] -> (mask_lo, mask_hi)
        move    ptr, val_a
        with    ptr
        lsr
        with    ptr
        lsr                                     ; ptr = cx_first (0..31)
        from    val_b
        to      val_a
        sub     #1
        with    val_a
        lsr
        with    val_a
        lsr                                     ; val_a = cx_last (0..31)

        ibt     val_b, #1
        from    ptr
        and     #15
        beq     @obj_bit_ok
        nop
        move    r12, r0
        move    r13, r15
        with    val_b
        add     val_b
        loop
        nop
@obj_bit_ok:
        ibt     mask_lo, #0
        ibt     mask_hi, #0
        ibt     ot_base, #16
@obj_mask_loop:
        from    ptr
        cmp     ot_base
        bge     @obj_m_hi
        nop
        with    mask_lo
        or      val_b
        bra     @obj_m_next
        nop
@obj_m_hi:
        with    mask_hi
        or      val_b
@obj_m_next:
        from    ptr
        cmp     val_a
        bge     @obj_mask_done
        nop
        inc     ptr
        with    val_b
        add     val_b
        bne     @obj_mask_loop
        nop
        ibt     val_b, #1
        bra     @obj_mask_loop
        nop
@obj_mask_done:

        ; Populate proxy node at aux_ptr: +2=veh_cmd_ptr, +4=col_mask_lo, +6=col_mask_hi
        from    aux_ptr
        to      ptr
        add     #2
        from    cmd_ptr
        stw     (ptr)
        inc     ptr
        inc     ptr
        from    mask_lo
        stw     (ptr)
        inc     ptr
        inc     ptr
        from    mask_hi
        stw     (ptr)

        ; Load & clamp z_bucket (+22) to [0..255] and prepend proxy node aux_ptr into ot_head
        ibt     ptr, #CbObjVehicleCmd::z_bucket
        with    ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)
        moves   val_a, val_a
        bpl     @obj_zb_pos
        nop
        ibt     val_a, #0
        bra     @obj_zb_ok
        nop
@obj_zb_pos:
        from    val_a
        hib
        beq     @obj_zb_ok
        nop
        iwt     val_a, #255
@obj_zb_ok:
        lm      r0, (CB_SPR_OT_MIN_BKT)
        from    val_a
        cmp     r0
        bge     @ozb_chk_max
        nop
        sm      (CB_SPR_OT_MIN_BKT), val_a
@ozb_chk_max:
        lm      r0, (CB_SPR_OT_MAX_BKT)
        from    r0
        cmp     val_a
        bge     @ozb_bounds_ok
        nop
        sm      (CB_SPR_OT_MAX_BKT), val_a
@ozb_bounds_ok:
        iwt     ot_base, #CB_SRAM_OT_HEAD_OFF
        from    val_a
        add     val_a
        to      val_b
        add     ot_base
        ldw     (val_b)
        stw     (aux_ptr)                       ; proxy->next_ptr = ot_head[z_bucket]
        from    aux_ptr
        stw     (val_b)                         ; ot_head[z_bucket] = proxy

@obj_skip_cmd:
        ibt     r0, #.sizeof(CbObjVehicleCmd)
        with    cmd_ptr
        add     r0
        with    aux_ptr
        add     #CB_OBJ_PUNCH_STRIDE
        dec     rem_cnt
        beq     @ot_done
        nop
        iwt     r15, #@obj_ins_loop
        nop

@ot_done:
        return
endfunction

.endif ; __CB_SPRITE_OT_I__
