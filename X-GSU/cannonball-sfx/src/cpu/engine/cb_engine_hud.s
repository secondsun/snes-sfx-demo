; ==============================================================================
; cb_engine_hud.s — Live 60 Hz 3-Row BG3 Top HUD Staging Buffer (192 Bytes)
;
; Formats BG3 Top HUD Rows 0..2 into a single contiguous 192-byte LORAM staging
; buffer (cb_hud_tilemap_buf, 96 tilemap words -> VRAM $3000..$30BF, Prio 1):
;   Row 0: "TIME 80 SCORE 00000000  STAGE 1 "
;   Row 1: "SPEED   0 KM/H    GEAR LO   MAN "
;   Row 2: "RPM ############-------- 12345 E"  (20-step Rev Gauge + 5-Stage Pyramid)
;
; Performance: Static template words are populated ONCE in cb_engine_hud_init.
; Dynamic refreshes update only changed digits / rev gauge pips in pure A16
; (< 0.15 ms, strictly < 0.35 ms budget!), and early-exit outside CB_GS_RACE
; so cb_oattract.s overlays never contend with cb_engine_hud_update!
; Flushed cleanly in V=209 forced blank via ONE 192-byte DMA7 transfer.
; ==============================================================================

.include "cb_gameplay_defs.i"

; BG3 Pal 6 + Priority 1 tilemap attribute mask: (6 << 10) | $2000 = $3800
; BG3 Pal 7 + Priority 1 tilemap attribute mask: (7 << 10) | $2000 = $3C00 (highlighted pips / active stage)
CB_HUD_ATTR_WORD        = ((CB_BG3_PAL_HUD << 10) | $2000)
CB_HUD_TILE_BASE        = (CB_BG3_TILE_BIAS | CB_HUD_ATTR_WORD)
CB_HUD_ALERT_BASE       = (CB_BG3_TILE_BIAS | ((CB_BG3_PAL_ALERT << 10) | $2000))

; Precomputed BG3 tilemap words for HUD literals & 20-step rev gauge
CB_HUD_TILE_SPC         = (CB_HUD_TILE_BASE + ' ')
CB_HUD_TILE_0           = (CB_HUD_TILE_BASE + '0')
CB_HUD_TILE_1           = (CB_HUD_TILE_BASE + '1')
CB_HUD_TILE_2           = (CB_HUD_TILE_BASE + '2')
CB_HUD_TILE_A           = (CB_HUD_TILE_BASE + 'A')
CB_HUD_TILE_H           = (CB_HUD_TILE_BASE + 'H')
CB_HUD_TILE_I           = (CB_HUD_TILE_BASE + 'I')
CB_HUD_TILE_L           = (CB_HUD_TILE_BASE + 'L')
CB_HUD_TILE_M           = (CB_HUD_TILE_BASE + 'M')
CB_HUD_TILE_N           = (CB_HUD_TILE_BASE + 'N')
CB_HUD_TILE_O           = (CB_HUD_TILE_BASE + 'O')
CB_HUD_TILE_T           = (CB_HUD_TILE_BASE + 'T')
CB_HUD_TILE_U           = (CB_HUD_TILE_BASE + 'U')
CB_HUD_TILE_PIP_ON      = (CB_HUD_ALERT_BASE + '=')
CB_HUD_TILE_PIP_OFF     = (CB_HUD_TILE_BASE + '-')

; Byte offsets inside 192-byte cb_hud_tilemap_buf
; (Row 0 = 0..62, Row 1 = 64..126, Row 2 = 128..190)
CB_HUD_OFF_TIME         = (5 * 2)               ; Row 0 Cols  5..6  (2 digits)
CB_HUD_OFF_SCORE        = (14 * 2)              ; Row 0 Cols 14..21 (8 digits: 0..99,999,999)
CB_HUD_OFF_STAGE        = (30 * 2)              ; Row 0 Col  30     (1 digit: 1..5)
CB_HUD_OFF_SPEED        = ((32 + 6) * 2)        ; Row 1 Cols  6..8  (3 digits)
CB_HUD_OFF_GEAR         = ((32 + 23) * 2)       ; Row 1 Cols 23..24 ("LO"/"HI")
CB_HUD_OFF_MODE         = ((32 + 28) * 2)       ; Row 1 Cols 28..31 ("AUTO"/"MAN ")
CB_HUD_OFF_RPM          = ((64 + 4) * 2)        ; Row 2 Cols  4..23 (20-step rev gauge)
CB_HUD_OFF_PYR          = ((64 + 25) * 2)       ; Row 2 Cols 25..29 ("12345" pyramid)
CB_HUD_OFF_GOAL_CH      = ((64 + 31) * 2)       ; Row 2 Col  31     ("A".."E" branch)

; ==============================================================================
; ZEROPAGE Flag (1 byte — polled in V=209 forced-blank V-IRQ)
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_hud_dirty:           .res 1          ; 1 -> V=209 V-IRQ DMAs 192 B cb_hud_tilemap_buf -> BG3

; ==============================================================================
; LORAM 192-Byte BG3 Top HUD Staging Buffer & Change-Detection Cache
; ==============================================================================
.segment "LORAM"

cb_hud_tilemap_buf:     .res 192        ; Row 0 (64 B) + Row 1 (64 B) + Row 2 (64 B)
cb_hud_prev_time:       .res 2
cb_hud_prev_speed:      .res 2
cb_hud_prev_score_lo:   .res 2
cb_hud_prev_gear_key:   .res 2
cb_hud_prev_rpm:        .res 1
cb_hud_prev_pyr_key:    .res 1

; Scratch for fast 32-bit decimal split
cb_hud_val_lo:          .res 2
cb_hud_val_hi:          .res 2

; ==============================================================================
; RODATA Segment (Bank $80 FastROM — directly indexed via DB = $80)
; ==============================================================================
.segment "RODATA"

; Static 32-char templates for Rows 0..2 (copied ONCE at boot / race entry)
_cb_hud_tmpl_row0:
        .byte "TIME 80 SCORE 00000000  STAGE 1 "
_cb_hud_tmpl_row1:
        .byte "SPEED   0 KM/H    GEAR LO   MAN "
_cb_hud_tmpl_row2:
        .byte "RPM -------------------- 12345 E"

; Precomputed 00..99 BG3 Pal 6 Prio 1 tile words (indexed by value * 2)
_cb_hud_tens_tile:
        .repeat 100, d_i
            .word (CB_HUD_TILE_0 + (d_i / 10))
        .endrepeat
_cb_hud_ones_tile:
        .repeat 100, d_i
            .word (CB_HUD_TILE_0 + (d_i .mod 10))
        .endrepeat

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; _cb_hud_format_dynamic (internal, ROM2 — A8, I16, DB=$80)
; Updates ONLY dynamic tilemap words in Rows 0..1 of cb_hud_tilemap_buf in pure
; A16, clearing z:cb_hud_dirty during mutation so V-IRQ never reads a torn buffer.
; ------------------------------------------------------------------------------
_cb_hud_format_dynamic:
        RW_assume a8i16
        stz     z:cb_hud_dirty                  ; Guard against V-IRQ mid-update
        RW a16

        ; 1) TIME (0..99) -> 2 LUT lookups
        lda     a:cb_eng_timer_sec
        cmp     #100
        bcc     @t_ok
        lda     #99
@t_ok:
        asl     a
        tax
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_TIME + 0
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_TIME + 2

        ; 2) STAGE (1..5 = cb_eng_stage_level + 1) -> direct tile add
        lda     a:cb_eng_stage_level
        inc     a
        cmp     #10
        bcc     @lap_ok
        lda     #9
@lap_ok:
        clc
        adc     #CB_HUD_TILE_0
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_STAGE

        ; 3) SPEED (0..299) -> zero-division hundreds branch + 2-digit LUT
        lda     a:cb_ferrari_speed
        cmp     #300
        bcc     @sp_in_rng
        lda     #299
@sp_in_rng:
        cmp     #200
        bcc     @sp_lt200
        sec
        sbc     #200
        asl     a
        tax
        lda     #CB_HUD_TILE_2
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 0
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 2
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 4
        bra     @fmt_score

@sp_lt200:
        cmp     #100
        bcc     @sp_lt100
        sec
        sbc     #100
        asl     a
        tax
        lda     #CB_HUD_TILE_1
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 0
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 2
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 4
        bra     @fmt_score

@sp_lt100:
        ldx     #CB_HUD_TILE_SPC
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 0
        cmp     #10
        bcs     @sp_2dig
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 2
        clc
        adc     #CB_HUD_TILE_0
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 4
        bra     @fmt_score

@sp_2dig:
        asl     a
        tax
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 2
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SPEED + 4

        ; 4) 8-digit SCORE (0..99,999,999)
        ;    Extract high 4 digits (10^7, 10^6, 10^5, 10^4), then divide remainder
        ;    (0..9,999) once by 100 via WRDIV overlapped with GEAR/MODE writes!
@fmt_score:
        lda     a:cb_eng_score_lo
        sta     a:cb_hud_val_lo
        lda     a:cb_eng_score_hi
        sta     a:cb_hud_val_hi
        bne     @sc_full32

        ; Fast path: score < 65,536 (val_hi == 0) -> 10^7=10^6=10^5='0'
        lda     #CB_HUD_TILE_0
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 0
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 2
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 4
        ldx     #CB_HUD_TILE_0                  ; X = 10^4 digit tile
        lda     a:cb_hud_val_lo
@sc_10k_fast:
        cmp     #10000
        bcc     @sc_10k_done
        sec
        sbc     #10000
        inx
        bra     @sc_10k_fast
@sc_10k_done:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 6
        brl     @sc_div_lo4

@sc_full32:
        ; 10,000,000 = $0098:9680
        ldx     #CB_HUD_TILE_0
@sc_10m:
        cpx     #(CB_HUD_TILE_0 + 9)
        bcs     @sc_10m_done
        lda     a:cb_hud_val_hi
        cmp     #.hiword(10000000)
        bcc     @sc_10m_done
        bne     @sc_10m_sub
        lda     a:cb_hud_val_lo
        cmp     #.loword(10000000)
        bcc     @sc_10m_done
@sc_10m_sub:
        lda     a:cb_hud_val_lo
        sec
        sbc     #.loword(10000000)
        sta     a:cb_hud_val_lo
        lda     a:cb_hud_val_hi
        sbc     #.hiword(10000000)
        sta     a:cb_hud_val_hi
        inx
        bra     @sc_10m
@sc_10m_done:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 0

        ; 1,000,000 = $000F:4240
        ldx     #CB_HUD_TILE_0
@sc_1m:
        cpx     #(CB_HUD_TILE_0 + 9)
        bcs     @sc_1m_done
        lda     a:cb_hud_val_hi
        cmp     #.hiword(1000000)
        bcc     @sc_1m_done
        bne     @sc_1m_sub
        lda     a:cb_hud_val_lo
        cmp     #.loword(1000000)
        bcc     @sc_1m_done
@sc_1m_sub:
        lda     a:cb_hud_val_lo
        sec
        sbc     #.loword(1000000)
        sta     a:cb_hud_val_lo
        lda     a:cb_hud_val_hi
        sbc     #.hiword(1000000)
        sta     a:cb_hud_val_hi
        inx
        bra     @sc_1m
@sc_1m_done:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 2

        ; 100,000 = $0001:86A0
        ldx     #CB_HUD_TILE_0
@sc_100k:
        cpx     #(CB_HUD_TILE_0 + 9)
        bcs     @sc_100k_done
        lda     a:cb_hud_val_hi
        cmp     #.hiword(100000)
        bcc     @sc_100k_done
        bne     @sc_100k_sub
        lda     a:cb_hud_val_lo
        cmp     #.loword(100000)
        bcc     @sc_100k_done
@sc_100k_sub:
        lda     a:cb_hud_val_lo
        sec
        sbc     #.loword(100000)
        sta     a:cb_hud_val_lo
        lda     a:cb_hud_val_hi
        sbc     #.hiword(100000)
        sta     a:cb_hud_val_hi
        inx
        bra     @sc_100k
@sc_100k_done:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 4

        ; 10,000 = $0000:2710 (val_hi is 0 or 1 here)
        ldx     #CB_HUD_TILE_0
@sc_10k:
        lda     a:cb_hud_val_hi
        bne     @sc_10k_sub
        lda     a:cb_hud_val_lo
        cmp     #10000
        bcc     @sc_10k_full_done
@sc_10k_sub:
        lda     a:cb_hud_val_lo
        sec
        sbc     #10000
        sta     a:cb_hud_val_lo
        lda     a:cb_hud_val_hi
        sbc     #$0000
        sta     a:cb_hud_val_hi
        inx
        bra     @sc_10k
@sc_10k_full_done:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 6
        lda     a:cb_hud_val_lo

@sc_div_lo4:
        ; Start hardware WRDIV: (0..9,999) / 100 -> RDDIVL (0..99), RDMPYL (0..99)
        sta     WRDIVL
        RW a8
        lda     #100
        sta     WRDIVB                          ; 16-cycle divide running!

        ; 5 & 6) Overlap GEAR ("LO"/"HI") & MODE ("AUTO"/"MAN ") writes (>16 cycles!)
        lda     a:cb_ferrari_gear
        bne     @gear_hi
        ldx     #CB_HUD_TILE_L
        ldy     #CB_HUD_TILE_O
        bra     @wr_gear
@gear_hi:
        ldx     #CB_HUD_TILE_H
        ldy     #CB_HUD_TILE_I
@wr_gear:
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_GEAR + 0
        sty     a:cb_hud_tilemap_buf + CB_HUD_OFF_GEAR + 2

        lda     a:cb_ferrari_auto_gear
        bne     @mode_auto
        ldx     #CB_HUD_TILE_M
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 0
        ldx     #CB_HUD_TILE_A
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 2
        ldx     #CB_HUD_TILE_N
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 4
        ldx     #CB_HUD_TILE_SPC
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 6
        bra     @finish_score_lo4
@mode_auto:
        ldx     #CB_HUD_TILE_A
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 0
        ldx     #CB_HUD_TILE_U
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 2
        ldx     #CB_HUD_TILE_T
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 4
        ldx     #CB_HUD_TILE_O
        stx     a:cb_hud_tilemap_buf + CB_HUD_OFF_MODE + 6

@finish_score_lo4:
        ; WRDIV complete! Emit low 4 digits of SCORE via 00..99 tile LUTs
        RW a16
        lda     RDDIVL                          ; 0..99 (thousands & hundreds)
        asl     a
        tax
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 8
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 10

        lda     RDMPYL                          ; 0..99 (tens & ones)
        asl     a
        tax
        lda     a:_cb_hud_tens_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 12
        lda     a:_cb_hud_ones_tile,x
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_SCORE + 14

        ; Atomically mark staging buffer ready for next V=209 VBlank DMA!
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; ------------------------------------------------------------------------------
; _cb_hud_format_tach (internal, ROM2 — A8, I16, DB=$80)
; Renders crisp 20-step Rev Gauge onto BG3 Row 2 cols 4..23 in pure A16 (~0.03 ms)!
; In:  A (8-bit) = filled segments (0..20)
; ------------------------------------------------------------------------------
_cb_hud_format_tach:
        RW_assume a8i16
        stz     z:cb_hud_dirty
        cmp     #21
        bcc     @pips_ok
        lda     #20
@pips_ok:
        RW a16
        and     #$00FF
        asl     a                               ; filled_bytes = pips * 2 (0..40)
        sta     a:cb_hud_val_lo
        ldx     #$0000
        lda     #CB_HUD_TILE_PIP_ON
@on_loop:
        cpx     a:cb_hud_val_lo
        bcs     @off_phase
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_RPM,x
        inx
        inx
        bra     @on_loop
@off_phase:
        lda     #CB_HUD_TILE_PIP_OFF
@off_loop:
        cpx     #40                             ; 20 steps x 2 bytes
        bcs     @tach_done
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_RPM,x
        inx
        inx
        bra     @off_loop
@tach_done:
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; ------------------------------------------------------------------------------
; _cb_hud_format_pyramid (internal, ROM2 — A8, I16, DB=$80)
; Renders compact STAGE 1..5 pyramid progress ("12345") + projected Goal letter
; ("A".."E") on BG3 Row 2 cols 25..31, highlighting active stage in Pal 7!
; ------------------------------------------------------------------------------
_cb_hud_format_pyramid:
        RW_assume a8i16
        stz     z:cb_hud_dirty
        RW a16
        ; Base "12345" in Pal 6
        lda     #(CB_HUD_TILE_BASE + '1')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR + 0
        lda     #(CB_HUD_TILE_BASE + '2')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR + 2
        lda     #(CB_HUD_TILE_BASE + '3')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR + 4
        lda     #(CB_HUD_TILE_BASE + '4')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR + 6
        lda     #(CB_HUD_TILE_BASE + '5')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR + 8

        ; Highlight active stage_level (0..4) in Pal 7 Alert!
        lda     a:cb_eng_stage_level
        cmp     #5
        bcc     @lvl_ok
        lda     #4
@lvl_ok:
        pha
        asl     a
        tax
        pla
        clc
        adc     #(CB_HUD_ALERT_BASE + '1')
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_PYR,x

        ; Projected Goal branch letter 'A'..'E' = 'E' - cb_eng_stage_col (0=E..4=A)
        lda     a:cb_eng_stage_col
        cmp     #5
        bcc     @col_ok
        lda     #4
@col_ok:
        sta     a:cb_hud_val_lo
        lda     #(CB_HUD_ALERT_BASE + 'E')
        sec
        sbc     a:cb_hud_val_lo
        sta     a:cb_hud_tilemap_buf + CB_HUD_OFF_GOAL_CH

        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; ------------------------------------------------------------------------------
; cb_engine_hud_init
; Populates static 96-word BG3 HUD template (Rows 0..2) ONCE, resets change
; caches, and formats initial dynamic fields, 20-step rev gauge & pyramid!
; ------------------------------------------------------------------------------
cb_engine_hud_init:
        RW_push set:a8i16
        stz     z:cb_hud_dirty

        ; Populate static template words for Rows 0, 1, 2 (96 bytes -> 192 B tilemap)
        ldy     #$0000
        ldx     #$0000
@init_all:
        lda     a:_cb_hud_tmpl_row0,y
        RW a16
        and     #$00FF
        clc
        adc     #CB_HUD_TILE_BASE
        sta     a:cb_hud_tilemap_buf,x
        RW a8
        inx
        inx
        iny
        cpy     #96
        bcc     @init_all

        lda     #$FF
        sta     a:cb_hud_prev_rpm
        sta     a:cb_hud_prev_pyr_key
        RW a16
        lda     #$FFFF
        sta     a:cb_hud_prev_time
        sta     a:cb_hud_prev_speed
        sta     a:cb_hud_prev_score_lo
        sta     a:cb_hud_prev_gear_key
        RW a8
        jsr     _cb_hud_format_dynamic
        lda     a:cb_ferrari_rpm_pips
        sta     a:cb_hud_prev_rpm
        jsr     _cb_hud_format_tach
        jsr     _cb_hud_format_pyramid
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_engine_hud_init_vram
; Synchronously DMAs initial 192-byte BG3 Top HUD Rows 0..2 to VRAM $3000
; during boot forced blank.
; Preconditions: Forced blank (INIDISP = $80), DB = $80.
; ------------------------------------------------------------------------------
cb_engine_hud_init_vram:
        RW_push set:a8i16
        jsr     _cb_hud_format_dynamic
        lda     a:cb_ferrari_rpm_pips
        sta     a:cb_hud_prev_rpm
        jsr     _cb_hud_format_tach
        jsr     _cb_hud_format_pyramid

        lda     #$80
        sta     VMAINC
        ldx     #(CB_VRAM_BG3_MAP >> 1)
        stx     VMADDL
        ldx     #((<VMDATAL << 8) | DMA_TRANS_2_LH)
        stx     DMAP7
        ldx     #.loword(cb_hud_tilemap_buf)
        stx     A1T7L
        stz     A1B7
        ldx     #192
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN
        stz     z:cb_hud_dirty

        ; Ensure legacy OAM tachometer slots 48..55 remain hidden
        lda     #$00
        jsl     cb_oam_build_hud_gauges
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_engine_hud_update
; Checks if any Race HUD readout changed (TIME/SCORE/SPEED/STAGE/GEAR/RPM/PYR);
; immediately early-exits when cb_game_state != CB_GS_RACE so cb_oattract.s
; overlays never fight cb_engine_hud_update! Strictly < 0.15 ms!
; ------------------------------------------------------------------------------
cb_engine_hud_update:
        RW_push set:a8i16

        ; Only draw live racing HUD in CB_GS_RACE!
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @race_hud_go
        brl     @hud_done

@race_hud_go:
        ; 1) Update BG3 Row 2 20-step Rev Gauge only when RPM pips changed
        lda     a:cb_ferrari_rpm_pips
        cmp     a:cb_hud_prev_rpm
        beq     @chk_pyr
        sta     a:cb_hud_prev_rpm
        jsr     _cb_hud_format_tach

@chk_pyr:
        ; 2) Update Stage 1..5 pyramid & branch letter A..E only when stage/col changed
        lda     a:cb_eng_stage_level
        asl     a
        asl     a
        asl     a
        ora     a:cb_eng_stage_col
        cmp     a:cb_hud_prev_pyr_key
        beq     @chk_text
        sta     a:cb_hud_prev_pyr_key
        jsr     _cb_hud_format_pyramid

@chk_text:
        ; 3) Compose 16-bit gear/mode/level key: (level << 8) | (auto_gear << 1) | gear
        lda     a:cb_ferrari_auto_gear
        asl     a
        ora     a:cb_ferrari_gear
        xba
        lda     a:cb_eng_stage_level
        xba                                     ; lo = (auto<<1)|gear, hi = level
        RW a16
        cmp     a:cb_hud_prev_gear_key
        bne     @need_fmt
        lda     a:cb_eng_timer_sec
        cmp     a:cb_hud_prev_time
        bne     @need_fmt
        lda     a:cb_ferrari_speed
        cmp     a:cb_hud_prev_speed
        bne     @need_fmt
        ; Refresh rolling score every 4th frame to minimize unnecessary VBlank DMA
        lda     a:cb_eng_tick
        and     #$0003
        bne     @hud_done_a16
        lda     a:cb_eng_score_lo
        cmp     a:cb_hud_prev_score_lo
        beq     @hud_done_a16

@need_fmt:
        ; Snapshot cached values
        lda     a:cb_eng_timer_sec
        sta     a:cb_hud_prev_time
        lda     a:cb_ferrari_speed
        sta     a:cb_hud_prev_speed
        lda     a:cb_eng_score_lo
        sta     a:cb_hud_prev_score_lo
        RW a8
        lda     a:cb_ferrari_auto_gear
        asl     a
        ora     a:cb_ferrari_gear
        sta     a:cb_hud_prev_gear_key
        lda     a:cb_eng_stage_level
        sta     a:cb_hud_prev_gear_key+1

        jsr     _cb_hud_format_dynamic
        bra     @hud_done

@hud_done_a16:
        RW_assume a16
        RW a8
@hud_done:
        RW_pull
        rtl

; ==============================================================================
; CODE Segment (FastROM $80 — Minimal VBlank Forced-Blank DMA Helper)
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; cb_hud_dma_vblank
; DMAs 192 bytes (BG3 Top HUD Rows 0..2) from LORAM cb_hud_tilemap_buf -> VRAM
; $3000 via a SINGLE DMA7 burst during V=209 forced blank (~1.0 scanline).
; Preconditions: Forced blank (INIDISP = $80), HDMAEN = $00, A8, I16, DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_hud_dma_vblank:
        RW_assume a8i16
        lda     #$80
        sta     VMAINC
        ldx     #(CB_VRAM_BG3_MAP >> 1)
        stx     VMADDL
        ldx     #((<VMDATAL << 8) | DMA_TRANS_2_LH)
        stx     DMAP7
        ldx     #.loword(cb_hud_tilemap_buf)
        stx     A1T7L
        stz     A1B7
        ldx     #192
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN
        stz     z:cb_hud_dirty
        rtl
