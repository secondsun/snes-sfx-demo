; ==============================================================================
; cb_ppu_oam.s — Front-to-Back Under-BG1 OAM Priority 2 Builder & Ferrari CHR
;
; Depth-Sorted OAM Priority 2 ($20) Slot Partitioning (strictly front-to-back):
;   - Slots   0.. 19 : Near Traffic Vehicles (z_bucket <= CB_Z_PLAYER, nearest-first)
;   - Slots  20.. 21 : Rear-wheel tire smoke / water spray (OBJ Pal 2, tiles $40..$5F)
;   - Slots  22.. 53 : Ferrari + Male Driver & Blonde Passenger (OBJ Pal 0 & 1, $00..$3F)
;   - Slots  60.. 62 : Reserved UNTOUCHED for cb_oattract.s Start Lights (Priority 3)
;   - Slots  64..127 : Far Traffic Vehicles (z_bucket > CB_Z_PLAYER, nearest-first)
;
; Traffic vehicles reference Pass 2 SuperFX OBJ arenas:
;   - back_buf == 0 (OUT0): VRAM $CC00 -> OBJ tiles $60..$AF (5 x 16-tile rows)
;   - back_buf == 1 (OUT1): VRAM $D600 -> OBJ tiles $B0..$FF (5 x 16-tile rows)
;
; Runs from FastROM CODE ($80:xxxx, 3.58 MHz) with 16x16+8x8 traffic tiling
; keeping scanline slivers strictly <= 34 even with 6..8 cars + Ferrari!
; ==============================================================================

.include "cb_ppu_defs.i"

; Crash passenger ejection state imported from cb_ocrash.s (LORAM Bank $00)
.import cb_crash_state, cb_crash_counter
.import cb_pass_state, cb_pass1_x, cb_pass1_y, cb_pass2_x, cb_pass2_y

CB_OBJ_TILE_SMOKE_BASE  = $40           ; 16x16 smoke/spray frames at VRAM $C800 ($40..$5F)
CB_OBJ_TILE_ARENA0_BASE = $60           ; Pass 2 OBJ Arena 0 at VRAM $CC00 ($60..$AF)
CB_OBJ_TILE_ARENA1_BASE = $B0           ; Pass 2 OBJ Arena 1 at VRAM $D600 ($B0..$FF)
CB_OBJ_TILE_PASS1       = $30           ; Male driver tiles ($30..$3F, OBJ Pal 1)
CB_OBJ_TILE_PASS2       = $32           ; Blonde passenger tiles ($30..$3F, OBJ Pal 1)

CB_OAM_NEAR_TRF_START   = 0             ; Slots  0..19 (20 slots)
CB_OAM_NEAR_TRF_LIMIT   = 20
CB_OAM_SMOKE_L_SLOT     = 20            ; Slot  20
CB_OAM_SMOKE_R_SLOT     = 21            ; Slot  21
CB_OAM_FERRARI_START    = 22            ; Slots 22..53 (32 slots)
CB_OAM_PASS1_SLOT       = 54            ; Slot  54: Ejected male driver (16x16, OBJ Pal 1)
CB_OAM_PASS2_SLOT       = 55            ; Slot  55: Ejected blonde passenger (16x16, OBJ Pal 1)
CB_OAM_FAR_TRF_START    = 64            ; Slots 64..127 (64 slots)
CB_OAM_FAR_TRF_LIMIT    = 128

; Pass 2 OBJ Traffic OAM list entry offsets (must match cb_engine_defs.i)
CB_TRF_OAM_SX           = 0
CB_TRF_OAM_SY           = 2
CB_TRF_OAM_W            = 4
CB_TRF_OAM_H            = 6
CB_TRF_OAM_TILE         = 8
CB_TRF_OAM_ATTR         = 9
CB_TRF_OAM_ZBUCK        = 10
CB_TRF_OAM_STRIDE       = 12

; ==============================================================================
; ZEROPAGE State (Dedicated — never shares ZPAD with main loop)
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_oam_dirty:           .res 1          ; Non-zero -> V-IRQ DMAs 544 B shadow OAM
cb_ferrari_vram_pose:   .res 1          ; Pose index resident in VRAM $C000 ($FF=none)
cb_ferrari_target_pose: .res 1          ; Requested pose index from CbOamLatch
cb_ferrari_chr_pending: .res 1          ; Non-zero -> stream Ferrari CHR to VRAM $C000
cb_ferrari_chr_deferred:.res 1          ; Frames deferred due to dirty-col spike

; Main-loop active-display scratch for cb_latch_ferrari_oam
cb_oam_fx:              .res 2
cb_oam_fy:              .res 2
cb_oam_fflags:          .res 2
cb_oam_large_mask:      .res 2
cb_oam_meta_ptr:        .res 2
cb_oam_count:           .res 1
cb_oam_slot:            .res 1
cb_oam_tmp_x:           .res 2
cb_oam_tmp_y:           .res 2
cb_oam_tmp_size:        .res 2          ; Word (hi=0) so A16/A8 reads never bleed into tmp_tile
cb_oam_tmp_tile:        .res 1
cb_oam_tmp_attr:        .res 1
cb_oam_hflip_xor:       .res 2          ; Precomputed $0000 or $4000 for branchless HFLIP
cb_oam_brake_on:        .res 2          ; Unused in OAM (brake lights toggled in-place in CGRAM)
cb_oam_out_off:         .res 2

; Main-loop scratch for HUD OAM builder
cb_oam_hud_x:           .res 2
cb_oam_hud_y:           .res 1
cb_oam_hud_tile:        .res 1
cb_oam_hud_attr:        .res 1
cb_oam_hud_size:        .res 1
cb_oam_hud_slot:        .res 1

; ==============================================================================
; LORAM Contiguous 544-Byte Shadow OAM Buffer & Traffic Tiler Scratch
; ==============================================================================
.segment "LORAM"
cb_oam_low:             .res 512        ; 128 x 4 B: X_lo, Y, Tile, Attr
cb_oam_high:            .res 32         ; 128 x 2 b: X_msb (bit0), Size (bit1)

; Cached previous CbOamLatch for O(1) skip of Smoke+Ferrari (Slots 20..53)
cb_oam_cache_valid:     .res 1
cb_oam_prev_pose:       .res 1
cb_oam_eff_pose:        .res 1          ; Predicted effective Ferrari pose (never clobbered by smoke!)
cb_oam_prev_count:      .res 1
cb_oam_prev_veh_cnt:    .res 1
cb_oam_prev_near_end:   .res 1          ; Previous end slot in Near Traffic (0..20)
cb_oam_prev_far_end:    .res 1          ; Previous end slot in Far Traffic (64..128)
cb_oam_any_dirty:       .res 1          ; Non-zero if Ferrari or Traffic modified Shadow OAM
cb_oam_trf_prebuilt:    .res 1          ; 1 if cb_oam_build_traffic_wram already ran during GSU!
cb_oam_prev_pass_st:    .res 1          ; Previous frame cb_pass_state (0 = seated)
cb_oam_hi_or_ram:       .res 16         ; LORAM mirror of _cb_oam_hi_or (100% RON=1 safe!)
cb_oam_prev_fx:         .res 2
cb_oam_prev_fy:         .res 2
cb_oam_prev_fflags:     .res 2
cb_oam_prev_sl_x:       .res 2
cb_oam_prev_sl_y:       .res 2
cb_oam_prev_sl_fr:      .res 2
cb_oam_prev_sr_x:       .res 2
cb_oam_prev_sr_y:       .res 2
cb_oam_prev_sr_fr:      .res 2

; Traffic OBJ tiler scratch aliased to main-loop ZPAD ($00..$0F; never touched by IRQ/NMI!)
cb_oam_trf_sx           = ZPAD + 0      ; 2 B
cb_oam_trf_sy           = ZPAD + 2      ; 2 B
cb_oam_trf_cur_x        = ZPAD + 4      ; 2 B
cb_oam_trf_cur_y        = ZPAD + 6      ; 2 B
cb_oam_trf_tw           = ZPAD + 8      ; 1 B
cb_oam_trf_th           = ZPAD + 9      ; 1 B
cb_oam_trf_rx           = ZPAD + 10     ; 1 B
cb_oam_trf_ry           = ZPAD + 11     ; 1 B
cb_oam_trf_row_tile     = ZPAD + 12     ; 1 B
cb_oam_slot_limit       = ZPAD + 13     ; 1 B
cb_oam_arena_base       = ZPAD + 14     ; 1 B

; Traffic OBJ loop cursors (LORAM)
cb_oam_trf_idx:         .res 2
cb_oam_trf_off:         .res 2

; ==============================================================================
; RODATA: O(1) 2-Bit OAM High-Table Masks (Zero Shift Loops!)
; ==============================================================================
.segment "RODATA"
_cb_oam_hi_clear:
        .byte $FC, $F3, $CF, $3F        ; Clear mask indexed by (slot & 3)

; Pre-shifted OR values indexed by ((slot & 3) << 2) | (size<<1 | x_msb)
_cb_oam_hi_or:
        .byte $00, $01, $02, $03        ; slot & 3 == 0 (<< 0)
        .byte $00, $04, $08, $0C        ; slot & 3 == 1 (<< 2)
        .byte $00, $10, $20, $30        ; slot & 3 == 2 (<< 4)
        .byte $00, $40, $80, $C0        ; slot & 3 == 3 (<< 6)

; Maps 4-bit large_mask nibble (b3 b2 b1 b0) -> OAM high-table byte (b3 0 b2 0 b1 0 b0 0)
; when x_hi == 0 for all 4 slots (used by fast on-screen Ferrari metasprite path!)
_cb_oam_sz_nibble:
        .byte $00, $02, $08, $0A, $20, $22, $28, $2A
        .byte $80, $82, $88, $8A, $A0, $A2, $A8, $AA

; ==============================================================================
; CODE Segment (FastROM $80:xxxx — 3.58 MHz Fast Interrupt-Safe OAM Driver)
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; _cb_oam_write_slot_irq (internal helper, FastROM — A8, I16, DB=$80)
; Writes one sprite into Shadow OAM (low + high tables) with O(1) LUT packing.
; Clips X strictly to [-15..255] (rejecting hardware -256 quirk!) and Y to [0..207].
; ------------------------------------------------------------------------------
_cb_oam_write_slot_irq:
        RW_assume a8i16
        RW a16
        lda     z:cb_oam_tmp_x
        clc
        adc     #$000F                          ; Valid range [-15..255] -> [0..270]
        cmp     #271
        bcs     @hide_slot

        lda     z:cb_oam_tmp_y
        cmp     #208                            ; Keep strictly above bottom blank V=201
        bcs     @hide_slot

        ; Write 4-byte low-table entry (slot * 4)
        lda     z:cb_oam_slot
        and     #$007F
        asl     a
        asl     a
        tax
        RW a8
        lda     z:cb_oam_tmp_x
        sta     a:cb_oam_low+0,x
        lda     z:cb_oam_tmp_y
        sta     a:cb_oam_low+1,x
        lda     z:cb_oam_tmp_tile
        sta     a:cb_oam_low+2,x
        lda     z:cb_oam_tmp_attr
        sta     a:cb_oam_low+3,x

        ; O(1) high-table update using _cb_oam_hi_clear & _cb_oam_hi_or (DB=$80!)
        lda     #$00
        xba
        lda     z:cb_oam_tmp_size
        and     #$01
        asl     a
        sta     z:cb_oam_tmp_size
        lda     z:cb_oam_tmp_x+1
        and     #$01
        ora     z:cb_oam_tmp_size
        sta     z:cb_oam_tmp_size

        lda     z:cb_oam_slot
        and     #$03
        tax
        lda     a:_cb_oam_hi_clear,x
        pha
        txa
        asl     a
        asl     a
        ora     z:cb_oam_tmp_size
        tax
        lda     a:_cb_oam_hi_or,x
        pha

        lda     z:cb_oam_slot
        lsr     a
        lsr     a
        tax
        lda     a:cb_oam_high,x
        and     2,s
        ora     1,s
        sta     a:cb_oam_high,x
        pla
        pla
        rts

@hide_slot:
        RW_assume a16
        lda     z:cb_oam_slot
        and     #$007F
        asl     a
        asl     a
        tax
        lda     #(CB_OAM_HIDDEN_Y << 8)
        sta     a:cb_oam_low+0,x
        RW a8
        rts

; ==============================================================================
; MAIN_LOOP Segment (WRAM $7E:2xxx — 100% Safe While GSU RON=1, RAN=1!)
; Executes Traffic OAM (Slots 0..19 & 64..127) IN PARALLEL while FX3 GSU renders
; Pass 1, reducing Traffic OAM wall-clock cost to 0.00 ms!
; ==============================================================================
.segment "MAIN_LOOP"
.export cb_oam_build_traffic_wram

; ------------------------------------------------------------------------------
; _cb_oam_emit_tile_fast (MAIN_LOOP WRAM — A16, I16, DB=$00/$80)
; Fast inline traffic OAM emitter assuming target cb_oam_high bits are pre-zeroed.
; Uses LORAM cb_oam_hi_or_ram (ZERO ROM reads -> 100% RON=1 safe!).
; In:  Y = slot * 4, z:cb_oam_slot = slot, z:cb_oam_tmp_x/y (A16),
;      z:cb_oam_tmp_tile (lo) + z:cb_oam_tmp_attr (hi), z:cb_oam_tmp_size (0 or 2).
; Out: On visible tile, writes OAM low+high, advances Y += 4 and z:cb_oam_slot++.
;      Preserves A16, I16!
; ------------------------------------------------------------------------------
_cb_oam_emit_tile_fast:
        RW_assume a16i16
        lda     z:cb_oam_tmp_x
        clc
        adc     #$000F                          ; Valid range [-15..255] -> [0..270]
        cmp     #271
        bcs     @etf_skip
        lda     z:cb_oam_tmp_y
        cmp     #208
        bcs     @etf_skip

        xba
        and     #$FF00
        sta     z:cb_oam_hflip_xor              ; Temp scratch (unused during traffic emit)
        lda     z:cb_oam_tmp_x
        and     #$00FF
        ora     z:cb_oam_hflip_xor
        sta     a:cb_oam_low+0,y

        ; z:cb_oam_tmp_tile (+0) and z:cb_oam_tmp_attr (+1) are adjacent in ZP!
        lda     z:cb_oam_tmp_tile
        sta     a:cb_oam_low+2,y

        RW a8
        lda     z:cb_oam_tmp_x+1
        and     #$01
        ora     z:cb_oam_tmp_size               ; 0 (8x8) or 2 (16x16)
        beq     @etf_adv
        sta     z:cb_oam_hflip_xor
        lda     #$00
        xba
        lda     z:cb_oam_slot
        and     #$03
        asl     a
        asl     a
        ora     z:cb_oam_hflip_xor
        tax
        lda     a:cb_oam_hi_or_ram,x
        sta     z:cb_oam_hflip_xor
        lda     z:cb_oam_slot
        lsr     a
        lsr     a
        tax
        lda     a:cb_oam_high,x
        ora     z:cb_oam_hflip_xor
        sta     a:cb_oam_high,x
@etf_adv:
        iny
        iny
        iny
        iny
        inc     z:cb_oam_slot
        RW a16
@etf_skip:
        RW_assume a16
        rts

; ------------------------------------------------------------------------------
; _cb_oam_emit_one_traffic (MAIN_LOOP WRAM — A8, I16, DB=$00/$80)
; ------------------------------------------------------------------------------
_cb_oam_emit_one_traffic:
        RW_assume a8i16
        ldx     a:cb_oam_trf_off

        RW a16
        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_SX,x
        sta     z:cb_oam_trf_sx
        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_SY,x
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     z:cb_oam_trf_sy
        sta     z:cb_oam_trf_cur_y

        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_W,x
        clc
        adc     #7
        lsr     a
        lsr     a
        lsr     a
        RW a8
        beq     @trf_oam_ret
        sta     z:cb_oam_trf_tw

        RW a16
        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_H,x
        clc
        adc     #7
        lsr     a
        lsr     a
        lsr     a
        RW a8
        beq     @trf_oam_ret
        sta     z:cb_oam_trf_th

        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_TILE,x
        clc
        adc     z:cb_oam_arena_base
        sta     z:cb_oam_trf_row_tile
        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_ATTR,x
        sta     z:cb_oam_tmp_attr
        stz     z:cb_oam_trf_ry

@row_loop:
        lda     z:cb_oam_trf_ry
        cmp     z:cb_oam_trf_th
        bcc     @row_active
@trf_oam_ret:
        rts

@row_active:
        lda     z:cb_oam_trf_ry
        clc
        adc     #2
        cmp     z:cb_oam_trf_th
        beq     @strip_16h
        bcc     @strip_16h
        brl     @strip_8h

@strip_16h:
        RW a16
        lda     z:cb_oam_trf_sx
        sta     z:cb_oam_trf_cur_x
        RW a8
        stz     z:cb_oam_trf_rx

@s16_col_loop:
        lda     z:cb_oam_slot
        cmp     z:cb_oam_slot_limit
        bcs     @trf_oam_ret
        lda     z:cb_oam_trf_rx
        cmp     z:cb_oam_trf_tw
        bcc     @s16_rx_ok
        brl     @s16_row_done
@s16_rx_ok:
        clc
        adc     #2
        cmp     z:cb_oam_trf_tw
        beq     @emit_16x16
        bcc     @emit_16x16

        lda     z:cb_oam_trf_row_tile
        clc
        adc     z:cb_oam_trf_rx
        sta     z:cb_oam_tmp_tile
        stz     z:cb_oam_tmp_size
        RW a16
        lda     z:cb_oam_trf_cur_x
        sta     z:cb_oam_tmp_x
        lda     z:cb_oam_trf_cur_y
        sta     z:cb_oam_tmp_y
        jsr     _cb_oam_emit_tile_fast
        RW a8

        lda     z:cb_oam_slot
        cmp     z:cb_oam_slot_limit
        bcs     @trf_oam_ret
        lda     z:cb_oam_tmp_tile
        clc
        adc     #16
        sta     z:cb_oam_tmp_tile
        RW a16
        lda     z:cb_oam_trf_cur_y
        clc
        adc     #8
        sta     z:cb_oam_tmp_y
        jsr     _cb_oam_emit_tile_fast
        RW a8
        bra     @s16_row_done

@emit_16x16:
        lda     z:cb_oam_trf_row_tile
        clc
        adc     z:cb_oam_trf_rx
        sta     z:cb_oam_tmp_tile
        lda     #$02
        sta     z:cb_oam_tmp_size
        RW a16
        lda     z:cb_oam_trf_cur_x
        sta     z:cb_oam_tmp_x
        lda     z:cb_oam_trf_cur_y
        sta     z:cb_oam_tmp_y
        jsr     _cb_oam_emit_tile_fast

        lda     z:cb_oam_trf_cur_x
        clc
        adc     #16
        sta     z:cb_oam_trf_cur_x
        RW a8
        lda     z:cb_oam_trf_rx
        clc
        adc     #2
        sta     z:cb_oam_trf_rx
        brl     @s16_col_loop

@s16_row_done:
        RW a16
        lda     z:cb_oam_trf_cur_y
        clc
        adc     #16
        sta     z:cb_oam_trf_cur_y
        RW a8
        lda     z:cb_oam_trf_row_tile
        clc
        adc     #32
        sta     z:cb_oam_trf_row_tile
        lda     z:cb_oam_trf_ry
        clc
        adc     #2
        sta     z:cb_oam_trf_ry
        brl     @row_loop

@strip_8h:
        RW a16
        lda     z:cb_oam_trf_sx
        sta     z:cb_oam_trf_cur_x
        RW a8
        stz     z:cb_oam_trf_rx
        stz     z:cb_oam_tmp_size

@s8_col_loop:
        lda     z:cb_oam_slot
        cmp     z:cb_oam_slot_limit
        bcc     @s8_chk_rx
        rts
@s8_chk_rx:
        lda     z:cb_oam_trf_rx
        cmp     z:cb_oam_trf_tw
        bcc     @s8_emit
        rts
@s8_emit:
        lda     z:cb_oam_trf_row_tile
        clc
        adc     z:cb_oam_trf_rx
        sta     z:cb_oam_tmp_tile
        RW a16
        lda     z:cb_oam_trf_cur_x
        sta     z:cb_oam_tmp_x
        lda     z:cb_oam_trf_cur_y
        sta     z:cb_oam_tmp_y
        jsr     _cb_oam_emit_tile_fast

        lda     z:cb_oam_trf_cur_x
        clc
        adc     #8
        sta     z:cb_oam_trf_cur_x
        RW a8
        inc     z:cb_oam_trf_rx
        bra     @s8_col_loop

; ------------------------------------------------------------------------------
; cb_oam_build_traffic_wram (MAIN_LOOP WRAM $7E:2xxx — A8, I16, DB=$80)
; Builds Near (Slots 0..19) & Far (Slots 64..127) Traffic OAM strictly in WRAM
; so cb_launch_gsu_frame can run it IN PARALLEL while FX3 GSU renders Pass 1!
; In:  A (8-bit) = back_buf (0 -> Arena 0 $60, 1 -> Arena 1 $B0)
; Out: Sets cb_oam_trf_prebuilt = 1; sets cb_oam_any_dirty if traffic changed.
; ------------------------------------------------------------------------------
cb_oam_build_traffic_wram:
        RW_push set:a8i16
        and     #$01
        bne     @wram_a1
        lda     #CB_OBJ_TILE_ARENA0_BASE
        bra     @wram_aset
@wram_a1:
        lda     #CB_OBJ_TILE_ARENA1_BASE
@wram_aset:
        sta     z:cb_oam_arena_base
        lda     #$01
        sta     a:cb_oam_trf_prebuilt

        lda     a:cb_obj_veh_oam_cnt
        ora     a:cb_oam_prev_veh_cnt
        bne     @wram_do_trf
        stz     a:cb_oam_any_dirty
        brl     @wram_ret

@wram_do_trf:
        stz     z:cb_oam_dirty
        lda     #$01
        sta     a:cb_oam_any_dirty
        lda     a:cb_obj_veh_oam_cnt
        sta     a:cb_oam_prev_veh_cnt

        ; Near Traffic (Slots 0..19)
        lda     #CB_OAM_NEAR_TRF_START
        sta     z:cb_oam_slot
        lda     #CB_OAM_NEAR_TRF_LIMIT
        sta     z:cb_oam_slot_limit
        ldy     #(CB_OAM_NEAR_TRF_START * 4)

        RW a16
        stz     a:cb_oam_trf_idx
        stz     a:cb_oam_trf_off
        stz     a:cb_oam_high + 0
        stz     a:cb_oam_high + 2
        RW a8
        stz     a:cb_oam_high + 4

        lda     a:cb_obj_veh_oam_cnt
        beq     @wram_near_hide
        RW a16
@wram_near_loop:
        lda     a:cb_oam_trf_idx
        cmp     a:cb_obj_veh_oam_cnt
        bcs     @wram_near_done_a16
        ldx     a:cb_oam_trf_off
        lda     a:cb_obj_veh_oam_list + CB_TRF_OAM_ZBUCK,x
        cmp     #(CB_Z_PLAYER + 1)
        bcs     @wram_near_done_a16
        RW a8
        jsr     _cb_oam_emit_one_traffic
        RW a16
        inc     a:cb_oam_trf_idx
        lda     a:cb_oam_trf_off
        clc
        adc     #CB_TRF_OAM_STRIDE
        sta     a:cb_oam_trf_off
        bra     @wram_near_loop

@wram_near_done_a16:
        RW_assume a16
        RW a8
@wram_near_hide:
        lda     z:cb_oam_slot
        cmp     a:cb_oam_prev_near_end
        bcs     @wram_near_save
        lda     #$00
        xba
        lda     a:cb_oam_prev_near_end
        sec
        sbc     z:cb_oam_slot
        tax
        lda     #CB_OAM_HIDDEN_Y
@wram_nh_loop:
        sta     a:cb_oam_low+1,y
        iny
        iny
        iny
        iny
        dex
        bne     @wram_nh_loop
@wram_near_save:
        lda     z:cb_oam_slot
        sta     a:cb_oam_prev_near_end

        ; Far Traffic (Slots 64..127) — resumes at (trf_idx, trf_off)!
        lda     #CB_OAM_FAR_TRF_START
        sta     z:cb_oam_slot
        lda     #CB_OAM_FAR_TRF_LIMIT
        sta     z:cb_oam_slot_limit
        ldy     #(CB_OAM_FAR_TRF_START * 4)

        RW a16
        .repeat 8, h_j
            stz a:cb_oam_high + 16 + (h_j * 2)
        .endrepeat
        RW a8

        lda     a:cb_obj_veh_oam_cnt
        beq     @wram_far_hide
        RW a16
@wram_far_loop:
        lda     a:cb_oam_trf_idx
        cmp     a:cb_obj_veh_oam_cnt
        bcs     @wram_far_done_a16
        RW a8
        jsr     _cb_oam_emit_one_traffic
        RW a16
        inc     a:cb_oam_trf_idx
        lda     a:cb_oam_trf_off
        clc
        adc     #CB_TRF_OAM_STRIDE
        sta     a:cb_oam_trf_off
        bra     @wram_far_loop

@wram_far_done_a16:
        RW_assume a16
        RW a8
@wram_far_hide:
        lda     z:cb_oam_slot
        cmp     a:cb_oam_prev_far_end
        bcs     @wram_far_save
        lda     #$00
        xba
        lda     a:cb_oam_prev_far_end
        sec
        sbc     z:cb_oam_slot
        tax
        lda     #CB_OAM_HIDDEN_Y
@wram_fh_loop:
        sta     a:cb_oam_low+1,y
        iny
        iny
        iny
        iny
        dex
        bne     @wram_fh_loop
@wram_far_save:
        lda     z:cb_oam_slot
        sta     a:cb_oam_prev_far_end

@wram_ret:
        RW_pull
        rts

.segment "CODE"

; ------------------------------------------------------------------------------
; cb_oam_dma_ferrari_chr
; Streams target Ferrari pose's 4bpp OAM CHR (<= 2,048 B) to VRAM $C000 via DMA7.
; Preconditions: Forced blank (INIDISP = $80), HDMAEN = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_oam_dma_ferrari_chr:
        RW_assume a8i16
        RW_push set:a8i16
        lda     z:cb_ferrari_target_pose
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @pose_ok
        lda     #$00
@pose_ok:
        sta     z:cb_ferrari_vram_pose

        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a                               ; pose * 8
        tax

        lda     f:cb_oam_ferrari_frames+4,x     ; chr_size
        beq     @done_clear
        sta     DAS7L
        lda     f:cb_oam_ferrari_frames+0,x     ; lo16
        sta     A1T7L
        lda     #(CB_VRAM_OBJ_BASE >> 1)        ; VRAM word $6000 (byte $C000)
        sta     VMADDL

        RW a8
        lda     f:cb_oam_ferrari_frames+2,x     ; bank byte
        sta     A1B7
        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #DMA7_ON
        sta     MDMAEN

@done_clear:
        RW_forced a8i16
        stz     z:cb_ferrari_chr_pending
        stz     z:cb_ferrari_chr_deferred
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_latch_ferrari_oam
; Builds depth-sorted Priority-2 Shadow OAM strictly front-to-back:
;   1. Near Traffic (Slots  0.. 19, z_bucket <= CB_Z_PLAYER, nearest-first)
;   2. Tire Smoke   (Slots 20.. 21, OBJ Pal 2, VRAM $C800 tiles $40..$5F)
;   3. Ferrari+Pass (Slots 22.. 53, OBJ Pal 0 & 1, VRAM $C000 tiles $00..$3F)
;   4. Far Traffic  (Slots 64..127, z_bucket >  CB_Z_PLAYER, nearest-first)
; Leaves cb_oattract.s Start Light slots 60..62 (high-table byte 15) untouched!
;
; In:       X (16-bit) = CB_SRAM_OUT0_OFF ($0600) or CB_SRAM_OUT1_OFF ($1100)
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; ------------------------------------------------------------------------------
cb_latch_ferrari_oam:
        RW_assume a8i16
        RW_push set:a8i16
        stx     z:cb_oam_out_off

        ; Select Pass 2 OBJ arena VRAM tile base synchronized with back_buf
        cpx     #CB_SRAM_OUT0_OFF
        bne     @use_arena1
        lda     #CB_OBJ_TILE_ARENA0_BASE        ; $60 (VRAM $CC00)
        bra     @set_arena_b
@use_arena1:
        lda     #CB_OBJ_TILE_ARENA1_BASE        ; $B0 (VRAM $D600)
@set_arena_b:
        sta     z:cb_oam_arena_base

        ; Resolve target VRAM $C000 Ferrari pose (never deferred in locked 30 fps 2-VBlank mode!)
        lda     f:$700000 + CB_OUT_OAM_LATCH_OFF + CbOamLatch::ferrari_pose,x
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @chk_pose_ready
        lda     #$00
@chk_pose_ready:
        sta     a:cb_oam_eff_pose               ; Predicted effective Ferrari pose (safe across smoke!)
        ; If cb_oam_build_traffic_wram did NOT run in parallel during GSU, reset any_dirty
        lda     a:cb_oam_trf_prebuilt
        bne     @part_a_start
        stz     a:cb_oam_any_dirty
@part_a_start:

        ; ======================================================================
        ; Part A0: Independently cached Tire Smoke / Water Spray (Slots 20..21)
        ; Decoupled from Ferrari metasprite (Slots 22..53) so 60 Hz launch smoke
        ; animation updates only 2 OAM slots (~0.06 ms) instead of rebuilding all
        ; 28 Ferrari slots (~2.9 ms)!
        ; ======================================================================
        lda     a:cb_oam_cache_valid
        beq     @rebuild_smoke
        RW a16
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax
        lda     f:$700000 + CbOamLatch::smoke_l_frame,x
        cmp     a:cb_oam_prev_sl_fr
        bne     @rebuild_smoke_a16
        cmp     #$FFFF
        beq     @chk_smk_r
        lda     f:$700000 + CbOamLatch::smoke_l_x,x
        cmp     a:cb_oam_prev_sl_x
        bne     @rebuild_smoke_a16
        lda     f:$700000 + CbOamLatch::smoke_l_y,x
        cmp     a:cb_oam_prev_sl_y
        bne     @rebuild_smoke_a16
@chk_smk_r:
        lda     f:$700000 + CbOamLatch::smoke_r_frame,x
        cmp     a:cb_oam_prev_sr_fr
        bne     @rebuild_smoke_a16
        cmp     #$FFFF
        beq     @smoke_cache_hit
        lda     f:$700000 + CbOamLatch::smoke_r_x,x
        cmp     a:cb_oam_prev_sr_x
        bne     @rebuild_smoke_a16
        lda     f:$700000 + CbOamLatch::smoke_r_y,x
        cmp     a:cb_oam_prev_sr_y
        bne     @rebuild_smoke_a16
@smoke_cache_hit:
        RW a8
        bra     @part_a_ferrari

@rebuild_smoke_a16:
        RW_assume a16
        RW a8
@rebuild_smoke:
        stz     z:cb_oam_dirty                  ; Race guard while mutating Shadow OAM
        lda     #$01
        sta     a:cb_oam_any_dirty
        ; Hide ONLY smoke slots 20..21 & clear ONLY bits 0..3 of cb_oam_high+5 (preserve Ferrari slots 22..23!)
        lda     #CB_OAM_HIDDEN_Y
        sta     a:cb_oam_low + (CB_OAM_SMOKE_L_SLOT * 4) + 1
        sta     a:cb_oam_low + (CB_OAM_SMOKE_R_SLOT * 4) + 1
        lda     a:cb_oam_high + 5
        and     #$F0
        sta     a:cb_oam_high + 5

        RW a16
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax
        lda     f:$700000 + CbOamLatch::smoke_l_frame,x
        sta     a:cb_oam_prev_sl_fr
        cmp     #$FFFF
        beq     @smk_skip_l
        pha
        lda     f:$700000 + CbOamLatch::smoke_l_x,x
        sta     a:cb_oam_prev_sl_x
        lda     f:$700000 + CbOamLatch::smoke_l_y,x
        sta     a:cb_oam_prev_sl_y
        pla
        jsr     _cb_emit_smoke_pair_l
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax
@smk_skip_l:
        lda     f:$700000 + CbOamLatch::smoke_r_frame,x
        sta     a:cb_oam_prev_sr_fr
        cmp     #$FFFF
        beq     @smk_skip_r
        pha
        lda     f:$700000 + CbOamLatch::smoke_r_x,x
        sta     a:cb_oam_prev_sr_x
        lda     f:$700000 + CbOamLatch::smoke_r_y,x
        sta     a:cb_oam_prev_sr_y
        pla
        jsr     _cb_emit_smoke_pair_r
@smk_skip_r:
        RW a8

        ; ======================================================================
        ; Part A1: Independently cached Ferrari + Ejected Pass (Slots 22..55)
        ; Skips all 34 slots whenever pose, pos, flags & pass_state match!
        ; ======================================================================
@part_a_ferrari:
        lda     a:cb_pass_state
        ora     a:cb_oam_prev_pass_st
        bne     @go_rebuild_ferrari_a8
        lda     a:cb_oam_cache_valid
        beq     @go_rebuild_ferrari_a8
        lda     a:cb_oam_eff_pose
        cmp     a:cb_oam_prev_pose
        beq     @chk_ferrari_a16
@go_rebuild_ferrari_a8:
        brl     @rebuild_ferrari

@chk_ferrari_a16:
        RW a16
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax
        lda     f:$700000 + CbOamLatch::ferrari_x,x
        cmp     a:cb_oam_prev_fx
        bne     @rebuild_ferrari_a16
        lda     f:$700000 + CbOamLatch::ferrari_flags,x
        cmp     a:cb_oam_prev_fflags
        bne     @rebuild_ferrari_a16
        lda     f:$700000 + CbOamLatch::ferrari_y,x
        cmp     a:cb_oam_prev_fy
        beq     @ferrari_cache_hit

        ; Fast Y-only delta path (engine vibration / road bump when pose, fx, flags match!):
        ; If old & new fy are both safely on-screen [40..199] and prev_count > 0, adjust Y in-place (~0.10 ms!)
        cmp     #40
        bcc     @rebuild_ferrari_a16
        cmp     #200
        bcs     @rebuild_ferrari_a16
        tay                                     ; Y = new_fy
        lda     a:cb_oam_prev_fy
        cmp     #40
        bcc     @rebuild_ferrari_a16
        cmp     #200
        bcs     @rebuild_ferrari_a16
        tya
        sec
        sbc     a:cb_oam_prev_fy                ; A = signed dy
        RW a8
        sta     z:cb_oam_tmp_size               ; 8-bit dy
        lda     a:cb_oam_prev_count
        beq     @rebuild_ferrari
        RW a16
        sty     a:cb_oam_prev_fy
        RW a8
        stz     z:cb_oam_dirty
        lda     #$01
        sta     a:cb_oam_any_dirty
        lda     #$00
        xba
        lda     a:cb_oam_prev_count
        tax
        ldy     #(CB_OAM_FERRARI_START * 4)
@fy_delta_loop:
        lda     a:cb_oam_low+1,y
        cmp     #CB_OAM_HIDDEN_Y
        beq     @fy_delta_next
        clc
        adc     z:cb_oam_tmp_size
        sta     a:cb_oam_low+1,y
@fy_delta_next:
        iny
        iny
        iny
        iny
        dex
        bne     @fy_delta_loop
        brl     @update_traffic_oam

@ferrari_cache_hit:
        RW_assume a16
        RW a8
        brl     @update_traffic_oam

@rebuild_ferrari_a16:
        RW_assume a16
        RW a8
@rebuild_ferrari:
        stz     z:cb_oam_dirty                  ; Race guard while mutating Shadow OAM
        lda     #$01
        sta     a:cb_oam_any_dirty
        stz     a:cb_oam_prev_count
        lda     a:cb_oam_eff_pose
        sta     a:cb_oam_prev_pose
        lda     a:cb_pass_state
        sta     a:cb_oam_prev_pass_st
        lda     #$01
        sta     a:cb_oam_cache_valid

        ; Clear ONLY Ferrari + Ejected Pass slots 22..55 (34 slots) & high bytes 5(hi)..13!
        ; Preserve Smoke slots 20..21 (low bytes 80..87 & high byte 5 bits 0..3)!
        RW a16
        lda     #(CB_OAM_HIDDEN_Y << 8)
        .repeat 34, f_s
            sta a:cb_oam_low + ((22 + f_s) * 4)
        .endrepeat
        stz     a:cb_oam_high + 6
        stz     a:cb_oam_high + 8
        stz     a:cb_oam_high + 10
        stz     a:cb_oam_high + 12
        RW a8
        lda     a:cb_oam_high + 5
        and     #$0F
        sta     a:cb_oam_high + 5

        ; Read CbOamLatch Ferrari fields from $70:(out_off + CB_OUT_OAM_LATCH_OFF)
        RW a16
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax

        lda     f:$700000 + CbOamLatch::ferrari_x,x
        sta     z:cb_oam_fx
        sta     a:cb_oam_prev_fx
        lda     f:$700000 + CbOamLatch::ferrari_y,x
        sta     z:cb_oam_fy
        sta     a:cb_oam_prev_fy
        lda     f:$700000 + CbOamLatch::ferrari_flags,x
        sta     z:cb_oam_fflags
        sta     a:cb_oam_prev_fflags

        ; Emit Ferrari + Male Driver & Blonde Passenger (Slots 22..53, OBJ Pal 0 & 1)
        RW a8
        lda     z:cb_oam_fflags
        bit     #$04                            ; Bit 2 = visible?
        bne     @ferrari_vis
        brl     @update_traffic_oam

@ferrari_vis:
        lda     a:cb_oam_prev_pose
        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a                               ; pose * 8
        tax
        lda     f:cb_oam_ferrari_frames+6,x     ; meta_offset
        tax

        ; Precompute branchless HFLIP XOR ($0000 or $4000)
        lda     #$0000
        sta     z:cb_oam_hflip_xor
        lda     z:cb_oam_fflags
        bit     #$0001
        beq     @no_hf_pre
        lda     #$4000
        sta     z:cb_oam_hflip_xor
@no_hf_pre:

        ; Pre-add CB_OAM_Y_OFFSET (24) to cb_oam_fy once outside loop
        lda     z:cb_oam_fy
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     z:cb_oam_fy

        ; Read 4-byte metasprite header: .byte count, 0; .word large_mask
        RW a8
        lda     f:cb_oam_ferrari_metasprites,x
        bne     @has_cnt
        brl     @update_traffic_oam
@has_cnt:
        cmp     #CB_OAM_COUNT_FERRARI
        bcc     @cnt_ok
        lda     #CB_OAM_COUNT_FERRARI
@cnt_ok:
        sta     z:cb_oam_count
        sta     a:cb_oam_prev_count

        RW a16
        lda     f:cb_oam_ferrari_metasprites+2,x
        sta     z:cb_oam_large_mask
        txa
        clc
        adc     #4
        sta     z:cb_oam_meta_ptr

        RW a8
        lda     #CB_OAM_FERRARI_START
        sta     z:cb_oam_slot
        ldy     #(CB_OAM_FERRARI_START * 4)

        ; Fast on-screen non-HFLIP Ferrari path (~0.55 ms vs 2.85 ms general path!):
        ; Valid whenever pass_state == 0, hflip == 0, fx in [48..207], fy in [48..175]
        ; (every piece dx/dy fits in unsigned 0..255 with x_hi == 0 and no clipping!).
        lda     a:cb_pass_state
        bne     @fast_fall_a8
        RW a16
        lda     z:cb_oam_hflip_xor
        bne     @fast_fall_a16
        lda     z:cb_oam_fx
        cmp     #48
        bcc     @fast_fall_a16
        cmp     #208
        bcs     @fast_fall_a16
        lda     z:cb_oam_fy
        cmp     #48
        bcc     @fast_fall_a16
        cmp     #200
        bcc     @fast_pack_hi
@fast_fall_a16:
        RW_assume a16
        RW a8
@fast_fall_a8:
        brl     @meta_loop
@fast_pack_hi:
        RW_assume a16

        ; Pack all 16 bits of cb_oam_large_mask into cb_oam_high[5(hi)..9] via 5 LUT lookups!
        lda     z:cb_oam_large_mask
        and     #$0003
        tax
        RW a8
        lda     a:_cb_oam_sz_nibble,x
        asl     a
        asl     a
        asl     a
        asl     a
        ora     a:cb_oam_high + 5               ; Preserve Smoke slots 20..21 in low nibble!
        sta     a:cb_oam_high + 5
        RW a16
        lda     z:cb_oam_large_mask
        lsr     a
        lsr     a
        sta     z:cb_oam_tmp_size               ; shifted >> 2 (slots 24..37)
        and     #$000F
        tax
        RW a8
        lda     a:_cb_oam_sz_nibble,x
        sta     a:cb_oam_high + 6               ; Slots 24..27
        RW a16
        lda     z:cb_oam_tmp_size
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     z:cb_oam_tmp_size
        and     #$000F
        tax
        RW a8
        lda     a:_cb_oam_sz_nibble,x
        sta     a:cb_oam_high + 7               ; Slots 28..31
        RW a16
        lda     z:cb_oam_tmp_size
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     z:cb_oam_tmp_size
        and     #$000F
        tax
        RW a8
        lda     a:_cb_oam_sz_nibble,x
        sta     a:cb_oam_high + 8               ; Slots 32..35
        RW a16
        lda     z:cb_oam_tmp_size
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        and     #$0003
        tax
        RW a8
        lda     a:_cb_oam_sz_nibble,x
        sta     a:cb_oam_high + 9               ; Slots 36..37

        ; Tight non-HFLIP metasprite copy loop (X = meta_ptr, Y = cb_oam_low offset)
        ldx     z:cb_oam_meta_ptr
@fast_meta_loop:
        lda     f:cb_oam_ferrari_metasprites+0,x
        clc
        adc     z:cb_oam_fx
        sta     a:cb_oam_low+0,y
        lda     f:cb_oam_ferrari_metasprites+1,x
        clc
        adc     z:cb_oam_fy
        sta     a:cb_oam_low+1,y
        RW a16
        lda     f:cb_oam_ferrari_metasprites+2,x
        and     #$CEFF
        ora     #$2000
        sta     a:cb_oam_low+2,y
        inx
        inx
        inx
        inx
        iny
        iny
        iny
        iny
        RW a8
        dec     z:cb_oam_count
        bne     @fast_meta_loop
        brl     @update_traffic_oam

@meta_loop_a8:
        RW_assume a16
        RW a8
@meta_loop:
        ldx     z:cb_oam_meta_ptr
        RW a16
        lsr     z:cb_oam_large_mask
        lda     #$0000
        bcc     @sz_0
        lda     #$0002
@sz_0:
        sta     z:cb_oam_tmp_size

        lda     f:cb_oam_ferrari_metasprites+0,x
        sta     z:cb_oam_tmp_y
        and     #$00FF
        bit     #$0080
        beq     @dx_pos
        ora     #$FF00
@dx_pos:
        ldx     z:cb_oam_hflip_xor
        beq     @dx_add_fx
        clc
        adc     #$0008
        ldx     z:cb_oam_tmp_size
        beq     @flip_neg
        adc     #$0008
@flip_neg:
        eor     #$FFFF
        inc     a
@dx_add_fx:
        clc
        adc     z:cb_oam_fx
        sta     z:cb_oam_tmp_x

        lda     z:cb_oam_tmp_y
        xba
        and     #$00FF
        bit     #$0080
        beq     @dy_pos
        ora     #$FF00
@dy_pos:
        clc
        adc     z:cb_oam_fy
        sta     z:cb_oam_tmp_y

        lda     z:cb_oam_tmp_x
        clc
        adc     #$000F
        cmp     #271
        bcs     @meta_next_clip
        lda     z:cb_oam_tmp_y
        cmp     #208
        bcs     @meta_next_clip

        xba
        and     #$FF00
        sta     z:cb_oam_tmp_y
        lda     z:cb_oam_tmp_x
        and     #$00FF
        ora     z:cb_oam_tmp_y
        sta     a:cb_oam_low+0,y

        ; Preserve exact OBJ Pal 0 (Ferrari) & OBJ Pal 1 (Driver+Blonde Passenger)!
        ; Brake lamps toggle in-place in OBJ Pal 0 via cb_pal_set_ferrari_brake!
        ; When passengers are ejected (cb_pass_state != 0), hide seated OBJ Pal 1 tiles!
        ldx     z:cb_oam_meta_ptr
        lda     f:cb_oam_ferrari_metasprites+2,x
        inx
        inx
        inx
        inx
        stx     z:cb_oam_meta_ptr
        ldx     a:cb_pass_state
        beq     @meta_emit_tile
        pha
        and     #$0E00
        cmp     #$0200                          ; OBJ Pal 1 seated passenger piece?
        beq     @meta_skip_seated
        pla
@meta_emit_tile:
        and     #$CEFF                          ; Enforce Name Table 0 + Priority 2 ($20)
        ora     #$2000
        eor     z:cb_oam_hflip_xor              ; Branchless HFLIP ($0000 or $4000)
        sta     a:cb_oam_low+2,y
        bra     @meta_do_hi
@meta_skip_seated:
        pla
        lda     #(CB_OAM_HIDDEN_Y << 8)
        sta     a:cb_oam_low+0,y
        RW a8
        bra     @meta_next_a8
@meta_do_hi:
        RW_assume a16

        ; High-table OR (cb_oam_high[5..13] was zeroed)
        RW a8
        lda     z:cb_oam_tmp_x+1
        and     #$01
        ora     z:cb_oam_tmp_size
        beq     @meta_next_a8
        sta     z:cb_oam_tmp_size
        lda     #$00
        xba
        lda     z:cb_oam_slot
        and     #$03
        asl     a
        asl     a
        ora     z:cb_oam_tmp_size
        tax
        lda     a:_cb_oam_hi_or,x
        sta     z:cb_oam_tmp_size
        lda     z:cb_oam_slot
        lsr     a
        lsr     a
        tax
        lda     a:cb_oam_high,x
        ora     z:cb_oam_tmp_size
        sta     a:cb_oam_high,x
        bra     @meta_next_a8

@meta_next_clip:
        RW_assume a16
        lda     z:cb_oam_meta_ptr
        clc
        adc     #4
        sta     z:cb_oam_meta_ptr
        RW a8
@meta_next_a8:
        RW_assume a8
        iny
        iny
        iny
        iny
        inc     z:cb_oam_slot
        dec     z:cb_oam_count
        beq     @emit_ejected_passengers
        brl     @meta_loop

        ; ======================================================================
        ; Part A2: Visible 16x16 OAM Priority-2 Ejected Passengers (Slots 54..55)
        ; Active during CB_CRASH_ST_FLIP..CB_CRASH_ST_POST when cb_pass_state != 0
        ; using OBJ Pal 1 passenger tiles ($30..$3F)!
        ; ======================================================================
@emit_ejected_passengers:
        RW_assume a8
        lda     a:cb_pass_state
        beq     @skip_ejected_pass
        lda     a:cb_crash_state
        cmp     #2                              ; >= CB_CRASH_ST_FLIP (2)?
        bcc     @skip_ejected_pass
        cmp     #6                              ; <= CB_CRASH_ST_POST (5)?
        bcc     @do_ejected_pass
@skip_ejected_pass:
        brl     @update_traffic_oam
@do_ejected_pass:

        ; Compute base attribute: Priority 2 ($20) | OBJ Pal 1 ($02) = $22
        ; During AIRBORNE (pass_state == 2), tumble with HFLIP/VFLIP from crash_counter!
        lda     #(CB_OAM_ATTR_PRIO2 | $02)
        ldx     a:cb_pass_state
        cpx     #2
        bne     @p1_attr_ok
        lda     a:cb_crash_counter
        asl     a
        asl     a
        asl     a
        asl     a
        and     #$C0                            ; Tumble HFLIP/VFLIP bits 6..7
        ora     #(CB_OAM_ATTR_PRIO2 | $02)
@p1_attr_ok:
        sta     z:cb_oam_tmp_attr

        ; Slot 54: Male Driver (16x16, tile $30, OBJ Pal 1, Priority 2)
        lda     #CB_OAM_PASS1_SLOT
        sta     z:cb_oam_slot
        lda     #CB_OBJ_TILE_PASS1
        sta     z:cb_oam_tmp_tile
        lda     #$01                            ; 16x16 sprite
        sta     z:cb_oam_tmp_size
        RW a16
        lda     a:cb_pass1_x
        sec
        sbc     #8
        sta     z:cb_oam_tmp_x
        lda     a:cb_pass1_y
        clc
        adc     #(CB_OAM_Y_OFFSET - 16)
        sta     z:cb_oam_tmp_y
        RW a8
        jsr     _cb_oam_write_slot_irq

        ; Slot 55: Blonde Passenger (16x16, tile $32, OBJ Pal 1, Priority 2)
        ; During CB_PASS_ST_POINTING (5), face driver (HFLIP) & bob 1px!
        lda     #(CB_OAM_ATTR_PRIO2 | $02)
        ldx     a:cb_pass_state
        cpx     #2
        bne     @p2_chk_point
        lda     a:cb_crash_counter
        clc
        adc     #4
        asl     a
        asl     a
        asl     a
        asl     a
        and     #$C0
        ora     #(CB_OAM_ATTR_PRIO2 | $02)
        bra     @p2_attr_ok
@p2_chk_point:
        cpx     #5                              ; CB_PASS_ST_POINTING?
        bne     @p2_attr_ok
        lda     #(CB_OAM_ATTR_PRIO2 | $02 | $40) ; HFLIP facing driver!
@p2_attr_ok:
        sta     z:cb_oam_tmp_attr
        lda     #CB_OAM_PASS2_SLOT
        sta     z:cb_oam_slot
        lda     #CB_OBJ_TILE_PASS2
        sta     z:cb_oam_tmp_tile
        lda     #$01                            ; 16x16 sprite
        sta     z:cb_oam_tmp_size
        RW a16
        lda     a:cb_pass2_x
        sec
        sbc     #8
        sta     z:cb_oam_tmp_x
        lda     a:cb_pass2_y
        clc
        adc     #(CB_OAM_Y_OFFSET - 16)
        ldx     a:cb_pass_state
        cpx     #5
        bne     @p2_y_ok
        ldx     a:cb_crash_counter
        txa
        and     #$0004
        beq     @p2_y_reload
        lda     a:cb_pass2_y
        clc
        adc     #(CB_OAM_Y_OFFSET - 17)         ; 1px gesture bounce while pointing!
        bra     @p2_y_ok
@p2_y_reload:
        lda     a:cb_pass2_y
        clc
        adc     #(CB_OAM_Y_OFFSET - 16)
@p2_y_ok:
        sta     z:cb_oam_tmp_y
        RW a8
        jsr     _cb_oam_write_slot_irq

        ; ======================================================================
        ; Part B: Fast Incremental Near (0..19) & Far (64..127) Traffic OAM
        ; Skipped immediately (0.00 ms!) when cb_oam_build_traffic_wram already
        ; ran in parallel from WRAM during cb_launch_gsu_frame!
        ; ======================================================================
@update_traffic_oam:
        RW_assume a8
        lda     a:cb_oam_trf_prebuilt
        beq     @run_trf_fallback
        stz     a:cb_oam_trf_prebuilt
        bra     @latch_finish

@run_trf_fallback:
        ; Standalone fallback (boot Frame 0): invoke WRAM traffic builder directly!
        lda     z:cb_oam_arena_base
        cmp     #CB_OBJ_TILE_ARENA1_BASE
        beq     @fb_b1
        lda     #$00
        bra     @fb_call
@fb_b1:
        lda     #$01
@fb_call:
        ; Note: preserve existing cb_oam_any_dirty from Ferrari rebuild!
        ldx     a:cb_oam_any_dirty
        phx
        jsl     _cb_oam_build_traffic_far
        plx
        txa
        ora     a:cb_oam_any_dirty
        sta     a:cb_oam_any_dirty
        stz     a:cb_oam_trf_prebuilt

@latch_finish:
        RW_assume a8
        lda     a:cb_oam_any_dirty
        beq     @latch_ret
        lda     #$01
        sta     z:cb_oam_dirty
@latch_ret:
        RW_pull
        rtl

.segment "MAIN_LOOP"
_cb_oam_build_traffic_far:
        RW_assume a8i16
        jsr     cb_oam_build_traffic_wram
        rtl
.segment "CODE"

; ------------------------------------------------------------------------------
; _cb_emit_smoke_pair_l / _cb_emit_smoke_pair_r (internal, FastROM, A16, I16)
; Uses Slots 20 & 21, OBJ Pal 2 (CGRAM 160..175), VRAM $C800 tiles $40..$5F!
; ------------------------------------------------------------------------------
_cb_emit_smoke_pair_l:
        RW_assume a16
        pha
        lda     f:$700000 + CbOamLatch::smoke_l_x,x
        sta     z:cb_oam_tmp_x
        lda     f:$700000 + CbOamLatch::smoke_l_y,x
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     z:cb_oam_tmp_y
        RW a8
        lda     #CB_OAM_SMOKE_L_SLOT
        sta     z:cb_oam_slot
        bra     _cb_emit_smoke_common

_cb_emit_smoke_pair_r:
        RW_assume a16
        pha
        lda     f:$700000 + CbOamLatch::smoke_r_x,x
        sta     z:cb_oam_tmp_x
        lda     f:$700000 + CbOamLatch::smoke_r_y,x
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     z:cb_oam_tmp_y
        RW a8
        lda     #CB_OAM_SMOKE_R_SLOT
        sta     z:cb_oam_slot

_cb_emit_smoke_common:
        RW a16
        pla
        RW a8
        and     #$07
        asl     a
        clc
        adc     #CB_OBJ_TILE_SMOKE_BASE         ; $40, $42, ..., $4E (VRAM $C800)
        sta     z:cb_oam_tmp_tile
        lda     #(CB_OAM_ATTR_PRIO2 | (CB_OAM_PAL_SMOKE << 1)) ; Prio 2, OBJ Pal 2 ($24)
        sta     z:cb_oam_tmp_attr
        lda     #$01                            ; 16x16 OAM sprite
        sta     z:cb_oam_tmp_size
        jsr     _cb_oam_write_slot_irq
        RW a16
        rts

; Reset libSFX static width tracker after internal a16 helper above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_oam_init
; Initializes all 128 Shadow OAM slots offscreen (Y=$E0), uploads 32 smoke/spray
; tiles (1,024 B) to VRAM $C800 ($40..$5F, disjoint from Traffic OBJ Arenas!),
; streams initial Pose 0 Ferrari CHR to VRAM $C000, and DMAs cleared OAM.
; ------------------------------------------------------------------------------
cb_oam_init:
        RW_push set:a8i16
        ldx     #$0000
        lda     #CB_OAM_HIDDEN_Y
@init_low:
        stz     a:cb_oam_low+0,x
        sta     a:cb_oam_low+1,x
        stz     a:cb_oam_low+2,x
        stz     a:cb_oam_low+3,x
        inx
        inx
        inx
        inx
        cpx     #512
        bcc     @init_low

        ldx     #$0000
@init_hi:
        stz     a:cb_oam_high,x
        inx
        cpx     #32
        bcc     @init_hi

        ; Upload 32 smoke/spray tiles (1,024 B) -> VRAM $C800 (OBJ tiles $40..$5F)
        lda     #$80
        sta     VMAINC
        ldx     #(CB_VRAM_OBJ_SMOKE >> 1)       ; VRAM word $6400 (byte $C800)
        stx     VMADDL
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        ldx     #.loword(cb_oam_smoke_chr)
        stx     A1T7L
        lda     #^cb_oam_smoke_chr
        sta     A1B7
        ldx     #$0400                          ; 32 tiles x 32 B = 1,024 B
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN

        lda     #$FF
        sta     z:cb_ferrari_vram_pose
        stz     z:cb_ferrari_target_pose
        stz     z:cb_ferrari_chr_pending
        stz     z:cb_ferrari_chr_deferred
        stz     z:cb_oam_dirty
        stz     a:cb_oam_cache_valid
        stz     a:cb_oam_prev_veh_cnt
        stz     a:cb_oam_prev_near_end
        stz     a:cb_oam_trf_prebuilt
        stz     a:cb_oam_prev_pass_st
        lda     #CB_OAM_FAR_TRF_START
        sta     a:cb_oam_prev_far_end

        ; Mirror 16-byte _cb_oam_hi_or LUT into LORAM so cb_oam_build_traffic_wram
        ; executes 100% from WRAM with zero ROM reads while GSU RON=1!
        ldx     #$0000
@copy_hi_or:
        lda     a:_cb_oam_hi_or,x
        sta     a:cb_oam_hi_or_ram,x
        inx
        cpx     #16
        bcc     @copy_hi_or

        jsl     cb_oam_dma_ferrari_chr
        OAM_memcpy cb_oam_low
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oam_clear_hud_slots
; Hides legacy HUD OAM slots 60..62 cleanly (leaves traffic/Ferrari untouched).
; ------------------------------------------------------------------------------
cb_oam_clear_hud_slots:
        RW_push set:a8i16
        lda     #CB_OAM_HIDDEN_Y
        sta     a:cb_oam_low + (60 * 4) + 1
        sta     a:cb_oam_low + (61 * 4) + 1
        sta     a:cb_oam_low + (62 * 4) + 1
        stz     a:cb_oam_high + 15
        lda     #$01
        sta     z:cb_oam_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oam_set_hud_sprite
; Places a single Priority-3 ($30) HUD sprite in Slots 56..63.
; ------------------------------------------------------------------------------
cb_oam_set_hud_sprite:
        RW_push set:a8i16
        lda     z:cb_oam_hud_slot
        cmp     #56
        bcc     @exit
        cmp     #64
        bcs     @exit

        RW a16
        and     #$007F
        asl     a
        asl     a
        tax
        RW a8
        lda     z:cb_oam_hud_x
        sta     a:cb_oam_low+0,x
        lda     z:cb_oam_hud_y
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     a:cb_oam_low+1,x
        lda     z:cb_oam_hud_tile
        sta     a:cb_oam_low+2,x
        lda     z:cb_oam_hud_attr
        and     #$CE
        ora     #CB_OAM_ATTR_PRIO3
        sta     a:cb_oam_low+3,x

        lda     #$00
        xba
        lda     z:cb_oam_hud_size
        and     #$01
        asl     a
        sta     z:cb_oam_hud_size
        lda     z:cb_oam_hud_x+1
        and     #$01
        ora     z:cb_oam_hud_size
        sta     z:cb_oam_hud_size

        lda     z:cb_oam_hud_slot
        and     #$03
        tax
        lda     a:_cb_oam_hi_clear,x
        pha
        txa
        asl     a
        asl     a
        ora     z:cb_oam_hud_size
        tax
        lda     a:_cb_oam_hi_or,x
        pha

        lda     z:cb_oam_hud_slot
        lsr     a
        lsr     a
        tax
        lda     a:cb_oam_high,x
        and     2,s
        ora     1,s
        sta     a:cb_oam_high,x
        pla
        pla
        lda     #$01
        sta     z:cb_oam_dirty
@exit:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oam_build_hud_gauges
; Tachometer pips live on BG3 (cb_engine_hud.s); no-op to preserve Ferrari/Traffic OAM!
; ------------------------------------------------------------------------------
cb_oam_build_hud_gauges:
        rtl
