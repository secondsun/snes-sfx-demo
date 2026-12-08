; ==============================================================================
; Test.s — 65816 Bank-$03 FX3 Launcher & Clean-Room Synthetic Splines (Bank $85)
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"

.import cb_test_gsu_entry

Main:
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__
        jml     __MAIN_LOOP_RUN__

.segment "MAIN_LOOP"
        RW a8i16
        lda     #$80
        pha
        plb

        ; Ensure CPU owns Bank $70 SRAM before Lua writes CannonballSceneDesc
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR
        nop

test_setup:
.export test_setup
        nop
        nop

        ; Configure FX3 for Bank $03 ROM execution (GSU_PBR = $03)
        lda     #CB_GSU_PBR
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT
        sta     GSU_ROMBR
        lda     #CB_GSU_SCBR_FB0
        sta     GSU_SCBR
        lda     #CB_GSU_CFGR
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR
        sta     GSU_CLSR
        lda     #CB_GSU_SCMR_RUN
        sta     GSU_SCMR

        ; Trigger GSU execution at $03:cb_test_gsu_entry
        ldx     #.loword(cb_test_gsu_entry)
        stx     GSU_R15

@wait_gsu:
        lda     #$20
        bit     GSU_SFR
        bne     @wait_gsu

        ; Mandatory FX3 / Mesen CE bus rule: clear GSU_SCMR = $00 before $70 read!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

test_stop:
.export test_stop
        nop
        jml     test_setup

; ==============================================================================
; Clean-Room Synthetic Road Splines in Bank $85 (ROM5)
; Exercises spline_bank = $85 -> (& $7F) -> LoROM Bank $05 ROMB masking!
; ==============================================================================
.segment "ROM5"
.include "synth_splines.i"
