; ==============================================================================
; cb_sprite_proj/Test.s — 65816 Harness + Bank $6F Synthetic CbSpriteDesc Table
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"

.import test_start

; Synthetic Bank $6F CbSpriteDesc directory (16 bytes per entry)
.segment "FX_MASK_6F"
cb_sprite_desc_table:
.export cb_sprite_desc_table
        ; desc 0: Palm (88x167) at $48:$1000
        .word $0048, $1000, 88, 167, 44, 167, 0, 0
        ; desc 1: Start Banner (240x60) at $48:$2000
        .word $0048, $2000, 240, 60, 120, 60, 0, 0
        ; desc 2: Spectator (32x64) at $48:$3000
        .word $0048, $3000, 32, 64, 16, 64, 0, 0
        ; desc 3: Tiny/Invalid (0x0)
        .word $0048, $4000, 0, 0, 0, 0, 0, 0

.segment "CODE"

Main:
        RW_forced a8i16
        dbank   $80

        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR
        lda     #$00
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf + 1

cpu_case_setup:
.export cpu_case_setup
        nop
        nop

        lda     #CB_GSU_SCBR_FB0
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
