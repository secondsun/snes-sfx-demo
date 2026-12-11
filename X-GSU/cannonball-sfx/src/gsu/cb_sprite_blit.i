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
;      (`lms`/`sms`) scratch, same-row fast path (`@pair_x_same`: 10 cyc/pair,
;      1 ROM fetch -> plot;plot), and R14-pipelined different-row path
;      (`@pair_x_diff`: 0-stall odd fetch).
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
; In:       CB_SPR_ZP_* populated (SPLIT_V = $7FFF or 2..254), romb = src_bank,
;           CMODE = normal, u_fp_start, gx_start (2*lx0), vis_w
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_blit_hot_kernel u_fp_start, gx_start, vis_w
        register plot_x = r1, plot_y = r2, mul_lo = r4, mul_b = r6
        register row_even, u_fp, v_fp, v_int_e, src_addr

        ; --- Step A: Optional Leading Odd Scanline (when y0 & 1 == 1) ---
        lms     plot_y, (CB_SPR_ZP_Y0)
        from    plot_y
        and     #1
        beq     @lead_done
        nop
        with    plot_y
        lsr                                     ; plot_y = GSU Y = y0 >> 1
        ibt     r0, #2                          ; mode 2 = leading odd line
        sms     (CB_SPR_ZP_TRAIL), r0
        from    gx_start
        to      plot_x
        add     #1                              ; plot_x = 2*lx0 + 1 (odd col)
        iwt     r15, #@single_line_go
        nop

@lead_done:
        ; --- Step B: Compute Full (2N, 2N+1) Pair Count & Trailing Even Flag ---
        lms     plot_y, (CB_SPR_ZP_Y0)          ; Guaranteed EVEN (or == y1)
        lms     r0, (CB_SPR_ZP_Y1)
        sub     plot_y                          ; r0 = rem_lines >= 0
        move    v_fp, r0
        and     #1
        sms     (CB_SPR_ZP_TRAIL), r0

        with    plot_y
        lsr                                     ; plot_y = starting GSU Y = y0 >> 1
        from    v_fp
        lsr                                     ; r0 = pair_cnt = rem_lines >> 1
        bne     @have_pairs
        nop
        iwt     r15, #@pairs_done_novfp
        nop
@have_pairs:
        add     plot_y                          ; r0 = gsu_y_end = plot_y + pair_cnt
        lms     v_fp, (CB_SPR_ZP_FLAGS)
        with    v_fp
        and     #CB_SPR_FLAG_FAST_2Y
        beq     @pair_init_norm
        nop
        ; FAST_2Y mode: tag bit 15 of PAIR_CNT, pre-double VSTEP once!
        iwt     plot_x, #$8000
        or      plot_x
        sms     (CB_SPR_ZP_PAIR_CNT), r0
        lms     r0, (CB_SPR_ZP_VSTEP)
        add     r0
        sms     (CB_SPR_ZP_VSTEP), r0
        lms     v_fp, (CB_SPR_ZP_VFP)           ; live running v_fp!
        bra     @pair_loop_f2y
        nop
@pair_init_norm:
        sms     (CB_SPR_ZP_PAIR_CNT), r0        ; holds gsu_y_end (bit 15 = 0)
        lms     v_fp, (CB_SPR_ZP_VFP)           ; live running v_fp!

        ; --- Step C: Hot Paired-Scanline (2N & 2N+1) Loop (6 LMS, 0 SMS/row!) ---
@pair_loop:
        ; 1) v_int_even (guaranteed < src_h by floor reciprocal_table!)
        from    v_fp
        hib
        move    v_int_e, r0

        ; 1b) 1-Shot 2-Zone Trunk Switch
        lms     r0, (CB_SPR_ZP_SPLIT_V)
        from    v_int_e
        cmp     r0
        blt     @pe_no_trunk
        nop
        lms     u_fp_start, (CB_SPR_ZP_TRUNK_UFP)
        lms     gx_start, (CB_SPR_ZP_TRUNK_GX)
        lms     vis_w, (CB_SPR_ZP_TRUNK_W)
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        moves   vis_w, vis_w
        bne     @pe_no_trunk
        nop
        return                                  ; Trunk clipped off-screen -> skip rest!
@pe_no_trunk:
        lms     mul_b, (CB_SPR_ZP_SRC_W)        ; src_w
        lms     src_addr, (CB_SPR_ZP_SRC_ADDR)  ; src_addr
        from    v_int_e
        lmult                                   ; mul_lo = v_int_even * src_w
        from    src_addr
        to      row_even
        add     mul_lo                          ; row_even_ptr

        ; 2) Advance live v_fp for odd row and next pair (ZERO SMS!)
        lms     plot_x, (CB_SPR_ZP_VSTEP)
        with    v_fp
        add     plot_x                          ; v_fp_odd
        from    v_fp
        hib                                     ; r0 = v_int_odd
        with    v_fp
        add     plot_x                          ; next pair v_fp

        cmp     v_int_e
        beq     @pair_x_same_go
        nop
@po_diff_row:
        lmult                                   ; mul_lo = v_int_odd (r0) * src_w
        with    mul_lo
        add     src_addr                        ; mul_lo = row_odd_ptr

        ; --- General Path: row_even != row_odd (R14-pipelined, 0-stall odd fetch!) ---
        move    plot_x, gx_start
        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        from    u_fp
        hib
        to      r14
        add     row_even
        move    r13, r15
@pair_x_diff:
        getc
        to      r14
        add     mul_lo
        with    u_fp
        add     mul_b
        plot
        from    u_fp
        hib
        getc
        to      r14
        add     row_even
        loop
        plot
        bra     @pair_next
        nop

        ; --- FAST_2Y Outer Loop (distant sprites: 4 LMS, 0 SMS, 1 ROM fetch/pair!) ---
@pair_loop_f2y:
        from    v_fp
        hib
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     src_addr, (CB_SPR_ZP_SRC_ADDR)
        from    src_addr
        to      row_even
        add     mul_lo
        lms     plot_x, (CB_SPR_ZP_VSTEP)       ; pre-doubled 2*v_step
        with    v_fp
        add     plot_x

@pair_x_same_go:
        ; --- Fast Path: row_even == row_odd (10 cycles / pair, ZERO R14 stalls!) ---
        move    plot_x, gx_start
        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        from    u_fp
        hib
        to      r14
        add     row_even
        with    u_fp
        add     mul_b
        move    r13, r15
@pair_x_same:
        getc
        from    u_fp
        hib
        to      r14
        add     row_even
        plot
        with    u_fp
        add     mul_b
        loop
        plot

@pair_next:
        inc     plot_y
        lms     r0, (CB_SPR_ZP_PAIR_CNT)        ; bit 15 = FAST_2Y, lo byte = gsu_y_end
        move    plot_x, r0
        lob
        cmp     plot_y
        beq     @pairs_done
        nop
        moves   plot_x, plot_x
        bmi     @pair_loop_f2y
        nop
        iwt     r15, #@pair_loop
        nop

@pairs_done:
        sms     (CB_SPR_ZP_VFP), v_fp           ; Commit final v_fp for optional Step D
@pairs_done_novfp:
        ; --- Step D: Optional Trailing Even Scanline (when rem_lines & 1 == 1) ---
        lms     r0, (CB_SPR_ZP_TRAIL)
        moves   r0, r0
        beq     @hot_ret
        nop
        move    plot_x, gx_start                ; plot_x = 2*lx0 (even col)

        ; --- Shared 100%-Cached Single-Scanline Loop (Step A & Step D!) ---
@single_line_go:
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      row_even
        add     mul_lo

        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        from    u_fp
        hib
        to      r14
        add     row_even
        with    u_fp
        add     mul_b
        move    r13, r15
@sl_x_norm:
        getc
        from    u_fp
        hib
        to      r14
        add     row_even
        plot
        with    u_fp
        add     mul_b
        loop
        inc     plot_x

        ; If mode == 2 (leading odd line), advance v_fp & y0 and resume at @lead_done!
        lms     r0, (CB_SPR_ZP_TRAIL)
        and     #2
        beq     @hot_ret
        nop
        lms     r0, (CB_SPR_ZP_VFP)
        lms     v_fp, (CB_SPR_ZP_VSTEP)
        add     v_fp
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
; In:       bkt_ptr = &ot_head[cur], bkt_rem = remaining buckets to scan (>= 1)
; Out:      head_node = head node ptr (0 if none),
;           CB_SPR_ZP_TMP0 = next bucket ptr, CB_SPR_ZP_TMP1 = rem after match
; Clobbers: r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_ot_find_nonempty bkt_ptr, bkt_rem : head_node
        move    r12, bkt_rem
        move    r13, r15
@ot_f_loop:
        to      head_node
        ldw     (bkt_ptr)
        moves   head_node, head_node
        bne     @ot_f_hit
        nop
        dec     bkt_ptr
        loop
        dec     bkt_ptr
        ibt     head_node, #0
        bra     @ot_f_store
        nop
@ot_f_hit:
        dec     bkt_ptr
        dec     bkt_ptr
        dec     r12
@ot_f_store:
        sms     (CB_SPR_ZP_TMP0), bkt_ptr
        sms     (CB_SPR_ZP_TMP1), r12
        return  head_node
endfunction

; ------------------------------------------------------------------------------
; _cb_mark_dirty_cached (lives INSIDE [cb_blit_cache_start .. cb_blit_cache_end]!)
; Updates ZP dirty column mask [cx0..cx1] (0..31) & per-column max bottom Y in
; pure cached registers with ZERO ROM reads and ZERO uncached calls!
; In:       cx0 (0..31), cx1 (0..31), cx0 <= cx1
; Out:      CB_SPR_ZP_DIRTY_LO/HI and CB_SPR_COL_MAX_Y updated
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_mark_dirty_cached cx0, cx1
        register col_ptr, max_y, tmp, mask_acc

        ; 1. Update exact per-column max bottom Y (CB_SPR_COL_MAX_Y[cx0..cx1]) inside 512B cache
        from    cx1
        sub     cx0
        add     #1
        move    r12, r0
        lms     max_y, (CB_SPR_ZP_Y1)
        iwt     col_ptr, #CB_SPR_COL_MAX_Y
        with    col_ptr
        add     cx0
        move    r13, r15
@md_maxy_loop:
        ldb     (col_ptr)
        cmp     max_y
        bge     @md_maxy_next
        nop
        from    max_y
        stb     (col_ptr)
@md_maxy_next:
        loop
        inc     col_ptr

        ; 2. Set dirty column mask bits [cx0..cx1] in CB_SPR_ZP_DIRTY_LO/HI
        from    cx0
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
        move    tmp, r0

        from    cx1
        sub     cx0
        add     #1
        move    r12, r0
        ibt     mask_acc, #0
        move    r0, tmp
        ibt     tmp, #16
        from    cx0
        cmp     tmp
        bge     @md_hi_start
        nop

        move    r13, r15
@md_lo_loop:
        to      mask_acc
        or      mask_acc
        add     r0
        beq     @md_cross_hi
        nop
        loop
        nop
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        or      mask_acc
        sms     (CB_SPR_ZP_DIRTY_LO), r0
        return

@md_cross_hi:
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        or      mask_acc
        sms     (CB_SPR_ZP_DIRTY_LO), r0
        dec     r12
        beq     @md_ret
        nop
        ibt     r0, #1
        ibt     mask_acc, #0

@md_hi_start:
        move    r13, r15
@md_hi_loop:
        to      mask_acc
        or      mask_acc
        loop
        add     r0
        lms     r0, (CB_SPR_ZP_DIRTY_HI)
        or      mask_acc
        sms     (CB_SPR_ZP_DIRTY_HI), r0
@md_ret:
        return
endfunction

cb_blit_cache_end:
.export cb_blit_cache_end

; ==============================================================================
; Shadow-Mode Fallback Kernel (Outside 512B Normal Cache Window)
; In:       CB_SPR_ZP_* populated, romb = src_bank, u_fp_start, gx_start, vis_w
; ==============================================================================
function _cb_blit_shadow_kernel u_fp_start, gx_start, vis_w
        register plot_x = r1, plot_y = r2, mul_lo = r4, mul_b = r6
        register row_even, u_fp, tmp

        ; Step A: Optional Leading Odd Scanline (shadow = color 1)
        lms     plot_y, (CB_SPR_ZP_Y0)
        from    plot_y
        and     #1
        beq     @sh_lead_done
        nop

        with    plot_y
        lsr
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     tmp, (CB_SPR_ZP_SRC_H_M1)
        cmp     tmp
        blt     @sh_lv_ok
        nop
        move    r0, tmp
@sh_lv_ok:
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      row_even
        add     mul_lo

        lms     r0, (CB_SPR_ZP_VFP)
        lms     tmp, (CB_SPR_ZP_VSTEP)
        add     tmp
        bcc     @sh_lvfp_st
        nop
        iwt     r0, #$FFFF
@sh_lvfp_st:
        sms     (CB_SPR_ZP_VFP), r0

        from    gx_start
        to      plot_x
        add     #1
        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        move    r13, r15
@sh_lead_x:
        from    u_fp
        hib
        to      r14
        add     row_even
        to      tmp
        getb
        moves   tmp, tmp
        beq     @sh_l0
        nop
        ibt     tmp, #1
@sh_l0:
        from    tmp
        color
        plot
        inc     plot_x
        with    u_fp
        add     mul_b
        loop
        nop

        lms     r0, (CB_SPR_ZP_Y0)
        inc     r0
        sms     (CB_SPR_ZP_Y0), r0

@sh_lead_done:
        lms     plot_y, (CB_SPR_ZP_Y0)
        lms     r0, (CB_SPR_ZP_Y1)
        sub     plot_y
        move    tmp, r0
        and     #1
        sms     (CB_SPR_ZP_TRAIL), r0
        with    plot_y
        lsr
        from    tmp
        lsr
        sms     (CB_SPR_ZP_PAIR_CNT), r0
        bne     @sh_pair_loop
        nop
        iwt     r15, #@sh_pairs_done
        nop

@sh_pair_loop:
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     tmp, (CB_SPR_ZP_SRC_H_M1)
        cmp     tmp
        blt     @sh_pe_ok
        nop
        move    r0, tmp
@sh_pe_ok:
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      row_even
        add     mul_lo

        lms     r0, (CB_SPR_ZP_VFP)
        lms     tmp, (CB_SPR_ZP_VSTEP)
        add     tmp
        bcc     @sh_pev_st
        nop
        iwt     r0, #$FFFF
@sh_pev_st:
        sms     (CB_SPR_ZP_VFP), r0

        hib
        lms     tmp, (CB_SPR_ZP_SRC_H_M1)
        cmp     tmp
        blt     @sh_po_ok
        nop
        move    r0, tmp
@sh_po_ok:
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        with    mul_lo
        add     r0

        lms     r0, (CB_SPR_ZP_VFP)
        lms     tmp, (CB_SPR_ZP_VSTEP)
        add     tmp
        bcc     @sh_pov_st
        nop
        iwt     r0, #$FFFF
@sh_pov_st:
        sms     (CB_SPR_ZP_VFP), r0

        move    plot_x, gx_start
        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        move    r13, r15
@sh_pair_x:
        from    u_fp
        hib
        to      r14
        add     row_even
        to      tmp
        getb
        moves   tmp, tmp
        beq     @sh_pe0
        nop
        ibt     tmp, #1
@sh_pe0:
        from    tmp
        color
        plot
        to      r14
        add     mul_lo
        to      tmp
        getb
        moves   tmp, tmp
        beq     @sh_po0
        nop
        ibt     tmp, #1
@sh_po0:
        from    tmp
        color
        plot
        with    u_fp
        add     mul_b
        loop
        nop

        inc     plot_y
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
        lms     tmp, (CB_SPR_ZP_SRC_H_M1)
        cmp     tmp
        blt     @sh_tv_ok
        nop
        move    r0, tmp
@sh_tv_ok:
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      row_even
        add     mul_lo

        move    plot_x, gx_start
        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_w
        move    r13, r15
@sh_trail_x:
        from    u_fp
        hib
        to      r14
        add     row_even
        to      tmp
        getb
        moves   tmp, tmp
        beq     @sh_t0
        nop
        ibt     tmp, #1
@sh_t0:
        from    tmp
        color
        plot
        inc     plot_x
        with    u_fp
        add     mul_b
        loop
        nop

@sh_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_blit_cmd
; Clips a single CbSpriteCmd, updates dirty_col_mask, initializes ZP blitter
; state, and dispatches into the pre-cached _cb_blit_hot_kernel (ZERO cache flush).
; In:       cmd_ptr = Bank $70 byte offset of CbSpriteCmd ($A200 + i*32)
; Out:      Pixels plotted; CB_SPR_ZP_DIRTY_LO/HI and CB_SPR_ZP_BLIT_CNT updated
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_blit_cmd cmd_ptr
        register mul_lo = r4, mul_b = r6
        register ptr, val_a, val_b, val_c, u_fp_start, gx_start, vis_w

        ; Fast-path dispatch for unclipped FX3-projected sprites (CB_SPR_FLAG_PRECLIPPED)
        ibt     r0, #CbSpriteCmd::flags
        to      ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)
        iwt     val_b, #CB_SPR_FLAG_PRECLIPPED
        from    val_a
        and     val_b
        bne     @pre_go
        nop
        iwt     r15, #@blit_general
        nop

@pre_go:
        sms     (CB_SPR_ZP_FLAGS), val_a
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::screen_x
        to      val_c
        ldw     (ptr)                           ; lx0 (0..127)
        sms     (CB_SPR_ZP_LX0), val_c
        sms     (CB_SPR_ZP_SCREEN_X), val_c
        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)                           ; y0 (24..175)
        sms     (CB_SPR_ZP_Y0), val_b
        inc     ptr
        inc     ptr
        to      vis_w
        ldw     (ptr)                           ; vis_w = dst_w
        sms     (CB_SPR_ZP_DST_W), vis_w
        inc     ptr
        inc     ptr
        ldw     (ptr)                           ; r0 = dst_h
        add     val_b
        sms     (CB_SPR_ZP_Y1), r0              ; y1 = y0 + dst_h
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_SPR_ZP_SRC_BANK), r0
        romb                                    ; src_bank (+0C)
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_SPR_ZP_SRC_ADDR), r0        ; src_addr (+0E)
        inc     ptr
        inc     ptr
        to      mul_lo
        ldw     (ptr)                           ; src_w (+10)
        sms     (CB_SPR_ZP_SRC_W), mul_lo
        inc     ptr
        inc     ptr
        ldw     (ptr)                           ; r0 = src_h (+12)
        dec     r0
        sms     (CB_SPR_ZP_SRC_H_M1), r0
        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)                           ; u_step (+14)
        inc     ptr
        inc     ptr
        ldw     (ptr)                           ; r0 = v_step (+16)
        sms     (CB_SPR_ZP_VSTEP), r0
        lsr                                     ; Half-texel vertical center bias
        sms     (CB_SPR_ZP_VFP), r0

        from    val_a
        and     #CB_SPR_FLAG_HFLIP
        bne     @pre_hflip
        nop
        sms     (CB_SPR_ZP_USTEP), val_b
        from    val_b
        to      u_fp_start
        lsr                                     ; Half-texel horizontal center bias
        bra     @pre_dirty
        nop
@pre_hflip:
        ibt     r0, #0
        sub     val_b
        sms     (CB_SPR_ZP_USTEP), r0
        from    mul_lo
        lob
        swap
        sub     #1
        move    u_fp_start, r0
@pre_dirty:
        lms     r0, (CB_SPR_ZP_BLIT_CNT)
        inc     r0
        sms     (CB_SPR_ZP_BLIT_CNT), r0
        move    gx_start, val_c
        with    gx_start
        add     gx_start                        ; gx_start = 2 * lx0
        from    val_c
        to      val_a
        add     vis_w
        sms     (CB_SPR_ZP_LX1), val_a
        dec     val_a                           ; lx1 - 1
        move    ptr, val_c
        with    ptr
        lsr
        with    ptr
        lsr                                     ; cx0 = lx0 >> 2
        with    val_a
        lsr
        with    val_a
        lsr                                     ; cx1 = (lx1 - 1) >> 2
        call    _cb_mark_dirty_cached ptr, val_a
        ; Direct cached hot-kernel fast-path for tiny sprites (vis_w < 6) or wide
        ; banners/grandstands (src_w >= 160) — skips uncached footer dispatch!
        ibt     r0, #6
        from    vis_w
        cmp     r0
        blt     @pre_direct_hot
        nop
        lms     r0, (CB_SPR_ZP_SRC_W)
        iwt     ptr, #160
        cmp     ptr
        bge     @pre_direct_hot
        nop
        call    _cb_blit_dispatch_normal u_fp_start, gx_start, vis_w
        return
@pre_direct_hot:
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        call    _cb_blit_hot_kernel u_fp_start, gx_start, vis_w
        return

@blit_general:
        ; 1. Sequential read of screen_x (+04), screen_y (+06), dst_w (+08), dst_h (+0A)
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::screen_x
        to      val_c
        ldw     (ptr)                           ; screen_x
        sms     (CB_SPR_ZP_SCREEN_X), val_c
        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)                           ; screen_y
        inc     ptr
        inc     ptr
        to      u_fp_start
        ldw     (ptr)                           ; dst_w
        sms     (CB_SPR_ZP_DST_W), u_fp_start
        moves   u_fp_start, u_fp_start
        bmi     @early_exit_top
        nop
        beq     @early_exit_top
        nop

        ; Horizontal logical clip [0 .. 127] (lx1 in [1 .. 128])
        with    u_fp_start
        add     val_c                           ; screen_x + dst_w
        move    val_a, val_c
        moves   val_a, val_a
        bpl     @lx0_ok
        nop
        ibt     val_a, #0
@lx0_ok:
        iwt     mul_lo, #CB_LOGICAL_W
        from    u_fp_start
        cmp     mul_lo
        blt     @lx1_ok
        nop
        move    u_fp_start, mul_lo
@lx1_ok:
        from    val_a
        cmp     u_fp_start
        blt     @lx_vis_ok
        nop
@early_exit_top:
        iwt     r15, #blit_done
        nop
@lx_vis_ok:
        sms     (CB_SPR_ZP_LX0), val_a
        from    val_a
        sub     val_c                           ; r0 = dx = lx0 - screen_x (>= 0)
        sms     (CB_SPR_ZP_TMP1), r0
        from    u_fp_start
        to      vis_w
        sub     val_a                           ; vis_w (>= 1)
        sms     (CB_SPR_ZP_TMP0), u_fp_start    ; temp save lx1 for dirty-col mark

        ; dst_h (+0A)
        inc     ptr
        inc     ptr
        to      u_fp_start
        ldw     (ptr)                           ; dst_h
        moves   u_fp_start, u_fp_start
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        with    u_fp_start
        add     val_b                           ; y_bot_excl = screen_y + dst_h

        ; 2. Sequential read of src_bank (+0C), src_addr (+0E), src_w (+10), src_h (+12)
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_SPR_ZP_SRC_BANK), r0
        romb                                    ; bind sprite ROM bank early
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_SPR_ZP_SRC_ADDR), r0
        inc     ptr
        inc     ptr
        to      val_a
        ldw     (ptr)                           ; src_w
        moves   val_a, val_a
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        sms     (CB_SPR_ZP_SRC_W), val_a
        inc     ptr
        inc     ptr
        to      val_a
        ldw     (ptr)                           ; src_h
        moves   val_a, val_a
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        from    val_a
        sub     #1
        sms     (CB_SPR_ZP_SRC_H_M1), r0

        ; u_step (+14), v_step (+16), flags (+18), clip_bottom (+1A)
        inc     ptr
        inc     ptr
        to      val_c
        ldw     (ptr)                           ; u_step (temp)
        inc     ptr
        inc     ptr
        to      mul_b
        ldw     (ptr)                           ; v_step
        sms     (CB_SPR_ZP_VSTEP), mul_b
        inc     ptr
        inc     ptr
        to      val_a
        ldw     (ptr)                           ; flags
        sms     (CB_SPR_ZP_FLAGS), val_a
        inc     ptr
        inc     ptr
        to      mul_lo
        ldw     (ptr)                           ; clip_bottom
        moves   mul_lo, mul_lo
        bne     @have_clip_bot
        nop
        iwt     mul_lo, #CB_SCREEN_H
        bra     @clip_bot_clamped
        nop

@early_exit_tramp:
        iwt     r15, #blit_done
        nop

@have_clip_bot:
        iwt     ptr, #CB_SCREEN_H
        from    mul_lo
        cmp     ptr
        blt     @clip_bot_clamped
        nop
        move    mul_lo, ptr
@clip_bot_clamped:

        ; 3. Optional hill-crest clip_y[176] ($70:1C00)
        from    val_a
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     @no_hill_clip
        nop

        from    u_fp_start
        to      ptr
        sub     #1
        moves   ptr, ptr
        bpl     @foot_nonneg
        nop
        ibt     ptr, #0
@foot_nonneg:
        iwt     val_a, #(CB_SCREEN_H - 1)
        from    ptr
        cmp     val_a
        blt     @foot_clamped
        nop
        move    ptr, val_a
@foot_clamped:
        iwt     val_a, #CB_SRAM_CLIP_Y_OFF
        with    ptr
        add     val_a
        to      val_a
        ldb     (ptr)
        from    val_a
        cmp     mul_lo
        bge     @no_hill_clip
        nop
        move    mul_lo, val_a
@no_hill_clip:

        ; y0 = max(24, screen_y) -> val_a; y1 = min(y_bot_excl, clip_bottom) -> u_fp_start
        move    val_a, val_b
        ibt     ptr, #CB_SPR_TOP_CLIP_Y
        from    val_a
        cmp     ptr
        bge     @y0_ok
        nop
        move    val_a, ptr
@y0_ok:
        from    mul_lo
        cmp     u_fp_start
        bge     @y1_ok
        nop
        move    u_fp_start, mul_lo
@y1_ok:
        from    val_a
        cmp     u_fp_start
        bge     @early_exit_tramp
        nop
        sms     (CB_SPR_ZP_Y0), val_a
        sms     (CB_SPR_ZP_Y1), u_fp_start

        ; 4. Compute initial v_fp at y0: dy = y0 (val_a) - screen_y (val_b) (>= 0)
        from    val_a
        sub     val_b
        beq     @vfp_zero
        nop
        moves   mul_b, mul_b
        bpl     @vfp_do_lmult
        nop
        sub     #1
        bne     @vfp_sat
        nop
        move    mul_lo, mul_b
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
        iwt     mul_lo, #$FFFF
        bra     @vfp_done
        nop
@vfp_zero:
        ibt     mul_lo, #0
@vfp_done:
        ; Half-texel vertical center bias (v_fp += v_step >> 1) for crisp sign/font sampling
        from    mul_b
        lsr
        add     mul_lo
        bcc     @vfp_bias_ok
        nop
        iwt     r0, #$FFFF
@vfp_bias_ok:
        sms     (CB_SPR_ZP_VFP), r0

        ; 5. Compute dx_off = dx (ZP_TMP1) * u_step (val_c) -> mul_lo
        move    val_b, val_c                    ; u_step
        lms     r0, (CB_SPR_ZP_TMP1)            ; r0 = dx = lx0 - screen_x
        moves   r0, r0
        beq     @ufp_off_zero
        nop
        move    mul_b, val_b
        moves   mul_b, mul_b
        bpl     @ufp_do_lmult
        nop
        sub     #1
        bne     @ufp_sat
        nop
        move    mul_lo, mul_b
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
        iwt     mul_lo, #$FFFF
        bra     @ufp_off_done
        nop
@ufp_off_zero:
        ibt     mul_lo, #0
@ufp_off_done:

        ; Configure u_fp_start and u_step_eff (CB_SPR_ZP_USTEP)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_HFLIP
        bne     @blit_cfg_hflip
        nop

        sms     (CB_SPR_ZP_USTEP), val_b
        ; Half-texel horizontal center bias (u_fp += u_step >> 1)
        from    val_b
        lsr
        to      u_fp_start
        add     mul_lo
        bra     @blit_mark_dirty
        nop

@blit_cfg_hflip:
        ibt     r0, #0
        sub     val_b
        sms     (CB_SPR_ZP_USTEP), r0

        lms     r0, (CB_SPR_ZP_SRC_W)
        lob
        swap
        sub     #1
        sub     mul_lo
        bcs     @hflip_ufp_ok
        nop
        ibt     r0, #0
@hflip_ufp_ok:
        move    u_fp_start, r0

@blit_mark_dirty:
        ; 6. Increment ZP blit counter & mark dirty columns [lx0>>2 .. (lx1-1)>>2]
        lms     r0, (CB_SPR_ZP_BLIT_CNT)
        inc     r0
        sms     (CB_SPR_ZP_BLIT_CNT), r0

        lms     ptr, (CB_SPR_ZP_LX0)
        move    gx_start, ptr
        with    gx_start
        add     gx_start                        ; gx_start = 2 * lx0
        with    ptr
        lsr
        with    ptr
        lsr                                     ; cx0 = lx0 >> 2
        lms     val_a, (CB_SPR_ZP_TMP0)         ; lx1
        sms     (CB_SPR_ZP_LX1), val_a
        dec     val_a
        with    val_a
        lsr
        with    val_a
        lsr                                     ; cx1 = (lx1 - 1) >> 2
        call    _cb_mark_dirty_cached ptr, val_a

        ; 7. Dispatch into cached blitter kernel (CMODE already normal!)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_SHADOW
        bne     @do_shadow_blit
        nop
        ibt     r0, #6
        from    vis_w
        cmp     r0
        blt     @gen_direct_hot
        nop
        lms     r0, (CB_SPR_ZP_SRC_W)
        iwt     ptr, #160
        cmp     ptr
        bge     @gen_direct_hot
        nop
        call    _cb_blit_dispatch_normal u_fp_start, gx_start, vis_w
        bra     blit_done
        nop
@gen_direct_hot:
        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0
        call    _cb_blit_hot_kernel u_fp_start, gx_start, vis_w
        bra     blit_done
        nop
@do_shadow_blit:
        call    _cb_blit_shadow_kernel u_fp_start, gx_start, vis_w

blit_done:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_blit_dispatch_normal (resides OUTSIDE 512B cache — runs ONCE per sprite!)
; Reads the 4-byte [split_v, min_x, max_x, 0] footer at src_addr + src_w * src_h
; when src_bank >= $48 && vis_w >= 6:
;   - split_v == 0: sets SPLIT_V = $7FFF (full-width)
;   - split_v == 1: trims u_fp_start/gx_start/vis_w immediately (e.g. Crowds)
;   - split_v >= 2: precomputes TRUNK_UFP/GX/W and sets SPLIT_V = split_v (Palms)
; Then calls 100%-512B-cached _cb_blit_hot_kernel (with cached Step A/C/D!).
; In:       CB_SPR_ZP_* populated, romb = src_bank, u_fp_start, gx_start, vis_w
; ------------------------------------------------------------------------------
function _cb_blit_dispatch_normal u_fp_start, gx_start, vis_w
        register mul_lo = r4, mul_b = r6
        register tmp, val_a, split_v, min_x, max_x, t_ufp

        iwt     r0, #$7FFF
        sms     (CB_SPR_ZP_SPLIT_V), r0

        ibt     r0, #6
        from    vis_w
        cmp     r0
        blt     @dn_go_tramp
        nop
        lms     r0, (CB_SPR_ZP_SRC_BANK)
        iwt     tmp, #CB_ROM_BANK_SPR_A_START
        cmp     tmp
        blt     @dn_go_tramp
        nop
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        iwt     r0, #256
        from    mul_b
        cmp     r0
        bge     @dn_go_tramp
        nop

        ; Read 3-byte footer [split_v, min_x, max_x] at src_addr + src_w * src_h
        lms     r0, (CB_SPR_ZP_SRC_H_M1)
        inc     r0
        lmult                                   ; mul_lo = src_w * src_h
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r14
        add     mul_lo
        to      split_v
        getb                                    ; split_v (0=off, 1=full-trim, 2..254=trunk)
        moves   split_v, split_v
        bne     @dn_have_span
        nop
@dn_go_tramp:
        iwt     r15, #@dn_go
        nop
@dn_have_span:
        inc     r14
        to      min_x
        getb
        inc     r14
        to      max_x
        getb

        ; HFLIP mirror [min_x, max_x] around (src_w - 1)
        lms     r0, (CB_SPR_ZP_FLAGS)
        and     #CB_SPR_FLAG_HFLIP
        beq     @dn_no_hf
        nop
        from    mul_b
        to      tmp
        sub     #1                              ; src_w - 1
        from    tmp
        to      t_ufp
        sub     max_x
        from    tmp
        to      max_x
        sub     min_x
        move    min_x, t_ufp
@dn_no_hf:
        ; Compute k_scale = (dst_w * reciprocal_table[src_w]) >> 8 -> mul_b
        ibt     r0, #CB_GSU_PBR
        romb
        from    mul_b
        add     mul_b
        iwt     val_a, #.loword(reciprocal_table)
        to      r14
        add     val_a
        to      mul_b
        getb
        inc     r14
        with    mul_b
        getbh
        lms     val_a, (CB_SPR_ZP_DST_W)
        cb_lmult val_a, mul_b                   ; mul_b = k_scale (Q8.8)

        ; Restore ROMBR = src_bank right away
        lms     r0, (CB_SPR_ZP_SRC_BANK)
        romb

        ; Map [min_x, max_x] -> [trunk_lx0 (min_x), trunk_lx1 (max_x))
        lms     t_ufp, (CB_SPR_ZP_SCREEN_X)
        from    min_x
        lmult                                   ; mul_lo = min_x * k_scale
        from    mul_lo
        hib
        dec     r0
        to      min_x
        add     t_ufp                           ; screen_x + dx_l
        lms     tmp, (CB_SPR_ZP_LX0)
        from    min_x
        cmp     tmp
        bge     @dn_l_ok
        nop
        move    min_x, tmp                      ; trunk_lx0
@dn_l_ok:
        from    max_x
        lmult                                   ; mul_lo = max_x * k_scale
        from    mul_lo
        hib
        add     #2
        to      max_x
        add     t_ufp                           ; screen_x + dx_r
        lms     r0, (CB_SPR_ZP_LX1)
        from    max_x
        cmp     r0
        blt     @dn_r_ok
        nop
        move    max_x, r0                       ; trunk_lx1
@dn_r_ok:
        with    max_x
        sub     min_x                           ; trunk_w
        moves   max_x, max_x
        bpl     @dn_tw_ok
        nop
        ibt     max_x, #0
@dn_tw_ok:
        ; Compute trunk_ufp (t_ufp) & trunk_gx (val_a) from skip_px = trunk_lx0 - lx0
        with    min_x
        sub     tmp                             ; skip_px (>= 0)
        beq     @dn_noskip
        nop
        lms     mul_b, (CB_SPR_ZP_USTEP)
        from    min_x
        lmult                                   ; mul_lo = skip_px * u_step_eff
        from    u_fp_start
        to      t_ufp
        add     mul_lo                          ; trunk_ufp
        from    min_x
        add     min_x
        to      val_a
        add     gx_start                        ; trunk_gx
        bra     @dn_apply
        nop
@dn_noskip:
        move    t_ufp, u_fp_start
        move    val_a, gx_start

@dn_apply:
        ; If split_v == 1 (full-height trim) OR starting v_fp >> 8 >= split_v, trim immediately!
        ibt     r0, #1
        from    split_v
        cmp     r0
        beq     @dn_trim_now
        nop
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        cmp     split_v
        blt     @dn_defer_trunk
        nop
@dn_trim_now:
        moves   max_x, max_x
        bne     @dn_trim_set
        nop
        return                                  ; 100% horizontally clipped!
@dn_trim_set:
        move    u_fp_start, t_ufp
        move    gx_start, val_a
        move    vis_w, max_x
        bra     @dn_go
        nop

@dn_defer_trunk:
        sms     (CB_SPR_ZP_TRUNK_UFP), t_ufp
        sms     (CB_SPR_ZP_TRUNK_GX), val_a
        sms     (CB_SPR_ZP_TRUNK_W), max_x
        sms     (CB_SPR_ZP_SPLIT_V), split_v

@dn_go:
        call    _cb_blit_hot_kernel u_fp_start, gx_start, vis_w
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_walk_ot_range
; Primes the 512B blitter cache ONCE, then walks Z-radix OT buckets from
; start_bkt (farthest) down to end_bkt (nearest) inclusive, dispatching
; CbSpriteCmd ($A200..$B1FF) to cb_sprite_blit_cmd and Pass 1 conditional OBJ
; vehicle punch proxies ($B240..$B27F) to _cb_maybe_punch_obj.
; In:       start_bkt (0..255), end_bkt (0..256)
; Out:      All commands in [end_bkt .. start_bkt] rendered far-to-near
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_walk_ot_range start_bkt, end_bkt
        register tmp, bkt_ptr, bkt_rem, node_ptr

        ; Tighten [end_bkt .. start_bkt] against actual [CB_SPR_OT_MIN_BKT .. CB_SPR_OT_MAX_BKT]
        lm      tmp, (CB_SPR_OT_MAX_BKT)
        from    tmp
        cmp     start_bkt
        bge     @w_hi_ok
        nop
        move    start_bkt, tmp
@w_hi_ok:
        lm      tmp, (CB_SPR_OT_MIN_BKT)
        from    end_bkt
        cmp     tmp
        bge     @w_lo_ok
        nop
        move    end_bkt, tmp
@w_lo_ok:
        from    start_bkt
        cmp     end_bkt
        bge     @walk_has_range
        nop
        return
@walk_has_range:

        ; Compute starting &ot_head[start_bkt] -> CB_SPR_OT_BUCKET_CUR and count -> CB_SPR_OT_BUCKET_END
        from    start_bkt
        sub     end_bkt
        add     #1
        sm      (CB_SPR_OT_BUCKET_END), r0      ; remaining bucket count (>= 1)

        from    start_bkt
        add     start_bkt
        iwt     tmp, #CB_SRAM_OT_HEAD_OFF
        add     tmp
        sm      (CB_SPR_OT_BUCKET_CUR), r0      ; &ot_head[start_bkt]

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
        lm      bkt_rem, (CB_SPR_OT_BUCKET_END)
        moves   bkt_rem, bkt_rem
        beq     @walk_flush_ret
        nop
        bmi     @walk_flush_ret
        nop
        lm      bkt_ptr, (CB_SPR_OT_BUCKET_CUR)
        call    _cb_ot_find_nonempty bkt_ptr, bkt_rem : node_ptr
        lms     r0, (CB_SPR_ZP_TMP0)
        sm      (CB_SPR_OT_BUCKET_CUR), r0
        lms     r0, (CB_SPR_ZP_TMP1)
        sm      (CB_SPR_OT_BUCKET_END), r0

@node_loop:
        moves   node_ptr, node_ptr
        beq     @bucket_loop
        nop

        ldw     (node_ptr)
        sm      (CB_SPR_OT_NODE_NEXT), r0

        ; Dispatch: $A200..$B1FF -> CbSpriteCmd, >= $B240 -> CB_OBJ_PUNCH_NODES proxy
        iwt     tmp, #CB_OBJ_PUNCH_NODES
        from    node_ptr
        cmp     tmp
        bge     @do_obj_punch
        nop
        call    cb_sprite_blit_cmd node_ptr
        bra     @after_node
        nop
@do_obj_punch:
        call    _cb_maybe_punch_obj node_ptr
@after_node:
        lm      node_ptr, (CB_SPR_OT_NODE_NEXT)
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
; before invoking cb_punch_obj_vehicle. Skips punching empty BG1 zeros; because
; cb_punch_obj_vehicle has no `cache` instruction, CBR stays locked on the 512B
; blitter window without re-priming!
; In:       proxy_node = proxy node ptr in CB_OBJ_PUNCH_NODES
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_maybe_punch_obj proxy_node
        register ptr, veh_cmd, veh_y0, lx0, lx1, col_cnt

        from    proxy_node
        to      ptr
        add     #2
        to      veh_cmd
        ldw     (ptr)                           ; veh_cmd_ptr

        ; veh_y0 = max(24, veh.screen_y)
        ibt     r0, #CbObjVehicleCmd::screen_y
        to      ptr
        add     veh_cmd
        to      veh_y0
        ldw     (ptr)
        ibt     ptr, #CB_SPR_TOP_CLIP_Y
        from    veh_y0
        cmp     ptr
        bge     @op_y_ok
        nop
        move    veh_y0, ptr
@op_y_ok:
        ; Compute vehicle column span [cx0 .. cx1] from screen_lx & punch_lw
        ibt     r0, #CbObjVehicleCmd::screen_lx
        to      ptr
        add     veh_cmd
        to      lx0
        ldw     (ptr)                           ; screen_lx
        ibt     r0, #CbObjVehicleCmd::punch_lw
        to      ptr
        add     veh_cmd
        to      lx1
        ldw     (ptr)                           ; punch_lw
        moves   lx1, lx1
        bmi     @op_skip_ret
        nop
        beq     @op_skip_ret
        nop
        with    lx1
        add     lx0
        dec     lx1                             ; lx1_incl

        moves   lx0, lx0
        bpl     @op_lx0_ok
        nop
        ibt     lx0, #0
@op_lx0_ok:
        iwt     ptr, #(CB_LOGICAL_W - 1)
        from    lx1
        cmp     ptr
        blt     @op_lx1_ok
        nop
        move    lx1, ptr
@op_lx1_ok:
        from    lx1
        cmp     lx0
        blt     @op_skip_ret
        nop
        with    lx0
        lsr
        with    lx0
        lsr                                     ; cx0 (0..31)
        with    lx1
        lsr
        with    lx1
        lsr                                     ; cx1 (0..31)
        from    lx1
        sub     lx0
        to      col_cnt
        add     #1                              ; col count (1..32)
        inc     veh_y0                          ; veh_y0 + 1 (test MAX_Y >= veh_y0 + 1)
        iwt     ptr, #CB_SPR_COL_MAX_Y
        with    ptr
        add     lx0
@op_col_chk:
        ldb     (ptr)
        cmp     veh_y0
        bge     @op_do_punch                    ; BG1 sprite reached strictly below veh top Y!
        nop
        inc     ptr
        dec     col_cnt
        bne     @op_col_chk
        nop
        bra     @op_skip_ret
        nop

@op_do_punch:
        lms     r0, (CB_SPR_ZP_DIRTY_LO)
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        lms     r0, (CB_SPR_ZP_DIRTY_HI)
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        call    cb_punch_obj_vehicle proxy_node
        ibt     r0, #CB_CMODE_NORMAL
        cmode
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
        register fer_y, lx0, lx1, ptr, col_cnt

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        bne     @fm_do_check
        nop
        call    cb_punch_ferrari_mask
        return
@fm_do_check:
        lm      fer_y, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_y)
        ibt     ptr, #CB_SPR_TOP_CLIP_Y
        from    fer_y
        cmp     ptr
        bge     @fm_y_ok
        nop
        move    fer_y, ptr
@fm_y_ok:
        lm      lx0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_x)
        moves   lx0, lx0
        bpl     @fm_x0_ok
        nop
        ibt     lx0, #0
@fm_x0_ok:
        iwt     ptr, #44
        from    lx0
        add     ptr
        iwt     lx1, #(CB_LOGICAL_W - 1)
        cmp     lx1
        blt     @fm_x1_ok
        nop
        move    r0, lx1
@fm_x1_ok:
        move    lx1, r0
        with    lx0
        lsr
        with    lx0
        lsr                                     ; cx0 (0..31)
        with    lx1
        lsr
        with    lx1
        lsr                                     ; cx1 (0..31)
        from    lx1
        sub     lx0
        to      col_cnt
        add     #1
        inc     fer_y                           ; ferrari_y + 1
        iwt     ptr, #CB_SPR_COL_MAX_Y
        with    ptr
        add     lx0
@fm_col_chk:
        ldb     (ptr)
        cmp     fer_y
        bge     @fm_do_punch
        nop
        inc     ptr
        dec     col_cnt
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
; Out:      z_clamped = clamped z_player (0..255)
; Clobbers: r0, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_clamp_z_player : z_clamped
        lm      z_clamped, (CB_SRAM_DESC_OFF + CannonballSceneDesc::z_player)
        moves   z_clamped, z_clamped
        bpl     @zp_nonneg
        nop
        ibt     z_clamped, #0
        return  z_clamped
@zp_nonneg:
        from    z_clamped
        hib
        beq     @zp_ok
        nop
        iwt     z_clamped, #255
@zp_ok:
        return  z_clamped
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_render_frame
; Top-level SuperFX 3 sprite pipeline for CB_CMD_RENDER_FRAME:
;   1. Initializes per-buffer dirty sentinel ($CB52) if needed.
;   2. Optional differential FB clear (cb_sprite_clear_fb) if CB_FLAG_CLEAR_FB.
;   3. If CB_FLAG_DRAW_SPRITES: builds 256-bucket Z-radix OT (including active
;      CbObjVehicleCmd conditional punch proxies) and runs Far pass (255..z_player+1).
;   4. If (desc.flags & CB_FLAG_PUNCH_MASK) and (desc.ferrari_mask_fl & 2):
;      runs single-pass _cb_maybe_punch_ferrari (restores CMODE = $00).
;   5. If CB_FLAG_DRAW_SPRITES: runs Near pass (z_player..0).
;   6. Computes differential dirty union final_dirty = prev_dirty[back_buf] | cur_dirty,
;      updates prev_dirty[back_buf], and writes dirty_lo, dirty_hi, dirty_cnt,
;      spr_cnt, and frame_id to CB_OUT[back_buf].
; In:       CannonballSceneDesc at $70:0200, cb_render_queue at $70:A200
; Out:      Active FB rendered, CB_OUT[back_buf] populated
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_render_frame
        register ptr, z_pl, start_bkt, end_bkt
        register cur_lo, cur_hi, fin_lo, fin_hi, src_p, dst_p, out_base, dirty_cnt

        call    cb_sprite_init_dirty_if_needed

        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ibt     r0, #0
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        sm      (CB_SPR_BLIT_COUNT), r0
        iwt     ptr, #CB_SPR_COL_MAX_Y
        ibt     r12, #16
        move    r13, r15
        stw     (ptr)
        inc     ptr
        loop
        inc     ptr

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
        call    cb_sprite_clamp_z_player : z_pl
        iwt     start_bkt, #(CB_OT_BUCKETS - 1)
        from    z_pl
        to      end_bkt
        add     #1
        call    cb_sprite_walk_ot_range start_bkt, end_bkt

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

        call    cb_sprite_clamp_z_player : start_bkt
        ibt     end_bkt, #0
        call    cb_sprite_walk_ot_range start_bkt, end_bkt

@finalize_frame:
        ; 5. Restore CMODE = normal (dual rpix flush runs at top-level GSU stop)
        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ; 6. Compute final_dirty = prev_dirty[back_buf] | cur_dirty,
        ;    update prev_dirty[back_buf], and populate CB_OUT[back_buf]
        lm      cur_lo, (CB_SPR_CUR_DIRTY_LO)
        lm      cur_hi, (CB_SPR_CUR_DIRTY_HI)

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @fin_buf1
        nop

        lm      fin_lo, (CB_SPR_PREV_DIRTY_LO0)
        lm      fin_hi, (CB_SPR_PREV_DIRTY_HI0)
        with    fin_lo
        or      cur_lo
        with    fin_hi
        or      cur_hi

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd0
        nop
        sm      (CB_SPR_PREV_DIRTY_LO0), cur_lo
        sm      (CB_SPR_PREV_DIRTY_HI0), cur_hi
        ; Save per-column max bottom Y for FB0 next-frame adaptive clear (16 words = 32 B)
        iwt     src_p, #CB_SPR_COL_MAX_Y
        iwt     dst_p, #CB_SPR_PREV_MAXY0
        ibt     r12, #16
        move    r13, r15
        ldw     (src_p)
        stw     (dst_p)
        inc     src_p
        inc     src_p
        inc     dst_p
        loop
        inc     dst_p
        bra     @write_out0
        nop
@no_clr_upd0:
        sm      (CB_SPR_PREV_DIRTY_LO0), fin_lo
        sm      (CB_SPR_PREV_DIRTY_HI0), fin_hi
@write_out0:
        iwt     out_base, #CB_SRAM_OUT0_OFF
        bra     @emit_out_fields
        nop

@fin_buf1:
        lm      fin_lo, (CB_SPR_PREV_DIRTY_LO1)
        lm      fin_hi, (CB_SPR_PREV_DIRTY_HI1)
        with    fin_lo
        or      cur_lo
        with    fin_hi
        or      cur_hi

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd1
        nop
        sm      (CB_SPR_PREV_DIRTY_LO1), cur_lo
        sm      (CB_SPR_PREV_DIRTY_HI1), cur_hi
        ; Save per-column max bottom Y for FB1 next-frame adaptive clear (16 words = 32 B)
        iwt     src_p, #CB_SPR_COL_MAX_Y
        iwt     dst_p, #CB_SPR_PREV_MAXY1
        ibt     r12, #16
        move    r13, r15
        ldw     (src_p)
        stw     (dst_p)
        inc     src_p
        inc     src_p
        inc     dst_p
        loop
        inc     dst_p
        bra     @write_out1
        nop
@no_clr_upd1:
        sm      (CB_SPR_PREV_DIRTY_LO1), fin_lo
        sm      (CB_SPR_PREV_DIRTY_HI1), fin_hi
@write_out1:
        iwt     out_base, #CB_SRAM_OUT1_OFF

@emit_out_fields:
        ; Write final_dirty (fin_lo, fin_hi) to CB_OUT[back_buf]
        iwt     ptr, #CB_OUT_DIRTY_LO_OFF
        with    ptr
        add     out_base
        from    fin_lo
        stw     (ptr)
        inc     ptr
        inc     ptr
        from    fin_hi
        stw     (ptr)

        ; Compute popcount32(fin_lo, fin_hi) -> dirty_cnt
        call    cb_sprite_popcount32 fin_lo, fin_hi : dirty_cnt
        iwt     ptr, #CB_OUT_DIRTY_CNT_OFF
        with    ptr
        add     out_base
        from    dirty_cnt
        stw     (ptr)

        ; Write blitted sprite count -> CB_OUT_SPR_CNT_OFF
        lm      r0, (CB_SPR_BLIT_COUNT)
        iwt     ptr, #CB_OUT_SPR_CNT_OFF
        with    ptr
        add     out_base
        stw     (ptr)

        ; Echo frame_id -> CB_OUT_FRAME_ID_OFF
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::frame_id)
        iwt     ptr, #CB_OUT_FRAME_ID_OFF
        with    ptr
        add     out_base
        stw     (ptr)

        return
endfunction

.endif ; __CB_SPRITE_BLIT_I__
