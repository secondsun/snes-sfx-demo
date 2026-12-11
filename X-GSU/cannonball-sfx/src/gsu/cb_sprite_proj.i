; ==============================================================================
; cb_sprite_proj.i — 4-Pass 100%-512B-Cached FX3 World-Space Scenery Projector
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with RAMBR = $70 (0 spills under --Werror).
;
; Architecture (EVERY loop strictly <= 460 bytes -> 100% FX3 512B cache hit!):
;   Pass 1 (_cb_proj_advance_z, ~140 B cached):
;     - Advances Q8.8 z_val in-place when scenery_z_speed > 0, despawns >= $FF00.
;     - Collects up to 4 near collidable slot offsets (222 <= z_half < 248) into
;       CB_SRAM_COLL_LIST_OFF ($70:B280) so 65816 never scans all 80 slots!
;   Pass 2a (_cb_proj_loop_y, <= 450 B cached, ROMBR = $6F set ONCE!):
;     - Fetches CbSpriteDesc from Bank $6F, scales dst_h/dst_w (with ZOOM2),
;       applies hill-crest & live clip_y[foot_y] occlusion, culls vertically,
;       and writes vertically-visible candidates to $70:A200 (stashing z_half,
;       ground_y, xw, draw_props in +14/+16/+1C/+1E for Pass 2b).
;   Pass 2b (_cb_proj_loop_x, <= 380 B cached):
;     - Computes z_x, wide-road xw, signed dx_snes, same-frame road_cx[ground_y],
;       and 9-mode X anchor; culls horizontally & compacts surviving CbSpriteCmds!
;   Pass 3 (_cb_proj_loop_uv, <= 160 B cached, ROMBR = $03 set ONCE!):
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

; Ephemeral Bank $70 ZP scratch ($70:0040..$70:0072, word-aligned, disjoint from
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
; ==============================================================================
.align 16
cb_proj_adv_cache_start:
.export cb_proj_adv_cache_start

function _cb_proj_advance_z
        ibt     r7, #0                          ; r7 = coll_cnt (0..4)
        iwt     r9, #(CB_SRAM_COLL_LIST_OFF + 2)
        iwt     r11, #$FF00
        ibt     r5, #0                          ; r5 = slot byte offset (0, 16, ...)
        iwt     r0, #CB_PROJ_ACT_LIST_OFF
        sms     (CB_PROJ_ZP_ACT_PTR), r0
        ibt     r0, #0
        sms     (CB_PROJ_ZP_ACT_CNT), r0
        sms     (CB_PROJ_ZP_Z2X), r6            ; Save bit 15 (30 Hz 2x step flag; 0 in unit tests)
        iwt     r1, #$7FFF
        with    r6
        and     r1

        cache
        move    r13, r15
@adv_loop:
        from    r8
        to      r1
        add     #CbWorldSprite::z_half
        to      r2
        ldw     (r1)
        moves   r2, r2
        bne     @adv_nz
        nop
        iwt     r15, #@adv_next
        nop
@adv_nz:

        moves   r6, r6
        beq     @adv_chk_vis
        nop
        ibt     r3, #10
        from    r2
        cmp     r3
        bge     @adv_min_ok
        nop
        move    r2, r3
@adv_min_ok:
        from    r2
        lmult                                   ; r4 = z_speed * max(10, z_half)
        from    r4
        lsr
        lsr
        lsr
        lsr
        bne     @adv_dz_nz
        nop
        ibt     r0, #4
@adv_dz_nz:
        lms     r3, (CB_PROJ_ZP_Z2X)
        moves   r3, r3
        bpl     @adv_dz_1x
        nop
        add     r0                              ; 30 Hz GSU 2x scenery Z-advance (exact 1.0x speed!)
@adv_dz_1x:
        from    r8
        to      r3
        add     #CbWorldSprite::z_val
        to      r2
        ldw     (r3)
        add     r2
        bcs     @adv_despawn
        nop
        cmp     r11
        bcs     @adv_despawn
        nop
        stw     (r3)
        to      r2
        hib
        from    r2
        stw     (r1)
        bra     @adv_chk_vis
        nop

@adv_despawn:
        ibt     r0, #0
        stw     (r1)
        stw     (r3)
        bra     @adv_next
        nop

@adv_chk_vis:
        ; Record slot ptr in compact active list if 12 <= z_half <= 255
        ibt     r0, #12
        from    r2
        cmp     r0
        blt     @adv_next
        nop
        from    r2
        hib
        bne     @adv_next
        nop
        lms     r3, (CB_PROJ_ZP_ACT_PTR)
        from    r8
        stw     (r3)
        inc     r3
        inc     r3
        sms     (CB_PROJ_ZP_ACT_PTR), r3
        lms     r0, (CB_PROJ_ZP_ACT_CNT)
        inc     r0
        sms     (CB_PROJ_ZP_ACT_CNT), r0

@adv_chk_coll:
        iwt     r0, #222
        from    r2
        cmp     r0
        blt     @adv_next
        nop
        iwt     r0, #248
        from    r2
        cmp     r0
        bge     @adv_next
        nop
        ibt     r0, #4
        from    r7
        cmp     r0
        bge     @adv_next
        nop
        from    r8
        to      r1
        add     #CbWorldSprite::flags
        ldw     (r1)
        iwt     r3, #CB_SPR_FLAG_COLLIDABLE
        and     r3
        beq     @adv_next
        nop
        from    r8
        to      r1
        add     #CbWorldSprite::bumped
        ldw     (r1)
        moves   r0, r0
        bne     @adv_next
        nop
        from    r5
        stw     (r9)
        inc     r9
        inc     r9
        inc     r7

@adv_next:
        ibt     r0, #15
        with    r8
        add     r0
        inc     r8
        with    r5
        add     r0
        inc     r5
        loop
        nop

        sm      (CB_SRAM_COLL_LIST_OFF), r7
        return
endfunction

cb_proj_adv_cache_end:
.export cb_proj_adv_cache_end

; ==============================================================================
; Pass 2a: 512B-Cached Bank-$6F Fetch + Scale + Vertical/Hill Projection & Cull
; ==============================================================================
.align 16
cb_proj_cache_start:
.export cb_proj_cache_start

function _cb_proj_loop_y
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        iwt     r11, #.loword(cb_sprite_desc_table)
        iwt     r0, #CB_PROJ_ACT_LIST_OFF
        sms     (CB_PROJ_ZP_ACT_PTR), r0

        cache
_cb_proj_y_loop:
        ; 1. Pop next active slot ptr from Pass 1 compact list (guaranteed 12 <= z_half <= 255!)
        lms     r1, (CB_PROJ_ZP_ACT_PTR)
        to      r8
        ldw     (r1)
        inc     r1
        inc     r1
        sms     (CB_PROJ_ZP_ACT_PTR), r1

        from    r8
        to      r1
        add     #CbWorldSprite::z_half
        to      r6
        ldw     (r1)

        from    r6
        not
        lob                                     ; r0 = 255 - z_half (z_bucket, saves 2 B!)
        sms     (CB_PROJ_ZP_ZBUCKET), r0

        inc     r1
        inc     r1
        to      r9
        ldw     (r1)                            ; r9 = flags
        sms     (CB_PROJ_ZP_FLAGS), r9
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_PROJ_ZP_DPROPS), r0

        ; 2. Fetch CbSpriteDesc from Bank $6F (ROMBR already $6F!)
        to      r2
        ldw     (r8)
        moves   r2, r2
        bpl     @py_did_ok
        nop
        ibt     r2, #0
@py_did_ok:
        from    r2
        add     r2
        add     r0
        add     r0
        add     r0
        to      r14
        add     r11

        to      r2
        getb
        inc     r14
        with    r2
        getbh
        inc     r14
        sms     (CB_PROJ_ZP_SRC_BANK), r2

        to      r3
        getb
        inc     r14
        with    r3
        getbh
        inc     r14
        sms     (CB_PROJ_ZP_SRC_ADDR), r3

        to      r5
        getb
        inc     r14
        with    r5
        getbh
        inc     r14
        moves   r5, r5
        bmi     @py_skip0
        nop
        beq     @py_skip0
        nop
        sms     (CB_PROJ_ZP_SRC_W), r5

        to      r7
        getb
        inc     r14
        with    r7
        getbh
        moves   r7, r7
        bmi     @py_skip0
        nop
        bne     @py_sh_ok
        nop
@py_skip0:
        iwt     r15, #_cb_proj_y_next
        nop
@py_sh_ok:
        sms     (CB_PROJ_ZP_SRC_H), r7

        ; 3. Exact hill-curved ground_y & hill-crest occlusion clip_bot (olevelobjs.cpp:642):
        ;    Live road (ROADY_VALID != 0):
        ;      ground_y = CB_SCREEN_H - (CB_SCR_ROAD_Y[z_half * 2] >> 4)
        ;      clip_bot = (flags & CLIP_HILL) ? CB_ROAD_Z_CLIP_Y[z_half] : CB_SCREEN_H
        ;    Unit-test fallback (ROADY_VALID == 0): cold block outside 512B cache!
        iwt     r9, #CB_SCREEN_H
        lms     r0, (CB_PROJ_ZP_ROADY_VALID)
        moves   r0, r0
        bne     @py_live_gy
        nop
        iwt     r15, #_cb_proj_lin_gy_cold
        nop
@py_live_gy:
        from    r6
        add     r6
        add     r0                              ; z_half * 4 bytes
        iwt     r1, #CB_SCR_ROAD_Y
        to      r1
        add     r1
        to      r2
        ldw     (r1)                            ; r2 = road_y[z_half * 2] (signed)
        .repeat 4
            with r2
            asr
        .endrepeat
        from    r9
        to      r2
        sub     r2                              ; r2 = ground_y = 176 - (road_y >> 4)
        lms     r0, (CB_PROJ_ZP_FLAGS)
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     _cb_proj_cr_done
        nop
        iwt     r1, #CB_ROAD_Z_CLIP_Y
        from    r6
        to      r1
        add     r1
        to      r9
        ldb     (r1)                            ; r9 = z_clip_y[z_half] (0..176)
_cb_proj_cr_done:
        sms     (CB_PROJ_ZP_GROUND_Y), r2

        ; 4. Exact CannonBall 0.781x/1.563x SNES scale: z_w = (z_half * 200) >> 8 (9..199)
        sms     (CB_PROJ_ZP_ZHALF), r6
        iwt     r0, #200
        lmult
        from    r4
        to      r6
        hib                                     ; r6 = z_w (0.78125 * z_half)

        ; 4a. Upward elevation elev = (yw * z_w) >> 7 (before ZOOM2!) -> r3
        from    r8
        to      r1
        add     #CbWorldSprite::yw
        ldw     (r1)
        moves   r0, r0
        beq     @py_el_z
        nop
        lmult
        from    r4
        add     r4
        to      r3
        hib
        bra     @py_sc_z2
        nop
@py_el_z:
        ibt     r3, #0

@py_sc_z2:
        ; 4b. Single ZOOM2 check (Crowds/Flagman/Debris: z_w >>= 1)
        lms     r0, (CB_PROJ_ZP_FLAGS)
        and     #CB_SPR_FLAG_ZOOM2
        beq     @py_sc_go
        nop
        with    r6
        lsr
@py_sc_go:
        ; 4c. dst_h = min(255, (src_h * z_w) >> 7), cull < 3
        from    r7
        lmult
        from    r4
        add     r4
        to      r7
        hib
        bcc     @py_dh_chk
        nop
        iwt     r7, #255
@py_dh_chk:
        from    r7
        sub     #3
        bmi     @py_skip1
        nop

        ; 4d. dst_w = (src_w * z_w) >> 8 (logical 2x1 px), cull < 2
        from    r5
        lmult
        from    r4
        to      r5
        hib
        from    r5
        sub     #2
        bpl     @py_dw_ok
        nop
@py_skip1:
        bra     @py_skip2
        nop
@py_dw_ok:
        sms     (CB_PROJ_ZP_DST_W), r5

@py_cy:
        from    r2
        to      r2
        sub     r3                              ; r2 = y_anchor

        lms     r0, (CB_PROJ_ZP_DPROPS)
        and     #$0C
        ibt     r1, #$08
        cmp     r1
        beq     @py_yb
        nop
        ibt     r1, #$04
        cmp     r1
        beq     @py_yt
        nop
        from    r7
        lsr
        move    r1, r0
        from    r2
        to      r1
        sub     r1
        bra     @py_ya
        nop
@py_yt:
        move    r1, r2
        bra     @py_ya
        nop
@py_yb:
        from    r2
        to      r1
        sub     r7
@py_ya:
        ; Vertical cull: screen_y >= clip_bot OR (screen_y + dst_h) < 25
        from    r1
        cmp     r9
        bge     @py_skip2
        nop
        from    r1
        to      r3
        add     r7
        ibt     r0, #25
        from    r3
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
        move    r3, r1                          ; r3 = screen_y
        lms     r1, (CB_PROJ_ZP_OUT_PTR)
        ibt     r0, #0
        stw     (r1)                            ; +00 next_ptr = 0
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_ZBUCKET)
        stw     (r1)                            ; +02 z_bucket
        with    r1
        add     #4                              ; skip +04 screen_x -> +06
        from    r3
        stw     (r1)                            ; +06 screen_y
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_DST_W)
        stw     (r1)                            ; +08 dst_w
        inc     r1
        inc     r1
        from    r7
        stw     (r1)                            ; +0A dst_h
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_SRC_BANK)
        stw     (r1)                            ; +0C src_bank
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_SRC_ADDR)
        stw     (r1)                            ; +0E src_addr
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_SRC_W)
        stw     (r1)                            ; +10 src_w
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_SRC_H)
        stw     (r1)                            ; +12 src_h
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_ZHALF)
        stw     (r1)                            ; +14 tmp z_half
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_GROUND_Y)
        stw     (r1)                            ; +16 tmp ground_y
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_FLAGS)
        stw     (r1)                            ; +18 raw flags (masked in Pass 2b)
        inc     r1
        inc     r1
        from    r9
        stw     (r1)                            ; +1A clip_bottom (pre-clipped!)
        inc     r1
        inc     r1
        from    r8
        to      r2
        add     #CbWorldSprite::xw
        ldw     (r2)
        stw     (r1)                            ; +1C tmp xw
        inc     r1
        inc     r1
        lms     r0, (CB_PROJ_ZP_DPROPS)
        stw     (r1)                            ; +1E tmp dprops
        inc     r1
        inc     r1
        sms     (CB_PROJ_ZP_OUT_PTR), r1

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
        from    r4
        hib
        lms     r1, (CB_PROJ_ZP_HORIZON_Y)
        to      r2
        add     r1
        from    r2
        cmp     r9
        blt     @py_gy_ok
        nop
        from    r9
        to      r2
        sub     #1
@py_gy_ok:
        lms     r3, (CB_PROJ_ZP_CREST_ROW)
        from    r3
        sub     #5
        bmi     @py_lin_ret
        nop
        from    r6
        cmp     r3
        bge     @py_lin_ret
        nop
        from    r3
        sub     r6
        lsr
        lms     r0, (CB_PROJ_ZP_CREST_TOP)
        to      r2
        add     r0
        from    r2
        cmp     r9
        blt     @py_cr_ok
        nop
        from    r9
        to      r2
        sub     #1
@py_cr_ok:
        lms     r9, (CB_PROJ_ZP_CREST_TOP)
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
        from    r3
        to      r2
        sub     #1
        moves   r2, r2
        bpl     @py_fyp
        nop
        ibt     r2, #0
@py_fyp:
        iwt     r0, #(CB_SCREEN_H - 1)
        from    r2
        cmp     r0
        blt     @py_fyc
        nop
        move    r2, r0
@py_fyc:
        iwt     r0, #CB_SRAM_CLIP_Y_OFF
        with    r2
        add     r0
        to      r2
        ldb     (r2)
        from    r2
        cmp     r9
        bge     @py_cy_emit
        nop
        move    r9, r2
        from    r1
        cmp     r9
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
; ==============================================================================
.align 16
cb_proj_x_cache_start:
.export cb_proj_x_cache_start

function _cb_proj_loop_x
        ; r8 = read ptr (start_ptr), r9 = write ptr (start_ptr), r11 = remaining count
        ; CB_PROJ_ZP_OUT_CNT reset to start_cnt and incremented per surviving sprite
        lms     r8, (CB_PROJ_ZP_START_PTR)
        move    r9, r8
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        lms     r1, (CB_PROJ_ZP_START_CNT)
        sms     (CB_PROJ_ZP_OUT_CNT), r1
        to      r11
        sub     r1                              ; r11 = candidates count (>= 1)

        cache
@px_loop:
        ; 1. Load stashed z_half (+14) -> compute z_x = ((z_half * 205) + 128) >> 8 -> r6
        iwt     r0, #CB_PROJ_TMP_ZHALF
        from    r8
        to      r1
        add     r0
        to      r2
        ldw     (r1)                            ; r2 = z_half
        sms     (CB_PROJ_ZP_ZHALF), r2
        iwt     r6, #205
        from    r2
        lmult                                   ; r4 = z_half * 205
        iwt     r0, #128
        add     r4
        to      r6
        hib                                     ; r6 = z_x (0..204)

        ; Load ground_y (+16) -> ZP, flags (+18) -> ZP, xw (+1C) -> r7, dprops (+1E) -> ZP
        inc     r1
        inc     r1
        ldw     (r1)
        sms     (CB_PROJ_ZP_GROUND_Y), r0
        inc     r1
        inc     r1
        to      r5
        ldw     (r1)                            ; r5 = raw flags
        sms     (CB_PROJ_ZP_FLAGS), r5
        with    r1
        add     #4                              ; +1C tmp xw
        to      r7
        ldw     (r1)                            ; r7 = signed base xw
        inc     r1
        inc     r1                              ; +1E tmp dprops
        ldw     (r1)
        sms     (CB_PROJ_ZP_DPROPS), r0

        ; 2. Exact CannonBall olevelobjs.cpp:629 wide-road rule:
        ;    if (xw >= 0 && !(flags & NO_WIDE)) xw += (road_width << 1)
        lms     r2, (CB_PROJ_ZP_RW_HALF)
        moves   r2, r2
        beq     @px_xw_rdy
        nop
        iwt     r1, #CB_SPR_FLAG_NO_WIDE
        from    r5
        and     r1
        bne     @px_xw_rdy
        nop
        moves   r7, r7
        bmi     @px_xw_rdy
        nop
        with    r7
        add     r2
@px_xw_rdy:
        move    r2, r7
        moves   r2, r2
        bpl     @px_xwp
        nop
        ibt     r0, #0
        to      r2
        sub     r2
@px_xwp:
        iwt     r0, #2047
        from    r2
        cmp     r0
        blt     @px_xwc
        nop
        move    r2, r0
@px_xwc:
        cb_lmult r2, r3                         ; r3 = (|xw| * z_x) >> 8
        moves   r7, r7
        bpl     @px_dxs
        nop
        ibt     r0, #0
        to      r3
        sub     r3
@px_dxs:
        ; 3. Lookup same-frame road_cx:
        ;    When ROADY_VALID != 0: read directly from CB_SCR_ROAD*_H[y_bg2 * 2] using
        ;      y_bg2 = (z_half * 7) >> 3 so scenery matches exact road curve X at z_half!
        ;    Else (unit-test fallback): cb_road_screen_cx[ground_y].
        lms     r0, (CB_PROJ_ZP_ROADY_VALID)
        moves   r0, r0
        beq     @px_fb_cx
        nop
        lms     r7, (CB_PROJ_ZP_ZHALF)
        from    r7
        add     r7
        add     r0
        add     r0                              ; z_half * 8
        sub     r7                              ; z_half * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0
        add     r0                              ; y_bg2 * 4 bytes
        lms     r1, (CB_PROJ_ZP_R0_BASE)
        to      r1
        add     r1
        to      r2
        ldw     (r1)                            ; r2 = road*_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      r2
        sub     r2                              ; r2 = 128 - road*_h (exact signed px; skip fallback clamp!)
        bra     @px_cok
        nop

@px_fb_cx:
        lms     r0, (CB_PROJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @px_cfb
        nop
        lms     r1, (CB_PROJ_ZP_GROUND_Y)
        from    r1
        add     r1
        iwt     r2, #CB_ROAD_SCREEN_CX_OFF
        to      r1
        add     r2
        to      r2
        ldw     (r1)
@px_chk_cx:
        iwt     r0, #128
        add     r2
        moves   r0, r0
        bmi     @px_cfb
        nop
        iwt     r1, #513
        cmp     r1
        blt     @px_cok
        nop
@px_cfb:
        lms     r2, (CB_PROJ_ZP_CX_FALLBACK)
@px_cok:
        from    r2
        add     r3
        to      r2
        asr                                     ; r2 = logical_x

        ; 4. Apply 9-mode X anchor & horizontal visibility cull
        from    r8
        to      r1
        add     #CbSpriteCmd::dst_w
        to      r5
        ldw     (r1)                            ; r5 = dst_w
        lms     r0, (CB_PROJ_ZP_DPROPS)
        and     #$03
        ibt     r1, #$01
        cmp     r1
        beq     @px_xl
        nop
        ibt     r1, #$02
        cmp     r1
        beq     @px_xr
        nop
        from    r5
        lsr
        move    r1, r0
        from    r2
        to      r1
        sub     r1
        bra     @px_xa
        nop
@px_xl:
        move    r1, r2
        bra     @px_xa
        nop
@px_xr:
        from    r2
        to      r1
        sub     r5
@px_xa:
        ibt     r0, #127
        from    r1
        cmp     r0
        bge     @px_cull
        nop
        from    r1
        add     r5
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
        from    r8
        to      r2
        add     #CbSpriteCmd::screen_x
        from    r1
        stw     (r2)

        iwt     r0, #CbSpriteCmd::flags
        from    r8
        to      r2
        add     r0
        lms     r0, (CB_PROJ_ZP_FLAGS)
        lms     r3, (CB_PROJ_ZP_FB_VALID)
        moves   r3, r3
        beq     @px_keep_hill
        nop
        and     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_SHADOW)
        bra     @px_set_en
        nop
@px_keep_hill:
        and     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_SHADOW | CB_SPR_FLAG_CLIP_HILL)
@px_set_en:
        iwt     r3, #CB_SPR_FLAG_ENABLED
        or      r3
        ; Distant horizon palms/grandstands (z_x < 56 -> z_half < 70) use 1-row/pair fast blit;
        ; keeps Start Banner/Towers (z_x=64), Near Palms, and ALL Crowds at 100% crisp 176-line res!
        ibt     r3, #56
        from    r6
        cmp     r3
        bge     @px_fl_st
        nop
        or      #CB_SPR_FLAG_FAST_2Y
@px_fl_st:
        stw     (r2)

        ; Compact entry from r8 -> r9 if any earlier entry was culled (r8 != r9)
        from    r8
        cmp     r9
        beq     @px_adv_out
        nop
        move    r1, r8
        move    r2, r9
        ibt     r12, #14                        ; copy 14 words (+00..+1A)
        move    r13, r15
        ldw     (r1)
        stw     (r2)
        inc     r1
        inc     r1
        inc     r2
        loop
        inc     r2

@px_adv_out:
        ibt     r0, #15
        with    r9
        add     r0
        inc     r9
        with    r9
        add     r0
        inc     r9                              ; r9 += 32
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        inc     r0
        sms     (CB_PROJ_ZP_OUT_CNT), r0

@px_next:
        ibt     r0, #15
        with    r8
        add     r0
        inc     r8
        with    r8
        add     r0
        inc     r8                              ; r8 += 32
        dec     r11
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
; ==============================================================================
.align 16
cb_proj_uv_cache_start:
.export cb_proj_uv_cache_start

function _cb_proj_loop_uv
        ibt     r0, #CB_GSU_PBR
        romb
        iwt     r7, #.loword(reciprocal_table)
        ibt     r5, #15

        cache
        move    r13, r15
@uv_loop:
        from    r8
        to      r1
        add     #CbSpriteCmd::dst_w
        to      r2
        ldw     (r1)
        inc     r1
        inc     r1
        to      r3
        ldw     (r1)

        with    r1
        add     #6
        to      r9
        ldw     (r1)                            ; r9 = src_w (+10)
        inc     r1
        inc     r1

        from    r2
        add     r2
        to      r14
        add     r7
        to      r6
        getb
        inc     r14
        with    r6
        getbh
        cb_lmult r9, r2
        moves   r2, r2
        bne     @uv_u_ok
        nop
        ibt     r2, #1
@uv_u_ok:
        to      r9
        ldw     (r1)                            ; r9 = src_h (+12)
        inc     r1
        inc     r1
        from    r2
        stw     (r1)                            ; +14 u_step
        inc     r1
        inc     r1

        from    r3
        add     r3
        to      r14
        add     r7
        to      r6
        getb
        inc     r14
        with    r6
        getbh
        cb_lmult r9, r2
        moves   r2, r2
        bne     @uv_v_ok
        nop
        ibt     r2, #1
@uv_v_ok:
        from    r2
        stw     (r1)                            ; +16 v_step

        ; Mark CB_SPR_FLAG_PRECLIPPED ($0010) in flags (+18) when sprite is 100% unclipped
        ; (0 <= sx, sx+dw <= 128, 24 <= sy, sy+dh <= clip_bot, no SHADOW/CLIP_HILL)!
        inc     r1
        inc     r1
        to      r9
        ldw     (r1)                            ; r9 = flags (+18)
        from    r9
        and     #(CB_SPR_FLAG_SHADOW | CB_SPR_FLAG_CLIP_HILL)
        bne     @uv_next
        nop
        inc     r1
        inc     r1
        to      r6
        ldw     (r1)                            ; r6 = clip_bottom (+1A)
        from    r8
        to      r4
        add     #CbSpriteCmd::screen_x
        to      r2
        ldw     (r4)                            ; r2 = screen_x
        moves   r2, r2
        bmi     @uv_next
        nop
        inc     r4
        inc     r4
        to      r3
        ldw     (r4)                            ; r3 = screen_y
        ibt     r0, #24
        from    r3
        cmp     r0
        blt     @uv_next
        nop
        inc     r4
        inc     r4
        ldw     (r4)                            ; r0 = dst_w
        add     r2                              ; r0 = screen_x + dst_w
        iwt     r2, #(CB_LOGICAL_W + 1)
        cmp     r2
        bge     @uv_next
        nop
        inc     r4
        inc     r4
        ldw     (r4)                            ; r0 = dst_h
        add     r3                              ; r0 = screen_y + dst_h
        dec     r0
        cmp     r6                              ; screen_y + dst_h - 1 < clip_bottom -> <= clip_bottom!
        bge     @uv_next
        nop
        ; All 4 bounds unclipped -> set CB_SPR_FLAG_PRECLIPPED ($0010) in +18!
        dec     r1
        dec     r1
        iwt     r0, #CB_SPR_FLAG_PRECLIPPED
        or      r9
        stw     (r1)

@uv_next:
        with    r8
        add     r5
        inc     r8
        with    r8
        add     r5
        loop
        inc     r8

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
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_project_world
        ibt     r0, #$00
        ramb

        sm      (CB_SRAM_COLL_LIST_OFF), r0

        ; 1. Resolve fresh same-frame horizon_y & crest feedback -> $70:B290
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @pw_out1
        nop
        lm      r2, (CB_SRAM_OUT0_OFF + CB_OUT_HORIZON_Y_OFF)
        bra     @pw_chk_horz
        nop
@pw_out1:
        lm      r2, (CB_SRAM_OUT1_OFF + CB_OUT_HORIZON_Y_OFF)
@pw_chk_horz:
        iwt     r1, #32
        from    r2
        cmp     r1
        blt     @pw_horz_fb
        nop
        iwt     r1, #(CB_SCREEN_H - 15)
        from    r2
        cmp     r1
        blt     @pw_horz_ok
        nop
@pw_horz_fb:
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_y)
        iwt     r1, #32
        from    r2
        cmp     r1
        blt     @pw_horz_def
        nop
        iwt     r1, #(CB_SCREEN_H - 15)
        from    r2
        cmp     r1
        blt     @pw_horz_ok
        nop
@pw_horz_def:
        iwt     r2, #104
@pw_horz_ok:
        sms     (CB_PROJ_ZP_HORIZON_Y), r2
        iwt     r0, #(CB_SCREEN_H - 1)
        sub     r2
        sms     (CB_PROJ_ZP_ROAD_SPAN), r0

        ibt     r0, #0
        sms     (CB_PROJ_ZP_CREST_ROW), r0
        sms     (CB_PROJ_ZP_FB_VALID), r0
        sms     (CB_PROJ_ZP_CREST_TOP), r2

        iwt     r3, #48
        iwt     r1, #(CB_ROAD_SCAN_ROWS_OFF + 48)
        iwt     r4, #CB_SCREEN_H
        iwt     r5, #$00FF
@pw_scan_crest:
        to      r0
        ldb     (r1)
        cmp     r5
        bne     @pw_found_crest
        nop
        inc     r1
        inc     r3
        from    r3
        cmp     r4
        blt     @pw_scan_crest
        nop
        bra     @pw_export_crest
        nop
@pw_found_crest:
        sms     (CB_PROJ_ZP_CREST_ROW), r0
        sms     (CB_PROJ_ZP_CREST_TOP), r3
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
        iwt     r1, #CB_SCR_CACHE_MAGIC_VAL
        cmp     r1
        bne     @pw_ry_done
        nop
        ibt     r0, #1
        sms     (CB_PROJ_ZP_ROADY_VALID), r0
        iwt     r2, #CB_SCR_ROAD0_H
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        ibt     r1, #CB_ROAD_R1
        cmp     r1
        beq     @pw_r0_use_r1
        nop
        ibt     r1, #CB_ROAD_R1_SPLIT
        cmp     r1
        bne     @pw_r0_st
        nop
@pw_r0_use_r1:
        iwt     r2, #CB_SCR_ROAD1_H
@pw_r0_st:
        sms     (CB_PROJ_ZP_R0_BASE), r2
@pw_ry_done:

        ; 2. Validate raw_scenery_cnt (0..CB_MAX_RAW_SCENERY)
        lm      r7, (CB_SRAM_DESC_OFF + CannonballSceneDesc::raw_scenery_cnt)
        moves   r7, r7
        bmi     @pw_early_ret
        nop
        beq     @pw_early_ret
        nop
        iwt     r1, #CB_MAX_RAW_SCENERY
        from    r7
        cmp     r1
        blt     @pw_cnt_ok
        nop
        move    r7, r1
@pw_cnt_ok:
        sms     (CB_PROJ_ZP_REM), r7

        ; 3. Initialize append cursor from CannonballSceneDesc::sprite_count
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count)
        moves   r2, r2
        bpl     @pw_sc_nonneg
        nop
        ibt     r2, #0
@pw_sc_nonneg:
        iwt     r1, #CB_MAX_SPRITES
        from    r2
        cmp     r1
        blt     @pw_sc_ok
        nop
@pw_early_ret:
        return
@pw_sc_ok:
        ; Clamp Pass 2a scan count <= CB_MAX_SPRITES - start_cnt so _cb_proj_loop_y never overflows queue!
        from    r1
        sub     r2                              ; r0 = free_slots = CB_MAX_SPRITES - start_cnt
        lms     r3, (CB_PROJ_ZP_REM)
        from    r3
        cmp     r0
        blt     @pw_rem_cap_ok
        nop
        sms     (CB_PROJ_ZP_REM), r0
@pw_rem_cap_ok:
        sms     (CB_PROJ_ZP_START_CNT), r2
        sms     (CB_PROJ_ZP_OUT_CNT), r2
        from    r2
        add     r2
        add     r0
        add     r0
        add     r0
        add     r0
        iwt     r1, #CB_SRAM_QUEUE_OFF
        add     r1
        sms     (CB_PROJ_ZP_START_PTR), r0
        sms     (CB_PROJ_ZP_OUT_PTR), r0

        ; 4. Compute cx_fallback = 128 - ((car_x + road_width) >> 2) and rw_twice = road_width << 1
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        with    r1
        add     r0
        with    r1
        asr
        with    r1
        asr
        iwt     r0, #128
        sub     r1
        sms     (CB_PROJ_ZP_CX_FALLBACK), r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_width)
        add     r0                              ; road_width << 1 (olevelobjs.cpp:631)
        sms     (CB_PROJ_ZP_RW_HALF), r0

        ; 5. Pass 1: In-place Z-advance, active-slot compaction ($70:B2E0) & collision collector ($70:B280)
        iwt     r8, #CB_SRAM_RAW_SCENERY_OFF
        lms     r12, (CB_PROJ_ZP_REM)
        lm      r6, (CB_SRAM_DESC_OFF + CannonballSceneDesc::scenery_z_speed)
        call    _cb_proj_advance_z

        ; 6. Pass 2a: 512B-cached Bank-$6F fetch & vertical/hill projection ONLY on active slots!
        lms     r0, (CB_PROJ_ZP_ACT_CNT)
        moves   r0, r0
        beq     @pw_commit
        nop
        sms     (CB_PROJ_ZP_REM), r0
        call    _cb_proj_loop_y

        ; 7. Pass 2b: 512B-cached perspective X & horizontal compaction
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        lms     r1, (CB_PROJ_ZP_START_CNT)
        cmp     r1
        beq     @pw_commit
        nop
        blt     @pw_commit
        nop
        call    _cb_proj_loop_x

        ; 8. Pass 3: 512B-cached Bank-$03 reciprocal u_step/v_step for surviving sprites
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        lms     r1, (CB_PROJ_ZP_START_CNT)
        to      r12
        sub     r1
        moves   r12, r12
        beq     @pw_commit
        nop
        bmi     @pw_commit
        nop
        lms     r8, (CB_PROJ_ZP_START_PTR)
        call    _cb_proj_loop_uv

@pw_commit:
        lms     r0, (CB_PROJ_ZP_OUT_CNT)
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::sprite_count), r0
        return
endfunction

.endif ; __CB_SPRITE_PROJ_I__
