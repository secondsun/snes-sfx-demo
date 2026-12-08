; ==============================================================================
; cb_ppu_stub_assets.s — Standalone Procedural Fallback Assets (Swarm 1 PPU Demo)
;
; Gated by `.ifndef CB_HAS_GEN_ASSETS`: completely disabled when gen/cb_assets_rom.s
; from @rom-extract is present in the build.
;
; Strictly conforms to the locked Swarm 1 asset ABI (board #4 / #6 / #7):
;   - 15 Stage palettes (BG1, BG2, RGB-matched BG3 Road 1, CH3 Backdrop)
;   - BG2 coastal skybox (tiles 0..127 -> $8000, 64x8 map -> $E000/$E800)
;   - BG2 sloped 4bpp Road 0 trapezoid (tiles 128..383 -> $9000, 64x64 map -> $E000)
;   - BG3 sloped 2bpp Road 1 trapezoid (tiles $160..$1FF -> $7600, 64x32 map -> $3000)
;   - Red Ferrari Testarossa OAM CHR (12 poses <= 1024 B) + metasprites (Prio 2)
;   - Persistent OAM smoke/spray ($80..$9F) & bottom HUD gauge pips ($C0..$C1)
; ==============================================================================

.ifndef CB_HAS_GEN_ASSETS

.include "cb_ppu_defs.i"

; ==============================================================================
; Macro Helpers for Procedural 2bpp & 4bpp SNES Tile Encoding
; ==============================================================================

; Emit 2 bytes (bp0, bp1) for one 8-pixel row from 8 color indices (0..3)
.macro _cb_2bpp_row p0, p1, p2, p3, p4, p5, p6, p7
        .byte ((((p0)&1)<<7)|(((p1)&1)<<6)|(((p2)&1)<<5)|(((p3)&1)<<4)|(((p4)&1)<<3)|(((p5)&1)<<2)|(((p6)&1)<<1)|((p7)&1))
        .byte (((((p0)>>1)&1)<<7)|((((p1)>>1)&1)<<6)|((((p2)>>1)&1)<<5)|((((p3)>>1)&1)<<4)|((((p4)>>1)&1)<<3)|((((p5)>>1)&1)<<2)|((((p6)>>1)&1)<<1)|(((p7)>>1)&1))
.endmac

; Emit 2 bytes (bp2, bp3) for one 8-pixel row from 8 color indices (0..15)
.macro _cb_4bpp_hi_row p0, p1, p2, p3, p4, p5, p6, p7
        .byte (((((p0)>>2)&1)<<7)|((((p1)>>2)&1)<<6)|((((p2)>>2)&1)<<5)|((((p3)>>2)&1)<<4)|((((p4)>>2)&1)<<3)|((((p5)>>2)&1)<<2)|((((p6)>>2)&1)<<1)|(((p7)>>2)&1))
        .byte (((((p0)>>3)&1)<<7)|((((p1)>>3)&1)<<6)|((((p2)>>3)&1)<<5)|((((p3)>>3)&1)<<4)|((((p4)>>3)&1)<<3)|((((p5)>>3)&1)<<2)|((((p6)>>3)&1)<<1)|(((p7)>>3)&1))
.endmac

; Emit a solid 4bpp 8x8 tile filled with color c (0..15)
.macro _cb_4bpp_solid c
        .repeat 8
            .if ((c) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
            .if (((c) >> 1) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
        .endrepeat
        .repeat 8
            .if (((c) >> 2) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
            .if (((c) >> 3) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
        .endrepeat
.endmac

; Emit a solid 2bpp 8x8 tile filled with color c (0..3)
.macro _cb_2bpp_solid c
        .repeat 8
            .if ((c) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
            .if (((c) >> 1) & 1)
                .byte $FF
            .else
                .byte $00
            .endif
        .endrepeat
.endmac

; Emit one 4bpp left-edge sloped road tile starting at edge_x (0..7) at row 0,
; sloping left by ~3 px across 8 rows; 3-px wide curb (color 2) + asphalt (color 1)
.macro _cb_road0_left_tile start_x
        ; Bitplanes 0 & 1 (colors 0, 1, 2 only -> bp2/bp3 are all 0!)
        .repeat 8, r_i
            _cur_ex .set ((start_x) - (((r_i) * 3) / 8))
            _bp0 .set 0
            _bp1 .set 0
            .repeat 8, x_i
                .if x_i >= _cur_ex
                    .if x_i < (_cur_ex + 3)
                        ; Curb = color 2 (bp1=1, bp0=0)
                        _bp1 .set _bp1 | (1 << (7 - x_i))
                    .else
                        ; Asphalt = color 1 (bp1=0, bp0=1)
                        _bp0 .set _bp0 | (1 << (7 - x_i))
                    .endif
                .endif
            .endrepeat
            .byte _bp0, _bp1
        .endrepeat
        .res 16, $00
.endmac

; Emit one 4bpp right-edge sloped road tile ending at edge_x (0..7) at row 0,
; sloping right by ~3 px across 8 rows; asphalt (color 1) + 3-px curb (color 2)
.macro _cb_road0_right_tile start_x
        .repeat 8, r_i
            _cur_ex .set ((start_x) + (((r_i) * 3) / 8))
            _bp0 .set 0
            _bp1 .set 0
            .repeat 8, x_i
                .if x_i <= _cur_ex
                    .if x_i > (_cur_ex - 3)
                        ; Curb = color 2 (bp1=1, bp0=0)
                        _bp1 .set _bp1 | (1 << (7 - x_i))
                    .else
                        ; Asphalt = color 1 (bp1=0, bp0=1)
                        _bp0 .set _bp0 | (1 << (7 - x_i))
                    .endif
                .endif
            .endrepeat
            .byte _bp0, _bp1
        .endrepeat
        .res 16, $00
.endmac

; Emit one 2bpp left-edge sloped Road 1 tile (112 rows -> slope ~6 px per 8-row tile)
.macro _cb_road1_left_tile start_x
        .repeat 8, r_i
            _cur_ex .set ((start_x) - (((r_i) * 6) / 8))
            _bp0 .set 0
            _bp1 .set 0
            .repeat 8, x_i
                .if x_i >= _cur_ex
                    .if x_i < (_cur_ex + 3)
                        _bp1 .set _bp1 | (1 << (7 - x_i))
                    .else
                        _bp0 .set _bp0 | (1 << (7 - x_i))
                    .endif
                .endif
            .endrepeat
            .byte _bp0, _bp1
        .endrepeat
.endmac

; Emit one 2bpp right-edge sloped Road 1 tile (slope ~6 px per 8-row tile)
.macro _cb_road1_right_tile start_x
        .repeat 8, r_i
            _cur_ex .set ((start_x) + (((r_i) * 6) / 8))
            _bp0 .set 0
            _bp1 .set 0
            .repeat 8, x_i
                .if x_i <= _cur_ex
                    .if x_i > (_cur_ex - 3)
                        _bp1 .set _bp1 | (1 << (7 - x_i))
                    .else
                        _bp0 .set _bp0 | (1 << (7 - x_i))
                    .endif
                .endif
            .endrepeat
            .byte _bp0, _bp1
        .endrepeat
.endmac

; Emit 4bpp tile with asphalt (1) + 2-px white dashed lane stripe (3) at cols 3..4
.macro _cb_road0_lane_tile
        .repeat 8
            .byte $FF, $18                      ; bp0=all 1, bp1=cols 3..4 -> color 3!
        .endrepeat
        .res 16, $00
.endmac

; Emit 2bpp tile with asphalt (1) + 2-px white dashed lane stripe (3) at cols 3..4
.macro _cb_road1_lane_tile
        .repeat 8
            .byte $FF, $18
        .endrepeat
.endmac

; ==============================================================================
; SNES_F0: 15 Stage Palettes, Backdrops & Skybox Descriptors / Tiles / Maps
; ==============================================================================
.segment "SNES_F0"

; --- 1. BG1 Unified 15-Color World Sprite Palettes (15 * 32 B -> CGRAM 0..15) ---
cb_stage_bg1_pals:
        ; Stage 0 (Coconut Beach): vivid palms, white/blue billboard, red safety test color 4
        .word $0000
        .word rgb( 4,  8,  3), rgb( 6, 16,  5), rgb(10, 24,  7) ; 1..3: palm greens
        .word rgb(31,  2,  2), rgb(26, 15,  5), rgb(31, 26,  6) ; 4: red (margin test), 5..6: trunk/gold
        .word rgb(18, 10,  4), rgb( 4, 14, 28), rgb(10, 22, 31) ; 7: dark bark, 8..9: sign blues
        .word rgb( 4, 28, 12), rgb( 6, 28, 30), rgb(18, 18, 20) ; 10..12: accents/metal
        .word rgb(30,  6, 26), rgb(31, 30,  6), rgb(31, 31, 31) ; 13..15: magenta/yellow/white
        ; Stage 1 (Devil's Canyon Sunset): warm amber/bronze foliage & sunset tones
        .word $0000
        .word rgb( 8,  4,  2), rgb(16,  8,  3), rgb(24, 14,  5)
        .word rgb(31,  2,  2), rgb(28, 18,  6), rgb(31, 28, 10)
        .word rgb(14,  6,  4), rgb(18,  8, 22), rgb(26, 14, 28)
        .word rgb(24, 20,  6), rgb(30, 18, 12), rgb(20, 16, 14)
        .word rgb(31, 10, 18), rgb(31, 26,  8), rgb(31, 31, 28)
        ; Stages 2..14: alternate between coastal and sunset palettes
        .repeat 13, st_i
            .if ((st_i) & 1) = 0
                .word $0000, rgb(4,8,3), rgb(6,16,5), rgb(10,24,7)
                .word rgb(31,2,2), rgb(26,15,5), rgb(31,26,6), rgb(18,10,4)
                .word rgb(4,14,28), rgb(10,22,31), rgb(4,28,12), rgb(6,28,30)
                .word rgb(18,18,20), rgb(30,6,26), rgb(31,30,6), rgb(31,31,31)
            .else
                .word $0000, rgb(8,4,2), rgb(16,8,3), rgb(24,14,5)
                .word rgb(31,2,2), rgb(28,18,6), rgb(31,28,10), rgb(14,6,4)
                .word rgb(18,8,22), rgb(26,14,28), rgb(24,20,6), rgb(30,18,12)
                .word rgb(20,16,14), rgb(31,10,18), rgb(31,26,8), rgb(31,31,28)
            .endif
        .endrepeat

; --- 2. BG2 Stage Palettes (15 * 192 B -> CGRAM 32..127: Pal 2..7) ---
; Pal 2 = Road 0 Light, Pal 3 = Road 0 Dark, Pal 4..7 = Skybox clouds/mountains
.macro _cb_stage_bg2_pal_beach
        ; Pal 2: Road 0 Light (0=transp, 1=light gray asphalt, 2=red curb, 3=white lane)
        .word $0000, rgb(16,16,18), rgb(30, 4, 4), rgb(31,31,31)
        .word rgb(20,20,22), rgb(12,12,14), rgb(26,22,16), rgb(31,28,20)
        .res 16, $00
        ; Pal 3: Road 0 Dark (0=transp, 1=dark gray asphalt, 2=white curb, 3=asphalt hide dash)
        .word $0000, rgb(13,13,15), rgb(31,31,31), rgb(13,13,15)
        .word rgb(16,16,18), rgb(10,10,12), rgb(22,18,12), rgb(28,24,16)
        .res 16, $00
        ; Pal 4: Skybox clouds & distant mountains (Coconut Beach blue/white/teal)
        .word $0000, rgb(28,30,31), rgb(20,26,31), rgb(11,20,30)
        .word rgb( 5,15,24), rgb( 6,18,16), rgb( 4,13,12), rgb( 8,21,14)
        .word rgb(31,31,31), rgb(24,28,31), rgb(14,22,29), rgb( 3,10,18)
        .res 8, $00
        ; Pal 5..7: Secondary skybox palettes (golden sun/ocean glint)
        .word $0000, rgb(31,30,18), rgb(31,25,10), rgb( 4,18,28)
        .word rgb( 6,22,30), rgb(14,26,31), rgb(31,31,31), rgb( 3,12,22)
        .res 16, $00
        .res 64, $00
.endmac

.macro _cb_stage_bg2_pal_sunset
        ; Pal 2: Road 0 Light (warm sunset tint asphalt, crimson curb, cream lane)
        .word $0000, rgb(18,14,16), rgb(31, 6, 3), rgb(31,30,24)
        .word rgb(22,18,18), rgb(14,10,12), rgb(28,18,10), rgb(31,24,14)
        .res 16, $00
        ; Pal 3: Road 0 Dark
        .word $0000, rgb(14,10,13), rgb(31,28,22), rgb(14,10,13)
        .word rgb(18,14,16), rgb(10, 8,10), rgb(24,14, 8), rgb(28,20,12)
        .res 16, $00
        ; Pal 4: Skybox sunset clouds & purple/amber canyon silhouettes
        .word $0000, rgb(31,26,18), rgb(31,18,12), rgb(26,11,14)
        .word rgb(16, 6,14), rgb(14, 6, 8), rgb(10, 4, 6), rgb(20, 9, 8)
        .word rgb(31,30,22), rgb(30,20,14), rgb(22,10,16), rgb(12, 4,10)
        .res 8, $00
        ; Pal 5..7
        .word $0000, rgb(31,28,12), rgb(31,20, 6), rgb(22, 8,14)
        .word rgb(28,14,10), rgb(31,22,14), rgb(31,30,24), rgb(14, 5,10)
        .res 16, $00
        .res 64, $00
.endmac

cb_stage_bg2_pals:
        _cb_stage_bg2_pal_beach                 ; Stage 0: Coconut Beach
        _cb_stage_bg2_pal_sunset                ; Stage 1: Devil's Canyon Sunset
        .repeat 13, st_i
            .if ((st_i) & 1) = 0
                _cb_stage_bg2_pal_beach
            .else
                _cb_stage_bg2_pal_sunset
            .endif
        .endrepeat

; --- 3. BG3 Road 1 Palettes (15 * 16 B -> CGRAM 16..23: Pal 4 Light, Pal 5 Dark) ---
; RGB-matched to BG2 Pal 2 & Pal 3 slots 0..3 so 6-lane merge seam is 100% invisible!
cb_stage_bg3_road1_pals:
        ; Stage 0 (Coconut Beach)
        .word $0000, rgb(16,16,18), rgb(30, 4, 4), rgb(31,31,31) ; Pal 4 Light
        .word $0000, rgb(13,13,15), rgb(31,31,31), rgb(13,13,15) ; Pal 5 Dark
        ; Stage 1 (Devil's Canyon Sunset)
        .word $0000, rgb(18,14,16), rgb(31, 6, 3), rgb(31,30,24) ; Pal 4 Light
        .word $0000, rgb(14,10,13), rgb(31,28,22), rgb(14,10,13) ; Pal 5 Dark
        .repeat 13, st_i
            .if ((st_i) & 1) = 0
                .word $0000, rgb(16,16,18), rgb(30, 4, 4), rgb(31,31,31)
                .word $0000, rgb(13,13,15), rgb(31,31,31), rgb(13,13,15)
            .else
                .word $0000, rgb(18,14,16), rgb(31, 6, 3), rgb(31,30,24)
                .word $0000, rgb(14,10,13), rgb(31,28,22), rgb(14,10,13)
            .endif
        .endrepeat

; --- 4. CH3 Backdrop Colors (15 * 16 B: top, mid, horz, gnd_lt, gnd_dk, up_mid, lo_mid, 0) ---
cb_stage_backdrop_cols:
        ; Stage 0 (Coconut Beach: azure sky gradient + sunny golden sand stripes)
        .word rgb( 4, 12, 28)                   ; +00 sky_col_top
        .word rgb( 8, 19, 30)                   ; +02 sky_col_mid
        .word rgb(18, 27, 31)                   ; +04 sky_col_horizon
        .word rgb(30, 26, 16)                   ; +06 gnd_col_light (bright beach sand)
        .word rgb(26, 22, 12)                   ; +08 gnd_col_dark  (warm sand stripe)
        .word rgb( 6, 15, 29)                   ; +0A sky_upper_mid
        .word rgb(13, 23, 31)                   ; +0C sky_lower_mid
        .word $0000                             ; +0E pad
        ; Stage 1 (Devil's Canyon Sunset: violet->orange sky + terracotta canyon stripes)
        .word rgb(10,  4, 18)                   ; +00 sky_col_top
        .word rgb(24, 10, 14)                   ; +02 sky_col_mid
        .word rgb(31, 20,  8)                   ; +04 sky_col_horizon
        .word rgb(26, 15,  9)                   ; +06 gnd_col_light (terracotta light)
        .word rgb(21, 11,  6)                   ; +08 gnd_col_dark  (terracotta dark)
        .word rgb(17,  6, 16)                   ; +0A sky_upper_mid
        .word rgb(29, 15, 10)                   ; +0C sky_lower_mid
        .word $0000                             ; +0E pad
        .repeat 13, st_i
            .if ((st_i) & 1) = 0
                .word rgb(4,12,28), rgb(8,19,30), rgb(18,27,31), rgb(30,26,16)
                .word rgb(26,22,12), rgb(6,15,29), rgb(13,23,31), $0000
            .else
                .word rgb(10,4,18), rgb(24,10,14), rgb(31,20,8), rgb(26,15,9)
                .word rgb(21,11,6), rgb(17,6,16), rgb(29,15,10), $0000
            .endif
        .endrepeat

; --- 5. Stage Skybox Descriptor Tables (15 * 8 B each) ---
cb_stage_sky_tiles_tbl:
        .repeat 15
            .word .loword(_stub_sky_tiles)
            .word ^_stub_sky_tiles
            .word (_stub_sky_tiles_end - _stub_sky_tiles)
            .word ((_stub_sky_tiles_end - _stub_sky_tiles) / 32)
        .endrepeat

cb_stage_sky_map_tbl:
        .repeat 15
            .word .loword(_stub_sky_map)
            .word ^_stub_sky_map
            .word 512                           ; 512 B per page half (P0->$E000, P1->$E800)
            .word 1024                          ; 1024 B total
        .endrepeat

; Procedural BG2 Skybox 4bpp Tiles (tiles 0..7 -> VRAM $8000):
;   Tile 0: transparent sky (lets CH3 sky gradient shine through!)
;   Tile 1: bright white cumulus cloud fill (color 1)
;   Tile 2: cloud bottom/edge shading (colors 1 & 2)
;   Tile 3: cloud top curved cap (colors 0, 1, 2)
;   Tile 4: distant coastal mountain slope up (colors 0, 4, 5)
;   Tile 5: distant coastal mountain solid (color 5 & 6)
;   Tile 6: distant coastal mountain slope down (colors 0, 4, 5)
;   Tile 7: turquoise ocean horizon strip (colors 3 & 4)
_stub_sky_tiles:
        ; Tile 0: Transparent
        _cb_4bpp_solid 0
        ; Tile 1: Cloud solid (color 1)
        _cb_4bpp_solid 1
        ; Tile 2: Cloud shaded bottom (rows 0..4 color 1, rows 5..7 color 2)
        .repeat 5
            .byte $FF, $00
        .endrepeat
        .repeat 3
            .byte $00, $FF
        .endrepeat
        .res 16, $00
        ; Tile 3: Cloud top arch (rows 0..1 transp, 2..3 center, 4..7 full color 1)
        .byte $00, $00, $00, $00, $3C, $00, $7E, $00
        .byte $FF, $00, $FF, $00, $FF, $00, $FF, $00
        .res 16, $00
        ; Tile 4: Mountain slope up (color 5 = bp0=1, bp2=1)
        .byte $01, $00, $03, $00, $07, $00, $0F, $00
        .byte $1F, $00, $3F, $00, $7F, $00, $FF, $00
        .byte $01, $00, $03, $00, $07, $00, $0F, $00
        .byte $1F, $00, $3F, $00, $7F, $00, $FF, $00
        ; Tile 5: Mountain body (color 5 top, color 6 bottom shadow)
        .byte $FF, $00, $FF, $00, $FF, $00, $FF, $00
        .byte $00, $FF, $00, $FF, $00, $FF, $00, $FF
        .byte $FF, $00, $FF, $00, $FF, $00, $FF, $00
        .byte $FF, $00, $FF, $00, $FF, $00, $FF, $00
        ; Tile 6: Mountain slope down (color 6 = bp1=1, bp2=1)
        .byte $00, $80, $00, $C0, $00, $E0, $00, $F0
        .byte $00, $F8, $00, $FC, $00, $FE, $00, $FF
        .byte $80, $00, $C0, $00, $E0, $00, $F0, $00
        .byte $F8, $00, $FC, $00, $FE, $00, $FF, $00
        ; Tile 7: Horizon ocean / coastal shimmer band (color 3 & 4)
        .byte $FF, $FF, $00, $00, $FF, $FF, $00, $00
        .byte $FF, $FF, $AA, $AA, $FF, $FF, $55, $55
        .byte $00, $00, $FF, $00, $00, $00, $FF, $00
        .byte $00, $00, $55, $00, $00, $00, $AA, $00
_stub_sky_tiles_end:

; Procedural BG2 Skybox Map (1024 B: 512 B Page 0 rows 0..7 + 512 B Page 1 rows 0..7)
; Uses BG2 Pal 4 ($1000) and prio 0
.macro _cb_sky_entry tile_id
        .word ((tile_id) | (4 << 10))
.endmac

.macro _cb_emit_sky_page
        ; Row 0..1: Open sky
        .repeat 64
            _cb_sky_entry 0
        .endrepeat
        ; Row 2: Cloud tops (2 cloud clusters per 32-tile page)
        .repeat 32, cx
            .if ((cx >= 3 && cx <= 7) || (cx >= 18 && cx <= 23))
                _cb_sky_entry 3
            .else
                _cb_sky_entry 0
            .endif
        .endrepeat
        ; Row 3: Cloud bodies
        .repeat 32, cx
            .if ((cx >= 2 && cx <= 8) || (cx >= 17 && cx <= 24))
                _cb_sky_entry 1
            .else
                _cb_sky_entry 0
            .endif
        .endrepeat
        ; Row 4: Cloud shaded undersides
        .repeat 32, cx
            .if ((cx >= 2 && cx <= 8) || (cx >= 17 && cx <= 24))
                _cb_sky_entry 2
            .else
                _cb_sky_entry 0
            .endif
        .endrepeat
        ; Row 5: Mountain peaks
        .repeat 32, cx
            .if (cx = 5 || cx = 14 || cx = 25)
                _cb_sky_entry 4
            .elseif (cx = 6 || cx = 15 || cx = 26)
                _cb_sky_entry 6
            .else
                _cb_sky_entry 0
            .endif
        .endrepeat
        ; Row 6: Mountain base ridge
        .repeat 32, cx
            .if (cx = 4 || cx = 13 || cx = 24)
                _cb_sky_entry 4
            .elseif (cx = 7 || cx = 16 || cx = 27)
                _cb_sky_entry 6
            .elseif ((cx >= 5 && cx <= 6) || (cx >= 14 && cx <= 15) || (cx >= 25 && cx <= 26))
                _cb_sky_entry 5
            .else
                _cb_sky_entry 0
            .endif
        .endrepeat
        ; Row 7: Coastal turquoise ocean horizon strip
        .repeat 32
            _cb_sky_entry 7
        .endrepeat
.endmac

_stub_sky_map:
        _cb_emit_sky_page                       ; Page 0 (X = 0..255, -> $E000)
        _cb_emit_sky_page                       ; Page 1 (X = 256..511, -> $E800)

; ==============================================================================
; SNES_F1: Shared BG2 Road 0 Trapezoid (Tiles 128..383 & 64x64 Map)
; ==============================================================================
.segment "SNES_F1"

; Tile indices in VRAM $9000 (offset +128):
;   128 (+0): transparent
;   129 (+1): solid asphalt (color 1)
;   130 (+2): asphalt + dashed white lane stripe (color 3)
;   131 (+3): solid curb (color 2)
;   132..139 (+4..+11): sloped left edge (start_x = 0..7)
;   140..147 (+12..+19): sloped right edge (start_x = 0..7)
cb_bg2_road0_tiles:
        _cb_4bpp_solid 0                        ; 128: transparent
        _cb_4bpp_solid 1                        ; 129: asphalt
        _cb_road0_lane_tile                     ; 130: asphalt + white dashed lane divider
        _cb_4bpp_solid 2                        ; 131: solid curb
        .repeat 8, sx
            _cb_road0_left_tile sx              ; 132..139: sloped left curb+asphalt
        .endrepeat
        .repeat 8, sx
            _cb_road0_right_tile sx             ; 140..147: sloped right asphalt+curb
        .endrepeat
cb_bg2_road0_tiles_end:

; Emit one tilemap word for BG2 Road 0 at global (tx = 0..63, ty = 0..63)
; Rows ty=0..7: transparent skybox slot; ty=8..35 (28 tile rows = 224 px): Light Pal 2
; Rows ty=36..63 (28 tile rows = 224 px): Dark Pal 3
.macro _cb_r0_cell tx, ty
        .if (ty) < 8
            .word (128 | (2 << 10))             ; Blank skybox area (overlaid by sky_map)
        .else
            .if (ty) < 36
                _r0_pal .set (2 << 10)          ; Pal 2 Light Road 0 (prio 0)
                _r0_tr  .set ((ty) - 8)         ; 0..27
            .else
                _r0_pal .set (3 << 10)          ; Pal 3 Dark Road 0 (prio 0)
                _r0_tr  .set ((ty) - 36)        ; 0..27
            .endif
            ; Half-width in pixels at top of tile row _r0_tr (10 px -> 96 px)
            _r0_hw   .set (10 + ((_r0_tr * 86) / 27))
            _r0_lx   .set (256 - _r0_hw)
            _r0_rx   .set (256 + _r0_hw)
            _r0_ltx  .set (_r0_lx / 8)
            _r0_rtx  .set (_r0_rx / 8)
            _r0_lsub .set (_r0_lx & 7)
            _r0_rsub .set (_r0_rx & 7)
            ; 3-lane divider tile positions (~1/3 of half-width left & right of center X=256)
            _r0_d1   .set ((256 - (_r0_hw / 3)) / 8)
            _r0_d2   .set ((256 + (_r0_hw / 3)) / 8)

            .if (tx) < _r0_ltx .or (tx) > _r0_rtx
                .word (128 | _r0_pal)           ; Transparent off-road
            .elseif (tx) = _r0_ltx
                .word ((132 + _r0_lsub) | _r0_pal)
            .elseif (tx) = _r0_rtx
                .word ((140 + _r0_rsub) | _r0_pal)
            .elseif ((_r0_hw >= 24) .and (((tx) = _r0_d1) .or ((tx) = _r0_d2)))
                .word (130 | _r0_pal)           ; Dashed lane divider
            .else
                .word (129 | _r0_pal)           ; Solid asphalt
            .endif
        .endif
.endmac

; Full 8,192 B SNES SC_SIZE_64X64 tilemap (Page 0 TL, Page 1 TR, Page 2 BL, Page 3 BR)
cb_bg2_road0_map:
        ; Page 0: tx = 0..31, ty = 0..31
        .repeat 32, py
            .repeat 32, px
                _cb_r0_cell px, py
            .endrepeat
        .endrepeat
        ; Page 1: tx = 32..63, ty = 0..31
        .repeat 32, py
            .repeat 32, px
                _cb_r0_cell (32 + px), py
            .endrepeat
        .endrepeat
        ; Page 2: tx = 0..31, ty = 32..63
        .repeat 32, py
            .repeat 32, px
                _cb_r0_cell px, (32 + py)
            .endrepeat
        .endrepeat
        ; Page 3: tx = 32..63, ty = 32..63
        .repeat 32, py
            .repeat 32, px
                _cb_r0_cell (32 + px), (32 + py)
            .endrepeat
        .endrepeat
cb_bg2_road0_map_end:

; ==============================================================================
; SNES_F2: Shared BG3 Road 1 Trapezoid (2bpp Tiles $160..$1FF & 64x32 Map)
; ==============================================================================
.segment "SNES_F2"

; BG3 2bpp tiles at VRAM $7600 (indices $160..$1FF):
;   $160 (+0): transparent
;   $161 (+1): solid asphalt (color 1)
;   $162 (+2): asphalt + dashed white lane divider (color 3)
;   $163 (+3): solid curb (color 2)
;   $164..$16B (+4..+11): sloped left edge (start_x = 0..7)
;   $16C..$173 (+12..+19): sloped right edge (start_x = 0..7)
cb_bg3_road1_tiles:
        _cb_2bpp_solid 0                        ; $160: transparent
        _cb_2bpp_solid 1                        ; $161: asphalt
        _cb_road1_lane_tile                     ; $162: asphalt + white dashed lane divider
        _cb_2bpp_solid 2                        ; $163: solid curb
        .repeat 8, sx
            _cb_road1_left_tile sx              ; $164..$16B: sloped left curb+asphalt
        .endrepeat
        .repeat 8, sx
            _cb_road1_right_tile sx             ; $16C..$173: sloped right asphalt+curb
        .endrepeat
cb_bg3_road1_tiles_end:

; Emit one tilemap word for BG3 64x32 map (tx = 0..63, ty = 0..31):
;   ty =  0..2  (Y =   0..23 ): CB_HUD_BLANK_TILE ($2100, prio 1, Pal 6)
;   ty =  3..16 (Y =  24..135): Light Road 1 (Pal 4, prio 0)
;   ty = 17..30 (Y = 136..247): Dark  Road 1 (Pal 5, prio 0)
;   ty = 31     (Y = 248..255): Transparent prio-0 blank ($0160)
.macro _cb_r1_cell tx, ty
        .if (ty) < 3
            .word ($0100 | (CB_BG3_PAL_HUD << 10) | $2000)
        .elseif (ty) = 31
            .word (CB_BG3_ROAD1_TILE_BASE | (CB_BG3_PAL_ROAD1_LT << 10))
        .else
            .if (ty) < 17
                _r1_pal .set (CB_BG3_PAL_ROAD1_LT << 10)        ; Pal 4 Light (prio 0)
                _r1_tr  .set ((ty) - 3)                         ; 0..13
            .else
                _r1_pal .set (CB_BG3_PAL_ROAD1_DK << 10)        ; Pal 5 Dark  (prio 0)
                _r1_tr  .set ((ty) - 17)                        ; 0..13
            .endif
            _r1_hw   .set (10 + ((_r1_tr * 86) / 13))
            _r1_lx   .set (256 - _r1_hw)
            _r1_rx   .set (256 + _r1_hw)
            _r1_ltx  .set (_r1_lx / 8)
            _r1_rtx  .set (_r1_rx / 8)
            _r1_lsub .set (_r1_lx & 7)
            _r1_rsub .set (_r1_rx & 7)
            _r1_d1   .set ((256 - (_r1_hw / 3)) / 8)
            _r1_d2   .set ((256 + (_r1_hw / 3)) / 8)

            .if (tx) < _r1_ltx .or (tx) > _r1_rtx
                .word (CB_BG3_ROAD1_TILE_BASE | _r1_pal)
            .elseif (tx) = _r1_ltx
                .word ((CB_BG3_ROAD1_TILE_BASE + 4 + _r1_lsub) | _r1_pal)
            .elseif (tx) = _r1_rtx
                .word ((CB_BG3_ROAD1_TILE_BASE + 12 + _r1_rsub) | _r1_pal)
            .elseif ((_r1_hw >= 24) .and (((tx) = _r1_d1) .or ((tx) = _r1_d2)))
                .word ((CB_BG3_ROAD1_TILE_BASE + 2) | _r1_pal)
            .else
                .word ((CB_BG3_ROAD1_TILE_BASE + 1) | _r1_pal)
            .endif
        .endif
.endmac

; Full 4,096 B SNES SC_SIZE_64X32 tilemap (Page 0 Left, Page 1 Right)
cb_bg3_road1_map:
        .repeat 32, py
            .repeat 32, px
                _cb_r1_cell px, py
            .endrepeat
        .endrepeat
        .repeat 32, py
            .repeat 32, px
                _cb_r1_cell (32 + px), py
            .endrepeat
        .endrepeat
cb_bg3_road1_map_end:

; ==============================================================================
; SNES_F5: OAM Palettes, Red Ferrari Testarossa CHR/Metasprites, Smoke & HUD CHR
; ==============================================================================
.segment "SNES_F5"

; 256 B (8 x 16 BGR555 -> CGRAM 128..255)
cb_oam_pals:
        ; OBJ Pal 0: Ferrari Testarossa Normal
        ;   1=dark crimson, 2=iconic Ferrari red, 3=bright red highlight, 4=black tire/grille,
        ;   5=dark gray bumper, 6=silver exhaust/trim, 7=white license plate, 8=tail light dim,
        ;   9=amber turn signal, 10=tan interior/skin, 11=blonde hair, 12=blue shirt,
        ;   13=windshield cyan, 14=dark shadow, 15=specular white
        .word $0000, rgb(18, 2, 2), rgb(29, 3, 3), rgb(31,11, 8)
        .word rgb( 3, 3, 4), rgb( 9, 9,11), rgb(22,22,24), rgb(30,30,30)
        .word rgb(24, 3, 2), rgb(31,20, 4), rgb(29,21,15), rgb(31,27, 8)
        .word rgb( 5,13,28), rgb(12,24,30), rgb( 6, 4, 4), rgb(31,31,31)
        ; OBJ Pal 1: Ferrari Testarossa BRAKE LIGHTS GLOWING (color 8 bright scarlet-orange!)
        .word $0000, rgb(18, 2, 2), rgb(29, 3, 3), rgb(31,11, 8)
        .word rgb( 3, 3, 4), rgb( 9, 9,11), rgb(22,22,24), rgb(30,30,30)
        .word rgb(31,24, 6), rgb(31,28,12), rgb(29,21,15), rgb(31,27, 8)
        .word rgb( 5,13,28), rgb(12,24,30), rgb( 6, 4, 4), rgb(31,31,31)
        ; OBJ Pal 2..3: Passengers / reserve
        .word $0000, rgb(29,21,15), rgb(31,27, 8), rgb( 5,13,28)
        .word rgb(31, 8,16), rgb(26, 4,10), rgb( 4, 4, 6), rgb(31,31,31)
        .res 16, $00
        .res 32, $00
        ; OBJ Pal 4: Rear-Wheel Tire Smoke (soft dusty white/gray)
        .word $0000, rgb(20,19,18), rgb(26,25,24), rgb(31,31,30)
        .word rgb(14,13,13), rgb(23,22,21), rgb(28,28,27), rgb(31,31,31)
        .res 16, $00
        ; OBJ Pal 5: Water Spray (icy cyan/white)
        .word $0000, rgb(14,24,30), rgb(22,29,31), rgb(31,31,31)
        .word rgb( 8,18,26), rgb(18,27,31), rgb(26,30,31), rgb(31,31,31)
        .res 16, $00
        ; OBJ Pal 6: Bottom HUD Dim Gauge (Priority 3)
        .word $0000, rgb( 4, 6,10), rgb( 8,12,18), rgb(14,18,24)
        .res 24, $00
        ; OBJ Pal 7: Bottom HUD Bright Tachometer / Speed Bar (Priority 3)
        .word $0000, rgb( 4, 4, 8), rgb( 6,28, 8), rgb(31,28, 4)
        .word rgb(31, 6, 4), rgb(31,31,31), rgb(16,31,10), rgb(31,18, 4)
        .res 16, $00

; Helper macro to emit one 8x8 4bpp tile from 8 rows of 8 colors each (bp0/1 then bp2/3)
.macro _cb_tile4 r0_0,r0_1,r0_2,r0_3,r0_4,r0_5,r0_6,r0_7, r1_0,r1_1,r1_2,r1_3,r1_4,r1_5,r1_6,r1_7, r2_0,r2_1,r2_2,r2_3,r2_4,r2_5,r2_6,r2_7, r3_0,r3_1,r3_2,r3_3,r3_4,r3_5,r3_6,r3_7, r4_0,r4_1,r4_2,r4_3,r4_4,r4_5,r4_6,r4_7, r5_0,r5_1,r5_2,r5_3,r5_4,r5_5,r5_6,r5_7, r6_0,r6_1,r6_2,r6_3,r6_4,r6_5,r6_6,r6_7, r7_0,r7_1,r7_2,r7_3,r7_4,r7_5,r7_6,r7_7
        _cb_2bpp_row r0_0,r0_1,r0_2,r0_3,r0_4,r0_5,r0_6,r0_7
        _cb_2bpp_row r1_0,r1_1,r1_2,r1_3,r1_4,r1_5,r1_6,r1_7
        _cb_2bpp_row r2_0,r2_1,r2_2,r2_3,r2_4,r2_5,r2_6,r2_7
        _cb_2bpp_row r3_0,r3_1,r3_2,r3_3,r3_4,r3_5,r3_6,r3_7
        _cb_2bpp_row r4_0,r4_1,r4_2,r4_3,r4_4,r4_5,r4_6,r4_7
        _cb_2bpp_row r5_0,r5_1,r5_2,r5_3,r5_4,r5_5,r5_6,r5_7
        _cb_2bpp_row r6_0,r6_1,r6_2,r6_3,r6_4,r6_5,r6_6,r6_7
        _cb_2bpp_row r7_0,r7_1,r7_2,r7_3,r7_4,r7_5,r7_6,r7_7
        _cb_4bpp_hi_row r0_0,r0_1,r0_2,r0_3,r0_4,r0_5,r0_6,r0_7
        _cb_4bpp_hi_row r1_0,r1_1,r1_2,r1_3,r1_4,r1_5,r1_6,r1_7
        _cb_4bpp_hi_row r2_0,r2_1,r2_2,r2_3,r2_4,r2_5,r2_6,r2_7
        _cb_4bpp_hi_row r3_0,r3_1,r3_2,r3_3,r3_4,r3_5,r3_6,r3_7
        _cb_4bpp_hi_row r4_0,r4_1,r4_2,r4_3,r4_4,r4_5,r4_6,r4_7
        _cb_4bpp_hi_row r5_0,r5_1,r5_2,r5_3,r5_4,r5_5,r5_6,r5_7
        _cb_4bpp_hi_row r6_0,r6_1,r6_2,r6_3,r6_4,r6_5,r6_6,r6_7
        _cb_4bpp_hi_row r7_0,r7_1,r7_2,r7_3,r7_4,r7_5,r7_6,r7_7
.endmac

; Procedural 48x32 Rear-View Ferrari Testarossa CHR (32 tiles = 1024 B <= 1536 B)
; Packed across 2 tile rows ($00..$1F) so 6 16x16 sprites ($00, $02, $04, $06, $08, $0A)
; fit cleanly inside 1024 B:
;   Top row of car    (3 x 16x16): tiles $00 (TL), $02 (TM), $04 (TR)
;   Bottom row of car (3 x 16x16): tiles $06 (BL), $08 (BM), $0A (BR)
.macro _cb_ferrari_chr_bank lean_shift
        ; --- Row 0 of VRAM ($00..$0F): Top 8 rows of each 16x16 sprite ---
        ; $00: TL top-left (open air + left windshield frame)
        _cb_tile4 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,4,13, 0,0,0,0,0,4,13,13, 0,0,0,0,4,13,13,13
        ; $01: TL top-right (driver silhouette + windshield)
        _cb_tile4 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,4,4,4,4, 0,0,4,4,10,10,10,4, 13,13,4,10,10,10,10,4, 13,13,12,12,12,12,12,12, 13,12,12,12,12,12,12,12
        ; $02: TM top-left (cabin center + rear mirror)
        _cb_tile4 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,4,4,4, 13,13,13,13,13,13,13,13, 13,13,13,13,13,13,13,13, 5,5,5,5,5,5,5,5
        ; $03: TM top-right (passenger blonde hair!)
        _cb_tile4 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,11,11,11,11,0,0,0, 11,11,11,11,11,11,0,0, 11,11,10,10,11,11,13,13, 11,11,11,11,11,11,13,13, 5,5,11,11,5,5,5,5
        ; $04: TR top-left (right cabin + windshield edge)
        _cb_tile4 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 13,13,4,0,0,0,0,0, 13,13,13,4,0,0,0,0, 13,13,13,13,4,0,0,0
        ; $05: TR top-right (clear)
        _cb_4bpp_solid 0
        ; $06: BL top-left (left rear fender, red body + black grille/tail light)
        _cb_tile4 0,0,2,2,2,2,2,2, 0,2,2,3,3,2,2,2, 2,2,4,4,4,4,4,4, 2,4,8,8,8,9,4,4, 2,4,8,8,8,9,4,4, 1,4,4,4,4,4,4,4, 1,1,2,2,2,2,2,2, 4,4,4,1,1,1,1,1
        ; $07: BL top-right (left rear deck + grille strakes)
        _cb_tile4 2,2,2,2,2,2,2,2, 3,3,3,2,2,2,2,2, 4,4,4,4,4,4,4,4, 4,8,8,4,5,5,5,5, 4,8,8,4,4,4,4,4, 4,4,4,4,5,5,5,5, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1
        ; $08: BM top-left (center rear deck + license plate)
        _cb_tile4 2,2,2,2,2,2,2,2, 2,2,3,3,3,3,2,2, 4,4,4,4,4,4,4,4, 5,5,4,7,7,7,7,7, 4,4,4,7,4,7,4,7, 5,5,4,7,7,7,7,7, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1
        ; $09: BM top-right (center rear deck + license plate)
        _cb_tile4 2,2,2,2,2,2,2,2, 2,2,3,3,3,3,2,2, 4,4,4,4,4,4,4,4, 7,7,7,4,5,5,5,5, 7,4,7,4,4,4,4,4, 7,7,7,4,5,5,5,5, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1
        ; $0A: BR top-left (right rear deck + tail light)
        _cb_tile4 2,2,2,2,2,2,2,2, 2,2,2,2,2,3,3,3, 4,4,4,4,4,4,4,4, 5,5,5,5,4,8,8,4, 4,4,4,4,4,8,8,4, 5,5,5,5,4,4,4,4, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1
        ; $0B: BR top-right (right rear fender + turn signal)
        _cb_tile4 2,2,2,2,2,2,0,0, 2,2,2,3,3,2,2,0, 4,4,4,4,4,4,2,2, 4,4,9,8,8,8,4,2, 4,4,9,8,8,8,4,2, 4,4,4,4,4,4,4,1, 2,2,2,2,2,2,1,1, 1,1,1,1,1,4,4,4
        ; $0C..$0F: Spare padding tiles
        .res (4 * 32), $00

        ; --- Row 1 of VRAM ($10..$1F): Bottom 8 rows of each 16x16 sprite ---
        ; $10: TL bot-left (red rear shoulder/hood + mirror)
        _cb_tile4 0,0,0,2,2,3,3,3, 0,0,2,2,3,3,3,2, 0,2,2,2,2,2,2,2, 2,2,2,3,3,2,2,2, 2,2,2,2,2,2,2,2, 2,1,1,2,2,2,2,2, 2,2,2,2,2,2,2,2, 2,2,3,3,2,2,2,2
        ; $11: TL bot-right (red engine deck louvered)
        _cb_tile4 3,2,2,1,1,1,1,1, 2,2,2,2,2,2,2,2, 2,2,2,1,1,1,1,1, 2,2,2,2,2,2,2,2, 2,2,2,1,1,1,1,1, 2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2
        ; $12: TM bot-left (center red louvered deck)
        _cb_tile4 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 3,3,2,2,2,2,2,2, 2,2,2,2,2,2,2,2
        ; $13: TM bot-right (center red louvered deck)
        _cb_tile4 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 1,1,1,1,1,1,1,1, 2,2,2,2,2,2,2,2, 2,2,2,2,2,2,3,3, 2,2,2,2,2,2,2,2
        ; $14: TR bot-left (right red louvered deck)
        _cb_tile4 1,1,1,1,1,2,2,3, 2,2,2,2,2,2,2,2, 1,1,1,1,1,2,2,2, 2,2,2,2,2,2,2,2, 1,1,1,1,1,2,2,2, 2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2, 2,2,2,2,2,2,2,2
        ; $15: TR bot-right (right red shoulder)
        _cb_tile4 3,3,3,2,2,0,0,0, 2,3,3,3,2,2,0,0, 2,2,2,2,2,2,2,0, 2,2,2,3,3,2,2,2, 2,2,2,2,2,2,2,2, 2,2,2,2,2,1,1,2, 2,2,2,2,2,2,2,2, 2,2,2,2,3,3,2,2
        ; $16: BL bot-left (wide black left rear tire + tread highlight based on lean_shift)
        .if (lean_shift) = 0
            _cb_tile4 4,4,4,4,4,4,4,4, 4,5,4,4,5,4,4,4, 4,4,4,4,4,4,4,4, 4,4,5,4,4,5,4,4, 4,4,4,4,4,4,4,4, 0,4,4,4,4,4,4,0, 0,0,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        .else
            _cb_tile4 4,4,4,4,4,4,4,4, 4,4,5,4,4,5,4,4, 4,4,4,4,4,4,4,4, 4,5,4,4,5,4,4,4, 4,4,4,4,4,4,4,4, 0,4,4,4,4,4,4,0, 0,0,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        .endif
        ; $17: BL bot-right (left tire inner + twin chrome exhausts)
        _cb_tile4 4,4,5,5,5,5,5,5, 4,4,4,6,6,4,6,6, 4,4,4,6,15,4,6,15, 4,4,4,4,4,4,4,4, 4,4,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 14,14,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        ; $18: BM bot-left (underbody diffuser + ground shadow)
        _cb_tile4 5,5,5,5,5,5,5,5, 4,4,4,4,4,4,4,4, 4,4,4,4,4,4,4,4, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 14,14,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        ; $19: BM bot-right (underbody diffuser + ground shadow)
        _cb_tile4 5,5,5,5,5,5,5,5, 4,4,4,4,4,4,4,4, 4,4,4,4,4,4,4,4, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 14,14,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        ; $1A: BR bot-left (right twin chrome exhausts + right tire inner)
        _cb_tile4 5,5,5,5,5,5,4,4, 6,6,4,6,6,4,4,4, 15,6,4,15,6,4,4,4, 4,4,4,4,4,4,4,4, 0,0,0,0,0,0,4,4, 0,0,0,0,0,0,0,0, 14,14,14,14,14,14,14,14, 0,0,0,0,0,0,0,0
        ; $1B: BR bot-right (wide black right rear tire)
        .if (lean_shift) = 0
            _cb_tile4 4,4,4,4,4,4,4,4, 4,4,4,5,4,4,5,4, 4,4,4,4,4,4,4,4, 4,4,5,4,4,5,4,4, 4,4,4,4,4,4,4,4, 0,4,4,4,4,4,4,0, 14,14,14,14,14,14,0,0, 0,0,0,0,0,0,0,0
        .else
            _cb_tile4 4,4,4,4,4,4,4,4, 4,4,5,4,4,5,4,4, 4,4,4,4,4,4,4,4, 4,4,4,5,4,4,5,4, 4,4,4,4,4,4,4,4, 0,4,4,4,4,4,4,0, 14,14,14,14,14,14,0,0, 0,0,0,0,0,0,0,0
        .endif
        ; $1C..$1F: Spare padding tiles
        .res (4 * 32), $00
.endmac

_stub_ferrari_chr_0:
        _cb_ferrari_chr_bank 0
_stub_ferrari_chr_0_end:

_stub_ferrari_chr_1:
        _cb_ferrari_chr_bank 1
_stub_ferrari_chr_1_end:

; 12 Ferrari Pose Frame Descriptors (12 * 8 B: lo16, bank, chr_size, meta_offset)
cb_oam_ferrari_frames:
        .repeat CB_FERRARI_POSE_COUNT, p_i
            .if ((p_i) & 1) = 0
                .word .loword(_stub_ferrari_chr_0)
                .word ^_stub_ferrari_chr_0
                .word (_stub_ferrari_chr_0_end - _stub_ferrari_chr_0)
            .else
                .word .loword(_stub_ferrari_chr_1)
                .word ^_stub_ferrari_chr_1
                .word (_stub_ferrari_chr_1_end - _stub_ferrari_chr_1)
            .endif
            .if (p_i) = 0
                .word (_stub_meta_straight - cb_oam_ferrari_metasprites)
            .elseif (p_i) = 1
                .word (_stub_meta_turn_r1 - cb_oam_ferrari_metasprites)
            .else
                .word (_stub_meta_turn_r2 - cb_oam_ferrari_metasprites)
            .endif
        .endrepeat

; Ferrari Metasprites (4 B header: count, 0, large_mask; then count * 4 B: dx, dy, tile, attr)
; Uses 6 16x16 sprites (large_mask = $003F) centered horizontally around ferrari_x (-24..+24)
; All sprites use CB_OAM_ATTR_PRIO2 = $20 (above Road 0/Road 1, below BG1 High!).
cb_oam_ferrari_metasprites:
_stub_meta_straight:
        .byte 6, 0
        .word $003F                             ; All 6 sprites are 16x16
        .byte <(-24), <(-32), $00, CB_OAM_ATTR_PRIO2
        .byte <( -8), <(-32), $02, CB_OAM_ATTR_PRIO2
        .byte <(  8), <(-32), $04, CB_OAM_ATTR_PRIO2
        .byte <(-24), <(-16), $06, CB_OAM_ATTR_PRIO2
        .byte <( -8), <(-16), $08, CB_OAM_ATTR_PRIO2
        .byte <(  8), <(-16), $0A, CB_OAM_ATTR_PRIO2

_stub_meta_turn_r1:
        .byte 6, 0
        .word $003F
        .byte <(-22), <(-32), $00, CB_OAM_ATTR_PRIO2
        .byte <( -6), <(-32), $02, CB_OAM_ATTR_PRIO2
        .byte <( 10), <(-32), $04, CB_OAM_ATTR_PRIO2
        .byte <(-24), <(-16), $06, CB_OAM_ATTR_PRIO2
        .byte <( -8), <(-16), $08, CB_OAM_ATTR_PRIO2
        .byte <(  8), <(-16), $0A, CB_OAM_ATTR_PRIO2

_stub_meta_turn_r2:
        .byte 6, 0
        .word $003F
        .byte <(-20), <(-31), $00, CB_OAM_ATTR_PRIO2
        .byte <( -4), <(-31), $02, CB_OAM_ATTR_PRIO2
        .byte <( 12), <(-31), $04, CB_OAM_ATTR_PRIO2
        .byte <(-24), <(-16), $06, CB_OAM_ATTR_PRIO2
        .byte <( -8), <(-16), $08, CB_OAM_ATTR_PRIO2
        .byte <(  8), <(-16), $0A, CB_OAM_ATTR_PRIO2

; Persistent OBJ Smoke/Spray ($80..$BF) + Bottom HUD Gauge ($C0..$C1) -> VRAM $D000
; 66 tiles = 2,112 B (<= 4096 B)
cb_oam_smoke_chr:
        ; Tiles $80..$8F (top half of 8 16x16 smoke frames)
        .repeat 8, sm_i
            ; Left 8x8 of smoke puff top
            _cb_tile4 0,0,0,0,0,1,2,2, 0,0,0,1,2,3,3,3, 0,0,1,2,3,3,3,2, 0,1,2,3,3,3,2,2, 0,1,2,3,3,2,2,1, 1,2,2,3,2,2,1,1, 1,2,2,2,2,1,1,0, 0,1,1,2,1,1,0,0
            ; Right 8x8 of smoke puff top
            _cb_tile4 2,2,1,0,0,0,0,0, 3,3,2,2,1,0,0,0, 3,3,3,2,2,1,0,0, 2,3,3,3,2,1,0,0, 2,2,3,2,2,1,0,0, 1,2,2,2,1,1,0,0, 1,1,2,1,1,0,0,0, 0,1,1,1,0,0,0,0
        .endrepeat
        ; Tiles $90..$9F (bottom half of 8 16x16 smoke frames)
        .repeat 8, sm_i
            _cb_tile4 0,1,2,2,3,2,1,0, 0,0,1,2,2,2,1,0, 0,0,0,1,2,1,0,0, 0,0,0,0,1,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
            _cb_tile4 1,2,2,1,1,0,0,0, 1,1,2,1,0,0,0,0, 0,1,1,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
        .endrepeat
        ; Tiles $A0..$BF (reserved empty OBJ slots)
        .res (32 * 32), $00
        ; Tile $C0: Bottom HUD Dim Gauge Pip (8x8 bordered bar)
        _cb_tile4 1,1,1,1,1,1,1,0, 1,2,2,2,2,2,1,0, 1,2,3,3,3,2,1,0, 1,2,3,3,3,2,1,0, 1,2,2,2,2,2,1,0, 1,1,1,1,1,1,1,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
        ; Tile $C1: Bottom HUD Lit Tachometer Pip (8x8 bright green/gold bar)
        _cb_tile4 1,1,1,1,1,1,1,0, 1,2,2,2,2,2,1,0, 1,2,3,3,3,2,1,0, 1,2,3,5,3,2,1,0, 1,2,2,2,2,2,1,0, 1,1,1,1,1,1,1,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0
cb_oam_smoke_chr_end:

.endif ; CB_HAS_GEN_ASSETS
