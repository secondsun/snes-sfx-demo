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

CB_ROAD_TOP_SKIP        = (CB_ACTIVE_START_V - 1) ; 24 top forced-blank lines (V=1..24)
CB_ROAD_HALF_LINES      = (CB_SCREEN_H / 2)       ; 88 continuous lines/block (88+88=176)
CB_ROAD_M3_HI_HDR       = (6 + (CB_ROAD_HALF_LINES * 4))       ; 358
CB_ROAD_M3_END_OFF      = (CB_ROAD_M3_HI_HDR + 1 + (CB_ROAD_HALF_LINES * 4)) ; 711
CB_ROAD_M1_HI_HDR       = (4 + (CB_ROAD_HALF_LINES * 2))       ; 180
CB_ROAD_M1_END_OFF      = (CB_ROAD_M1_HI_HDR + 1 + (CB_ROAD_HALF_LINES * 2)) ; 357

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
; Writes Mode 3 HDMA block headers (24-line skip, $80|88 upper, $80|88 lower,
; $00 terminator) at channel base r1.
; In:       r1 = channel base in Bank $70 ($0600+$0000, +$0310, +$0620, etc.)
; Clobbers: r0, r2, r3, flags
; ------------------------------------------------------------------------------
function _cb_road_init_mode3_hdr
        move    r2, r1
        ibt     r0, #CB_ROAD_TOP_SKIP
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
        iwt     r3, #($80 | CB_ROAD_HALF_LINES) ; $D8 = $80 | 88
        from    r3
        stb     (r2)                            ; +5

        iwt     r0, #CB_ROAD_M3_HI_HDR
        to      r2
        add     r1
        from    r3
        stb     (r2)                            ; +358

        iwt     r0, #CB_ROAD_M3_END_OFF
        to      r2
        add     r1
        ibt     r0, #0
        stb     (r2)                            ; +711 ($00 terminator)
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

        ; 2. Snapshot descriptor parameters & exact ORoad::road_ctrl (0..8) gating into ZP:
        ;    road_ctrl: 0=OFF, 1=R0, 2=R1, 3..6=BOTH, 7=R0_SPLIT, 8=R1_SPLIT
        ;    r0_on = 1 iff road_ctrl in {1, 3, 4, 5, 6, 7}
        ;    r1_on = 1 iff road_ctrl in {2, 3, 4, 5, 6, 8}
        ;    win1_mode:
        ;      -1 ($FFFF): r0_on == 0 -> CH4 emits $FF00 (full-width mask hiding BG2 Road 0!)
        ;       0        : r0_on == 1, r1_on == 0 -> CH4 emits $00FF (Window 1 disabled)
        ;      +1        : r0_on == 1, r1_on == 1 -> per-scanline overlap check (no global rw cap!)
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        sms     (CB_ZP_ROAD_CTRL), r1
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        sms     (CB_ZP_ROAD_WIDTH), r2

        ibt     r3, #0                          ; r3 = r0_on
        ibt     r4, #0                          ; r4 = r1_on
        moves   r0, r1
        beq     @ctrl_flags_done                ; 0 = CB_ROAD_OFF: both off
        nop
        ibt     r5, #CB_ROAD_R0                 ; 1
        from    r1
        cmp     r5
        beq     @ctrl_r0_only
        nop
        ibt     r5, #CB_ROAD_R0_SPLIT           ; 7
        from    r1
        cmp     r5
        beq     @ctrl_r0_only
        nop
        ibt     r5, #CB_ROAD_R1                 ; 2
        from    r1
        cmp     r5
        beq     @ctrl_r1_only
        nop
        ibt     r5, #CB_ROAD_R1_SPLIT           ; 8
        from    r1
        cmp     r5
        beq     @ctrl_r1_only
        nop
        ; 3..6 (CB_ROAD_BOTH_P0..P1_INV): both roads ON
        ibt     r5, #CB_ROAD_BOTH_P0            ; 3
        from    r1
        cmp     r5
        blt     @ctrl_flags_done
        nop
        ibt     r5, #(CB_ROAD_BOTH_P1_INV + 1)  ; 7
        from    r1
        cmp     r5
        bge     @ctrl_flags_done
        nop
        ibt     r3, #1
        ibt     r4, #1
        bra     @ctrl_flags_done
        nop
@ctrl_r0_only:
        ibt     r3, #1
        bra     @ctrl_flags_done
        nop
@ctrl_r1_only:
        ibt     r4, #1
@ctrl_flags_done:
        sms     (CB_ZP_R0_ON), r3
        sms     (CB_ZP_R1_ON), r4

        ; Derive win1_mode: r0_on == 0 -> -1; r1_on == 1 -> +1; else 0
        moves   r0, r3
        bne     @w1_r0_active
        nop
        ibt     r5, #<(-1)                      ; Full-screen BG2 Road 0 blank mask ($FF00)
        bra     @w1_flag_done
        nop
@w1_r0_active:
        move    r5, r4                          ; 0 if R0-only, 1 if BOTH roads active
@w1_flag_done:
        sms     (CB_ZP_WIN1_MODE), r5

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

        ; CH4 Mode 1 header (+0: 24, +1: $FF, +2: $00, +3: $D8, +180: $D8, +357: $00)
        lms     r0, (CB_ZP_OUT_BASE)
        iwt     r2, #CB_OUT_CH4_OFF
        to      r1
        add     r2
        move    r2, r1
        ibt     r0, #CB_ROAD_TOP_SKIP
        stb     (r2)
        inc     r2
        ibt     r0, #<(-1)                      ; $FF
        stb     (r2)
        inc     r2
        ibt     r0, #0
        stb     (r2)
        inc     r2
        iwt     r3, #($80 | CB_ROAD_HALF_LINES)
        from    r3
        stb     (r2)                            ; +3

        iwt     r0, #CB_ROAD_M1_HI_HDR
        to      r2
        add     r1
        from    r3
        stb     (r2)                            ; +180

        iwt     r0, #CB_ROAD_M1_END_OFF
        to      r2
        add     r1
        ibt     r0, #0
        stb     (r2)                            ; +357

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
; Dedicated <= 240-byte 512B-cached leaf loop emitting Y = 0 .. road_top - 1.
; Uses sky_dist = horizon_snes - Y so clouds/ocean stay anchored to the true
; world horizon and tuck naturally behind rising hill crests (road_top < horz).
; In/Out:   r7 = Y, r8 = m3_ptr, r9 = m1_ptr
; ------------------------------------------------------------------------------
function _cb_road_emit_sky_hdma
        lms     r12, (CB_ZP_ROAD_TOP)           ; road_top >= 24 (<= horizon_snes)

        cache
        move    r13, r15
        ; Skip 1-byte second-block header ($D8) when crossing Y == 88
        iwt     r1, #CB_ROAD_HALF_LINES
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
.align 16
cb_road_ground_cache_start:
.export cb_road_ground_cache_start

function _cb_road_emit_ground_hdma
        iwt     r0, #CB_SCREEN_H
        sub     r7
        move    r12, r0                         ; r12 = 192 - horizon_snes_y

        cache
        move    r13, r15
        ; Skip 1-byte second-block header ($D8) when crossing Y == 88
        iwt     r1, #CB_ROAD_HALF_LINES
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

        ; 3. Exact 0.80x Rev B full-ROM half_w = 2 + (row_idx * 198) // 255 (2..200 px)
        ;    Matches opr-10185.11 rows 0..255 scaled 0.80x (verified 0 diffs across 0..255)
        from    r5
        add     r5                              ; r0 = row_idx * 2 (0..510)
        iwt     r6, #$6364
        to      r3
        lmult                                   ; r3 = (row_idx * 198) // 255 (0..198)
        with    r3
        add     #2                              ; r3 = half_w (2..200)
        sms     (CB_ZP_D2_LO), r3

        ; 3b. Map row_idx (0..255) to BG2 Road 0 row y_bg2 = (row_idx * 7) >> 3 (0..223)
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
        ibt     r4, #<(CB_ROAD_BG3_LIGHT_Y - CB_ACTIVE_START_V)
        bra     @rd_ch3_wr
        nop
@rd_dark_cols:
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::gnd_col_dark)
        iwt     r2, #(CB_ROAD_BG2_DARK_Y - CB_ACTIVE_START_V)
        ibt     r4, #<(CB_ROAD_BG3_DARK_Y - CB_ACTIVE_START_V)
@rd_ch3_wr:
        _cb_hdma_wr16 r1, r3

        ; --- CH1 (BG2 Road 0): HOFS = (128 + r0_h) & $03FF, VOFS = (vbase + y_bg2 - Y) & $03FF ---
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
        ldw     (r3)                            ; r4 = road0_h[y_bg2 * 2] (1:1 SNES px!)

        iwt     r0, #128
        sub     r4
        sms     (CB_ZP_TX), r0                  ; cache r0_cx = 128 - r0_h for CH4!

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
        iwt     r0, #512                        ; HUD scanline: mark r1_cx offscreen for CH4
        sms     (CB_ZP_TY), r0
        bra     @rd_ch4
        nop

@rd_chk_r1:
        lms     r0, (CB_ZP_R1_ON)
        moves   r0, r0
        beq     @rd_r1_blank
        nop

        ; Road 1 enabled: compute r1_h and r1_cx = 128 - r1_h ONCE (cached in CB_ZP_TY!)
        from    r6
        add     r6
        add     r0                              ; y_bg2 * 4 bytes (word index y_bg2 * 2 <= 446)
        iwt     r2, #CB_SCR_ROAD1_H
        to      r4
        add     r2
        to      r4
        ldw     (r4)                            ; r4 = road1_h[y_bg2 * 2] (1:1 SNES px!)

        iwt     r0, #128
        sub     r4                              ; r0 = r1_cx
        sms     (CB_ZP_TY), r0

        ; 512-px tilemap wrap guard for Road 1 (BG3): if offscreen (r1_cx + half_w < 0 or
        ; r1_cx - half_w >= 256), blank BG3 on this scanline so wrap copy never leaks!
        lms     r2, (CB_ZP_D2_LO)               ; r2 = half_w
        add     r2                              ; r0 = r1_cx + half_w
        bmi     @rd_r1_blank
        nop
        lms     r0, (CB_ZP_TY)                  ; reload r1_cx
        sub     r2                              ; r0 = r1_cx - half_w
        bmi     @r1_vis_ok
        nop
        hib
        bne     @rd_r1_blank
        nop
@r1_vis_ok:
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

        ; --- CH4 (Window 1 WH0/WH1: Full-blank BG2 if r0_on==0 or Road 0 offscreen;
        ;          Per-scanline Overlap Seam + 512px Left/Right Wrap Guard!) ---
@rd_ch4:
        lms     r0, (CB_ZP_WIN1_MODE)
        moves   r0, r0
        bmi     @ch4_mask_all                   ; r0_on == 0 -> mask BG2 Road 0 completely ($FF00)
        nop

        ; 512-px tilemap wrap guard for Road 0 (BG2): if r0_cx + half_w < 0 or
        ; r0_cx - half_w >= 256, blank BG2 completely ($FF00) so wrap copy never leaks!
        lms     r2, (CB_ZP_TX)                  ; r2 = r0_cx
        lms     r3, (CB_ZP_D2_LO)               ; r3 = half_w (2..200)
        from    r2
        to      r4
        add     r3                              ; r4 = r0_right = r0_cx + half_w
        bmi     @ch4_mask_all
        nop
        from    r2
        to      r6
        sub     r3                              ; r6 = r0_left = r0_cx - half_w
        moves   r0, r6
        bmi     @r0_vis_ok
        nop
        hib
        bne     @ch4_mask_all
        nop
@r0_vis_ok:
        ; Check right-side 512px BG2 wrap (r0_left + 256 < 0 -> wrap_l = r0_left + 512 < 256)
        iwt     r1, #256
        from    r6
        add     r1                              ; r0 = r0_left + 256
        bmi     @r0_has_rwrap
        nop
        move    r6, r1                          ; r6 = right_clip = 256 (no right wrap)
        bra     @ch4_chk_ovl
        nop
@r0_has_rwrap:
        to      r6
        add     r1                              ; r6 = r0_left + 512 (< 256)

@ch4_chk_ovl:
        lms     r0, (CB_ZP_WIN1_MODE)
        moves   r0, r0
        beq     @ch4_fin_clip                   ; r0_on == 1, r1_on == 0 -> skip overlap check
        nop

        ; Per-scanline overlap check: r0_right (r4) > r1_left (r1_cx - half_w)
        lms     r1, (CB_ZP_TY)                  ; r1 = cached r1_cx
        from    r1
        sub     r3                              ; r0 = r1_left
        cmp     r4
        bge     @ch4_fin_clip                   ; Separated on this scanline -> keep wrap_l only!
        nop

        ; Seam mid_x = (r0_cx + r1_cx) >> 1 (signed); right_clip = min(right_clip, mid_x)
        from    r2
        add     r1
        asr                                     ; r0 = mid_x
        cmp     r6
        bge     @ch4_fin_clip
        nop
        move    r6, r0

@ch4_fin_clip:
        ; r6 < 0 -> mask all ($FF00); 0 <= r6 <= 255 -> WH0=r6, WH1=255; r6 >= 256 -> check left wrap!
        moves   r0, r6
        bmi     @ch4_mask_all
        nop
        hib
        beq     @wh0_pos
        nop
        ; Check left-side 512px BG2 wrap (r0_right >= 512 -> mask [0..min(255, r0_right-512)])
        from    r4
        hib
        sub     #2
        bmi     @ch4_off
        nop
        iwt     r15, #_cb_road_ch4_lwrap_cold
        nop

@wh0_pos:
        iwt     r4, #$FF00
        from    r6
        to      r3
        or      r4
        bra     _cb_road_ch4_wr
        nop

@ch4_mask_all:
        iwt     r3, #$FF00                      ; WH0 = 0, WH1 = 255 (blank BG2 Road 0)
        bra     _cb_road_ch4_wr
        nop

@ch4_off:
        iwt     r3, #$00FF                      ; WH0 = 255, WH1 = 0 (Window 1 disabled)
_cb_road_ch4_wr:
        _cb_hdma_wr16 r9, r3                    ; advances r9 by 2

        with    r8
        add     #4
        inc     r7
        loop
        nop

        return

cb_road_ground_cache_end:
.export cb_road_ground_cache_end

_cb_road_ch4_lwrap_cold:
        ; Rare BG2 left-wrap (r0_right >= 512): WH0 = 0, WH1 = min(255, r0_right - 512)
        iwt     r0, #512
        from    r4
        sub     r0                              ; r0 = wrap_r >= 0
        iwt     r1, #255
        cmp     r1
        blt     @lw_ok
        nop
        move    r0, r1
@lw_ok:
        to      r3
        swap                                    ; r3 = (WH1 << 8) | 0 (WH0 = 0!)
        iwt     r15, #_cb_road_ch4_wr
        nop
endfunction

.endif ; __CB_ROAD_HDMA_DEFINED__
