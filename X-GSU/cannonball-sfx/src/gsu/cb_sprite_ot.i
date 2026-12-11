; ==============================================================================
; cb_sprite_ot.i — Differential Dirty-Column FB Clear & 256-Bucket Z-Radix OT
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with RAMBR = $70 (0 spills under --Werror).
;
; Responsibilities:
;   1. Per-buffer previous dirty-column state at $70:B200..$70:B209 (sentinel
;      $CB52 at $70:B208 initializes both buffers to $FFFFFFFF on first render).
;   2. cb_sprite_clear_fb: 512B-cached leaf loop clearing ONLY the 384 visible
;      bytes (12 tiles = 192 words) of columns marked in prev_dirty[back_buf],
;      preserving prev_dirty[back_buf] to OR with cur_dirty for zero-ghosting
;      differential VBlank DMA.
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

; Fast Bank $70 ZP scratch ($70:0000..$70:001E, ephemeral after cb_road_render_frame)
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
; Clobbers: r0, r1, flags
; ------------------------------------------------------------------------------
function cb_sprite_init_dirty_if_needed
        ibt     r0, #$00
        ramb

        lm      r0, (CB_SPR_PREV_SENTINEL)
        iwt     r1, #CB_SPR_SENTINEL_MAGIC
        cmp     r1
        beq     @sentinel_ok
        nop

        iwt     r0, #$FFFF
        sm      (CB_SPR_PREV_DIRTY_LO0), r0
        sm      (CB_SPR_PREV_DIRTY_LO1), r0
        sm      (CB_SPR_PREV_DIRTY_HI0), r0
        sm      (CB_SPR_PREV_DIRTY_HI1), r0
        sm      (CB_SPR_PREV_SENTINEL), r1

        ; Cold-init per-column prev_max_y[0..1][0..31] = 176 ($B0) so first clear zeroes all 8 tiles
        iwt     r0, #$B0B0
        iwt     r1, #CB_SPR_PREV_MAXY0
        ibt     r12, #32                        ; 32 words = 64 bytes (FB0 + FB1)
        move    r13, r15
        stw     (r1)
        inc     r1
        loop
        inc     r1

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
; In:       r1 = cx_first (0..31), r2 = cx_last (0..31)
; Out:      CB_SPR_CUR_DIRTY_LO / CB_SPR_CUR_DIRTY_HI updated
; Clobbers: r0..r6, r14, flags (sets ROMBR = CB_GSU_PBR)
; ------------------------------------------------------------------------------
function cb_sprite_mark_dirty_cols
        ibt     r0, #CB_GSU_PBR
        romb

        ; Load _cb_col_mask_ge[cx_first & 15] -> r3
        from    r1
        and     #15
        add     r0
        iwt     r6, #.loword(_cb_col_mask_ge)
        to      r14
        add     r6
        to      r3
        getb
        inc     r14
        with    r3
        getbh

        ; Load _cb_col_mask_le[cx_last & 15] -> r4
        from    r2
        and     #15
        add     r0
        iwt     r6, #.loword(_cb_col_mask_le)
        to      r14
        add     r6
        to      r4
        getb
        inc     r14
        with    r4
        getbh

        ibt     r6, #16
        from    r2
        cmp     r6
        bge     @mark_has_hi
        nop

        ; Case 1: both cx_first, cx_last in 0..15 (lo word only)
        from    r3
        and     r4
        lm      r5, (CB_SPR_CUR_DIRTY_LO)
        or      r5
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        return

@mark_has_hi:
        from    r1
        cmp     r6
        bge     @mark_hi_only
        nop

        ; Case 3: spans lo (cx_first..15) and hi (16..cx_last)
        lm      r5, (CB_SPR_CUR_DIRTY_LO)
        from    r5
        or      r3
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        lm      r5, (CB_SPR_CUR_DIRTY_HI)
        from    r5
        or      r4
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        return

@mark_hi_only:
        ; Case 2: both cx_first, cx_last in 16..31 (hi word only)
        from    r3
        and     r4
        lm      r5, (CB_SPR_CUR_DIRTY_HI)
        or      r5
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_popcount32
; Counts set bits across a 32-bit column mask (r1 = lo16, r2 = hi16).
; In:       r1 = mask_lo, r2 = mask_hi
; Out:      r3 = total set bits (0..32)
; Clobbers: r0..r3, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_sprite_popcount32
        ibt     r3, #0

        ibt     r12, #16
        move    r13, r15
        with    r1
        lsr
        with    r3
        adc     #0
        loop
        nop

        ibt     r12, #16
        move    r13, r15
        with    r2
        lsr
        with    r3
        adc     #0
        loop
        nop

        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_clear_fb
; Clears ONLY the visible 384 bytes (12 tiles = 192 words) of columns marked in
; prev_dirty[back_buf] inside the active back-buffer (0 -> $70:2000, 1 -> $70:6000)
; using a single 512B-cached leaf loop. Preserves prev_dirty[back_buf] so
; cb_sprite_render_frame can OR prev_dirty[back_buf] | cur_dirty into CB_OUT.
; Also mirrors prev_dirty[back_buf] into CB_OUT[back_buf] for standalone
; CB_CMD_CLEAR_FB invocations.
; In:       CannonballSceneDesc::back_buf at $70:0206
; Out:      Dirty columns in active FB zeroed; prev_dirty[back_buf] preserved
; Clobbers: r0..r9, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_sprite_clear_fb
        call    cb_sprite_init_dirty_if_needed

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @use_fb1
        nop

        iwt     r8, #CB_SRAM_FB0_OFF
        lm      r1, (CB_SPR_PREV_DIRTY_LO0)
        lm      r2, (CB_SPR_PREV_DIRTY_HI0)
        iwt     r9, #CB_SRAM_OUT0_OFF
        bra     @have_buf
        nop

@use_fb1:
        iwt     r8, #CB_SRAM_FB1_OFF
        lm      r1, (CB_SPR_PREV_DIRTY_LO1)
        lm      r2, (CB_SPR_PREV_DIRTY_HI1)
        iwt     r9, #CB_SRAM_OUT1_OFF

@have_buf:
        ; Write prev_lo / prev_hi, popcount, and frame_id to CB_OUT[back_buf]
        ; BEFORE entering the 512B-cached leaf loop
        iwt     r4, #CB_OUT_DIRTY_LO_OFF
        with    r4
        add     r9
        from    r1
        stw     (r4)
        inc     r4
        inc     r4
        from    r2
        stw     (r4)

        call    cb_sprite_popcount32

        iwt     r4, #CB_OUT_DIRTY_CNT_OFF
        with    r4
        add     r9
        from    r3
        stw     (r4)

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::frame_id)
        iwt     r4, #CB_OUT_FRAME_ID_OFF
        with    r4
        add     r9
        stw     (r4)

        ; Reload masks (r2 = prev_lo, r3 = prev_hi), fb_base + $0020 (r1), and &prev_max_y[back_buf][0] (r11)
        ; In 2x1 HDMA Mosaic mode each 8x8 tile covers 16 screen scanlines (8 GSU rows):
        ;   - Tile 0 ($0000..$001F): Y = 0..15  (permanently under BG3 HUD -> always 0)
        ;   - Tiles 1..10 ($0020..$015F): Y = 16..175 (covers ALL visible Y = 24..175!)
        iwt     r11, #CB_SPR_PREV_MAXY0
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        beq     @clr_my0
        nop
        iwt     r11, #CB_SPR_PREV_MAXY1
@clr_my0:
        iwt     r4, #CB_OUT_DIRTY_LO_OFF
        with    r4
        add     r9
        to      r2
        ldw     (r4)
        inc     r4
        inc     r4
        to      r3
        ldw     (r4)
        iwt     r0, #$0020
        from    r8
        to      r1
        add     r0

        ; Single 512B-cached adaptive differential column clear leaf loop (4x unrolled!)
        ; Clears Tiles 1 .. ((prev_max_y[col]-1) >> 4) (0..10 tiles = 0..320 B) per dirty column!
        iwt     r4, #CB_COL_GSU_STRIDE
        ibt     r7, #2

        cache
@clr_half_loop:
        ibt     r5, #16
@clr_col_loop:
        with    r2
        lsr
        bcc     @clr_skip_col
        nop

        ; Adaptive tile count = clamp((prev_max_y[col] - 1) >> 4, 0, 10)
        ldb     (r11)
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
        ibt     r6, #10
        cmp     r6
        blt     @clr_t_ok
        nop
        move    r0, r6
@clr_t_ok:
        add     r0
        add     r0                              ; r0 = tiles * 4 (4..40 iters x 4 words = 16..160 words)
        move    r12, r0
        move    r8, r1
        ibt     r0, #0
        move    r13, r15
        stw     (r8)
        inc     r8
        inc     r8
        stw     (r8)
        inc     r8
        inc     r8
        stw     (r8)
        inc     r8
        inc     r8
        stw     (r8)
        inc     r8
        loop
        inc     r8

@clr_skip_col:
        inc     r11
        from    r1
        to      r1
        add     r4
        dec     r5
        bne     @clr_col_loop
        nop

        move    r2, r3
        dec     r7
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
; Clobbers: r0..r9, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_sprite_ot_build
        ibt     r0, #$00
        ramb

        ; 1. Zero all 256 Z-bucket head pointers ($70:A000..$70:A1FF) & reset min/max bounds
        iwt     r0, #256
        sm      (CB_SPR_OT_MIN_BKT), r0
        ibt     r0, #<(-1)
        sm      (CB_SPR_OT_MAX_BKT), r0

        iwt     r1, #CB_SRAM_OT_HEAD_OFF
        iwt     r12, #CB_OT_BUCKETS
        ibt     r0, #0
        move    r13, r15
        stw     (r1)
        inc     r1
        loop
        inc     r1

        ; 2. Load and clamp sprite_count to [0 .. CB_MAX_SPRITES (128)]
        lm      r7, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count)
        moves   r7, r7
        bmi     @ot_skip_spr_tramp
        nop
        bne     @ot_has_spr
        nop
@ot_skip_spr_tramp:
        iwt     r15, #@ot_insert_obj_veh
        nop
@ot_has_spr:

        iwt     r1, #CB_MAX_SPRITES
        from    r7
        cmp     r1
        blt     @cnt_clamped
        nop
        move    r7, r1
@cnt_clamped:

        ; 3. Walk cb_render_queue ($70:A200, stride 32 B) and prepend active nodes
        iwt     r8, #CB_SRAM_QUEUE_OFF
        iwt     r9, #CB_SPR_FLAG_ENABLED
        iwt     r6, #CB_SRAM_OT_HEAD_OFF
        ibt     r5, #.sizeof(CbSpriteCmd)

@ot_ins_loop:
        ; Check flags (+24) & CB_SPR_FLAG_ENABLED ($0080)
        ibt     r1, #CbSpriteCmd::flags
        from    r1
        to      r1
        add     r8
        ldw     (r1)
        and     r9
        beq     @ot_skip_cmd
        nop

        ; Check dst_w (+8) > 0
        from    r8
        to      r1
        add     #CbSpriteCmd::dst_w
        ldw     (r1)
        moves   r0, r0
        bmi     @ot_skip_cmd
        nop
        beq     @ot_skip_cmd
        nop

        ; Check dst_h (+10) > 0
        from    r8
        to      r1
        add     #CbSpriteCmd::dst_h
        ldw     (r1)
        moves   r0, r0
        bmi     @ot_skip_cmd
        nop
        beq     @ot_skip_cmd
        nop

        ; Load and clamp z_bucket (+2) to [0 .. 255]
        from    r8
        to      r1
        add     #CbSpriteCmd::z_bucket
        to      r2
        ldw     (r1)
        moves   r2, r2
        bpl     @zb_nonneg
        nop
        ibt     r2, #0
        bra     @zb_clamped
        nop
@zb_nonneg:
        from    r2
        hib
        beq     @zb_clamped
        nop
        iwt     r2, #255
@zb_clamped:
        ; Update OT min/max active bucket bounds for O(1) empty-pass skipping!
        lm      r0, (CB_SPR_OT_MIN_BKT)
        from    r2
        cmp     r0
        bge     @zb_chk_max
        nop
        sm      (CB_SPR_OT_MIN_BKT), r2
@zb_chk_max:
        lm      r0, (CB_SPR_OT_MAX_BKT)
        from    r0
        cmp     r2
        bge     @zb_bounds_ok
        nop
        sm      (CB_SPR_OT_MAX_BKT), r2
@zb_bounds_ok:

        ; Compute ot_slot = CB_SRAM_OT_HEAD_OFF + (z_bucket << 1) in r3
        from    r2
        add     r2
        to      r3
        add     r6

        ; Prepend r8 into ot_head[z_bucket]:
        ;   cmd->next_ptr (+0) = ot_head[z_bucket]
        ;   ot_head[z_bucket]  = cmd
        ldw     (r3)
        stw     (r8)
        from    r8
        stw     (r3)

@ot_skip_cmd:
        from    r8
        to      r8
        add     r5
        dec     r7
        bne     @ot_ins_loop
        nop

@ot_insert_obj_veh:
        ; 4. Insert Pass 1 conditional BG1 silhouette punch proxy nodes for active
        ;    CbObjVehicleCmd entries ($70:F000, up to CB_MAX_OBJ_VEHICLES = 8)
        lm      r7, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count)
        moves   r7, r7
        bmi     @obj_done_tramp
        nop
        beq     @obj_done_tramp
        nop
        ibt     r1, #CB_MAX_OBJ_VEHICLES
        from    r7
        cmp     r1
        blt     @obj_cnt_ok
        nop
        move    r7, r1
@obj_cnt_ok:
        iwt     r8, #CB_SRAM_OBJ_QUEUE_OFF      ; r8 = CbObjVehicleCmd ptr ($F000)
        iwt     r9, #CB_OBJ_PUNCH_NODES         ; r9 = proxy node ptr ($B240)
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
        ibt     r1, #CbObjVehicleCmd::flags
        with    r1
        add     r8
        ldw     (r1)
        iwt     r2, #CB_SPR_FLAG_ENABLED
        and     r2
        beq     @obj_skip_tramp
        nop

        ; Validate punch_lw (+28) > 0 and dst_h (+6) > 0
        ibt     r1, #CbObjVehicleCmd::punch_lw
        with    r1
        add     r8
        to      r3
        ldw     (r1)                            ; r3 = punch_lw
        moves   r3, r3
        bmi     @obj_skip_tramp
        nop
        beq     @obj_skip_tramp
        nop

        from    r8
        to      r1
        add     #CbObjVehicleCmd::dst_h
        ldw     (r1)
        moves   r0, r0
        bmi     @obj_skip_tramp
        nop
        beq     @obj_skip_tramp
        nop

        ; Clip horizontal logical span [screen_lx .. screen_lx + punch_lw) to [0..128)
        ibt     r1, #CbObjVehicleCmd::screen_lx
        with    r1
        add     r8
        to      r2
        ldw     (r1)                            ; r2 = screen_lx
        from    r2
        to      r3
        add     r3                              ; r3 = lx1_excl = screen_lx + punch_lw
        moves   r2, r2
        bpl     @obj_lx0_ok
        nop
        ibt     r2, #0
@obj_lx0_ok:
        iwt     r1, #CB_LOGICAL_W
        from    r3
        cmp     r1
        blt     @obj_lx1_ok
        nop
        move    r3, r1
@obj_lx1_ok:
        from    r2
        cmp     r3
        bge     @obj_skip_tramp
        nop

        ; Compute 32-bit column overlap bitmask for [lx0>>2 .. (lx1-1)>>2] -> (r4=lo, r5=hi)
        move    r1, r2
        with    r1
        lsr
        with    r1
        lsr                                     ; r1 = cx_first (0..31)
        from    r3
        to      r2
        sub     #1
        with    r2
        lsr
        with    r2
        lsr                                     ; r2 = cx_last (0..31)

        ibt     r3, #1
        from    r1
        and     #15
        beq     @obj_bit_ok
        nop
        move    r12, r0
        move    r13, r15
        with    r3
        add     r3
        loop
        nop
@obj_bit_ok:
        ibt     r4, #0
        ibt     r5, #0
        ibt     r6, #16
@obj_mask_loop:
        from    r1
        cmp     r6
        bge     @obj_m_hi
        nop
        with    r4
        or      r3
        bra     @obj_m_next
        nop
@obj_m_hi:
        with    r5
        or      r3
@obj_m_next:
        from    r1
        cmp     r2
        bge     @obj_mask_done
        nop
        inc     r1
        with    r3
        add     r3
        bne     @obj_mask_loop
        nop
        ibt     r3, #1
        bra     @obj_mask_loop
        nop
@obj_mask_done:

        ; Populate proxy node at r9: +2=veh_cmd_ptr, +4=col_mask_lo, +6=col_mask_hi
        from    r9
        to      r1
        add     #2
        from    r8
        stw     (r1)
        inc     r1
        inc     r1
        from    r4
        stw     (r1)
        inc     r1
        inc     r1
        from    r5
        stw     (r1)

        ; Load & clamp z_bucket (+22) to [0..255] and prepend proxy node r9 into ot_head
        ibt     r1, #CbObjVehicleCmd::z_bucket
        with    r1
        add     r8
        to      r2
        ldw     (r1)
        moves   r2, r2
        bpl     @obj_zb_pos
        nop
        ibt     r2, #0
        bra     @obj_zb_ok
        nop
@obj_zb_pos:
        from    r2
        hib
        beq     @obj_zb_ok
        nop
        iwt     r2, #255
@obj_zb_ok:
        lm      r0, (CB_SPR_OT_MIN_BKT)
        from    r2
        cmp     r0
        bge     @ozb_chk_max
        nop
        sm      (CB_SPR_OT_MIN_BKT), r2
@ozb_chk_max:
        lm      r0, (CB_SPR_OT_MAX_BKT)
        from    r0
        cmp     r2
        bge     @ozb_bounds_ok
        nop
        sm      (CB_SPR_OT_MAX_BKT), r2
@ozb_bounds_ok:
        iwt     r6, #CB_SRAM_OT_HEAD_OFF
        from    r2
        add     r2
        to      r3
        add     r6
        ldw     (r3)
        stw     (r9)                            ; proxy->next_ptr = ot_head[z_bucket]
        from    r9
        stw     (r3)                            ; ot_head[z_bucket] = proxy

@obj_skip_cmd:
        ibt     r0, #.sizeof(CbObjVehicleCmd)
        with    r8
        add     r0
        with    r9
        add     #CB_OBJ_PUNCH_STRIDE
        dec     r7
        beq     @ot_done
        nop
        iwt     r15, #@obj_ins_loop
        nop

@ot_done:
        return
endfunction

.endif ; __CB_SPRITE_OT_I__
