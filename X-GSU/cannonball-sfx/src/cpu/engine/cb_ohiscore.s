; ==============================================================================
; cb_ohiscore.s — Persistent $71:FF80 Battery SRAM High-Score Table & Name Entry
;
; Implements:
;   - 20-entry BEST OUTRUNNERS table in WRAM (160 B: 20 x 8 B)
;   - 128-byte persistent SRAM block at $71:FF80..$71:FFFF (CB_HISCORE_LONG):
;       * 8 B header: CB_HISCORE_MAGIC_LO ($4243 "CB"), CB_HISCORE_MAGIC_HI
;         ($524F "OR"), version ($0001), 16-bit XOR checksum ($A55A)
;       * Top 15 x 8 B entries (120 B): score_lo(2), score_hi(2), init[3], stage(1)
;   - Always clears GSU_SCMR = CB_GSU_SCMR_CPU ($00) before Bank $71 access!
;   - Authentic OutRun factory default scores on cold boot / invalid checksum
;   - 32-bit descending score insertion & 3-initial Name Entry ("A..Z 0..9 . ")
;   - Plays MSU-1 Track 4 ("Last Wave") via cb_hook_audio_play_music on entry
;   - All runtime state resides in LORAM (zero ZPAGE usage).
; ==============================================================================

.include "cb_gameplay_defs.i"

CB_HS_ALPHA_LEN         = 38            ; "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789. "
CB_HS_TABLE_BYTES       = (CB_HS_MAX_ENTRIES * CB_HS_ENTRY_SIZE)   ; 160 bytes (20 entries in WRAM)
CB_HS_SRAM_BYTES        = (CB_HS_SRAM_ENTRIES * CB_HS_ENTRY_SIZE)  ; 120 bytes (top 15 in $71:FF88..$71:FFFF)

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_hs_table_ram:        .res CB_HS_TABLE_BYTES  ; 160 B WRAM 20-entry BEST OUTRUNNERS table
cb_hs_state:            .res 2                  ; CB_HS_ST_* (0..3)
cb_hs_rank:             .res 2                  ; Inserted rank (0..19, or $FFFF if none)
cb_hs_cur_init:         .res 2                  ; Active initial slot (0, 1, 2)
cb_hs_char_idx:         .res 2                  ; Active alphabet index (0..37)
cb_hs_timer:            .res 2                  ; Frame countdown (1800 = 30s entry)
cb_hs_valid_flag:       .res 2                  ; 1 if SRAM loaded valid, 0 if cold-initialized
cb_hs_rep_timer:        .res 2                  ; D-pad auto-repeat timer
cb_hs_tmp:              .res 2
cb_hs_checksum:         .res 2

; ==============================================================================
; RODATA (Bank $80 FastROM): Alphabet & Factory Default OutRun Scores
; ==============================================================================
.segment "RODATA"

_cb_hs_alphabet:
        .byte "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789. "

; 20 authentic OutRun factory default entries (8 bytes each = 160 bytes)
_cb_hs_factory_defaults:
        ; #1: 5,000,000 ($004C4B40) "YU " Stage 14 (Goal A)
        .word $4B40, $004C
        .byte "YU ", $0E
        ; #2: 4,000,000 ($003D0900) "MIY" Stage 13 (Goal B)
        .word $0900, $003D
        .byte "MIY", $0D
        ; #3: 3,200,000 ($0030D400) "Y.S" Stage 12 (Goal C)
        .word $D400, $0030
        .byte "Y.S", $0C
        ; #4: 2,500,000 ($002625A0) "M.K" Stage 11 (Goal D)
        .word $25A0, $0026
        .byte "M.K", $0B
        ; #5: 2,000,000 ($001E8480) "H.I" Stage 10 (Goal E)
        .word $8480, $001E
        .byte "H.I", $0A
        ; #6: 1,500,000 ($0016E360) "K.T" Stage 9
        .word $E360, $0016
        .byte "K.T", $09
        ; #7: 1,200,000 ($00124F80) "S.N" Stage 8
        .word $4F80, $0012
        .byte "S.N", $08
        ; #8: 1,000,000 ($000F4240) "T.K" Stage 7
        .word $4240, $000F
        .byte "T.K", $07
        ; #9:   850,000 ($000CF850) "A.M" Stage 6
        .word $F850, $000C
        .byte "A.M", $06
        ; #10:  700,000 ($000AAE60) "R.S" Stage 5
        .word $AE60, $000A
        .byte "R.S", $05
        ; #11:  550,000 ($00086470) "N.O" Stage 4
        .word $6470, $0008
        .byte "N.O", $04
        ; #12:  450,000 ($0006DDD0) "F.H" Stage 3
        .word $DDD0, $0006
        .byte "F.H", $03
        ; #13:  350,000 ($00055730) "C.W" Stage 2
        .word $5730, $0005
        .byte "C.W", $02
        ; #14:  250,000 ($0003D090) "SFX" Stage 1
        .word $D090, $0003
        .byte "SFX", $01
        ; #15:  200,000 ($00030D40) "FX3" Stage 1
        .word $0D40, $0003
        .byte "FX3", $01
        ; #16:  150,000 ($000249F0) "O.R" Stage 0
        .word $49F0, $0002
        .byte "O.R", $00
        ; #17:  120,000 ($0001D4C0) "SEG" Stage 0
        .word $D4C0, $0001
        .byte "SEG", $00
        ; #18:  100,000 ($000186A0) "AM2" Stage 0
        .word $86A0, $0001
        .byte "AM2", $00
        ; #19:   75,000 ($000124F8) "JPN" Stage 0
        .word $24F8, $0001
        .byte "JPN", $00
        ; #20:   50,000 ($0000C350) "USA" Stage 0
        .word $C350, $0000
        .byte "USA", $00

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; _cb_hs_calc_ram_checksum (internal, ROM2 — A16, I16, DB=$80)
; Computes 16-bit additive word checksum of the persisted top 15 entries
; (CB_HS_SRAM_BYTES = 120 B = 60 words) XOR $A55A.
; Out: A (16-bit) = checksum.
; ------------------------------------------------------------------------------
_cb_hs_calc_ram_checksum:
        RW_assume a16i16
        lda     #$0000
        ldx     #$0000
@sum_loop:
        clc
        adc     a:cb_hs_table_ram,x
        inx
        inx
        cpx     #CB_HS_SRAM_BYTES
        bcc     @sum_loop
        eor     #CB_HS_CHECKSUM_XOR
        rts

; Reset libSFX static width tracker after internal a16i16 helper above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_ohiscore_load_defaults
; Loads authentic OutRun factory default scores into cb_hs_table_ram.
; Preconditions: DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_ohiscore_load_defaults:
        RW_push set:a8i16
        RW a16
        ldx     #$0000
@def_loop:
        lda     a:_cb_hs_factory_defaults,x
        sta     a:cb_hs_table_ram,x
        inx
        inx
        cpx     #CB_HS_TABLE_BYTES
        bcc     @def_loop
        RW a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_save_sram
; Writes header (magic + version + checksum) and 120-byte cb_hs_table_ram to
; persistent battery SRAM at $71:FF80..$71:FFFF.
; Enforces GSU_SCMR = CB_GSU_SCMR_CPU ($00) before Bank $71 access!
; Preconditions: GSU idle, DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_ohiscore_save_sram:
        RW_push set:a8i16
        ; Mandatory FX3 / Mesen CE bus rule: clear GSU_SCMR = $00 before $71 access
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW a16
        jsr     _cb_hs_calc_ram_checksum
        sta     a:cb_hs_checksum

        ; Write 8-byte header at $71:FF80..$71:FF87
        lda     #CB_HISCORE_MAGIC_LO
        sta     f:CB_HISCORE_LONG + 0
        lda     #CB_HISCORE_MAGIC_HI
        sta     f:CB_HISCORE_LONG + 2
        lda     #CB_HS_VERSION
        sta     f:CB_HISCORE_LONG + 4
        lda     a:cb_hs_checksum
        sta     f:CB_HISCORE_LONG + 6

        ; Write top 15 entries (120 B) to $71:FF88..$71:FFFF (exact 128 B SRAM block)
        ldx     #$0000
@wr_loop:
        lda     a:cb_hs_table_ram,x
        sta     f:CB_HISCORE_LONG + CB_HS_HDR_SIZE,x
        inx
        inx
        cpx     #CB_HS_SRAM_BYTES
        bcc     @wr_loop

        RW a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_init_sram
; Validates $71:FF80..$71:FFFF magic + checksum at boot. If valid, loads SRAM
; into cb_hs_table_ram (cb_hs_valid_flag = 1). Otherwise loads factory defaults
; and commits them to $71:FF80..$71:FFFF (cb_hs_valid_flag = 0).
; Preconditions: GSU idle, DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_ohiscore_init_sram:
        RW_push set:a8i16
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW a16
        stz     a:cb_hs_state
        lda     #$FFFF
        sta     a:cb_hs_rank
        stz     a:cb_hs_cur_init
        stz     a:cb_hs_char_idx
        stz     a:cb_hs_timer
        stz     a:cb_hs_rep_timer
        stz     a:cb_hs_valid_flag

        ; Seed all 20 WRAM entries with factory defaults first so #16..#20 are always valid
        RW a8
        jsl     cb_ohiscore_load_defaults
        RW a16

        ; Verify magic & version at $71:FF80..$71:FF85
        lda     f:CB_HISCORE_LONG + 0
        cmp     #CB_HISCORE_MAGIC_LO
        bne     @cold_boot
        lda     f:CB_HISCORE_LONG + 2
        cmp     #CB_HISCORE_MAGIC_HI
        bne     @cold_boot
        lda     f:CB_HISCORE_LONG + 4
        cmp     #CB_HS_VERSION
        bne     @cold_boot

        ; Copy top 15 entries (120 B) from $71:FF88 -> cb_hs_table_ram and validate checksum
        ldx     #$0000
@rd_loop:
        lda     f:CB_HISCORE_LONG + CB_HS_HDR_SIZE,x
        sta     a:cb_hs_table_ram,x
        inx
        inx
        cpx     #CB_HS_SRAM_BYTES
        bcc     @rd_loop

        jsr     _cb_hs_calc_ram_checksum
        cmp     f:CB_HISCORE_LONG + 6
        bne     @cold_boot

        ; Valid persistent SRAM!
        lda     #$0001
        sta     a:cb_hs_valid_flag
        RW a8
        bra     @init_done

@cold_boot:
        RW_assume a16
        RW a8
        jsl     cb_ohiscore_load_defaults
        jsl     cb_ohiscore_save_sram

@init_done:
        RW_assume a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_get_top_score
; Returns #1 high score from cb_hs_table_ram[0].
; Out: X (16-bit) = score_lo, Y (16-bit) = score_hi.
; ------------------------------------------------------------------------------
cb_ohiscore_get_top_score:
        RW_push set:a8i16
        ldx     a:cb_hs_table_ram + CB_HS_OFF_SCORE_LO
        ldy     a:cb_hs_table_ram + CB_HS_OFF_SCORE_HI
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_check_qualifies
; Checks if current 32-bit (cb_eng_score_hi:cb_eng_score_lo) beats any of the
; 15 entries in cb_hs_table_ram.
; Out: A (8-bit) = rank (0..14) and Carry = 1 if qualified;
;      A (8-bit) = $FF and Carry = 0 if not qualified.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ohiscore_check_qualifies:
        RW_push set:a8i16
        RW a16
        ldx     #$0000                          ; byte offset = rank * 8
        ldy     #$0000                          ; rank = 0..14
@cmp_loop:
        lda     a:cb_eng_score_hi
        cmp     a:cb_hs_table_ram + CB_HS_OFF_SCORE_HI,x
        bcc     @next_entry                     ; player_hi < entry_hi
        bne     @qualified                      ; player_hi > entry_hi
        lda     a:cb_eng_score_lo
        cmp     a:cb_hs_table_ram + CB_HS_OFF_SCORE_LO,x
        bcs     @qualified                      ; player_lo >= entry_lo
@next_entry:
        txa
        clc
        adc     #CB_HS_ENTRY_SIZE
        tax
        iny
        cpy     #CB_HS_MAX_ENTRIES
        bcc     @cmp_loop

        ; Not qualified
        RW a8
        lda     #$FF
        bra     @chk_exit

@qualified:
        RW_assume a16
        tya                                     ; A = rank (0..14)
        RW a8

@chk_exit:
        RW_pull
        cmp     #$FF
        beq     @ret_nc
        sec
        rtl
@ret_nc:
        clc
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_begin_entry
; Starts the High Score / Name Entry sequence:
;   - Plays MSU-1 Track 4 ("Last Wave") looped + Wave SFX
;   - Inserts current score into cb_hs_table_ram if qualified (shifting lower
;     ranks down), initializes "AAA", and enters CB_HS_ST_ENTER (30s timer)
;   - Otherwise enters CB_HS_ST_SHOW (3s display)
; Preconditions: DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ohiscore_begin_entry:
        RW_push set:a8i16

        ; Play Track 4 ("Last Wave") looped via audio/MSU-1 hook
        ldx     #$0004
        lda     #$03                            ; Play + Repeat Loop
        jsl     cb_hook_audio_play_music
        lda     #CB_SFX_WAVE
        jsl     cb_hook_audio_play_sfx

        jsl     cb_ohiscore_check_qualifies
        bcc     @not_qualified

        ; Qualified at rank A (0..14)!
        RW a16
        and     #$00FF
        sta     a:cb_hs_rank

        ; Shift entries [rank..13] down to [rank+1..14] (from bottom up)
        ldy     #(CB_HS_MAX_ENTRIES - 1)
@shift_loop:
        cpy     a:cb_hs_rank
        beq     @insert_here
        bcc     @insert_here
        ; dst_off = Y * 8, src_off = (Y - 1) * 8
        tya
        asl     a
        asl     a
        asl     a
        tax                                     ; X = dst_off
        lda     a:cb_hs_table_ram - CB_HS_ENTRY_SIZE + 0,x
        sta     a:cb_hs_table_ram + 0,x
        lda     a:cb_hs_table_ram - CB_HS_ENTRY_SIZE + 2,x
        sta     a:cb_hs_table_ram + 2,x
        lda     a:cb_hs_table_ram - CB_HS_ENTRY_SIZE + 4,x
        sta     a:cb_hs_table_ram + 4,x
        lda     a:cb_hs_table_ram - CB_HS_ENTRY_SIZE + 6,x
        sta     a:cb_hs_table_ram + 6,x
        dey
        bra     @shift_loop

@insert_here:
        lda     a:cb_hs_rank
        asl     a
        asl     a
        asl     a
        tax
        lda     a:cb_eng_score_lo
        sta     a:cb_hs_table_ram + CB_HS_OFF_SCORE_LO,x
        lda     a:cb_eng_score_hi
        sta     a:cb_hs_table_ram + CB_HS_OFF_SCORE_HI,x
        RW a8
        lda     #'A'
        sta     a:cb_hs_table_ram + CB_HS_OFF_INIT0,x
        sta     a:cb_hs_table_ram + CB_HS_OFF_INIT1,x
        sta     a:cb_hs_table_ram + CB_HS_OFF_INIT2,x
        lda     a:cb_eng_stage
        and     #$0F
        sta     a:cb_hs_table_ram + CB_HS_OFF_STAGE,x

        RW a16
        stz     a:cb_hs_cur_init
        stz     a:cb_hs_char_idx
        stz     a:cb_hs_rep_timer
        lda     #1800                           ; 30 seconds at 60 Hz
        sta     a:cb_hs_timer
        lda     #CB_HS_ST_ENTER
        sta     a:cb_hs_state
        RW a8
        bra     @begin_done

@not_qualified:
        RW_assume a8
        RW a16
        lda     #$FFFF
        sta     a:cb_hs_rank
        lda     #180                            ; 3 seconds display
        sta     a:cb_hs_timer
        lda     #CB_HS_ST_SHOW
        sta     a:cb_hs_state
        RW a8

@begin_done:
        RW_assume a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ohiscore_tick
; Steps 3-initial Name Entry & High-Score Display at 60 Hz.
; Out: A (8-bit) = current cb_hs_state (CB_HS_ST_DONE when finished).
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ohiscore_tick:
        RW_push set:a8i16
        RW a16
        lda     a:cb_hs_state
        cmp     #CB_HS_ST_ENTER
        beq     @st_enter
        cmp     #CB_HS_ST_SHOW
        beq     @st_show_br
        brl     @tick_ret

@st_show_br:
        brl     @st_show

        ; ----------------------------------------------------------------------
        ; CB_HS_ST_ENTER: 3-Initial Entry (Left/Right cycle, B/Start confirm, A/Y back)
        ; ----------------------------------------------------------------------
@st_enter:
        ; Countdown 30s entry timer
        lda     a:cb_hs_timer
        beq     @commit_and_show
        dec     a:cb_hs_timer
        beq     @commit_and_show

        ; Check Backspace (A or Y)
        lda     a:cb_att_joy_edge
        bit     #(JOY_A | JOY_Y)
        beq     @chk_confirm
        lda     a:cb_hs_cur_init
        beq     @chk_confirm
        dec     a:cb_hs_cur_init
        RW a8
        lda     #CB_SFX_UI_TICK
        jsl     cb_hook_audio_play_sfx
        RW a16
        brl     @write_active_char

@chk_confirm:
        ; Check Confirm (B or Start)
        lda     a:cb_att_joy_edge
        bit     #(JOY_B | JOY_START)
        beq     @chk_lr
        RW a8
        lda     #CB_SFX_UI_CONFIRM
        jsl     cb_hook_audio_play_sfx
        RW a16
        inc     a:cb_hs_cur_init
        lda     a:cb_hs_cur_init
        cmp     #3
        bcc     @write_active_char

@commit_and_show:
        RW a8
        jsl     cb_ohiscore_save_sram           ; Persist to $71:FF80..$71:FFFF!
        lda     #CB_SFX_VOICE_CONGRATS
        jsl     cb_hook_audio_play_sfx
        RW a16
        lda     #180                            ; Show saved table for 3 seconds
        sta     a:cb_hs_timer
        lda     #CB_HS_ST_SHOW
        sta     a:cb_hs_state
        brl     @tick_ret

@chk_lr:
        ; Handle Left/Right with smooth 10-frame auto-repeat
        lda     a:cb_att_joy_edge
        bit     #(JOY_LEFT | JOY_RIGHT)
        bne     @do_lr_step
        lda     z:SFX_joy1cont
        bit     #(JOY_LEFT | JOY_RIGHT)
        beq     @reset_rep
        dec     a:cb_hs_rep_timer
        bne     @write_active_char
        lda     #8
        sta     a:cb_hs_rep_timer
        bra     @do_lr_apply
@reset_rep:
        lda     #14
        sta     a:cb_hs_rep_timer
        bra     @write_active_char

@do_lr_step:
        lda     #14
        sta     a:cb_hs_rep_timer
@do_lr_apply:
        lda     z:SFX_joy1cont
        bit     #JOY_RIGHT
        bne     @step_right
        ; Step Left (wrap 0 -> CB_HS_ALPHA_LEN - 1)
        lda     a:cb_hs_char_idx
        bne     @dec_char
        lda     #CB_HS_ALPHA_LEN
@dec_char:
        dec     a
        sta     a:cb_hs_char_idx
        bra     @play_tick
@step_right:
        lda     a:cb_hs_char_idx
        inc     a
        cmp     #CB_HS_ALPHA_LEN
        bcc     @st_char
        lda     #$0000
@st_char:
        sta     a:cb_hs_char_idx
@play_tick:
        RW a8
        lda     #CB_SFX_UI_TICK
        jsl     cb_hook_audio_play_sfx
        RW a16

@write_active_char:
        ; Store _cb_hs_alphabet[cb_hs_char_idx] into cb_hs_table_ram[rank].init[cur_init]
        lda     a:cb_hs_rank
        bmi     @tick_ret
        asl     a
        asl     a
        asl     a
        clc
        adc     #CB_HS_OFF_INIT0
        adc     a:cb_hs_cur_init
        tay                                     ; Y = destination offset in cb_hs_table_ram
        ldx     a:cb_hs_char_idx
        RW a8
        lda     a:_cb_hs_alphabet,x
        sta     a:cb_hs_table_ram,y
        RW a16
        bra     @tick_ret

        ; ----------------------------------------------------------------------
        ; CB_HS_ST_SHOW: Display saved rank & allow early exit on Start/B
        ; ----------------------------------------------------------------------
@st_show:
        RW_assume a16
        lda     a:cb_hs_timer
        beq     @mark_done
        dec     a:cb_hs_timer
        beq     @mark_done
        cmp     #150                            ; Allow skip after 0.5s
        bcs     @tick_ret
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B)
        beq     @tick_ret
@mark_done:
        lda     #CB_HS_ST_DONE
        sta     a:cb_hs_state

@tick_ret:
        RW_assume a16
        RW a8
        lda     a:cb_hs_state
        RW_pull
        rtl
