; ==============================================================================
; cb_olevelobjs.s — Stage 1 Roadside Scenery Streamer & Shared Perspective Projector
;
; Provides:
;   - cb_eng_project_and_emit (A16/I16 fast path): Shared OSprites perspective
;     projector & Bank $70 CbSpriteCmd ($70:A200) emitter used by BOTH
;     cb_otraffic.s and cb_olevelobjs.s. Uses ZEROPAGE + ZPAD leaf scratch,
;     pipelined zero-NOP hardware multiplies, 256-byte z_x_scale LUT, and
;     DB=$70 direct SRAM stores while matching osprites_vectors.json equations
;     and Bank $6F cb_sprite_desc_table 24-bit reads!
;   - cb_olevelobjs_init / cb_olevelobjs_reset_lap / cb_olevelobjs_tick:
;     Streams Stage 1 Start Arch, palms, billboards, pillars, rocks, bushes,
;     villas, and Checkpoint Arch using Q8.8 z_half fixed-point Z-advance.
; ==============================================================================

.include "cb_engine_defs.i"

; Active scenery slot layout (16 bytes per slot, CB_MAX_SCENERY = 24 -> 384 B)
; CB_OBJ_ZVAL is Q8.8 fixed point of z_half (high byte = z_half = 0..255).
CB_OBJ_ACTIVE           = 0             ; word: 0=free, 1=active
CB_OBJ_ZVAL             = 2             ; word: Q8.8 z_half ($0000..$FFFF, hi=0..255)
CB_OBJ_XW               = 4             ; signed word: base world X offset
CB_OBJ_DESC_ID          = 6             ; word: index into Bank $6F cb_sprite_desc_table
CB_OBJ_YW               = 8             ; word: upward elevation in source pixels
CB_OBJ_FLAGS            = 10            ; word: CB_SCEN_FL_*
CB_OBJ_BUMPED           = 12            ; word: 1 if already bumped player on this pass
CB_OBJ_RESERVED         = 14            ; word
CB_OBJ_STRIDE           = 16

; ==============================================================================
; ZEROPAGE Projector Inputs & Hot Descriptor Cache (24 bytes)
; ==============================================================================
.segment "ZEROPAGE": zeropage

; Shared projection inputs (populated in A16 before jsl cb_eng_project_and_emit)
cb_proj_desc_id:        .res 2          ; Descriptor index (0..CB_SPRITE_DESC_COUNT-1)
cb_proj_xw:             .res 2          ; Signed world X offset from Road 0 center
cb_proj_yw:             .res 2          ; Unsigned upward elevation in source pixels
cb_proj_z_half:         .res 2          ; Perspective z_half = z_hi >> 1 (12..255)
cb_proj_flags:          .res 2          ; Extra CB_SPR_FLAG_* bits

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
cb_proj_ground_y        = ZPAD + 2      ; Road ground scanline (0..191)
cb_proj_clip_bot        = ZPAD + 4      ; Hill crest clip_bottom (crest_top or 192)
cb_proj_screen_x        = ZPAD + 6      ; Signed logical left X
cb_proj_screen_y        = ZPAD + 8      ; Signed screen top Y (holds temp elev in Phase B)
cb_proj_xw_abs          = ZPAD + 10     ; |xw| clamped to 0..1023
cb_proj_tmp             = ZPAD + 12     ; dx_snes accumulator
cb_proj_z_x             = ZPAD + 14     ; round(z_half * 205 / 256) (0..204, word)

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_obj_slots:           .res (CB_MAX_SCENERY * CB_OBJ_STRIDE)
cb_obj_script_idx:      .res 2          ; Next script index in cb_stage1_scenery_script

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
; Projects a single world sprite into SNES 2x1 mosaic logical coordinates and
; appends a 32-byte CbSpriteCmd into cb_render_queue ($70:A200).
;
; Inputs (ZEROPAGE):
;   z:cb_proj_desc_id, z:cb_proj_xw, z:cb_proj_yw, z:cb_proj_z_half, z:cb_proj_flags
; Preconditions: A16, I16, GSU_SCMR = $00, DB = $80.
; Postconditions: Returns in A16, I16, DB = $80; Carry = 0 iff horizontally culled
;                 off the left/right screen edge (used by cb_olevelobjs_tick for
;                 early close-range off-screen despawn!), Carry = 1 otherwise.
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
        ; Read width & height from Bank $6F (defer rom_bank/rom_addr until @emit_cmd!)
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

        ; Compute |xw| clamped to [0..1023]
        lda     z:cb_proj_xw
        bpl     @xw_pos
        eor     #$FFFF
        inc     a
@xw_pos:
        cmp     #1024
        bcc     @xw_clamped
        lda     #1023
@xw_clamped:
        sta     z:cb_proj_xw_abs                ; lo = xw_lo (0..255), hi = xw_hi (0..3)
        bra     @phase_b

@proj_skip_top:
        sec
        rtl

        ; --- Phase B (A8): 4 Pipelined Hardware Multiplies (ZERO dead NOPs!) ---
@phase_b:
        RW a8

        ; Mul #1: dst_h = (src_h * z_half) >> 8 (overlap z_bucket = 255 - z_half)
        lda     z:cb_proj_src_h
        sta     WRMPYA
        lda     z:cb_proj_z_half
        sta     WRMPYB                          ; [0] 8 cycles
        lda     #255                            ; 2 cyc
        sec                                     ; 2 cyc
        sbc     z:cb_proj_z_half                ; 3 cyc
        sta     z:cb_proj_z_bucket              ; 3 cyc -> 10 cycles! RDMPYH ready
        lda     RDMPYH
        cmp     #3                              ; Cull tiny <3px horizon speckle
        bcc     @proj_skip_a8
        cmp     #193
        bcc     @dh_ok
        lda     #192
@dh_ok:
        sta     z:cb_proj_dst_h

        ; Mul #2: dst_w = ((src_w * z_half) >> 8) >> 1 (overlap z_x LUT & zero high bytes)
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
        cmp     #2                              ; Cull tiny <2 logical px speckle
        bcc     @proj_skip_a8
        cmp     #129
        bcc     @dw_ok
        lda     #128
@dw_ok:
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
        cmp     #192
        bcc     @gy_ok
        lda     #191
@gy_ok:
        sta     z:cb_proj_ground_y

        ; Mul #4: dx_lo = (xw_abs_lo * z_x) >> 8 (overlap zeroing ground_y+1 & default elev)
        lda     z:cb_proj_xw_abs
        sta     WRMPYA
        lda     z:cb_proj_z_x
        sta     WRMPYB                          ; [0] 8 cycles
        stz     z:cb_proj_ground_y+1            ; 3 cyc
        stz     z:cb_proj_screen_y              ; 3 cyc (temp elev = 0)
        stz     z:cb_proj_screen_y+1            ; 3 cyc -> 9 cycles! RDMPYH ready
        lda     RDMPYH
        sta     z:cb_proj_tmp                   ; dx_lo (hi byte = 0)

        ; Optional Mul #5: upward elevation (overhead arches only; skipped for 95% of sprites)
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
        sta     z:cb_proj_screen_y              ; Temporary elev (0..255)
        bra     @phase_c

@proj_skip_a8:
        RW_assume a8
        RW a16
@proj_skip_fast:
        RW_assume a16
        sec
        rtl

        ; --- Phase C (A16): Hill-Crest Occlusion, Vertical Cull, Road CX & Horizontal Cull ---
@phase_c:
        RW_assume a8
        RW a16

        lda     #192
        sta     z:cb_proj_clip_bot

        ; Check if sprite sits behind an active hill crest (crest_scan_row >= 5 && > z_half)
        lda     z:cb_eng_crest_scan_row
        cmp     #5
        bcc     @calc_y
        cmp     z:cb_proj_z_half
        bcc     @calc_y
        beq     @calc_y
        ; Sink ground_y smoothly behind crest_top and set clip_bottom = crest_top
        sec
        sbc     z:cb_proj_z_half                ; behind = crest_row - z_half
        lsr     a                               ; behind >> 1
        clc
        adc     z:cb_eng_crest_top
        cmp     #192
        bcc     @crest_gy_ok
        lda     #191
@crest_gy_ok:
        sta     z:cb_proj_ground_y
        lda     z:cb_eng_crest_top
        sta     z:cb_proj_clip_bot

@calc_y:
        ; y_bot = ground_y - elev (temp elev in z:cb_proj_screen_y)
        lda     z:cb_proj_ground_y
        sec
        sbc     z:cb_proj_screen_y
        cmp     #25                             ; Completely above top HUD band?
        bmi     @proj_skip_fast

        ; screen_y = y_bot - dst_h (signed top scanline)
        sec
        sbc     z:cb_proj_dst_h
        sta     z:cb_proj_screen_y
        ; If screen_y >= clip_bot (signed), completely occluded behind hill crest!
        sec
        sbc     z:cb_proj_clip_bot
        bpl     @proj_skip_fast

        ; Complete dx_snes = dx_lo + xw_hi * z_x (fast path for common xw_hi == 0 or 1!)
        lda     z:cb_proj_xw_abs
        xba
        and     #$00FF
        beq     @get_road_cx
        dec     a
        beq     @add_zx_once
        tay                                     ; Y = 1..2 extra adds (total 2..3)
        lda     z:cb_proj_tmp
@add_hi_zx:
        clc
        adc     z:cb_proj_z_x
        dey
        bne     @add_hi_zx
        bra     @add_zx_last
@add_zx_once:
        lda     z:cb_proj_tmp
@add_zx_last:
        clc
        adc     z:cb_proj_z_x
        sta     z:cb_proj_tmp

@get_road_cx:
        ; Curve-hugging Road 0 center X from @gsu-road cb_road_screen_cx[ground_y]
        lda     z:cb_eng_road_fb_valid
        beq     @cx_fallback
        lda     z:cb_proj_ground_y
        asl     a
        tax
        lda     f:CB_ROAD_SCREEN_CX_LONG,x
        ; Defensive range check [-128..384]
        clc
        adc     #128
        cmp     #513
        bcs     @cx_fallback
        sec
        sbc     #128
        bra     @apply_dx_sign

@cx_fallback:
        ; Precomputed once/frame fallback: 128 - (car_x >> 2)
        lda     z:cb_eng_cx_fallback

@apply_dx_sign:
        ; A = road_cx; apply sign of cb_proj_xw using BIT (preserves A!)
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
        ; screen_x = logical_x - (dst_w >> 1) (signed logical left edge)
        sta     z:cb_proj_screen_x
        lda     z:cb_proj_dst_w
        lsr     a
        eor     #$FFFF
        sec
        adc     z:cb_proj_screen_x              ; screen_x = logical_x - (dst_w >> 1)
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
        ; Start WRDIV #1: u_step = (src_w << 8) / dst_w (DB is still $80!)
        lda     z:cb_proj_src_w
        xba                                     ; lo = 0, hi = src_w
        sta     WRDIVL
        RW a8
        lda     z:cb_proj_dst_w
        sta     WRDIVB                          ; [0] 16-cycle divide running!
        pea     $8070
        plb                                     ; DB = $70 (FX3 SRAM), $80 saved on stack!
        RW a16

        ; Fetch deferred Bank $6F rom_bank & rom_addr (overlaps WRDIV #1 cleanly!)
        ldx     z:cb_proj_desc_off
        lda     f:cb_sprite_desc_table + CbSpriteDesc::rom_bank,x
        pha
        lda     f:cb_sprite_desc_table + CbSpriteDesc::rom_addr,x
        tay                                     ; Y = src_addr

        ldx     z:cb_eng_queue_off              ; Running byte offset (spr_count * 32)
        stz     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::next_ptr,x
        lda     z:cb_proj_z_bucket
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::z_bucket,x
        lda     z:cb_proj_screen_x
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::screen_x,x
        lda     z:cb_proj_screen_y
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::screen_y,x

        ; Divide #1 complete (>35 cycles elapsed)! Read Q8.8 u_step via Bank $00 f:
        lda     f:RDDIVL
        bne     @ustep_nz
        lda     #$0001
@ustep_nz:
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::u_step,x

        ; Start WRDIV #2: v_step = (src_h << 8) / dst_h (Bank $00 f: since DB = $70!)
        lda     z:cb_proj_src_h
        xba                                     ; lo = 0, hi = src_h
        sta     f:WRDIVL
        RW a8
        lda     z:cb_proj_dst_h
        sta     f:WRDIVB                        ; [0] 16-cycle divide running!
        RW a16

        lda     z:cb_proj_dst_w
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::dst_w,x
        lda     z:cb_proj_dst_h
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::dst_h,x
        pla                                     ; src_bank (pushed before ldx queue_off)
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_bank,x
        tya                                     ; src_addr
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_addr,x
        lda     z:cb_proj_src_w
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_w,x
        lda     z:cb_proj_src_h
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::src_h,x

        ; Divide #2 complete (>45 cycles elapsed)! Read Q8.8 v_step via Bank $00 f:
        lda     f:RDDIVL
        bne     @vstep_nz
        lda     #$0001
@vstep_nz:
        sta     a:CB_SRAM_QUEUE_OFF + CbSpriteCmd::v_step,x

        lda     z:cb_proj_flags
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
        sec                                     ; C = 1: emitted cleanly
        rtl

; ------------------------------------------------------------------------------
; _cb_obj_alloc_and_spawn (internal, ROM2 — A16, I16, DB=$80)
; Allocates first free slot in cb_obj_slots and fills it from ZP cb_proj_* inputs:
;   In: z:cb_proj_z_half (12..255), z:cb_proj_xw, z:cb_proj_desc_id,
;       z:cb_proj_yw, z:cb_proj_flags
; ------------------------------------------------------------------------------
_cb_obj_alloc_and_spawn:
        RW_assume a16i16
        ldx     #$0000
@find_free:
        lda     a:cb_obj_slots + CB_OBJ_ACTIVE,x
        beq     @found_slot
        txa
        clc
        adc     #CB_OBJ_STRIDE
        tax
        cpx     #(CB_MAX_SCENERY * CB_OBJ_STRIDE)
        bcc     @find_free
        rts                                     ; Pool full: drop gracefully

@found_slot:
        lda     #$0001
        sta     a:cb_obj_slots + CB_OBJ_ACTIVE,x
        lda     z:cb_proj_z_half
        xba                                     ; Q8.8 z_half: z_half << 8
        and     #$FF00
        sta     a:cb_obj_slots + CB_OBJ_ZVAL,x
        lda     z:cb_proj_xw
        sta     a:cb_obj_slots + CB_OBJ_XW,x
        lda     z:cb_proj_desc_id
        sta     a:cb_obj_slots + CB_OBJ_DESC_ID,x
        lda     z:cb_proj_yw
        sta     a:cb_obj_slots + CB_OBJ_YW,x
        lda     z:cb_proj_flags
        sta     a:cb_obj_slots + CB_OBJ_FLAGS,x
        stz     a:cb_obj_slots + CB_OBJ_BUMPED,x
        rts

; Reset libSFX static width tracker after internal a16i16 helpers above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_olevelobjs_init
; Clears scenery pool and pre-populates the iconic Stage 1 Coconut Beach start
; line (Start Arch approaching at z_half=88 so it passes OVER Ferrari at
; z_bucket <= 64 within ~1 second, plus flanking palms & OutRun billboards!).
; ------------------------------------------------------------------------------
cb_olevelobjs_init:
        RW_push set:a8i16
        RW a16
        ldx     #$0000
@clr_pool:
        stz     a:cb_obj_slots + CB_OBJ_ACTIVE,x
        txa
        clc
        adc     #CB_OBJ_STRIDE
        tax
        cpx     #(CB_MAX_SCENERY * CB_OBJ_STRIDE)
        bcc     @clr_pool

        ; Skip script seg 4 Start Arch on Lap 1 (already pre-placed directly ahead!)
        ldx     #$0000
        ldy     #$0000
@find_lap1_cursor:
        tya
        cmp     f:cb_stage1_scenery_count
        bcs     @set_cursor
        lda     f:cb_stage1_scenery_script,x
        cmp     #12
        bcs     @set_cursor
        txa
        clc
        adc     #8
        tax
        iny
        bra     @find_lap1_cursor
@set_cursor:
        sty     a:cb_obj_script_idx

        ; --- Pre-place Iconic Start Arch at z_half = 88 (sweeps OVER Ferrari ~f=40..56!) ---
        lda     #88
        sta     z:cb_proj_z_half
        lda     #.loword(-300)
        sta     z:cb_proj_xw
        lda     #CB_SPR_PILLAR_L
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #CB_SCEN_FL_COLLIDABLE
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        lda     #88
        sta     z:cb_proj_z_half
        lda     #300
        sta     z:cb_proj_xw
        lda     #CB_SPR_PILLAR_R
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #CB_SCEN_FL_COLLIDABLE
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

.if CB_SPR_SINGLE_ARCH
        lda     #88
        sta     z:cb_proj_z_half
        stz     z:cb_proj_xw
        lda     #CB_SPR_ARCH_L
        sta     z:cb_proj_desc_id
        lda     #CB_SPR_ARCH_YW
        sta     z:cb_proj_yw
        lda     #CB_SCEN_FL_NO_WIDE_ADD
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn
.else
        lda     #88
        sta     z:cb_proj_z_half
        lda     #.loword(-128)
        sta     z:cb_proj_xw
        lda     #CB_SPR_ARCH_L
        sta     z:cb_proj_desc_id
        lda     #CB_SPR_ARCH_YW
        sta     z:cb_proj_yw
        lda     #CB_SCEN_FL_NO_WIDE_ADD
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        lda     #88
        sta     z:cb_proj_z_half
        lda     #128
        sta     z:cb_proj_xw
        lda     #CB_SPR_ARCH_R
        sta     z:cb_proj_desc_id
        lda     #CB_SPR_ARCH_YW
        sta     z:cb_proj_yw
        lda     #CB_SCEN_FL_NO_WIDE_ADD
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn
.endif

        ; --- Pre-place Flanking Coconut Beach Palms & Billboards along start ---
        ; Pair 1: far palms (z_half = 36, 44)
        lda     #36
        sta     z:cb_proj_z_half
        lda     #.loword(-340)
        sta     z:cb_proj_xw
        lda     #CB_SPR_PALM_L
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #CB_SCEN_FL_COLLIDABLE
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        lda     #44
        sta     z:cb_proj_z_half
        lda     #340
        sta     z:cb_proj_xw
        lda     #CB_SPR_PALM_R
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #(CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE)
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        ; Pair 2: mid palms + right OutRun billboard (z_half = 70, 82)
        lda     #70
        sta     z:cb_proj_z_half
        lda     #.loword(-340)
        sta     z:cb_proj_xw
        lda     #CB_SPR_PALM_L
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #CB_SCEN_FL_COLLIDABLE
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        lda     #82
        sta     z:cb_proj_z_half
        lda     #380
        sta     z:cb_proj_xw
        lda     #CB_SPR_BILLBOARD_1
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        stz     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        ; Pair 3: near-mid palms (z_half = 155, 170)
        lda     #155
        sta     z:cb_proj_z_half
        lda     #.loword(-340)
        sta     z:cb_proj_xw
        lda     #CB_SPR_PALM_L
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #CB_SCEN_FL_COLLIDABLE
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        lda     #170
        sta     z:cb_proj_z_half
        lda     #340
        sta     z:cb_proj_xw
        lda     #CB_SPR_PALM_R
        sta     z:cb_proj_desc_id
        stz     z:cb_proj_yw
        lda     #(CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE)
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_olevelobjs_reset_lap
; Rewinds the scenery script cursor cleanly to index 0 on Stage 1 lap wrap.
; ------------------------------------------------------------------------------
cb_olevelobjs_reset_lap:
        php
        RW_forced a16i16
        stz     a:cb_obj_script_idx
        plp
        RW_assume a8i16
        rtl

; ------------------------------------------------------------------------------
; cb_olevelobjs_tick
; Spawns newly reached Stage 1 scenery entries, advances active scenery along Z
; using Q8.8 z_half fixed-point math, checks roadside collisions, and emits
; visible CbSpriteCmds into cb_render_queue ($70:A200).
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_olevelobjs_tick:
        RW_push set:a8i16
        RW a16

        ; 1) Stream new scenery objects from cb_stage1_scenery_script (ROM5)
@stream_loop:
        lda     a:cb_obj_script_idx
        cmp     f:cb_stage1_scenery_count
        bcs     @stream_done
        asl     a
        asl     a
        asl     a                               ; idx * 8
        tax
        lda     f:cb_stage1_scenery_script + 0,x ; seg_pos
        cmp     a:cb_eng_road_seg
        beq     @do_spawn
        bcs     @stream_done
@do_spawn:
        lda     #14                             ; Spawn at horizon (z_half = 14 -> z_hi = 28)
        sta     z:cb_proj_z_half
        lda     f:cb_stage1_scenery_script + 2,x ; xw
        sta     z:cb_proj_xw
        lda     f:cb_stage1_scenery_script + 4,x ; lo=desc_id, hi=yw
        and     #$00FF
        sta     z:cb_proj_desc_id
        lda     f:cb_stage1_scenery_script + 5,x ; lo=yw, hi=flags
        and     #$00FF
        sta     z:cb_proj_yw
        lda     f:cb_stage1_scenery_script + 6,x ; lo=flags
        and     #$00FF
        sta     z:cb_proj_flags
        jsr     _cb_obj_alloc_and_spawn

        inc     a:cb_obj_script_idx
        bra     @stream_loop

@stream_done:
        ; 2) Advance all active scenery slots & emit into cb_render_queue
        ldx     #$0000
@slot_check:
        lda     a:cb_obj_slots + CB_OBJ_ACTIVE,x
        bne     @slot_active
@slot_next_fast:
        txa
        clc
        adc     #CB_OBJ_STRIDE
        tax
        cpx     #(CB_MAX_SCENERY * CB_OBJ_STRIDE)
        bcc     @slot_check
        brl     @tick_done

@slot_active:
        ; Exponential Q8.8 z_half advance: dz = (half_speed * max(10, z_half)) >> 4
        ; (~2.0s horizon->camera travel at 205 km/h; overlaps WRMPY with desc/yw preload!)
        lda     z:cb_eng_half_speed
        beq     @z_unchanged
        RW a8
        sta     WRMPYA
        lda     a:cb_obj_slots + CB_OBJ_ZVAL + 1,x ; High byte = z_half directly!
        cmp     #10
        bcs     @zh_mul_ok
        lda     #10
@zh_mul_ok:
        sta     WRMPYB                          ; [0] 8 cycles
        RW a16                                  ; 3 cyc
        lda     a:cb_obj_slots + CB_OBJ_DESC_ID,x ; 5 cyc -> 8 cycles! RDMPYL ready
        sta     z:cb_proj_desc_id               ; 4 cyc -> 12 cycles!
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a                               ; >> 4 (Q8.8 scale = 4x old Q5 scale!)
        bne     @dz_nz
        lda     #$0004
@dz_nz:
        clc
        adc     a:cb_obj_slots + CB_OBJ_ZVAL,x
        bcs     @despawn_obj                    ; Overflow >= $10000 (z_half >= 256) -> despawn!
        cmp     #$FF00                          ; z_half >= 255 -> passed behind camera
        bcc     @z_still_vis
@despawn_obj:
        stz     a:cb_obj_slots + CB_OBJ_ACTIVE,x
        bra     @slot_next_fast

@z_still_vis:
        sta     a:cb_obj_slots + CB_OBJ_ZVAL,x
        xba
        and     #$00FF
        sta     z:cb_proj_z_half
        bra     @calc_eff_xw

@z_unchanged:
        lda     a:cb_obj_slots + CB_OBJ_DESC_ID,x
        sta     z:cb_proj_desc_id
        lda     a:cb_obj_slots + CB_OBJ_ZVAL,x
        xba
        and     #$00FF
        sta     z:cb_proj_z_half

@calc_eff_xw:
        ; Cache CB_OBJ_FLAGS once & compute effective world X (+road_width on wide right side)
        lda     a:cb_obj_slots + CB_OBJ_FLAGS,x
        sta     z:cb_obj_flags_cur
        lda     a:cb_obj_slots + CB_OBJ_XW,x
        bmi     @store_xw                       ; Left-side (xw < 0) keeps Road 0 left edge
        tay
        lda     z:cb_obj_flags_cur
        bit     #CB_SCEN_FL_NO_WIDE_ADD
        bne     @xw_from_y
        tya
        clc
        adc     a:cb_eng_road_width
        bra     @store_xw
@xw_from_y:
        tya
@store_xw:
        sta     z:cb_proj_xw

        ; Fast-path collision bypass (95% of objects have z_half < 222!)
        lda     z:cb_proj_z_half
        cmp     #222
        bcc     @emit_obj
        cmp     #248
        bcs     @emit_obj
        lda     z:cb_obj_flags_cur
        bit     #CB_SCEN_FL_COLLIDABLE
        beq     @emit_obj
        lda     a:cb_obj_slots + CB_OBJ_BUMPED,x
        bne     @emit_obj
        ; Check horizontal overlap: |eff_xw + car_x| < 56
        lda     z:cb_proj_xw
        clc
        adc     a:cb_car_x
        bpl     @col_abs
        eor     #$FFFF
        inc     a
@col_abs:
        cmp     #56
        bcs     @emit_obj
        lda     #$0001
        sta     a:cb_obj_slots + CB_OBJ_BUMPED,x
        stx     z:cb_obj_cur_off
        lda     a:cb_obj_slots + CB_OBJ_XW,x
        bpl     @push_left
        lda     #$0001
        bra     @do_bump
@push_left:
        lda     #$FFFF
@do_bump:
        jsl     cb_oferrari_bump
        ldx     z:cb_obj_cur_off

@emit_obj:
        lda     a:cb_obj_slots + CB_OBJ_YW,x
        sta     z:cb_proj_yw
        lda     z:cb_obj_flags_cur
        and     #CB_SCEN_FL_HFLIP               ; Bit 0 maps directly to CB_SPR_FLAG_HFLIP!
        ora     #CB_SPR_FLAG_CLIP_HILL          ; Clip cleanly behind hill crests!
        sta     z:cb_proj_flags

        stx     z:cb_obj_cur_off
        jsl     cb_eng_project_and_emit         ; Direct A16/I16 fast call (C=0 if horiz culled!)
        ldx     z:cb_obj_cur_off
        bcs     @obj_keep
        ; Horizontally off-screen at close range (z_half >= 150): despawn immediately!
        lda     z:cb_proj_z_half
        cmp     #150
        bcc     @obj_keep
        stz     a:cb_obj_slots + CB_OBJ_ACTIVE,x
@obj_keep:
        brl     @slot_next_fast

@tick_done:
        RW_pull
        rtl
