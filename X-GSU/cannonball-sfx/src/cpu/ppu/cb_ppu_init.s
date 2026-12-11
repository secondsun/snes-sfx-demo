; ==============================================================================
; cb_ppu_init.s — Hardware-Aligned 64 KB VRAM & Mode 1 PPU Initialization
;
; Hardware-Aligned 64 KB VRAM Layout (frozen in include/cb_abi.i):
;   $0000..$2FFF (12 KB): BG1 Buffer 0 (32 cols x 12 tiles)     [BG12NBA = $40]
;   $3000..$3FFF ( 4 KB): BG3 64x32 Map (HUD Prio 1 + Road 1)   [BG3SC]
;   $4000..$6FFF (12 KB): BG1 Buffer 1 (32 cols x 12 tiles)     [BG12NBA = $42]
;   $7000..$75FF (1.5KB): BG3 2bpp Font ($100..$15F)            [BG34NBA = $03]
;   $7600..$7FFF (2.5KB): BG3 2bpp Road 1 ($160..$1FF)          [BG34NBA = $03]
;   $8000..$8FFF ( 4 KB): BG2 4bpp Skybox (tiles 0..127)        [BG12NBA hi=$4]
;   $9000..$AFFF ( 8 KB): BG2 4bpp Road 0 (tiles 128..383)      [BG12NBA hi=$4]
;   $B000..$B7FF ( 2 KB): BG1 32x32 Static Column-Major Map     [BG1SC]
;   $C000..$CFFF ( 4 KB): OBJ Name Table 0 Ferrari CHR ($00..$7F) [OBJSEL]
;   $D000..$DFFF ( 4 KB): OBJ Name Table 0 Smoke/HUD ($80..$FF)   [OBJSEL]
;   $E000..$FFFF ( 8 KB): BG2 64x64 Map (skybox + Road 0)       [BG2SC]
;
; Windows:
;   - Window 1 (WH0/WH1, normal on BG2 only): dynamic CH4 inner-curb merge mask
;   - Window 2 (WH2=0, WH3=253, inverted on BG1 only): clips X=254..255 safety margin
;   - W12SEL = $2C, TMW = $03
; ==============================================================================

.include "cb_ppu_defs.i"

CB_VRAM_BG2_SKY_TILES   = CB_VRAM_BG2_TILES             ; $8000 (tiles 0..127)
CB_VRAM_BG2_ROAD0_TILES = CB_VRAM_BG2_TILES + $1000     ; $9000 (tiles 128..383)
CB_VRAM_BG2_SKY_MAP_P0  = CB_VRAM_BG2_MAP               ; $E000 (Page 0 rows 0..7)
CB_VRAM_BG2_SKY_MAP_P1  = CB_VRAM_BG2_MAP + $0800       ; $E800 (Page 1 rows 0..7)
CB_VRAM_OBJ_SMOKE_CHR   = CB_VRAM_OBJ_BASE + $1000      ; $D000 (OBJ tiles $80..$FF)

.segment "CODE"

; ------------------------------------------------------------------------------
; _cb_vram_dma_block (internal helper — A8, I16)
; DMAs a ROM block to VRAM using DMA Channel 7 during forced blank.
; In:  X = source 16-bit offset, A (8-bit) = source bank,
;      Y = byte length (skipped if 0), z:ZPAD+0 = VRAM byte address (shifted >> 1)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
_cb_vram_dma_block:
        cpy     #$0000
        beq     @skip
        stz     MDMAEN
        sta     A1B7
        stx     A1T7L
        sty     DAS7L

        RW a16
        lda     z:ZPAD+0
        lsr     a                               ; Byte addr -> VRAM word addr
        sta     VMADDL
        RW a8

        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #DMA7_ON
        sta     MDMAEN
@skip:
        rts

; ------------------------------------------------------------------------------
; cb_ppu_upload_bg1_static_map
; Uploads the 100% static 32x32 column-major BG1 tilemap to VRAM $B000.
; For rows cy = 0..11, cols cx = 0..31: entry = (cx * 12 + cy) | $2000 (pal=0, prio=1).
; For rows cy = 12..31: entry = $2000 (tile 0, prio=1).
; Preconditions: Forced blank (INIDISP = $80), DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ppu_upload_bg1_static_map:
        RW_push set:a8i16
        lda     #$80
        sta     VMAINC
        ldx     #(CB_VRAM_BG1_MAP >> 1)
        stx     VMADDL

        RW a16
        stz     z:ZPAD+0                        ; cy = 0..11
@row_loop:
        lda     z:ZPAD+0
        cmp     #CB_TILES_PER_COL
        bcs     @pad_rows

        ora     #$2000                          ; prio=1, pal=0, tile=cy
        ldx     #CB_NUM_COLS                    ; 32 columns
@col_loop:
        sta     VMDATAL
        clc
        adc     #CB_TILES_PER_COL               ; +12 tiles per column
        dex
        bne     @col_loop

        inc     z:ZPAD+0
        bra     @row_loop

@pad_rows:
        ldx     #((32 - CB_TILES_PER_COL) * 32)
        lda     #$2000
@pad_loop:
        sta     VMDATAL
        dex
        bne     @pad_loop

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_load_stage_skybox
; Uploads a stage's 4bpp BG2 skybox tiles (<= 4096 B -> VRAM $8000) and
; 64x8 skybox tilemap halves ([0..511] -> $E000 Page 0, [512..1023] -> $E800 Page 1).
; In:       A (8-bit) = stage_id (0..14)
; Preconditions: Forced blank (INIDISP = $80), DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ppu_load_stage_skybox:
        RW_push set:a8i16
        cmp     #CB_STAGE_COUNT
        bcc     @stage_ok
        lda     #$00
@stage_ok:
        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a                               ; stage * 8
        pha                                     ; Keep descriptor offset on stack (1,s)

        ; 1) Upload skybox tiles -> VRAM $8000
        tax
        lda     #CB_VRAM_BG2_SKY_TILES
        sta     z:ZPAD+0
        lda     f:cb_stage_sky_tiles_tbl+4,x    ; size_bytes (<= 4096)
        tay
        lda     f:cb_stage_sky_tiles_tbl+0,x    ; lo16
        pha
        RW a8
        lda     f:cb_stage_sky_tiles_tbl+2,x    ; bank
        plx                                     ; X = lo16 (16-bit pop!)
        jsr     _cb_vram_dma_block

        ; 2) Upload skybox map Page 0 rows 0..7 ([0..511] -> VRAM $E000)
        RW a16
        lda     1,s                             ; descriptor offset
        tax
        lda     #CB_VRAM_BG2_SKY_MAP_P0
        sta     z:ZPAD+0
        lda     f:cb_stage_sky_map_tbl+4,x      ; 512 B per page half
        tay
        lda     f:cb_stage_sky_map_tbl+0,x      ; lo16
        sta     z:ZPAD+2                        ; Save map lo16 for Page 1
        pha
        RW a8
        lda     f:cb_stage_sky_map_tbl+2,x      ; bank
        sta     z:ZPAD+4                        ; Save map bank for Page 1
        plx
        jsr     _cb_vram_dma_block

        ; 3) Upload skybox map Page 1 rows 0..7 ([512..1023] -> VRAM $E800)
        RW a16
        pla                                     ; Pop descriptor offset
        tax
        lda     #CB_VRAM_BG2_SKY_MAP_P1
        sta     z:ZPAD+0
        lda     f:cb_stage_sky_map_tbl+4,x      ; 512 B
        tay
        clc
        adc     z:ZPAD+2                        ; lo16 + 512
        tax
        RW a8
        lda     z:ZPAD+4                        ; bank
        jsr     _cb_vram_dma_block

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_init_all
; Performs complete hardware-aligned 64 KB VRAM initialization, uploads shared
; Road 0 / Road 1 / Smoke CHR / Stage Skybox / Palettes / OAM, initializes 5-ch
; HDMA and V-IRQ DMA state, and configures all Mode 1 + Window 1/2 PPU registers.
;
; In:       A (8-bit) = initial stage_id (0..14)
; Preconditions: Forced blank (INIDISP = $80), HDMAEN = $00, DB = $80,
;                BG3 font already uploaded to VRAM $7000 via cb_hud_init_vram.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ppu_init_all:
        RW_push set:a8i16
        pha                                     ; Save initial stage_id on stack (1,s)

        ; Ensure CPU owns Bank $70 SRAM during init
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; 1) Clear BG1 Buffer 0 ($0000..$2FFF) & Buffer 1 ($4000..$6FFF)
        VRAM_memset CB_VRAM_BG1_BUF0, $3000, $00
        VRAM_memset CB_VRAM_BG1_BUF1, $3000, $00

        ; 2) Static column-major BG1 tilemap -> VRAM $B000
        jsl     cb_ppu_upload_bg1_static_map

        ; 3) Shared BG2 Road 0 tiles (<= 8192 B -> VRAM $9000, tiles 128..383)
        RW a16
        lda     #CB_VRAM_BG2_ROAD0_TILES
        sta     z:ZPAD+0
        lda     #.loword(cb_bg2_road0_tiles_end)
        sec
        sbc     #.loword(cb_bg2_road0_tiles)
        tay
        ldx     #.loword(cb_bg2_road0_tiles)
        RW a8
        lda     #^cb_bg2_road0_tiles
        jsr     _cb_vram_dma_block

        ; 4) Shared BG2 Road 0 64x64 map (8192 B -> VRAM $E000)
        RW a16
        lda     #CB_VRAM_BG2_MAP
        sta     z:ZPAD+0
        lda     #.loword(cb_bg2_road0_map_end)
        sec
        sbc     #.loword(cb_bg2_road0_map)
        tay
        ldx     #.loword(cb_bg2_road0_map)
        RW a8
        lda     #^cb_bg2_road0_map
        jsr     _cb_vram_dma_block

        ; 5) Stage Skybox tiles (-> $8000) & map rows 0..7 (-> $E000/$E800)
        lda     1,s                             ; initial stage_id
        jsl     cb_ppu_load_stage_skybox

        ; 6) Shared BG3 Road 1 tiles (<= 2560 B -> VRAM $7600, tiles $160..$1FF)
        RW a16
        lda     #CB_VRAM_BG3_ROAD1_TILES
        sta     z:ZPAD+0
        lda     #.loword(cb_bg3_road1_tiles_end)
        sec
        sbc     #.loword(cb_bg3_road1_tiles)
        tay
        ldx     #.loword(cb_bg3_road1_tiles)
        RW a8
        lda     #^cb_bg3_road1_tiles
        jsr     _cb_vram_dma_block

        ; 7) Shared BG3 64x32 map (4096 B -> VRAM $3000; preserves HUD rows 0..2 blank)
        RW a16
        lda     #CB_VRAM_BG3_MAP
        sta     z:ZPAD+0
        lda     #.loword(cb_bg3_road1_map_end)
        sec
        sbc     #.loword(cb_bg3_road1_map)
        tay
        ldx     #.loword(cb_bg3_road1_map)
        RW a8
        lda     #^cb_bg3_road1_map
        jsr     _cb_vram_dma_block

        ; 8) Persistent OBJ Smoke / Spray / Bottom HUD CHR (<= 4096 B -> VRAM $D000)
        RW a16
        lda     #CB_VRAM_OBJ_SMOKE_CHR
        sta     z:ZPAD+0
        lda     #.loword(cb_oam_smoke_chr_end)
        sec
        sbc     #.loword(cb_oam_smoke_chr)
        tay
        ldx     #.loword(cb_oam_smoke_chr)
        RW a8
        lda     #^cb_oam_smoke_chr
        jsr     _cb_vram_dma_block

        ; 9) Stage Palettes (CGRAM 1..23, 32..127) + OAM Palettes (CGRAM 128..255)
        pla                                     ; Pop initial stage_id
        jsl     cb_pal_load_stage_immediate
        jsl     cb_pal_upload_all_now

        ; 10) OAM Shadow + initial Pose 0 Ferrari CHR (-> VRAM $C000)
        jsl     cb_oam_init

        ; 11) 5-Channel HDMA tables & hardware registers + V-IRQ DMA state
        jsl     cb_hdma_init_empty_tables
        jsl     cb_hdma_init
        jsl     cb_ppu_virq_init_state

        ; ----------------------------------------------------------------------
        ; 12) Configure SNES Mode 1 (BG3 High), Aligned VRAM, OBJSEL & Windows
        ; ----------------------------------------------------------------------
        lda     #bgmode(BG_MODE_1, BG3_PRIO_HIGH, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(CB_VRAM_BG1_MAP, SC_SIZE_32X32)
        sta     BG1SC
        lda     #bgsc(CB_VRAM_BG2_MAP, SC_SIZE_64X64)
        sta     BG2SC
        lda     #bgsc(CB_VRAM_BG3_MAP, SC_SIZE_64X32)
        sta     BG3SC
        lda     #CB_BG12NBA_BUF0                ; $40: BG1=$0000, BG2=$8000
        sta     BG12NBA
        lda     #CB_BG34NBA_VAL                 ; $03: BG3=$6000 (+$100 -> $7000)
        sta     BG34NBA
        lda     #objsel(CB_VRAM_OBJ_BASE, OBJ_8x8_16x16, 0)
        sta     OBJSEL

        ; Initial BG3 scroll (overridden per-scanline by CH2 HDMA once enabled)
        stz     BG3HOFS
        stz     BG3HOFS
        lda     #<(-CB_ACTIVE_START_V)
        sta     BG3VOFS
        lda     #>(-CB_ACTIVE_START_V)
        sta     BG3VOFS

        ; Window 1 (inactive: WH0=$FF, WH1=$00; normal on BG2 only via CH4 HDMA)
        ; Static Window 2 (WH2=0, WH3=253; inverted on BG1 only -> clips X=254..255)
        lda     #$FF
        sta     WH0
        stz     WH1
        lda     #CB_WIN2_LEFT
        sta     WH2
        lda     #CB_WIN2_RIGHT
        sta     WH3
        lda     #CB_W12SEL_CFG                  ; $2C: BG1 W2 INV | BG2 W1 NORM
        sta     W12SEL
        stz     W34SEL
        stz     WOBJSEL
        stz     WBGLOG
        stz     WOBJLOG

        ; Main Screen: BG1 + BG2 + BG3 + OBJ enabled; Windows enabled on BG1 & BG2
        lda     #tm(ON, ON, ON, OFF, ON)
        sta     TM
        lda     #CB_TMW_CFG                     ; $03: BG1 & BG2 windowed
        sta     TMW
        stz     TS
        stz     TSW
        stz     CGSWSEL
        stz     CGADSUB

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ppu_enable_display
; Synchronizes cleanly to VBlank entry, arms 5-channel HDMA (HDMAEN = $1F),
; registers VBlank NMI + V=24/V=200 V-IRQ cadence, keeps z:SFX_inidisp = $80
; (forced blank during VBlank/V=1..24), and sets z:cb_target_inidisp = $0F for
; scanline 25 display open (guaranteeing vb == vd == fc from frame 1!).
; Preconditions: cb_ppu_init_all completed, DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_ppu_enable_display:
        RW_push set:a8i16
        lda     #CB_HDMA_MASK_ALL               ; $1F: CH0..CH4
        sta     z:cb_hdma_active_mask

        ; Keep z:SFX_inidisp = $80 so VBlankVector holds forced blank through V=1..24
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     z:SFX_inidisp
        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     z:cb_target_inidisp

        ; Synchronize to active display (V < 225) and arm NMI ONLY first!
        ; First V=225 NMI increments fc=1, arms HDMA ($1F), and enables V=24/V=200 IRQs
        ; so Frame 1 fires V=24 (vd=1) -> V=200 (vb=1) -> endFrame (fc=vb=vd=1)!
@wait_not_vbl:
        lda     HVBJOY
        bmi     @wait_not_vbl

        ; Clear any latched NMI/IRQ flags before enabling NMI
        lda     RDNMI
        lda     TIMEUP

        VBL_set cb_vblank_nmi
        IRQ_set CB_VIRQ_DISPLAY_V, cb_virq_display
        ldx     #104                            ; Lands in V=24 HBlank before V=25 fetch
        stx     HTIMEL
        lda     #(NMI_NMI_ON | NMI_JOY_ON)      ; First NMI enables H/V-IRQ + HDMA!
        sta     z:SFX_nmitimen
        sta     NMITIMEN
        cli

        RW_pull
        rtl
