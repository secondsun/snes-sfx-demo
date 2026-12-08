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

        ; 3. Accumulate 512 road_y entries, walk rom_line = 510..1, and export clip_y / screen_cx
        call    _cb_road_accum_y_sections
        call    _cb_road_walk_y_scan
        call    _cb_road_export_clip_cx
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_accum_y_sections
; Dedicated <= 320-byte 512B-cached leaf accumulating 512 road_y entries across
; 7 sections, resolving horizon_snes_y, and initializing scan_rows_w / clip_y_w.
; ------------------------------------------------------------------------------
function _cb_road_accum_y_sections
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

        ; s_idx > 0: delta = hill_deltas[s_idx - 1]
        from    r1
        sub     #1
        add     r0                              ; (s_idx - 1) * 2
        iwt     r4, #(CB_SRAM_DESC_OFF + CB_DESC_HILL_DELTAS_OFF)
        to      r2
        add     r4
        to      r5
        ldw     (r2)                            ; r5 = signed hill_deltas[s_idx - 1]

        ; 32-bit signed (r5 * (height_start - $0100)) >> 4
        lms     r6, (CB_ZP_D1)
        from    r5
        to      r7
        lmult                                   ; r7:r4 = delta * (height_start - $0100)
        .repeat 4
            with r7
            asr
            with r4
            ror
        .endrepeat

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
        ; 5. Compute horizon_snes_y = clamp(192 - (road_y[0] >> 4), 16, 176)
        lm      r1, (CB_SCR_ROAD_Y)
        .repeat 4
            with r1
            asr
        .endrepeat
        iwt     r0, #192
        to      r2
        sub     r1                              ; r2 = 192 - (road_y[0] >> 4)

        ibt     r4, #16
        from    r2
        cmp     r4
        bge     @horz_lo_ok
        nop
        move    r2, r4
@horz_lo_ok:
        iwt     r4, #176
        from    r4
        cmp     r2
        bge     @horz_hi_ok
        nop
        move    r2, r4
@horz_hi_ok:
        sms     (CB_ZP_HORIZON_SNES), r2

        ; 6. Initialize scan_rows_w[0..191] = -1 ($FFFF) and clip_y_w[0..191] = 192
        iwt     r1, #CB_SCR_SCAN_ROWS_W
        iwt     r2, #CB_SCR_CLIP_Y_W
        ibt     r3, #<(-1)
        iwt     r4, #192
        iwt     r12, #192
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
        iwt     r3, #191                        ; r3 = cur_screen_y
        iwt     r4, #192                        ; r4 = crest_y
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
        ; src_this > src_next: hill dip behind crest -> record ceiling at z_idx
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
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_export_clip_cx
; Dedicated <= 220-byte 512B-cached leaf loop propagating clip_y[192] ceiling
; (sy = 191..0) and exporting:
;   - CB_SRAM_CLIP_Y_OFF    ($70:1C00..$70:1CBF, 192 B)
;   - CB_ROAD_SCAN_ROWS_OFF ($70:C180..$70:C23F, 192 B)
;   - CB_ROAD_SCREEN_CX_OFF ($70:C000..$70:C17F, 192 signed words:
;       road_ctrl in {3..6} -> (r0_cx + r1_cx) >> 1 highway centerline,
;       road_ctrl in {2,8}  -> r1_cx,
;       else                -> r0_cx;
;       indexed via y_bg2 = (row_idx * 7) >> 3 so word index y_bg2*2 <= 446!)
; ------------------------------------------------------------------------------
function _cb_road_export_clip_cx
        lms     r4, (CB_ZP_ROAD_CTRL)
        ibt     r9, #0                          ; r9 = 0: r0_cx (default)
        ibt     r5, #CB_ROAD_R1                 ; 2
        from    r4
        cmp     r5
        beq     @cx_use_r1
        nop
        ibt     r5, #CB_ROAD_R1_SPLIT           ; 8
        from    r4
        cmp     r5
        beq     @cx_use_r1
        nop
        ibt     r5, #CB_ROAD_BOTH_P0            ; 3
        from    r4
        cmp     r5
        blt     @cx_mode_ok
        nop
        ibt     r5, #(CB_ROAD_BOTH_P1_INV + 1)  ; 7
        from    r4
        cmp     r5
        bge     @cx_mode_ok
        nop
        ibt     r9, #<(-1)                      ; r9 = -1: (r0_cx + r1_cx) >> 1
        bra     @cx_mode_ok
        nop
@cx_use_r1:
        ibt     r9, #1                          ; r9 = +1: r1_cx
@cx_mode_ok:

        iwt     r1, #191                        ; r1 = sy (191..0)
        iwt     r2, #192                        ; r2 = running ceiling
        lms     r3, (CB_ZP_HORIZON_SNES)        ; r3 = horizon_snes
        iwt     r12, #192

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
        with    r8
        asr                                     ; r0_h >> 1
        iwt     r0, #128
        to      r8
        sub     r8                              ; r8 = r0_cx = 128 - (r0_h >> 1)

        iwt     r5, #CB_SCR_ROAD1_H
        from    r7
        to      r6
        add     r5
        to      r4
        ldw     (r6)
        with    r4
        asr                                     ; r1_h >> 1
        iwt     r0, #128
        sub     r4                              ; r0 = r1_cx = 128 - (r1_h >> 1)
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
        with    r8
        asr
        iwt     r0, #128
        to      r8
        sub     r8                              ; r8 = 128 - (r*_h >> 1)

@prop_cx_wr:
        from    r1
        add     r1
        iwt     r5, #CB_ROAD_SCREEN_CX_OFF
        to      r6
        add     r5
        from    r8
        stw     (r6)

        ; clip_y[sy] = min(clip_y_w[sy], (sy < horizon_snes) ? running : 192)
        iwt     r8, #192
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
