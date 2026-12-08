; ==============================================================================
; cb_sprite_blit/Test.s — 65816 Harness (GSU_PBR=$03) & Clean-Room Synthetic
;                         Unpacked FX3 Sprites ($48) + Ferrari 1-Bit Masks ($6F)
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"

.import test_start

.export synth_spr_rows_4x4
.export synth_spr_hgrad_4x2
.export synth_spr_solid6_16x16
.export synth_spr_arch14_16x16
.export synth_spr_stage1_32x32
.export cb_ferrari_mask_table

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

; ==============================================================================
; FX_SPR_48 (Bank $48): Clean-Room Synthetic Unpacked 1B/Texel Sprite Fixtures
; ==============================================================================
.segment "FX_SPR_48"

; 4x4 row-distinct sprite: row 0 = #2, row 1 = #3, row 2 = #4, row 3 = #5
synth_spr_rows_4x4:
        .byte   2, 2, 2, 2
        .byte   3, 3, 3, 3
        .byte   4, 4, 4, 4
        .byte   5, 5, 5, 5

; 4x2 horizontal gradient with transparent texel 0: [0, 7, 8, 12] / [0, 9, 10, 13]
synth_spr_hgrad_4x2:
        .byte   0, 7,  8, 12
        .byte   0, 9, 10, 13

; 16x16 solid color #6 sprite (Far pass backdrop)
synth_spr_solid6_16x16:
        .repeat 256
            .byte 6
        .endrepeat

; 16x16 solid color #14 sprite (Near pass Start Arch foreground pillar)
synth_spr_arch14_16x16:
        .repeat 256
            .byte 14
        .endrepeat

; 32x32 synthetic Stage 1 palm/scenery sprite (~75% opaque, ~25% transparent 0)
synth_spr_stage1_32x32:
        .repeat 32, row_i
            .repeat 8
                .byte 0, ((row_i & 7) + 2), ((row_i & 7) + 3), ((row_i & 7) + 4)
            .endrepeat
        .endrepeat

; ==============================================================================
; FX_MASK_6F (Bank $6F): Clean-Room Synthetic Ferrari 1-Bit Cutout Mask Table
; ==============================================================================
.segment "FX_MASK_6F"

cb_ferrari_mask_table:
        ; Pose 0: Asymmetric 2-byte x 4-GSU-row parity & HFLIP verification mask
        ;         anchor_lx = -4 ($FC), anchor_gy = -2 ($FE) -> $FEFC
        .word   .loword(_synth_fmask_00), 2, 4, $FEFC
        ; Poses 1..11: Realistic 10-byte x 16-GSU-row dilated Ferrari silhouette
        ;              anchor_lx = -19 ($ED), anchor_gy = -8 ($F8) -> $F8ED
        .repeat 11
            .word .loword(_synth_fmask_car_10x16), 10, 16, $F8ED
        .endrepeat

_synth_fmask_00:
        .byte   $AA, $00                ; Row 0: left 4 pairs EVEN (2N) only
        .byte   $55, $00                ; Row 1: left 4 pairs ODD (2N+1) only
        .byte   $FF, $FF                ; Row 2: all 8 pairs solid (even + odd)
        .byte   $00, $FF                ; Row 3: right 4 pairs solid, left clear

_synth_fmask_car_10x16:
        ; Top cabin (4 GSU rows): empty outer margins, solid center cabin
        .repeat 4
            .byte $00, $00, $0F, $FF, $FF, $FF, $FF, $C0, $00, $00
        .endrepeat
        ; Wide fenders & body (10 GSU rows)
        .repeat 10
            .byte $3F, $FF, $FF, $FF, $FF, $FF, $FF, $FF, $FF, $C0
        .endrepeat
        ; Rear tires (2 GSU rows)
        .repeat 2
            .byte $3F, $FC, $00, $00, $00, $00, $00, $3F, $FF, $C0
        .endrepeat
