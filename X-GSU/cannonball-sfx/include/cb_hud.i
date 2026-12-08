; ==============================================================================
; cb_hud.i — Self-Contained BG3 HUD & "MSU-1 REQUIRED" Boot Alert Screen
;
; Uses raw 2bpp 8x8 glyphs from ../snes_ui/ui_font_tiles.i uploaded to:
;   VRAM $7000..$75FF (tile indices $100..$15F under BG34NBA = $6000)
;   BG3 Tilemap at VRAM $3000 (64x32), priority = 1 (above BG1/BG2/OBJ)
;   CGRAM 24..27 (BG3 Pal 6: HUD) and CGRAM 28..31 (BG3 Pal 7: Alert)
;
; NEVER overwrites CGRAM 16..23 (BG3 Pal 4 & 5 reserved for Road 1).
; ==============================================================================

.ifndef ::__CB_HUD_DEFINED__
::__CB_HUD_DEFINED__ = 1

.include "libSFX.i"
.include "cb_abi.i"

; Pull raw glyph bitmaps from shared X-GSU font (only ui_font_tiles is used)
.include "../snes_ui/ui_font_tiles.i"

; BG3 Tilemap entry helpers (priority=1, tile index biased by CB_BG3_TILE_BIAS=$0100)
.define cb_hud_tile(ch, pal) (.loword(((ch) + CB_BG3_TILE_BIAS) | ((pal) << 10) | $2000))
CB_HUD_BLANK_TILE       = cb_hud_tile(UI_TILE_TRANSPARENT, CB_BG3_PAL_HUD)

; ==============================================================================
; RODATA: BG3 Palettes 6 & 7 + "MSU-1 REQUIRED" Diagnostic Strings
; ==============================================================================
.segment "RODATA"

; 8 words (16 bytes) -> CGRAM 24..31 (BG3 Pal 6 = HUD, Pal 7 = Alert)
cb_hud_palettes:
        ; BG3 Pal 6 (CGRAM 24..27): Top HUD (transparent, dark navy fill, gold accent, white text)
        .word $0000, $1841, $2B5E, $7FFF
        ; BG3 Pal 7 (CGRAM 28..31): Alert box (transparent, deep crimson fill, amber border, bright yellow text)
        .word $0000, $0010, $11DF, $1BFF
cb_hud_palettes_end:

cb_str_msu_title:       .asciiz "MSU-1 REQUIRED"
cb_str_msu_line1:       .asciiz "CANNONBALL OUTRUN FX3"
cb_str_msu_line2:       .asciiz "REQUIRES MSU-1 AUDIO"
cb_str_msu_line3:       .asciiz "MISSING S-MSU1 OR TRACK 1"
cb_str_msu_line4:       .asciiz "PLACE CANNONBALL.MSU AND"
cb_str_msu_line5:       .asciiz "CANNONBALL-1..4.PCM NEXT"
cb_str_msu_line6:       .asciiz "TO ROM AND RESET."

cb_str_phase0_hud:      .asciiz "CANNONBALL FX3 PHASE0 2X1"

; ==============================================================================
; CODE: BG3 Font/Palette Upload & Tilemap Helpers (Call during Forced Blank)
; ==============================================================================
.segment "CODE"

; Uploads 96 2bpp glyphs to VRAM $7000 ($100..$15F) and Pal 6..7 to CGRAM 24..31.
; Preconditions: Forced blank (INIDISP = $80), DB = $80.
; Clobbers: A, X, Y
cb_hud_init_vram:
        RW_push set:a8i16
        VRAM_memcpy  CB_VRAM_BG3_FONT_TILES, ui_font_tiles, (ui_font_tiles_end - ui_font_tiles)
        CGRAM_memcpy CB_CGRAM_BG3_HUD, cb_hud_palettes, (cb_hud_palettes_end - cb_hud_palettes)
        RW_pull
        rts

; Clears the entire 64x32 BG3 tilemap ($3000..$3FFF) to transparent priority-1 tiles ($2100).
; Preconditions: Forced blank, DB = $80.
; Clobbers: A, X, Y
cb_hud_clear_map:
        RW_push set:a8i16
        lda     #$80                    ; Increment VRAM address on VMDATAH write
        sta     VMAINC
        ldx     #(CB_VRAM_BG3_MAP >> 1)
        stx     VMADDL
        ldx     #(64 * 32)
        RW a16
        lda     #CB_HUD_BLANK_TILE
@clr_loop:
        sta     VMDATAL
        dex
        bne     @clr_loop
        RW_pull
        rts

; Writes a null-terminated uppercase ASCII string (from bank $80 RODATA) to BG3 tilemap.
; In:  X = 16-bit address of null-terminated string in Bank $80
;      Y = VRAM word offset within BG3 tilemap (e.g., (row * 32 + col) for left 32x32 page)
;      A (8-bit) = BG3 palette index (CB_BG3_PAL_HUD or CB_BG3_PAL_ALERT)
; Preconditions: Forced blank, DB = $80.
; Clobbers: A, X, Y
cb_hud_puts_vram:
        RW_push set:a8i16
        pha                             ; Save palette index
        lda     #$80
        sta     VMAINC
        RW a16
        tya
        clc
        adc     #(CB_VRAM_BG3_MAP >> 1)
        sta     VMADDL
        ; Compute attribute high-word mask: (pal << 10) | $2000 (priority 1)
        RW a8
        pla
        and     #$07
        asl     a
        asl     a                       ; pal << 2 -> bits 4..2 of high byte (bits 12..10 of word)
        ora     #$20                    ; Priority 1 (bit 13 of word)
        xba
        lda     #$00                    ; Low byte = 0; high byte = attr
        RW a16
        pha                             ; Push attr mask word (1,s)
        RW a8
@str_loop:
        lda     f:$800000,x
        beq     @str_done
        inx
        RW a16
        and     #$00FF
        clc
        adc     #CB_BG3_TILE_BIAS       ; Map ASCII $20..$5F -> $120..$15F
        ora     1,s                     ; Combine with palette + priority 1
        sta     VMDATAL
        RW a8
        bra     @str_loop
@str_done:
        RW a16
        pla                             ; Pop attr mask word
        RW_pull
        rts

; Draws a filled 9-slice bordered box on BG3 left 32x32 page.
; In:  ZPAD+0 = col (0..31), ZPAD+1 = row (0..23), ZPAD+2 = width, ZPAD+3 = height,
;      A (8-bit) = BG3 palette index (6 or 7)
; Preconditions: Forced blank, DB = $80.
cb_hud_draw_box_vram:
        RW_push set:a8i16
        and     #$07
        asl     a
        asl     a
        ora     #$20                    ; High byte: priority 1 + palette
        sta     z:ZPAD+5
        stz     z:ZPAD+4                ; ZPAD+4..5 = attr word
        lda     #$80
        sta     VMAINC

        ; Iterate y = 0 .. height-1
        stz     z:ZPAD+6                ; cur_row_off = 0
@row_loop:
        lda     z:ZPAD+6
        cmp     z:ZPAD+3
        bcc     @row_body
        brl     @box_done
@row_body:

        ; Compute VRAM word address = (CB_VRAM_BG3_MAP >> 1) + (row + cur_row_off) * 32 + col
        clc
        adc     z:ZPAD+1
        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        sta     z:ZPAD+8                ; row_word_off
        RW a8
        lda     z:ZPAD+0
        RW a16
        and     #$00FF
        clc
        adc     z:ZPAD+8
        adc     #(CB_VRAM_BG3_MAP >> 1)
        sta     VMADDL
        RW a8

        ; Pick left/mid/right tile indices for top, middle, or bottom row
        lda     z:ZPAD+6
        bne     @not_top
        lda     #UI_TILE_BOX_TL
        sta     z:ZPAD+10
        lda     #UI_TILE_BOX_T
        sta     z:ZPAD+11
        lda     #UI_TILE_BOX_TR
        sta     z:ZPAD+12
        bra     @emit_row
@not_top:
        inc     a
        cmp     z:ZPAD+3
        bne     @mid_row
        lda     #UI_TILE_BOX_BL
        sta     z:ZPAD+10
        lda     #UI_TILE_BOX_B
        sta     z:ZPAD+11
        lda     #UI_TILE_BOX_BR
        sta     z:ZPAD+12
        bra     @emit_row
@mid_row:
        lda     #UI_TILE_BOX_L
        sta     z:ZPAD+10
        lda     #UI_TILE_SOLID
        sta     z:ZPAD+11
        lda     #UI_TILE_BOX_R
        sta     z:ZPAD+12

@emit_row:
        ; Left border tile
        RW a16
        lda     z:ZPAD+10
        and     #$00FF
        clc
        adc     #CB_BG3_TILE_BIAS
        ora     z:ZPAD+4
        sta     VMDATAL

        ; Interior (width - 2) tiles
        RW a8
        lda     z:ZPAD+2
        sec
        sbc     #2
        beq     @emit_right
        RW a16
        and     #$00FF
        tax
        lda     z:ZPAD+11
        and     #$00FF
        clc
        adc     #CB_BG3_TILE_BIAS
        ora     z:ZPAD+4
@mid_loop:
        sta     VMDATAL
        dex
        bne     @mid_loop

@emit_right:
        RW a16
        lda     z:ZPAD+12
        and     #$00FF
        clc
        adc     #CB_BG3_TILE_BIAS
        ora     z:ZPAD+4
        sta     VMDATAL

        RW a8
        inc     z:ZPAD+6
        brl     @row_loop

@box_done:
        RW_pull
        rts

; Renders the full-screen "MSU-1 REQUIRED" diagnostic halt screen on BG3 and halts.
; Preconditions: Forced blank (INIDISP = $80), DB = $80, BG3 font/palettes initialized.
cb_hud_show_msu_required:
        RW_push set:a8i16
        jsr     cb_hud_clear_map

        ; Dark backdrop behind alert box
        CGRAM_setcolor_rgb 0, 2, 1, 5

        ; Draw bordered alert box centered in active 192-line window (rows 4..18, cols 2..29)
        lda     #2
        sta     z:ZPAD+0
        lda     #4
        sta     z:ZPAD+1
        lda     #28
        sta     z:ZPAD+2
        lda     #15
        sta     z:ZPAD+3
        lda     #CB_BG3_PAL_ALERT
        jsr     cb_hud_draw_box_vram

        ; Write diagnostic text lines
        ldx     #.loword(cb_str_msu_title)
        ldy     #(6 * 32 + 9)
        lda     #CB_BG3_PAL_ALERT
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line1)
        ldy     #(8 * 32 + 5)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line2)
        ldy     #(10 * 32 + 6)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line3)
        ldy     #(12 * 32 + 3)
        lda     #CB_BG3_PAL_ALERT
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line4)
        ldy     #(14 * 32 + 4)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line5)
        ldy     #(15 * 32 + 4)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ldx     #.loword(cb_str_msu_line6)
        ldy     #(16 * 32 + 7)
        lda     #CB_BG3_PAL_HUD
        jsr     cb_hud_puts_vram

        ; Configure Mode 1 (BG3 High) displaying BG3 only at VRAM $3000 / $6000+$100
        lda     #bgmode(BG_MODE_1, BG3_PRIO_HIGH, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(CB_VRAM_BG3_MAP, SC_SIZE_64X32)
        sta     BG3SC
        lda     #CB_BG34NBA_VAL
        sta     BG34NBA
        stz     BG3HOFS
        stz     BG3HOFS
        ; Scroll BG3 vertically by -16 so row 0 sits at scanline 17 (active top)
        lda     #<(-17)
        sta     BG3VOFS
        lda     #>(-17)
        sta     BG3VOFS
        stz     MOSAIC
        stz     HDMAEN
        lda     #tm(OFF, OFF, ON, OFF, OFF)
        sta     TM
        stz     TMW

        ; Turn screen ON and halt
        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     z:SFX_inidisp
        sta     INIDISP
        VBL_on
@halt_loop:
        wai
        bra     @halt_loop
        RW_pull
        rts

.endif ; __CB_HUD_DEFINED__
