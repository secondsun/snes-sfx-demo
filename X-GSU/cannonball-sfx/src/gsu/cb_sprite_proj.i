; ==============================================================================
; cb_sprite_proj.i — 4-Pass 100%-512B-Cached FX3 World-Space Scenery Projector
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with RAMBR = $70 (0 spills under --Werror).
;
; Architecture (EVERY loop strictly <= 460 bytes -> 100% FX3 512B cache hit!):
;   Pass 1 (_cb_proj_advance_z, ~220 B cached):
;     - Advances Q8.8 z_val in-place when scenery_z_speed > 0, despawns >= $FF00.
;     - Collects up to 4 near collidable slot offsets (222 <= z_half < 248) into
;       CB_SRAM_COLL_LIST_OFF ($70:B280) so 65816 never scans all 80 slots!
;   Pass 2a (_cb_proj_loop_y, <= 460 B cached, ROMBR = $6F set ONCE!):
;     - Fetches CbSpriteDesc from Bank $6F, scales dst_h/dst_w (with ZOOM2),
;       applies hill-crest & live clip_y[foot_y] occlusion, culls vertically,
;       and writes vertically-visible candidates to $70:A200 (stashing z_half,
;       ground_y, xw, draw_props in +14/+16/+1C/+1E for Pass 2b).
;   Pass 2b (_cb_proj_loop_x, <= 390 B cached):
;     - Computes z_x, wide-road xw, signed dx_snes, same-frame road_cx[ground_y],
;       and 9-mode X anchor; culls horizontally & compacts surviving CbSpriteCmds!
;   Pass 3 (_cb_proj_loop_uv, <= 185 B cached, ROMBR = $03 set ONCE!):
;     - Computes Q8.8 u_step & v_step via reciprocal_table + cb_lmult ONLY for
;       surviving on-screen CbSpriteCmds.
; ==============================================================================

.ifndef ::__CB_SPRITE_PROJ_I__
::__CB_SPRITE_PROJ_I__ = 1

.include "../../include/cb_abi.i"
.ifndef ::__GSU_RECIP_DEFINED__
.include "../gsu_maths/gsu_recip.i"
.endif

.import cb_sprite_desc_table

; Road feedback tables populated in Bank $70 by cb_road_render_frame
.ifndef CB_ROAD_SCREEN_CX_OFF
CB_ROAD_SCREEN_CX_OFF   = $C000         ; 176 signed words: Road centerline X
.endif
.ifndef CB_ROAD_SCAN_ROWS_OFF
CB_ROAD_SCAN_ROWS_OFF   = $C180         ; 176 bytes: road_row (0..255) or $FF sky
.endif
.ifndef CB_SCR_Y_CACHE_MAGIC
CB_SCR_Y_CACHE_MAGIC    = $C552         ; $CB77 when CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y valid
.endif
.ifndef CB_SCR_CACHE_MAGIC_VAL
CB_SCR_CACHE_MAGIC_VAL  = $CB77
.endif
.ifndef CB_ROAD_Z_CLIP_Y
CB_ROAD_Z_CLIP_Y        = $C600         ; 256 bytes: per-z_half hill-crest clip ceiling (0..176)
.endif
.ifndef CB_SCR_ROAD0_H
CB_SCR_ROAD0_H          = $CC00         ; 512 signed words: Road 0 horizontal offsets (1:1 SNES px)
.endif
.ifndef CB_SCR_ROAD1_H
CB_SCR_ROAD1_H          = $D000         ; 512 signed words: Road 1 horizontal offsets (1:1 SNES px)
.endif
.ifndef CB_SCR_ROAD_Y
CB_SCR_ROAD_Y           = $D400         ; 512 signed words: Road elevation Y (Q12.4)
.endif

; Temporary field aliases inside CbSpriteCmd during Pass 2a -> Pass 2b handoff
; (overwritten by Pass 3 u_step/v_step and unused +1C/+1E reserved words)
CB_PROJ_TMP_ZHALF       = CbSpriteCmd::u_step     ; +14
CB_PROJ_TMP_GROUND_Y    = CbSpriteCmd::v_step     ; +16
CB_PROJ_TMP_XW          = CbSpriteCmd::reserved   ; +1C
CB_PROJ_TMP_DPROPS      = CbSpriteCmd::reserved+2 ; +1E

; Ephemeral Bank $70 ZP scratch ($70:0040..$70:0076, word-aligned, disjoint from
; cb_sprite_blit $0000..$001E, cb_obj_blit $0020..$003E, and unit test $0000..$003E)
CB_PROJ_ZP_OUT_PTR      = $0040
CB_PROJ_ZP_REM          = $0042
CB_PROJ_ZP_OUT_CNT      = $0044
CB_PROJ_ZP_HORIZON_Y    = $0046
CB_PROJ_ZP_ROAD_SPAN    = $0048
CB_PROJ_ZP_CREST_TOP    = $004A
CB_PROJ_ZP_CREST_ROW    = $004C
CB_PROJ_ZP_FB_VALID     = $004E
CB_PROJ_ZP_CX_FALLBACK  = $0050
CB_PROJ_ZP_RW_HALF      = $0052
CB_PROJ_ZP_START_PTR    = $0054
CB_PROJ_ZP_START_CNT    = $0056

; Per-sprite scratch for Pass 2a
CB_PROJ_ZP_ZBUCKET      = $0058
CB_PROJ_ZP_FLAGS        = $005A
CB_PROJ_ZP_DPROPS       = $005C
CB_PROJ_ZP_SRC_BANK     = $005E
CB_PROJ_ZP_SRC_ADDR     = $0060
CB_PROJ_ZP_SRC_W        = $0062
CB_PROJ_ZP_SRC_H        = $0064
CB_PROJ_ZP_DST_W        = $0066
CB_PROJ_ZP_DST_H        = $0068
CB_PROJ_ZP_GROUND_Y     = $006A
CB_PROJ_ZP_ACT_PTR      = $006C
CB_PROJ_ZP_ACT_CNT      = $006E
CB_PROJ_ZP_ZHALF        = $0070
CB_PROJ_ZP_Z2X          = $0072         ; Bit 15 = 30 Hz 2x scenery Z-advance flag
CB_PROJ_ZP_ROADY_VALID  = $0074         ; 1 when live CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y valid
CB_PROJ_ZP_R0_BASE      = $0076         ; CB_SCR_ROAD0_H (or ROAD1_H if road_ctrl in {2,8})

; Compact list of active visible raw slot pointers (z_half in 12..255): 80 x 2 B = 160 B
; Lives in unused Bank $70 space $B2E0..$B37F (between PREV_MAXY1 $B2C0..$B2DF and RAW_SCENERY $B400)
CB_PROJ_ACT_LIST_OFF    = $B2E0

.segment "GSUCODE"

; ==============================================================================
; Pass 1: 512B-Cached In-Place Z-Advance & Near Collision Candidate Collector
; In:       raw_ptr = &CbWorldSprite[0], raw_cnt = scan count, z_speed = speed+flag
; Out:      act_cnt = count of active visible slots recorded at CB_PROJ_ACT_LIST_OFF
; ==============================================================================
function _cb_proj_advance_z raw_ptr, raw_cnt, z_speed : act_cnt
        register z_speed = r6, mul_lo = r4
        register coll_cnt, coll_ptr, despawn_lim, slot_off, ptr, z_half, tmp

        move    r12, raw_cnt
        ibt     coll_cnt, #0                    ; coll_cnt (0..4)
        iwt     coll_ptr, #(CB_SRAM_COLL_LIST_OFF + 2)
        iwt     despawn_lim, #$FF00
        ibt     slot_off, #0                    ; slot byte offset (0, 16, ...)
        iwt     r0, #CB_PROJ_ACT_LIST_OFF
        sms     (CB_PROJ_ZP_ACT_PTR), r0
        ibt     r0, #0
        sms     (CB_PROJ_ZP_ACT_CNT), r0
        sms     (CB_PROJ_ZP_Z2X), z_speed       ; Save bit 15 (30 Hz 2x step flag; 0 in unit tests)
        iwt     ptr, #$7FFF
        with    z_speed
        and     ptr

        bra     cb_proj_adv_cache_start
        nop
.align 16
cb_proj_adv_cache_start:
.export cb_proj_adv_cache_start
        cache
        move    r13, r15
@adv_loop:
        from    raw_ptr
        to      ptr
        add     #CbWorldSprite::z_half
        to      z_half
        ldw     (ptr)
        moves   z_half, z_half
        bne     @adv_nz
        nop
        iwt     r15, #@adv_next
        nop
@adv_nz:

        moves   z_speed, z_speed
        beq     @adv_chk_vis
        nop
        ibt     tmp, #10
        from    z_half
        cmp     tmp
        bge     @adv_min_ok
        nop
        move    z_half, tmp
@adv_min_ok:
        from    z_half
        lmult                                   ; mul_lo = z_speed * max(10, z_half)
        from    mul_lo
        lsr
        lsr
        lsr
        lsr
        bne     @adv_dz_nz
        nop
        ibt     r0, #4
@adv_dz_nz:
        lms     tmp, (CB_PROJ_ZP_Z2X)
        moves   tmp, tmp
        bpl     @adv_dz_1x
        nop
        add     r0                              ; 30 Hz GSU 2x scenery Z-advance (exact 1.0x speed!)
@adv_dz_1x:
        from    raw_ptr
        to      tmp
        add     #CbWorldSprite::z_val
        to      z_half
        ldw     (tmp)
        add     z_half
        bcs     @adv_despawn
        nop
        cmp     despawn_lim
        bcs     @adv_despawn
        nop
        stw     (tmp)
        to      z_half
        hib
        from    z_half
        stw     (ptr)
        bra     @adv_chk_vis
        nop

@adv_despawn:
        ibt     r0, #0
        stw     (ptr)
        stw     (tmp)
        bra     @adv_next
        nop

@adv_chk_vis:
        ; Record slot ptr in compact active list if 12 <= z_half <= 255
        ibt     r0, #12
        from    z_half
        cmp     r0
        blt     @adv_next
        nop
        from    z_half
        hib
        bne     @adv_next
        nop
        lms     tmp, (CB_PROJ_ZP_ACT_PTR)
        from    raw_ptr
        stw     (tmp)
        inc     tmp
        inc     tmp
        sms     (CB_PROJ_ZP_ACT_PTR), tmp
        lms     r0, (CB_PROJ_ZP_ACT_CNT)
        inc     r0
        sms     (CB_PROJ_ZP_ACT_CNT), r0

@adv_chk_coll:
        iwt     r0, #222
        from    z_half
        cmp     r0
        blt     @adv_next
        nop
        iwt     r0, #248
        from    z_half
        cmp     r0
        bge     @adv_next
        nop
        ibt     r0, #4
        from    coll_cnt
        cmp     r0
        bge     @adv_next
        nop
        from    raw_ptr
        to      ptr
        add     #CbWorldSprite::flags
        ldw     (ptr)
        iwt     tmp, #CB_SPR_FLAG_COLLIDABLE
        and     tmp
        beq     @adv_next
        nop
        from    raw_ptr
        to      ptr
        add     #CbWorldSprite::bumped
        ldw     (ptr)
        moves   r0, r0
        bne     @adv_next
        nop
        from    slot_off
        stw     (coll_ptr)
        inc     coll_ptr
        inc     coll_ptr
        inc     coll_cnt

@adv_next:
        ibt     r0, #15
        with    raw_ptr
        add     r0
        inc     raw_ptr
        with    slot_off
        add     r0
        inc     slot_off
        loop
        nop

        sm      (CB_SRAM_COLL_LIST_OFF), coll_cnt
        lms     act_cnt, (CB_PROJ_ZP_ACT_CNT)
        return  act_cnt
endfunction

cb_proj_adv_cache_end:
.export cb_proj_adv_cache_end

; ==============================================================================
; Pass 2a: 512B-Cached Bank-$6F Fetch + Scale + Vertical/Hill Projection & Cull
; In:       act_cnt = number of active raw slots in CB_PROJ_ACT_LIST_OFF (>= 1)
; ==============================================================================
function _cb_proj_loop_y act_cnt
        register mul_b = r6, mul_lo = r4
        register desc_base, raw_ptr, ptr, val_a, val_b, dst_w, dst_h, clip_bot

        sms     (CB_PROJ_ZP_REM), act_cnt
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        iwt     desc_base, #.loword(cb_sprite_desc_table)
        iwt     r0, #CB_PROJ_ACT_LIST_OFF
        sms     (CB_PROJ_ZP_ACT_PTR), r0

        bra     cb_proj_cache_start
        nop
.align 16
cb_proj_cache_start:
.export cb_proj_cache_start
        cache
_cb_proj_y_loop:
        ; 1. Pop next active slot ptr from Pass 1 compact list (guaranteed 12 <= z_half <= 255!)
        lms     ptr, (CB_PROJ_ZP_ACT_PTR)
        to      raw_ptr
        ldw     (ptr)
        inc     ptr
        inc     ptr
        sms     (CB_PROJ_ZP_ACT_PTR), ptr

        from    raw_ptr
        to      ptr
        add     #CbWorldSprite::z_half
        to      mul_b
        ldw     (ptr)

        from    mul_b
        not
        lob                                     ; r0 = 255 - z_half (z_bucket, saves 2 B!)
        sms     (CB_PROJ_ZP_ZBUCKET), r0

        inc     ptr
        inc     ptr
        to      clip_bot
        ldw     (ptr)                           ; tmp flags
        sms     (CB_PROJ_ZP_FLAGS), clip_bot
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_PROJ_ZP_DPROPS), r0

        ; 2. Fetch CbSpriteDesc from Bank $6F (ROMBR already $6F!)
        to      val_a
        ldw     (raw_ptr)
        moves   val_a, val_a
        bpl     @py_did_ok
        nop
        ibt     val_a, #0
@py_did_ok:
        from    val_a
        add     val_a
        add     r0
        add     r0
        add     r0
        to      r14
        add     desc_base

        to      val_a
        getb
        inc     r14
        with    val_a
        getbh
        inc     r14
        sms     (CB_PROJ_ZP_SRC_BANK), val_a

        to      val_b
        getb
        inc     r14
        with    val_b
        getbh
        inc     r14
        sms     (CB_PROJ_ZP_SRC_ADDR), val_b

        to      dst_w
        getb
        inc     r14
        with    dst_w
        getbh
        inc     r14
        moves   dst_w, dst_w
        bmi     @py_skip0
        nop
        beq     @py_skip0
        nop
        sms     (CB_PROJ_ZP_SRC_W), dst_w

        to      dst_h
        getb
        inc     r14
        with    dst_h
        getbh
        moves   dst_h, dst_h
        bmi     @py_skip0
        nop
        bne     @py_sh_ok
        nop
@py_skip0:
        iwt     r15, #_cb_proj_y_next
        nop
@py_sh_ok:
        sms     (CB_PROJ_ZP_SRC_H), dst_h

        ; 3. Exact hill-curved ground_y & hill-crest occlusion clip_bot (olevelobjs.cpp:642):
        ;    Live road (ROADY_VALID != 0):
        ;      ground_y = CB_SCREEN_H - (CB_SCR_ROAD_Y[z_half * 2] >> 4)
        ;      clip_bot = (flags & CLIP_HILL) ? CB_ROAD_Z_CLIP_Y[z_half] : CB_SCREEN_H
        ;    Unit-test fallback (ROADY_VALID == 0): cold block outside 512B cache!
        iwt     clip_bot, #CB_SCREEN_H
        lms     r0, (CB_PROJ_ZP_ROADY_VALID)
        moves   r0, r0
        bne     @py_live_gy
        nop
        iwt     r15, #_cb_proj_lin_gy_cold
        nop
@py_live_gy:
        from    mul_b
        add     mul_b
        add     r0                              ; z_half * 4 bytes
        iwt     ptr, #CB_SCR_ROAD_Y
        to      ptr
        add     ptr
        to      val_a
        ldw     (ptr)                           ; val_a = road_y[z_half * 2] (signed)
        .repeat 4
            with val_a
            asr
        .endrepeat
        from    clip_bot
        to      val_a
        sub     val_a                           ; val_a = ground_y = 176 - (road_y >> 4)
        lms     r0, (CB_PROJ_ZP_FLAGS)
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     _cb_proj_cr_done
        nop
        iwt     ptr, #CB_ROAD_Z_CLIP_Y
        from    mul_b
        to      ptr
        add     ptr
        to      clip_bot
        ldb     (ptr)                           ; clip_bot = z_clip_y[z_half] (0..176)
_cb_proj_cr_done:
        sms     (CB_PROJ_ZP_GROUND_Y), val_a

        ; 4. Exact CannonBall 0.781x/1.563x SNES scale: z_w = (z_half * 200) >> 8 (9..199)
        sms     (CB_PROJ_ZP_ZHALF), mul_b
        iwt     r0, #200
        lmult
        from    mul_lo
        to      mul_b
        hib                                     ; mul_b = z_w (0.78125 * z_half)

        ; 4a. Upward elevation elev = (yw * z_w) >> 7 (before ZOOM2!) -> val_b
        from    raw_ptr
        to      ptr
        add     #CbWorldSprite::yw
        ldw     (ptr)
        moves   r0, r0
        beq     @py_el_z
        nop
        lmult
        from    mul_lo
        add     mul_lo
        to      val_b
        hib
        bra     @py_sc_z2
        nop
@py_el_z:
        ibt     val_b, #0

@py_sc_z2:
        ; 4b. Single ZOOM2 check (Crowds/Flagman/Debris: z_w >>= 1)
        lms     r0, (CB_PROJ_ZP_FLAGS)
        and     #CB_SPR_FLAG_ZOOM2
        beq     @py_sc_go
        nop
        with    mul_b
        lsr
@py_sc_go:
        ; 4c. dst_h = min(255, (src_h * z_w) >> 7), cull < 3
        from    dst_h
        lmult
        from    mul_lo
        add     mul_lo
        to      dst_h
        hib
        bcc     @py_dh_chk
        nop
        iwt     dst_h, #255
@py_dh_chk:
        from    dst_h
        sub     #3
        bmi     @py_skip1
        nop

        ; 4d. dst_w = (src_w * z_w) >> 8 (logical 2x1 px), cull < 2
        from    dst_w
        lmult
        from    mul_lo
        to      dst_w
        hib
        from    dst_w
        sub     #2
        bpl     @py_dw_ok
        nop
@py_skip1:
        bra     @py_skip2
        nop
@py_dw_ok:
        sms     (CB_PROJ_ZP_DST_W), dst_w

@py_cy:
        with    val_a
        sub     val_b                           ; val_a = y_anchor

        lms     r0, (CB_PROJ_ZP_DPROPS)
        and     #$0C
        ibt     ptr, #$08
        cmp     ptr
        beq     @py_yb
        nop
        ibt     ptr, #$04
        cmp     ptr
        beq     @py_yt
        nop
        from    dst_h
        lsr
        move    ptr, r0
        from    val_a
        to      ptr
        sub     ptr
        bra     @py_ya
        nop
@py_yt:
        move    ptr, val_a
        bra     @py_ya
        nop
@py_yb:
        from    val_a
        to      ptr
        sub     dst_h
@py_ya:
        ; Vertical cull: screen_y >= clip_bot OR (screen_y + dst_h) < 25
        from    ptr
        cmp     clip_bot
        bge     @py_skip2
        nop
        from    ptr
        to      val_b
        add     dst_h
        ibt     r0, #25
        from    val_b
        cmp     r0
        blt     @py_skip2
        nop

        ; When ROADY_VALID != 0, clip_bot already holds exact CB_ROAD_Z_CLIP_Y[z_half];
        ; only run legacy clip_y[foot_y] lookup for standalone unit tests (cold path!).
        lms     r0, (CB_PROJ_ZP_ROADY_VALID)
        moves   r0, r0
        bne     _cb_proj_y_emit
        nop
        iwt     r15, #_cb_proj_clipy_cold
        nop
@py_skip2:
        bra     _cb_proj_y_next
        nop

_cb_proj_y_emit:
        ; Write partial CbSpriteCmd to out_ptr (stashing z_half, ground_y, xw, dprops for Pass 2b)
        move    val_b, ptr                      ; val_b = screen_y
        lms     ptr, (CB_PROJ_ZP_OUT_PTR)
        ibt     r0, #0
        stw     (ptr)                           ; +00 next_ptr = 0
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_ZBUCKET)
        stw     (ptr)                           ; +02 z_bucket
        with    ptr
        add     #4                              ; skip +04 screen_x -> +06
        from    val_b
        stw     (ptr)                           ; +06 screen_y
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_DST_W)
        stw     (ptr)                           ; +08 dst_w
        inc     ptr
        inc     ptr
        from    dst_h
        stw     (ptr)                           ; +0A dst_h
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_SRC_BANK)
        stw     (ptr)                           ; +0C src_bank
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_SRC_ADDR)
        stw     (ptr)                           ; +0E src_addr
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_SRC_W)
        stw     (ptr)                           ; +10 src_w
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_SRC_H)
        stw     (ptr)                           ; +12 src_h
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_ZHALF)
        stw     (ptr)                           ; +14 tmp z_half
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_GROUND_Y)
        stw     (ptr)                           ; +16 tmp ground_y
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_FLAGS)
        stw     (ptr)                           ; +18 raw flags (masked in Pass 2b)
        inc     ptr
        inc     ptr
        from    clip_bot
        stw     (ptr)                           ; +1A clip_bottom (pre-clipped!)
        inc     ptr
        inc     ptr
        from    raw_ptr
        to      val_a
        add     #CbWorldSprite::xw
        ldw     (val_a)
        stw     (ptr)                           ; +1C tmp xw
        inc     ptr
        inc     ptr
        lms     r0, (CB_PROJ_ZP_DPROPS)
        stw     (ptr)                           ; +1E tmp dprops
        inc     ptr
        inc     ptr
        sms     (CB_PROJ_ZP_OUT_PTR), ptr

        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        inc     r0
        sms     (CB_PROJ_ZP_OUT_CNT), r0

_cb_proj_y_next:
        lms     r0, (CB_PROJ_ZP_REM)
        dec     r0
        sms     (CB_PROJ_ZP_REM), r0
        beq     @py_done
        nop
        iwt     r15, #_cb_proj_y_loop
        nop

@py_done:
        return

cb_proj_cache_end:
.export cb_proj_cache_end

; Cold unit-test fallbacks (ROADY_VALID == 0): linear ground_y + clip_y[foot_y]
_cb_proj_lin_gy_cold:
        lms     r0, (CB_PROJ_ZP_ROAD_SPAN)
        lmult
        from    mul_lo
        hib
        lms     ptr, (CB_PROJ_ZP_HORIZON_Y)
        to      val_a
        add     ptr
        from    val_a
        cmp     clip_bot
        blt     @py_gy_ok
        nop
        from    clip_bot
        to      val_a
        sub     #1
@py_gy_ok:
        lms     val_b, (CB_PROJ_ZP_CREST_ROW)
        from    val_b
        sub     #5
        bmi     @py_lin_ret
        nop
        from    mul_b
        cmp     val_b
        bge     @py_lin_ret
        nop
        from    val_b
        sub     mul_b
        lsr
        lms     r0, (CB_PROJ_ZP_CREST_TOP)
        to      val_a
        add     r0
        from    val_a
        cmp     clip_bot
        blt     @py_cr_ok
        nop
        from    clip_bot
        to      val_a
        sub     #1
@py_cr_ok:
        lms     clip_bot, (CB_PROJ_ZP_CREST_TOP)
@py_lin_ret:
        iwt     r15, #_cb_proj_cr_done
        nop

_cb_proj_clipy_cold:
        lms     r0, (CB_PROJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @py_cy_emit
        nop
        lms     r0, (CB_PROJ_ZP_FLAGS)
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     @py_cy_emit
        nop
        from    val_b
        to      val_a
        sub     #1
        moves   val_a, val_a
        bpl     @py_fyp
        nop
        ibt     val_a, #0
@py_fyp:
        iwt     r0, #(CB_SCREEN_H - 1)
        from    val_a
        cmp     r0
        blt     @py_fyc
        nop
        move    val_a, r0
@py_fyc:
        iwt     r0, #CB_SRAM_CLIP_Y_OFF
        with    val_a
        add     r0
        to      val_a
        ldb     (val_a)
        from    val_a
        cmp     clip_bot
        bge     @py_cy_emit
        nop
        move    clip_bot, val_a
        from    ptr
        cmp     clip_bot
        blt     @py_cy_emit
        nop
        iwt     r15, #_cb_proj_y_next
        nop
@py_cy_emit:
        iwt     r15, #_cb_proj_y_emit
        nop
endfunction

; ==============================================================================
; Pass 2b: 512B-Cached Perspective X Projection, Horizontal Cull & Compaction
; (Walks ONLY vertically-surviving candidates in $70:A200!)
; In:       rd_ptr = start_ptr, rem_cnt = candidates count (>= 1)
; ==============================================================================
function _cb_proj_loop_x rd_ptr, rem_cnt
        register mul_b = r6, mul_lo = r4
        register wr_ptr, ptr, val_a, val_b, val_c, val_d

        ; CB_PROJ_ZP_OUT_CNT reset to start_cnt and incremented per surviving sprite
        move    wr_ptr, rd_ptr
        lms     ptr, (CB_PROJ_ZP_START_CNT)
        sms     (CB_PROJ_ZP_OUT_CNT), ptr

        bra     cb_proj_x_cache_start
        nop
.align 16
cb_proj_x_cache_start:
.export cb_proj_x_cache_start
        cache
@px_loop:
        ; 1. Load stashed z_half (+14) -> compute z_x = ((z_half * 205) + 128) >> 8 -> mul_b
        iwt     r0, #CB_PROJ_TMP_ZHALF
        from    rd_ptr
        to      ptr
        add     r0
        to      val_a
        ldw     (ptr)                           ; val_a = z_half
        sms     (CB_PROJ_ZP_ZHALF), val_a
        iwt     mul_b, #205
        from    val_a
        lmult                                   ; mul_lo = z_half * 205
        iwt     r0, #128
        add     mul_lo
        to      mul_b
        hib                                     ; mul_b = z_x (0..204)

        ; Load ground_y (+16) -> ZP, flags (+18) -> ZP, xw (+1C) -> val_d, dprops (+1E) -> ZP
        inc     ptr
        inc     ptr
        ldw     (ptr)
        sms     (CB_PROJ_ZP_GROUND_Y), r0
        inc     ptr
        inc     ptr
        to      val_c
        ldw     (ptr)                           ; val_c = raw flags
        sms     (CB_PROJ_ZP_FLAGS), val_c
        with    ptr
        add     #4                              ; +1C tmp xw
        to      val_d
        ldw     (ptr)                           ; val_d = signed base xw
        inc     ptr
        inc     ptr                             ; +1E tmp dprops
        ldw     (ptr)
        sms     (CB_PROJ_ZP_DPROPS), r0

        ; 2. Exact CannonBall olevelobjs.cpp:629 wide-road rule:
        ;    if (xw >= 0 && !(flags & NO_WIDE)) xw += (road_width << 1)
        lms     val_a, (CB_PROJ_ZP_RW_HALF)
        moves   val_a, val_a
        beq     @px_xw_rdy
        nop
        iwt     ptr, #CB_SPR_FLAG_NO_WIDE
        from    val_c
        and     ptr
        bne     @px_xw_rdy
        nop
        moves   val_d, val_d
        bmi     @px_xw_rdy
        nop
        with    val_d
        add     val_a
@px_xw_rdy:
        move    val_a, val_d
        moves   val_a, val_a
        bpl     @px_xwp
        nop
        ibt     r0, #0
        to      val_a
        sub     val_a
@px_xwp:
        iwt     r0, #2047
        from    val_a
        cmp     r0
        blt     @px_xwc
        nop
        move    val_a, r0
@px_xwc:
        cb_lmult val_a, val_b                   ; val_b = (|xw| * z_x) >> 8
        moves   val_d, val_d
        bpl     @px_dxs
        nop
        ibt     r0, #0
        to      val_b
        sub     val_b
@px_dxs:
        ; 3. Lookup same-frame road_cx:
        ;    When ROADY_VALID != 0: read directly from CB_SCR_ROAD*_H[y_bg2 * 2] using
        ;      y_bg2 = (z_half * 7) >> 3 so scenery matches exact road curve X at z_half!
        ;    Else (unit-test fallback): cb_road_screen_cx[ground_y].
        lms     r0, (CB_PROJ_ZP_ROADY_VALID)
        moves   r0, r0
        beq     @px_fb_cx
        nop
        lms     val_d, (CB_PROJ_ZP_ZHALF)
        from    val_d
        add     val_d
        add     r0
        add     r0                              ; z_half * 8
        sub     val_d                           ; z_half * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0
        add     r0                              ; y_bg2 * 4 bytes
        lms     ptr, (CB_PROJ_ZP_R0_BASE)
        to      ptr
        add     ptr
        to      val_a
        ldw     (ptr)                           ; val_a = road*_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      val_a
        sub     val_a                           ; val_a = 128 - road*_h (exact signed px!)
        bra     @px_cok
        nop

@px_fb_cx:
        lms     r0, (CB_PROJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @px_cfb
        nop
        lms     ptr, (CB_PROJ_ZP_GROUND_Y)
        from    ptr
        add     ptr
        iwt     val_a, #CB_ROAD_SCREEN_CX_OFF
        to      ptr
        add     val_a
        to      val_a
        ldw     (ptr)
@px_chk_cx:
        iwt     r0, #128
        add     val_a
        moves   r0, r0
        bmi     @px_cfb
        nop
        iwt     ptr, #513
        cmp     ptr
        blt     @px_cok
        nop
@px_cfb:
        lms     val_a, (CB_PROJ_ZP_CX_FALLBACK)
@px_cok:
        from    val_a
        add     val_b
        to      val_a
        asr                                     ; val_a = logical_x

        ; 4. Apply 9-mode X anchor & horizontal visibility cull
        from    rd_ptr
        to      ptr
        add     #CbSpriteCmd::dst_w
        to      val_c
        ldw     (ptr)                           ; val_c = dst_w
        lms     r0, (CB_PROJ_ZP_DPROPS)
        and     #$03
        ibt     ptr, #$01
        cmp     ptr
        beq     @px_xl
        nop
        ibt     ptr, #$02
        cmp     ptr
        beq     @px_xr
        nop
        from    val_c
        lsr
        move    ptr, r0
        from    val_a
        to      ptr
        sub     ptr
        bra     @px_xa
        nop
@px_xl:
        move    ptr, val_a
        bra     @px_xa
        nop
@px_xr:
        from    val_a
        to      ptr
        sub     val_c
@px_xa:
        ibt     r0, #127
        from    ptr
        cmp     r0
        bge     @px_cull
        nop
        from    ptr
        add     val_c
        moves   r0, r0
        bmi     @px_cull
        nop
        bne     @px_vis
        nop
@px_cull:
        iwt     r15, #@px_next
        nop
@px_vis:

        ; 5. Commit screen_x (+04) & clean flags (+18; strip ZOOM2/NO_WIDE/COLLIDABLE/CLIP_HILL
        ;    since clip_y[foot_y] was already baked into clip_bottom when fb_valid!=0!)
        from    rd_ptr
        to      val_a
        add     #CbSpriteCmd::screen_x
        from    ptr
        stw     (val_a)

        iwt     r0, #CbSpriteCmd::flags
        from    rd_ptr
        to      val_a
        add     r0
        lms     r0, (CB_PROJ_ZP_FLAGS)
        lms     val_b, (CB_PROJ_ZP_FB_VALID)
        moves   val_b, val_b
        beq     @px_keep_hill
        nop
        and     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_SHADOW)
        bra     @px_set_en
        nop
@px_keep_hill:
        and     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_SHADOW | CB_SPR_FLAG_CLIP_HILL)
@px_set_en:
        iwt     val_b, #CB_SPR_FLAG_ENABLED
        or      val_b
        ; Distant horizon palms/grandstands (z_x < 56 -> z_half < 70) use 1-row/pair fast blit;
        ; keeps Start Banner/Towers (z_x=64), Near Palms, and ALL Crowds at 100% crisp 176-line res!
        ibt     val_b, #56
        from    mul_b
        cmp     val_b
        bge     @px_fl_st
        nop
        or      #CB_SPR_FLAG_FAST_2Y
@px_fl_st:
        stw     (val_a)

        ; Compact entry from rd_ptr -> wr_ptr if any earlier entry was culled (rd_ptr != wr_ptr)
        from    rd_ptr
        cmp     wr_ptr
        beq     @px_adv_out
        nop
        move    ptr, rd_ptr
        move    val_a, wr_ptr
        ibt     r12, #14                        ; copy 14 words (+00..+1A)
        move    r13, r15
        ldw     (ptr)
        stw     (val_a)
        inc     ptr
        inc     ptr
        inc     val_a
        loop
        inc     val_a

@px_adv_out:
        ibt     r0, #15
        with    wr_ptr
        add     r0
        inc     wr_ptr
        with    wr_ptr
        add     r0
        inc     wr_ptr                          ; wr_ptr += 32
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        inc     r0
        sms     (CB_PROJ_ZP_OUT_CNT), r0

@px_next:
        ibt     r0, #15
        with    rd_ptr
        add     r0
        inc     rd_ptr
        with    rd_ptr
        add     r0
        inc     rd_ptr                          ; rd_ptr += 32
        dec     rem_cnt
        beq     @px_done
        nop
        iwt     r15, #@px_loop
        nop

@px_done:
        return
endfunction

cb_proj_x_cache_end:
.export cb_proj_x_cache_end

; ==============================================================================
; Pass 3: 512B-Cached Bank-$03 Reciprocal u_step / v_step Filler
; (Runs ONLY on surviving on-screen CbSpriteCmds, ROMBR = $03 set ONCE!)
; In:       cmd_ptr = start_ptr, surv_cnt = surviving sprites count (>= 1)
; ==============================================================================
function _cb_proj_loop_uv cmd_ptr, surv_cnt
        register mul_b = r6
        register rec_base, step15, ptr, val_a, val_b, src_dim, bound_ptr

        move    r12, surv_cnt
        ibt     r0, #CB_GSU_PBR
        romb
        iwt     rec_base, #.loword(reciprocal_table)
        ibt     step15, #15

        bra     cb_proj_uv_cache_start
        nop
.align 16
cb_proj_uv_cache_start:
.export cb_proj_uv_cache_start
        cache
        move    r13, r15
@uv_loop:
        from    cmd_ptr
        to      ptr
        add     #CbSpriteCmd::dst_w
        to      val_a
        ldw     (ptr)
        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)

        with    ptr
        add     #6
        to      src_dim
        ldw     (ptr)                           ; src_w (+10)
        inc     ptr
        inc     ptr

        from    val_a
        add     val_a
        to      r14
        add     rec_base
        to      mul_b
        getb
        inc     r14
        with    mul_b
        getbh
        cb_lmult src_dim, val_a
        moves   val_a, val_a
        bne     @uv_u_ok
        nop
        ibt     val_a, #1
@uv_u_ok:
        to      src_dim
        ldw     (ptr)                           ; src_h (+12)
        inc     ptr
        inc     ptr
        from    val_a
        stw     (ptr)                           ; +14 u_step
        inc     ptr
        inc     ptr

        from    val_b
        add     val_b
        to      r14
        add     rec_base
        to      mul_b
        getb
        inc     r14
        with    mul_b
        getbh
        cb_lmult src_dim, val_a
        moves   val_a, val_a
        bne     @uv_v_ok
        nop
        ibt     val_a, #1
@uv_v_ok:
        from    val_a
        stw     (ptr)                           ; +16 v_step

        ; Mark CB_SPR_FLAG_PRECLIPPED ($0010) in flags (+18) when sprite is 100% unclipped
        ; (0 <= sx, sx+dw <= 128, 24 <= sy, sy+dh <= clip_bot, no SHADOW/CLIP_HILL)!
        inc     ptr
        inc     ptr
        to      src_dim
        ldw     (ptr)                           ; flags (+18)
        from    src_dim
        and     #(CB_SPR_FLAG_SHADOW | CB_SPR_FLAG_CLIP_HILL)
        bne     @uv_next
        nop
        inc     ptr
        inc     ptr
        to      mul_b
        ldw     (ptr)                           ; clip_bottom (+1A)
        from    cmd_ptr
        to      bound_ptr
        add     #CbSpriteCmd::screen_x
        to      val_a
        ldw     (bound_ptr)                     ; screen_x
        moves   val_a, val_a
        bmi     @uv_next
        nop
        inc     bound_ptr
        inc     bound_ptr
        to      val_b
        ldw     (bound_ptr)                     ; screen_y
        ibt     r0, #24
        from    val_b
        cmp     r0
        blt     @uv_next
        nop
        inc     bound_ptr
        inc     bound_ptr
        ldw     (bound_ptr)                     ; r0 = dst_w
        add     val_a                           ; r0 = screen_x + dst_w
        iwt     val_a, #(CB_LOGICAL_W + 1)
        cmp     val_a
        bge     @uv_next
        nop
        inc     bound_ptr
        inc     bound_ptr
        ldw     (bound_ptr)                     ; r0 = dst_h
        add     val_b                           ; r0 = screen_y + dst_h
        dec     r0
        cmp     mul_b                           ; screen_y + dst_h - 1 < clip_bottom -> <= clip_bottom!
        bge     @uv_next
        nop
        ; All 4 bounds unclipped -> set CB_SPR_FLAG_PRECLIPPED ($0010) in +18!
        dec     ptr
        dec     ptr
        iwt     r0, #CB_SPR_FLAG_PRECLIPPED
        or      src_dim
        stw     (ptr)

@uv_next:
        with    cmd_ptr
        add     step15
        inc     cmd_ptr
        with    cmd_ptr
        add     step15
        loop
        inc     cmd_ptr

        return
endfunction

cb_proj_uv_cache_end:
.export cb_proj_uv_cache_end

; ------------------------------------------------------------------------------
; cb_sprite_project_world
; Top-level FX3 world-space scenery projector (4 fully 512B-cached passes).
; Also exports crest_top, crest_row, and fb_valid to CB_SRAM_CREST_FB_OFF ($70:B290).
; In:       CannonballSceneDesc ($70:0200), CbWorldSprite[$70:B400], road feedback
; Out:      CbSpriteCmds appended to $70:A200, sprite_count & coll_list updated
; Clobbers: r0, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_sprite_project_world
        register tmp, horz_y, scan_y, scan_ptr, max_y, sky_mark
        register r0_base, raw_cnt, start_cnt, raw_ptr, z_speed
        register act_cnt, start_ptr, cand_cnt

        ibt     r0, #$00
        ramb

        sm      (CB_SRAM_COLL_LIST_OFF), r0

        ; 1. Resolve fresh same-frame horizon_y & crest feedback -> $70:B290
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @pw_out1
        nop
        lm      horz_y, (CB_SRAM_OUT0_OFF + CB_OUT_HORIZON_Y_OFF)
        bra     @pw_chk_horz
        nop
@pw_out1:
        lm      horz_y, (CB_SRAM_OUT1_OFF + CB_OUT_HORIZON_Y_OFF)
@pw_chk_horz:
        iwt     tmp, #32
        from    horz_y
        cmp     tmp
        blt     @pw_horz_fb
        nop
        iwt     tmp, #(CB_SCREEN_H - 15)
        from    horz_y
        cmp     tmp
        blt     @pw_horz_ok
        nop
@pw_horz_fb:
        lm      horz_y, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_y)
        iwt     tmp, #32
        from    horz_y
        cmp     tmp
        blt     @pw_horz_def
        nop
        iwt     tmp, #(CB_SCREEN_H - 15)
        from    horz_y
        cmp     tmp
        blt     @pw_horz_ok
        nop
@pw_horz_def:
        iwt     horz_y, #104
@pw_horz_ok:
        sms     (CB_PROJ_ZP_HORIZON_Y), horz_y
        iwt     r0, #(CB_SCREEN_H - 1)
        sub     horz_y
        sms     (CB_PROJ_ZP_ROAD_SPAN), r0

        ibt     r0, #0
        sms     (CB_PROJ_ZP_CREST_ROW), r0
        sms     (CB_PROJ_ZP_FB_VALID), r0
        sms     (CB_PROJ_ZP_CREST_TOP), horz_y

        iwt     scan_y, #48
        iwt     scan_ptr, #(CB_ROAD_SCAN_ROWS_OFF + 48)
        iwt     max_y, #CB_SCREEN_H
        iwt     sky_mark, #$00FF
        cache
@pw_scan_crest:
        to      r0
        ldb     (scan_ptr)
        cmp     sky_mark
        bne     @pw_found_crest
        nop
        inc     scan_ptr
        inc     scan_y
        from    scan_y
        cmp     max_y
        blt     @pw_scan_crest
        nop
        bra     @pw_export_crest
        nop
@pw_found_crest:
        sms     (CB_PROJ_ZP_CREST_ROW), r0
        sms     (CB_PROJ_ZP_CREST_TOP), scan_y
        ibt     r0, #1
        sms     (CB_PROJ_ZP_FB_VALID), r0

@pw_export_crest:
        lms     r0, (CB_PROJ_ZP_CREST_TOP)
        sm      (CB_SRAM_CREST_FB_OFF + 0), r0
        lms     r0, (CB_PROJ_ZP_CREST_ROW)
        sm      (CB_SRAM_CREST_FB_OFF + 2), r0
        lms     r0, (CB_PROJ_ZP_FB_VALID)
        sm      (CB_SRAM_CREST_FB_OFF + 4), r0

        ; Check if live CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y are populated (magic == $CB77)
        ibt     r0, #0
        sms     (CB_PROJ_ZP_ROADY_VALID), r0
        lm      r0, (CB_SCR_Y_CACHE_MAGIC)
        iwt     tmp, #CB_SCR_CACHE_MAGIC_VAL
        cmp     tmp
        bne     @pw_ry_done
        nop
        ibt     r0, #1
        sms     (CB_PROJ_ZP_ROADY_VALID), r0
        iwt     r0_base, #CB_SCR_ROAD0_H
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        ibt     tmp, #CB_ROAD_R1
        cmp     tmp
        beq     @pw_r0_use_r1
        nop
        ibt     tmp, #CB_ROAD_R1_SPLIT
        cmp     tmp
        bne     @pw_r0_st
        nop
@pw_r0_use_r1:
        iwt     r0_base, #CB_SCR_ROAD1_H
@pw_r0_st:
        sms     (CB_PROJ_ZP_R0_BASE), r0_base
@pw_ry_done:

        ; 2. Validate raw_scenery_cnt (0..CB_MAX_RAW_SCENERY)
        lm      raw_cnt, (CB_SRAM_DESC_OFF + CannonballSceneDesc::raw_scenery_cnt)
        moves   raw_cnt, raw_cnt
        bmi     @pw_early_ret
        nop
        beq     @pw_early_ret
        nop
        iwt     tmp, #CB_MAX_RAW_SCENERY
        from    raw_cnt
        cmp     tmp
        blt     @pw_cnt_ok
        nop
        move    raw_cnt, tmp
@pw_cnt_ok:
        sms     (CB_PROJ_ZP_REM), raw_cnt

        ; 3. Initialize append cursor from CannonballSceneDesc::sprite_count
        lm      start_cnt, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count)
        moves   start_cnt, start_cnt
        bpl     @pw_sc_nonneg
        nop
        ibt     start_cnt, #0
@pw_sc_nonneg:
        iwt     tmp, #CB_MAX_SPRITES
        from    start_cnt
        cmp     tmp
        blt     @pw_sc_ok
        nop
@pw_early_ret:
        return
@pw_sc_ok:
        ; Clamp Pass 2a scan count <= CB_MAX_SPRITES - start_cnt so _cb_proj_loop_y never overflows queue!
        from    tmp
        sub     start_cnt                       ; r0 = free_slots = CB_MAX_SPRITES - start_cnt
        lms     raw_cnt, (CB_PROJ_ZP_REM)
        from    raw_cnt
        cmp     r0
        blt     @pw_rem_cap_ok
        nop
        move    raw_cnt, r0
        sms     (CB_PROJ_ZP_REM), raw_cnt
@pw_rem_cap_ok:
        sms     (CB_PROJ_ZP_START_CNT), start_cnt
        sms     (CB_PROJ_ZP_OUT_CNT), start_cnt
        from    start_cnt
        add     start_cnt
        add     r0
        add     r0
        add     r0
        add     r0
        iwt     tmp, #CB_SRAM_QUEUE_OFF
        add     tmp
        sms     (CB_PROJ_ZP_START_PTR), r0
        sms     (CB_PROJ_ZP_OUT_PTR), r0

        ; 4. Compute cx_fallback = 128 - ((car_x + road_width) >> 2) and rw_twice = road_width << 1
        lm      tmp, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        with    tmp
        add     r0
        with    tmp
        asr
        with    tmp
        asr
        iwt     r0, #128
        sub     tmp
        sms     (CB_PROJ_ZP_CX_FALLBACK), r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        add     r0                              ; road_width << 1 (olevelobjs.cpp:631)
        sms     (CB_PROJ_ZP_RW_HALF), r0

        ; 5. Pass 1: In-place Z-advance, active-slot compaction ($70:B2E0) & collision collector ($70:B280)
        iwt     raw_ptr, #CB_SRAM_RAW_SCENERY_OFF
        lm      z_speed, (CB_SRAM_DESC_OFF + CannonballSceneDesc::scenery_z_speed)
        call    _cb_proj_advance_z raw_ptr, raw_cnt, z_speed : act_cnt

        ; 6. Pass 2a: 512B-cached Bank-$6F fetch & vertical/hill projection ONLY on active slots!
        moves   act_cnt, act_cnt
        beq     @pw_commit
        nop
        call    _cb_proj_loop_y act_cnt

        ; 7. Pass 2b: 512B-cached perspective X & horizontal compaction
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        lms     tmp, (CB_PROJ_ZP_START_CNT)
        to      cand_cnt
        sub     tmp
        moves   cand_cnt, cand_cnt
        beq     @pw_commit
        nop
        bmi     @pw_commit
        nop
        lms     start_ptr, (CB_PROJ_ZP_START_PTR)
        call    _cb_proj_loop_x start_ptr, cand_cnt

        ; 8. Pass 3: 512B-cached Bank-$03 reciprocal u_step/v_step for surviving sprites
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        lms     tmp, (CB_PROJ_ZP_START_CNT)
        to      cand_cnt
        sub     tmp
        moves   cand_cnt, cand_cnt
        beq     @pw_commit
        nop
        bmi     @pw_commit
        nop
        lms     start_ptr, (CB_PROJ_ZP_START_PTR)
        call    _cb_proj_loop_uv start_ptr, cand_cnt

@pw_commit:
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count), r0
        return
endfunction

.endif ; __CB_SPRITE_PROJ_I__
