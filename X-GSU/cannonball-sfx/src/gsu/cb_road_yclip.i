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
; Clobbers: r0..r9, r12, r13, flags
; ------------------------------------------------------------------------------
function cb_road_project_y_and_clip
        ; 1. Resolve height_start (0 -> $0100), height_end (0 -> $0100), horizon_base (0 -> $0240)
        lm      r1, (CB_SRAM_DESC_OFF + CB_DESC_HEIGHT_START_OFF)
        moves   r0, r1
        bne     @hs_ok
        nop
        iwt     r1, #$0100
@hs_ok:
        iwt     r4, #$0100
        from    r1
        sub     r4
        sms     (CB_ZP_D1), r0                  ; CB_ZP_D1 = (height_start - $0100)

        lm      r2, (CB_SRAM_DESC_OFF + CB_DESC_HEIGHT_END_OFF)
        moves   r0, r2
        bne     @he_ok
        nop
        iwt     r2, #$0100
@he_ok:

        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_base)
        moves   r0, r3
        bne     @hb_ok
        nop
        iwt     r3, #$0240
@hb_ok:
        ; Fast elevation cache check: if (height_start, height_end, horizon_base, hill_deltas[0..5])
        ; match previous frame, CB_SCR_ROAD_Y / SCAN_ROWS_W / CLIP_Y_W and HORIZON_SNES are exact!
        lm      r0, (CB_SCR_Y_CACHE_MAGIC)
        iwt     r4, #CB_SCR_CACHE_MAGIC_VAL
        cmp     r4
        bne     @y_cache_miss
        nop
        lm      r4, (CB_SCR_PREV_HSTART)
        from    r1
        cmp     r4
        bne     @y_cache_miss
        nop
        lm      r4, (CB_SCR_PREV_HEND)
        from    r2
        cmp     r4
        bne     @y_cache_miss
        nop
        lm      r4, (CB_SCR_PREV_HBASE)
        from    r3
        cmp     r4
        bne     @y_cache_miss
        nop

        ; Compare 6 signed hill_deltas[0..5]
        iwt     r5, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        iwt     r6, #CB_SCR_PREV_HD0
        ibt     r7, #6
@y_chk_hd:
        to      r8
        ldw     (r5)
        to      r9
        ldw     (r6)
        from    r8
        cmp     r9
        bne     @y_cache_miss
        nop
        inc     r5
        inc     r5
        inc     r6
        inc     r6
        dec     r7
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
        sm      (CB_SCR_PREV_HSTART), r1
        sm      (CB_SCR_PREV_HEND), r2
        sm      (CB_SCR_PREV_HBASE), r3
        iwt     r5, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        iwt     r6, #CB_SCR_PREV_HD0
        ibt     r7, #6
@y_save_hd:
        to      r8
        ldw     (r5)
        from    r8
        stw     (r6)
        inc     r5
        inc     r5
        inc     r6
        inc     r6
        dec     r7
        bne     @y_save_hd
        nop

        ; Initial change_per_entry (32-bit signed) = horizon_base << 4
        ibt     r6, #16
        from    r3
        to      r5
        lmult                                   ; r5:r4 = horizon_base * 16
        sms     (CB_ZP_CPE_HI), r5
        sms     (CB_ZP_CPE_LO), r4

        ; 2. Compute 7 section lengths sec[0..6] at CB_SCR_SEC_LEN ($C540..$C54D)
        ;    d2 = height_end (r2), d1 = $01FF - d2 (r1)
        iwt     r0, #$01FF
        to      r1
        sub     r2                              ; r1 = d1 = $01FF - d2
        sm      (CB_SCR_SEC_LEN + 0), r1        ; sec[0] = d1

        with    r2
        asr                                     ; r2 = d2 >>= 1
        sm      (CB_SCR_SEC_LEN + 2), r2        ; sec[1] = d2

        iwt     r0, #$0200
        sub     r1
        to      r3
        sub     r2                              ; r3 = d3 = $0200 - d1 - d2

        from    r3
        to      r4
        asr
        sm      (CB_SCR_SEC_LEN + 4), r4        ; sec[2] = d3 >> 1
        from    r3
        to      r3
        sub     r4                              ; r3 = remaining sec[3]

        ; k = 3
        from    r3
        to      r4
        asr
        sm      (CB_SCR_SEC_LEN + 6), r4        ; sec[3]
        from    r3
        to      r3
        sub     r4

        ; k = 4
        from    r3
        to      r4
        asr
        sm      (CB_SCR_SEC_LEN + 8), r4        ; sec[4]
        from    r3
        to      r3
        sub     r4

        ; k = 5
        from    r3
        to      r4
        asr
        sm      (CB_SCR_SEC_LEN + 10), r4       ; sec[5]
        from    r3
        to      r3
        sub     r4
        sm      (CB_SCR_SEC_LEN + 12), r3       ; sec[6]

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
        ; Precompute 32-bit signed height_final = (hill_deltas[0] * (height_start - $0100)) >> 4
        lm      r5, (CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        lms     r6, (CB_ZP_D1)                  ; height_start - $0100 (0..255)
        from    r5
        to      r7
        lmult                                   ; r7:r4 = hill_deltas[0] * (height_start - $0100)
        .repeat 4
            with r7
            asr
            with r4
            ror
        .endrepeat
        sms     (CB_ZP_HFINAL_LO), r4
        sms     (CB_ZP_HFINAL_HI), r7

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
        lms     r1, (CB_ZP_ITER_CNT)
        moves   r0, r1
        beq     @cpe_clamp_chk
        nop

        ; s_idx > 0: delta = hill_deltas[s_idx - 1] << 4 (exact ORoad::read_next_height!)
        from    r1
        sub     #1
        add     r0                              ; (s_idx - 1) * 2
        iwt     r4, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        to      r2
        add     r4
        to      r5
        ldw     (r2)                            ; r5 = signed hill_deltas[s_idx - 1]

        ibt     r6, #16
        from    r5
        to      r7
        lmult                                   ; r7:r4 = delta << 4 (exact 32-bit signed!)

        ; On s_idx == 1, subtract height_final (ORoad::read_next_height line 1163)
        ibt     r2, #1
        from    r1
        cmp     r2
        bne     @y_add_delta
        nop
        lms     r2, (CB_ZP_HFINAL_LO)
        lms     r3, (CB_ZP_HFINAL_HI)
        with    r4
        sub     r2
        with    r7
        sbc     r3

@y_add_delta:
        ; Record junction scanline knot in CB_SCR_Y_KNOTS if delta_cpe (r7:r4) != 0
        from    r4
        or      r7
        beq     @y_skip_knot
        nop
        lms     r2, (CB_ZP_KNOT_PTR)
        lms     r0, (CB_ZP_SCANLINE)
        stw     (r2)
        inc     r2
        inc     r2
        sms     (CB_ZP_KNOT_PTR), r2
@y_skip_knot:
        lms     r2, (CB_ZP_CPE_LO)
        lms     r3, (CB_ZP_CPE_HI)
        with    r2
        add     r4
        with    r3
        adc     r7
        sms     (CB_ZP_CPE_LO), r2
        sms     (CB_ZP_CPE_HI), r3

@cpe_clamp_chk:
        ; Clamp change_per_entry <= $0001_0000
        lms     r3, (CB_ZP_CPE_HI)
        lms     r2, (CB_ZP_CPE_LO)
        ibt     r4, #1
        from    r3
        cmp     r4
        blt     @cpe_ready
        nop
        bne     @cpe_do_clamp
        nop
        moves   r0, r2
        beq     @cpe_ready
        nop
@cpe_do_clamp:
        ibt     r3, #1
        ibt     r2, #0
        sms     (CB_ZP_CPE_HI), r3
        sms     (CB_ZP_CPE_LO), r2
@cpe_ready:

        ; Load length = sec[s_idx]
        lms     r1, (CB_ZP_ITER_CNT)
        from    r1
        add     r1
        iwt     r4, #CB_SCR_SEC_LEN
        to      r5
        add     r4
        to      r6
        ldw     (r5)                            ; r6 = sec[s_idx]
        moves   r0, r6
        bmi     @y_sec_next
        nop
        beq     @y_sec_next
        nop

        ; Clamp length <= remaining y_addr (CB_ZP_SCANLINE)
        lms     r7, (CB_ZP_SCANLINE)
        moves   r0, r7
        beq     @y_acc_done
        nop
        bmi     @y_acc_done
        nop
        from    r6
        cmp     r7
        blt     @len_ok
        nop
        move    r6, r7
@len_ok:
        from    r7
        sub     r6
        sms     (CB_ZP_SCANLINE), r0

        ; Run section accumulation loop: r12 = r6
        move    r12, r6
        lms     r1, (CB_ZP_Y_PTR)
        lms     r2, (CB_ZP_CPE_LO)
        lms     r3, (CB_ZP_CPE_HI)
        lms     r4, (CB_ZP_TH_LO)
        lms     r5, (CB_ZP_TH_HI)

        move    r13, r15
        dec     r1
        dec     r1
        with    r4
        add     r2
        with    r5
        adc     r3

        ; road_y[y_addr] = s16((total_height << 4) >> 16) = (th_hi << 4) | (th_lo >> 12)
        from    r5
        add     r5
        add     r0
        add     r0
        add     r0
        move    r7, r0                          ; r7 = (th_hi << 4) & $FFF0
        from    r4
        hib
        lsr
        lsr
        lsr
        lsr                                     ; r0 = (th_lo >> 12) & $000F
        or      r7
        stw     (r1)
        loop
        nop

        sms     (CB_ZP_Y_PTR), r1
        sms     (CB_ZP_TH_LO), r4
        sms     (CB_ZP_TH_HI), r5

@y_sec_next:
        lms     r1, (CB_ZP_ITER_CNT)
        inc     r1
        sms     (CB_ZP_ITER_CNT), r1
        ibt     r4, #7
        from    r1
        cmp     r4
        bge     @y_acc_done
        nop
        iwt     r15, #@y_sec_loop
        nop

@y_acc_done:
        ; Terminate CB_SCR_Y_KNOTS list with 0
        lms     r2, (CB_ZP_KNOT_PTR)
        ibt     r0, #0
        stw     (r2)

        ; Zero any remaining road_y[0..rem-1] only if sum(sec) < 512
        lms     r12, (CB_ZP_SCANLINE)
        moves   r0, r12
        beq     @y_zero_done
        nop
        bmi     @y_zero_done
        nop
        lms     r1, (CB_ZP_Y_PTR)
        ibt     r0, #0
        move    r13, r15
        dec     r1
        dec     r1
        stw     (r1)
        loop
        nop
@y_zero_done:
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_smooth_pass
; Writes d6 (r2) smoothed road_y entries starting at ptr r1 with accumulator
; r5 (Q14.2) and step r3 (subtracted each entry).
; In/Out:   r1 = road_y write ptr, r5 = Q14.2 acc
; In:       r2 = count (d6 >= 3), r3 = slope step
; Clobbers: r0, r12, r13, flags
; ------------------------------------------------------------------------------
function _cb_road_smooth_pass
        move    r12, r2
        move    r13, r15
        from    r5
        asr
        asr
        stw     (r1)
        inc     r1
        inc     r1
        with    r5
        sub     r3
        loop
        nop
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_smooth_y
; Exact port of ORoad::set_horizon_y() (ref/cannonball/src/main/engine/oroad.cpp:1252):
; Applies 4-pass quadratic B-spline junction smoothing across CB_SCR_ROAD_Y[0..511]
; for every active hill knot in CB_SCR_Y_KNOTS, resolves horizon_snes_y, and
; initializes scan_rows_w[0..175] = -1 and clip_y_w[0..175] = CB_SCREEN_H.
; Clobbers: r0..r9, r12, r13, r14, flags
; ------------------------------------------------------------------------------
function _cb_road_smooth_y
        iwt     r0, #CB_SCR_Y_KNOTS
        sms     (CB_ZP_KNOT_PTR), r0

@sm_next_knot:
        lms     r1, (CB_ZP_KNOT_PTR)
        to      r2
        ldw     (r1)                            ; r2 = d0 = knot scanline
        moves   r0, r2
        bne     @sm_have_knot
        nop
        iwt     r15, #@sm_done
        nop

@sm_have_knot:
        inc     r1
        inc     r1
        sms     (CB_ZP_KNOT_PTR), r1

        ; d7 (r3) = d0 >> 3; d6 (r4) = (d7 + d0) - 511
        from    r2
        lsr
        lsr
        to      r3
        lsr                                     ; r3 = d7
        from    r3
        add     r2
        iwt     r5, #511
        to      r4
        sub     r5                              ; r4 = d6 = (d7 + d0) - 511
        moves   r0, r4
        bmi     @sm_clamp_ok
        nop
        beq     @sm_clamp_ok
        nop
        ; d7 = (d7 + d7 - d6) >> 1; d0 = 511 - d7
        from    r3
        add     r3
        sub     r4
        to      r3
        asr
        from    r5
        to      r2
        sub     r3
@sm_clamp_ok:
        ; d6 (r4) = d7 >> 1; if d6 <= 2 -> next knot
        from    r3
        to      r4
        asr
        ibt     r5, #3
        from    r4
        cmp     r5
        bge     @sm_d6_ok
        nop
        iwt     r15, #@sm_next_knot
        nop

@sm_d6_ok:
        ; Save d6 in CB_ZP_D1; compute 5 sample pointers & read y0..y4:
        ;   idx0 = d0 - d7 (also start write index!)
        ;   idx1 = d0 - d6, idx2 = d0, idx3 = d0 + d6, idx4 = d0 + d7
        sms     (CB_ZP_D1), r4                  ; CB_ZP_D1 = d6
        iwt     r8, #CB_SCR_ROAD_Y

        ; y0 = road_y[d0 - d7], save write ptr in CB_ZP_Y_PTR
        from    r2
        sub     r3                              ; d0 - d7
        add     r0                              ; * 2
        to      r9
        add     r8
        sms     (CB_ZP_Y_PTR), r9               ; &road_y[d0 - d7]
        to      r5
        ldw     (r9)
        sms     (CB_ZP_TX), r5                  ; CB_ZP_TX = y0

        ; y1 = road_y[d0 - d6]
        from    r2
        sub     r4
        add     r0
        to      r9
        add     r8
        to      r5
        ldw     (r9)
        sms     (CB_ZP_TY), r5                  ; CB_ZP_TY = y1

        ; y2 = road_y[d0]
        from    r2
        add     r2
        to      r9
        add     r8
        to      r5
        ldw     (r9)
        sms     (CB_ZP_D0_LO), r5               ; CB_ZP_D0_LO = y2

        ; y3 = road_y[d0 + d6]
        from    r2
        add     r4
        add     r0
        to      r9
        add     r8
        to      r5
        ldw     (r9)
        sms     (CB_ZP_D0_HI), r5               ; CB_ZP_D0_HI = y3

        ; y4 = road_y[d0 + d7]
        from    r2
        add     r3
        add     r0
        to      r9
        add     r8
        to      r5
        ldw     (r9)
        sms     (CB_ZP_D2_LO), r5               ; CB_ZP_D2_LO = y4

        ; 3-point B-spline averages (* $5555 >> 16):
        ; m2 = ((y2 + y0 + y4) * $5555) >> 16
        iwt     r6, #$5555
        lms     r0, (CB_ZP_D0_LO)               ; y2
        lms     r1, (CB_ZP_TX)                  ; y0
        add     r1
        lms     r1, (CB_ZP_D2_LO)               ; y4
        add     r1
        to      r7
        lmult                                   ; r7 = m2
        sms     (CB_ZP_CURVE_INC), r7           ; m2

        ; m1 = ((y1 + y0 + m2) * $5555) >> 16
        lms     r0, (CB_ZP_TY)                  ; y1
        lms     r1, (CB_ZP_TX)                  ; y0
        add     r1
        add     r7                              ; + m2
        to      r8
        lmult                                   ; r8 = m1
        sms     (CB_ZP_CURVE_START), r8         ; m1

        ; m3 = ((y3 + y4 + m2) * $5555) >> 16
        lms     r0, (CB_ZP_D0_HI)               ; y3
        lms     r1, (CB_ZP_D2_LO)               ; y4
        add     r1
        add     r7                              ; + m2
        to      r9
        lmult                                   ; r9 = m3
        sms     (CB_ZP_CURVE_END), r9           ; m3

        ; Compute 4 slopes s0..s3 via cb_road_div_recip8 (d6 in CB_ZP_D1)
        ; s0 = ((y0 - m1) << 2) / d6 -> CB_ZP_CXT_LO
        lms     r0, (CB_ZP_TX)                  ; y0
        lms     r4, (CB_ZP_CURVE_START)         ; m1
        sub     r4
        add     r0
        to      r1
        add     r0                              ; (y0 - m1) << 2
        lms     r2, (CB_ZP_D1)                  ; d6
        call    cb_road_div_recip8
        sms     (CB_ZP_CXT_LO), r3              ; s0

        ; s1 = ((m1 - m2) << 2) / d6 -> CB_ZP_CXT_HI
        lms     r0, (CB_ZP_CURVE_START)         ; m1
        lms     r4, (CB_ZP_CURVE_INC)           ; m2
        sub     r4
        add     r0
        to      r1
        add     r0
        lms     r2, (CB_ZP_D1)
        call    cb_road_div_recip8
        sms     (CB_ZP_CXT_HI), r3              ; s1

        ; s2 = ((m2 - m3) << 2) / d6 -> CB_ZP_CYT_LO
        lms     r0, (CB_ZP_CURVE_INC)           ; m2
        lms     r4, (CB_ZP_CURVE_END)           ; m3
        sub     r4
        add     r0
        to      r1
        add     r0
        lms     r2, (CB_ZP_D1)
        call    cb_road_div_recip8
        sms     (CB_ZP_CYT_LO), r3              ; s2

        ; s3 = ((m3 - y4) << 2) / d6 -> CB_ZP_CYT_HI
        lms     r0, (CB_ZP_CURVE_END)           ; m3
        lms     r4, (CB_ZP_D2_LO)               ; y4
        sub     r4
        add     r0
        to      r1
        add     r0
        lms     r2, (CB_ZP_D1)
        call    cb_road_div_recip8
        sms     (CB_ZP_CYT_HI), r3              ; s3

        ; Execute 4 contiguous passes writing 4 * d6 words starting at &road_y[d0 - d7]
        lms     r1, (CB_ZP_Y_PTR)
        lms     r0, (CB_ZP_TX)                  ; y0
        add     r0
        to      r5
        add     r0                              ; r5 = y0 << 2
        lms     r2, (CB_ZP_D1)                  ; d6

        lms     r3, (CB_ZP_CXT_LO)
        call    _cb_road_smooth_pass
        lms     r3, (CB_ZP_CXT_HI)
        call    _cb_road_smooth_pass
        lms     r3, (CB_ZP_CYT_LO)
        call    _cb_road_smooth_pass
        lms     r3, (CB_ZP_CYT_HI)
        call    _cb_road_smooth_pass

        iwt     r15, #@sm_next_knot
        nop

@sm_done:
        ; Compute horizon_snes_y = clamp(CB_SCREEN_H - (road_y[0] >> 4), 16, CB_SCREEN_H - 16)
        lm      r1, (CB_SCR_ROAD_Y)
        .repeat 4
            with r1
            asr
        .endrepeat
        iwt     r0, #CB_SCREEN_H
        to      r2
        sub     r1                              ; r2 = 176 - (road_y[0] >> 4)

        ibt     r4, #16
        from    r2
        cmp     r4
        bge     @horz_lo_ok
        nop
        move    r2, r4
@horz_lo_ok:
        iwt     r4, #(CB_SCREEN_H - 16)
        from    r4
        cmp     r2
        bge     @horz_hi_ok
        nop
        move    r2, r4
@horz_hi_ok:
        sms     (CB_ZP_HORIZON_SNES), r2

        ; Initialize scan_rows_w[0..175] = -1 ($FFFF), clip_y_w[0..175] = CB_SCREEN_H,
        ; and CB_ROAD_Z_CLIP_Y[0..255] = CB_SCREEN_H (128 words of $B0B0)
        iwt     r1, #CB_ROAD_Z_CLIP_Y
        iwt     r3, #((CB_SCREEN_H << 8) | CB_SCREEN_H)
        iwt     r12, #128
        cache
        move    r13, r15
        from    r3
        stw     (r1)
        inc     r1
        loop
        inc     r1

        iwt     r1, #CB_SCR_SCAN_ROWS_W
        iwt     r2, #CB_SCR_CLIP_Y_W
        ibt     r3, #<(-1)
        iwt     r4, #CB_SCREEN_H
        iwt     r12, #CB_SCREEN_H
        cache
        move    r13, r15
        from    r3
        stw     (r1)
        inc     r1
        inc     r1
        from    r4
        stw     (r2)
        inc     r2
        inc     r2
        loop
        nop
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_walk_y_scan
; Dedicated <= 120-byte 512B-cached leaf loop walking rom_line = 510 down to 1.
; ------------------------------------------------------------------------------
function _cb_road_walk_y_scan
        lm      r2, (CB_SCR_ROAD_Y + (511 * 2))
        .repeat 4
            with r2
            asr
        .endrepeat                              ; r2 = src_this = road_y[511] >> 4

        iwt     r1, #(CB_SCR_ROAD_Y + (510 * 2))
        iwt     r3, #(CB_SCREEN_H - 1)          ; r3 = cur_screen_y (175)
        iwt     r4, #CB_SCREEN_H                ; r4 = crest_y (176)
        iwt     r8, #CB_SCR_SCAN_ROWS_W
        iwt     r9, #CB_SCR_CLIP_Y_W
        iwt     r12, #510                       ; rom_line = 510..1

        cache
        move    r13, r15
        to      r5
        ldw     (r1)
        dec     r1
        dec     r1
        .repeat 4
            with r5
            asr
        .endrepeat                              ; r5 = src_next

        from    r2
        cmp     r5
        bge     @yc_chk_dip
        nop

        ; src_this < src_next: emit road scanline
        moves   r0, r3
        bmi     @yc_walk_done
        nop
        move    r2, r5                          ; src_this = src_next

        from    r3
        add     r3
        to      r6
        add     r8                              ; &scan_rows_w[cur_screen_y]
        from    r12
        lsr
        lob                                     ; (rom_line >> 1) & $00FF
        stw     (r6)

        from    r3
        cmp     r4
        bge     @yc_dec_sy
        nop
        move    r4, r3                          ; crest_y = cur_screen_y
@yc_dec_sy:
        dec     r3
        bra     @yc_walk_next
        nop

@yc_chk_dip:
        beq     @yc_walk_next
        nop
        ; src_this > src_next: hill dip behind crest -> record ceiling at z_idx & z_clip_y[rom_line>>1]
        iwt     r5, #CB_ROAD_Z_CLIP_Y
        from    r12
        lsr
        to      r6
        add     r5
        from    r4
        stb     (r6)                            ; z_clip_y[z_half] = crest_y (r4)

        move    r7, r3
        moves   r0, r7
        bpl     @yc_z_ok
        nop
        ibt     r7, #0
@yc_z_ok:
        from    r7
        add     r7
        to      r6
        add     r9                              ; &clip_y_w[z_idx]
        to      r5
        ldw     (r6)
        from    r4
        cmp     r5
        bge     @yc_walk_next
        nop
        from    r4
        stw     (r6)

@yc_walk_next:
        loop
        nop
@yc_walk_done:
        ; CB_ZP_ROAD_TOP = max(24, min(CB_ZP_HORIZON_SNES, crest_y [r4]))
        ; Splits skybox vs road HDMA at the actual topmost visible hill crest so
        ; hill-crest road scanlines are never overwritten by skybox!
        lms     r0, (CB_ZP_HORIZON_SNES)
        from    r4
        cmp     r0
        bge     @yc_rtop_horz
        nop
        move    r0, r4
@yc_rtop_horz:
        ibt     r1, #24
        cmp     r1
        bge     @yc_rtop_ok
        nop
        move    r0, r1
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
        lms     r4, (CB_ZP_ROAD_CTRL)
        ibt     r9, #0                          ; r9 = 0: r0_cx (default, incl. BOTH_P0..P1_INV!)
        ibt     r5, #CB_ROAD_R1                 ; 2
        from    r4
        cmp     r5
        beq     @cx_use_r1
        nop
        ibt     r5, #CB_ROAD_R1_SPLIT           ; 8
        from    r4
        cmp     r5
        bne     @cx_mode_ok
        nop
@cx_use_r1:
        ibt     r9, #1                          ; r9 = +1: r1_cx
@cx_mode_ok:

        iwt     r1, #(CB_SCREEN_H - 1)          ; r1 = sy (175..0)
        iwt     r2, #CB_SCREEN_H                ; r2 = running ceiling (176)
        lms     r3, (CB_ZP_ROAD_TOP)            ; r3 = road_top (actual visible road crest)
        iwt     r12, #CB_SCREEN_H

        cache
        move    r13, r15
        ; Load sr = scan_rows_w[sy] -> r4
        from    r1
        add     r1
        iwt     r5, #CB_SCR_SCAN_ROWS_W
        to      r6
        add     r5
        to      r4
        ldw     (r6)

        iwt     r5, #CB_ROAD_SCAN_ROWS_OFF
        from    r1
        to      r6
        add     r5                              ; r6 = &cb_road_scan_rows[sy]

        moves   r0, r4
        bmi     @prop_sky_row
        nop

        ; Road row present (sr >= 0): running = min(running, sy + 1)
        from    r1
        to      r7
        add     #1
        from    r7
        cmp     r2
        bge     @prop_wr_sr
        nop
        move    r2, r7
@prop_wr_sr:
        from    r4
        stb     (r6)                            ; cb_road_scan_rows[sy] = sr (0..255)
        move    r7, r4                          ; r7 = row_idx = sr
        bra     @prop_cx
        nop

@prop_sky_row:
        ibt     r0, #<(-1)                      ; $FF sky marker
        stb     (r6)
        ibt     r7, #0                          ; row_idx = 0 (horizon vanishing point)

@prop_cx:
        ; Scale row_idx (0..255) -> y_bg2 = (row_idx * 7) >> 3 (0..223), byte offset = y_bg2 * 4
        from    r7
        add     r7
        add     r0
        add     r0                              ; row_idx * 8
        sub     r7                              ; row_idx * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0                              ; y_bg2 * 2
        to      r7
        add     r0                              ; r7 = y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)

        moves   r0, r9
        bpl     @prop_cx_chk_r1
        nop

        ; Dual-road centerline (road_ctrl in {3,4,5,6}): (r0_cx + r1_cx) >> 1
        iwt     r5, #CB_SCR_ROAD0_H
        from    r7
        to      r6
        add     r5
        to      r8
        ldw     (r6)
        iwt     r0, #128
        to      r8
        sub     r8                              ; r8 = r0_cx = 128 - r0_h

        iwt     r5, #CB_SCR_ROAD1_H
        from    r7
        to      r6
        add     r5
        to      r4
        ldw     (r6)
        iwt     r0, #128
        sub     r4                              ; r0 = r1_cx = 128 - r1_h
        add     r8
        to      r8
        asr                                     ; r8 = (r0_cx + r1_cx) >> 1 (signed)
        bra     @prop_cx_wr
        nop

@prop_cx_chk_r1:
        beq     @prop_cx_r0
        nop
        iwt     r5, #CB_SCR_ROAD1_H
        bra     @prop_cx_ld1
        nop
@prop_cx_r0:
        iwt     r5, #CB_SCR_ROAD0_H
@prop_cx_ld1:
        from    r7
        to      r6
        add     r5
        to      r8
        ldw     (r6)
        iwt     r0, #128
        to      r8
        sub     r8                              ; r8 = 128 - r*_h

@prop_cx_wr:
        from    r1
        add     r1
        iwt     r5, #CB_ROAD_SCREEN_CX_OFF
        to      r6
        add     r5
        from    r8
        stw     (r6)

        ; clip_y[sy] = min(clip_y_w[sy], (sy < horizon_snes) ? running : CB_SCREEN_H)
        iwt     r8, #CB_SCREEN_H
        from    r1
        cmp     r3
        bge     @prop_lim_ok
        nop
        move    r8, r2
@prop_lim_ok:
        from    r1
        add     r1
        iwt     r5, #CB_SCR_CLIP_Y_W
        to      r6
        add     r5
        to      r7
        ldw     (r6)                            ; r7 = clip_y_w[sy]
        from    r8
        cmp     r7
        bge     @prop_cy_ok
        nop
        move    r7, r8
@prop_cy_ok:
        iwt     r5, #CB_SRAM_CLIP_Y_OFF
        from    r1
        to      r6
        add     r5
        from    r7
        stb     (r6)

        dec     r1
        loop
        nop

        return
endfunction

.endif ; __CB_ROAD_YCLIP_DEFINED__
