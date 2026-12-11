; ==============================================================================
; cb_obj_proj.i — 512B-Cached FX3 Traffic Vehicle Projection, Sort & Arena Pack
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with RAMBR = $70 (0 spills under --Werror).
;
; Invoked in Pass 1 right AFTER cb_road_render_frame and BEFORE cb_sprite_ot_build
; so same-frame cb_road_screen_cx ($70:C000), clip_y ($70:1C00), and road1_h
; ($70:D000) are 100% fresh with zero 1-frame lag, AND Pass 1 cb_sprite_ot
; immediately sees CannonballSceneDesc::obj_veh_count and $70:F000 CbObjVehicleCmd
; for conditional BG1 silhouette punches.
;
; Pipeline (every hot loop strictly <= 450 bytes -> 100% FX3 512B cache hit!):
;   Pass 1a (_cb_oprj_pass_y, ROMBR=$6F set ONCE):
;     - Reads raw_cnt (0..8) CbRawTraffic entries at $70:F100.
;     - Fetches CbSpriteDesc (rom_bank, rom_addr, width, height) from Bank $6F.
;     - Computes dst_h = clamp((src_h * z_half) >> 8, 8, 40),
;                z_x   = ((z_half * 205) + 128) >> 8 (0.80x 4:5 SNES aspect),
;                dst_w = clamp((src_w * z_x) >> 8, 8, 64),
;                ground_y = min(175, horizon_y + ((road_span * z_half) >> 8)),
;                hill-crest occlusion via crest_row & live clip_y[ground_y],
;                vis_h = min(dst_h, clip_bot - screen_y).
;     - Culls vertically (ground_y < 25, sy < 0, sy >= clip_bot, vis_h <= 0).
;   Pass 1b (_cb_oprj_pass_x_uv, ROMBR=$03 set ONCE):
;     - Computes signed dx = (xw * z_x) >> 8, resolves live road_cx[ground_y]
;       (or Road 1 split anchor 128 - (road1_h[y_bg2*2] >> 1) when road_side==1),
;       and native screen_x = road_cx + dx - (dst_w >> 1).
;     - Culls horizontally (sx >= 256 or sx + dst_w <= 0) and compacts in-place.
;     - Computes Q8.8 u_step = (src_w << 8) / dst_w and v_step = (src_h << 8) / dst_h
;       (using UNCLIPPED dst_h!) via Bank $03 reciprocal_table + cb_lmult.
;   Pass 2a (_cb_oprj_sort):
;     - Nearest-first insertion sort (ascending z_bucket = 255 - z_half, <= 8 cars).
;   Pass 2b (_cb_oprj_pack):
;     - Zero-fragmentation 5-row x 16-col (80-tile) OBJ arena bitmap allocator.
;     - Emits packed CbObjVehicleCmd ($70:F000), sorted CbObjOamOut ($70:F200),
;       and updates CannonballSceneDesc::obj_veh_count & obj_tile_rows.
; ==============================================================================

.ifndef ::__CB_OBJ_PROJ_I__
::__CB_OBJ_PROJ_I__ = 1

.ifndef ::__CB_ABI_DEFINED__
.include "../../include/cb_abi.i"
.endif
.ifndef ::__GSU_RECIP_DEFINED__
.include "../gsu_maths/gsu_recip.i"
.endif

.import cb_sprite_desc_table

; Road feedback tables populated in Bank $70 by cb_road_render_frame
.ifndef CB_ROAD_SCREEN_CX_OFF
CB_ROAD_SCREEN_CX_OFF   = $C000         ; 176 signed words: Road 0/active center X
.endif
.ifndef CB_ROAD_SCAN_ROWS_OFF
CB_ROAD_SCAN_ROWS_OFF   = $C180         ; 176 bytes: road_row (0..255) or $FF sky
.endif
.ifndef CB_SCR_Y_CACHE_MAGIC
CB_SCR_Y_CACHE_MAGIC    = $C552         ; $CB77 when CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y are valid
.endif
.ifndef CB_SCR_CACHE_MAGIC_VAL
CB_SCR_CACHE_MAGIC_VAL  = $CB77
.endif
.ifndef CB_ROAD_Z_CLIP_Y
CB_ROAD_Z_CLIP_Y        = $C600         ; 256 bytes: per-z_half hill-crest clip ceiling (0..176)
.endif
.ifndef CB_SCR_ROAD0_H
CB_SCR_ROAD0_H          = $CC00         ; 512 signed words: Road 0 horizontal offsets
.endif
.ifndef CB_SCR_ROAD1_H
CB_SCR_ROAD1_H          = $D000         ; 512 signed words: Road 1 horizontal offsets
.endif
.ifndef CB_SCR_ROAD_Y
CB_SCR_ROAD_Y           = $D400         ; 512 signed words: Road elevation Y (Q12.4)
.endif

; Temporary candidate buffer & sort/arena state in unused Bank $70 tail ($F300..$F41F)
CB_OPRJ_CANDS_OFF       = $F300         ; 8 x 32 B = 256 B ($F300..$F3FF)
CB_OPRJ_ORDER_OFF       = $F400         ; 8 x  2 B =  16 B ($F400..$F40F)
CB_OPRJ_ARENA_OFF       = $F410         ; 5 x  2 B =  10 B ($F410..$F419)

; 32-byte internal candidate struct field offsets (all word-aligned)
CB_OC_ZBUCK             = $00           ; 255 - z_half (0=nearest..255=farthest)
CB_OC_SX                = $02           ; Signed native screen X
CB_OC_SY                = $04           ; Signed screen Y (0..175)
CB_OC_DST_W             = $06           ; Scaled native width (8..64)
CB_OC_VIS_H             = $08           ; Hill-clipped visible height (1..40)
CB_OC_DST_H             = $0A           ; Unclipped scaled height (8..40, for v_step)
CB_OC_SBANK             = $0C           ; Source ROM bank ($48..$6E)
CB_OC_SADDR             = $0E           ; Source ROM offset
CB_OC_SW                = $10           ; Source texel width
CB_OC_SH                = $12           ; Source texel height
CB_OC_USTEP             = $14           ; Q8.8 u_step (temporarily z_x in Pass 1a->1b)
CB_OC_VSTEP             = $16           ; Q8.8 v_step (temporarily ground_y in Pass 1a->1b)
CB_OC_FLAGS             = $18           ; CB_SPR_FLAG_* | CB_SPR_FLAG_ENABLED
CB_OC_PAL_IDX           = $1A           ; Passthrough cb_obj_vehicle_pals index
CB_OC_VTYPE             = $1C           ; Passthrough vehicle class (0..5)
CB_OC_RAWPTR            = $1E           ; Temp ptr to CbRawTraffic in Pass 1a->1b

; Ephemeral Bank $70 ZP scratch ($70:0040..$70:0076, word-aligned)
CB_OPRJ_ZP_RAW_CNT      = $0040
CB_OPRJ_ZP_CAND_CNT     = $0042
CB_OPRJ_ZP_CAND_PTR     = $0044
CB_OPRJ_ZP_HORIZON_Y    = $0046
CB_OPRJ_ZP_ROAD_SPAN    = $0048
CB_OPRJ_ZP_CREST_TOP    = $004A
CB_OPRJ_ZP_CREST_ROW    = $004C
CB_OPRJ_ZP_FB_VALID     = $004E
CB_OPRJ_ZP_CX_FALLBACK  = $0050
CB_OPRJ_ZP_SRC_BANK     = $0052
CB_OPRJ_ZP_SRC_ADDR     = $0054
CB_OPRJ_ZP_SRC_W        = $0056
CB_OPRJ_ZP_SRC_H        = $0058
CB_OPRJ_ZP_DST_W        = $005A
CB_OPRJ_ZP_DST_H        = $005C
CB_OPRJ_ZP_ZHALF        = $005E
CB_OPRJ_ZP_ZX           = $0060
CB_OPRJ_ZP_GROUND_Y     = $0062
CB_OPRJ_ZP_OUT_CNT      = $0064
CB_OPRJ_ZP_USED_ROWS    = $0066
CB_OPRJ_ZP_CMD_PTR      = $0068
CB_OPRJ_ZP_OAM_PTR      = $006A
CB_OPRJ_ZP_TW           = $006C
CB_OPRJ_ZP_TH           = $006E
CB_OPRJ_ZP_WMASK        = $0070
CB_OPRJ_ZP_REM          = $0072
CB_OPRJ_ZP_TMP          = $0074
CB_OPRJ_ZP_ROADY_VALID  = $0076         ; 1 when live CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y valid
CB_OPRJ_ZP_R0_BASE      = $0078         ; CB_SCR_ROAD0_H (or ROAD1_H if road_ctrl in {2,8})

.segment "GSUCODE"

; ==============================================================================
; Pass 1a: 512B-Cached Bank-$6F Fetch + Native Scale + Vertical/Hill Clip & Cull
; ==============================================================================
.align 16
cb_oprj_y_cache_start:
.export cb_oprj_y_cache_start

function _cb_oprj_pass_y
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        iwt     r11, #.loword(cb_sprite_desc_table)
        iwt     r8, #CB_SRAM_RAW_TRAFFIC_OFF
        iwt     r0, #CB_OPRJ_CANDS_OFF
        sms     (CB_OPRJ_ZP_CAND_PTR), r0
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0
        lms     r0, (CB_OPRJ_ZP_RAW_CNT)
        sms     (CB_OPRJ_ZP_REM), r0

        cache
_cb_oprj_y_loop:
        ; 1. Check active depth: 4 <= z_half <= 255
        from    r8
        to      r1
        add     #CbRawTraffic::z_half
        to      r6
        ldw     (r1)                            ; r6 = z_half
        ibt     r0, #4
        from    r6
        cmp     r0
        blt     @oy_skip_jmp
        nop
        from    r6
        hib
        bne     @oy_skip_jmp
        nop
        sms     (CB_OPRJ_ZP_ZHALF), r6

        ; 2. Fetch CbSpriteDesc from Bank $6F (ROMBR already $6F!)
        to      r2
        ldw     (r8)                            ; desc_id
        moves   r2, r2
        bpl     @oy_did_ok
        nop
        ibt     r2, #0
@oy_did_ok:
        from    r2
        add     r2
        add     r0
        add     r0
        add     r0                              ; desc_id * 16
        to      r14
        add     r11

        to      r2
        getb
        inc     r14
        with    r2
        getbh
        inc     r14
        sms     (CB_OPRJ_ZP_SRC_BANK), r2

        to      r3
        getb
        inc     r14
        with    r3
        getbh
        inc     r14
        sms     (CB_OPRJ_ZP_SRC_ADDR), r3

        to      r5
        getb
        inc     r14
        with    r5
        getbh
        inc     r14
        moves   r5, r5
        bmi     @oy_skip_jmp
        nop
        beq     @oy_skip_jmp
        nop
        sms     (CB_OPRJ_ZP_SRC_W), r5

        to      r7
        getb
        inc     r14
        with    r7
        getbh
        moves   r7, r7
        bmi     @oy_skip_jmp
        nop
        bne     @oy_sh_ok
        nop
@oy_skip_jmp:
        iwt     r15, #_cb_oprj_y_next
        nop
@oy_sh_ok:
        sms     (CB_OPRJ_ZP_SRC_H), r7

        ; 3. Exact CannonBall OTraffic::set_zoom_lookup (otraffic.cpp:531-564) at 0.80x SNES:
        ;    rp = min(127, (z_half >> 1) + 4)
        ;    vtype 0 (Truck, zlk=6): zoom = rp * 2
        ;    vtype 5 (Sedan, zlk=8): zoom = rp * 1
        ;    vtype 1..4 (Cars, zlk=4): zoom = rp + (rp >> 1)
        ;    scale_q8 = (zoom * 410) >> 8  (= (zoom / 128) * 0.8008 * 256)
        from    r6
        lsr
        to      r2
        add     #4                              ; r2 = rp (6..131)
        iwt     r0, #127
        from    r2
        cmp     r0
        blt     @oy_rp_ok
        nop
        move    r2, r0
@oy_rp_ok:
        from    r8
        to      r1
        add     #CbRawTraffic::veh_type
        ldw     (r1)                            ; r0 = veh_type (0..5)
        moves   r0, r0
        beq     @oy_vt_truck
        nop
        ibt     r1, #5
        cmp     r1
        beq     @oy_zoom_ok                     ; veh_type == 5 (zlk=8): 1.00x
        nop
        from    r2
        lsr
        with    r2
        add     r0                              ; veh_type 1..4 (zlk=4): 1.50x
        bra     @oy_zoom_ok
        nop
@oy_vt_truck:
        with    r2
        add     r2                              ; veh_type == 0 (zlk=6): 2.00x
@oy_zoom_ok:
        ; scale_q8 (r6) = (zoom * 410) >> 8
        iwt     r6, #410
        cb_lmult r2, r6                         ; r6 = scale_q8 (6..406)

        ; dst_h (r7) = (src_h * scale_q8) >> 8, dst_w (r5) = (src_w * scale_q8) >> 8
        cb_lmult r7, r7                         ; r7 = dst_h
        cb_lmult r5, r5                         ; r5 = dst_w

        ; Min floor = 2 px (smooth tiny distant cars, no 8x8 horizon bloat!)
        ibt     r0, #2
        from    r7
        cmp     r0
        bge     @oy_dh_min_ok
        nop
        move    r7, r0
@oy_dh_min_ok:
        from    r5
        cmp     r0
        bge     @oy_dw_min_ok
        nop
        move    r5, r0
@oy_dw_min_ok:
        ; Max cap for 5-row (128x40) OBJ arena:
        ;   dst_h > 40 (close Box Truck): cap dst_h = 40 and dst_w <= 48 (preserve boxy aspect!)
        ;   dst_h <= 40 (all cars):       cap dst_w <= 64
        ibt     r0, #41
        from    r7
        cmp     r0
        blt     @oy_cap_car
        nop
        ibt     r7, #40                         ; dst_h = 40
        ibt     r0, #48
        bra     @oy_cap_w
        nop
@oy_cap_car:
        ibt     r0, #64
@oy_cap_w:
        from    r5
        cmp     r0
        blt     @oy_dw_max_ok
        nop
        move    r5, r0
@oy_dw_max_ok:
        sms     (CB_OPRJ_ZP_DST_H), r7
        sms     (CB_OPRJ_ZP_DST_W), r5

        ; 4. Lane spacing scale z_x = ((z_half * 205) + 128) >> 8 (0.80x road width for dx)
        lms     r2, (CB_OPRJ_ZP_ZHALF)
        iwt     r6, #205
        from    r2
        lmult                                   ; r4 = z_half * 205
        iwt     r0, #128
        add     r4
        to      r6
        hib                                     ; r6 = z_x (0..204)
        sms     (CB_OPRJ_ZP_ZX), r6

        ; 5. Exact hill-curved ground_y & hill-crest occlusion clip_bot (otraffic.cpp:452):
        ;    Live road (ROADY_VALID != 0):
        ;      ground_y = CB_SCREEN_H - (CB_SCR_ROAD_Y[z_half * 2] >> 4)
        ;      clip_bot = CB_ROAD_Z_CLIP_Y[z_half] (176 on visible road, crest_y behind hills!)
        ;    Unit-test fallback (ROADY_VALID == 0): cold helper outside 512B cache!
        move    r6, r2                          ; r6 = z_half
        iwt     r9, #CB_SCREEN_H                ; r9 = clip_bot = 176
        lms     r0, (CB_OPRJ_ZP_ROADY_VALID)
        moves   r0, r0
        bne     @oy_live_gy
        nop
        iwt     r15, #_cb_oprj_lin_gy_cold
        nop
@oy_live_gy:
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
        iwt     r1, #CB_ROAD_Z_CLIP_Y
        from    r6
        to      r1
        add     r1
        to      r9
        ldb     (r1)                            ; r9 = z_clip_y[z_half] (0..176)

_cb_oprj_calc_sy:
        ; Vertical culls: ground_y < 25, sy = ground_y - dst_h < 0, sy >= clip_bot, vis_h <= 0
        ibt     r0, #25
        from    r2
        cmp     r0
        blt     @oy_skip2
        nop
        from    r2
        to      r3
        sub     r7                              ; r3 = screen_y = ground_y - dst_h
        moves   r3, r3
        bmi     @oy_skip2
        nop
        from    r3
        cmp     r9
        bge     @oy_skip2
        nop

        ; vis_h (r5) = min(dst_h, clip_bot - screen_y)
        from    r9
        to      r5
        sub     r3                              ; r5 = clip_bot - screen_y
        from    r5
        cmp     r7
        blt     @oy_vh_ok
        nop
        move    r5, r7
@oy_vh_ok:
        moves   r5, r5
        bmi     @oy_skip2
        nop
        bne     @oy_emit
        nop
@oy_skip2:
        bra     _cb_oprj_y_next
        nop

@oy_emit:

        ; 7. Emit candidate at CB_OPRJ_ZP_CAND_PTR (stashing z_x, ground_y, raw_ptr for Pass 1b)
        lms     r1, (CB_OPRJ_ZP_CAND_PTR)
        iwt     r0, #255
        sub     r6                              ; r0 = z_bucket = 255 - z_half
        stw     (r1)                            ; +00 z_bucket
        with    r1
        add     #4                              ; skip +02 sx -> +04 sy
        from    r3
        stw     (r1)                            ; +04 sy
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_DST_W)
        stw     (r1)                            ; +06 dst_w
        inc     r1
        inc     r1
        from    r5
        stw     (r1)                            ; +08 vis_h
        inc     r1
        inc     r1
        from    r7
        stw     (r1)                            ; +0A dst_h (unclipped!)
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_SRC_BANK)
        stw     (r1)                            ; +0C src_bank
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_SRC_ADDR)
        stw     (r1)                            ; +0E src_addr
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_SRC_W)
        stw     (r1)                            ; +10 src_w
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_SRC_H)
        stw     (r1)                            ; +12 src_h
        inc     r1
        inc     r1
        lms     r0, (CB_OPRJ_ZP_ZX)
        stw     (r1)                            ; +14 tmp z_x
        inc     r1
        inc     r1
        from    r2
        stw     (r1)                            ; +16 tmp ground_y
        inc     r1
        inc     r1
        from    r8
        to      r2
        add     #CbRawTraffic::flags
        ldw     (r2)
        iwt     r3, #CB_SPR_FLAG_ENABLED
        or      r3
        stw     (r1)                            ; +18 flags
        inc     r1
        inc     r1
        inc     r2
        inc     r2
        ldw     (r2)
        stw     (r1)                            ; +1A pal_idx
        inc     r1
        inc     r1
        inc     r2
        inc     r2
        ldw     (r2)
        stw     (r1)                            ; +1C veh_type
        inc     r1
        inc     r1
        from    r8
        stw     (r1)                            ; +1E tmp raw_ptr
        inc     r1
        inc     r1
        sms     (CB_OPRJ_ZP_CAND_PTR), r1

        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        inc     r0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

_cb_oprj_y_next:
        ibt     r0, #15
        with    r8
        add     r0
        inc     r8                              ; r8 += 16 (sizeof CbRawTraffic)
        lms     r0, (CB_OPRJ_ZP_REM)
        dec     r0
        sms     (CB_OPRJ_ZP_REM), r0
        beq     @oy_done
        nop
        iwt     r15, #_cb_oprj_y_loop
        nop

@oy_done:
        return

cb_oprj_y_cache_end:
.export cb_oprj_y_cache_end

; Cold unit-test fallback (ROADY_VALID == 0): linear horizon_y + clip_y[ground_y]
_cb_oprj_lin_gy_cold:
        lms     r0, (CB_OPRJ_ZP_ROAD_SPAN)
        lmult                                   ; r4 = road_span * z_half
        from    r4
        hib
        lms     r1, (CB_OPRJ_ZP_HORIZON_Y)
        to      r2
        add     r1                              ; r2 = ground_y
        from    r2
        cmp     r9
        blt     @oy_gy_ok
        nop
        from    r9
        to      r2
        sub     #1
@oy_gy_ok:
        lms     r0, (CB_OPRJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @oy_lin_ret
        nop
        iwt     r0, #CB_SRAM_CLIP_Y_OFF
        from    r2
        to      r1
        add     r0
        to      r1
        ldb     (r1)                            ; r1 = clip_y[ground_y]
        moves   r1, r1
        beq     @oy_lin_ret
        nop
        from    r1
        cmp     r9
        bge     @oy_lin_ret
        nop
        move    r9, r1                          ; clip_bot = min(clip_bot, clip_y[ground_y])
@oy_lin_ret:
        iwt     r15, #_cb_oprj_calc_sy
        nop
endfunction

; ==============================================================================
; Pass 1b: 512B-Cached Perspective X (Road 0 / Road 1 Split), Cull, Compaction
;          & Bank-$03 Reciprocal Q8.8 u_step / v_step
; ==============================================================================
.align 16
cb_oprj_x_cache_start:
.export cb_oprj_x_cache_start

function _cb_oprj_pass_x_uv
        ibt     r0, #CB_GSU_PBR
        romb
        iwt     r8, #CB_OPRJ_CANDS_OFF          ; r8 = read ptr
        move    r9, r8                          ; r9 = write ptr (in-place compaction)
        lms     r11, (CB_OPRJ_ZP_CAND_CNT)      ; r11 = remaining candidates (>= 1)
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

        cache
@ox_loop:
        ; 1. Load stashed z_x (+14), ground_y (+16), raw_ptr (+1E)
        ibt     r0, #CB_OC_USTEP
        from    r8
        to      r1
        add     r0
        to      r6
        ldw     (r1)                            ; r6 = z_x
        inc     r1
        inc     r1
        to      r5
        ldw     (r1)                            ; r5 = ground_y
        with    r1
        add     #8                              ; +1E raw_ptr
        to      r2
        ldw     (r1)                            ; r2 = raw_ptr (CbRawTraffic*)

        ; Load xw (+02) -> r7, road_side (+0C) -> ZP_TMP
        inc     r2
        inc     r2
        to      r7
        ldw     (r2)                            ; r7 = signed xw
        with    r2
        add     #10                             ; +0C road_side
        ldw     (r2)
        sms     (CB_OPRJ_ZP_TMP), r0            ; road_side (0 or 1)

        ; 2. Signed dx = (xw * z_x) >> 8 via |xw| clamped <= 2047 + cb_lmult
        move    r2, r7
        moves   r2, r2
        bpl     @ox_xwp
        nop
        ibt     r0, #0
        to      r2
        sub     r2
@ox_xwp:
        iwt     r0, #2047
        from    r2
        cmp     r0
        blt     @ox_xwc
        nop
        move    r2, r0
@ox_xwc:
        cb_lmult r2, r3                         ; r3 = (|xw| * z_x) >> 8
        moves   r7, r7
        bpl     @ox_dxs
        nop
        ibt     r0, #0
        to      r3
        sub     r3
@ox_dxs:

        ; 3. Resolve live road_cx:
        ;    When ROADY_VALID != 0: look up directly by z_half = 255 - z_bucket via
        ;      y_bg2 = (z_half * 7) >> 3 -> 128 - (ROAD_H[y_bg2 * 2] >> 1),
        ;      tracking the exact distant road curve even behind hill crests!
        ;    Else (unit-test fallback): CB_ROAD_SCREEN_CX_OFF[ground_y] / road1_h.
        lms     r0, (CB_OPRJ_ZP_ROADY_VALID)
        moves   r0, r0
        beq     @ox_fb_cx
        nop
        to      r1
        ldw     (r8)                            ; r1 = z_bucket = 255 - z_half
        iwt     r0, #255
        to      r7
        sub     r1                              ; r7 = z_half (0..255)
        lms     r0, (CB_OPRJ_ZP_TMP)            ; road_side (0 or 1)
        moves   r0, r0
        bne     @ox_r1_z
        nop
        lms     r1, (CB_OPRJ_ZP_R0_BASE)        ; CB_SCR_ROAD0_H (or ROAD1_H)
        bra     @ox_z_lookup
        nop
@ox_r1_z:
        iwt     r1, #CB_SCR_ROAD1_H
@ox_z_lookup:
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
        to      r1
        add     r1
        to      r2
        ldw     (r1)                            ; r2 = road*_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      r2
        sub     r2                              ; r2 = 128 - road*_h (exact signed px; skip fallback clamp!)
        bra     @ox_cok
        nop

@ox_fb_cx:
        lms     r0, (CB_OPRJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @ox_cfb
        nop
        lms     r0, (CB_OPRJ_ZP_TMP)
        moves   r0, r0
        bne     @ox_road1
        nop
        ; Road 0 / active highway centerline
        from    r5
        add     r5                              ; ground_y * 2
        iwt     r1, #CB_ROAD_SCREEN_CX_OFF
        to      r1
        add     r1
        to      r2
        ldw     (r1)
        bra     @ox_chk_cx
        nop

@ox_road1:
        ; Road 1 RHS split anchor via cb_road_scan_rows[ground_y] -> road1_h[y_bg2 * 2]
        iwt     r1, #CB_ROAD_SCAN_ROWS_OFF
        from    r5
        to      r1
        add     r1
        to      r7
        ldb     (r1)                            ; r7 = scan_row (0..255) or $FF sky
        iwt     r0, #$00FF
        from    r7
        cmp     r0
        bne     @ox_r1_row
        nop
        ibt     r7, #0
@ox_r1_row:
        from    r7
        add     r7
        add     r0
        add     r0                              ; row * 8
        sub     r7                              ; row * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0
        add     r0                              ; y_bg2 * 4 bytes
        iwt     r1, #CB_SCR_ROAD1_H
        to      r1
        add     r1
        to      r2
        ldw     (r1)                            ; r2 = road1_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      r2
        sub     r2                              ; r2 = r1_cx = 128 - r1_h

@ox_chk_cx:
        iwt     r0, #128
        add     r2
        moves   r0, r0
        bmi     @ox_cfb
        nop
        iwt     r1, #513
        cmp     r1
        blt     @ox_cok
        nop
@ox_cfb:
        lms     r2, (CB_OPRJ_ZP_CX_FALLBACK)
@ox_cok:

        ; 4. Native screen_x = road_cx + dx - (dst_w >> 1) & horizontal cull
        from    r8
        to      r1
        add     #CB_OC_DST_W
        to      r5
        ldw     (r1)                            ; r5 = dst_w (8..64)
        from    r5
        lsr                                     ; r0 = dst_w >> 1
        move    r7, r0
        from    r2
        add     r3                              ; road_cx + dx
        to      r2
        sub     r7                              ; r2 = screen_x (signed)

        iwt     r0, #256
        from    r2
        cmp     r0
        bge     @ox_skip
        nop
        from    r2
        add     r5                              ; screen_x + dst_w
        moves   r0, r0
        bmi     @ox_skip
        nop
        bne     @ox_vis_ok
        nop
@ox_skip:
        iwt     r15, #@ox_next
        nop
@ox_vis_ok:

        ; Commit screen_x (+02)
        from    r8
        to      r1
        add     #CB_OC_SX
        from    r2
        stw     (r1)

        ; 5. Compute Q8.8 u_step = (src_w << 8) / dst_w & v_step = (src_h << 8) / unclipped_dst_h
        ;    (ROMBR is already CB_GSU_PBR = $03!)
        iwt     r7, #.loword(reciprocal_table)
        from    r8
        to      r1
        add     #CB_OC_DST_H
        to      r3
        ldw     (r1)                            ; r3 = unclipped dst_h (8..40)
        with    r1
        add     #6                              ; +10 src_w
        to      r2
        ldw     (r1)                            ; r2 = src_w

        from    r5
        add     r5
        to      r14
        add     r7
        to      r6
        getb
        inc     r14
        with    r6
        getbh
        cb_lmult r2, r5                         ; r5 = u_step
        moves   r5, r5
        bne     @ox_u_ok
        nop
        ibt     r5, #1
@ox_u_ok:
        inc     r1
        inc     r1                              ; +12 src_h
        to      r2
        ldw     (r1)                            ; r2 = src_h
        inc     r1
        inc     r1                              ; +14 u_step
        from    r5
        stw     (r1)

        from    r3
        add     r3
        to      r14
        add     r7
        to      r6
        getb
        inc     r14
        with    r6
        getbh
        cb_lmult r2, r5                         ; r5 = v_step
        moves   r5, r5
        bne     @ox_v_ok
        nop
        ibt     r5, #1
@ox_v_ok:
        inc     r1
        inc     r1                              ; +16 v_step
        from    r5
        stw     (r1)

        ; 6. Compact entry r8 -> r9 if any earlier candidate was culled
        from    r8
        cmp     r9
        beq     @ox_adv_out
        nop
        move    r1, r8
        move    r2, r9
        ibt     r12, #15                        ; copy 15 words (+00..+1C)
        move    r13, r15
        ldw     (r1)
        stw     (r2)
        inc     r1
        inc     r1
        inc     r2
        loop
        inc     r2

@ox_adv_out:
        ibt     r0, #15
        with    r9
        add     r0
        inc     r9
        with    r9
        add     r0
        inc     r9                              ; r9 += 32
        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        inc     r0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

@ox_next:
        ibt     r0, #15
        with    r8
        add     r0
        inc     r8
        with    r8
        add     r0
        inc     r8                              ; r8 += 32
        dec     r11
        beq     @ox_done
        nop
        iwt     r15, #@ox_loop
        nop

@ox_done:
        return
endfunction

cb_oprj_x_cache_end:
.export cb_oprj_x_cache_end

; ==============================================================================
; Pass 2: Single 512B-Cached Nearest-First Sort + 5x16 OBJ Arena Pack & Emit
;         Writes CbObjVehicleCmd ($70:F000) & CbObjOamOut ($70:F200)
; ==============================================================================
.align 16
cb_oprj_pack_cache_start:
.export cb_oprj_pack_cache_start

function _cb_oprj_sort_and_pack
        ; 1. Initialize order[k] = CB_OPRJ_CANDS_OFF + k * 32 for k = 0..cand_cnt-1
        lms     r12, (CB_OPRJ_ZP_CAND_CNT)
        iwt     r1, #CB_OPRJ_ORDER_OFF
        iwt     r2, #CB_OPRJ_CANDS_OFF
        ibt     r3, #15

        cache
        move    r13, r15
        from    r2
        stw     (r1)
        inc     r1
        inc     r1
        with    r2
        add     r3
        inc     r2
        with    r2
        add     r3
        loop
        inc     r2

        ; 2. Insertion sort order[0..cand_cnt-1] ascending by z_bucket (+00)
        lms     r9, (CB_OPRJ_ZP_CAND_CNT)
        ibt     r0, #2
        from    r9
        cmp     r0
        blt     @os_done
        nop

        ibt     r8, #1                          ; r8 = i = 1
@os_outer:
        from    r8
        cmp     r9
        bge     @os_done
        nop
        from    r8
        add     r8                              ; i * 2
        iwt     r1, #CB_OPRJ_ORDER_OFF
        to      r1
        add     r1                              ; r1 = &order[i]
        to      r5
        ldw     (r1)                            ; r5 = key_ptr = order[i]
        to      r6
        ldw     (r5)                            ; r6 = key_zb = key_ptr->z_bucket (+00)

        from    r8
        to      r7
        sub     #1                              ; r7 = j = i - 1
@os_inner:
        moves   r7, r7
        bmi     @os_place
        nop
        from    r7
        add     r7
        iwt     r1, #CB_OPRJ_ORDER_OFF
        to      r1
        add     r1                              ; r1 = &order[j]
        to      r2
        ldw     (r1)                            ; r2 = order[j]
        to      r3
        ldw     (r2)                            ; r3 = order[j]->z_bucket
        from    r6
        cmp     r3                              ; key_zb >= cur_zb -> stop (stable!)
        bge     @os_place
        nop
        inc     r1
        inc     r1                              ; &order[j+1]
        from    r2
        stw     (r1)                            ; order[j+1] = order[j]
        dec     r7
        bra     @os_inner
        nop

@os_place:
        from    r7
        add     #1
        add     r0                              ; (j + 1) * 2
        iwt     r1, #CB_OPRJ_ORDER_OFF
        to      r1
        add     r1
        from    r5
        stw     (r1)                            ; order[j+1] = key_ptr
        inc     r8
        bra     @os_outer
        nop

@os_done:
        ; 3. Clear 5-row arena occupancy bitmap ($70:F410..$70:F418) & init output cursors
        ibt     r0, #0
        iwt     r1, #CB_OPRJ_ARENA_OFF
        ibt     r12, #5
        move    r13, r15
        stw     (r1)
        inc     r1
        loop
        inc     r1

        sms     (CB_OPRJ_ZP_OUT_CNT), r0
        sms     (CB_OPRJ_ZP_USED_ROWS), r0
        iwt     r0, #CB_SRAM_OBJ_QUEUE_OFF
        sms     (CB_OPRJ_ZP_CMD_PTR), r0
        iwt     r0, #CB_SRAM_OBJ_OAM_OUT_OFF
        sms     (CB_OPRJ_ZP_OAM_PTR), r0
        iwt     r11, #CB_OPRJ_ORDER_OFF         ; r11 = &order[k]
        sms     (CB_OPRJ_ZP_REM), r9

@op_loop:
        to      r8
        ldw     (r11)                           ; r8 = sorted cand ptr ($F300 + idx*32)
        inc     r11
        inc     r11

        ; Compute tile dimensions tw = (dst_w + 7) >> 3 (1..8), th = (vis_h + 7) >> 3 (1..5)
        from    r8
        to      r1
        add     #CB_OC_DST_W
        ldw     (r1)
        add     #7
        lsr
        lsr
        lsr
        sms     (CB_OPRJ_ZP_TW), r0
        move    r12, r0                         ; r12 = tw (1..8)

        inc     r1
        inc     r1                              ; +08 vis_h
        ldw     (r1)
        add     #7
        lsr
        lsr
        lsr
        sms     (CB_OPRJ_ZP_TH), r0
        move    r9, r0                          ; r9 = th (1..5)

        ; wmask = (1 << tw) - 1
        ibt     r0, #1
        move    r13, r15
        add     r0
        loop
        nop
        dec     r0
        sms     (CB_OPRJ_ZP_WMASK), r0

        ; Scan ty = 0 .. (5 - th)
        ibt     r2, #0                          ; r2 = ty
@op_try_ty:
        from    r2
        add     r9                              ; ty + th
        ibt     r1, #6
        cmp     r1
        bge     @op_skip_jmp                    ; ty + th > 5 -> arena full!
        nop

        ; occupied (r7) = OR(arena_rows[ty .. ty + th - 1])
        from    r2
        add     r2
        iwt     r1, #CB_OPRJ_ARENA_OFF
        to      r1
        add     r1
        ibt     r7, #0
        move    r12, r9
        move    r13, r15
        ldw     (r1)
        to      r7
        or      r7
        inc     r1
        loop
        inc     r1

        ; Scan tx = 0 .. (16 - tw)
        lms     r0, (CB_OPRJ_ZP_TW)
        ibt     r6, #17
        with    r6
        sub     r0                              ; r6 = max_tx_excl = 17 - tw
        ibt     r5, #0                          ; r5 = tx
        lms     r3, (CB_OPRJ_ZP_WMASK)          ; r3 = wmask << tx
@op_try_tx:
        from    r3
        and     r7
        beq     @op_found
        nop
        with    r3
        add     r3
        inc     r5
        from    r5
        cmp     r6
        blt     @op_try_tx
        nop

        inc     r2
        bra     @op_try_ty
        nop

@op_skip_jmp:
        iwt     r15, #@op_next
        nop

@op_found:
        ; Mark arena_rows[ty .. ty + th - 1] |= r3
        from    r2
        add     r2
        iwt     r1, #CB_OPRJ_ARENA_OFF
        to      r1
        add     r1
        move    r12, r9
        move    r13, r15
        ldw     (r1)
        or      r3
        stw     (r1)
        inc     r1
        loop
        inc     r1

        ; used_rows = max(used_rows, ty + th)
        from    r2
        add     r9
        lms     r1, (CB_OPRJ_ZP_USED_ROWS)
        cmp     r1
        blt     @op_rows_ok
        nop
        sms     (CB_OPRJ_ZP_USED_ROWS), r0
@op_rows_ok:

        ; Emit CbObjVehicleCmd (32 B) at CB_OPRJ_ZP_CMD_PTR
        ; (r5 = tx, r2 = ty, r8 = cand ptr)
        lms     r1, (CB_OPRJ_ZP_CMD_PTR)
        from    r5
        add     r5
        add     r0
        add     r0                              ; arena_x = tx * 8
        stw     (r1)                            ; +00 arena_x
        inc     r1
        inc     r1
        from    r2
        add     r2
        add     r0
        add     r0                              ; arena_y = ty * 8
        stw     (r1)                            ; +02 arena_y
        inc     r1
        inc     r1

        ; Copy dst_w(+06), vis_h(+08) -> cmd +04, +06
        from    r8
        to      r3
        add     #CB_OC_DST_W
        ldw     (r3)                            ; dst_w
        move    r6, r0                          ; save dst_w in r6 for punch_lw
        stw     (r1)                            ; +04 dst_w
        inc     r1
        inc     r1
        inc     r3
        inc     r3                              ; +08 vis_h
        ldw     (r3)
        stw     (r1)                            ; +06 dst_h (hill-clipped vis_h!)
        inc     r1
        inc     r1

        ; Copy src_bank(+0C), src_addr(+0E), src_w(+10), src_h(+12), u_step(+14), v_step(+16), flags(+18) -> cmd +08..+14
        with    r3
        add     #4                              ; +0C src_bank
        ibt     r12, #7
        move    r13, r15
        ldw     (r3)
        stw     (r1)
        inc     r3
        inc     r3
        inc     r1
        loop
        inc     r1

        ; +16 z_bucket, +18 screen_lx (sx >> 1 signed), +1A screen_y, +1C punch_lw ((dst_w+1)>>1), +1E 0
        move    r3, r8
        ldw     (r3)                            ; +00 z_bucket
        stw     (r1)                            ; +16 z_bucket
        inc     r1
        inc     r1
        inc     r3
        inc     r3                              ; +02 sx
        ldw     (r3)
        asr
        stw     (r1)                            ; +18 screen_lx
        inc     r1
        inc     r1
        inc     r3
        inc     r3                              ; +04 sy
        ldw     (r3)
        stw     (r1)                            ; +1A screen_y
        inc     r1
        inc     r1
        from    r6
        add     #1
        lsr
        stw     (r1)                            ; +1C punch_lw = (dst_w + 1) >> 1
        inc     r1
        inc     r1
        ibt     r0, #0
        stw     (r1)                            ; +1E reserved = 0
        inc     r1
        inc     r1
        sms     (CB_OPRJ_ZP_CMD_PTR), r1

        ; Emit CbObjOamOut (16 B) at CB_OPRJ_ZP_OAM_PTR
        ; (+00 sx, +02 sy, +04 w, +06 h, +08 z_bucket, +0A tile_off, +0C pal_idx, +0E veh_type)
        lms     r1, (CB_OPRJ_ZP_OAM_PTR)
        from    r8
        to      r3
        add     #CB_OC_SX
        ibt     r12, #4                         ; copy sx, sy, w, vis_h (+02..+08)
        move    r13, r15
        ldw     (r3)
        stw     (r1)
        inc     r3
        inc     r3
        inc     r1
        loop
        inc     r1

        ldw     (r8)                            ; +00 z_bucket
        stw     (r1)                            ; +08 z_bucket
        inc     r1
        inc     r1

        from    r2                              ; ty (0..4)
        add     r2
        add     r0
        add     r0
        add     r0                              ; ty << 4
        or      r5                              ; (ty << 4) | tx (0..79)
        stw     (r1)                            ; +0A tile_off
        inc     r1
        inc     r1

        ibt     r0, #CB_OC_PAL_IDX
        from    r8
        to      r3
        add     r0
        ldw     (r3)
        stw     (r1)                            ; +0C pal_idx
        inc     r1
        inc     r1
        inc     r3
        inc     r3
        ldw     (r3)
        stw     (r1)                            ; +0E veh_type
        inc     r1
        inc     r1
        sms     (CB_OPRJ_ZP_OAM_PTR), r1

        lms     r0, (CB_OPRJ_ZP_OUT_CNT)
        inc     r0
        sms     (CB_OPRJ_ZP_OUT_CNT), r0

@op_next:
        lms     r0, (CB_OPRJ_ZP_REM)
        dec     r0
        sms     (CB_OPRJ_ZP_REM), r0
        beq     @op_done
        nop
        iwt     r15, #@op_loop
        nop

@op_done:
        return
endfunction

cb_oprj_pack_cache_end:
.export cb_oprj_pack_cache_end

; ------------------------------------------------------------------------------
; cb_obj_project_traffic
; Top-level FX3 traffic vehicle projector, nearest-first depth sorter, and
; 5-row x 16-col OBJ arena packer.
; In:       CannonballSceneDesc ($70:0200), raw_cnt at +$5C, CbRawTraffic[$70:F100],
;           fresh cb_road_screen_cx ($70:C000), cb_road_scan_rows ($70:C180),
;           clip_y ($70:1C00), road1_h ($70:D000).
; Out:      CbObjVehicleCmd[$70:F000], CbObjOamOut[$70:F200],
;           CannonballSceneDesc::obj_veh_count (+$18) & obj_tile_rows (+$1A).
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_obj_project_traffic
        ibt     r0, #$00
        ramb

        ; Default outputs to 0
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count), r0
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows), r0

        ; 1. Validate raw_cnt = CannonballSceneDesc + $5C (0..CB_MAX_OBJ_VEHICLES)
        lm      r7, (CB_SRAM_DESC_OFF + CB_DESC_RAW_TRAFFIC_CNT)
        moves   r7, r7
        bmi     @ot_ret_top
        nop
        bne     @ot_cnt_nz
        nop
@ot_ret_top:
        return
@ot_cnt_nz:
        ibt     r1, #CB_MAX_OBJ_VEHICLES
        from    r7
        cmp     r1
        blt     @ot_cnt_ok
        nop
        move    r7, r1
@ot_cnt_ok:
        sms     (CB_OPRJ_ZP_RAW_CNT), r7

        ; 2. Resolve fresh same-frame horizon_y, road_span & hill-crest feedback
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @ot_out1
        nop
        lm      r2, (CB_SRAM_OUT0_OFF + CB_OUT_HORIZON_Y_OFF)
        bra     @ot_chk_horz
        nop
@ot_out1:
        lm      r2, (CB_SRAM_OUT1_OFF + CB_OUT_HORIZON_Y_OFF)
@ot_chk_horz:
        iwt     r1, #32
        from    r2
        cmp     r1
        blt     @ot_horz_fb
        nop
        iwt     r1, #(CB_SCREEN_H - 15)
        from    r2
        cmp     r1
        blt     @ot_horz_ok
        nop
@ot_horz_fb:
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_y)
        iwt     r1, #32
        from    r2
        cmp     r1
        blt     @ot_horz_def
        nop
        iwt     r1, #(CB_SCREEN_H - 15)
        from    r2
        cmp     r1
        blt     @ot_horz_ok
        nop
@ot_horz_def:
        iwt     r2, #104
@ot_horz_ok:
        sms     (CB_OPRJ_ZP_HORIZON_Y), r2
        iwt     r0, #(CB_SCREEN_H - 1)
        sub     r2
        sms     (CB_OPRJ_ZP_ROAD_SPAN), r0

        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CREST_ROW), r0
        sms     (CB_OPRJ_ZP_FB_VALID), r0
        sms     (CB_OPRJ_ZP_CREST_TOP), r2

        iwt     r3, #48
        iwt     r1, #(CB_ROAD_SCAN_ROWS_OFF + 48)
        iwt     r4, #CB_SCREEN_H
        iwt     r5, #$00FF
        cache
@ot_scan_crest:
        to      r0
        ldb     (r1)
        cmp     r5
        bne     @ot_found_crest
        nop
        inc     r1
        inc     r3
        from    r3
        cmp     r4
        blt     @ot_scan_crest
        nop
        bra     @ot_cx_fb
        nop
@ot_found_crest:
        sms     (CB_OPRJ_ZP_CREST_ROW), r0
        sms     (CB_OPRJ_ZP_CREST_TOP), r3
        ibt     r0, #1
        sms     (CB_OPRJ_ZP_FB_VALID), r0

@ot_cx_fb:
        ; Check if live CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y are populated (magic == $CB77)
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_ROADY_VALID), r0
        lm      r0, (CB_SCR_Y_CACHE_MAGIC)
        iwt     r1, #CB_SCR_CACHE_MAGIC_VAL
        cmp     r1
        bne     @ot_ry_done
        nop
        ibt     r0, #1
        sms     (CB_OPRJ_ZP_ROADY_VALID), r0
        ; Resolve active Road 0/1 base for road_side==0 (matches cb_road_yclip.i)
        iwt     r2, #CB_SCR_ROAD0_H
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        ibt     r1, #CB_ROAD_R1
        cmp     r1
        beq     @ot_r0_use_r1
        nop
        ibt     r1, #CB_ROAD_R1_SPLIT
        cmp     r1
        bne     @ot_r0_st
        nop
@ot_r0_use_r1:
        iwt     r2, #CB_SCR_ROAD1_H
@ot_r0_st:
        sms     (CB_OPRJ_ZP_R0_BASE), r2
@ot_ry_done:
        ; cx_fallback = 128 - (car_x >> 2)
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        with    r1
        asr
        with    r1
        asr
        iwt     r0, #128
        sub     r1
        sms     (CB_OPRJ_ZP_CX_FALLBACK), r0

        ; 3. Pass 1a: Bank-$6F descriptor fetch + scale + vertical/hill cull
        call    _cb_oprj_pass_y

        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        moves   r0, r0
        beq     @ot_early_ret
        nop

        ; 4. Pass 1b: Perspective X (Road 0 / Road 1 split) + horizontal cull + u_step/v_step
        call    _cb_oprj_pass_x_uv

        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        moves   r0, r0
        beq     @ot_early_ret
        nop

        ; 5. Pass 2: Nearest-first depth sort + 5x16 OBJ arena pack & $70:F000/$70:F200 emit
        call    _cb_oprj_sort_and_pack

        ; 7. Commit output counts to CannonballSceneDesc
        lms     r0, (CB_OPRJ_ZP_OUT_CNT)
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count), r0
        lms     r0, (CB_OPRJ_ZP_USED_ROWS)
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows), r0

@ot_early_ret:
        return
endfunction

.endif ; __CB_OBJ_PROJ_I__
