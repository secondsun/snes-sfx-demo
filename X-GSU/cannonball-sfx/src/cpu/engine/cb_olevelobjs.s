; ==============================================================================
; cb_olevelobjs.s — Authentic 68-Sprite Start Line, 15-Stage SPRITE_MASTER_TABLE
;                   Scenery Streamer & 9-Mode Perspective Projector
;
; Provides:
;   - cb_eng_project_and_emit (A16/I16 fast path): Shared OSprites perspective
;     projector & Bank $70 CbSpriteCmd ($70:A200) emitter with:
;       * 9-mode draw_props anchor offsets (left/right/center x top/bottom/center)
;       * HFLIP & half-scale zoom2 (crowds/debris) support
;       * Hill-crest occlusion & curve-hugging cb_road_screen_cx alignment
;       * Pipelined zero-NOP hardware multiplies & overlapped WRDIVs
;   - cb_olevelobjs_init / cb_olevelobjs_reset_lap / cb_olevelobjs_tick:
;       * On Stage 0 start: spawns authentic 68-entry SPRITE_DEF_PROPS1 Start Line
;         (START banner, towers, palms, bushes, flagman, cheering crowds)
;       * On ALL 15 stages (0..14): streams stage-bound SPRITE_MASTER_TABLE
;         events & frequency-bitmask multi-sprite clusters from SNES_F6 where
;         every descriptor is pre-baked for THAT stage's BG1 palette!
;       * Switches Stage 0 BG1 scene accents (Start Plaza -> Beachfront) via
;         cb_pal_set_bg1_scene past seg > 80
;       * Preserves curved-horizon sprites across sharp bends (never prematurely
;         despawns horizontally off-screen sprites before passing camera!)
; ==============================================================================

.include "cb_engine_defs.i"

; Active scenery slot layout (16 bytes per slot, CB_MAX_SCENERY = 80 -> 1,280 B)
; CB_OBJ_ZVAL is Q8.8 fixed point of z_half (high byte = z_half = 0..255).
CB_OBJ_ACTIVE           = 0             ; word: 0=free, 1=active
CB_OBJ_ZVAL             = 2             ; word: Q8.8 z_half ($0000..$FFFF, hi=0..255)
CB_OBJ_XW               = 4             ; signed word: base world X offset
CB_OBJ_DESC_ID          = 6             ; word: index into Bank $6F cb_sprite_desc_table
CB_OBJ_YW               = 8             ; word: upward elevation in source pixels (0..255)
CB_OBJ_FLAGS            = 10            ; word: CB_SCEN_FL_* (HFLIP/NO_WIDE/COLL/ZOOM2)
CB_OBJ_BUMPED           = 12            ; word: 1 if already bumped player on this pass
CB_OBJ_DPROPS           = 14            ; word: 9-mode draw_props anchor nibble (0..15)
CB_OBJ_STRIDE           = 16

; ==============================================================================
; ZEROPAGE Projector Inputs & Hot Descriptor Cache (26 bytes)
; ==============================================================================
.segment "ZEROPAGE": zeropage

; Shared projection inputs (populated in A16 before jsl cb_eng_project_and_emit)
cb_proj_desc_id:        .res 2          ; Descriptor index (0..CB_SPRITE_DESC_COUNT-1)
cb_proj_xw:             .res 2          ; Signed world X offset from Road 0 center
cb_proj_yw:             .res 2          ; Unsigned upward elevation in source pixels
cb_proj_z_half:         .res 2          ; Perspective z_half = z_hi >> 1 (12..255)
cb_proj_flags:          .res 2          ; Extra CB_SPR_FLAG_* + CB_SCEN_FL_ZOOM2
cb_proj_dprops:         .res 2          ; 9-mode draw_props anchor nibble (0..15, default 8)

; Internal projector ZP cache (preserves direct-page speed under DB=$70!)
cb_proj_desc_off:       .res 2          ; Byte offset (desc_id * 16) into Bank $6F desc table
cb_proj_src_w:          .res 2
cb_proj_src_h:          .res 2
cb_proj_dst_w:          .res 2          ; Scaled logical width (2..128)
cb_proj_dst_h:          .res 2          ; Scaled screen height (3..192)
cb_obj_cur_off:         .res 2          ; Byte offset of current scenery slot during tick
cb_obj_flags_cur:       .res 2          ; Cached CB_OBJ_FLAGS for current active slot

; Leaf-only projector scratch aliased to main-loop ZPAD ($00..$0F; never touched by IRQ/NMI)
cb_proj_z_bucket        = ZPAD + 0      ; 255 - z_half (0=nearest..255=farthest)
cb_proj_ground_y        = ZPAD + 2      ; Road ground scanline (0..175)
cb_proj_clip_bot        = ZPAD + 4      ; Hill crest clip_bottom (crest_top or 176)
cb_proj_screen_x        = ZPAD + 6      ; Signed logical left X
cb_proj_screen_y        = ZPAD + 8      ; Signed screen top Y (holds temp elev in Phase B)
cb_proj_xw_abs          = ZPAD + 10     ; |xw| clamped to 0..2047
cb_proj_tmp             = ZPAD + 12     ; dx_snes accumulator
cb_proj_z_x             = ZPAD + 14     ; round(z_half * 205 / 256) (0..204, word)

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

; High-water active slot tracking for Bank $70 in-place CbWorldSprite pool ($70:B400)
cb_obj_hi_cnt:          .res 2          ; Active scan count passed to FX3 (0..CB_MAX_SCENERY)
cb_obj_hi_bytes:        .res 2          ; cb_obj_hi_cnt * .sizeof(CbWorldSprite)

; Per-stage SPRITE_MASTER_TABLE streamer state (matches OSprites::sprite_control)
cb_obj_ev_ptr_lo:       .res 2          ; 16-bit offset of active stage's event list in SNES_F6
cb_obj_ev_bank:         .res 2          ; Bank byte (^_cb_scen_ev_XX, $F6)
cb_obj_ev_count:        .res 2          ; Number of events in active stage
cb_obj_ev_idx:          .res 2          ; Next unread event index (0..ev_count)
cb_obj_seg_pos:         .res 2          ; Current streamer road position (0..1916)
cb_obj_seg_rem:         .res 2          ; Remaining sprites in active event segment
cb_obj_seg_freq:        .res 2          ; 16-bit rotating frequency bitmask
cb_obj_pat_data:        .res 2          ; 16-bit offset of active pattern's entry array in SNES_F6
cb_obj_pat_cnt:         .res 2          ; Entry count in active pattern (1..64)
cb_obj_pat_idx:         .res 2          ; Circular pattern entry cursor (0..pat_cnt-1)
cb_obj_cur_scene:       .res 2          ; Active BG1 scene accent index (Stage 0: 0->1 past seg 80)
cb_obj_track_pos:       .res 2          ; Current scaled track pos (0..1916)
cb_obj_step_cap:        .res 2          ; Per-frame spawn step guard
cb_obj_seed_cnt:        .res 2          ; Stage-entry pre-seed counter
cb_obj_seed_z:          .res 2          ; Stage-entry pre-seed depth

; ==============================================================================
; RODATA Segment (Bank $80 FastROM — directly indexed via DB = $80)
; ==============================================================================
.segment "RODATA"

; Precomputed arcade->SNES horizontal scale: round(z_half * 205 / 256) for z_half=0..255
; Matches osprites_vectors.json ((xw * z_hi) >> 9) * 4 / 5 in a single table lookup!
_cb_z_x_scale_lut:
        .repeat 256, zh_i
            .byte (((zh_i * 205) + 128) >> 8)
        .endrepeat

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_eng_project_and_emit
; Projects a single world sprite into SNES 2x1 mosaic logical coordinates with
; 9-mode draw_props anchor offsets and appends a 32-byte CbSpriteCmd into
; cb_render_queue ($70:A200).
;
; Inputs (ZEROPAGE):
;   z:cb_proj_desc_id, z:cb_proj_xw, z:cb_proj_yw, z:cb_proj_z_half,
;   z:cb_proj_flags, z:cb_proj_dprops
; Preconditions: A16, I16, GSU_SCMR = $00, DB = $80.
; Postconditions: Returns in A16, I16, DB = $80; Carry = 0 iff horizontally culled
;                 off the left/right screen edge, Carry = 1 otherwise.
; Clobbers: A, X, Y, ZPAD ($00..$0F)
; ------------------------------------------------------------------------------
cb_eng_project_and_emit:
        RW_assume a16i16

        ; --- Phase A (A16): Queue capacity, Z bounds, Bank $6F width/height, |xw| ---
        lda     z:cb_eng_queue_off
        cmp     #(CB_MAX_QUEUE_EMIT * .sizeof(CbSpriteCmd))
        bcs     @proj_skip_top

        lda     z:cb_proj_z_half
        cmp     #12                             ; z_hi >= 24
        bcc     @proj_skip_top
        cmp     #256                            ; z_hi < 512
        bcs     @proj_skip_top
        tay                                     ; Y = z_half (12..255)

        ; Clamp descriptor ID cleanly to [0 .. CB_SPRITE_DESC_COUNT-1]
        lda     z:cb_proj_desc_id
        cmp     #CB_SPRITE_DESC_COUNT
        bcc     @did_ok
        lda     #$0000
@did_ok:
        asl     a
        asl     a
        asl     a
        asl     a
        tax
        stx     z:cb_proj_desc_off
        lda     f:cb_sprite_desc_table + CbSpriteDesc::width,x
        beq     @proj_skip_top
        sta     z:cb_proj_src_w
        lda     f:cb_sprite_desc_table + CbSpriteDesc::height,x
        beq     @proj_skip_top
        sta     z:cb_proj_src_h

        ; Compute |xw| clamped to [0..2047] (supports wide desert/beach SPRITE_MASTER_TABLE!)
        lda     z:cb_proj_xw
        bpl     @xw_pos
        eor     #$FFFF
        inc     a
@xw_pos:
        cmp     #2048
        bcc     @xw_clamped
        lda     #2047
@xw_clamped:
        sta     z:cb_proj_xw_abs                ; lo = xw_lo (0..255), hi = xw_hi (0..7)
        bra     @phase_b

@proj_skip_top:
        sec
        rtl

        ; --- Phase B (A8): 4 Pipelined Hardware Multiplies (ZERO dead NOPs!) ---
@phase_b:
        RW a8

        ; Mul #1: dst_h = (src_h * z_half) >> 8 (halved if CB_SCEN_FL_ZOOM2 set!)
        lda     z:cb_proj_src_h
        sta     WRMPYA
        lda     z:cb_proj_z_half
        sta     WRMPYB                          ; [0] 8 cycles
        lda     #255                            ; 2 cyc
        sec                                     ; 2 cyc
        sbc     z:cb_proj_z_half                ; 3 cyc
        sta     z:cb_proj_z_bucket              ; 3 cyc -> 10 cycles! RDMPYH ready
        lda     RDMPYH
        ; Test CB_SCEN_FL_ZOOM2 ($08) without clobbering A
        pha
        lda     z:cb_proj_flags
        and     #CB_SCEN_FL_ZOOM2
        beq     @no_z2_h
        pla
        lsr     a
        bra     @chk_dh_min
@no_z2_h:
        pla
@chk_dh_min:
        cmp     #3                              ; Cull tiny <3px horizon speckle
        bcc     @proj_skip_a8
        sta     z:cb_proj_dst_h

        ; Mul #2: dst_w = ((src_w * z_half) >> 8) >> 1 (halved again if ZOOM2!)
        lda     z:cb_proj_src_w
        sta     WRMPYA
        lda     z:cb_proj_z_half
        sta     WRMPYB                          ; [0] 8 cycles
        stz     z:cb_proj_z_bucket+1            ; 3 cyc
        stz     z:cb_proj_dst_h+1               ; 3 cyc
        lda     a:_cb_z_x_scale_lut,y           ; 4 cyc -> round(z_half * 205 / 256)
        sta     z:cb_proj_z_x                   ; 3 cyc -> 13 cycles! RDMPYH ready
        lda     RDMPYH
        lsr     a                               ; /2 for 2x1 logical mosaic width
        pha
        lda     z:cb_proj_flags
        and     #CB_SCEN_FL_ZOOM2
        beq     @no_z2_w
        pla
        lsr     a
        bra     @chk_dw_min
@no_z2_w:
        pla
@chk_dw_min:
        cmp     #2                              ; Cull tiny <2 logical px speckle
        bcc     @proj_skip_a8
        sta     z:cb_proj_dst_w

        ; Mul #3: ground_y = horizon_y + ((road_span * z_half) >> 8)
        lda     z:cb_eng_road_span
        sta     WRMPYA
        lda     z:cb_proj_z_half
        sta     WRMPYB                          ; [0] 8 cycles
        stz     z:cb_proj_dst_w+1               ; 3 cyc
        stz     z:cb_proj_z_x+1                 ; 3 cyc
        stz     z:cb_proj_tmp+1                 ; 3 cyc -> 9 cycles! RDMPYH ready
        lda     RDMPYH
        clc
        adc     z:cb_eng_horizon_y
        cmp     #CB_SCREEN_H
        bcc     @gy_ok
        lda     #(CB_SCREEN_H - 1)
@gy_ok:
        sta     z:cb_proj_ground_y

        ; Mul #4: dx_lo = (xw_abs_lo * z_x) >> 8
        lda     z:cb_proj_xw_abs
        sta     WRMPYA
        lda     z:cb_proj_z_x
        sta     WRMPYB                          ; [0] 8 cycles
        stz     z:cb_proj_ground_y+1            ; 3 cyc
        stz     z:cb_proj_screen_y              ; 3 cyc (temp elev = 0)
        stz     z:cb_proj_screen_y+1            ; 3 cyc -> 9 cycles! RDMPYH ready
        lda     RDMPYH
        sta     z:cb_proj_tmp

        ; Optional Mul #5: upward elevation (overhead banners/clouds; skipped for ground sprites)
        lda     z:cb_proj_yw
        beq     @phase_c
        sta     WRMPYA
        lda     z:cb_proj_z_half
        sta     WRMPYB
        nop
        nop
        nop
        nop
        lda     RDMPYH
        sta     z:cb_proj_screen_y
        bra     @phase_c

@proj_skip_a8:
        RW_assume a8
        RW a16
@proj_skip_fast:
        RW_assume a16
        sec
        rtl

        ; --- Phase C (A16): Hill-Crest Occlusion, 9-Mode Anchor Y/X & Visibility Cull ---
@phase_c:
        RW_assume a8
        RW a16

        lda     #CB_SCREEN_H
        sta     z:cb_proj_clip_bot

        ; Check if sprite sits behind an active hill crest (crest_scan_row >= 5 && > z_half)
        lda     z:cb_eng_crest_scan_row
        cmp     #5
        bcc     @calc_y
        cmp     z:cb_proj_z_half
        bcc     @calc_y
        beq     @calc_y
        sec
        sbc     z:cb_proj_z_half
        lsr     a
        clc
        adc     z:cb_eng_crest_top
        cmp     #CB_SCREEN_H
        bcc     @crest_gy_ok
        lda     #(CB_SCREEN_H - 1)
@crest_gy_ok:
        sta     z:cb_proj_ground_y
        lda     z:cb_eng_crest_top
        sta     z:cb_proj_clip_bot

@calc_y:
        ; y_anchor = ground_y - elev (temp elev in z:cb_proj_screen_y)
        lda     z:cb_proj_ground_y
        sec
        sbc     z:cb_proj_screen_y
        tay                                     ; Y = y_anchor

        ; Apply 9-mode Y anchor from (cb_proj_dprops & $0C) >> 2:
        ;   2 (BOTTOM = $08) -> y_anchor - dst_h (most common!)
        ;   1 (TOP    = $04) -> y_anchor
        ;   0 / 3 (CENTER)   -> y_anchor - (dst_h >> 1)
        lda     z:cb_proj_dprops
        and     #$000C
        cmp     #$0008
        beq     @y_anchor_bot
        cmp     #$0004
        beq     @y_anchor_top
        ; Center Y: y_anchor - (dst_h >> 1)
        lda     z:cb_proj_dst_h
        lsr     a
        sta     z:cb_proj_screen_y
        tya
        sec
        sbc     z:cb_proj_screen_y
        bra     @y_anchored
@y_anchor_top:
        tya
        bra     @y_anchored
@y_anchor_bot:
        tya
        sec
        sbc     z:cb_proj_dst_h
@y_anchored:
        sta     z:cb_proj_screen_y

        ; Vertical visibility cull:
        ;   1) screen_y >= clip_bot (signed) -> occluded behind hill crest / bottom
        sec
        sbc     z:cb_proj_clip_bot
        bpl     @proj_skip_fast
        ;   2) (screen_y + dst_h) < 25 -> completely above top HUD band
        lda     z:cb_proj_screen_y
        clc
        adc     z:cb_proj_dst_h
        cmp     #25
        bmi     @proj_skip_fast

        ; Complete dx_snes = dx_lo + xw_hi * z_x (supports xw_hi = 0..7)
        lda     z:cb_proj_xw_abs
        xba
        and     #$00FF
        beq     @get_road_cx
        tay
        lda     z:cb_proj_tmp
@add_hi_zx:
        clc
        adc     z:cb_proj_z_x
        dey
        bne     @add_hi_zx
        sta     z:cb_proj_tmp

@get_road_cx:
        lda     z:cb_eng_road_fb_valid
        beq     @cx_fallback
        lda     z:cb_proj_ground_y
        asl     a
        tax
        lda     f:CB_ROAD_SCREEN_CX_LONG,x
        clc
        adc     #128
        cmp     #513
        bcs     @cx_fallback
        sec
        sbc     #128
        bra     @apply_dx_sign

@cx_fallback:
        lda     z:cb_eng_cx_fallback

@apply_dx_sign:
        bit     z:cb_proj_xw
        bmi     @dx_sub
        clc
        adc     z:cb_proj_tmp
        bra     @to_logical_x
@dx_sub:
        sec
        sbc     z:cb_proj_tmp

@to_logical_x:
        ; logical_x = screen_x_256 >> 1 (arithmetic shift)
        cmp     #$8000
        ror     a
        tay                                     ; Y = logical_x

        ; Apply 9-mode X anchor from (cb_proj_dprops & $03):
        ;   0 / 3 (CENTER)  -> logical_x - (dst_w >> 1) (most common!)
        ;   1 (LEFT  = $01) -> logical_x
        ;   2 (RIGHT = $02) -> logical_x - dst_w
        lda     z:cb_proj_dprops
        and     #$0003
        cmp     #$0001
        beq     @x_anchor_left
        cmp     #$0002
        beq     @x_anchor_right
        ; Center X
        lda     z:cb_proj_dst_w
        lsr     a
        sta     z:cb_proj_screen_x
        tya
        sec
        sbc     z:cb_proj_screen_x
        bra     @x_anchored
@x_anchor_left:
        tya
        bra     @x_anchored
@x_anchor_right:
        tya
        sec
        sbc     z:cb_proj_dst_w
@x_anchored:
        sta     z:cb_proj_screen_x

        ; Horizontal visibility cull: screen_x >= 127 OR (screen_x + dst_w) <= 0
        cmp     #127
        bpl     @proj_cull_horiz
        clc
        adc     z:cb_proj_dst_w
        beq     @proj_cull_horiz
        bpl     @emit_cmd
@proj_cull_horiz:
        clc                                     ; C = 0 signals horizontal off-screen cull!
        rtl

        ; --- Phase D (DB=$70): Emit 32-byte CbSpriteCmd with Overlapped WRDIVs ---
@emit_cmd:
        lda     z:cb_proj_src_w
        xba
        sta     WRDIVL
        RW a8
        lda     z:cb_proj_dst_w
        sta     WRDIVB
        pea     $8070
        plb                                     ; DB = $70 (FX3 SRAM), $80 saved on stack
        RW a16

        ldx     z:cb_proj_desc_off
        lda     f:cb_sprite_desc_table + CbSpriteDesc::rom_bank,x
        pha
        lda     f:cb_sprite_desc_table + CbSpriteDesc::rom_addr,x
        tay

        ldx     z:cb_eng_queue_off
        stz     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::next_ptr,x
        lda     z:cb_proj_z_bucket
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::z_bucket,x
        lda     z:cb_proj_screen_x
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::screen_x,x
        lda     z:cb_proj_screen_y
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::screen_y,x

        lda     f:RDDIVL
        bne     @ustep_nz
        lda     #$0001
@ustep_nz:
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::u_step,x

        lda     z:cb_proj_src_h
        xba
        sta     f:WRDIVL
        RW a8
        lda     z:cb_proj_dst_h
        sta     f:WRDIVB
        RW a16

        lda     z:cb_proj_dst_w
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::dst_w,x
        lda     z:cb_proj_dst_h
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::dst_h,x
        pla
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_bank,x
        tya
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_addr,x
        lda     z:cb_proj_src_w
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_w,x
        lda     z:cb_proj_src_h
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_h,x

        lda     f:RDDIVL
        bne     @vstep_nz
        lda     #$0001
@vstep_nz:
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::v_step,x

        ; Strip internal CB_SCEN_FL_ZOOM2 ($08) before writing CbSpriteCmd::flags
        lda     z:cb_proj_flags
        and     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_SHADOW | CB_SPR_FLAG_CLIP_HILL)
        ora     #CB_SPR_FLAG_ENABLED
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::flags,x
        lda     z:cb_proj_clip_bot
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::clip_bottom,x

        plb                                     ; Restore DB = $80!
        txa
        clc
        adc     #.sizeof(CbSpriteCmd)
        sta     z:cb_eng_queue_off
        inc     z:cb_eng_spr_count
        sec
        rtl

; ------------------------------------------------------------------------------
; _cb_obj_alloc_and_spawn (internal, ROM2 — A16, I16, DB=$80)
; Allocates first free slot (z_half == 0) directly in Bank $70 $70:B400
; (CbWorldSprite[0..79]) and fills it from ZP inputs, translating CB_SCEN_FL_*
; into CB_SPR_FLAG_* once at spawn time!
; Preconditions: GSU_SCMR = $00, A16, I16, DB = $80.
; ------------------------------------------------------------------------------
_cb_obj_alloc_and_spawn:
        RW_assume a16i16
        ldx     #$0000
@find_free:
        lda     f:CB_RAW_SCENERY_LONG + CbWorldSprite::z_half,x
        beq     @found_slot
        txa
        clc
        adc     #.sizeof(CbWorldSprite)
        tax
        cpx     #(CB_MAX_SCENERY * .sizeof(CbWorldSprite))
        bcc     @find_free
        rts

@found_slot:
        ; Clamp desc_id once at spawn time to [0 .. CB_SPRITE_DESC_COUNT-1]
        lda     z:cb_proj_desc_id
        cmp     #CB_SPRITE_DESC_COUNT
        bcc     @sp_did_ok
        lda     #$0000
@sp_did_ok:
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::desc_id,x
        lda     z:cb_proj_xw
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::xw,x
        lda     z:cb_proj_yw
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::yw,x
        lda     z:cb_proj_z_half
        bne     @sp_zh_nz
        lda     #$0001
@sp_zh_nz:
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::z_half,x
        xba
        and     #$FF00
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::z_val,x
        lda     #$0000
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::bumped,x
        lda     z:cb_proj_dprops
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::draw_props,x

        ; Translate CB_SCEN_FL_* (bit0=HFLIP, bit1=NO_WIDE, bit2=COLL, bit3=ZOOM2)
        ; into CbWorldSprite::flags (bit0=HFLIP, bit2=CLIP_HILL, bit3=ZOOM2,
        ; bit4=NO_WIDE, bit5=COLLIDABLE, bit7=ENABLED)
        lda     z:cb_proj_flags
        and     #(CB_SCEN_FL_HFLIP | CB_SCEN_FL_ZOOM2)
        ora     #(CB_SPR_FLAG_CLIP_HILL | CB_SPR_FLAG_ENABLED)
        sta     z:cb_obj_flags_cur
        lda     z:cb_proj_flags
        bit     #CB_SCEN_FL_NO_WIDE_ADD
        beq     @sp_chk_coll
        lda     z:cb_obj_flags_cur
        ora     #CB_SPR_FLAG_NO_WIDE
        sta     z:cb_obj_flags_cur
@sp_chk_coll:
        lda     z:cb_proj_flags
        bit     #CB_SCEN_FL_COLLIDABLE
        beq     @sp_wr_fl
        lda     z:cb_obj_flags_cur
        ora     #CB_SPR_FLAG_COLLIDABLE
        sta     z:cb_obj_flags_cur
@sp_wr_fl:
        lda     z:cb_obj_flags_cur
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::flags,x

        ; Update high-water scan bound if this slot >= cb_obj_hi_bytes
        txa
        clc
        adc     #.sizeof(CbWorldSprite)
        cmp     a:cb_obj_hi_bytes
        bcc     @sp_done
        beq     @sp_done
        sta     a:cb_obj_hi_bytes
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_obj_hi_cnt
@sp_done:
        rts

; ------------------------------------------------------------------------------
; _cb_obj_spawn_pat_entry (internal, ROM2 — A16, I16, DB=$80)
; Decrements circular pattern cursor cb_obj_pat_idx, reads the 8-byte pattern
; entry from SNES_F6 [cb_obj_pat_data + idx*8], and spawns it at z_half = A.
; In:  A (16-bit) = initial z_half (14..180)
; ------------------------------------------------------------------------------
_cb_obj_spawn_pat_entry:
        RW_assume a16i16
        sta     z:cb_proj_z_half
        lda     a:cb_obj_pat_cnt
        beq     @pat_ret

        ; Circular decrement: idx--; if idx < 0 -> idx = pat_cnt - 1
        lda     a:cb_obj_pat_idx
        dec     a
        bpl     @idx_ok
        lda     a:cb_obj_pat_cnt
        dec     a
@idx_ok:
        sta     a:cb_obj_pat_idx

        ; Set 24-bit ZPAD pointer = (SNES_F6 bank : cb_obj_pat_data + idx * 8)
        asl     a
        asl     a
        asl     a
        clc
        adc     a:cb_obj_pat_data
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_obj_ev_bank
        sta     z:ZPAD+2
        RW a16

        ; Read 8-byte pattern entry: +0=desc_id, +2=xw, +4=yw_px(lo)/fh(hi), +6=flags(lo)/dprops(hi)
        ldy     #$0000
        lda     [ZPAD],y
        sta     z:cb_proj_desc_id
        ldy     #$0002
        lda     [ZPAD],y
        sta     z:cb_proj_xw
        ldy     #$0004
        lda     [ZPAD],y
        and     #$00FF
        sta     z:cb_proj_yw
        ldy     #$0006
        lda     [ZPAD],y
        pha
        and     #$00FF
        ; Authentic olevelobjs.cpp:185: set WIDE_ROAD (NO_WIDE_ADD) when road_width > $0118!
        ldx     a:cb_eng_road_width
        cpx     #$0119
        bcc     @pat_nw_ok
        ora     #CB_SCEN_FL_NO_WIDE_ADD
@pat_nw_ok:
        sta     z:cb_proj_flags
        pla
        xba
        and     #$000F
        sta     z:cb_proj_dprops

        jsr     _cb_obj_alloc_and_spawn
@pat_ret:
        rts

; ------------------------------------------------------------------------------
; _cb_obj_activate_event (internal, ROM2 — A16, I16, DB=$80)
; Activates event cb_obj_ev_idx from the active stage's SPRITE_MASTER_TABLE
; event list in SNES_F6 and advances cb_obj_ev_idx.
; ------------------------------------------------------------------------------
_cb_obj_activate_event:
        RW_assume a16i16
        lda     a:cb_obj_ev_idx
        cmp     a:cb_obj_ev_count
        bcc     @ev_valid
        rts
@ev_valid:
        asl     a
        asl     a                               ; ev_idx * 4
        clc
        adc     a:cb_obj_ev_ptr_lo
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_obj_ev_bank
        sta     z:ZPAD+2
        RW a16

        ; +0 = pos, +2 = total_sprites (lo), +3 = stage_pat_id (hi)
        ldy     #$0000
        lda     [ZPAD],y
        sta     a:cb_obj_seg_pos
        ldy     #$0002
        lda     [ZPAD],y
        pha
        and     #$00FF
        sta     a:cb_obj_seg_rem
        pla
        xba
        and     #$00FF                          ; stage_pat_id
        cmp     #CB_SCENERY_PAT_COUNT
        bcc     @spid_ok
        lda     #$0000
@spid_ok:
        asl     a
        tax
        lda     f:cb_scenery_pat_ptrs,x         ; 16-bit offset of _cb_scen_pat_XXX in SNES_F6
        sta     z:ZPAD+0                        ; ZPAD+2 is already SNES_F6 bank!

        ; Pattern header: +0 = freq_mask, +2 = entry_count, +4 = entry array
        ldy     #$0000
        lda     [ZPAD],y
        sta     a:cb_obj_seg_freq
        ldy     #$0002
        lda     [ZPAD],y
        sta     a:cb_obj_pat_cnt
        lda     z:ZPAD+0
        clc
        adc     #4
        sta     a:cb_obj_pat_data
        stz     a:cb_obj_pat_idx

        inc     a:cb_obj_ev_idx
        rts

; ------------------------------------------------------------------------------
; _cb_olevelobjs_load_stage_stream (internal, ROM2 — A16, I16, DB=$80)
; Clears all 80 scenery slots, binds active stage's SPRITE_MASTER_TABLE from
; cb_stage_scenery_tbl[cb_eng_stage], and:
;   - Stage 0: spawns all 68 authentic SPRITE_DEF_PROPS1 Start-Line sprites!
;   - Stages 1..14: NEVER spawns Start-Line banner; immediately pre-seeds first
;     stage pattern sprites at staggered depths so post-checkpoint stages open
;     with rich authentic scenery and 100% stage-matched BG1 palettes!
; ------------------------------------------------------------------------------
_cb_olevelobjs_load_stage_stream:
        RW_assume a16i16

        ; 1) Clear ALL 80 scenery slots directly in Bank $70 $70:B400 (zero leftovers!)
        lda     #$0000
        ldx     #$0000
@clr_pool:
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::z_half,x
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::z_val,x
        txa
        clc
        adc     #.sizeof(CbWorldSprite)
        tax
        lda     #$0000
        cpx     #(CB_MAX_SCENERY * .sizeof(CbWorldSprite))
        bcc     @clr_pool
        stz     a:cb_obj_hi_cnt
        stz     a:cb_obj_hi_bytes

        ; 2) Bind active stage's SPRITE_MASTER_TABLE header from cb_stage_scenery_tbl
        lda     a:cb_eng_stage
        cmp     #CB_STAGE_TOTAL
        bcc     @st_ok
        lda     #$0000
@st_ok:
        asl     a
        asl     a
        asl     a                               ; stage * 8
        tax
        lda     f:cb_stage_scenery_tbl + 0,x
        sta     a:cb_obj_ev_ptr_lo
        lda     f:cb_stage_scenery_tbl + 2,x
        and     #$00FF
        sta     a:cb_obj_ev_bank
        lda     f:cb_stage_scenery_tbl + 4,x
        sta     a:cb_obj_ev_count

        stz     a:cb_obj_ev_idx
        stz     a:cb_obj_seg_pos
        stz     a:cb_obj_seg_rem
        stz     a:cb_obj_seg_freq
        stz     a:cb_obj_pat_data
        stz     a:cb_obj_pat_cnt
        stz     a:cb_obj_pat_idx
        stz     a:cb_obj_cur_scene

        ; 3) Stage 0 -> spawn authentic 68-entry SPRITE_DEF_PROPS1 Start Line
        ;    ONLY when near the Start Line (cb_eng_road_seg < 40)!
        ;    Boot warps to mid/end Stage 0 (e.g. seg 506) skip PROPS1 & seed scenery.
        lda     a:cb_eng_stage
        bne     @seed_non_start_stage
        lda     a:cb_eng_road_seg
        cmp     #40
        bcs     @seed_non_start_stage

        ; Ensure Stage 0 Start Plaza BG1 accents (Scene 0) are active for Start Banner
        RW a8
        lda     #$00
        ldx     #$0000
        jsl     cb_pal_set_bg1_scene
        RW a16

        ldx     #$0000
        ldy     #$0000
@props1_loop:
        cpy     #CB_STARTLINE_PROPS1_COUNT
        bcs     @load_done
        phy
        phx
        lda     f:cb_startline_props1 + 0,x     ; desc_id (baked for Stage 0 Scene 0!)
        sta     z:cb_proj_desc_id
        lda     f:cb_startline_props1 + 2,x     ; signed xw
        sta     z:cb_proj_xw
        lda     f:cb_startline_props1 + 4,x     ; lo=yw_px, hi=z_half
        pha
        and     #$00FF
        sta     z:cb_proj_yw
        pla
        xba
        and     #$00FF
        sta     z:cb_proj_z_half
        lda     f:cb_startline_props1 + 6,x     ; lo=flags, hi=draw_props
        pha
        and     #$00FF
        sta     z:cb_proj_flags
        pla
        xba
        and     #$000F
        sta     z:cb_proj_dprops
        jsr     _cb_obj_alloc_and_spawn
        plx
        ply
        txa
        clc
        adc     #8
        tax
        iny
        bra     @props1_loop

@seed_non_start_stage:
        ; Stages 1..14: activate Stage s's first SPRITE_MASTER_TABLE event and
        ; pre-seed 12 authentic stage-baked sprites along z_half = 28..160!
        lda     a:cb_obj_ev_count
        beq     @load_done
        jsr     _cb_obj_activate_event
        lda     a:cb_obj_pat_cnt
        beq     @load_done
        lda     #12
        sta     a:cb_obj_seed_cnt
        lda     #28
        sta     a:cb_obj_seed_z
@seed_loop:
        lda     a:cb_obj_seed_z
        jsr     _cb_obj_spawn_pat_entry
        lda     a:cb_obj_seed_z
        clc
        adc     #12
        sta     a:cb_obj_seed_z
        dec     a:cb_obj_seed_cnt
        bne     @seed_loop

@load_done:
        rts

; Reset libSFX static width tracker after internal a16i16 helpers above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_olevelobjs_init
; Initializes Stage 0 Start Line (68 authentic PROPS1 entries) and Stage 0's
; SPRITE_MASTER_TABLE scenery streamer.
; ------------------------------------------------------------------------------
cb_olevelobjs_init:
        RW_push set:a8i16
        RW a16
        jsr     _cb_olevelobjs_load_stage_stream
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_olevelobjs_reset_lap
; Called by cb_stage_load on stage checkpoint transition (or Stage 0 loop):
; clears all old-stage sprites and binds the new stage's SPRITE_MASTER_TABLE!
; ------------------------------------------------------------------------------
cb_olevelobjs_reset_lap:
        RW_push set:a8i16
        RW a16
        jsr     _cb_olevelobjs_load_stage_stream
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_olevelobjs_tick
; Streams active stage's SPRITE_MASTER_TABLE clusters via frequency bitmask
; rotation, switches Stage 0 BG1 scene accents past seg > 80, advances all 80
; active scenery slots along Z, checks collisions, and emits CbSpriteCmds.
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_olevelobjs_tick:
        RW_push set:a8i16

        ; 0) Stage 0 BG1 scene-accent switch: Start Plaza (Scene 0) -> Beachfront (Scene 1)
        ;    once past seg > 240 on authentic 1948-seg course (and no crossfade active)
        lda     a:cb_eng_stage
        bne     @no_scene_sw
        lda     a:cb_obj_cur_scene
        bne     @no_scene_sw
        lda     z:cb_pal_fade_active
        bne     @no_scene_sw
        RW a16
        lda     a:cb_eng_road_seg
        cmp     #240
        bcc     @no_scene_sw_a16
        lda     #$0001
        sta     a:cb_obj_cur_scene
        RW a8
        lda     #$00                            ; Stage 0
        ldx     #$0001                          ; Scene 1 (Beachfront accents)
        jsl     cb_pal_set_bg1_scene
@no_scene_sw:
        RW_assume a8
        RW a16
@no_scene_sw_a16:

        ; 1) Use authentic stage road_seg (0..1948) directly for SPRITE_MASTER_TABLE!
        ;    During road split (rd_split_state != 0), skip stage scenery events so
        ;    split road_seg reset (0..384) never re-triggers early stage events.
        lda     a:cb_rd_split_state
        beq     @track_pos_ok
        brl     @stream_done
@track_pos_ok:
        lda     a:cb_eng_road_seg
        sta     a:cb_obj_track_pos

        ; 2) Activate any newly reached SPRITE_MASTER_TABLE events for active stage
@ev_loop:
        lda     a:cb_obj_ev_idx
        cmp     a:cb_obj_ev_count
        bcs     @ev_done
        asl     a
        asl     a
        clc
        adc     a:cb_obj_ev_ptr_lo
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_obj_ev_bank
        sta     z:ZPAD+2
        RW a16
        ldy     #$0000
        lda     [ZPAD],y                        ; event.pos
        cmp     a:cb_obj_track_pos
        beq     @ev_take
        bcs     @ev_done
@ev_take:
        jsr     _cb_obj_activate_event
        bra     @ev_loop

@ev_done:
        ; 3) Authentic OSprites::sprite_control frequency-bitmask cluster spawning
        ;    (up to 2 segment ticks/frame -> lush multi-sprite clusters at 60 fps!)
        lda     #2
        sta     a:cb_obj_step_cap
@seg_spawn_loop:
        lda     a:cb_obj_seg_rem
        beq     @stream_done
        lda     a:cb_obj_seg_pos
        cmp     a:cb_obj_track_pos
        beq     @do_seg_tick
        bcs     @stream_done
@do_seg_tick:
        ; Sprite 1: rotate 16-bit seg_freq left (MSB -> Carry -> LSB)
        lda     a:cb_obj_seg_freq
        asl     a
        bcc     @no_sp1
        ora     #$0001
        sta     a:cb_obj_seg_freq
        dec     a:cb_obj_seg_rem
        lda     #16                             ; Spawn Sprite 1 at z_half = 16
        jsr     _cb_obj_spawn_pat_entry
        bra     @chk_sp2
@no_sp1:
        sta     a:cb_obj_seg_freq

@chk_sp2:
        lda     a:cb_obj_seg_rem
        beq     @adv_seg_pos
        ; Sprite 2 (slightly further back at z_half = 14)
        lda     a:cb_obj_seg_freq
        asl     a
        bcc     @no_sp2
        ora     #$0001
        sta     a:cb_obj_seg_freq
        dec     a:cb_obj_seg_rem
        lda     #14                             ; Spawn Sprite 2 at z_half = 14
        jsr     _cb_obj_spawn_pat_entry
        bra     @adv_seg_pos
@no_sp2:
        sta     a:cb_obj_seg_freq

@adv_seg_pos:
        lda     a:cb_obj_seg_pos
        clc
        adc     #2
        sta     a:cb_obj_seg_pos
        dec     a:cb_obj_step_cap
        bne     @seg_spawn_loop

@stream_done:
        ; 4) O(1) collision check using FX3-collected candidate list at $70:B280!
        ;    FX3 _cb_proj_advance_z already scanned all active slots at 85.9 MHz and
        ;    recorded the 0..4 near collidable slot offsets (222 <= z_half < 248).
        ;    99% of frames have coll_cnt == 0 -> ZERO 80-slot scan on 65816!
        lda     a:cb_obj_hi_cnt
        sta     z:cb_eng_raw_scen_cnt
        lda     f:CB_COLL_LIST_LONG + 0
        bne     @do_coll_list
        brl     @tick_done

@do_coll_list:
        cmp     #5
        bcc     @cl_cnt_ok
        lda     #4
@cl_cnt_ok:
        asl     a                               ; coll_cnt * 2 byte limit
        sta     z:cb_proj_tmp
        lda     a:cb_eng_road_width
        asl     a                               ; road_width << 1 (exact olevelobjs.cpp:631!)
        sta     z:cb_proj_xw_abs                ; ZP cached (road_width << 1)
        lda     a:cb_car_x
        clc
        adc     a:cb_eng_road_width             ; player X relative to Road 0 center!
        sta     z:cb_proj_z_x

        ldy     #$0000
@coll_list_loop:
        tyx
        lda     f:CB_COLL_LIST_LONG + 2,x       ; slot byte offset in $70:B400
        tax
        lda     f:CB_RAW_SCENERY_LONG + CbWorldSprite::bumped,x
        bne     @coll_list_next
        lda     f:CB_RAW_SCENERY_LONG + CbWorldSprite::flags,x
        sta     z:cb_obj_flags_cur
        lda     f:CB_RAW_SCENERY_LONG + CbWorldSprite::xw,x
        sta     z:cb_proj_xw
        lda     z:cb_obj_flags_cur
        bit     #CB_SPR_FLAG_NO_WIDE
        bne     @cl_xw_ok
        lda     z:cb_proj_xw_abs
        beq     @cl_xw_ok
        lda     z:cb_proj_xw
        bmi     @cl_xw_ok                       ; xw < 0 untouched (olevelobjs.cpp:629!)
        clc
        adc     z:cb_proj_xw_abs
        sta     z:cb_proj_xw
@cl_xw_ok:
        lda     z:cb_proj_xw
        sec
        sbc     z:cb_proj_z_x                   ; |xw_adj - (cb_car_x + road_width)|
        bpl     @cl_abs
        eor     #$FFFF
        inc     a
@cl_abs:
        cmp     #56
        bcs     @coll_list_next

        lda     #$0001
        sta     f:CB_RAW_SCENERY_LONG + CbWorldSprite::bumped,x
        phy
        lda     f:CB_RAW_SCENERY_LONG + CbWorldSprite::xw,x
        bpl     @cl_push_left
        lda     #$0001
        bra     @cl_do_bump
@cl_push_left:
        lda     #$FFFF
@cl_do_bump:
        jsl     cb_oferrari_bump
        ply

@coll_list_next:
        iny
        iny
        cpy     z:cb_proj_tmp
        bcc     @coll_list_loop

@tick_done:
        RW_pull
        rtl
