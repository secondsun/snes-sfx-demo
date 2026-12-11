; ==============================================================================
; cb_obj_mode/Test.s — 65816 Harness for FX3 SCMR = $3D (HT=11 OBJ 4bpp Mode)
;
; Configures:
;   GSU_SCBR = $36 ($70:D800 screen base)
;   GSU_SCMR = $3D (RON=1, RAN=1, HT=11 OBJ mode, MD=01 4bpp)
; Zeroes $70:D800..$70:DFFF before launching GSU at $03:test_start, waits for
; GSU stop, clears GSU_SCMR = $00 for CPU/Mesen SRAM inspection, and hits
; cpu_case_stop.
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"

.import test_start

CB_OBJ_SCBR             = $36           ; $36 * $0400 = $70:D800
CB_OBJ_SCMR_RUN         = $3D           ; RON=1($10) | RAN=1($08) | HT=11($24) | MD=01($01)
CB_OBJ_BUF_LONG         = $70D800       ; 2 KB test window ($70:D800..$70:DFFF)

.segment "CODE"

Main:
        RW_forced a8i16
        dbank   $80

        ; Ensure CPU owns Bank $70 SRAM before clearing OBJ buffer
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

cpu_case_setup:
.export cpu_case_setup
        nop
        nop

        ; Zero $70:D800..$70:DFFF (2 KB) so all unplotted bytes start at $00
        RW a16
        lda     #$0000
        ldx     #$0000
@zero_loop:
        sta     f:CB_OBJ_BUF_LONG,x
        inx
        inx
        cpx     #$0800
        bcc     @zero_loop
        RW a8

        ; Configure FX3 for 4bpp OBJ mode at $70:D800
        lda     #CB_OBJ_SCBR
        sta     GSU_SCBR
        lda     #CB_GSU_PBR
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT
        sta     GSU_ROMBR
        lda     #CB_GSU_CFGR
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR
        sta     GSU_CLSR
        lda     #CB_OBJ_SCMR_RUN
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
