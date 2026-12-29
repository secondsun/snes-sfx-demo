; SuperFX
; Bad Apple RNC Method 1 bank-boundary & speed test
; Places the 18-byte RNC header + first 14 bytes at $04FFE0 so the stream
; immediately crosses the LoROM bank boundary $04FFFF -> $058000.

.include "libSFX.i"

Main:
        ; Copy GSU code
        memcpy GSU_SRAM, __GSUCODE_LOAD__, __GSUCODE_SIZE__
        ; Copy SNES code
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__
        jml __MAIN_LOOP_RUN__

.SEGMENT "MAIN_LOOP"
        ; Configure GSU
        lda     #$70
        sta     GSU_PBR
        lda     #$10
        sta     GSU_SCBR
        lda     #%00111101 ; 4bpp_obj SuperFX controls ram and rom
        sta     GSU_SCMR
        lda     #%10000000
        sta     GSU_CFGR
        lda     #$01
        sta     GSU_CLSR

        ; Start GSU
        break
        ldx     __GSUCODE_RUN__
        stx     GSU_R15

        ; Turn on screen
        CGRAM_setcolor_rgb 0, 31,7,31

        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     SFX_inidisp
        VBL_on
loops:
:       wai
        bra :-

.segment "GSUDATA4"
        .res $7FE0, $AE
badapple:
.export badapple
  incbin Badapple_b4, "badapple.bin", 0, 32

.segment "GSUDATA5"
  incbin Badapple_b5, "badapple.bin", 32, 32768
.segment "GSUDATA6"
  incbin Badapple_b6, "badapple.bin", 32800, 32768
.segment "GSUDATA7"
  incbin Badapple_b7, "badapple.bin", 65568, 32768
.segment "GSUDATA8"
  incbin Badapple_b8, "badapple.bin", 98336, 32768
.segment "GSUDATA9"
  incbin Badapple_b9, "badapple.bin", 131104, 32768
.segment "GSUDATA10"
  incbin Badapple_b10, "badapple.bin", 163872, 32768
.segment "GSUDATA11"
  incbin Badapple_b11, "badapple.bin", 196640, 32768
.segment "GSUDATA12"
  incbin Badapple_b12, "badapple.bin", 229408, 32768
.segment "GSUDATA13"
  incbin Badapple_b13, "badapple.bin", 262176, 32768
.segment "GSUDATA14"
  incbin Badapple_b14, "badapple.bin", 294944, 32768
.segment "GSUDATA15"
  incbin Badapple_b15, "badapple.bin", 327712, 14436
