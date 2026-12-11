; ==============================================================================
; cb_abi.i — Frozen Hardware & CPU<->GSU ABI Contract for CannonBall (FX3)
;
; Shared by BOTH 65816 (.s) and SuperFX 3 (.sgs/.i) translation units.
; Do NOT modify offsets, sizes, or register contracts without Coordinator sign-off.
; ==============================================================================

.ifndef ::__CB_ABI_DEFINED__
::__CB_ABI_DEFINED__ = 1

; ==============================================================================
; 1. Display, 2x1 HDMA Mosaic & V-IRQ Timing Constants
; ==============================================================================
CB_SCREEN_W             = 256           ; Active display width (px)
CB_SCREEN_H             = 176           ; Active display height (scanlines 25..200; 10:7 match to 320x224)
CB_LOGICAL_W            = 128           ; BG1 2x1 mosaic logical width (px)
CB_LOGICAL_H            = 176           ; BG1 2x1 mosaic logical height (px)
CB_GSU_SURFACE_W        = 256           ; Interleaved GSU plot width (even=row 2N, odd=row 2N+1)
CB_GSU_SURFACE_H        = 88            ; Interleaved GSU plot height (11 tiles/col)
CB_GSU_HEIGHT_MODE      = 128           ; FX3 SCMR height mode (16 tiles/col = 512 B stride)

CB_NUM_COLS             = 32            ; All 32 columns (0..31) eligible in dirty_col_mask
CB_TILES_PER_COL        = 11            ; 88 px / 8 px per tile
CB_COL_GSU_STRIDE       = $0200         ; 512 bytes/col in Bank $70 FB (16 tiles * 32 B)
CB_COL_DMA_BYTES        = $0160         ; 352 bytes/col DMA to VRAM (11 tiles * 32 B)
CB_COL_VRAM_WORDS       = $00B0         ; 176 words/col in VRAM

CB_ACTIVE_START_V       = 25            ; First visible scanline (24 top blank lines)
CB_ACTIVE_END_V         = 200           ; Last visible scanline (176 active lines)
CB_VIRQ_BLANK_V         = 201           ; Bottom V-IRQ: HDMAEN=0, INIDISP=$80, start DMA (86 blank lines!)
CB_VIRQ_DISPLAY_V       = 24            ; Top V-IRQ: restore INIDISP before line 25

CB_DMA_COL_CAP_STEADY   = 32            ; Single-VBlank zero-split capacity (31 cols = 10.9 KB)
CB_DMA_COL_CAP_FERRARI  = 32            ; 86 blank lines (~13.8 KB) fits BG1 + OBJ arena + OAM + CGRAM

; ==============================================================================
; 2. Hardware-Aligned 64 KB SNES VRAM Layout (Byte Addresses)
; ==============================================================================
CB_VRAM_BG1_BUF0        = $0000         ; 12 KB ($0000..$2FFF): BG1 Buffer 0 (32 cols x 12 tiles)
CB_VRAM_BG3_MAP         = $3000         ;  4 KB ($3000..$3FFF): BG3 64x32 Tilemap (HUD + Road 1)
CB_VRAM_BG1_BUF1        = $4000         ; 12 KB ($4000..$6FFF): BG1 Buffer 1 (32 cols x 12 tiles)
CB_VRAM_BG3_NBA         = $6000         ; BG34NBA $2000-aligned base (+$100 tiles -> $7000)
CB_VRAM_BG3_TILES       = $7000         ;  4 KB ($7000..$7FFF): BG3 2bpp tiles ($100..$1FF)
CB_VRAM_BG3_FONT_TILES  = $7000         ; 1.5 KB ($7000..$75FF): 96 ui_font_tiles ($100..$15F)
CB_VRAM_BG3_ROAD1_TILES = $7600         ; 2.5 KB ($7600..$7FFF): 160 Road 1 tiles ($160..$1FF)
CB_VRAM_BG2_TILES       = $8000         ; 12 KB ($8000..$AFFF): BG2 4bpp tiles (384 tiles)
CB_VRAM_BG1_MAP         = $B000         ;  2 KB ($B000..$B7FF): BG1 32x32 static col-major map
CB_VRAM_SCRATCH         = $B800         ;  2 KB ($B800..$BFFF): Reserved VRAM scratch
CB_VRAM_OBJ_BASE        = $C000         ;  8 KB ($C000..$DFFF): OBJ Name Table 0 (8x8 / 16x16)
CB_VRAM_OBJ_SMOKE       = $C800         ;  1 KB ($C800..$CBFF): 32 tiles ($40..$5F) smoke/spray/lights
CB_VRAM_OBJ_ARENA0      = $CC00         ;  2.5 KB ($CC00..$D5FF): 80 tiles ($60..$AF) Traffic OBJ Arena A
CB_VRAM_OBJ_ARENA1      = $D600         ;  2.5 KB ($D600..$DFFF): 80 tiles ($B0..$FF) Traffic OBJ Arena B
CB_OBJ_ARENA_TILES      = 80            ; 5 x 16-tile rows (128x40 px) per double-buffered traffic arena
CB_OBJ_ARENA_BYTES      = $0A00         ; 2,560 bytes max per traffic OBJ arena
CB_OBJ_ROW_BYTES        = $0200         ; 512 bytes per 16-tile OBJ row
CB_MAX_OBJ_VEHICLES     = 8             ; Up to 8 SuperFX-scaled traffic vehicles per frame
CB_VRAM_BG2_MAP         = $E000         ;  8 KB ($E000..$FFFF): BG2 64x64 Tilemap (sky + Road 0)

; Precomputed PPU register constants
CB_BG12NBA_BUF0         = $40           ; BG1=$0000, BG2=$8000
CB_BG12NBA_BUF1         = $42           ; BG1=$4000, BG2=$8000
CB_BG34NBA_VAL          = $03           ; BG3=$6000 ($6000 + $100*16 = $7000)
CB_BG3_TILE_BIAS        = $0100         ; Tile index offset for BG3 tiles in $7000..$7FFF
CB_BG3_ROAD1_TILE_BASE  = $0160         ; First Road 1 2bpp tile index ($160..$1FF)
CB_MOSAIC_BG1_2X        = $11           ; 2x mosaic enabled on BG1 only

; Hardware Window 1 (CH4 dynamic on BG2) & Static Window 2 (inverted on BG1)
CB_WIN2_LEFT            = 0             ; BG1 visible X >= 0
CB_WIN2_RIGHT           = 253           ; BG1 masked at X = 254..255 (2 px mosaic safety margin)
CB_W12SEL_CFG           = $2C           ; BG1: W2 ON + INV ($0C); BG2: W1 ON + NORM ($20)
CB_TMW_CFG              = $03           ; Window masking enabled on Main Screen BG1 & BG2

; 5-Channel HDMA Enable Mask (CH0..CH4)
CB_HDMA_MASK_ALL        = $1F           ; CH0=BG1 2x1, CH1=BG2, CH2=BG3, CH3=CGRAM0, CH4=WH0/WH1
CB_HDMA_MASK_BG1_ONLY   = $01           ; Phase 0 / static test mode (CH0 only)

; ==============================================================================
; 3. 256-Color CGRAM & Under-BG1 OAM Contracts
; ==============================================================================
CB_CGRAM_BACKDROP       = 0             ; Driven per scanline by CH3 HDMA
CB_CGRAM_BG1_PAL        = 0             ; CGRAM 0..15: BG1 Pal 0 (15-color stage sprite palette)
CB_CGRAM_BG3_ROAD1_LT   = 16            ; CGRAM 16..19: BG3 Pal 4 (Road 1 light stripe)
CB_CGRAM_BG3_ROAD1_DK   = 20            ; CGRAM 20..23: BG3 Pal 5 (Road 1 dark stripe)
CB_CGRAM_BG3_HUD        = 24            ; CGRAM 24..27: BG3 Pal 6 (top HUD)
CB_CGRAM_BG3_ALERT      = 28            ; CGRAM 28..31: BG3 Pal 7 ("MSU-1 REQUIRED" alert)
CB_CGRAM_BG2_BASE       = 32            ; CGRAM 32..127: BG2 Pal 2..7 (skybox + Road 0)
CB_CGRAM_OBJ_BASE       = 128           ; CGRAM 128..255: OBJ Pal 0..7 (Ferrari, passengers, smoke, vehicles)
CB_OAM_PAL_FERRARI      = 0             ; CGRAM 128..143: Ferrari body (2 brake RGBs toggled in-place)
CB_OAM_PAL_PASSENGERS   = 1             ; CGRAM 144..159: Male driver + blonde passenger (0xA6EC)
CB_OAM_PAL_SMOKE        = 2             ; CGRAM 160..175: Tire smoke / water spray / start lights
CB_OAM_PAL_VEH_BASE     = 3             ; CGRAM 176..255: OBJ Pal 3..7 (5 dynamic unquantized traffic pals)

CB_BG3_PAL_ROAD1_LT     = 4
CB_BG3_PAL_ROAD1_DK     = 5
CB_BG3_PAL_HUD          = 6
CB_BG3_PAL_ALERT        = 7

; OAM Priority & Slot Partitioning (OAM attr byte bits 5..4: $20 = Prio 2, $30 = Prio 3)
CB_OAM_ATTR_PRIO2       = $20           ; Above BG2 Low (Road 0), below BG1 High (sprites)
CB_OAM_ATTR_PRIO3       = $30           ; Above all BG layers except BG3 High
CB_OAM_SLOT_SMOKE       = 0             ; Slots  0..15: rear-wheel tire smoke / water spray (Prio 2)
CB_OAM_COUNT_SMOKE      = 16
CB_OAM_SLOT_FERRARI     = 16            ; Slots 16..47: Ferrari + passengers (Prio 2, latched on flip)
CB_OAM_COUNT_FERRARI    = 32
CB_OAM_SLOT_HUD         = 48            ; Slots 48..127: bottom HUD gauges / start lights (Prio 3)
CB_OAM_COUNT_HUD        = 80

; ==============================================================================
; 4. SuperFX 3 (FX3) Hardware Register Constants
; ==============================================================================
CB_GSU_PBR              = $03           ; GSUCODE ROM bank ($03:8000)
CB_GSU_ROMBR_LUT        = $04           ; GSUDATA ROM bank ($04:8000)
CB_GSU_SCBR_FB0         = $08           ; $70:2000 ($08 * $0400)
CB_GSU_SCBR_FB1         = $18           ; $70:6000 ($18 * $0400)
CB_GSU_SCBR_OBJ0        = $36           ; $70:D800 ($36 * $0400): Pass 2 OBJ Traffic Arena 0 (80 tiles)
CB_GSU_SCBR_OBJ1        = $39           ; $70:E400 ($39 * $0400): Pass 2 OBJ Traffic Arena 1 (80 tiles)
CB_GSU_SCMR_RUN         = $19           ; RON=1, RAN=1, HT=128 (00), MD=4bpp (01)
CB_GSU_SCMR_OBJ         = $3D           ; RON=1, RAN=1, HT=OBJ (11), MD=4bpp (01) — 16-tile row stride
CB_GSU_SCMR_CPU         = $00           ; RON=0, RAN=0 — clear before CPU read/DMA (Mesen CE)
CB_GSU_CFGR             = $A0           ; Mask GSU IRQ ($80) + Fast Multiply ($20)
CB_GSU_CLSR             = $01           ; 21.47 MHz high-speed clock
CB_CMODE_NORMAL         = $00           ; Color 0 transparent
CB_CMODE_PLOT0          = $01           ; Color 0 opaque (used by cb_punch_ferrari_mask)

; ==============================================================================
; 5. Bank $70 / $71 FX3 SRAM Memory Map (16-bit GSU offsets & 24-bit CPU addrs)
; ==============================================================================
CB_SRAM_ZP_OFF          = $0000         ; $70:0000..$70:007F (128 B lms/sms fast GSU scratch)
CB_SRAM_STACK_OFF       = $0080         ; $70:0080..$70:01FF (384 B gsu_stack_ram)
CB_SRAM_STACK_SIZE      = $0180

CB_SRAM_DESC_OFF        = $0200         ; $70:0200..$70:05FF (1 KB CannonballSceneDesc)
CB_SRAM_OUT0_OFF        = $0600         ; $70:0600..$70:10FF (2,816 B HDMA + dirty_mask + OAM latch 0)
CB_SRAM_OUT1_OFF        = $1100         ; $70:1100..$70:1BFF (2,816 B HDMA + dirty_mask + OAM latch 1)
CB_SRAM_OUT_STRIDE      = $0B00         ; 2,816 bytes per double-buffered output slot
CB_SRAM_CLIP_Y_OFF      = $1C00         ; $70:1C00..$70:1CBF (192 B hill-crest clip_y[192])

CB_SRAM_FB0_OFF         = $2000         ; $70:2000..$70:5FFF (16 KB, 32 cols x 512 B stride)
CB_SRAM_FB1_OFF         = $6000         ; $70:6000..$70:9FFF (16 KB, 32 cols x 512 B stride)

CB_SRAM_OT_HEAD_OFF     = $A000         ; $70:A000..$70:A1FF (256 Z-bucket head ptrs, 512 B)
CB_SRAM_QUEUE_OFF       = $A200         ; $70:A200..$70:B1FF (128 x 32 B sprite render queue)
CB_SRAM_COLL_LIST_OFF   = $B280         ; $70:B280..$70:B28F (+0=cnt 0..4, +2..+8=slot offsets)
CB_SRAM_CREST_FB_OFF    = $B290         ; $70:B290..$70:B295 (+0=crest_top, +2=crest_row, +4=valid)
CB_SRAM_RAW_SCENERY_OFF = $B400         ; $70:B400..$70:B8FF (80 x 16 B CbWorldSprite raw queue)
CB_SRAM_ROAD_SCR_OFF    = $C000         ; $70:C000..$70:D7FF (6 KB GSU road scratch)
CB_SRAM_OBJ_FB0_OFF     = $D800         ; $70:D800..$70:E1FF (2.5 KB Pass 2 OBJ Traffic Arena 0)
CB_SRAM_OBJ_FB1_OFF     = $E400         ; $70:E400..$70:EDFF (2.5 KB Pass 2 OBJ Traffic Arena 1)
CB_SRAM_OBJ_QUEUE_OFF   = $F000         ; $70:F000..$70:F0FF (8 x 32 B CbObjVehicleCmd queue)
CB_SRAM_RAW_TRAFFIC_OFF = $F100         ; $70:F100..$70:F17F (8 x 16 B CbRawTraffic input -> FX3)
CB_SRAM_OBJ_OAM_OUT_OFF = $F200         ; $70:F200..$70:F27F (8 x 16 B CbObjOamOut sorted output <- FX3)

; 24-bit CPU long addresses
CB_DESC_LONG            = $700000 + CB_SRAM_DESC_OFF
CB_OUT0_LONG            = $700000 + CB_SRAM_OUT0_OFF
CB_OUT1_LONG            = $700000 + CB_SRAM_OUT1_OFF
CB_CLIP_Y_LONG          = $700000 + CB_SRAM_CLIP_Y_OFF
CB_FB0_LONG             = $700000 + CB_SRAM_FB0_OFF
CB_FB1_LONG             = $700000 + CB_SRAM_FB1_OFF
CB_OT_HEAD_LONG         = $700000 + CB_SRAM_OT_HEAD_OFF
CB_QUEUE_LONG           = $700000 + CB_SRAM_QUEUE_OFF
CB_COLL_LIST_LONG       = $700000 + CB_SRAM_COLL_LIST_OFF
CB_CREST_FB_LONG        = $700000 + CB_SRAM_CREST_FB_OFF
CB_RAW_SCENERY_LONG     = $700000 + CB_SRAM_RAW_SCENERY_OFF
CB_OBJ_FB0_LONG         = $700000 + CB_SRAM_OBJ_FB0_OFF
CB_OBJ_FB1_LONG         = $700000 + CB_SRAM_OBJ_FB1_OFF
CB_OBJ_QUEUE_LONG       = $700000 + CB_SRAM_OBJ_QUEUE_OFF
CB_RAW_TRAFFIC_LONG     = $700000 + CB_SRAM_RAW_TRAFFIC_OFF
CB_OBJ_OAM_OUT_LONG     = $700000 + CB_SRAM_OBJ_OAM_OUT_OFF
CB_HISCORE_LONG         = $71FF80       ; $71:FF80..$71:FFFF (128 B persistent SRAM)

; Extra CannonballSceneDesc::road_reserved (+$5C..+$5F) offsets
CB_DESC_RAW_TRAFFIC_CNT = $005C         ; +$5C: uint16 active CbRawTraffic count at $70:F100 (0..8)
CB_DESC_SPLIT_STATE     = $005E         ; +$5E: uint16 rd_split_state / road extra flags

; Output Buffer Internal Offsets (within CB_SRAM_OUT0_OFF / CB_SRAM_OUT1_OFF)
; Each 192-line HDMA table uses: 16-line blank skip + 96 continuous + 96 continuous + $00 end
;   Mode 3 (4 B/line): (1+4) + (1+384) + (1+384) + 1 = 776 B (padded to 784 B = $0310)
;   Mode 1 (2 B/line): (1+2) + (1+192) + (1+192) + 1 = 390 B (padded to 400 B = $0190)
CB_HDMA_CH1_SIZE        = $0310         ; 784 B (BG2HOFS/BG2VOFS)
CB_HDMA_CH2_SIZE        = $0310         ; 784 B (BG3HOFS/BG3VOFS)
CB_HDMA_CH3_SIZE        = $0310         ; 784 B (CGADD/CGDATA -> CGRAM[0])
CB_HDMA_CH4_SIZE        = $0190         ; 400 B (WH0/WH1 -> BG2 inner-curb mask)

CB_OUT_CH1_OFF          = $0000
CB_OUT_CH2_OFF          = $0310
CB_OUT_CH3_OFF          = $0620
CB_OUT_CH4_OFF          = $0930
CB_OUT_DIRTY_LO_OFF     = $0AC0         ; uint16 bitmask cols  0..15
CB_OUT_DIRTY_HI_OFF     = $0AC2         ; uint16 bitmask cols 16..31
CB_OUT_OAM_LATCH_OFF    = $0AC4         ; 32 B CbOamLatch snapshot
CB_OUT_FRAME_ID_OFF     = $0AE4         ; uint16 rendered frame id
CB_OUT_DIRTY_CNT_OFF    = $0AE6         ; uint16 popcount(dirty_col_mask)
CB_OUT_SPR_CNT_OFF      = $0AE8         ; uint16 sprites blitted
CB_OUT_HORIZON_Y_OFF    = $0AEA         ; uint16 effective horizon Y (0..191)

; ==============================================================================
; 6. Command, Road Control & Sprite Flag Enums
; ==============================================================================
CB_CMD_NOP              = $0000
CB_CMD_TEST_GRID        = $0001         ; Phase 0 diagnostic 2x1 mosaic pattern
CB_CMD_RENDER_FRAME     = $0002         ; Pass 1: road projection + BG1 scenery OT + punch mask
CB_CMD_CLEAR_FB         = $0003         ; Clear active back-buffer only
CB_CMD_RENDER_OBJ       = $0004         ; Pass 2: SCMR=$3D native 1x1 OBJ traffic vehicle blitter

CB_FLAG_DRAW_ROAD       = $0001
CB_FLAG_DRAW_SPRITES    = $0002
CB_FLAG_PUNCH_MASK      = $0004
CB_FLAG_CLEAR_FB        = $0008

; Matches CannonBall ORoad::road_ctrl (ref/cannonball/src/main/engine/oroad.hpp)
CB_ROAD_OFF             = 0
CB_ROAD_R0              = 1
CB_ROAD_R1              = 2
CB_ROAD_BOTH_P0         = 3
CB_ROAD_BOTH_P1         = 4
CB_ROAD_BOTH_P0_INV     = 5
CB_ROAD_BOTH_P1_INV     = 6
CB_ROAD_R0_SPLIT        = 7
CB_ROAD_R1_SPLIT        = 8

; Sprite Render Queue limits & flags
CB_MAX_SPRITES          = 128           ; >= OSprites::JUMP_ENTRIES_TOTAL (122)
CB_MAX_RAW_SCENERY      = 80            ; Max world-space scenery entries at $70:B400
CB_OT_BUCKETS           = 256           ; 256-bucket Z-radix Ordering Table

CB_SPR_FLAG_HFLIP       = $0001
CB_SPR_FLAG_SHADOW      = $0002
CB_SPR_FLAG_CLIP_HILL   = $0004
CB_SPR_FLAG_ZOOM2       = $0008         ; Half-scale zoom in CbWorldSprite (stripped before blit)
CB_SPR_FLAG_FAST_2Y     = $0008         ; Distant CbSpriteCmd (zb > 175): 1-row/pair fast blit
CB_SPR_FLAG_NO_WIDE     = $0010         ; Do not apply road_width>>1 X offset (arches/towers)
CB_SPR_FLAG_PRECLIPPED  = $0010         ; Unclipped CbSpriteCmd from FX3 proj (fast blit path)
CB_SPR_FLAG_COLLIDABLE  = $0020         ; Roadside bump collision enabled (checked by CPU)
CB_SPR_FLAG_ENABLED     = $0080

; ROM Bank Constants (4 MB Mode $30 Map.cfg)
CB_ROM_BANK_SPR_A_START = $48           ; $48..$5F (24 x 64 KB linear FX sprites)
CB_ROM_BANK_SPR_B_START = $60           ; $60..$6E (15 x 64 KB linear FX sprites)
CB_ROM_BANK_MASK_DIR    = $6F           ; $6F: sprite descriptor directory + Ferrari 1-bit masks
CB_ROM_BANK_SNES_START  = $F0           ; $F0..$FF (16 x 64 KB 65816-only assets)

; Battery SRAM High-Score Magic ($71:FF80)
CB_HISCORE_MAGIC_LO     = $4243         ; "CB"
CB_HISCORE_MAGIC_HI     = $524F         ; "OR"

; ==============================================================================
; 7. Frozen Shared Struct Definitions (All Fields 16-Bit Word Aligned)
; ==============================================================================

; OAM Latch Snapshot (32 bytes) — applied on BG12NBA flip by cb_latch_ferrari_oam
.struct CbOamLatch
        ferrari_x       .word           ; +00: Signed screen X (0..255)
        ferrari_y       .word           ; +02: Signed screen Y (0..191)
        ferrari_pose    .word           ; +04: Steering/pitch/hill frame index
        ferrari_flags   .word           ; +06: Bit 0=HFLIP, Bit 1=brake, Bit 2=visible
        smoke_l_x       .word           ; +08: Left wheel smoke/spray X
        smoke_l_y       .word           ; +0A: Left wheel smoke/spray Y
        smoke_l_frame   .word           ; +0C: Left smoke frame ($FFFF = hidden)
        smoke_r_x       .word           ; +0E: Right wheel smoke/spray X
        smoke_r_y       .word           ; +10: Right wheel smoke/spray Y
        smoke_r_frame   .word           ; +12: Right smoke frame ($FFFF = hidden)
        reserved        .res 12         ; +14..+1F: Pad to 32 bytes
.endstruct

; CPU -> GSU Scene Render Descriptor at $70:0200 (128 bytes)
.struct CannonballSceneDesc
        ; Header / Control (+00..+1F, 32 bytes)
        cmd             .word           ; +00: CB_CMD_*
        flags           .word           ; +02: CB_FLAG_*
        frame_id        .word           ; +04: 60 Hz frame counter
        back_buf        .word           ; +06: 0 -> FB0/OUT0, 1 -> FB1/OUT1
        stage_id        .word           ; +08: 0..14
        stage_lookup    .word           ; +0A: CannonBall stage_lookup_off
        sprite_count    .word           ; +0C: Active entries in cb_render_queue (0..128)
        z_player        .word           ; +0E: Z-bucket split (Far: Z > z_player, Near: Z <= z_player)
        ferrari_mask_id .word           ; +10: Ferrari 1-bit cutout mask ID in Bank $6F
        ferrari_mask_x  .word           ; +12: Mask X in logical coords (0..127)
        ferrari_mask_y  .word           ; +14: Mask Y in screen scanlines (0..191)
        ferrari_mask_fl .word           ; +16: Bit 0=HFLIP, Bit 1=enable mask punch
        obj_veh_count   .word           ; +18: Active entries in CbObjVehicleCmd queue (0..8)
        obj_tile_rows   .word           ; +1A: Allocated 16-tile rows in OBJ arena (0..5)
        raw_scenery_cnt .word           ; +1C: Active CbWorldSprite scan count at $70:B400 (0..80)
        scenery_z_speed .word           ; +1E: Scenery Z-advance speed (0=hold, >0=FX3 advances z_val)

        ; ORoad Projection Inputs (+20..+5F, 64 bytes)
        road_pos_lo     .word           ; +20: road_pos low 16 bits
        road_pos_hi     .word           ; +22: road_pos high 16 bits
        road_pos_fine   .word           ; +24: stripe alternation phase
        road_ctrl       .word           ; +26: CB_ROAD_* (0..8)
        road_width      .word           ; +28: road_width >> 16 (0=3-lane, $D4=6-lane, >$F0=split)
        car_x           .word           ; +2A: signed car X offset
        horizon_y       .word           ; +2C: target horizon scanline (0..191)
        horizon_base    .word           ; +2E: base horizon Y offset ($240 Stage 1)
        height_lookup   .word           ; +30: hill spline index
        road_data_off   .word           ; +32: road curve segment offset
        sky_hscroll     .word           ; +34: BG2 skybox horizontal scroll
        sky_vscroll     .word           ; +36: BG2 skybox vertical scroll
        spline_bank     .word           ; +38: Stage road spline ROM bank ($85..$8F)
        spline_addr     .word           ; +3A: Stage road spline ROM offset
        sky_col_top     .word           ; +3C: BGR555 top sky backdrop
        sky_col_mid     .word           ; +3E: BGR555 mid sky backdrop
        sky_col_horizon .word           ; +40: BGR555 horizon backdrop
        gnd_col_light   .word           ; +42: BGR555 light off-road stripe
        gnd_col_dark    .word           ; +44: BGR555 dark off-road stripe
        road_reserved   .res 26         ; +46..+5F

        ; OAM Latch Snapshot (+60..+7F, 32 bytes)
        oam_latch       .tag CbOamLatch ; +60..+7F
.endstruct

; Sprite Render Queue Command at $70:A200 (32 bytes per entry, max 128 entries)
.struct CbSpriteCmd
        next_ptr        .word           ; +00: GSU OT intrusive linked-list next pointer (0=end)
        z_bucket        .word           ; +02: Z sort key (0=nearest .. 255=farthest)
        screen_x        .word           ; +04: Signed logical X (0..127, 2x1 mosaic space)
        screen_y        .word           ; +06: Signed screen Y (0..191)
        dst_w           .word           ; +08: Scaled logical width (1..128)
        dst_h           .word           ; +0A: Scaled screen height (1..192)
        src_bank        .word           ; +0C: Unpacked 1B/px ROM bank ($48..$6E)
        src_addr        .word           ; +0E: 16-bit ROM offset within src_bank
        src_w           .word           ; +10: Source texel width (bytes per row)
        src_h           .word           ; +12: Source texel height (rows)
        u_step          .word           ; +14: Q8.8 horizontal texel step (src_w / dst_w)
        v_step          .word           ; +16: Q8.8 vertical texel step (src_h / dst_h)
        flags           .word           ; +18: CB_SPR_FLAG_*
        clip_bottom     .word           ; +1A: Optional pre-clip bottom Y (default 176)
        reserved        .res 4          ; +1C..+1F: Pad to 32 bytes
.endstruct

; Raw World-Space Scenery Sprite at $70:B400 (16 bytes per entry, max 80 entries)
; Written by 65816 cb_olevelobjs_tick; projected to CbSpriteCmd ($70:A200) by FX3
; cb_sprite_project_world immediately after cb_road_render_frame (zero 1-frame lag!).
.struct CbWorldSprite
        desc_id         .word           ; +00: Index into Bank $6F cb_sprite_desc_table
        xw              .word           ; +02: Signed base world X offset
        yw              .word           ; +04: Unsigned upward elevation in source pixels (0..255)
        z_half          .word           ; +06: Perspective depth z_half (0=free/inactive, 1..255=active)
        flags           .word           ; +08: CB_SPR_FLAG_HFLIP/SHADOW/CLIP_HILL/ZOOM2/NO_WIDE/COLLIDABLE
        draw_props      .word           ; +0A: 9-mode anchor nibble (0..15, default 8=bot-center)
        z_val           .word           ; +0C: Q8.8 fixed-point z_half (advanced in-place by FX3)
        bumped          .word           ; +0E: 1 if already bumped Ferrari on this pass
.endstruct

; Pass 2 SuperFX OBJ Vehicle Command at $70:F000 (32 bytes per entry, max 8 entries)
.struct CbObjVehicleCmd
        arena_x         .word           ; +00: Dest X in 128x40 OBJ arena (multiple of 8, 0..120)
        arena_y         .word           ; +02: Dest Y in 128x40 OBJ arena (multiple of 8, 0..32)
        dst_w           .word           ; +04: Scaled native width (1..64 px)
        dst_h           .word           ; +06: Scaled height (1..40 px, pre-clipped to clip_y)
        src_bank        .word           ; +08: Raw unquantized 4bpp traffic ROM bank ($48..$6E)
        src_addr        .word           ; +0A: 16-bit ROM offset within src_bank
        src_w           .word           ; +0C: Source texel width
        src_h           .word           ; +0E: Source texel height
        u_step          .word           ; +10: Q8.8 horizontal texel step
        v_step          .word           ; +12: Q8.8 vertical texel step
        flags           .word           ; +14: CB_SPR_FLAG_HFLIP / CB_SPR_FLAG_ENABLED
        z_bucket        .word           ; +16: Z bucket for Pass 1 conditional BG1 silhouette punch
        screen_lx       .word           ; +18: Signed BG1 logical X (0..127) for Pass 1 punch
        screen_y        .word           ; +1A: Signed screen Y (0..175) for Pass 1 punch
        punch_lw        .word           ; +1C: Logical width (dst_w >> 1) for Pass 1 punch
        reserved        .word           ; +1E: Pad to 32 bytes
.endstruct

; Raw Traffic Vehicle Input at $70:F100 (16 bytes per entry, max 8 entries)
; Written by 65816 cb_otraffic_tick; projected/sorted/packed by FX3 cb_obj_project_traffic
.struct CbRawTraffic
        desc_id         .word           ; +00: Raw traffic descriptor ID (150..197)
        xw              .word           ; +02: Signed world X offset
        z_half          .word           ; +04: Perspective depth z_half (1..255; 0=inactive)
        flags           .word           ; +06: CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_ENABLED
        pal_idx         .word           ; +08: Index into cb_obj_vehicle_pals (0..20)
        veh_type        .word           ; +0A: Vehicle class (0..5)
        road_side       .word           ; +0C: 0=Road0/highway, 1=Road1 RHS split anchor
        reserved        .word           ; +0E: Pad to 16 bytes
.endstruct

; Sorted Projected Traffic OAM Metadata at $70:F200 (16 bytes per entry, max 8 entries)
; Written by FX3 cb_obj_project_traffic in ascending z_bucket (nearest-first) order
.struct CbObjOamOut
        sx              .word           ; +00: Signed native screen X
        sy              .word           ; +02: Signed screen Y (0..175)
        w               .word           ; +04: Scaled native width (8..64)
        h               .word           ; +06: Hill-clipped visible height (1..40)
        z_bucket        .word           ; +08: 255 - z_half (0=nearest..255=farthest)
        tile_off        .word           ; +0A: (ty << 4) | tx in 16x5 OBJ arena (0..79)
        pal_idx         .word           ; +0C: Passthrough cb_obj_vehicle_pals index
        veh_type        .word           ; +0E: Passthrough vehicle class (0..5)
.endstruct

; ROM Sprite Descriptor Directory Entry in Bank $6F (16 bytes)
.struct CbSpriteDesc
        rom_bank        .word           ; +00: FX linear bank ($48..$6E)
        rom_addr        .word           ; +02: 16-bit offset in rom_bank
        width           .word           ; +04: Texel width
        height          .word           ; +06: Texel height
        anchor_x        .word           ; +08: Signed anchor X
        anchor_y        .word           ; +0A: Signed anchor Y
        flags           .word           ; +0C: Default flags
        reserved        .word           ; +0E: Pad to 16 bytes
.endstruct

; ==============================================================================
; 8. Standalone FX3 MERGE-Free Q8.8 Fixed-Point Multiply Macro
;    (Replaces gsu_vector.i::condensed_lmult so GSUCODE never pulls 3D vectors)
; ==============================================================================
; Multiplies St by r6 as signed Q8.8 fixed-point numbers and packs result into D.
; In:       St = source register (St != r4), r6 = multiplicand, D = dest (D != r4, D != r6)
; Out:      D = 16-bit signed Q8.8 fixed-point product
; Clobbers: r4, D, flags
.macro cb_lmult St, D
    .if .not(.blank({St}))
        from    St
    .endif
    .if .not(.blank({D}))
        to      D
    .endif
        lmult                   ; D = high 16 bits, r4 = low 16 bits of signed 32-bit product
        with    r4
        hib                     ; r4 = (low >> 8) & $00FF
        with    D
        lob                     ; D  = (high & $00FF)
        with    D
        swap                    ; D  = (high & $00FF) << 8
        with    D
        or      r4              ; D  = ((high & $00FF) << 8) | ((low >> 8) & $00FF)
.endmacro

.endif ; __CB_ABI_DEFINED__
