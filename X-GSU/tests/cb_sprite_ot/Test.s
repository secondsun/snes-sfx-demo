; ==============================================================================
; cb_sprite_ot/Test.s — 65816 Harness Launching GSU in ROM Bank $03 (GSU_PBR=$03)
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"

.import test_start

.segment "CODE"

Main:
        RW_forced a8i16
        dbank   $80

        ; Ensure CPU owns Bank $70 SRAM before test setup
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR
        lda     #$00
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf + 1

cpu_case_setup:
.export cpu_case_setup
        nop
        nop

        ; Select GSU_SCBR matching CannonballSceneDesc::back_buf ($70:0206)
        lda     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        and     #$01
        beq     @scbr0
        lda     #CB_GSU_SCBR_FB1
        bra     @cfg_gsu
@scbr0:
        lda     #CB_GSU_SCBR_FB0

@cfg_gsu:
        sta     GSU_SCBR
        lda     #CB_GSU_PBR
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT
        sta     GSU_ROMBR
        lda     #CB_GSU_CFGR
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR
        sta     GSU_CLSR
        lda     #CB_GSU_SCMR_RUN
        sta     GSU_SCMR

        ; Trigger GSU execution at $03:test_start
        RW a16
        lda     #.loword(test_start)
        sta     GSU_R15
        RW a8

@wait_gsu:
        lda     GSU_SFR
        and     #$20
        bne     @wait_gsu

        ; Mandatory Mesen CE / FX3 bus rule: clear RAN/RON before SRAM inspection
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

cpu_case_stop:
.export cpu_case_stop
        nop
        nop
        jmp     cpu_case_setup
