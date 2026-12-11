; ==============================================================================
; cb_msu1.s — MSU-1 Boot Gate ("S-MSU1" + Track 1 Probe) & Audio Playback Driver
;
; Enforces mandatory MSU-1 + Track 1 presence at boot (halting on BG3
; "MSU-1 REQUIRED" diagnostic alert if absent) and provides looped Track 1..4
; playback + volume control.
; ==============================================================================

.include "cb_ppu_defs.i"

.import cb_hud_show_msu_required

; MSU-1 status & control bitmasks
CB_MSU_STAT_DATA_BUSY   = $80
CB_MSU_STAT_AUDIO_BUSY  = $40
CB_MSU_STAT_AUDIO_REP   = $20
CB_MSU_STAT_AUDIO_PLAY  = $10
CB_MSU_STAT_AUDIO_ERR   = $08

CB_MSU_CTRL_STOP        = $00
CB_MSU_CTRL_PLAY        = $01
CB_MSU_CTRL_PLAY_LOOP   = $03

; ==============================================================================
; ZEROPAGE State
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_msu_detected:        .res 1          ; 1 if S-MSU1 + Track 1 passed, 0 if missing
cb_msu_volume:          .res 1          ; Master MSU-1 volume ($00..$FF)
cb_msu_cur_track:       .res 2          ; Currently playing MSU-1 track ID (0 = none)

; ==============================================================================
; CODE
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; cb_msu1_probe
; Verifies MSU-1 signature ("S-MSU1" at $2002..$2007) and Track 1 existence.
; Out:      A (8-bit) = 1 (Z=0) if MSU-1 + Track 1 OK; A = 0 (Z=1) if missing.
;           z:cb_msu_detected updated.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_msu1_probe:
        RW_push set:a8i16
        stz     z:cb_msu_detected
        stz     z:cb_msu_cur_track
        stz     z:cb_msu_cur_track+1
        lda     #$FF
        sta     z:cb_msu_volume

        ; Check 6-byte ASCII signature "S-MSU1" at $2002..$2007
        ldx     MSU_ID
        cpx     #$2D53                  ; "S-"
        bne     @fail
        ldx     MSU_ID+2
        cpx     #$534D                  ; "MS"
        bne     @fail
        ldx     MSU_ID+4
        cpx     #$3155                  ; "U1"
        bne     @fail

        ; Probe Track 1 presence via MSU_TRACK + MSU_STATUS Audio Error (bit 3)
        ldx     #$0001
        stx     MSU_TRACK
@wait_busy:
        lda     MSU_STATUS
        bit     #CB_MSU_STAT_AUDIO_BUSY
        bne     @wait_busy
        bit     #CB_MSU_STAT_AUDIO_ERR
        bne     @fail

        ; Stop track cleanly after probe
        stz     MSU_CONTROL
        stz     MSU_VOLUME
        lda     #$01
        sta     z:cb_msu_detected
        bra     @done

@fail:
        lda     #$00
@done:
        RW_pull
        cmp     #$00
        rtl

; ------------------------------------------------------------------------------
; cb_msu1_boot_gate
; Mandatory boot check: halts on BG3 "MSU-1 REQUIRED" alert if MSU-1 or Track 1
; is missing. Returns cleanly if MSU-1 + Track 1 are present.
; Preconditions: Forced blank (INIDISP = $80), DB = $80, BG3 font initialized.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_msu1_boot_gate:
        RW_push set:a8i16
        jsl     cb_msu1_probe
        bne     @ok
        jsr     cb_hud_show_msu_required        ; Never returns (CODE -> CODE)
@ok:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_msu1_play_track
; Starts playback of an MSU-1 audio track (1..4).
; In:       X (16-bit) = track ID (e.g. 1 = Magical Sound Shower)
;           A (8-bit)  = MSU_CONTROL flags ($03 = play looped, $01 = play once)
; Out:      A (8-bit)  = 1 (Z=0) if started, 0 (Z=1) if missing / error.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_msu1_play_track:
        RW_push set:a8i16
        pha                             ; Save control flags (1,s)
        lda     z:cb_msu_detected
        beq     @err_pop

        ; Guard against redundant restart if requested track is ALREADY playing
        ; with matching repeat/loop flag (avoids seeking back to 0:00).
        lda     1,s
        bit     #CB_MSU_CTRL_PLAY
        beq     @switch_track
        cpx     z:cb_msu_cur_track
        bne     @switch_track
        lda     MSU_STATUS
        and     #(CB_MSU_STAT_AUDIO_PLAY | CB_MSU_STAT_AUDIO_ERR | CB_MSU_STAT_AUDIO_BUSY)
        cmp     #CB_MSU_STAT_AUDIO_PLAY
        bne     @switch_track
        ; Compare requested repeat bit (ctrl bit 1 -> bit 5) vs MSU_STATUS bit 5
        lda     1,s
        and     #$02
        asl     a
        asl     a
        asl     a
        asl     a                       ; $20 if loop requested, $00 if one-shot
        eor     MSU_STATUS
        and     #CB_MSU_STAT_AUDIO_REP
        bne     @switch_track

        ; Already playing this exact track & loop mode: keep position, refresh volume
        lda     z:cb_msu_volume
        sta     MSU_VOLUME
        pla
        lda     #$01
        bra     @exit

@switch_track:
        ; Stop current playback cleanly before switching tracks
        stz     MSU_CONTROL
        stx     MSU_TRACK
        stx     z:cb_msu_cur_track

@wait_ready:
        lda     MSU_STATUS
        bit     #CB_MSU_STAT_AUDIO_BUSY
        bne     @wait_ready
        bit     #CB_MSU_STAT_AUDIO_ERR
        bne     @err_pop

        lda     z:cb_msu_volume
        sta     MSU_VOLUME
        pla                             ; Restore control flags
        sta     MSU_CONTROL
        lda     #$01
        bra     @exit

@err_pop:
        pla
        stz     MSU_CONTROL
        stz     z:cb_msu_cur_track
        stz     z:cb_msu_cur_track+1
        lda     #$00
@exit:
        RW_pull
        cmp     #$00
        rtl

; ------------------------------------------------------------------------------
; cb_msu1_set_volume
; Updates MSU-1 playback volume ($00 = mute .. $FF = max).
; In:       A (8-bit) = volume
; Clobbers: none
; ------------------------------------------------------------------------------
cb_msu1_set_volume:
        RW_push set:a8
        sta     z:cb_msu_volume
        pha
        lda     z:cb_msu_detected
        beq     @skip
        pla
        sta     MSU_VOLUME
        bra     @done
@skip:
        pla
@done:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_msu1_stop
; Stops MSU-1 audio playback and mutes volume.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_msu1_stop:
        RW_push set:a8
        lda     z:cb_msu_detected
        beq     @done
        stz     MSU_CONTROL
        stz     MSU_VOLUME
        stz     z:cb_msu_cur_track
        stz     z:cb_msu_cur_track+1
@done:
        RW_pull
        rtl
