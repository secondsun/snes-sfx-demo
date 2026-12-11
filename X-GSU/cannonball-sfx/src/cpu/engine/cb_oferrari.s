; ==============================================================================
; cb_oferrari.s — Authentic 1:1 OutRun Ferrari Testarossa Physics & Auto-Cruise
;
; Ported directly from ref/cannonball/src/main/engine/oferrari.cpp:
;   - Exact 32-entry torque_lookup ($2600..$066C) & 256-entry rev_inc_lookup
;     acceleration / deceleration curves stepped at authentic 30 Hz cadence
;   - Manual 2-speed (LOW/HIGH) default via A/L/R/X; START toggles MAN <-> AUTO
;   - Throttle (B), Brake (Y) with live in-place OBJ Pal 0 brake-lamp toggle
;     via cb_pal_set_ferrari_brake, plus launch / braking / off-road tire smoke
;   - Road-width delta tracking (450 -> 300 -> 212), split-median off-road
;     island check when road_width > $0118, authentic off-road drag (~80-85 km/h
;     in HIGH gear), soft outer bounds (NO invisible-wall crash!), and exact
;     zero-distance-points off-road compensation via cb_ferrari_offroad_sub
;   - 20-step Rev Gauge readout (cb_ferrari_rpm_pips = 0..20)
; ==============================================================================

.include "cb_gameplay_defs.i"

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_ferrari_manual:      .res 1          ; 0 = Headless/Attract Auto-Cruise, 1 = Manual Player
cb_ferrari_auto_gear:   .res 1          ; 0 = MANUAL (arcade default), 1 = AUTO transmission
cb_ferrari_gear:        .res 1          ; 0 = LOW gear, 1 = HIGH gear
cb_ferrari_offroad:     .res 1          ; 0 = on road, 1 = 1 wheel off, 2 = both wheels offroad
cb_ferrari_rpm_pips:    .res 1          ; BG3 Row 2 20-step tachometer filled segments (0..20)
cb_ferrari_prev_brake:  .res 1          ; Previous brake-lamp state (0/1) for cb_pal_set_ferrari_brake

cb_ferrari_speed_fp:    .res 2          ; Unsigned speed in Q12.4 (speed_kmh = speed_fp >> 4)
cb_ferrari_speed:       .res 2          ; Integer speed in km/h (0..293)
cb_car_x:               .res 2          ; Signed world car X offset
cb_ferrari_steer:       .res 2          ; Signed steering angle (-64..+64)

cb_ferrari_x:           .res 2          ; Screen center X (typically 120..136)
cb_ferrari_y:           .res 2          ; Screen center Y (CB_FERRARI_BASE_Y = 152)
cb_ferrari_pose:        .res 2          ; Ferrari OAM pose & 1-bit mask ID (0..11)
cb_ferrari_flags:       .res 2          ; Bit0=HFLIP, Bit1=Brake lights, Bit2=Visible
cb_ferrari_skid_timer:  .res 2          ; Remaining bump/skid frames (0 = normal)
cb_ferrari_skid_dir:    .res 2          ; Signed rebound direction (-1 left, +1 right)
cb_ferrari_smoke_on:    .res 2          ; Non-zero -> show rear-wheel tire smoke puffs

; Authentic oferrari.cpp revs / torque state
cb_ferrari_revs_q7:     .res 2          ; Unsigned Q9.7 revs (0 .. $9E00 == 0..316)
cb_ferrari_rev_adj:     .res 2          ; Signed Q9.7 previous rev adjustment
cb_ferrari_tq_idx:      .res 1          ; Torque lookup index (0..$1F: $10=LOW, $1F=HIGH)
cb_ferrari_gear_bak:    .res 1          ; Previous 30 Hz gear value (detects shift edge)
cb_ferrari_gear_cnt:    .res 1          ; 4-tick shift delay counter
cb_ferrari_launch_rdy:  .res 1          ; 1 during countdown -> apply launch torque boost on GO!
cb_ferrari_prev_sp_fp:  .res 2          ; Detects external speed override (warp / crash / reset)
cb_ferrari_rw_old:      .res 2          ; Previous cb_eng_road_width for delta tracking
cb_ferrari_offroad_sub: .res 2          ; Distance score to cancel in cb_otraffic_tick when off-road
cb_ferrari_prev_joy:    .res 2          ; Split-safe rising-edge joypad latch
cb_ferrari_joy_edge:    .res 2          ; Rising edges this frame

cb_ferrari_throttle:    .res 1          ; Active throttle flag (0 or 1)
cb_ferrari_braking:     .res 1          ; Active brake flag (0 or 1)
cb_ferrari_steer_in:    .res 2          ; Desired steer direction (-1, 0, +1)
cb_ferrari_tmp:         .res 2
cb_ferrari_tmp2:        .res 2
cb_ferrari_bound:       .res 2

; ==============================================================================
; RODATA (Bank $80 FastROM): Authentic OutRun Rev B Torque & Rev Tables
; ==============================================================================
.segment "RODATA"

; (torque_lookup[i]^2) >> 12 for i = 0..31 (oferrari.cpp:1377)
_cb_tq_sq_shr12:
        .word $5A40, $520E, $4A41, $42D7, $3BD2, $352F, $2EF1, $2917
        .word $23A0, $1E8D, $19DD, $1592, $11AA, $0E26, $0B06, $0849
        .word $05EA, $05A7, $0565, $0525, $04E6, $04A9, $046D, $0433
        .word $03FB, $03C2, $038C, $0357, $0324, $02F2, $02C2, $0293

; Coast deceleration in Q9.7: (0x440 * torque_lookup[i]) >> 13 (oferrari.cpp:1394)
_cb_tq_dec_q7:
        .word $050C, $04CF, $0493, $0457, $041B, $03DF, $03A3, $0367
        .word $032B, $02EF, $02B3, $0277, $023B, $01FF, $01C3, $0187
        .word $014A, $0143, $013B, $0134, $012D, $0125, $011E, $0116
        .word $010F, $0107, $0100, $00F8, $00F1, $00E9, $00E1, $00DA

; speed_kmh = ((revs_q7 >> 7) * _cb_tq_speed_scale[ti] + 128) >> 8 (oferrari.cpp:1512-1521)
_cb_tq_speed_scale:
        .word $0032, $0035, $0037, $003A, $003E, $0042, $0046, $004B
        .word $0050, $0057, $005E, $0067, $0072, $007F, $0090, $00A6
        .word $00C5, $00C9, $00CE, $00D3, $00D8, $00DD, $00E3, $00E9
        .word $00F0, $00F7, $00FE, $0106, $010E, $0116, $0120, $012A

; Inverse scale for resyncing revs_q7 from external speed overrides (warp/crash):
; revs_q7 = (speed_kmh * _cb_tq_inv_scale[ti]) >> 1
_cb_tq_inv_scale:
        .word $0516, $04DA, $049D, $0461, $0424, $03E8, $03AB, $036F
        .word $0332, $02F6, $02B9, $027D, $0240, $0204, $01C7, $018B
        .word $014D, $0146, $013E, $0137, $012F, $0128, $0120, $0119
        .word $0111, $010A, $0102, $00FB, $00F3, $00EB, $00E4, $00DC

; Torque ratio round(256 * torque[i+1] / torque[i]) for ti -> ti+1 upshift
_cb_tq_ratio_inc:
        .byte $F4, $F4, $F3, $F2, $F1, $F1, $F0, $EE, $ED, $EC, $EA, $E8, $E5, $E2, $DE, $D8
        .byte $FA, $FA, $FA, $FA, $FA, $FA, $F9, $F9, $F9, $F9, $F8, $F8, $F8, $F8, $F7, $FF

; Torque ratio round(256 * torque[max($10, i-4)] / torque[i]) for ti -> ti-4 downshift
_cb_tq_ratio_dec:
        .word $0042, $0045, $0048, $004C, $0051, $0055, $005B, $0061
        .word $0068, $0071, $007A, $0086, $0094, $00A6, $00BC, $00D8
        .word $0100, $0106, $010C, $0113, $0119, $011A, $011B, $011B
        .word $011C, $011D, $011E, $011F, $0120, $0121, $0122, $0124

; Authentic 256-entry OFerrari::rev_inc_lookup[] (ref/cannonball oferrari.cpp:1751)
_cb_rev_inc_lookup:
        .byte $14, $14, $14, $14, $15, $15, $15, $15, $16, $16, $16, $16, $17, $17, $17, $17
        .byte $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18, $18
        .byte $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19
        .byte $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19, $19
        .byte $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A
        .byte $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A, $1A
        .byte $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B, $1B
        .byte $1C, $1C, $1C, $1C, $1C, $1C, $1C, $1C, $1D, $1D, $1D, $1D, $1D, $1D, $1D, $1D
        .byte $1E, $1E, $1E, $1E, $1E, $1E, $1E, $1E, $1F, $1F, $1F, $1F, $20, $20, $20, $20
        .byte $21, $21, $22, $22, $23, $23, $24, $24, $25, $25, $26, $26, $27, $27, $28, $28
        .byte $29, $29, $2A, $2A, $2B, $2B, $2B, $2C, $2C, $2C, $2D, $2D, $2D, $2E, $2E, $2E
        .byte $2F, $2F, $2F, $2F, $30, $30, $30, $30, $30, $30, $30, $30, $2F, $2F, $2F, $2F
        .byte $2E, $2E, $2E, $2D, $2D, $2D, $2C, $2C, $2B, $2B, $2A, $2A, $29, $29, $28, $28
        .byte $27, $26, $25, $24, $23, $22, $21, $20, $1F, $1E, $1D, $1C, $1B, $1A, $19, $18
        .byte $17, $15, $13, $11, $0F, $0D, $0B, $0A, $09, $09, $08, $08, $07, $07, $06, $06
        .byte $05, $05, $05, $04, $04, $04, $03, $03, $03, $02, $02, $02, $01, $01, $01, $01

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; _cb_mul_u16_u8_shr8 (internal, ROM2 — A16, I16, DB=$80)
; Computes rounded unsigned ((A * (Y & $FF)) + 128) >> 8 via SNES WRMPY.
; In:  A (16-bit) = x, Y (16-bit) = m (0..255 in lo byte)
; Out: A (16-bit) = ((x * m) + 128) >> 8 (preserves Y)
; ------------------------------------------------------------------------------
_cb_mul_u16_u8_shr8:
        RW_assume a16i16
        sta     a:cb_ferrari_tmp                ; lo = x_lo, hi = x_hi
        RW a8
        tya
        sta     WRMPYA                          ; m
        lda     a:cb_ferrari_tmp                ; x_lo
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        clc
        adc     #$0080                          ; +128 rounding
        xba
        and     #$00FF                          ; ((x_lo * m) + 128) >> 8 (0..255)
        sta     a:cb_ferrari_tmp2

        RW a8
        lda     a:cb_ferrari_tmp+1              ; x_hi
        beq     @m_done_a8
        tya
        sta     WRMPYA
        lda     a:cb_ferrari_tmp+1
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        clc
        adc     a:cb_ferrari_tmp2
        rts
@m_done_a8:
        RW_assume a8
        RW a16
        lda     a:cb_ferrari_tmp2
        rts

; ------------------------------------------------------------------------------
; _cb_mul_u16_u9_shr8 (internal, ROM2 — A16, I16, DB=$80)
; Computes rounded unsigned ((A * Y) + 128) >> 8 where Y in [0..511] (hi bit 0/1).
; In:  A (16-bit) = x, Y (16-bit) = m (0..511)
; Out: A (16-bit) = result (clobbers cb_ferrari_tmp/tmp2, preserves Y)
; ------------------------------------------------------------------------------
_cb_mul_u16_u9_shr8:
        RW_assume a16i16
        pha                                     ; Save x on stack (1,s)
        jsr     _cb_mul_u16_u8_shr8             ; A = ((x * (Y & $FF)) + 128) >> 8
        sta     a:cb_ferrari_tmp2
        tya
        bit     #$0100
        beq     @u9_done
        lda     1,s                             ; + x * 1 (since m >= 256)
        clc
        adc     a:cb_ferrari_tmp2
        sta     a:cb_ferrari_tmp2
@u9_done:
        pla
        lda     a:cb_ferrari_tmp2
        rts

; ------------------------------------------------------------------------------
; _cb_ferrari_resync_revs (internal, ROM2 — A16, I16, DB=$80)
; Recomputes cb_ferrari_revs_q7 & torque_index when external code (boot warp,
; crash decay, attract cap) modified cb_ferrari_speed_fp directly.
; ------------------------------------------------------------------------------
_cb_ferrari_resync_revs:
        RW_assume a16i16
        lda     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        cmp     #(CB_FERRARI_MAX_HI_KMH + 1)
        bcc     @rs_sp_ok
        lda     #CB_FERRARI_MAX_HI_KMH
@rs_sp_ok:
        sta     a:cb_ferrari_speed

        ; Sync torque_index & gear_bak to active gear
        RW a8
        lda     a:cb_ferrari_gear
        sta     a:cb_ferrari_gear_bak
        stz     a:cb_ferrari_gear_cnt
        bne     @rs_hi
        lda     #$10
        bra     @rs_st_ti
@rs_hi:
        lda     #$1F
@rs_st_ti:
        sta     a:cb_ferrari_tq_idx
        RW a16
        stz     a:cb_ferrari_rev_adj

        ; revs_q7 = (speed * _cb_tq_inv_scale[ti]) >> 1
        lda     a:cb_ferrari_speed
        bne     @rs_calc
        stz     a:cb_ferrari_revs_q7
        rts
@rs_calc:
        ; Look up inv_scale[ti]: $014D (LOW) or $00DC (HIGH)
        lda     a:cb_ferrari_tq_idx
        and     #$001F
        asl     a
        tax
        lda     a:_cb_tq_inv_scale,x
        tay                                     ; Y = inv_scale (0..511 for ti >= $10)
        lda     a:cb_ferrari_speed
        ; Compute (speed * inv_scale) >> 1 = ((speed << 7) * inv_scale) >> 8
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a                               ; speed << 7 (<= 37,504 < 65,536!)
        jsr     _cb_mul_u16_u9_shr8
        cmp     #$9E00
        bcc     @rs_revs_ok
        lda     #$9E00
@rs_revs_ok:
        sta     a:cb_ferrari_revs_q7
        rts

; Reset libSFX static width tracker after internal a16i16 helpers above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_oferrari_init
; Initializes Ferrari for Stage 1 start (rolling auto-cruise at 128 km/h;
; centers car on the right-hand 3-lane highway matching road_width = $01C2).
; ------------------------------------------------------------------------------
cb_oferrari_init:
        RW_push set:a8i16
        stz     a:cb_ferrari_manual             ; Start in headless/attract auto-cruise
        stz     a:cb_ferrari_auto_gear          ; Arcade default: MANUAL 2-speed (START toggles AUTO)
        stz     a:cb_ferrari_gear               ; Start in LOW gear
        stz     a:cb_ferrari_gear_bak
        stz     a:cb_ferrari_gear_cnt
        stz     a:cb_ferrari_launch_rdy
        stz     a:cb_ferrari_offroad
        stz     a:cb_ferrari_prev_brake
        lda     #$10                            ; LOW gear torque index
        sta     a:cb_ferrari_tq_idx
        lda     #8
        sta     a:cb_ferrari_rpm_pips

        RW a16
        lda     #(128 << 4)                     ; Rolling attract launch (128 km/h)
        sta     a:cb_ferrari_speed_fp
        sta     a:cb_ferrari_prev_sp_fp
        lda     #128
        sta     a:cb_ferrari_speed
        ; Authentic Stage 1 start: centered on left-hand Road 0 (-road_width = -450)
        ; (matches CannonBall car_x_pos = +450 in left-positive coords -> Road 0 centered, Road 1 on right!)
        lda     #$0000
        sec
        sbc     a:cb_eng_road_width
        sta     a:cb_car_x
        lda     a:cb_eng_road_width
        sta     a:cb_ferrari_rw_old
        stz     a:cb_ferrari_steer
        stz     a:cb_ferrari_offroad_sub
        stz     a:cb_ferrari_prev_joy
        stz     a:cb_ferrari_joy_edge
        stz     a:cb_ferrari_rev_adj
        jsr     _cb_ferrari_resync_revs

        lda     #128
        sta     a:cb_ferrari_x
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_ferrari_y
        lda     #$0001                          ; Straight level pose (turn=0, incline=1)
        sta     a:cb_ferrari_pose
        lda     #$0004                          ; Visible, no HFLIP, no brake
        sta     a:cb_ferrari_flags
        stz     a:cb_ferrari_skid_timer
        stz     a:cb_ferrari_skid_dir
        stz     a:cb_ferrari_smoke_on

        RW a8
        lda     #$00
        jsl     cb_pal_set_ferrari_brake        ; Ensure brake lamps start OFF
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oferrari_bump
; Applies authentic OutRun traffic/roadside collision rebound & speed drop.
; In:       A (16-bit) = signed rebound direction (<0 push left, >=0 push right)
; Clobbers: A
; ------------------------------------------------------------------------------
cb_oferrari_bump:
        php
        RW_forced a16i16
        ; Ignore if already skidding
        ldx     a:cb_ferrari_skid_timer
        bne     @bump_exit

        ; Guard against cross-carriageway false scenery hits when on divided highway
        ; (cb_olevelobjs checks |xw + car_x| < 56 without subtracting active road center):
        ; if source is scenery (cb_crash_is_traffic == 0) AND road_width > $0118
        ; AND player is cleanly on the asphalt (|car_x - active_road_center| < 180), ignore!
        pha                                     ; Save rebound direction
        lda     a:cb_crash_is_traffic
        and     #$00FF
        bne     @bump_accept                    ; Traffic hits always collide on asphalt!
        lda     a:cb_eng_road_width
        cmp     #$0119
        bcc     @bump_accept                    ; Single road -> always valid
        ; Compute |car_x - (±road_width)|
        lda     a:cb_car_x
        bpl     @bump_chk_r
        clc
        adc     a:cb_eng_road_width             ; car_x - (-road_width)
        bra     @bump_chk_abs
@bump_chk_r:
        sec
        sbc     a:cb_eng_road_width             ; car_x - (+road_width)
@bump_chk_abs:
        bpl     @bump_cmp_asph
        eor     #$FFFF
        inc     a
@bump_cmp_asph:
        cmp     #180
        bcs     @bump_accept                    ; Near curb / median / off-road -> real scenery hit!
        pla
        bra     @bump_exit
@bump_accept:
        pla

        cmp     #$0000
        bpl     @dir_pos
        lda     #$FFFF                          ; -1 (push left)
        bra     @set_dir
@dir_pos:
        lda     #$0001                          ; +1 (push right)
@set_dir:
        sta     a:cb_ferrari_skid_dir
        lda     #16                             ; 16-frame skid/rebound recovery
        sta     a:cb_ferrari_skid_timer

        ; Drop speed by ~37.5% (speed_fp = speed_fp - (speed_fp >> 2) - (speed_fp >> 3))
        lda     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a                               ; /4
        sta     a:cb_ferrari_tmp
        lsr     a                               ; /8
        clc
        adc     a:cb_ferrari_tmp                ; 3/8
        sta     a:cb_ferrari_tmp
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     a:cb_ferrari_tmp
        bpl     @sp_ok
        lda     #$0000
@sp_ok:
        sta     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_ferrari_speed
@bump_exit:
        plp
        RW_assume a8i16
        rtl

; ------------------------------------------------------------------------------
; cb_oferrari_tick
; Steps Ferrari controls (auto-cruise or manual), authentic 30 Hz oferrari.cpp
; revs/torque/gears/offroad physics, steering + curve pull, road-width delta
; tracking, split-median off-road check, brake lamp CGRAM toggle, pose & 20-step
; RPM gauge.
; Preconditions: DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_oferrari_tick:
        RW_push set:a8i16

        ; 0) Split-safe joypad rising edge & detect external speed/warp override
        RW a16
        lda     a:cb_ferrari_prev_joy
        eor     #$FFFF
        and     z:SFX_joy1cont
        sta     a:cb_ferrari_joy_edge
        lda     z:SFX_joy1cont
        sta     a:cb_ferrari_prev_joy

        ; On frame 0 of a boot warp (cb_eng_tick == 0 && road_seg > 0), sync rw_old
        lda     a:cb_eng_tick
        bne     @chk_ext_sp
        lda     a:cb_eng_road_width
        sta     a:cb_ferrari_rw_old

@chk_ext_sp:
        ; If external caller (boot warp / crash / attract) changed speed_fp, resync revs_q7!
        lda     a:cb_ferrari_speed_fp
        cmp     a:cb_ferrari_prev_sp_fp
        beq     @chk_mode_in
        jsr     _cb_ferrari_resync_revs

@chk_mode_in:
        stz     a:cb_ferrari_steer_in
        stz     a:cb_ferrari_smoke_on
        RW a8
        stz     a:cb_ferrari_throttle
        stz     a:cb_ferrari_braking

        lda     a:cb_ferrari_manual
        bne     @read_manual_input

        ; ----------------------------------------------------------------------
        ; Headless / Attract Auto-Cruise AI (~205 km/h + smooth lane centering)
        ; ----------------------------------------------------------------------
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #CB_FERRARI_CRUISE_KMH
        bcs     @ai_steer
        RW a8
        lda     #$01
        sta     a:cb_ferrari_throttle
        RW a16

@ai_steer:
        ; Target lane center: +road_width when divided (> $0118), else 0
        lda     a:cb_eng_road_width
        cmp     #$0119
        bcc     @ai_tgt_zero
        lda     a:cb_car_x
        bpl     @ai_tgt_r
        lda     a:cb_eng_road_width
        eor     #$FFFF
        inc     a
        bra     @ai_calc_err
@ai_tgt_r:
        lda     a:cb_eng_road_width
        bra     @ai_calc_err
@ai_tgt_zero:
        lda     #$0000
@ai_calc_err:
        sta     a:cb_ferrari_tmp
        lda     a:cb_car_x
        sec
        sbc     a:cb_ferrari_tmp
        clc
        adc     a:cb_eng_cur_curve              ; Feed-forward curve anticipation
        cmp     #12
        bmi     @ai_chk_neg
        lda     #$FFFF                          ; Steer left toward lane center
        sta     a:cb_ferrari_steer_in
        brl     @after_inputs
@ai_chk_neg:
        cmp     #.loword(-12)
        bmi     @ai_steer_r
        brl     @after_inputs
@ai_steer_r:
        lda     #$0001
        sta     a:cb_ferrari_steer_in
        brl     @after_inputs

        ; ----------------------------------------------------------------------
        ; 100% Manual Player Controls (B=Accel, Y=Brake, A/L/R/X=Gear, START=AUTO)
        ; ----------------------------------------------------------------------
@read_manual_input:
        RW_assume a8
        RW a16
        ; START during Race toggles MANUAL <-> AUTO gear mode (ignored during Countdown!)
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        bne     @chk_shift
        lda     a:cb_ferrari_joy_edge
        bit     #JOY_START
        beq     @chk_shift
        RW a8
        lda     a:cb_ferrari_auto_gear
        eor     #$01
        sta     a:cb_ferrari_auto_gear
        RW a16

@chk_shift:
        ; Manual gear shift via A (mesen_diff GEAR) or L / R / X when in MANUAL mode
        RW a8
        lda     a:cb_ferrari_auto_gear
        bne     @chk_pedals
        RW a16
        lda     a:cb_ferrari_joy_edge
        bit     #(JOY_A | JOY_L | JOY_R | JOY_X)
        beq     @chk_pedals_a16
        RW a8
        lda     a:cb_ferrari_gear
        eor     #$01
        sta     a:cb_ferrari_gear

@chk_pedals:
        RW a16
@chk_pedals_a16:
        ; Throttle: B (disabled if timer expired in manual mode)
        lda     a:cb_eng_timer_sec
        beq     @chk_brake
        lda     z:SFX_joy1cont
        bit     #JOY_B
        beq     @chk_brake
        RW a8
        lda     #$01
        sta     a:cb_ferrari_throttle
        RW a16

@chk_brake:
        ; Brake: Y (lights up Ferrari brake lamps in OBJ Pal 0!)
        lda     z:SFX_joy1cont
        bit     #JOY_Y
        beq     @chk_dpad
        RW a8
        lda     #$01
        sta     a:cb_ferrari_braking
        RW a16

@chk_dpad:
        ; Ignore steering during Countdown (start line)
        lda     a:cb_game_state
        cmp     #CB_GS_COUNTDOWN
        beq     @after_inputs
        lda     z:SFX_joy1cont
        bit     #JOY_LEFT
        beq     @chk_right
        lda     #$FFFF
        sta     a:cb_ferrari_steer_in
        bra     @after_inputs
@chk_right:
        bit     #JOY_RIGHT
        beq     @after_inputs
        lda     #$0001
        sta     a:cb_ferrari_steer_in

@after_inputs:
        RW_assume a16
        ; ----------------------------------------------------------------------
        ; 1b) Toggle Ferrari Brake-Lamp RGB Words In-Place Inside OBJ Pal 0!
        ; ----------------------------------------------------------------------
        RW a8
        lda     a:cb_ferrari_braking
        cmp     a:cb_ferrari_prev_brake
        beq     @chk_auto_shift
        sta     a:cb_ferrari_prev_brake
        jsl     cb_pal_set_ferrari_brake

        ; ----------------------------------------------------------------------
        ; 2) Automatic Transmission Shift Logic (if auto_gear == 1 or auto-cruise)
        ; ----------------------------------------------------------------------
@chk_auto_shift:
        lda     a:cb_ferrari_manual
        beq     @do_auto_shift
        lda     a:cb_ferrari_auto_gear
        beq     @gear_done
@do_auto_shift:
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #$00A1                          ; > 0xA0 (160 km/h) matches oferrari.cpp:1003!
        bcc     @auto_lo
        RW a8
        lda     #$01
        sta     a:cb_ferrari_gear
        bra     @gear_done
@auto_lo:
        RW_assume a16
        RW a8
        stz     a:cb_ferrari_gear
@gear_done:

        ; ----------------------------------------------------------------------
        ; 3) Authentic 30 Hz OFerrari::move() Revs / Torque / Off-Road Physics
        ;    Runs on even 60 Hz ticks (cb_eng_tick & 1 == 0) matching CannonBall!
        ; ----------------------------------------------------------------------
        lda     a:cb_eng_tick
        and     #$01
        beq     @do_30hz_phys
        brl     @after_30hz_phys

@do_30hz_phys:
        ; Check Countdown Engine Revving vs Active In-Game Engine
        lda     a:cb_game_state
        cmp     #CB_GS_COUNTDOWN
        bne     @chk_launch_edge

        ; Countdown standstill: rev engine with tq_idx = 0, speed stays 0!
        lda     #$01
        sta     a:cb_ferrari_launch_rdy
        stz     a:cb_ferrari_tq_idx
        lda     a:cb_ferrari_throttle
        beq     @cd_rev_dec
        RW a16
        lda     a:cb_ferrari_revs_q7
        cmp     #$7F80                          ; 255 << 7
        bcs     @cd_rev_cap
        clc
        adc     #$0600                          ; Crisp start-line revving
        cmp     #$7F80
        bcc     @cd_rev_st
@cd_rev_cap:
        lda     #$7F80
@cd_rev_st:
        sta     a:cb_ferrari_revs_q7
        stz     a:cb_ferrari_speed
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_prev_sp_fp
        RW a8
        brl     @after_30hz_phys
@cd_rev_dec:
        RW_assume a8
        RW a16
        lda     a:cb_ferrari_revs_q7
        sec
        sbc     #$0400
        bpl     @cd_rev_st
        lda     #$0000
        bra     @cd_rev_st

@chk_launch_edge:
        RW_assume a8
        ; Transitioning out of Countdown -> exact tick_engine_disabled() launch boost!
        lda     a:cb_ferrari_launch_rdy
        beq     @normal_30hz_phys
        stz     a:cb_ferrari_launch_rdy
        RW a16
        lda     a:cb_ferrari_revs_q7
        asl     a                               ; revs_q7 >> 7 = (revs_q7 << 1) >> 8
        xba
        and     #$00FF
        tax
        RW a8
        lda     #$30
        sec
        sbc     a:_cb_rev_inc_lookup,x
        lsr     a
        lsr     a                               ; torque_index = (0x30 - rev_inc[revs_hi]) >> 2
        sta     a:cb_ferrari_tq_idx
        lda     a:cb_ferrari_gear
        sta     a:cb_ferrari_gear_bak
        stz     a:cb_ferrari_gear_cnt
        RW a16
        stz     a:cb_ferrari_revs_q7            ; Clear revs on launch (oferrari.cpp:1198!)
        stz     a:cb_ferrari_rev_adj
        RW a8

@normal_30hz_phys:
        ; Save old torque_index in X (lo byte) before do_gear_torque
        lda     a:cb_ferrari_tq_idx
        pha                                     ; 1,s = old_ti

        ; 3a) do_gear_torque (only when gear_cnt == 0)
        lda     a:cb_ferrari_gear_cnt
        bne     @scale_revs_chk

        lda     a:cb_ferrari_gear
        bne     @do_gear_hi
        ; LOW gear
        lda     a:cb_ferrari_gear_bak
        beq     @lo_steady
        lda     #$04                            ; Recent shift HI -> LO: 4-tick shift delay
        sta     a:cb_ferrari_gear_cnt
        bra     @save_gbak
@lo_steady:
@lo_ti_adj:
        lda     a:cb_ferrari_tq_idx
        cmp     #$10
        beq     @save_gbak
        bcc     @lo_ti_inc
        sec
        sbc     #$04
        cmp     #$10
        bcs     @lo_ti_st
        lda     #$10
@lo_ti_st:
        sta     a:cb_ferrari_tq_idx
        bra     @save_gbak
@lo_ti_inc:
        inc     a
        sta     a:cb_ferrari_tq_idx
        bra     @save_gbak

@do_gear_hi:
        lda     a:cb_ferrari_gear_bak
        bne     @hi_steady
        lda     #$04                            ; Recent shift LO -> HI: 4-tick shift delay
        sta     a:cb_ferrari_gear_cnt
        bra     @save_gbak
@hi_steady:
        lda     a:cb_ferrari_tq_idx
        cmp     #$1F
        bcs     @save_gbak
        inc     a
        sta     a:cb_ferrari_tq_idx

@save_gbak:
        lda     a:cb_ferrari_gear
        sta     a:cb_ferrari_gear_bak

        ; 3b) Rescale revs_q7 if torque_index changed: revs = revs * torque[new] / torque[old]
@scale_revs_chk:
        pla                                     ; A = old_ti (8-bit)
        cmp     a:cb_ferrari_tq_idx
        beq     @calc_accel_target
        bcc     @scale_ti_up

        ; Downshift (old_ti > new_ti): multiply revs_q7 by _cb_tq_ratio_dec[old_ti] (u9) >> 8
        RW a16
        and     #$001F
        asl     a
        tax
        lda     a:_cb_tq_ratio_dec,x
        tay
        lda     a:cb_ferrari_revs_q7
        jsr     _cb_mul_u16_u9_shr8
        cmp     #$9E00
        bcc     @sc_st
        lda     #$9E00
@sc_st:
        sta     a:cb_ferrari_revs_q7
        RW a8
        bra     @calc_accel_target

@scale_ti_up:
        RW_assume a8
        ; Upshift (old_ti < new_ti): multiply revs_q7 by _cb_tq_ratio_inc[old_ti] (u8) >> 8
        RW a16
        and     #$001F
        tax
        lda     a:_cb_tq_ratio_inc,x
        and     #$00FF
        tay
        lda     a:cb_ferrari_revs_q7
        jsr     _cb_mul_u16_u8_shr8
        sta     a:cb_ferrari_revs_q7
        RW a8

        ; 3c) Compute effective accel_target (Q9.7) with authentic off-road scaling!
@calc_accel_target:
        RW_assume a8
        lda     a:cb_ferrari_throttle
        beq     @acc_zero
        ; Skid kills throttle
        ldx     a:cb_ferrari_skid_timer
        bne     @acc_zero
        lda     a:cb_ferrari_offroad
        beq     @acc_full
        cmp     #$01
        beq     @acc_one_off
        ; Both wheels off-road: HIGH gear -> 76 (30%, ~83 km/h), LOW gear -> 153 (60%, ~110 km/h)
        lda     a:cb_ferrari_gear
        bne     @acc_hi_off2
        lda     #153
        bra     @acc_to_q7
@acc_hi_off2:
        lda     #76
        bra     @acc_to_q7
@acc_one_off:
        ; One wheel off-road: 2.5x of both-off -> HIGH 190, LOW 255
        lda     a:cb_ferrari_gear
        bne     @acc_hi_off1
@acc_full:
        lda     #$FF
        bra     @acc_to_q7
@acc_hi_off1:
        lda     #190
        bra     @acc_to_q7
@acc_zero:
        lda     #$00
@acc_to_q7:
        ; Convert 8-bit accel (0..255) to Q9.7: (A << 7) in cb_ferrari_bound
        RW a16
        and     #$00FF
        xba
        lsr     a                               ; A << 7 ($0000..$7F80)
        sta     a:cb_ferrari_bound

        ; 3d) Gear-shift counter vs accelerate vs decelerate
        RW a8
        lda     a:cb_ferrari_gear_cnt
        beq     @cmp_revs_acc
        dec     a
        sta     a:cb_ferrari_gear_cnt
        RW a16
        ; rev_adj = rev_adj - (rev_adj >> 4) (signed)
        lda     a:cb_ferrari_rev_adj
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        sta     a:cb_ferrari_tmp
        lda     a:cb_ferrari_rev_adj
        sec
        sbc     a:cb_ferrari_tmp
        brl     @apply_brake_sub

@cmp_revs_acc:
        RW_assume a8
        RW a16
        lda     a:cb_ferrari_revs_q7
        cmp     a:cb_ferrari_bound
        beq     @adj_zero
        bcc     @do_rev_inc

        ; --- Decelerate (revs > accel_target): -_cb_tq_dec_q7[ti] (x4 if off-road!) ---
        lda     a:cb_ferrari_tq_idx
        and     #$001F
        asl     a
        tax
        lda     a:_cb_tq_dec_q7,x
        ldy     a:cb_ferrari_offroad
        tya
        and     #$00FF
        beq     @dec_neg
        lda     a:_cb_tq_dec_q7,x
        asl     a
        asl     a                               ; 4x off-road deceleration (oferrari.cpp:1396!)
        bra     @dec_neg_a
@dec_neg:
        lda     a:_cb_tq_dec_q7,x
@dec_neg_a:
        eor     #$FFFF
        inc     a                               ; Signed negative
        bra     @apply_brake_sub

@adj_zero:
        lda     #$0000
        bra     @apply_brake_sub

        ; --- Accelerate (revs < accel_target): (_cb_tq_sq_shr12[ti] * rev_inc[revs_hi]) >> 8 ---
@do_rev_inc:
        lda     a:cb_ferrari_revs_q7
        asl     a
        xba
        and     #$01FF                          ; revs_hi (0..316)
        cmp     #$0100
        bcc     @lkp_ok
        lda     #$00FF                          ; Clamp to 255
@lkp_ok:
        tax
        lda     a:_cb_rev_inc_lookup,x
        and     #$00FF                          ; inc = rev_inc_lookup[lkp]
        ldx     a:cb_ferrari_speed
        cpx     #$0015                          ; <= 0x14 (20 km/h): double adjustment!
        bcs     @inc_ready
        asl     a
@inc_ready:
        tay                                     ; Y = inc (u8)
        lda     a:cb_ferrari_tq_idx
        and     #$001F
        asl     a
        tax
        lda     a:_cb_tq_sq_shr12,x
        jsr     _cb_mul_u16_u8_shr8             ; A = positive rev_adj_q7

        ; 3e) Apply brake subtraction (oferrari.cpp:1403-1461)
@apply_brake_sub:
        RW_assume a16
        sta     a:cb_ferrari_rev_adj
        RW a8
        lda     a:cb_ferrari_braking
        beq     @finalise_revs_a8
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #$0029                          ; > 40 km/h -> hard braking tire smoke!
        bcc     @brk_sub
        inc     a:cb_ferrari_smoke_on
@brk_sub:
        lda     a:cb_ferrari_rev_adj
        sec
        sbc     #$0990                          ; Full brake (-0x8800 * 9 in Q9.7)
        sta     a:cb_ferrari_rev_adj
        bra     @finalise_revs

@finalise_revs_a8:
        RW_assume a8
        RW a16
@finalise_revs:
        ; Clamp rev_adj >= -$0880 (-0x44000 >> 9)
        lda     a:cb_ferrari_rev_adj
        bpl     @ra_add
        cmp     #.loword(-$0880)
        bpl     @ra_add
        lda     #.loword(-$0880)
        sta     a:cb_ferrari_rev_adj
@ra_add:
        ; Update revs_q7 = clamp(revs_q7 + rev_adj, 0, $9E00)
        lda     a:cb_ferrari_rev_adj
        bmi     @revs_sub
        clc
        adc     a:cb_ferrari_revs_q7
        bcs     @revs_cap
        cmp     #$9E00
        bcc     @revs_st
@revs_cap:
        lda     #$9E00
        bra     @revs_st
@revs_sub:
        clc
        adc     a:cb_ferrari_revs_q7
        bcs     @revs_st                        ; Signed negative + unsigned: carry=1 means >= 0
        lda     #$0000
@revs_st:
        sta     a:cb_ferrari_revs_q7

        ; 3f) Convert revs_q7 -> target speed_kmh = ((revs_q7 >> 7) * _cb_tq_speed_scale[ti]) >> 8
        lda     a:cb_ferrari_tq_idx
        and     #$001F
        asl     a
        tax
        lda     a:_cb_tq_speed_scale,x
        tay                                     ; Y = speed_scale (u9: $0032..$012A)
        lda     a:cb_ferrari_revs_q7
        asl     a
        xba
        and     #$01FF                          ; revs_hi (0..316)
        jsr     _cb_mul_u16_u9_shr8             ; A = new_speed (0..367)
        cmp     #CB_FERRARI_MAX_HI_KMH
        bcc     @sp_clamp_ok
        lda     #CB_FERRARI_MAX_HI_KMH
@sp_clamp_ok:
        sta     a:cb_ferrari_tmp                ; target new_speed

        ; 3g) Authentic speed-slew clamp (oferrari.cpp:1096-1121):
        ;     Speeding up: +1 if speed <= $28 (40), else +2 when diff > 2
        ;     Slowing down: -2 (or -8 when braking) when diff > adjust
        lda     a:cb_ferrari_speed              ; old_speed
        sec
        sbc     a:cb_ferrari_tmp                ; diff = old_speed - new_speed
        beq     @sp_commit
        bpl     @sp_slowing

        ; Speeding up (diff < 0): abs_diff = -diff
        eor     #$FFFF
        inc     a
        cmp     #$0003                          ; abs_diff > 2?
        bcc     @sp_commit
        lda     a:cb_ferrari_speed
        cmp     #$0029                          ; <= 0x28?
        bcs     @sp_up2
        inc     a
        bra     @sp_store_t
@sp_up2:
        clc
        adc     #$0002
        bra     @sp_store_t

@sp_slowing:
        ; Slowing down (diff > 0): max step = 8 if braking else 2
        ldx     #$0002
        RW a8
        lda     a:cb_ferrari_braking
        beq     @sp_sl_cmp
        ldx     #$0008
@sp_sl_cmp:
        RW a16
        stx     a:cb_ferrari_tmp2
        cmp     a:cb_ferrari_tmp2
        bcc     @sp_commit
        beq     @sp_commit
        lda     a:cb_ferrari_speed
        sec
        sbc     a:cb_ferrari_tmp2
        bpl     @sp_store_t
        lda     #$0000
@sp_store_t:
        sta     a:cb_ferrari_tmp

@sp_commit:
        lda     a:cb_ferrari_tmp
        cmp     #CB_FERRARI_MAX_HI_KMH
        bcc     @sp_fin_ok
        lda     #CB_FERRARI_MAX_HI_KMH
@sp_fin_ok:
        sta     a:cb_ferrari_speed
        asl     a
        asl     a
        asl     a
        asl     a                               ; Q12.4 speed_fp
        sta     a:cb_ferrari_speed_fp
        sta     a:cb_ferrari_prev_sp_fp
        RW a8

@after_30hz_phys:
        RW_assume a8
        ; Low-gear launch tire smoke (60 Hz steady: gear==0, throttle!=0, speed < 80 km/h)
        lda     a:cb_ferrari_gear
        bne     @chk_offroad_smoke_60
        lda     a:cb_ferrari_throttle
        beq     @chk_offroad_smoke_60
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #$0050
        bcs     @launch_smk_a8
        inc     a:cb_ferrari_smoke_on
@launch_smk_a8:
        RW a8
@chk_offroad_smoke_60:
        ; Off-road sand/dust smoke while moving >= 35 km/h
        lda     a:cb_ferrari_offroad
        beq     @chk_brk_smoke_60
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #35
        bcc     @smoke_60_a8
        inc     a:cb_ferrari_smoke_on
        bra     @smoke_60_a8
@chk_brk_smoke_60:
        lda     a:cb_ferrari_braking
        beq     @do_steering
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #41
        bcc     @smoke_60_a8
        inc     a:cb_ferrari_smoke_on
@smoke_60_a8:
        RW a8

        ; ----------------------------------------------------------------------
        ; 4) Steering Inertia, Road-Width Tracking, Curve Pull & Skid Rebound
        ; ----------------------------------------------------------------------
@do_steering:
        RW a16
        lda     a:cb_ferrari_steer_in
        beq     @steer_center
        bpl     @steer_right

        ; Steering left (-6/frame toward -64)
        lda     a:cb_ferrari_steer
        sec
        sbc     #6
        cmp     #.loword(-64)
        bpl     @st_save
        lda     #.loword(-64)
        bra     @st_save

@steer_right:
        ; Steering right (+6/frame toward +64)
        lda     a:cb_ferrari_steer
        clc
        adc     #6
        cmp     #64
        bmi     @st_save
        lda     #64
        bra     @st_save

@steer_center:
        ; Self-center toward 0 by 6/frame
        lda     a:cb_ferrari_steer
        beq     @st_save
        bpl     @ctr_pos
        clc
        adc     #6
        bmi     @st_save
        lda     #$0000
        bra     @st_save
@ctr_pos:
        sec
        sbc     #6
        bpl     @st_save
        lda     #$0000
@st_save:
        sta     a:cb_ferrari_steer

        ; Authentic road_width_change tracking (oferrari.cpp:672-676)
        ; Only outside Y-fork split (cb_oinitengine.s manages split_x_bias during splits)
        lda     a:cb_eng_road_width
        sec
        sbc     a:cb_ferrari_rw_old
        sta     a:cb_ferrari_tmp
        lda     a:cb_eng_road_width
        sta     a:cb_ferrari_rw_old
        lda     a:cb_rd_split_state
        bne     @chk_move_lat
        lda     a:cb_ferrari_tmp
        beq     @chk_move_lat
        ldx     a:cb_car_x
        bpl     @rw_add_pos
        eor     #$FFFF
        inc     a                               ; car_x < 0 -> negate road_width_change
@rw_add_pos:
        clc
        adc     a:cb_car_x
        sta     a:cb_car_x

@chk_move_lat:
        ; Apply lateral steering motion & curve pull only while moving (speed >= 4 km/h)
        lda     a:cb_ferrari_speed
        cmp     #4
        bcc     @apply_skid

        ; car_x += steer >> 3 (arithmetic shift -> -8..+8/frame)
        lda     a:cb_ferrari_steer
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        clc
        adc     a:cb_car_x
        sta     a:cb_car_x

        ; Centrifugal curve pull: on right curve (cur_curve > 0), pulls car left (-car_x)
        ; pull = (cur_curve * (speed >> 5)) >> 4
        lda     a:cb_eng_cur_curve
        beq     @apply_skid
        lda     a:cb_ferrari_speed
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a                               ; 0..9
        beq     @apply_skid
        RW a8
        sta     WRMPYA
        lda     a:cb_eng_cur_curve
        bpl     @cf_pos
        ; Left curve (cur_curve < 0) pulls car right (+car_x)
        eor     #$FF
        inc     a
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        clc
        adc     a:cb_car_x
        sta     a:cb_car_x
        bra     @apply_skid

@cf_pos:
        RW_assume a8
        ; Right curve (cur_curve > 0) pulls car left (-car_x)
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_ferrari_tmp
        lda     a:cb_car_x
        sec
        sbc     a:cb_ferrari_tmp
        sta     a:cb_car_x

@apply_skid:
        RW_assume a16
        lda     a:cb_ferrari_skid_timer
        beq     @clamp_bounds
        dec     a:cb_ferrari_skid_timer
        inc     a:cb_ferrari_smoke_on           ; Rebound skid tire smoke!
        lda     a:cb_ferrari_skid_dir
        bpl     @skid_r
        lda     a:cb_car_x
        sec
        sbc     #5
        sta     a:cb_car_x
        bra     @clamp_bounds
@skid_r:
        lda     a:cb_car_x
        clc
        adc     #5
        sta     a:cb_car_x

        ; ----------------------------------------------------------------------
        ; 5) Authentic Soft Outer Bounds & Split-Median / Shoulder Off-Road Check
        ;    (NO fake invisible-wall crash! Soft clamp only per oferrari.cpp!)
        ; ----------------------------------------------------------------------
@clamp_bounds:
        ; Soft outer bound = road_width + $01F4 (500) if road_width <= $00FF,
        ; else road_width + $0140 (320), capped <= 820 to protect 16-bit projection.
        lda     a:cb_eng_road_width
        cmp     #$0100
        bcs     @bnd_wide
        clc
        adc     #$01F4                          ; OFFROAD_BOUNDS = 500
        bra     @bnd_cap
@bnd_wide:
        clc
        adc     #$0140
@bnd_cap:
        cmp     #820
        bcc     @bnd_ok
        lda     #820
@bnd_ok:
        sta     a:cb_ferrari_tmp                ; soft_max

        lda     a:cb_car_x
        bpl     @chk_pos_bnd
        eor     #$FFFF
        inc     a                               ; |car_x|
        cmp     a:cb_ferrari_tmp
        bcc     @chk_offroad_abs
        lda     a:cb_ferrari_tmp
        eor     #$FFFF
        inc     a
        sta     a:cb_car_x
        lda     a:cb_ferrari_tmp
        bra     @chk_offroad_abs
@chk_pos_bnd:
        cmp     a:cb_ferrari_tmp
        bcc     @chk_offroad_abs
        lda     a:cb_ferrari_tmp
        sta     a:cb_car_x

@chk_offroad_abs:
        ; A = |car_x| (unsigned)
        sta     a:cb_ferrari_tmp2               ; save |car_x|
        ; Check split-median / dual-highway dirt island when road_width > $0118 (280)
        ; and both roads are active (rd_split_state < 5):
        ; Road 0 sits at -rw, Road 1 sits at +rw; dirt island lies at |car_x| < rw - $0104!
        lda     a:cb_eng_road_width
        cmp     #$0119                          ; > $0118?
        bcc     @single_road_off
        ldx     a:cb_rd_split_state
        cpx     #5
        bcs     @single_road_off

        ; Effective road center offset during split state 4 caps at $0168
        ; (since cb_eng_split_x_bias absorbs further widening past $0168)
        cpx     #4
        bne     @dual_dx
        cmp     #$0169
        bcc     @dual_dx
        lda     #$0168
@dual_dx:
        ; dx = | |car_x| - eff_rw |
        sec
        sbc     a:cb_ferrari_tmp2
        bpl     @dx_abs_ok
        eor     #$FFFF
        inc     a
@dx_abs_ok:
        ; Compare dx against $0104 (both wheels off) and $00D4 (1 wheel off)
        cmp     #$0105                          ; > $0104?
        bcs     @set_off2
        cmp     #$00D5                          ; > $00D4?
        bcs     @set_off1
        bra     @on_tarmac

@single_road_off:
        ; Single/merged road: outer edge = road_width + $0104 (both), + $00D4 (1 wheel)
        lda     a:cb_eng_road_width
        clc
        adc     #$0104
        cmp     a:cb_ferrari_tmp2
        bcc     @set_off2                       ; |car_x| > road_width + $0104
        lda     a:cb_eng_road_width
        clc
        adc     #$00D4
        cmp     a:cb_ferrari_tmp2
        bcc     @set_off1                       ; |car_x| > road_width + $00D4
        bra     @on_tarmac

@set_off2:
        RW a8
        lda     #$02
        sta     a:cb_ferrari_offroad
        RW a16
        bra     @calc_offroad_sub
@set_off1:
        RW a8
        lda     #$01
        sta     a:cb_ferrari_offroad
        RW a16
        bra     @calc_offroad_sub
@on_tarmac:
        RW a8
        stz     a:cb_ferrari_offroad
        RW a16
        stz     a:cb_ferrari_offroad_sub
        bra     @select_pose

@calc_offroad_sub:
        ; Award 0 distance points while cb_ferrari_offroad != 0!
        ; Record exact (speed >> 3) that cb_oinitengine.s will add so cb_otraffic_tick cancels it.
        lda     a:cb_ferrari_speed
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_ferrari_offroad_sub

        ; ----------------------------------------------------------------------
        ; 6) Ferrari Screen X/Y, Pose (0..11), HFLIP, Brake Lights & 20-Step RPM
        ; ----------------------------------------------------------------------
@select_pose:
        ; Screen X = 128 + (steer >> 3), Y = 152 (+ 1px rumble when offroad & moving)
        lda     a:cb_ferrari_steer
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        clc
        adc     #128
        sta     a:cb_ferrari_x

        RW a8
        lda     a:cb_ferrari_offroad
        beq     @y_flat
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #12
        bcc     @y_flat_a16
        lda     a:cb_eng_tick
        and     #$0001
        clc
        adc     #CB_FERRARI_BASE_Y
        bra     @store_fy
@y_flat:
        RW_assume a8
        RW a16
@y_flat_a16:
        lda     #CB_FERRARI_BASE_Y
@store_fy:
        sta     a:cb_ferrari_y

        ; Base flags = Visible ($0004) + optional Brake Lights ($0002)
        RW a8
        lda     a:cb_ferrari_braking
        beq     @fl_nobrk
        RW a16
        lda     #$0006                          ; Visible + Brake lamp lit
        bra     @fl_st
@fl_nobrk:
        RW_assume a8
        RW a16
        lda     #$0004                          ; Visible only
@fl_st:
        sta     a:cb_ferrari_flags

        ; Skid poses (9..11) if rebounding from bump
        lda     a:cb_ferrari_skid_timer
        beq     @normal_pose
        cmp     #11
        bcs     @skid_p11
        cmp     #5
        bcs     @skid_p10
        lda     #$0009
        bra     @skid_set_p
@skid_p10:
        lda     #$000A
        bra     @skid_set_p
@skid_p11:
        lda     #$000B
@skid_set_p:
        sta     a:cb_ferrari_pose
        lda     a:cb_ferrari_skid_dir
        bpl     @calc_rpm
        lda     a:cb_ferrari_flags
        ora     #$0001                          ; HFLIP on left skid
        sta     a:cb_ferrari_flags
        bra     @calc_rpm

@normal_pose:
        ; Normal 9-pose matrix: pose = turn_idx * 3 + incline_idx (0..8)
        lda     a:cb_ferrari_steer
        bpl     @steer_abs_r
        eor     #$FFFF
        inc     a                               ; |steer|
        cmp     #16
        bcc     @turn_mag
        pha
        lda     a:cb_ferrari_flags
        ora     #$0001                          ; HFLIP = 1
        sta     a:cb_ferrari_flags
        pla
        bra     @turn_mag
@steer_abs_r:
@turn_mag:
        cmp     #42
        bcc     @chk_turn_mid
        lda     #$0006
        bra     @add_incline
@chk_turn_mid:
        cmp     #16
        bcc     @turn_zero
        lda     #$0003
        bra     @add_incline
@turn_zero:
        lda     #$0000
@add_incline:
        clc
        adc     a:cb_eng_incline                ; +0 downhill, +1 level, +2 uphill
        sta     a:cb_ferrari_pose

@calc_rpm:
        ; Fast 20-step Rev Gauge (0..20) directly from revs_q7 >> 8 (0..158) via 8x8 WRMPY!
        ; (0 -> 0 pips, $4F00 (79) -> 10 pips, $9E00 (158) -> 20 pips: (hi * 33) >> 8)
        lda     a:cb_ferrari_revs_q7
        xba
        and     #$00FF                          ; revs_hi8 (0..158)
        RW a8
        beq     @rpm_zero_idle
        sta     WRMPYA
        lda     #33                             ; 158 * 33 / 256 = 20.36 -> full 0..20 range!
        sta     WRMPYB
        nop
        nop
        nop
        nop
        lda     RDMPYH                          ; 0..20
        inc     a                               ; 1..20 when engine revving
        cmp     #21
        bcc     @rpm_ok
        lda     #20
        bra     @rpm_ok
@rpm_zero_idle:
        lda     #$00
@rpm_ok:
        sta     a:cb_ferrari_rpm_pips

        RW_pull
        rtl
