; ==============================================================================
; cb_road_yclip.i — Clean-Room FX3 ORoad Elevation, Scanline Row & Hill-Crest Clip
;
; Mirrors tools/gen_golden_vectors.py::oroad_project_y_and_clip and populates:
;   - CB_SCR_ROAD_Y      ($70:D400..$70:D7FF, 512 signed words)
;   - CB_SRAM_CLIP_Y_OFF ($70:1C00..$70:1CBF, 192 bytes, values 0..192)
;   - CB_ROAD_SCREEN_CX_OFF ($70:C000..$70:C17F, 192 signed words: active highway/road center X)
;   - CB_ROAD_SCAN_ROWS_OFF ($70:C180..$70:C23F, 192 bytes: 0..255 or $FF sky)
; ==============================================================================

.ifndef ::__CB_ROAD_YCLIP_DEFINED__
::__CB_ROAD_YCLIP_DEFINED__ = 1

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; cb_road_project_y_and_clip
; Projects 512 road_y entries, resolves horizon_snes_y, maps 192 active SNES
; scanlines to road rows, computes per-scanline hill-crest clip_y[192], and
; exports cb_road_screen_cx[192] + cb_road_scan_rows[192] for sprite alignment.
; In:       CannonballSceneDesc elevation fields & CB_SCR_ROAD0_H populated
; Out:      CB_ZP_HORIZON_SNES, clip_y[192], screen_cx[192], scan_rows[192]
; Clobbers: r0, r4, r6, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_road_project_y_and_clip
        register mul_b = r6, mul_lo = r4
        register h_start, h_end, h_base, tmp
        register desc_ptr, prev_ptr, hd_cnt, hd_a, hd_b
        register prod_hi, sec0, rem, half

        ; 1. Resolve height_start (0 -> $0100), height_end (0 -> $0100), horizon_base (0 -> $0240)
        lm      h_start, (CB_SRAM_DESC_OFF + CB_DESC_HEIGHT_START_OFF)
        moves   r0, h_start
        bne     @hs_ok
        nop
        iwt     h_start, #$0100
@hs_ok:
        iwt     tmp, #$0100
        from    h_start
        sub     tmp
        sms     (CB_ZP_D1), r0                  ; CB_ZP_D1 = (height_start - $0100)

        lm      h_end, (CB_SRAM_DESC_OFF + CB_DESC_HEIGHT_END_OFF)
        moves   r0, h_end
        bne     @he_ok
        nop
        iwt     h_end, #$0100
@he_ok:

        lm      h_base, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_base)
        moves   r0, h_base
        bne     @hb_ok
        nop
        iwt     h_base, #$0240
@hb_ok:
        ; Fast elevation cache check: if (height_start, height_end, horizon_base, hill_deltas[0..5])
        ; match previous frame, CB_SCR_ROAD_Y / SCAN_ROWS_W / CLIP_Y_W and HORIZON_SNES are exact!
        lm      r0, (CB_SCR_Y_CACHE_MAGIC)
        iwt     tmp, #CB_SCR_CACHE_MAGIC_VAL
        cmp     tmp
        bne     @y_cache_miss
        nop
        lm      tmp, (CB_SCR_PREV_HSTART)
        from    h_start
        cmp     tmp
        bne     @y_cache_miss
        nop
        lm      tmp, (CB_SCR_PREV_HEND)
        from    h_end
        cmp     tmp
        bne     @y_cache_miss
        nop
        lm      tmp, (CB_SCR_PREV_HBASE)
        from    h_base
        cmp     tmp
        bne     @y_cache_miss
        nop

        ; Compare 6 signed hill_deltas[0..5]
        iwt     desc_ptr, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        iwt     prev_ptr, #CB_SCR_PREV_HD0
        ibt     hd_cnt, #6
@y_chk_hd:
        to      hd_a
        ldw     (desc_ptr)
        to      hd_b
        ldw     (prev_ptr)
        from    hd_a
        cmp     hd_b
        bne     @y_cache_miss
        nop
        inc     desc_ptr
        inc     desc_ptr
        inc     prev_ptr
        inc     prev_ptr
        dec     hd_cnt
        bne     @y_chk_hd
        nop

        ; Elevation cache HIT! Restore CB_ZP_HORIZON_SNES & CB_ZP_ROAD_TOP and jump straight to export!
        lm      r0, (CB_SCR_CACHED_HORZ)
        sms     (CB_ZP_HORIZON_SNES), r0
        lm      r0, (CB_SCR_CACHED_RTOP)
        sms     (CB_ZP_ROAD_TOP), r0
        call    _cb_road_export_clip_cx
        return

@y_cache_miss:
        ; Save new elevation cache keys
        sm      (CB_SCR_PREV_HSTART), h_start
        sm      (CB_SCR_PREV_HEND), h_end
        sm      (CB_SCR_PREV_HBASE), h_base
        iwt     desc_ptr, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        iwt     prev_ptr, #CB_SCR_PREV_HD0
        ibt     hd_cnt, #6
@y_save_hd:
        to      hd_a
        ldw     (desc_ptr)
        from    hd_a
        stw     (prev_ptr)
        inc     desc_ptr
        inc     desc_ptr
        inc     prev_ptr
        inc     prev_ptr
        dec     hd_cnt
        bne     @y_save_hd
        nop

        ; Initial change_per_entry (32-bit signed) = horizon_base << 4
        ibt     mul_b, #16
        from    h_base
        to      prod_hi
        lmult                                   ; prod_hi:mul_lo = horizon_base * 16
        sms     (CB_ZP_CPE_HI), prod_hi
        sms     (CB_ZP_CPE_LO), mul_lo

        ; 2. Compute 7 section lengths sec[0..6] at CB_SCR_SEC_LEN ($C540..$C54D)
        ;    h_end = d2, sec0 = $01FF - d2
        iwt     r0, #$01FF
        to      sec0
        sub     h_end                           ; sec0 = d1 = $01FF - d2
        sm      (CB_SCR_SEC_LEN + 0), sec0      ; sec[0] = d1

        with    h_end
        asr                                     ; h_end = d2 >>= 1
        sm      (CB_SCR_SEC_LEN + 2), h_end     ; sec[1] = d2

        iwt     r0, #$0200
        sub     sec0
        to      rem
        sub     h_end                           ; rem = d3 = $0200 - d1 - d2

        from    rem
        to      half
        asr
        sm      (CB_SCR_SEC_LEN + 4), half      ; sec[2] = d3 >> 1
        with    rem
        sub     half                            ; rem = remaining sec[3]

        ; k = 3
        from    rem
        to      half
        asr
        sm      (CB_SCR_SEC_LEN + 6), half      ; sec[3]
        with    rem
        sub     half

        ; k = 4
        from    rem
        to      half
        asr
        sm      (CB_SCR_SEC_LEN + 8), half      ; sec[4]
        with    rem
        sub     half

        ; k = 5
        from    rem
        to      half
        asr
        sm      (CB_SCR_SEC_LEN + 10), half     ; sec[5]
        with    rem
        sub     half
        sm      (CB_SCR_SEC_LEN + 12), rem      ; sec[6]

        ; 3. Accumulate 512 road_y entries, 4-pass B-spline smooth junctions (ORoad::set_horizon_y),
        ;    walk rom_line = 510..1, cache horizon, and export clip_y / screen_cx
        call    _cb_road_accum_y_sections
        call    _cb_road_smooth_y
        call    _cb_road_walk_y_scan
        lms     r0, (CB_ZP_HORIZON_SNES)
        sm      (CB_SCR_CACHED_HORZ), r0
        lms     r0, (CB_ZP_ROAD_TOP)
        sm      (CB_SCR_CACHED_RTOP), r0
        iwt     r0, #CB_SCR_CACHE_MAGIC_VAL
        sm      (CB_SCR_Y_CACHE_MAGIC), r0
        call    _cb_road_export_clip_cx
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_accum_y_sections
; Dedicated <= 420-byte 512B-cached leaf accumulating 512 road_y entries across
; 7 sections matching ORoad::set_y_interpolate / read_next_height (<< 4 scaling
; + height_final subtraction on section 1), and recording hill junction knots
; in CB_SCR_Y_KNOTS for _cb_road_smooth_y.
; ------------------------------------------------------------------------------
function _cb_road_accum_y_sections
        register mul_b = r6, mul_lo = r4
        register hd_val, prod_hi, s_idx, ptr, lo_val, hi_val, tmp
        register sec_len, rem_y
        register y_ptr, cpe_lo, cpe_hi, th_lo, th_hi, hi_shift

        ; Precompute 32-bit signed height_final = (hill_deltas[0] * (height_start - $0100)) >> 4
        lm      hd_val, (CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        lms     mul_b, (CB_ZP_D1)               ; height_start - $0100 (0..255)
        from    hd_val
        to      prod_hi
        lmult                                   ; prod_hi:mul_lo = hill_deltas[0] * (height_start - $0100)
        .repeat 4
            with prod_hi
            asr
            with mul_lo
            ror
        .endrepeat
        sms     (CB_ZP_HFINAL_LO), mul_lo
        sms     (CB_ZP_HFINAL_HI), prod_hi

        iwt     r0, #CB_SCR_Y_KNOTS
        sms     (CB_ZP_KNOT_PTR), r0

        cache
        iwt     r0, #(CB_SCR_ROAD_Y + 1024)
        sms     (CB_ZP_Y_PTR), r0
        iwt     r0, #512
        sms     (CB_ZP_SCANLINE), r0            ; remaining y_addr count (512..0)
        ibt     r0, #0
        sms     (CB_ZP_TH_LO), r0
        sms     (CB_ZP_TH_HI), r0
        sms     (CB_ZP_ITER_CNT), r0            ; s_idx = 0..6

@y_sec_loop:
        lms     s_idx, (CB_ZP_ITER_CNT)
        moves   r0, s_idx
        beq     @cpe_clamp_chk
        nop

        ; s_idx > 0: delta = hill_deltas[s_idx - 1] << 4 (exact ORoad::read_next_height!)
        from    s_idx
        sub     #1
        add     r0                              ; (s_idx - 1) * 2
        iwt     tmp, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        to      ptr
        add     tmp
        to      hd_val
        ldw     (ptr)                           ; signed hill_deltas[s_idx - 1]

        ibt     mul_b, #16
        from    hd_val
        to      prod_hi
        lmult                                   ; prod_hi:mul_lo = delta << 4 (exact 32-bit signed!)

        ; On s_idx == 1, subtract height_final (ORoad::read_next_height line 1163)
        ibt     tmp, #1
        from    s_idx
        cmp     tmp
        bne     @y_add_delta
        nop
        lms     lo_val, (CB_ZP_HFINAL_LO)
        lms     hi_val, (CB_ZP_HFINAL_HI)
        with    mul_lo
        sub     lo_val
        with    prod_hi
        sbc     hi_val

@y_add_delta:
        ; Record junction scanline knot in CB_SCR_Y_KNOTS if delta_cpe (prod_hi:mul_lo) != 0
        from    mul_lo
        or      prod_hi
        beq     @y_skip_knot
        nop
        lms     ptr, (CB_ZP_KNOT_PTR)
        lms     r0, (CB_ZP_SCANLINE)
        stw     (ptr)
        inc     ptr
        inc     ptr
        sms     (CB_ZP_KNOT_PTR), ptr
@y_skip_knot:
        lms     lo_val, (CB_ZP_CPE_LO)
        lms     hi_val, (CB_ZP_CPE_HI)
        with    lo_val
        add     mul_lo
        with    hi_val
        adc     prod_hi
        sms     (CB_ZP_CPE_LO), lo_val
        sms     (CB_ZP_CPE_HI), hi_val

@cpe_clamp_chk:
        ; Clamp change_per_entry <= $0001_0000
        lms     hi_val, (CB_ZP_CPE_HI)
        lms     lo_val, (CB_ZP_CPE_LO)
        ibt     tmp, #1
        from    hi_val
        cmp     tmp
        blt     @cpe_ready
        nop
        bne     @cpe_do_clamp
        nop
        moves   r0, lo_val
        beq     @cpe_ready
        nop
@cpe_do_clamp:
        ibt     hi_val, #1
        ibt     lo_val, #0
        sms     (CB_ZP_CPE_HI), hi_val
        sms     (CB_ZP_CPE_LO), lo_val
@cpe_ready:

        ; Load length = sec[s_idx]
        lms     s_idx, (CB_ZP_ITER_CNT)
        from    s_idx
        add     s_idx
        iwt     tmp, #CB_SCR_SEC_LEN
        to      ptr
        add     tmp
        to      sec_len
        ldw     (ptr)                           ; sec[s_idx]
        moves   r0, sec_len
        bmi     @y_sec_next
        nop
        beq     @y_sec_next
        nop

        ; Clamp length <= remaining y_addr (CB_ZP_SCANLINE)
        lms     rem_y, (CB_ZP_SCANLINE)
        moves   r0, rem_y
        beq     @y_acc_done
        nop
        bmi     @y_acc_done
        nop
        from    sec_len
        cmp     rem_y
        blt     @len_ok
        nop
        move    sec_len, rem_y
@len_ok:
        from    rem_y
        sub     sec_len
        sms     (CB_ZP_SCANLINE), r0

        ; Run section accumulation loop: r12 = sec_len
        move    r12, sec_len
        lms     y_ptr, (CB_ZP_Y_PTR)
        lms     cpe_lo, (CB_ZP_CPE_LO)
        lms     cpe_hi, (CB_ZP_CPE_HI)
        lms     th_lo, (CB_ZP_TH_LO)
        lms     th_hi, (CB_ZP_TH_HI)

        move    r13, r15
        dec     y_ptr
        dec     y_ptr
        with    th_lo
        add     cpe_lo
        with    th_hi
        adc     cpe_hi

        ; road_y[y_addr] = s16((total_height << 4) >> 16) = (th_hi << 4) | (th_lo >> 12)
        from    th_hi
        add     th_hi
        add     r0
        add     r0
        add     r0
        move    hi_shift, r0                    ; (th_hi << 4) & $FFF0
        from    th_lo
        hib
        lsr
        lsr
        lsr
        lsr                                     ; r0 = (th_lo >> 12) & $000F
        or      hi_shift
        stw     (y_ptr)
        loop
        nop

        sms     (CB_ZP_Y_PTR), y_ptr
        sms     (CB_ZP_TH_LO), th_lo
        sms     (CB_ZP_TH_HI), th_hi

@y_sec_next:
        lms     s_idx, (CB_ZP_ITER_CNT)
        inc     s_idx
        sms     (CB_ZP_ITER_CNT), s_idx
        ibt     tmp, #7
        from    s_idx
        cmp     tmp
        bge     @y_acc_done
        nop
        iwt     r15, #@y_sec_loop
        nop

@y_acc_done:
        ; Terminate CB_SCR_Y_KNOTS list with 0
        lms     ptr, (CB_ZP_KNOT_PTR)
        ibt     r0, #0
        stw     (ptr)

        ; Zero any remaining road_y[0..rem-1] only if sum(sec) < 512
        lms     r12, (CB_ZP_SCANLINE)
        moves   r0, r12
        beq     @y_zero_done
        nop
        bmi     @y_zero_done
        nop
        lms     y_ptr, (CB_ZP_Y_PTR)
        ibt     r0, #0
        move    r13, r15
        dec     y_ptr
        dec     y_ptr
        stw     (y_ptr)
        loop
        nop
@y_zero_done:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_smooth_pass
; Writes cnt smoothed road_y entries starting at CB_ZP_Y_PTR with accumulator
; y_acc (Q14.2) and step slope (subtracted each entry).
; In:       y_acc = Q14.2 acc, cnt = d6 (>= 3), slope = step, CB_ZP_Y_PTR = ptr
; Out:      y_acc_out = updated Q14.2 acc, CB_ZP_Y_PTR advanced by 2 * cnt
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_road_smooth_pass y_acc, cnt, slope : y_acc_out
        register y_ptr

        lms     y_ptr, (CB_ZP_Y_PTR)
        move    r12, cnt
        move    r13, r15
        from    y_acc
        asr
        asr
        stw     (y_ptr)
        inc     y_ptr
        inc     y_ptr
        with    y_acc
        sub     slope
        loop
        nop
        sms     (CB_ZP_Y_PTR), y_ptr
        move    y_acc_out, y_acc
        return  y_acc_out
endfunction

; ------------------------------------------------------------------------------
; _cb_road_smooth_y
; Exact port of ORoad::set_horizon_y() (ref/cannonball/src/main/engine/oroad.cpp:1252):
; Applies 4-pass quadratic B-spline junction smoothing across CB_SCR_ROAD_Y[0..511]
; for every active hill knot in CB_SCR_Y_KNOTS, resolves horizon_snes_y, and
; initializes scan_rows_w[0..175] = -1 and clip_y_w[0..175] = CB_SCREEN_H.
; Clobbers: r0, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_road_smooth_y
        register mul_b = r6
        register k_ptr, d0, d7, d6, tmp, y_base, s_ptr, y_val
        register m2, m1, m3, div_num, div_den, slope, y_acc
        register horz_raw, horz_y, fill_p1, fill_p2, fill_v1, fill_v2

        iwt     r0, #CB_SCR_Y_KNOTS
        sms     (CB_ZP_KNOT_PTR), r0

@sm_next_knot:
        lms     k_ptr, (CB_ZP_KNOT_PTR)
        to      d0
        ldw     (k_ptr)                         ; d0 = knot scanline
        moves   r0, d0
        bne     @sm_have_knot
        nop
        iwt     r15, #@sm_done
        nop

@sm_have_knot:
        inc     k_ptr
        inc     k_ptr
        sms     (CB_ZP_KNOT_PTR), k_ptr

        ; d7 = d0 >> 3; d6 = (d7 + d0) - 511
        from    d0
        lsr
        lsr
        to      d7
        lsr
        from    d7
        add     d0
        iwt     tmp, #511
        to      d6
        sub     tmp                             ; d6 = (d7 + d0) - 511
        moves   r0, d6
        bmi     @sm_clamp_ok
        nop
        beq     @sm_clamp_ok
        nop
        ; d7 = (d7 + d7 - d6) >> 1; d0 = 511 - d7
        from    d7
        add     d7
        sub     d6
        to      d7
        asr
        from    tmp
        to      d0
        sub     d7
@sm_clamp_ok:
        ; d6 = d7 >> 1; if d6 <= 2 -> next knot
        from    d7
        to      d6
        asr
        ibt     tmp, #3
        from    d6
        cmp     tmp
        bge     @sm_d6_ok
        nop
        iwt     r15, #@sm_next_knot
        nop

@sm_d6_ok:
        ; Save d6 in CB_ZP_D1; compute 5 sample pointers & read y0..y4:
        ;   idx0 = d0 - d7 (also start write index!)
        ;   idx1 = d0 - d6, idx2 = d0, idx3 = d0 + d6, idx4 = d0 + d7
        sms     (CB_ZP_D1), d6                  ; CB_ZP_D1 = d6
        iwt     y_base, #CB_SCR_ROAD_Y

        ; y0 = road_y[d0 - d7], save write ptr in CB_ZP_Y_PTR
        from    d0
        sub     d7                              ; d0 - d7
        add     r0                              ; * 2
        to      s_ptr
        add     y_base
        sms     (CB_ZP_Y_PTR), s_ptr            ; &road_y[d0 - d7]
        to      y_val
        ldw     (s_ptr)
        sms     (CB_ZP_TX), y_val               ; CB_ZP_TX = y0

        ; y1 = road_y[d0 - d6]
        from    d0
        sub     d6
        add     r0
        to      s_ptr
        add     y_base
        to      y_val
        ldw     (s_ptr)
        sms     (CB_ZP_TY), y_val               ; CB_ZP_TY = y1

        ; y2 = road_y[d0]
        from    d0
        add     d0
        to      s_ptr
        add     y_base
        to      y_val
        ldw     (s_ptr)
        sms     (CB_ZP_D0_LO), y_val            ; CB_ZP_D0_LO = y2

        ; y3 = road_y[d0 + d6]
        from    d0
        add     d6
        add     r0
        to      s_ptr
        add     y_base
        to      y_val
        ldw     (s_ptr)
        sms     (CB_ZP_D0_HI), y_val            ; CB_ZP_D0_HI = y3

        ; y4 = road_y[d0 + d7]
        from    d0
        add     d7
        add     r0
        to      s_ptr
        add     y_base
        to      y_val
        ldw     (s_ptr)
        sms     (CB_ZP_D2_LO), y_val            ; CB_ZP_D2_LO = y4

        ; 3-point B-spline averages (* $5555 >> 16):
        ; m2 = ((y2 + y0 + y4) * $5555) >> 16
        iwt     mul_b, #$5555
        lms     r0, (CB_ZP_D0_LO)               ; y2
        lms     tmp, (CB_ZP_TX)                 ; y0
        add     tmp
        lms     tmp, (CB_ZP_D2_LO)              ; y4
        add     tmp
        to      m2
        lmult                                   ; m2
        sms     (CB_ZP_CURVE_INC), m2           ; m2

        ; m1 = ((y1 + y0 + m2) * $5555) >> 16
        lms     r0, (CB_ZP_TY)                  ; y1
        lms     tmp, (CB_ZP_TX)                 ; y0
        add     tmp
        add     m2                              ; + m2
        to      m1
        lmult                                   ; m1
        sms     (CB_ZP_CURVE_START), m1         ; m1

        ; m3 = ((y3 + y4 + m2) * $5555) >> 16
        lms     r0, (CB_ZP_D0_HI)               ; y3
        lms     tmp, (CB_ZP_D2_LO)              ; y4
        add     tmp
        add     m2                              ; + m2
        to      m3
        lmult                                   ; m3
        sms     (CB_ZP_CURVE_END), m3           ; m3

        ; Compute 4 slopes s0..s3 via cb_road_div_recip8 (d6 in CB_ZP_D1)
        ; s0 = ((y0 - m1) << 2) / d6 -> CB_ZP_CXT_LO
        lms     r0, (CB_ZP_TX)                  ; y0
        lms     tmp, (CB_ZP_CURVE_START)        ; m1
        sub     tmp
        add     r0
        to      div_num
        add     r0                              ; (y0 - m1) << 2
        lms     div_den, (CB_ZP_D1)             ; d6
        call    cb_road_div_recip8 div_num, div_den : slope
        sms     (CB_ZP_CXT_LO), slope           ; s0

        ; s1 = ((m1 - m2) << 2) / d6 -> CB_ZP_CXT_HI
        lms     r0, (CB_ZP_CURVE_START)         ; m1
        lms     tmp, (CB_ZP_CURVE_INC)          ; m2
        sub     tmp
        add     r0
        to      div_num
        add     r0
        lms     div_den, (CB_ZP_D1)
        call    cb_road_div_recip8 div_num, div_den : slope
        sms     (CB_ZP_CXT_HI), slope           ; s1

        ; s2 = ((m2 - m3) << 2) / d6 -> CB_ZP_CYT_LO
        lms     r0, (CB_ZP_CURVE_INC)           ; m2
        lms     tmp, (CB_ZP_CURVE_END)          ; m3
        sub     tmp
        add     r0
        to      div_num
        add     r0
        lms     div_den, (CB_ZP_D1)
        call    cb_road_div_recip8 div_num, div_den : slope
        sms     (CB_ZP_CYT_LO), slope           ; s2

        ; s3 = ((m3 - y4) << 2) / d6 -> CB_ZP_CYT_HI
        lms     r0, (CB_ZP_CURVE_END)           ; m3
        lms     tmp, (CB_ZP_D2_LO)              ; y4
        sub     tmp
        add     r0
        to      div_num
        add     r0
        lms     div_den, (CB_ZP_D1)
        call    cb_road_div_recip8 div_num, div_den : slope
        sms     (CB_ZP_CYT_HI), slope           ; s3

        ; Execute 4 contiguous passes writing 4 * d6 words starting at &road_y[d0 - d7]
        lms     r0, (CB_ZP_TX)                  ; y0
        add     r0
        to      y_acc
        add     r0                              ; y_acc = y0 << 2
        lms     div_den, (CB_ZP_D1)             ; d6

        lms     slope, (CB_ZP_CXT_LO)
        call    _cb_road_smooth_pass y_acc, div_den, slope : y_acc
        lms     slope, (CB_ZP_CXT_HI)
        call    _cb_road_smooth_pass y_acc, div_den, slope : y_acc
        lms     slope, (CB_ZP_CYT_LO)
        call    _cb_road_smooth_pass y_acc, div_den, slope : y_acc
        lms     slope, (CB_ZP_CYT_HI)
        call    _cb_road_smooth_pass y_acc, div_den, slope : y_acc

        iwt     r15, #@sm_next_knot
        nop

@sm_done:
        ; Compute horizon_snes_y = clamp(CB_SCREEN_H - (road_y[0] >> 4), 16, CB_SCREEN_H - 16)
        lm      horz_raw, (CB_SCR_ROAD_Y)
        .repeat 4
            with horz_raw
            asr
        .endrepeat
        iwt     r0, #CB_SCREEN_H
        to      horz_y
        sub     horz_raw                        ; horz_y = 176 - (road_y[0] >> 4)

        ibt     tmp, #16
        from    horz_y
        cmp     tmp
        bge     @horz_lo_ok
        nop
        move    horz_y, tmp
@horz_lo_ok:
        iwt     tmp, #(CB_SCREEN_H - 16)
        from    tmp
        cmp     horz_y
        bge     @horz_hi_ok
        nop
        move    horz_y, tmp
@horz_hi_ok:
        sms     (CB_ZP_HORIZON_SNES), horz_y

        ; Initialize scan_rows_w[0..175] = -1 ($FFFF), clip_y_w[0..175] = CB_SCREEN_H,
        ; and CB_ROAD_Z_CLIP_Y[0..255] = CB_SCREEN_H (128 words of $B0B0)
        iwt     fill_p1, #CB_ROAD_Z_CLIP_Y
        iwt     fill_v1, #((CB_SCREEN_H << 8) | CB_SCREEN_H)
        iwt     r12, #128
        cache
        move    r13, r15
        from    fill_v1
        stw     (fill_p1)
        inc     fill_p1
        loop
        inc     fill_p1

        ; Shares the 512B cache window primed at line 707 (only 22 B away; no second flush!)
        iwt     fill_p1, #CB_SCR_SCAN_ROWS_W
        iwt     fill_p2, #CB_SCR_CLIP_Y_W
        ibt     fill_v1, #<(-1)
        iwt     fill_v2, #CB_SCREEN_H
        iwt     r12, #CB_SCREEN_H
        move    r13, r15
        from    fill_v1
        stw     (fill_p1)
        inc     fill_p1
        inc     fill_p1
        from    fill_v2
        stw     (fill_p2)
        inc     fill_p2
        inc     fill_p2
        loop
        nop
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_walk_y_scan
; Dedicated <= 150-byte cached leaf loop walking rom_line = 510 down to 1.
; Shares the 512B CBR window primed by _cb_road_smooth_y immediately before it.
; ------------------------------------------------------------------------------
function _cb_road_walk_y_scan
        register ry_ptr, src_this, cur_sy, crest_y, src_next, dst_ptr, z_idx
        register scan_base, clip_base, min_top

        lm      src_this, (CB_SCR_ROAD_Y + (511 * 2))
        .repeat 4
            with src_this
            asr
        .endrepeat                              ; src_this = road_y[511] >> 4

        iwt     ry_ptr, #(CB_SCR_ROAD_Y + (510 * 2))
        iwt     cur_sy, #(CB_SCREEN_H - 1)      ; cur_screen_y (175)
        iwt     crest_y, #CB_SCREEN_H           ; crest_y (176)
        iwt     scan_base, #CB_SCR_SCAN_ROWS_W
        iwt     clip_base, #CB_SCR_CLIP_Y_W
        iwt     r12, #510                       ; rom_line = 510..1

        move    r13, r15
        to      src_next
        ldw     (ry_ptr)
        dec     ry_ptr
        dec     ry_ptr
        .repeat 4
            with src_next
            asr
        .endrepeat                              ; src_next

        from    src_this
        cmp     src_next
        bge     @yc_chk_dip
        nop

        ; src_this < src_next: emit road scanline
        moves   r0, cur_sy
        bmi     @yc_walk_done
        nop
        move    src_this, src_next

        from    cur_sy
        add     cur_sy
        to      dst_ptr
        add     scan_base                       ; &scan_rows_w[cur_screen_y]
        from    r12
        lsr
        lob                                     ; (rom_line >> 1) & $00FF
        stw     (dst_ptr)

        from    cur_sy
        cmp     crest_y
        bge     @yc_dec_sy
        nop
        move    crest_y, cur_sy                 ; crest_y = cur_screen_y
@yc_dec_sy:
        dec     cur_sy
        bra     @yc_walk_next
        nop

@yc_chk_dip:
        beq     @yc_walk_next
        nop
        ; src_this > src_next: hill dip behind crest -> record ceiling at z_idx & z_clip_y[rom_line>>1]
        iwt     src_next, #CB_ROAD_Z_CLIP_Y
        from    r12
        lsr
        to      dst_ptr
        add     src_next
        from    crest_y
        stb     (dst_ptr)                       ; z_clip_y[z_half] = crest_y

        move    z_idx, cur_sy
        moves   r0, z_idx
        bpl     @yc_z_ok
        nop
        ibt     z_idx, #0
@yc_z_ok:
        from    z_idx
        add     z_idx
        to      dst_ptr
        add     clip_base                       ; &clip_y_w[z_idx]
        to      src_next
        ldw     (dst_ptr)
        from    crest_y
        cmp     src_next
        bge     @yc_walk_next
        nop
        from    crest_y
        stw     (dst_ptr)

@yc_walk_next:
        loop
        nop
@yc_walk_done:
        ; CB_ZP_ROAD_TOP = max(24, min(CB_ZP_HORIZON_SNES, crest_y))
        ; Splits skybox vs road HDMA at the actual topmost visible hill crest so
        ; hill-crest road scanlines are never overwritten by skybox!
        lms     r0, (CB_ZP_HORIZON_SNES)
        from    crest_y
        cmp     r0
        bge     @yc_rtop_horz
        nop
        move    r0, crest_y
@yc_rtop_horz:
        ibt     min_top, #24
        cmp     min_top
        bge     @yc_rtop_ok
        nop
        move    r0, min_top
@yc_rtop_ok:
        sms     (CB_ZP_ROAD_TOP), r0
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_export_clip_cx
; Dedicated <= 220-byte 512B-cached leaf loop propagating clip_y[192] ceiling
; (sy = 191..0) and exporting:
;   - CB_SRAM_CLIP_Y_OFF    ($70:1C00..$70:1CBF, 192 B)
;   - CB_ROAD_SCAN_ROWS_OFF ($70:C180..$70:C23F, 192 B)
;   - CB_ROAD_SCREEN_CX_OFF ($70:C000..$70:C17F, 192 signed words:
;       road_ctrl in {2,8} -> r1_cx,
;       else               -> r0_cx (exact CannonBall olevelobjs.cpp:626 road0_h anchor!);
;       indexed via y_bg2 = (row_idx * 7) >> 3 so word index y_bg2*2 <= 446!)
; ------------------------------------------------------------------------------
function _cb_road_export_clip_cx
        register r_ctrl, cx_mode, sy, run_ceil, road_top
        register sr, base_ptr, elem_ptr, row_val, cx_val

        lms     r_ctrl, (CB_ZP_ROAD_CTRL)
        ibt     cx_mode, #0                     ; 0: r0_cx (default, incl. BOTH_P0..P1_INV!)
        ibt     base_ptr, #CB_ROAD_R1           ; 2
        from    r_ctrl
        cmp     base_ptr
        beq     @cx_use_r1
        nop
        ibt     base_ptr, #CB_ROAD_R1_SPLIT     ; 8
        from    r_ctrl
        cmp     base_ptr
        bne     @cx_mode_ok
        nop
@cx_use_r1:
        ibt     cx_mode, #1                     ; +1: r1_cx
@cx_mode_ok:

        iwt     sy, #(CB_SCREEN_H - 1)          ; sy (175..0)
        iwt     run_ceil, #CB_SCREEN_H          ; running ceiling (176)
        lms     road_top, (CB_ZP_ROAD_TOP)      ; road_top (actual visible road crest)
        iwt     r12, #CB_SCREEN_H

        cache
        move    r13, r15
        ; Load sr = scan_rows_w[sy]
        from    sy
        add     sy
        iwt     base_ptr, #CB_SCR_SCAN_ROWS_W
        to      elem_ptr
        add     base_ptr
        to      sr
        ldw     (elem_ptr)

        iwt     base_ptr, #CB_ROAD_SCAN_ROWS_OFF
        from    sy
        to      elem_ptr
        add     base_ptr                        ; &cb_road_scan_rows[sy]

        moves   r0, sr
        bmi     @prop_sky_row
        nop

        ; Road row present (sr >= 0): running = min(running, sy + 1)
        from    sy
        to      row_val
        add     #1
        from    row_val
        cmp     run_ceil
        bge     @prop_wr_sr
        nop
        move    run_ceil, row_val
@prop_wr_sr:
        from    sr
        stb     (elem_ptr)                      ; cb_road_scan_rows[sy] = sr (0..255)
        move    row_val, sr                     ; row_idx = sr
        bra     @prop_cx
        nop

@prop_sky_row:
        ibt     r0, #<(-1)                      ; $FF sky marker
        stb     (elem_ptr)
        ibt     row_val, #0                     ; row_idx = 0 (horizon vanishing point)

@prop_cx:
        ; Scale row_idx (0..255) -> y_bg2 = (row_idx * 7) >> 3 (0..223), byte offset = y_bg2 * 4
        from    row_val
        add     row_val
        add     r0
        add     r0                              ; row_idx * 8
        sub     row_val                         ; row_idx * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0                              ; y_bg2 * 2
        to      row_val
        add     r0                              ; y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)

        moves   r0, cx_mode
        bpl     @prop_cx_chk_r1
        nop

        ; Dual-road centerline (road_ctrl in {3,4,5,6}): (r0_cx + r1_cx) >> 1
        iwt     base_ptr, #CB_SCR_ROAD0_H
        from    row_val
        to      elem_ptr
        add     base_ptr
        to      cx_val
        ldw     (elem_ptr)
        iwt     r0, #128
        to      cx_val
        sub     cx_val                          ; r0_cx = 128 - r0_h

        iwt     base_ptr, #CB_SCR_ROAD1_H
        from    row_val
        to      elem_ptr
        add     base_ptr
        to      sr
        ldw     (elem_ptr)
        iwt     r0, #128
        sub     sr                              ; r0 = r1_cx = 128 - r1_h
        add     cx_val
        to      cx_val
        asr                                     ; (r0_cx + r1_cx) >> 1 (signed)
        bra     @prop_cx_wr
        nop

@prop_cx_chk_r1:
        beq     @prop_cx_r0
        nop
        iwt     base_ptr, #CB_SCR_ROAD1_H
        bra     @prop_cx_ld1
        nop
@prop_cx_r0:
        iwt     base_ptr, #CB_SCR_ROAD0_H
@prop_cx_ld1:
        from    row_val
        to      elem_ptr
        add     base_ptr
        to      cx_val
        ldw     (elem_ptr)
        iwt     r0, #128
        to      cx_val
        sub     cx_val                          ; 128 - r*_h

@prop_cx_wr:
        from    sy
        add     sy
        iwt     base_ptr, #CB_ROAD_SCREEN_CX_OFF
        to      elem_ptr
        add     base_ptr
        from    cx_val
        stw     (elem_ptr)

        ; clip_y[sy] = min(clip_y_w[sy], (sy < road_top) ? running : CB_SCREEN_H)
        iwt     cx_val, #CB_SCREEN_H
        from    sy
        cmp     road_top
        bge     @prop_lim_ok
        nop
        move    cx_val, run_ceil
@prop_lim_ok:
        from    sy
        add     sy
        iwt     base_ptr, #CB_SCR_CLIP_Y_W
        to      elem_ptr
        add     base_ptr
        to      row_val
        ldw     (elem_ptr)                      ; clip_y_w[sy]
        from    cx_val
        cmp     row_val
        bge     @prop_cy_ok
        nop
        move    row_val, cx_val
@prop_cy_ok:
        iwt     base_ptr, #CB_SRAM_CLIP_Y_OFF
        from    sy
        to      elem_ptr
        add     base_ptr
        from    row_val
        stb     (elem_ptr)

        dec     sy
        loop
        nop

        return
endfunction

.endif ; __CB_ROAD_YCLIP_DEFINED__
