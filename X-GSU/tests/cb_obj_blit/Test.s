; ==============================================================================
; Test.s — SNES Harness for Pass 2 SuperFX OBJ Vehicle Plotter (cb_obj_blit.i)
;
; Pre-fills OBJ Arena 0 ($70:D800..$70:E1FF) with $AA sentinel, writes a
; CannonballSceneDesc (back_buf=0, obj_veh_count=2, obj_tile_rows=2) and 2
; CbObjVehicleCmd entries at $70:F000 (Vehicle 0: 2x normal scale at (8,0);
; Vehicle 1: 1x1 HFLIP at (16,8)), then launches GSU in SCMR=$3D / SCBR=$36!
; ==============================================================================

.include "libSFX.i"
.include "../../cannonball-sfx/include/cb_abi.i"

.segment "GSUDATA"
; 4x4 unpacked 4bpp sample vehicle sprite in Bank $04 (1 byte/pixel, 0 = transparent)
test_veh_sprite:
.export test_veh_sprite
        .byte $00, $01, $02, $00        ; Row 0: transparent edges + colors 1, 2
        .byte $03, $05, $0A, $0F        ; Row 1: distinct 4bpp bitplanes
        .byte $01, $00, $00, $08        ; Row 2: interior color-0 transparency test
        .byte $04, $06, $09, $0C        ; Row 3: all 4 planes exercised

.segment "CODE"
Main:
        RW_forced a8i16
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; Copy GSU code to $70:0400 (__GSUCODE_RUN__) & SNES WRAM segments
        memcpy  __GSUCODE_RUN__, __GSUCODE_LOAD__, __GSUCODE_SIZE__
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__

        ; 1. Pre-fill OBJ Arena 0 ($70:D800..$70:E1FF = 2,560 B = 5 rows) with $AA
        RW a16
        ldx     #$0000
        lda     #$AAAA
@fill_arena:
        sta     f:CB_OBJ_FB0_LONG,x
        inx
        inx
        cpx     #2560
        bcc     @fill_arena

        ; 2. Populate CannonballSceneDesc at $70:0200
        lda     #CB_CMD_RENDER_OBJ
        sta     f:CB_DESC_LONG + CannonballSceneDesc::cmd
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        lda     #$0002
        sta     f:CB_DESC_LONG + CannonballSceneDesc::obj_veh_count
        lda     #$0002                  ; Clear rows 0..1 ($D800..$DBFF); leave row 2 ($DC00) = $AA!
        sta     f:CB_DESC_LONG + CannonballSceneDesc::obj_tile_rows

        ; 3. Populate Vehicle 0 at $70:F000: Normal 2x scale (4x4 -> 8x8) at (arena_x=8, arena_y=0)
        lda     #8
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::arena_x
        lda     #0
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::arena_y
        lda     #8
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::dst_w
        lda     #8
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::dst_h
        lda     #$0004                  ; GSUDATA Bank $04
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::src_bank
        lda     #.loword(test_veh_sprite)
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::src_addr
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::src_w
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::src_h
        lda     #$0080                  ; 0.5 texel/px (2x horizontal zoom)
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::u_step
        lda     #$0080                  ; 0.5 texel/px (2x vertical zoom)
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::v_step
        lda     #CB_SPR_FLAG_ENABLED
        sta     f:CB_OBJ_QUEUE_LONG + CbObjVehicleCmd::flags

        ; 4. Populate Vehicle 1 at $70:F020: HFLIP 1x1 scale (4x4 -> 4x4) at (arena_x=16, arena_y=8)
        lda     #16
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::arena_x
        lda     #8
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::arena_y
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::dst_w
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::dst_h
        lda     #$0004
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::src_bank
        lda     #.loword(test_veh_sprite)
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::src_addr
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::src_w
        lda     #4
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::src_h
        lda     #$0100
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::u_step
        lda     #$0100
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::v_step
        lda     #(CB_SPR_FLAG_ENABLED | CB_SPR_FLAG_HFLIP)
        sta     f:CB_OBJ_QUEUE_LONG + 32 + CbObjVehicleCmd::flags

        RW a8
        jml     __MAIN_LOOP_RUN__

.segment "MAIN_LOOP"
        RW_forced a8i16
        ; Configure GSU for Pass 2 OBJ Mode (SCMR=$3D, SCBR=$36 -> $70:D800)
        lda     #$70
        sta     GSU_PBR
        lda     #CB_GSU_SCBR_OBJ0       ; $36 ($70:D800)
        sta     GSU_SCBR
        lda     #CB_GSU_SCMR_OBJ        ; $3D (RON=1, RAN=1, HT=OBJ, 4bpp)
        sta     GSU_SCMR
        lda     #CB_GSU_CFGR            ; $A0 (IRQ mask + fast multiply)
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR            ; $01 (21.47 MHz)
        sta     GSU_CLSR

        ; Launch GSU at __GSUCODE_RUN__ ($70:0400)
        ldx     #.loword(__GSUCODE_RUN__)
        stx     GSU_R15

:       wai
        bra     :-
