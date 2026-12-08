; ==============================================================================
; cb_road_hdma.i — Double-Buffered 4-Channel FX3 HDMA Table Builder (CH1..CH4)
;
; Emits byte-exact Mode 3 (CH1/CH2/CH3) and Mode 1 (CH4) 192-line HDMA tables into
; CB_OUT0 ($70:0600) or CB_OUT1 ($70:1100) matching src/cpu/ppu/cb_ppu_hdma.s
; and tools/gen_golden_vectors.py::compute_ch4_merge_window.
;
; Uses byte-addressed stb helper _cb_hdma_wr16 across both 96-line blocks so
; odd byte offsets after byte 390 (Mode 3) and byte 196 (Mode 1) NEVER issue
; unaligned stw instructions on FX3 hardware.
; ==============================================================================

.ifndef ::__CB_ROAD_HDMA_DEFINED__
::__CB_ROAD_HDMA_DEFINED__ = 1

.segment "GSUCODE"

; PPU & Tilemap Layout Constants (synced with cb_ppu_defs.i & cb_ppu_hdma.s)
CB_ROAD_BG2_LIGHT_Y     = 64                    ; Y =  64..287 (224 rows)
CB_ROAD_BG2_DARK_Y      = 288                   ; Y = 288..511 (224 rows)
CB_ROAD_BG3_LIGHT_Y     = 24                    ; Y =  24..135 (112 rows)
CB_ROAD_BG3_DARK_Y      = 136                   ; Y = 136..247 (112 rows)
CB_ROAD_BG3_BLANK_Y     = 248                   ; Y = 248..255 (blank prio 0)

CB_ROAD_M3_END_OFF      = 775
CB_ROAD_M1_END_OFF      = 389

; Writes 16-bit little-endian word from ValReg to (PtrReg) via two byte stores
; and advances PtrReg by 2. Safe on both even and odd RAM addresses!
; Clobbers: r0, PtrReg
.macro _cb_hdma_wr16 PtrReg, ValReg
        from    ValReg
        stb     (PtrReg)
        inc     PtrReg
        from    ValReg
        hib
        stb     (PtrReg)
        inc     PtrReg
.endmacro

; ------------------------------------------------------------------------------
; _cb_road_init_mode3_hdr
; Writes Mode 3 HDMA block headers (16-line skip, $80|96 upper, $80|96 lower,
; $00 terminator) at channel base r1.
; In:       r1 = channel base in Bank $70 ($0600+$0000, +$0310, +$0620, etc.)
; Clobbers: r0, r2, r3, flags
; ------------------------------------------------------------------------------
function _cb_road_init_mode3_hdr
        move    r2, r1
        ibt     r0, #16
        stb     (r2)
        inc     r2
        ibt     r0, #0
        stb     (r2)
        inc     r2
        stb     (r2)
        inc     r2
        stb     (r2)
        inc     r2
        stb     (r2)
        inc     r2
        iwt     r3, #$00E0                      ; $80 | 96
        from    r3
        stb     (r2)                            ; +5

        iwt     r0, #390
        to      r2
        add     r1
        from    r3
        stb     (r2)                            ; +390

        iwt     r0, #CB_ROAD_M3_END_OFF
        to      r2
        add     r1
        ibt     r0, #0
        stb     (r2)                            ; +775 ($00 terminator)
        return
endfunction

; ------------------------------------------------------------------------------
; cb_road_emit_hdma
; Populates CH1 (BG2 sky/Road 0), CH2 (BG3 HUD/Road 1), CH3 (CGRAM[0] sky/ground),
; CH4 (WH0/WH1 merge window), and CB_OUT_HORIZON_Y_OFF in CB_OUT[back_buf].
; In:       CB_ZP_HORIZON_SNES, CB_SCR_SCAN_ROWS_W, CB_SCR_ROAD0_H, CB_SCR_ROAD1_H
; Out:      CB_OUT[back_buf] populated (2,752 B HDMA + horizon_y)
; Clobbers: r0..r9, r12, r13, r14, flags
; ------------------------------------------------------------------------------
function cb_road_emit_hdma
        ; 1. Select CB_OUT0 ($0600) or CB_OUT1 ($1100) from desc.back_buf
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @hdma_out1
        nop
        iwt     r1, #CB_SRAM_OUT0_OFF
        bra     @hdma_got_out
        nop
@hdma_out1:
        iwt     r1, #CB_SRAM_OUT1_OFF
@hdma_got_out:
        sms     (CB_ZP_OUT_BASE), r1

        ; Write computed horizon_snes_y to CB_OUT[back_buf] + CB_OUT_HORIZON_Y_OFF
        iwt     r0, #CB_OUT_HORIZON_Y_OFF
        to      r2
        add     r1
        lms     r0, (CB_ZP_HORIZON_SNES)
        stw     (r2)

        ; 2. Pre-fetch reciprocal_table[85] ($0303) from gsu_recip.i for CH4 half_w
        ibt     r2, #85
        reciprocal_lookup_rom r2, r3
        sms     (CB_ZP_RECIP_85), r3

        ; 3. Snapshot descriptor parameters & flags into ZP
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        sms     (CB_ZP_ROAD_CTRL), r1
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        sms     (CB_ZP_ROAD_WIDTH), r2

        ; r1_on = 1 iff 2 <= road_ctrl <= 8
        ibt     r3, #0
        ibt     r4, #CB_ROAD_R1
        from    r1
        cmp     r4
        blt     @r1_flag_done
        nop
        ibt     r4, #(CB_ROAD_R1_SPLIT + 1)
        from    r1
        cmp     r4
        bge     @r1_flag_done
        nop
        ibt     r3, #1
@r1_flag_done:
        sms     (CB_ZP_R1_ON), r3

        ; win1_on = 1 iff (3 <= road_ctrl <= 6) and (road_width unsigned <= $00F0)
        ibt     r3, #0
        ibt     r4, #CB_ROAD_BOTH_P0            ; 3
        from    r1
        cmp     r4
        blt     @w1_flag_done
        nop
        ibt     r4, #(CB_ROAD_BOTH_P1_INV + 1)  ; 7
        from    r1
        cmp     r4
        bge     @w1_flag_done
        nop
        iwt     r4, #$00F1
        from    r2
        cmp     r4
        bcs     @w1_flag_done                   ; unsigned >= $00F1 -> off
        nop
        ibt     r3, #1
@w1_flag_done:
        sms     (CB_ZP_WIN1_ON), r3

        ; stripe_phase = road_pos_lo + road_pos_fine
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_pos_lo)
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_pos_fine)
        from    r1
        add     r2
        sms     (CB_ZP_STRIPE_PHASE), r0

        ; sky_hofs & $03FF, sky_vofs
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_hscroll)
        iwt     r2, #$03FF
        from    r1
        and     r2
        sms     (CB_ZP_SKY_HOFS), r0
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_vscroll)
        sms     (CB_ZP_SKY_VOFS), r0

        ; Resolve 5-band sky intermediate colors (0 falls back to sky_col_top / sky_col_mid)
        lm      r1, (CB_SRAM_DESC_OFF + CB_DESC_SKY_UPPER_MID_OFF)
        moves   r0, r1
        bne     @um_ok
        nop
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_col_top)
@um_ok:
        sms     (CB_ZP_SKY_UPPER_MID), r1

        lm      r1, (CB_SRAM_DESC_OFF + CB_DESC_SKY_LOWER_MID_OFF)
        moves   r0, r1
        bne     @lm_ok
        nop
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_col_mid)
@lm_ok:
        sms     (CB_ZP_SKY_LOWER_MID), r1

        ; 4. Write Mode 3 & Mode 1 HDMA headers & $00 terminators
        lms     r1, (CB_ZP_OUT_BASE)
        call    _cb_road_init_mode3_hdr

        lms     r0, (CB_ZP_OUT_BASE)
        iwt     r2, #CB_OUT_CH2_OFF
        to      r1
        add     r2
        call    _cb_road_init_mode3_hdr

        lms     r0, (CB_ZP_OUT_BASE)
        iwt     r2, #CB_OUT_CH3_OFF
        to      r1
        add     r2
        call    _cb_road_init_mode3_hdr

        ; CH4 Mode 1 header (+0: 16, +1: $FF, +2: $00, +3: $E0, +196: $E0, +389: $00)
        lms     r0, (CB_ZP_OUT_BASE)
        iwt     r2, #CB_OUT_CH4_OFF
        to      r1
        add     r2
        move    r2, r1
        ibt     r0, #16
        stb     (r2)
        inc     r2
        ibt     r0, #<(-1)                      ; $FF
        stb     (r2)
        inc     r2
        ibt     r0, #0
        stb     (r2)
        inc     r2
        iwt     r3, #$00E0
        from    r3
        stb     (r2)                            ; +3

        iwt     r0, #196
        to      r2
        add     r1
        from    r3
        stb     (r2)                            ; +196

        iwt     r0, #CB_ROAD_M1_END_OFF
        to      r2
        add     r1
        ibt     r0, #0
        stb     (r2)                            ; +389

        ; 5. Initialize running table pointers:
        ;    r8 = m3_ptr (out_base + 6), r9 = m1_ptr (out_base + CB_OUT_CH4_OFF + 4)
        lms     r0, (CB_ZP_OUT_BASE)
        to      r8
        add     #6
        iwt     r2, #(CB_OUT_CH4_OFF + 4)
        lms     r0, (CB_ZP_OUT_BASE)
        to      r9
        add     r2
        ibt     r7, #0                          ; r7 = Y = 0

        call    _cb_road_emit_sky_hdma
        call    _cb_road_emit_ground_hdma
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_emit_sky_hdma
; Dedicated <= 240-byte 512B-cached leaf loop emitting Y = 0 .. horizon_snes_y - 1.
; In/Out:   r7 = Y, r8 = m3_ptr, r9 = m1_ptr
; ------------------------------------------------------------------------------
function _cb_road_emit_sky_hdma
        lms     r12, (CB_ZP_HORIZON_SNES)       ; horizon_snes_y >= 16

        cache
        move    r13, r15
        ; Skip 1-byte second-block header ($E0) when crossing Y == 96
        iwt     r1, #96
        from    r7
        cmp     r1
        bne     @sky_no_hdr
        nop
        inc     r8
        inc     r9
@sky_no_hdr:
        ; sky_dist (r5) = horizon_snes - Y
        lms     r0, (CB_ZP_HORIZON_SNES)
        to      r5
        sub     r7

        ; --- CH1 (BG2 Skybox): HOFS = sky_hofs, VOFS = (clamp(64 - sky_dist + sky_vofs, 0, 63) - 17 - Y) & $03FF ---
        ;     When raw 64 - sky_dist + sky_vofs < 0, CH4 masks BG2 ($FF00: WH0=0, WH1=255)
        ;     so CH3 CGRAM[0] sky gradient shows cleanly without top-row cloud vertical streaks.
        iwt     r6, #$00FF                      ; default CH4: Window 1 off (WH0=255, WH1=0)
        iwt     r0, #64
        sub     r5
        lms     r1, (CB_ZP_SKY_VOFS)
        to      r2
        add     r1
        moves   r0, r2
        bpl     @sky_r_pos
        nop
        ibt     r2, #0
        iwt     r6, #$FF00                      ; raw < 0: CH4 masks BG2 (WH0=0, WH1=255)
@sky_r_pos:
        ibt     r1, #63
        from    r1
        cmp     r2
        bge     @sky_r_ok
        nop
        move    r2, r1
@sky_r_ok:
        iwt     r1, #CB_ACTIVE_START_V
        from    r2
        sub     r1
        sub     r7
        iwt     r4, #$03FF
        to      r3
        and     r4                              ; r3 = BG2VOFS

        move    r1, r8                          ; CH1 ptr
        lms     r2, (CB_ZP_SKY_HOFS)
        _cb_hdma_wr16 r1, r2
        _cb_hdma_wr16 r1, r3

        ; --- CH2 (BG3): Y < 24 -> HUD (-17 & $03FF), Y >= 24 -> blank row 248 ((231 - Y) & $03FF) ---
        iwt     r2, #CB_OUT_CH2_OFF
        from    r8
        to      r1
        add     r2                              ; CH2 ptr
        ibt     r2, #0
        _cb_hdma_wr16 r1, r2                    ; BG3HOFS = 0

        ibt     r2, #24
        from    r7
        cmp     r2
        bge     @sky_bg3_blank
        nop
        iwt     r3, #((65536 - CB_ACTIVE_START_V) & $03FF)
        bra     @sky_bg3_wr
        nop
@sky_bg3_blank:
        iwt     r0, #(CB_ROAD_BG3_BLANK_Y - CB_ACTIVE_START_V)
        sub     r7
        to      r3
        and     r4
@sky_bg3_wr:
        _cb_hdma_wr16 r1, r3

        ; --- CH3 (CGRAM[0] 5-band Sky Gradient): CGADD = $0000, color from sky_dist (r5) ---
        iwt     r2, #CB_OUT_CH3_OFF
        from    r8
        to      r1
        add     r2                              ; CH3 ptr
        ibt     r2, #0
        _cb_hdma_wr16 r1, r2                    ; CGADD = $0000

        ibt     r2, #12
        from    r5
        cmp     r2
        blt     @sc_horz
        nop
        ibt     r2, #26
        from    r5
        cmp     r2
        blt     @sc_low
        nop
        ibt     r2, #42
        from    r5
        cmp     r2
        blt     @sc_mid
        nop
        ibt     r2, #58
        from    r5
        cmp     r2
        blt     @sc_up
        nop
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_col_top)
        bra     @sc_wr
        nop
@sc_up:
        lms     r3, (CB_ZP_SKY_UPPER_MID)
        bra     @sc_wr
        nop
@sc_mid:
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_col_mid)
        bra     @sc_wr
        nop
@sc_low:
        lms     r3, (CB_ZP_SKY_LOWER_MID)
        bra     @sc_wr
        nop
@sc_horz:
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sky_col_horizon)
@sc_wr:
        _cb_hdma_wr16 r1, r3

        ; --- CH4 (Window 1: $FF00 masks BG2 above 64px skybox; $00FF shows BG2 clouds) ---
        _cb_hdma_wr16 r9, r6                    ; advances r9 by 2

        with    r8
        add     #4
        inc     r7
        loop
        nop

        return
endfunction

; ------------------------------------------------------------------------------
; _cb_road_emit_ground_hdma
; Dedicated <= 460-byte 512B-cached leaf loop emitting Y = horizon_snes_y .. 191.
; In/Out:   r7 = Y, r8 = m3_ptr, r9 = m1_ptr
; ------------------------------------------------------------------------------
function _cb_road_emit_ground_hdma
        iwt     r0, #CB_SCREEN_H
        sub     r7
        move    r12, r0                         ; r12 = 192 - horizon_snes_y

        cache
        move    r13, r15
        ; Skip 1-byte second-block header ($E0) when crossing Y == 96
        iwt     r1, #96
        from    r7
        cmp     r1
        bne     @rd_no_hdr
        nop
        inc     r8
        inc     r9
@rd_no_hdr:
        ; 1. Resolve row_idx = (scan_rows_w[Y] >= 0) ? scan_rows_w[Y] : 0
        from    r7
        add     r7
        iwt     r1, #CB_SCR_SCAN_ROWS_W
        to      r2
        add     r1
        to      r5
        ldw     (r2)
        moves   r0, r5
        bpl     @rd_row_ok
        nop
        ibt     r5, #0
@rd_row_ok:
        sms     (CB_ZP_ROW_IDX), r5

        ; 2. Compute perspective stripe parity via gsu_recip.i + cb_lmult:
        ;    d = (row_idx >> 1) + 8 (in 8..135), Z = (10 * recip[d]) >> 8 = 2560 / d
        from    r5
        lsr
        to      r2
        add     #8
        reciprocal_lookup_rom r2, r6
        ibt     r1, #10
        cb_lmult r1, r3                         ; r3 = Z(row_idx)
        lms     r1, (CB_ZP_STRIPE_PHASE)
        from    r3
        add     r1
        ibt     r2, #$20
        and     r2                              ; 0 = light, $20 = dark
        sms     (CB_ZP_STRIPE_DARK), r0

        ; 3. Map row_idx (0..255) to BG2 Road 0 row y_bg2 = (row_idx * 7) >> 3 (0..223)
        from    r5
        add     r5
        add     r0
        add     r0                              ; row_idx * 8
        sub     r5                              ; row_idx * 7
        lsr
        lsr
        lsr
        move    r6, r0                          ; r6 = y_bg2 (0..223)

        ; --- CH3 (CGRAM[0] Ground Stripe) ---
        iwt     r2, #CB_OUT_CH3_OFF
        from    r8
        to      r1
        add     r2
        ibt     r2, #0
        _cb_hdma_wr16 r1, r2                    ; CGADD = $0000

        lms     r0, (CB_ZP_STRIPE_DARK)
        moves   r0, r0
        bne     @rd_dark_cols
        nop
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::gnd_col_light)
        iwt     r2, #(CB_ROAD_BG2_LIGHT_Y - CB_ACTIVE_START_V)
        ibt     r4, #(CB_ROAD_BG3_LIGHT_Y - CB_ACTIVE_START_V)
        bra     @rd_ch3_wr
        nop
@rd_dark_cols:
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::gnd_col_dark)
        iwt     r2, #(CB_ROAD_BG2_DARK_Y - CB_ACTIVE_START_V)
        ibt     r4, #(CB_ROAD_BG3_DARK_Y - CB_ACTIVE_START_V)
@rd_ch3_wr:
        _cb_hdma_wr16 r1, r3

        ; --- CH1 (BG2 Road 0): HOFS = (128 + (r0_h >> 1)) & $03FF, VOFS = (vbase + y_bg2 - Y) & $03FF ---
        ; Index CB_SCR_ROAD0_H by y_bg2 * 2 (byte offset y_bg2 * 4 <= 892) so bottom
        ; scanlines never touch the $3210 sentinel at indices 448..511.
        ; Save BG3 vbase (r4) in CB_ZP_D1 temporarily.
        sms     (CB_ZP_D1), r4

        from    r6
        add     r6
        add     r0                              ; y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)
        iwt     r1, #CB_SCR_ROAD0_H
        to      r3
        add     r1
        to      r4
        ldw     (r3)                            ; r4 = road0_h[y_bg2 * 2]
        with    r4
        asr                                     ; r4 = r0_h >> 1

        iwt     r0, #128
        sub     r4
        sms     (CB_ZP_TX), r0                  ; cache r0_cx = 128 - (r0_h >> 1) for CH4!

        iwt     r3, #$03FF
        iwt     r0, #128
        add     r4
        to      r4
        and     r3                              ; r4 = BG2HOFS

        from    r2
        add     r6
        sub     r7
        to      r2
        and     r3                              ; r2 = BG2VOFS

        move    r1, r8                          ; CH1 ptr
        _cb_hdma_wr16 r1, r4
        _cb_hdma_wr16 r1, r2

        ; --- CH2 (BG3 HUD if Y < 24, Road 1 if r1_on, else blank row 248) ---
        iwt     r2, #CB_OUT_CH2_OFF
        from    r8
        to      r1
        add     r2                              ; CH2 ptr

        ibt     r2, #24
        from    r7
        cmp     r2
        bge     @rd_chk_r1
        nop
        ibt     r2, #0
        _cb_hdma_wr16 r1, r2
        iwt     r2, #((65536 - CB_ACTIVE_START_V) & $03FF)
        _cb_hdma_wr16 r1, r2
        bra     @rd_ch4
        nop

@rd_chk_r1:
        lms     r0, (CB_ZP_R1_ON)
        moves   r0, r0
        beq     @rd_r1_blank
        nop

        ; Road 1 enabled: HOFS = (128 + (r1_h >> 1)) & $03FF, VOFS = (bg3_vbase + (y_bg2 >> 1) - Y) & $03FF
        from    r6
        add     r6
        add     r0                              ; y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)
        iwt     r2, #CB_SCR_ROAD1_H
        to      r4
        add     r2
        to      r4
        ldw     (r4)                            ; r4 = road1_h[y_bg2 * 2]
        with    r4
        asr
        iwt     r0, #128
        add     r4
        to      r4
        and     r3                              ; r4 = BG3HOFS

        from    r6
        lsr                                     ; y_bg3 = y_bg2 >> 1 (0..111)
        lms     r2, (CB_ZP_D1)
        add     r2
        sub     r7
        to      r2
        and     r3                              ; r2 = BG3VOFS

        _cb_hdma_wr16 r1, r4
        _cb_hdma_wr16 r1, r2
        bra     @rd_ch4
        nop

@rd_r1_blank:
        ibt     r2, #0
        _cb_hdma_wr16 r1, r2
        iwt     r0, #(CB_ROAD_BG3_BLANK_Y - CB_ACTIVE_START_V)
        sub     r7
        to      r2
        and     r3
        _cb_hdma_wr16 r1, r2

        ; --- CH4 (Window 1 WH0/WH1 Inner-Curb Seam Mask: WH0 = max(0, mid_x), WH1 = 255) ---
@rd_ch4:
        lms     r0, (CB_ZP_WIN1_ON)
        moves   r0, r0
        beq     @ch4_off
        nop

        ; Compute r1_cx (r1) = 128 - (road1_h[y_bg2 * 2] >> 1) before cb_lmult uses r6
        from    r6
        add     r6
        add     r0                              ; y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)
        iwt     r2, #CB_SCR_ROAD1_H
        to      r1
        add     r2
        to      r1
        ldw     (r1)
        with    r1
        asr
        iwt     r0, #128
        to      r1
        sub     r1                              ; r1 = r1_cx (preserved across cb_lmult)

        ; half_w (r3) = 4 + (row_idx * 192) // 255 via cb_lmult(row_idx << 6, recip[85])
        from    r5
        add     r5
        .repeat 5
            add r0
        .endrepeat
        move    r2, r0                          ; r2 = row_idx << 6 (0..16320)
        lms     r6, (CB_ZP_RECIP_85)            ; $0303
        cb_lmult r2, r3
        with    r3
        add     #1
        from    r3
        hib
        to      r3
        add     #4                              ; r3 = exact half_w

        ; Check road overlap: r0_right (r0_cx + half_w) > r1_left (r1_cx - half_w)
        lms     r2, (CB_ZP_TX)                  ; r2 = r0_cx
        from    r2
        to      r4
        add     r3                              ; r4 = r0_right
        from    r1
        to      r6
        sub     r3                              ; r6 = r1_left
        from    r6
        cmp     r4
        bge     @ch4_off
        nop

        ; Seam mid_x (r6) = (r0_cx + r1_cx) >> 1 (signed)
        from    r2
        add     r1
        to      r6
        asr

        ; If mid_x >= 256 -> disabled ($00FF)
        iwt     r4, #256
        from    r6
        cmp     r4
        bge     @ch4_off
        nop

        ; WH0 = max(0, mid_x), WH1 = 255 ($FF00 | WH0)
        moves   r0, r6
        bpl     @wh0_pos
        nop
        ibt     r6, #0
@wh0_pos:
        iwt     r4, #$FF00
        from    r6
        to      r3
        or      r4
        bra     @ch4_wr
        nop

@ch4_off:
        iwt     r3, #$00FF
@ch4_wr:
        _cb_hdma_wr16 r9, r3                    ; advances r9 by 2

        with    r8
        add     #4
        inc     r7
        loop
        nop

        return
endfunction

.endif ; __CB_ROAD_HDMA_DEFINED__
