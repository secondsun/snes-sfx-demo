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

; Frame-local accumulators & scratch words
CB_SPR_CUR_DIRTY_LO     = $B20A         ; Current frame touched cols  0..15
CB_SPR_CUR_DIRTY_HI     = $B20C         ; Current frame touched cols 16..31
CB_SPR_BLIT_COUNT       = $B20E         ; Number of sprites blitted this frame

CB_SPR_OT_BUCKET_CUR    = $B210         ; Current Z-bucket index during OT walk
CB_SPR_OT_BUCKET_END    = $B212         ; End Z-bucket bound during OT walk
CB_SPR_OT_NODE_NEXT     = $B214         ; Saved CbSpriteCmd::next_ptr during walk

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

@sentinel_ok:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_mark_dirty_cols
; Marks columns [cx_first .. cx_last] (0 <= cx_first <= cx_last <= 31) in
; CB_SPR_CUR_DIRTY_LO (cols 0..15) and CB_SPR_CUR_DIRTY_HI (cols 16..31).
; In:       r1 = cx_first (0..31), r2 = cx_last (0..31)
; Out:      CB_SPR_CUR_DIRTY_LO / CB_SPR_CUR_DIRTY_HI updated
; Clobbers: r0..r6, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_sprite_mark_dirty_cols
        ; Compute initial bit_mask = 1 << (cx_first & 15) in r3
        ibt     r3, #1
        from    r1
        and     #15
        beq     @bit_ready
        nop
        move    r12, r0
        move    r13, r15
        with    r3
        add     r3
        loop
        nop

@bit_ready:
        lm      r4, (CB_SPR_CUR_DIRTY_LO)
        lm      r5, (CB_SPR_CUR_DIRTY_HI)
        ibt     r6, #16

@mark_loop:
        from    r1
        cmp     r6
        bge     @mark_hi
        nop
        with    r4
        or      r3
        bra     @mark_next
        nop

@mark_hi:
        with    r5
        or      r3

@mark_next:
        from    r1
        cmp     r2
        bge     @mark_done
        nop
        inc     r1
        from    r3
        to      r3
        add     r3
        bne     @mark_loop
        nop
        ibt     r3, #1
        bra     @mark_loop
        nop

@mark_done:
        sm      (CB_SPR_CUR_DIRTY_LO), r4
        sm      (CB_SPR_CUR_DIRTY_HI), r5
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

        ; Reload masks (r2 = prev_lo, r3 = prev_hi) and fb_base (r1)
        iwt     r4, #CB_OUT_DIRTY_LO_OFF
        with    r4
        add     r9
        to      r2
        ldw     (r4)
        inc     r4
        inc     r4
        to      r3
        ldw     (r4)
        move    r1, r8

        ; Single 512B-cached differential column clear leaf loop
        iwt     r4, #CB_COL_GSU_STRIDE
        iwt     r6, #CB_COL_VRAM_WORDS
        ibt     r7, #2

        cache
@clr_half_loop:
        ibt     r5, #16
@clr_col_loop:
        with    r2
        lsr
        bcc     @clr_skip_col
        nop

        ; Clear 192 words (384 B) of this dirty column
        move    r8, r1
        move    r12, r6
        ibt     r0, #0
        move    r13, r15
        stw     (r8)
        inc     r8
        loop
        inc     r8

@clr_skip_col:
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

        ; 1. Zero all 256 Z-bucket head pointers ($70:A000..$70:A1FF)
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
        bmi     @ot_done
        nop
        beq     @ot_done
        nop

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

@ot_done:
        return
endfunction

.endif ; __CB_SPRITE_OT_I__
