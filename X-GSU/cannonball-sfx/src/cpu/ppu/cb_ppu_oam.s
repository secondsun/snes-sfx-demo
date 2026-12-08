; ==============================================================================
; cb_ppu_oam.s — Under-BG1 OAM Priority 2 Builder, Latch & Ferrari CHR Streamer
;
; OAM Slot Partitioning (frozen in include/cb_abi.i):
;   - Slots  0..15 : Rear-wheel tire smoke / water spray (CB_OAM_ATTR_PRIO2=$20)
;   - Slots 16..47 : Ferrari + passengers (CB_OAM_ATTR_PRIO2=$20, latched on flip)
;   - Slots 48..127: Bottom HUD gauges / start lights (CB_OAM_ATTR_PRIO3=$30)
;
; Runs from FastROM CODE ($80:xxxx, 3.58 MHz) with unrolled slot clearing and
; table-driven OAM high-table bit packing (~2.5 scanlines total per flip!).
; ==============================================================================

.include "cb_ppu_defs.i"

CB_OBJ_TILE_SMOKE_BASE  = $80           ; 16x16 smoke frames at $80, $82, ...
CB_OBJ_TILE_HUD_BAR     = $C0           ; 8x8 bottom HUD gauge bar pip (Pal 6)
CB_OBJ_TILE_HUD_PIP_HI  = $C1           ; 8x8 highlighted tachometer pip (Pal 7)

; ==============================================================================
; ZEROPAGE State (Dedicated — never shares ZPAD with main loop)
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_oam_dirty:           .res 1          ; Non-zero -> V-IRQ DMAs 544 B shadow OAM
cb_ferrari_vram_pose:   .res 1          ; Pose index resident in VRAM $C000 ($FF=none)
cb_ferrari_target_pose: .res 1          ; Requested pose index from CbOamLatch
cb_ferrari_chr_pending: .res 1          ; Non-zero -> stream Ferrari CHR to VRAM $C000
cb_ferrari_chr_deferred:.res 1          ; Frames deferred due to dirty-col spike

; V-IRQ-safe scratch for cb_latch_ferrari_oam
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
cb_oam_brake_on:        .res 2          ; Precomputed $0000 or $0002 for fast brake check
cb_oam_out_off:         .res 2

; Main-loop scratch for HUD OAM builder (independent of V-IRQ scratch)
cb_oam_hud_x:           .res 2
cb_oam_hud_y:           .res 1
cb_oam_hud_tile:        .res 1
cb_oam_hud_attr:        .res 1
cb_oam_hud_size:        .res 1
cb_oam_hud_slot:        .res 1

; ==============================================================================
; LORAM Contiguous 544-Byte Shadow OAM Buffer
; ==============================================================================
.segment "LORAM"
cb_oam_low:             .res 512        ; 128 x 4 B: X_lo, Y, Tile, Attr
cb_oam_high:            .res 32         ; 128 x 2 b: X_msb (bit0), Size (bit1)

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

; ==============================================================================
; CODE Segment (FastROM $80:xxxx — 3.58 MHz Fast Interrupt-Safe OAM Driver)
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; _cb_oam_write_slot_irq (internal helper, FastROM — A8, I16, DB=$80)
; Writes one sprite into Shadow OAM (low + high tables) with O(1) LUT packing.
; ------------------------------------------------------------------------------
_cb_oam_write_slot_irq:
        RW_assume a8i16
        ; Clip horizontally: valid range is [-16..255] -> (x + 16) unsigned < 272
        RW a16
        lda     z:cb_oam_tmp_x
        clc
        adc     #$0010
        cmp     #272
        bcs     @hide_slot

        ; Clip vertically: valid hardware OAM Y range is [0..223]
        lda     z:cb_oam_tmp_y
        cmp     #224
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
        xba                                     ; Clear B=0 for 8-bit TAX
        lda     z:cb_oam_tmp_size
        and     #$01
        asl     a                               ; bit 1 = size
        sta     z:cb_oam_tmp_size
        lda     z:cb_oam_tmp_x+1
        and     #$01                            ; bit 0 = X_msb
        ora     z:cb_oam_tmp_size               ; bits2 = 0..3
        sta     z:cb_oam_tmp_size

        lda     z:cb_oam_slot
        and     #$03
        tax                                     ; X = slot & 3 (0..3)
        lda     a:_cb_oam_hi_clear,x            ; FastROM read!
        pha                                     ; Clear mask on stack
        txa
        asl     a
        asl     a                               ; (slot & 3) << 2
        ora     z:cb_oam_tmp_size               ; LUT index (0..15)
        tax
        lda     a:_cb_oam_hi_or,x               ; Shifted 2-bit OR value
        pha                                     ; OR value on stack

        lda     z:cb_oam_slot
        lsr     a
        lsr     a                               ; Byte index = slot >> 2 (0..31)
        tax
        lda     a:cb_oam_high,x
        and     2,s                             ; Apply clear mask
        ora     1,s                             ; Apply new 2-bit field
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
        lda     #(CB_OAM_HIDDEN_Y << 8)         ; X=0, Y=$E0
        sta     a:cb_oam_low+0,x
        RW a8
        rts

; ------------------------------------------------------------------------------
; cb_oam_dma_ferrari_chr
; Streams target Ferrari pose's 4bpp OAM CHR (<= 1536 B) to VRAM $C000 via DMA7.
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
; Builds Ferrari (Slots 16..47) and rear-wheel smoke/spray (Slots 0..15) into
; Shadow OAM from CB_OUT::oam_latch during active display (before submit) so
; V=209 V-IRQ only performs the fast 544 B OAM DMA (~3.6 sl) instead of 30 sl!
;
; Race & Pose-Sync Safety:
;   - Clears z:cb_oam_dirty = 0 first so V-IRQ never DMAs a half-written OAM
;     table; sets z:cb_oam_dirty = 1 atomically upon completion.
;   - Predicts exact flip-VBlank VRAM $C000 pose (matching cb_ppu_virq_dma.s:
;     uses new_pose when dirty_cnt <= 16, dirty_cnt > 20, or deferred != 0;
;     uses current cb_ferrari_vram_pose when 17..20 & deferred == 0!).
;
; In:       X (16-bit) = CB_SRAM_OUT0_OFF ($0600) or CB_SRAM_OUT1_OFF ($1100)
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; ------------------------------------------------------------------------------
cb_latch_ferrari_oam:
        RW_assume a8i16
        RW_push set:a8i16
        stz     z:cb_oam_dirty                  ; Race guard: never DMA half-written OAM!
        stx     z:cb_oam_out_off

        ; 1) Unrolled hide of Smoke Slots 0..15 & Ferrari Slots 16..47 (< 0.9 lines!)
        RW a16
        lda     #(CB_OAM_HIDDEN_Y << 8)         ; X=0, Y=$E0
        .repeat (CB_OAM_COUNT_SMOKE + CB_OAM_COUNT_FERRARI), s_i
            sta a:cb_oam_low + (s_i * 4)
        .endrepeat
        ; Zero high-table bytes 0..11 (6 words = 30 cycles!)
        .repeat 6, h_i
            stz a:cb_oam_high + (h_i * 2)
        .endrepeat

        ; 2) Read CbOamLatch fields from $70:(out_off + CB_OUT_OAM_LATCH_OFF)
        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax

        lda     f:$700000 + CbOamLatch::ferrari_x,x
        sta     z:cb_oam_fx
        lda     f:$700000 + CbOamLatch::ferrari_y,x
        sta     z:cb_oam_fy
        lda     f:$700000 + CbOamLatch::ferrari_flags,x
        sta     z:cb_oam_fflags

        ; 3) Build Smoke / Water Spray Slots 0..15 (CB_OAM_ATTR_PRIO2 = $20)
        lda     f:$700000 + CbOamLatch::smoke_l_frame,x
        cmp     #$FFFF
        beq     @skip_smoke_l
        jsr     _cb_emit_smoke_pair_l
@skip_smoke_l:

        lda     z:cb_oam_out_off
        clc
        adc     #CB_OUT_OAM_LATCH_OFF
        tax
        lda     f:$700000 + CbOamLatch::smoke_r_frame,x
        cmp     #$FFFF
        beq     @skip_smoke_r
        jsr     _cb_emit_smoke_pair_r
@skip_smoke_r:

        ; 4) Build Ferrari + Passengers Slots 16..47 (CB_OAM_ATTR_PRIO2 = $20)
        RW a8
        lda     z:cb_oam_fflags
        bit     #$04                            ; Bit 2 = visible?
        bne     @ferrari_vis
        brl     @latch_done

@ferrari_vis:
        ; Predict exact pose resident in VRAM $C000 when this frame flips:
        ;   - new_pose == vram_pose                -> vram_pose
        ;   - deferred != 0                        -> new_pose (streams on flip!)
        ;   - dirty_cnt <= 16 OR dirty_cnt > 20    -> new_pose (streams on flip/half-2!)
        ;   - dirty_cnt in 17..20 & deferred == 0  -> vram_pose (1-frame spike deferral!)
        ldx     z:cb_oam_out_off
        lda     f:$700000 + CB_OUT_OAM_LATCH_OFF + CbOamLatch::ferrari_pose,x
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @newp_ok
        lda     #$00
@newp_ok:
        cmp     z:cb_ferrari_vram_pose
        beq     @use_pose_a
        tay                                     ; Save new_pose in Y low byte
        lda     z:cb_ferrari_chr_deferred
        bne     @use_new_pose_y
        lda     f:$700000 + CB_OUT_DIRTY_CNT_OFF,x
        cmp     #17                             ; <= 16 cols -> streams immediately!
        bcc     @use_new_pose_y
        cmp     #21                             ; > 20 cols -> 2-frame split streams on half-2!
        bcs     @use_new_pose_y
        ; 17..20 col spike with deferred == 0 -> V-IRQ defers CHR 1 frame, keep vram_pose!
        lda     z:cb_ferrari_vram_pose
        cmp     #CB_FERRARI_POSE_COUNT
        bcc     @use_pose_a
        lda     #$00
        bra     @use_pose_a
@use_new_pose_y:
        tya
@use_pose_a:
        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a                               ; pose * 8
        tax
        lda     f:cb_oam_ferrari_frames+6,x     ; meta_offset
        tax

        ; Precompute branchless HFLIP XOR ($0000/$4000) & brake flag ($0000/$0002) ONCE!
        lda     #$0000
        sta     z:cb_oam_hflip_xor
        lda     z:cb_oam_fflags
        bit     #$0001
        beq     @no_hf_pre
        lda     #$4000
        sta     z:cb_oam_hflip_xor
@no_hf_pre:
        lda     z:cb_oam_fflags
        and     #$0002
        sta     z:cb_oam_brake_on

        ; Pre-add CB_OAM_Y_OFFSET (16) to cb_oam_fy once outside loop
        lda     z:cb_oam_fy
        clc
        adc     #CB_OAM_Y_OFFSET
        sta     z:cb_oam_fy

        ; Read 4-byte metasprite header: .byte count, 0; .word large_mask
        RW a8
        lda     f:cb_oam_ferrari_metasprites,x
        bne     @has_cnt
        brl     @latch_done
@has_cnt:
        cmp     #CB_OAM_COUNT_FERRARI
        bcc     @cnt_ok
        lda     #CB_OAM_COUNT_FERRARI
@cnt_ok:
        sta     z:cb_oam_count

        RW a16
        lda     f:cb_oam_ferrari_metasprites+2,x
        sta     z:cb_oam_large_mask
        txa
        clc
        adc     #4
        sta     z:cb_oam_meta_ptr

        RW a8
        lda     #CB_OAM_SLOT_FERRARI
        sta     z:cb_oam_slot
        ldy     #(CB_OAM_SLOT_FERRARI * 4)      ; Y = running cb_oam_low byte offset

@meta_loop:
        ldx     z:cb_oam_meta_ptr
        RW a16
        ; Shift size bit out of large_mask into carry -> store 0 or 2 in tmp_size!
        lsr     z:cb_oam_large_mask
        lda     #$0000
        bcc     @sz_0
        lda     #$0002                          ; bit 1 = size (ready for high-table!)
@sz_0:
        sta     z:cb_oam_tmp_size               ; Full word ($0000 or $0002)

        ; Load (dx, dy) in ONE 16-bit read: lo=dx, hi=dy
        lda     f:cb_oam_ferrari_metasprites+0,x
        sta     z:cb_oam_tmp_y                  ; save hi=dy
        and     #$00FF
        bit     #$0080
        beq     @dx_pos
        ora     #$FF00
@dx_pos:
        ; Apply HFLIP dx mirror if hflip_xor != 0: -(dx + w) (ZERO pha/pla!)
        ldx     z:cb_oam_hflip_xor
        beq     @dx_add_fx
        clc
        adc     #$0008                          ; 8 px base width
        ldx     z:cb_oam_tmp_size               ; $0000 or $0002
        beq     @flip_neg
        adc     #$0008                          ; +8 more = 16 px width (C=0 guaranteed)
@flip_neg:
        eor     #$FFFF
        inc     a
@dx_add_fx:
        clc
        adc     z:cb_oam_fx
        sta     z:cb_oam_tmp_x

        ; Compute sy = fy_off + sext(dy) from saved high byte of tmp_y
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

        ; Clip: (sx + 16) < 272 and sy < 224
        lda     z:cb_oam_tmp_x
        clc
        adc     #$0010
        cmp     #272
        bcs     @meta_next_clip
        lda     z:cb_oam_tmp_y
        cmp     #224
        bcs     @meta_next_clip

        ; Write low-table X & Y in ONE 16-bit store! (lo=X, hi=Y)
        xba                                     ; Y into high byte
        and     #$FF00
        sta     z:cb_oam_tmp_y
        lda     z:cb_oam_tmp_x
        and     #$00FF
        ora     z:cb_oam_tmp_y
        sta     a:cb_oam_low+0,y

        ; Load (tile, attr) & advance meta_ptr by 4 in X! (ZERO pha/pla!)
        ldx     z:cb_oam_meta_ptr
        lda     f:cb_oam_ferrari_metasprites+2,x
        inx
        inx
        inx
        inx
        stx     z:cb_oam_meta_ptr
        and     #$CEFF                          ; Enforce Name Table 0 + Priority 2 ($20)
        ora     #$2000
        eor     z:cb_oam_hflip_xor              ; Branchless HFLIP ($0000 or $4000)!
        ldx     z:cb_oam_brake_on               ; Braking? (2 instrs fast-path when 0!)
        beq     @attr_wr_direct
        bit     #$0E00                          ; Pal 0 only -> brake Pal 1 ($0200)
        bne     @attr_wr_direct
        ora     #$0200
@attr_wr_direct:
        sta     a:cb_oam_low+2,y

        ; High-table OR (cb_oam_high[0..11] was zeroed — NO clear mask, ZERO pha/pla!)
        RW a8
        lda     z:cb_oam_tmp_x+1
        and     #$01
        ora     z:cb_oam_tmp_size               ; bits2 = (size<<1 | x_msb) in 0..3
        beq     @meta_next_a8
        sta     z:cb_oam_tmp_size
        lda     #$00
        xba
        lda     z:cb_oam_slot
        and     #$03
        asl     a
        asl     a
        ora     z:cb_oam_tmp_size               ; 0..15 LUT index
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
        beq     @latch_done
        brl     @meta_loop

@latch_done:
        RW a8
        lda     #$01
        sta     z:cb_oam_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_emit_smoke_pair_l / _cb_emit_smoke_pair_r (internal, FastROM, A16, I16)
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
        lda     #CB_OAM_SLOT_SMOKE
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
        lda     #(CB_OAM_SLOT_SMOKE + 2)
        sta     z:cb_oam_slot

_cb_emit_smoke_common:
        RW a16
        pla
        RW a8
        pha
        and     #$07
        asl     a
        clc
        adc     #CB_OBJ_TILE_SMOKE_BASE
        sta     z:cb_oam_tmp_tile
        pla
        and     #$10
        beq     @pal_smoke
        lda     #(CB_OAM_ATTR_PRIO2 | $0A)
        bra     @attr_ok
@pal_smoke:
        lda     #(CB_OAM_ATTR_PRIO2 | $08)
@attr_ok:
        sta     z:cb_oam_tmp_attr
        lda     #$01
        sta     z:cb_oam_tmp_size
        jsr     _cb_oam_write_slot_irq
        RW a16
        rts

; Reset libSFX static width tracker after internal a16 helper above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_oam_init
; Initializes all 128 Shadow OAM slots offscreen (Y=$E0), streams initial
; Pose 0 Ferrari CHR to VRAM $C000, and DMAs cleared OAM to PPU.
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

        lda     #$FF
        sta     z:cb_ferrari_vram_pose
        stz     z:cb_ferrari_target_pose
        stz     z:cb_ferrari_chr_pending
        stz     z:cb_ferrari_chr_deferred
        stz     z:cb_oam_dirty

        jsl     cb_oam_dma_ferrari_chr
        OAM_memcpy cb_oam_low
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oam_clear_hud_slots
; Hides bottom HUD OAM slots 48..127 cleanly.
; ------------------------------------------------------------------------------
cb_oam_clear_hud_slots:
        RW_push set:a8i16
        ldx     #(CB_OAM_SLOT_HUD * 4)
        lda     #CB_OAM_HIDDEN_Y
@clr_hud_low:
        stz     a:cb_oam_low+0,x
        sta     a:cb_oam_low+1,x
        stz     a:cb_oam_low+2,x
        stz     a:cb_oam_low+3,x
        inx
        inx
        inx
        inx
        cpx     #512
        bcc     @clr_hud_low

        ldx     #(CB_OAM_SLOT_HUD >> 2)
@clr_hud_hi:
        stz     a:cb_oam_high,x
        inx
        cpx     #32
        bcc     @clr_hud_hi

        lda     #$01
        sta     z:cb_oam_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oam_set_hud_sprite
; Places a single Priority-3 ($30) HUD sprite in Slots 48..127.
; ------------------------------------------------------------------------------
cb_oam_set_hud_sprite:
        RW_push set:a8i16
        lda     z:cb_oam_hud_slot
        cmp     #CB_OAM_SLOT_HUD
        bcc     @exit
        cmp     #128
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

        ; O(1) high-table update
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
; Renders an 8-segment tachometer/speed bar at bottom-left (Slots 48..55, Prio 3).
; In:  A (8-bit) = filled segments (0..8)
; ------------------------------------------------------------------------------
cb_oam_build_hud_gauges:
        RW_push set:a8i16
        pha

        lda     #CB_OAM_SLOT_HUD
        sta     z:cb_oam_hud_slot
        lda     #180
        sta     z:cb_oam_hud_y
        stz     z:cb_oam_hud_size

        ldy     #$0000
@seg_loop:
        RW a16
        tya
        asl     a
        asl     a
        asl     a
        clc
        adc     #12
        sta     z:cb_oam_hud_x
        RW a8

        tya
        cmp     1,s
        bcs     @empty_pip
        lda     #CB_OBJ_TILE_HUD_PIP_HI
        sta     z:cb_oam_hud_tile
        lda     #(CB_OAM_ATTR_PRIO3 | $0E)
        sta     z:cb_oam_hud_attr
        bra     @emit_pip
@empty_pip:
        lda     #CB_OBJ_TILE_HUD_BAR
        sta     z:cb_oam_hud_tile
        lda     #(CB_OAM_ATTR_PRIO3 | $0C)
        sta     z:cb_oam_hud_attr
@emit_pip:
        phy
        jsl     cb_oam_set_hud_sprite
        ply

        inc     z:cb_oam_hud_slot
        iny
        cpy     #8
        bcc     @seg_loop

        pla
        RW_pull
        rtl
