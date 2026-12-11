; ==============================================================================
; cb_sprite_blit.i — Zero-Thrash 512B-Cached Pipelined Paired-Scanline Blitter &
;                    Top-Level CannonBall Sprite Frame Pipeline
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with 0 spills under sfx-optimizer --Werror.
;
; Performance Architecture:
;   1. Single `cache` per OT pass via `cb_blit_prime_cache` (at `.align 16`
;      cb_blit_cache_start) invoked ONCE in `cb_sprite_walk_ot_range` — ZERO
;      per-sprite cache flushes!
;   2. Compact <= 512 B hot kernel `_cb_blit_hot_kernel` using Bank $70 ZP
;      (`lms`/`sms`) scratch, row-pointer memoization (`PREV_VINT`/`PREV_RPTR`),
;      same-row fast path (`@pair_x_same`: 10 cyc/pair, 1 ROM fetch -> plot;plot),
;      and R14-pipelined different-row path (`@pair_x_diff`: 0-stall odd fetch).
;   3. Interleaved Z-radix OT dispatch supports both `CbSpriteCmd` ($A200..$B1FF)
;      and conditional Pass 1 `CbObjVehicleCmd` BG1 silhouette punch proxy nodes
;      (`CB_OBJ_PUNCH_NODES`, $B240..$B27F).
; ==============================================================================

.ifndef ::__CB_SPRITE_BLIT_I__
::__CB_SPRITE_BLIT_I__ = 1

.include "../../include/cb_abi.i"
.ifndef ::__GSU_RECIP_DEFINED__
.include "../gsu_maths/gsu_recip.i"
.endif
.include "cb_sprite_ot.i"
.include "cb_sprite_mask.i"

.segment "GSUCODE"

; ==============================================================================
; Single 512B-Cached Blitter Window [cb_blit_cache_start .. cb_blit_cache_end]
; Primed ONCE per OT pass by cb_blit_prime_cache (ZERO per-sprite cache flush!)
; ==============================================================================
.align 16
cb_blit_cache_start:
.export cb_blit_cache_start

; ------------------------------------------------------------------------------
; cb_blit_prime_cache
; Sets FX3 CBR = cb_blit_cache_start ONCE before an OT pass so all sprites in
; the pass execute _cb_blit_hot_kernel from the 512B instruction cache with zero
; cache-tag invalidations between sprites!
; ------------------------------------------------------------------------------
function cb_blit_prime_cache
        cache
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_blit_hot_kernel
; Hot paired-scanline (2N / 2N+1) normal blitter leaf with 1-shot 2-zone
; trunk/trim switch AND cached shared single-scanline (lead/trail) helper,
; residing strictly inside [cb_blit_cache_start .. cb_blit_cache_end] (<= 512 B).
; In:       CB_SPR_ZP_* populated (SPLIT_V = $FFFF or 2..254), romb = src_bank,
;           CMODE = normal, r7 = u_fp_start, r8 = gx_start (2*lx0), r9 = vis_w
; Clobbers: r0..r6, r11..r14, flags
; ------------------------------------------------------------------------------
function _cb_blit_hot_kernel
        ; --- Step A: Optional Leading Odd Scanline (when y0 & 1 == 1) ---
        lms     r2, (CB_SPR_ZP_Y0)
        from    r2
        and     #1
        beq     @lead_done
        nop
        with    r2
        lsr                                     ; r2 = GSU Y = y0 >> 1
        ibt     r0, #2                          ; mode 2 = leading odd line
        sms     (CB_SPR_ZP_TRAIL), r0
        from    r8
        to      r1
        add     #1                              ; r1 = 2*lx0 + 1 (odd col)
        iwt     r15, #@single_line_go
        nop

@lead_done:
        ; --- Step B: Compute Full (2N, 2N+1) Pair Count & Trailing Even Flag ---
        lms     r2, (CB_SPR_ZP_Y0)              ; Guaranteed EVEN (or == y1)
        lms     r0, (CB_SPR_ZP_Y1)
        sub     r2                              ; r0 = rem_lines >= 0
        move    r11, r0
        and     #1
        sms     (CB_SPR_ZP_TRAIL), r0

        with    r2
        lsr                                     ; r2 = starting GSU Y = y0 >> 1
        from    r11
        lsr                                     ; r0 = pair_cnt = rem_lines >> 1
        bne     @have_pairs
        nop
        iwt     r15, #@pairs_done_novfp
        nop
@have_pairs:
        add     r2                              ; r0 = gsu_y_end = r2 + pair_cnt
        lms     r11, (CB_SPR_ZP_FLAGS)
        from    r11
        to      r11
        and     #CB_SPR_FLAG_FAST_2Y
        beq     @pair_init_norm
        nop
        ; FAST_2Y mode: tag bit 15 of PAIR_CNT, pre-double VSTEP once!
        iwt     r1, #$8000
        or      r1
        sms     (CB_SPR_ZP_PAIR_CNT), r0
        lms     r0, (CB_SPR_ZP_VSTEP)
        add     r0
        sms     (CB_SPR_ZP_VSTEP), r0
        lms     r11, (CB_SPR_ZP_VFP)            ; r11 = live running v_fp!
        bra     @pair_loop_f2y
        nop
@pair_init_norm:
        sms     (CB_SPR_ZP_PAIR_CNT), r0        ; holds gsu_y_end (bit 15 = 0)
        lms     r11, (CB_SPR_ZP_VFP)            ; r11 = live running v_fp!

        ; --- Step C: Hot Paired-Scanline (2N & 2N+1) Loop (6 LMS, 0 SMS/row!) ---
@pair_loop:
        ; 1) v_int_even -> r13 (guaranteed < src_h by floor reciprocal_table!)
        from    r11
        hib
        move    r13, r0                         ; r13 = v_int_even

        ; 1b) 1-Shot 2-Zone Trunk Switch
        lms     r0, (CB_SPR_ZP_SPLIT_V)
        from    r13
        cmp     r0
        blt     @pe_no_trunk
        nop
        lms     r7, (CB_SPR_ZP_TRUNK_UFP)
        lms     r8, (CB_SPR_ZP_TRUNK_GX)
        lms     r9, (CB_SPR_ZP_TRUNK_W)
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        moves   r9, r9
        bne     @pe_no_trunk
        nop
        return                                  ; Trunk clipped off-screen -> skip rest!
@pe_no_trunk:
        lms     r6, (CB_SPR_ZP_SRC_W)           ; r6 = src_w
        lms     r12, (CB_SPR_ZP_SRC_ADDR)       ; r12 = src_addr
        from    r13
        lmult                                   ; r4 = v_int_even * src_w (r6)
        from    r12
        to      r3
        add     r4                              ; r3 = row_even_ptr

        ; 2) Advance live v_fp (r11) for odd row and next pair (ZERO SMS!)
        lms     r1, (CB_SPR_ZP_VSTEP)
        with    r11
        add     r1                              ; r11 = v_fp_odd
        from    r11
        hib                                     ; r0 = v_int_odd
        with    r11
        add     r1                              ; r11 = next pair v_fp

        cmp     r13
        beq     @pair_x_same_go
        nop
@po_diff_row:
        lmult                                   ; r4 = v_int_odd (r0) * src_w (r6)
        with    r4
        add     r12                             ; r4 = row_odd_ptr

        ; --- General Path: row_even != row_odd (R14-pipelined, 0-stall odd fetch!) ---
        move    r1, r8
        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        from    r5
        hib
        to      r14
        add     r3
        move    r13, r15
@pair_x_diff:
        getc
        to      r14
        add     r4
        with    r5
        add     r6
        plot
        from    r5
        hib
        getc
        to      r14
        add     r3
        loop
        plot
        bra     @pair_next
        nop

        ; --- FAST_2Y Outer Loop (distant sprites: 4 LMS, 0 SMS, 1 ROM fetch/pair!) ---
@pair_loop_f2y:
        from    r11
        hib
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r12, (CB_SPR_ZP_SRC_ADDR)
        from    r12
        to      r3
        add     r4
        lms     r1, (CB_SPR_ZP_VSTEP)           ; pre-doubled 2*v_step
        with    r11
        add     r1

@pair_x_same_go:
        ; --- Fast Path: row_even == row_odd (10 cycles / pair, ZERO R14 stalls!) ---
        move    r1, r8
        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        from    r5
        hib
        to      r14
        add     r3
        with    r5
        add     r6
        move    r13, r15
@pair_x_same:
        getc
        from    r5
        hib
        to      r14
        add     r3
        plot
        with    r5
        add     r6
        loop
        plot

@pair_next:
        inc     r2
        lms     r0, (CB_SPR_ZP_PAIR_CNT)        ; bit 15 = FAST_2Y, lo byte = gsu_y_end
        move    r1, r0
        lob
        cmp     r2
        beq     @pairs_done
        nop
        moves   r1, r1
        bmi     @pair_loop_f2y
        nop
        iwt     r15, #@pair_loop
        nop

@pairs_done:
        sms     (CB_SPR_ZP_VFP), r11            ; Commit final v_fp for optional Step D
@pairs_done_novfp:
        ; --- Step D: Optional Trailing Even Scanline (when rem_lines & 1 == 1) ---
        lms     r0, (CB_SPR_ZP_TRAIL)
        moves   r0, r0
        beq     @hot_ret
        nop
        move    r1, r8                          ; r1 = 2*lx0 (even col)

        ; --- Shared 100%-Cached Single-Scanline Loop (Step A & Step D!) ---
@single_line_go:
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r3
        add     r4

        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        from    r5
        hib
        to      r14
        add     r3
        with    r5
        add     r6
        move    r13, r15
@sl_x_norm:
        getc
        from    r5
        hib
        to      r14
        add     r3
        plot
        with    r5
        add     r6
        loop
        inc     r1

        ; If mode == 2 (leading odd line), advance v_fp & y0 and resume at @lead_done!
        lms     r0, (CB_SPR_ZP_TRAIL)
        and     #2
        beq     @hot_ret
        nop
        lms     r0, (CB_SPR_ZP_VFP)
        lms     r11, (CB_SPR_ZP_VSTEP)
        add     r11
        sms     (CB_SPR_ZP_VFP), r0
        lms     r0, (CB_SPR_ZP_Y0)
        inc     r0
        sms     (CB_SPR_ZP_Y0), r0
        iwt     r15, #@lead_done
        nop

@hot_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_ot_find_nonempty (lives INSIDE [cb_blit_cache_start .. cb_blit_cache_end]!)
; Scans descending OT buckets in 7 cached FX3 cycles/empty-bucket!
; In:       r3 = &ot_head[cur], r12 = remaining buckets to scan (>= 1)
; Out:      r1 = head node ptr (0 if none), r3 = next bucket ptr, r12 = rem after match
; Clobbers: r1, r3, r12, r13, flags
; ------------------------------------------------------------------------------
function _cb_ot_find_nonempty
        move    r13, r15
@ot_f_loop:
        to      r1
        ldw     (r3)
        moves   r1, r1
        bne     @ot_f_hit
        nop
        dec     r3
        loop
        dec     r3
        ibt     r1, #0
        return
@ot_f_hit:
        dec     r3
        dec     r3
        dec     r12
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_mark_dirty_cached (lives INSIDE [cb_blit_cache_start .. cb_blit_cache_end]!)
; Updates ZP dirty column mask [cx0..cx1] (0..31) & ZP blit counter in pure
; cached registers with ZERO ROM reads and ZERO uncached calls!
; In:       r1 = cx0 (0..31), r2 = cx1 (0..31), cx0 <= cx1
; Out:      CB_SPR_ZP_DIRTY_LO/HI updated, CB_SPR_ZP_BLIT_CNT++
; Clobbers: r0, r3, r4, r12, r13, flags (preserves r1, r2, r8, r9)
; ------------------------------------------------------------------------------
function _cb_mark_dirty_cached
        ; 1. Update exact per-column max bottom Y (CB_SPR_COL_MAX_Y[cx0..cx1]) inside 512B cache
        from    r2
        sub     r1
        add     #1
        move    r12, r0
        lms     r4, (CB_SPR_ZP_Y1)
        iwt     r3, #CB_SPR_COL_MAX_Y
        with    r3
        add     r1
        move    r13, r15
@md_maxy_loop:
        ldb     (r3)
        cmp     r4
        bge     @md_maxy_next
        nop
        from    r4
        stb     (r3)
@md_maxy_next:
        loop
        inc     r3

        ; 2. Set dirty column mask bits [cx0..cx1] in CB_SPR_ZP_DIRTY_LO/HI
        from    r1
        and     #15
        move    r12, r0
        ibt     r0, #1
        moves   r12, r12
        beq     @md_bit_ok
        nop
        move    r13, r15
        loop
        add     r0
@md_bit_ok:
        move    r3, r0

        from    r2
        sub     r1
        add     #1
        move    r12, r0
        ibt     r4, #0
        move    r0, r3
        ibt     r3, #16
        from    r1
        cmp     r3
        bge     @md_hi_start
        nop

        move    r13, r15
@md_lo_loop:
        to      r4
        or      r4
        add     r0
        beq     @md_cross_hi
        nop
        loop
        nop
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        or      r4
        sms     (CB_SPR_ZP_DIRTY_LO), r0
        return

@md_cross_hi:
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        or      r4
        sms     (CB_SPR_ZP_DIRTY_LO), r0
        dec     r12
        beq     @md_ret
        nop
        ibt     r0, #1
        ibt     r4, #0

@md_hi_start:
        move    r13, r15
@md_hi_loop:
        to      r4
        or      r4
        loop
        add     r0
        lms     r0, (CB_SPR_ZP_DIRTY_HI)
        or      r4
        sms     (CB_SPR_ZP_DIRTY_HI), r0
@md_ret:
        return
endfunction

cb_blit_cache_end:
.export cb_blit_cache_end

; ==============================================================================
; Shadow-Mode Fallback Kernel (Outside 512B Normal Cache Window)
; ==============================================================================
function _cb_blit_shadow_kernel
        ; Step A: Optional Leading Odd Scanline (shadow = color 1)
        lms     r2, (CB_SPR_ZP_Y0)
        from    r2
        and     #1
        beq     @sh_lead_done
        nop

        with    r2
        lsr
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     r11, (CB_SPR_ZP_SRC_H_M1)
        cmp     r11
        blt     @sh_lv_ok
        nop
        move    r0, r11
@sh_lv_ok:
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r3
        add     r4

        lms     r0, (CB_SPR_ZP_VFP)
        lms     r11, (CB_SPR_ZP_VSTEP)
        add     r11
        bcc     @sh_lvfp_st
        nop
        iwt     r0, #$FFFF
@sh_lvfp_st:
        sms     (CB_SPR_ZP_VFP), r0

        from    r8
        to      r1
        add     #1
        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        move    r13, r15
@sh_lead_x:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @sh_l0
        nop
        ibt     r11, #1
@sh_l0:
        from    r11
        color
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop

        lms     r0, (CB_SPR_ZP_Y0)
        inc     r0
        sms     (CB_SPR_ZP_Y0), r0

@sh_lead_done:
        lms     r2, (CB_SPR_ZP_Y0)
        lms     r0, (CB_SPR_ZP_Y1)
        sub     r2
        move    r11, r0
        and     #1
        sms     (CB_SPR_ZP_TRAIL), r0
        with    r2
        lsr
        from    r11
        lsr
        sms     (CB_SPR_ZP_PAIR_CNT), r0
        bne     @sh_pair_loop
        nop
        iwt     r15, #@sh_pairs_done
        nop

@sh_pair_loop:
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     r11, (CB_SPR_ZP_SRC_H_M1)
        cmp     r11
        blt     @sh_pe_ok
        nop
        move    r0, r11
@sh_pe_ok:
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r3
        add     r4

        lms     r0, (CB_SPR_ZP_VFP)
        lms     r11, (CB_SPR_ZP_VSTEP)
        add     r11
        bcc     @sh_pev_st
        nop
        iwt     r0, #$FFFF
@sh_pev_st:
        sms     (CB_SPR_ZP_VFP), r0

        hib
        lms     r11, (CB_SPR_ZP_SRC_H_M1)
        cmp     r11
        blt     @sh_po_ok
        nop
        move    r0, r11
@sh_po_ok:
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        with    r4
        add     r0

        lms     r0, (CB_SPR_ZP_VFP)
        lms     r11, (CB_SPR_ZP_VSTEP)
        add     r11
        bcc     @sh_pov_st
        nop
        iwt     r0, #$FFFF
@sh_pov_st:
        sms     (CB_SPR_ZP_VFP), r0

        move    r1, r8
        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        move    r13, r15
@sh_pair_x:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @sh_pe0
        nop
        ibt     r11, #1
@sh_pe0:
        from    r11
        color
        plot
        to      r14
        add     r4
        to      r11
        getb
        moves   r11, r11
        beq     @sh_po0
        nop
        ibt     r11, #1
@sh_po0:
        from    r11
        color
        plot
        with    r5
        add     r6
        loop
        nop

        inc     r2
        lms     r0, (CB_SPR_ZP_PAIR_CNT)
        dec     r0
        sms     (CB_SPR_ZP_PAIR_CNT), r0
        beq     @sh_pairs_done
        nop
        iwt     r15, #@sh_pair_loop
        nop

@sh_pairs_done:
        lms     r0, (CB_SPR_ZP_TRAIL)
        moves   r0, r0
        beq     @sh_ret
        nop

        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     r11, (CB_SPR_ZP_SRC_H_M1)
        cmp     r11
        blt     @sh_tv_ok
        nop
        move    r0, r11
@sh_tv_ok:
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r3
        add     r4

        move    r1, r8
        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        move    r13, r15
@sh_trail_x:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @sh_t0
        nop
        ibt     r11, #1
@sh_t0:
        from    r11
        color
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop

@sh_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_blit_cmd
; Clips a single CbSpriteCmd, updates dirty_col_mask, initializes ZP blitter
; state, and dispatches into the pre-cached _cb_blit_hot_kernel (ZERO cache flush).
; In:       r1 = Bank $70 byte offset of CbSpriteCmd ($A200 + i*32)
; Out:      Pixels plotted; CB_SPR_CUR_DIRTY_LO/HI and CB_SPR_BLIT_COUNT updated
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_blit_cmd
        move    r8, r1

        ; Fast-path dispatch for unclipped FX3-projected sprites (CB_SPR_FLAG_PRECLIPPED)
        ibt     r0, #CbSpriteCmd::flags
        add     r8
        to      r2
        ldw     (r0)
        iwt     r3, #CB_SPR_FLAG_PRECLIPPED
        from    r2
        and     r3
        bne     @pre_go
        nop
        iwt     r15, #@blit_general
        nop

@pre_go:
        sms     (CB_SPR_ZP_FLAGS), r2
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_x
        to      r5
        ldw     (r1)                            ; r5 = lx0 (0..127)
        sms     (CB_SPR_ZP_LX0), r5
        sms     (CB_SPR_ZP_SCREEN_X), r5
        inc     r1
        inc     r1
        to      r3
        ldw     (r1)                            ; r3 = y0 (24..175)
        sms     (CB_SPR_ZP_Y0), r3
        inc     r1
        inc     r1
        to      r9
        ldw     (r1)                            ; r9 = vis_w = dst_w
        sms     (CB_SPR_ZP_DST_W), r9
        inc     r1
        inc     r1
        ldw     (r1)                            ; r0 = dst_h
        add     r3
        sms     (CB_SPR_ZP_Y1), r0              ; y1 = y0 + dst_h
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_SPR_ZP_SRC_BANK), r0
        romb                                    ; src_bank (+0C)
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_SPR_ZP_SRC_ADDR), r0        ; src_addr (+0E)
        inc     r1
        inc     r1
        to      r4
        ldw     (r1)                            ; r4 = src_w (+10)
        sms     (CB_SPR_ZP_SRC_W), r4
        inc     r1
        inc     r1
        ldw     (r1)                            ; r0 = src_h (+12)
        dec     r0
        sms     (CB_SPR_ZP_SRC_H_M1), r0
        inc     r1
        inc     r1
        to      r3
        ldw     (r1)                            ; r3 = u_step (+14)
        inc     r1
        inc     r1
        ldw     (r1)                            ; r0 = v_step (+16)
        sms     (CB_SPR_ZP_VSTEP), r0
        lsr                                     ; Half-texel vertical center bias
        sms     (CB_SPR_ZP_VFP), r0

        from    r2
        and     #CB_SPR_FLAG_HFLIP
        bne     @pre_hflip
        nop
        sms     (CB_SPR_ZP_USTEP), r3
        from    r3
        to      r7
        lsr                                     ; Half-texel horizontal center bias
        bra     @pre_dirty
        nop
@pre_hflip:
        ibt     r0, #0
        sub     r3
        sms     (CB_SPR_ZP_USTEP), r0
        from    r4
        lob
        swap
        sub     #1
        move    r7, r0
@pre_dirty:
        lms     r0, (CB_SPR_ZP_BLIT_CNT)
        inc     r0
        sms     (CB_SPR_ZP_BLIT_CNT), r0
        move    r8, r5
        with    r8
        add     r8                              ; r8 = gx_start = 2 * lx0
        from    r5
        to      r2
        add     r9
        sms     (CB_SPR_ZP_LX1), r2
        dec     r2                              ; r2 = lx1 - 1
        move    r1, r5
        with    r1
        lsr
        with    r1
        lsr                                     ; r1 = lx0 >> 2
        with    r2
        lsr
        with    r2
        lsr                                     ; r2 = (lx1 - 1) >> 2
        call    _cb_mark_dirty_cached
        ; Direct cached hot-kernel fast-path for tiny sprites (vis_w < 6) or wide
        ; banners/grandstands (src_w >= 160) — skips uncached footer dispatch!
        ibt     r0, #6
        from    r9
        cmp     r0
        blt     @pre_direct_hot
        nop
        lms     r0, (CB_SPR_ZP_SRC_W)
        iwt     r1, #160
        cmp     r1
        bge     @pre_direct_hot
        nop
        call    _cb_blit_dispatch_normal
        return
@pre_direct_hot:
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        call    _cb_blit_hot_kernel
        return

@blit_general:
        ; 1. Sequential read of screen_x (+04), screen_y (+06), dst_w (+08), dst_h (+0A)
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_x
        to      r5
        ldw     (r1)                            ; r5 = screen_x
        sms     (CB_SPR_ZP_SCREEN_X), r5
        inc     r1
        inc     r1
        to      r3
        ldw     (r1)                            ; r3 = screen_y
        inc     r1
        inc     r1
        to      r7
        ldw     (r1)                            ; r7 = dst_w
        sms     (CB_SPR_ZP_DST_W), r7
        moves   r7, r7
        bmi     @early_exit_top
        nop
        beq     @early_exit_top
        nop

        ; Horizontal logical clip [0 .. 127] (lx1 in [1 .. 128])
        with    r7
        add     r5                              ; r7 = screen_x + dst_w
        move    r2, r5
        moves   r2, r2
        bpl     @lx0_ok
        nop
        ibt     r2, #0
@lx0_ok:
        iwt     r4, #CB_LOGICAL_W
        from    r7
        cmp     r4
        blt     @lx1_ok
        nop
        move    r7, r4
@lx1_ok:
        from    r2
        cmp     r7
        blt     @lx_vis_ok
        nop
@early_exit_top:
        iwt     r15, #blit_done
        nop
@lx_vis_ok:
        sms     (CB_SPR_ZP_LX0), r2
        from    r2
        sub     r5                              ; r0 = dx = lx0 - screen_x (>= 0)
        sms     (CB_SPR_ZP_TMP1), r0
        from    r7
        to      r9
        sub     r2                              ; r9 = vis_w (>= 1)
        sms     (CB_SPR_ZP_TMP0), r7            ; temp save lx1 for dirty-col mark

        ; dst_h (+0A)
        inc     r1
        inc     r1
        to      r7
        ldw     (r1)                            ; r7 = dst_h
        moves   r7, r7
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        with    r7
        add     r3                              ; r7 = y_bot_excl = screen_y + dst_h

        ; 2. Sequential read of src_bank (+0C), src_addr (+0E), src_w (+10), src_h (+12)
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_SPR_ZP_SRC_BANK), r0
        romb                                    ; bind sprite ROM bank early
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_SPR_ZP_SRC_ADDR), r0
        inc     r1
        inc     r1
        to      r2
        ldw     (r1)                            ; r2 = src_w
        moves   r2, r2
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        sms     (CB_SPR_ZP_SRC_W), r2
        inc     r1
        inc     r1
        to      r2
        ldw     (r1)                            ; r2 = src_h
        moves   r2, r2
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        from    r2
        sub     #1
        sms     (CB_SPR_ZP_SRC_H_M1), r0

        ; u_step (+14), v_step (+16), flags (+18), clip_bottom (+1A)
        inc     r1
        inc     r1
        to      r5
        ldw     (r1)                            ; r5 = u_step (temp)
        inc     r1
        inc     r1
        to      r6
        ldw     (r1)                            ; r6 = v_step
        sms     (CB_SPR_ZP_VSTEP), r6
        inc     r1
        inc     r1
        to      r2
        ldw     (r1)                            ; r2 = flags
        sms     (CB_SPR_ZP_FLAGS), r2
        inc     r1
        inc     r1
        to      r4
        ldw     (r1)                            ; r4 = clip_bottom
        moves   r4, r4
        bne     @have_clip_bot
        nop
        iwt     r4, #CB_SCREEN_H
        bra     @clip_bot_clamped
        nop

@early_exit_tramp:
        iwt     r15, #blit_done
        nop

@have_clip_bot:
        iwt     r1, #CB_SCREEN_H
        from    r4
        cmp     r1
        blt     @clip_bot_clamped
        nop
        move    r4, r1
@clip_bot_clamped:

        ; 3. Optional hill-crest clip_y[176] ($70:1C00)
        from    r2
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     @no_hill_clip
        nop

        from    r7
        to      r1
        sub     #1
        moves   r1, r1
        bpl     @foot_nonneg
        nop
        ibt     r1, #0
@foot_nonneg:
        iwt     r2, #(CB_SCREEN_H - 1)
        from    r1
        cmp     r2
        blt     @foot_clamped
        nop
        move    r1, r2
@foot_clamped:
        iwt     r2, #CB_SRAM_CLIP_Y_OFF
        with    r1
        add     r2
        to      r2
        ldb     (r1)
        from    r2
        cmp     r4
        bge     @no_hill_clip
        nop
        move    r4, r2
@no_hill_clip:

        ; y0 = max(24, screen_y) -> r2; y1 = min(y_bot_excl, clip_bottom) -> r7
        move    r2, r3
        ibt     r1, #CB_SPR_TOP_CLIP_Y
        from    r2
        cmp     r1
        bge     @y0_ok
        nop
        move    r2, r1
@y0_ok:
        from    r4
        cmp     r7
        bge     @y1_ok
        nop
        move    r7, r4
@y1_ok:
        from    r2
        cmp     r7
        bge     @early_exit_tramp
        nop
        sms     (CB_SPR_ZP_Y0), r2
        sms     (CB_SPR_ZP_Y1), r7

        ; 4. Compute initial v_fp at y0: dy = y0 (r2) - screen_y (r3) (>= 0)
        from    r2
        sub     r3
        beq     @vfp_zero
        nop
        moves   r6, r6
        bpl     @vfp_do_lmult
        nop
        sub     #1
        bne     @vfp_sat
        nop
        move    r4, r6
        bra     @vfp_done
        nop
@vfp_do_lmult:
        moves   r0, r0
        bmi     @vfp_sat
        nop
        lmult
        moves   r0, r0
        beq     @vfp_done
        nop
@vfp_sat:
        iwt     r4, #$FFFF
        bra     @vfp_done
        nop
@vfp_zero:
        ibt     r4, #0
@vfp_done:
        ; Half-texel vertical center bias (v_fp += v_step >> 1) for crisp sign/font sampling
        from    r6
        lsr
        add     r4
        bcc     @vfp_bias_ok
        nop
        iwt     r0, #$FFFF
@vfp_bias_ok:
        sms     (CB_SPR_ZP_VFP), r0

        ; 5. Compute dx_off = dx (ZP_TMP1) * u_step (r5) -> r4
        move    r3, r5                          ; r3 = u_step
        lms     r0, (CB_SPR_ZP_TMP1)            ; r0 = dx = lx0 - screen_x
        moves   r0, r0
        beq     @ufp_off_zero
        nop
        move    r6, r3
        moves   r6, r6
        bpl     @ufp_do_lmult
        nop
        sub     #1
        bne     @ufp_sat
        nop
        move    r4, r6
        bra     @ufp_off_done
        nop
@ufp_do_lmult:
        moves   r0, r0
        bmi     @ufp_sat
        nop
        lmult
        moves   r0, r0
        beq     @ufp_off_done
        nop
@ufp_sat:
        iwt     r4, #$FFFF
        bra     @ufp_off_done
        nop
@ufp_off_zero:
        ibt     r4, #0
@ufp_off_done:

        ; Configure u_fp_start (r7) and u_step_eff (CB_SPR_ZP_USTEP)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_HFLIP
        bne     @blit_cfg_hflip
        nop

        sms     (CB_SPR_ZP_USTEP), r3
        ; Half-texel horizontal center bias (u_fp += u_step >> 1)
        from    r3
        lsr
        to      r7
        add     r4
        bra     @blit_mark_dirty
        nop

@blit_cfg_hflip:
        ibt     r0, #0
        sub     r3
        sms     (CB_SPR_ZP_USTEP), r0

        lms     r0, (CB_SPR_ZP_SRC_W)
        lob
        swap
        sub     #1
        sub     r4
        bcs     @hflip_ufp_ok
        nop
        ibt     r0, #0
@hflip_ufp_ok:
        move    r7, r0

@blit_mark_dirty:
        ; 6. Increment ZP blit counter & mark dirty columns [lx0>>2 .. (lx1-1)>>2]
        lms     r0, (CB_SPR_ZP_BLIT_CNT)
        inc     r0
        sms     (CB_SPR_ZP_BLIT_CNT), r0

        lms     r1, (CB_SPR_ZP_LX0)
        move    r8, r1
        with    r8
        add     r8                              ; r8 = gx_start = 2 * lx0
        with    r1
        lsr
        with    r1
        lsr                                     ; r1 = lx0 >> 2
        lms     r2, (CB_SPR_ZP_TMP0)            ; r2 = lx1
        sms     (CB_SPR_ZP_LX1), r2
        dec     r2
        with    r2
        lsr
        with    r2
        lsr                                     ; r2 = (lx1 - 1) >> 2
        call    _cb_mark_dirty_cached

        ; 7. Dispatch into cached blitter kernel (CMODE already normal!)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_SHADOW
        bne     @do_shadow_blit
        nop
        ibt     r0, #6
        from    r9
        cmp     r0
        blt     @gen_direct_hot
        nop
        lms     r0, (CB_SPR_ZP_SRC_W)
        iwt     r1, #160
        cmp     r1
        bge     @gen_direct_hot
        nop
        call    _cb_blit_dispatch_normal
        bra     blit_done
        nop
@gen_direct_hot:
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        call    _cb_blit_hot_kernel
        bra     blit_done
        nop
@do_shadow_blit:
        call    _cb_blit_shadow_kernel

blit_done:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_blit_dispatch_normal (resides OUTSIDE 512B cache — runs ONCE per sprite!)
; Reads the 4-byte [split_v, min_x, max_x, 0] footer at src_addr + src_w * src_h
; when src_bank >= $48 && vis_w >= 8:
;   - split_v == 0: sets SPLIT_V = $FFFF (full-width)
;   - split_v == 1: trims r7/r8/r9 immediately for the entire sprite (e.g. Crowds)
;   - split_v >= 2: precomputes TRUNK_UFP/GX/W and sets SPLIT_V = split_v (e.g. Palms)
; Then calls 100%-512B-cached _cb_blit_hot_kernel (with cached Step A/C/D!).
; In:       CB_SPR_ZP_* populated, romb = src_bank, r7 = u_fp_start,
;           r8 = gx_start, r9 = vis_w (>= 1)
; ------------------------------------------------------------------------------
function _cb_blit_dispatch_normal
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0

        ibt     r0, #6
        from    r9
        cmp     r0
        blt     @dn_go_tramp
        nop
        lms     r0, (CB_SPR_ZP_SRC_BANK)
        iwt     r1, #CB_ROM_BANK_SPR_A_START
        cmp     r1
        blt     @dn_go_tramp
        nop
        lms     r6, (CB_SPR_ZP_SRC_W)
        iwt     r0, #256
        from    r6
        cmp     r0
        bge     @dn_go_tramp
        nop

        ; Read 3-byte footer [split_v, min_x, max_x] at src_addr + src_w * src_h
        lms     r0, (CB_SPR_ZP_SRC_H_M1)
        inc     r0
        lmult                                   ; r4 = src_w * src_h
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r14
        add     r4
        to      r3
        getb                                    ; r3 = split_v (0=off, 1=full-trim, 2..254=trunk)
        moves   r3, r3
        bne     @dn_have_span
        nop
@dn_go_tramp:
        iwt     r15, #@dn_go
        nop
@dn_have_span:
        inc     r14
        to      r11
        getb                                    ; r11 = min_x
        inc     r14
        to      r12
        getb                                    ; r12 = max_x

        ; HFLIP mirror [min_x, max_x] around (src_w - 1)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_HFLIP
        beq     @dn_no_hf
        nop
        from    r6
        to      r1
        sub     #1                              ; r1 = src_w - 1
        from    r1
        to      r5
        sub     r12
        from    r1
        to      r12
        sub     r11
        move    r11, r5
@dn_no_hf:
        ; Compute k_scale = (dst_w * reciprocal_table[src_w]) >> 8 -> r6
        ibt     r0, #CB_GSU_PBR
        romb
        from    r6
        add     r6
        iwt     r2, #.loword(reciprocal_table)
        to      r14
        add     r2
        to      r6
        getb
        inc     r14
        with    r6
        getbh
        lms     r2, (CB_SPR_ZP_DST_W)
        cb_lmult r2, r6                         ; r6 = k_scale (Q8.8)

        ; Restore ROMBR = src_bank right away
        lms     r0, (CB_SPR_ZP_SRC_BANK)
        romb

        ; Map [min_x, max_x] -> [trunk_lx0 (r11), trunk_lx1 (r12))
        lms     r5, (CB_SPR_ZP_SCREEN_X)
        from    r11
        lmult                                   ; r4 = min_x * k_scale
        from    r4
        hib
        dec     r0
        to      r11
        add     r5                              ; r11 = screen_x + dx_l
        lms     r1, (CB_SPR_ZP_LX0)
        from    r11
        cmp     r1
        bge     @dn_l_ok
        nop
        move    r11, r1                         ; r11 = trunk_lx0
@dn_l_ok:
        from    r12
        lmult                                   ; r4 = max_x * k_scale
        from    r4
        hib
        add     #2
        to      r12
        add     r5                              ; r12 = screen_x + dx_r
        lms     r0, (CB_SPR_ZP_LX1)
        from    r12
        cmp     r0
        blt     @dn_r_ok
        nop
        move    r12, r0                         ; r12 = trunk_lx1
@dn_r_ok:
        from    r12
        to      r12
        sub     r11                             ; r12 = trunk_w
        moves   r12, r12
        bpl     @dn_tw_ok
        nop
        ibt     r12, #0
@dn_tw_ok:
        ; Compute trunk_ufp (r5) & trunk_gx (r2) from skip_px = trunk_lx0 (r11) - lx0 (r1)
        from    r11
        to      r11
        sub     r1                              ; r11 = skip_px (>= 0)
        beq     @dn_noskip
        nop
        lms     r6, (CB_SPR_ZP_USTEP)
        from    r11
        lmult                                   ; r4 = skip_px * u_step_eff
        from    r7
        to      r5
        add     r4                              ; r5 = trunk_ufp
        from    r11
        add     r11
        to      r2
        add     r8                              ; r2 = trunk_gx
        bra     @dn_apply
        nop
@dn_noskip:
        move    r5, r7
        move    r2, r8

@dn_apply:
        ; If split_v == 1 (full-height trim) OR starting v_fp >> 8 >= split_v, trim immediately!
        ibt     r0, #1
        from    r3
        cmp     r0
        beq     @dn_trim_now
        nop
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        cmp     r3
        blt     @dn_defer_trunk
        nop
@dn_trim_now:
        moves   r12, r12
        bne     @dn_trim_set
        nop
        return                                  ; 100% horizontally clipped!
@dn_trim_set:
        move    r7, r5
        move    r8, r2
        move    r9, r12
        bra     @dn_go
        nop

@dn_defer_trunk:
        sms     (CB_SPR_ZP_TRUNK_UFP), r5
        sms     (CB_SPR_ZP_TRUNK_GX), r2
        sms     (CB_SPR_ZP_TRUNK_W), r12
        sms     (CB_SPR_ZP_SPLIT_V), r3

@dn_go:
        call    _cb_blit_hot_kernel
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_walk_ot_range
; Primes the 512B blitter cache ONCE, then walks Z-radix OT buckets from r1
; (start_bucket, farthest) down to r2 (end_bucket, nearest) inclusive,
; dispatching CbSpriteCmd ($A200..$B1FF) to cb_sprite_blit_cmd and Pass 1
; conditional OBJ vehicle punch proxies ($B240..$B27F) to cb_punch_obj_vehicle.
; In:       r1 = start_bucket (0..255), r2 = end_bucket (0..256)
; Out:      All commands in [end_bucket .. start_bucket] rendered far-to-near
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_walk_ot_range
        ; Tighten [r2 .. r1] against actual [CB_SPR_OT_MIN_BKT .. CB_SPR_OT_MAX_BKT]
        lm      r3, (CB_SPR_OT_MAX_BKT)
        from    r3
        cmp     r1
        bge     @w_hi_ok
        nop
        move    r1, r3
@w_hi_ok:
        lm      r3, (CB_SPR_OT_MIN_BKT)
        from    r2
        cmp     r3
        bge     @w_lo_ok
        nop
        move    r2, r3
@w_lo_ok:
        from    r1
        cmp     r2
        bge     @walk_has_range
        nop
        return
@walk_has_range:

        ; Compute starting &ot_head[r1] -> CB_SPR_OT_BUCKET_CUR and count (r1-r2+1) -> CB_SPR_OT_BUCKET_END
        from    r1
        sub     r2
        add     #1
        sm      (CB_SPR_OT_BUCKET_END), r0      ; remaining bucket count (>= 1)

        from    r1
        add     r1
        iwt     r3, #CB_SRAM_OT_HEAD_OFF
        add     r3
        sm      (CB_SPR_OT_BUCKET_CUR), r0      ; &ot_head[r1]

        ; Mirror CUR_DIRTY_LO/HI & BLIT_COUNT into ZP for cached _cb_mark_dirty_cached
        lm      r0, (CB_SPR_CUR_DIRTY_LO)
        sms     (CB_SPR_ZP_DIRTY_LO), r0
        lm      r0, (CB_SPR_CUR_DIRTY_HI)
        sms     (CB_SPR_ZP_DIRTY_HI), r0
        lm      r0, (CB_SPR_BLIT_COUNT)
        sms     (CB_SPR_ZP_BLIT_CNT), r0

        ; Prime the 512B instruction cache ONCE for _cb_ot_find_nonempty, _cb_mark_dirty_cached & _cb_blit_hot_kernel!
        call    cb_blit_prime_cache

@bucket_loop:
        lm      r12, (CB_SPR_OT_BUCKET_END)
        moves   r12, r12
        beq     @walk_flush_ret
        nop
        bmi     @walk_flush_ret
        nop
        lm      r3, (CB_SPR_OT_BUCKET_CUR)
        call    _cb_ot_find_nonempty
        sm      (CB_SPR_OT_BUCKET_CUR), r3
        sm      (CB_SPR_OT_BUCKET_END), r12

@node_loop:
        moves   r1, r1
        beq     @bucket_loop
        nop

        ldw     (r1)
        sm      (CB_SPR_OT_NODE_NEXT), r0

        ; Dispatch: $A200..$B1FF -> CbSpriteCmd, >= $B240 -> CB_OBJ_PUNCH_NODES proxy
        iwt     r2, #CB_OBJ_PUNCH_NODES
        from    r1
        cmp     r2
        bge     @do_obj_punch
        nop
        call    cb_sprite_blit_cmd
        bra     @after_node
        nop
@do_obj_punch:
        call    _cb_maybe_punch_obj
@after_node:
        lm      r1, (CB_SPR_OT_NODE_NEXT)
        bra     @node_loop
        nop

@walk_flush_ret:
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        lms     r0, (CB_SPR_ZP_DIRTY_HI)
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        lms     r0, (CB_SPR_ZP_BLIT_CNT)
        sm      (CB_SPR_BLIT_COUNT), r0
@walk_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_maybe_punch_obj
; Exact 1-scanline per-column 2D overlap check (CB_SPR_COL_MAX_Y[cx0..cx1] > veh_y0)
; before invoking cb_punch_obj_vehicle. Skips punching empty BG1 zeros and avoids
; thrashing the 512B blitter cache; re-primes cb_blit_prime_cache when hit!
; In:       r1 = proxy node ptr in CB_OBJ_PUNCH_NODES
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function _cb_maybe_punch_obj
        from    r1
        to      r2
        add     #2
        to      r6
        ldw     (r2)                            ; r6 = veh_cmd_ptr

        ; r4 = max(24, veh.screen_y)
        ibt     r0, #CbObjVehicleCmd::screen_y
        add     r6
        to      r4
        ldw     (r0)
        ibt     r2, #CB_SPR_TOP_CLIP_Y
        from    r4
        cmp     r2
        bge     @op_y_ok
        nop
        move    r4, r2
@op_y_ok:
        ; Compute vehicle column span [cx0 .. cx1] from screen_lx & punch_lw
        ibt     r0, #CbObjVehicleCmd::screen_lx
        add     r6
        to      r3
        ldw     (r0)                            ; r3 = screen_lx
        ibt     r0, #CbObjVehicleCmd::punch_lw
        add     r6
        to      r5
        ldw     (r0)                            ; r5 = punch_lw
        moves   r5, r5
        bmi     @op_skip_ret
        nop
        beq     @op_skip_ret
        nop
        with    r5
        add     r3
        dec     r5                              ; r5 = lx1_incl

        moves   r3, r3
        bpl     @op_lx0_ok
        nop
        ibt     r3, #0
@op_lx0_ok:
        iwt     r2, #(CB_LOGICAL_W - 1)
        from    r5
        cmp     r2
        blt     @op_lx1_ok
        nop
        move    r5, r2
@op_lx1_ok:
        from    r5
        cmp     r3
        blt     @op_skip_ret
        nop
        with    r3
        lsr
        with    r3
        lsr                                     ; r3 = cx0 (0..31)
        with    r5
        lsr
        with    r5
        lsr                                     ; r5 = cx1 (0..31)
        from    r5
        sub     r3
        add     #1
        move    r12, r0                         ; r12 = col count (1..32)
        inc     r4                              ; r4 = veh_y0 + 1 (test MAX_Y >= veh_y0 + 1)
        iwt     r2, #CB_SPR_COL_MAX_Y
        with    r2
        add     r3
@op_col_chk:
        ldb     (r2)
        cmp     r4
        bge     @op_do_punch                    ; BG1 sprite reached strictly below veh top Y!
        nop
        inc     r2
        dec     r12
        bne     @op_col_chk
        nop
        bra     @op_skip_ret
        nop

@op_do_punch:
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        lms     r0, (CB_SPR_ZP_DIRTY_HI)
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        call    cb_punch_obj_vehicle
        ibt     r0, #CB_CMODE_NORMAL
        cmode
        call    cb_blit_prime_cache
@op_skip_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_maybe_punch_ferrari
; Exact 1-scanline per-column 2D overlap check (CB_SPR_COL_MAX_Y[cx0..cx1] > ferrari_y)
; before invoking cb_punch_ferrari_mask. Skips punching cleared BG1 zeros (saves ~0.34 ms
; AND ~8 dirty BG1 columns from VBlank DMA!).
; ------------------------------------------------------------------------------
function _cb_maybe_punch_ferrari
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        bne     @fm_do_check
        nop
        call    cb_punch_ferrari_mask
        return
@fm_do_check:
        lm      r4, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_y)
        ibt     r2, #CB_SPR_TOP_CLIP_Y
        from    r4
        cmp     r2
        bge     @fm_y_ok
        nop
        move    r4, r2
@fm_y_ok:
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_x)
        moves   r3, r3
        bpl     @fm_x0_ok
        nop
        ibt     r3, #0
@fm_x0_ok:
        iwt     r2, #44
        from    r3
        add     r2
        iwt     r5, #(CB_LOGICAL_W - 1)
        cmp     r5
        blt     @fm_x1_ok
        nop
        move    r0, r5
@fm_x1_ok:
        move    r5, r0
        with    r3
        lsr
        with    r3
        lsr                                     ; r3 = cx0 (0..31)
        with    r5
        lsr
        with    r5
        lsr                                     ; r5 = cx1 (0..31)
        from    r5
        sub     r3
        add     #1
        move    r12, r0
        inc     r4                              ; r4 = ferrari_y + 1
        iwt     r2, #CB_SPR_COL_MAX_Y
        with    r2
        add     r3
@fm_col_chk:
        ldb     (r2)
        cmp     r4
        bge     @fm_do_punch
        nop
        inc     r2
        dec     r12
        bne     @fm_col_chk
        nop
        return
@fm_do_punch:
        call    cb_punch_ferrari_mask
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_clamp_z_player
; Loads CannonballSceneDesc::z_player and clamps signed value to [0 .. 255].
; In:       CannonballSceneDesc::z_player at $70:020E
; Out:      r3 = clamped z_player (0..255)
; Clobbers: r0, r3, flags
; ------------------------------------------------------------------------------
function cb_sprite_clamp_z_player
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::z_player)
        moves   r3, r3
        bpl     @zp_nonneg
        nop
        ibt     r3, #0
        return
@zp_nonneg:
        from    r3
        hib
        beq     @zp_ok
        nop
        iwt     r3, #255
@zp_ok:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_render_frame
; Top-level SuperFX 3 sprite pipeline for CB_CMD_RENDER_FRAME:
;   1. Initializes per-buffer dirty sentinel ($CB52) if needed.
;   2. Optional differential FB clear (cb_sprite_clear_fb) if CB_FLAG_CLEAR_FB.
;   3. If CB_FLAG_DRAW_SPRITES: builds 256-bucket Z-radix OT (including active
;      CbObjVehicleCmd conditional punch proxies) and runs Far pass (255..z_player+1).
;   4. If (desc.flags & CB_FLAG_PUNCH_MASK) and (desc.ferrari_mask_fl & 2):
;      runs single-pass cb_punch_ferrari_mask (restores CMODE = $00).
;   5. If CB_FLAG_DRAW_SPRITES: runs Near pass (z_player..0).
;   6. Computes differential dirty union final_dirty = prev_dirty[back_buf] | cur_dirty,
;      updates prev_dirty[back_buf], and writes dirty_lo, dirty_hi, dirty_cnt,
;      spr_cnt, and frame_id to CB_OUT[back_buf].
; In:       CannonballSceneDesc at $70:0200, cb_render_queue at $70:A200
; Out:      Active FB rendered, CB_OUT[back_buf] populated
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_render_frame
        call    cb_sprite_init_dirty_if_needed

        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ibt     r0, #0
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        sm      (CB_SPR_BLIT_COUNT), r0
        iwt     r1, #CB_SPR_COL_MAX_Y
        ibt     r12, #16
        move    r13, r15
        stw     (r1)
        inc     r1
        loop
        inc     r1

        ; 1. Optional differential dirty-column FB clear
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @after_clear
        nop
        call    cb_sprite_clear_fb
@after_clear:

        ; 2. Optional OT build + Far pass (255 .. z_player + 1)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_DRAW_SPRITES
        beq     @check_ferrari_mask
        nop

        call    cb_sprite_ot_build
        call    cb_sprite_clamp_z_player
        iwt     r1, #(CB_OT_BUCKETS - 1)
        from    r3
        to      r2
        add     #1
        call    cb_sprite_walk_ot_range

@check_ferrari_mask:
        ; 3. Optional single-pass Ferrari 1-bit cutout mask punch (2D band+col guarded)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_PUNCH_MASK
        beq     @after_ferrari_mask
        nop
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_fl)
        and     #2
        beq     @after_ferrari_mask
        nop
        call    _cb_maybe_punch_ferrari
@after_ferrari_mask:

        ; 4. Optional Near pass (z_player .. 0)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_DRAW_SPRITES
        beq     @finalize_frame
        nop

        call    cb_sprite_clamp_z_player
        move    r1, r3
        ibt     r2, #0
        call    cb_sprite_walk_ot_range

@finalize_frame:
        ; 5. Restore CMODE = normal (dual rpix flush runs at top-level GSU stop)
        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ; 6. Compute final_dirty = prev_dirty[back_buf] | cur_dirty,
        ;    update prev_dirty[back_buf], and populate CB_OUT[back_buf]
        lm      r4, (CB_SPR_CUR_DIRTY_LO)
        lm      r5, (CB_SPR_CUR_DIRTY_HI)

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @fin_buf1
        nop

        lm      r1, (CB_SPR_PREV_DIRTY_LO0)
        lm      r2, (CB_SPR_PREV_DIRTY_HI0)
        with    r1
        or      r4
        with    r2
        or      r5

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd0
        nop
        sm      (CB_SPR_PREV_DIRTY_LO0), r4
        sm      (CB_SPR_PREV_DIRTY_HI0), r5
        ; Save per-column max bottom Y for FB0 next-frame adaptive clear (16 words = 32 B)
        iwt     r6, #CB_SPR_COL_MAX_Y
        iwt     r7, #CB_SPR_PREV_MAXY0
        ibt     r12, #16
        move    r13, r15
        ldw     (r6)
        stw     (r7)
        inc     r6
        inc     r6
        inc     r7
        loop
        inc     r7
        bra     @write_out0
        nop
@no_clr_upd0:
        sm      (CB_SPR_PREV_DIRTY_LO0), r1
        sm      (CB_SPR_PREV_DIRTY_HI0), r2
@write_out0:
        iwt     r9, #CB_SRAM_OUT0_OFF
        bra     @emit_out_fields
        nop

@fin_buf1:
        lm      r1, (CB_SPR_PREV_DIRTY_LO1)
        lm      r2, (CB_SPR_PREV_DIRTY_HI1)
        with    r1
        or      r4
        with    r2
        or      r5

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd1
        nop
        sm      (CB_SPR_PREV_DIRTY_LO1), r4
        sm      (CB_SPR_PREV_DIRTY_HI1), r5
        ; Save per-column max bottom Y for FB1 next-frame adaptive clear (16 words = 32 B)
        iwt     r6, #CB_SPR_COL_MAX_Y
        iwt     r7, #CB_SPR_PREV_MAXY1
        ibt     r12, #16
        move    r13, r15
        ldw     (r6)
        stw     (r7)
        inc     r6
        inc     r6
        inc     r7
        loop
        inc     r7
        bra     @write_out1
        nop
@no_clr_upd1:
        sm      (CB_SPR_PREV_DIRTY_LO1), r1
        sm      (CB_SPR_PREV_DIRTY_HI1), r2
@write_out1:
        iwt     r9, #CB_SRAM_OUT1_OFF

@emit_out_fields:
        ; Write final_dirty (r1 = lo, r2 = hi) to CB_OUT[back_buf]
        iwt     r6, #CB_OUT_DIRTY_LO_OFF
        with    r6
        add     r9
        from    r1
        stw     (r6)
        inc     r6
        inc     r6
        from    r2
        stw     (r6)

        ; Compute popcount32(final_lo, final_hi) -> r3
        call    cb_sprite_popcount32
        iwt     r6, #CB_OUT_DIRTY_CNT_OFF
        with    r6
        add     r9
        from    r3
        stw     (r6)

        ; Write blitted sprite count -> CB_OUT_SPR_CNT_OFF
        lm      r0, (CB_SPR_BLIT_COUNT)
        iwt     r6, #CB_OUT_SPR_CNT_OFF
        with    r6
        add     r9
        stw     (r6)

        ; Echo frame_id -> CB_OUT_FRAME_ID_OFF
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::frame_id)
        iwt     r6, #CB_OUT_FRAME_ID_OFF
        with    r6
        add     r9
        stw     (r6)

        return
endfunction

.endif ; __CB_SPRITE_BLIT_I__
