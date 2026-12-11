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
; Pipeline (every hot loop strictly <= 492 bytes -> 100% FX3 512B cache hit!):
;   Pass 1a (_cb_oprj_pass_y, ROMBR=$6F set ONCE):
;     - Reads raw_cnt (0..8) CbRawTraffic entries at $70:F100.
;     - Fetches CbSpriteDesc (rom_bank, rom_addr, width, height) from Bank $6F.
;     - Computes dst_h, z_x, dst_w, ground_y, hill-crest clip_bot, vis_h.
;     - Culls vertically (ground_y < 25, sy < 0, sy >= clip_bot, vis_h <= 0).
;   Pass 1b (_cb_oprj_pass_x_uv, ROMBR=$03 set ONCE):
;     - Computes signed dx = (xw * z_x) >> 8, resolves live road_cx
;       (or Road 1 split anchor when road_side==1), and native screen_x.
;     - Culls horizontally (sx >= 256 or sx + dst_w <= 0) and compacts in-place.
;     - Computes Q8.8 u_step and v_step via Bank $03 reciprocal_table + cb_lmult.
;   Pass 2 (_cb_oprj_sort_and_pack):
;     - Nearest-first insertion sort (ascending z_bucket = 255 - z_half, <= 8 cars).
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

; Ephemeral Bank $70 ZP scratch ($70:0040..$70:0078, word-aligned)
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
; In:       raw_cnt = number of CbRawTraffic entries (1..8)
; Out:      cand_cnt = surviving candidates written to CB_OPRJ_CANDS_OFF
; ==============================================================================
function _cb_oprj_pass_y raw_cnt : cand_cnt
        register mul_b = r6, mul_lo = r4
        register desc_base, raw_ptr, ptr, val_a, val_b, dst_w, dst_h, clip_bot

        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        iwt     desc_base, #.loword(cb_sprite_desc_table)
        iwt     raw_ptr, #CB_SRAM_RAW_TRAFFIC_OFF
        iwt     r0, #CB_OPRJ_CANDS_OFF
        sms     (CB_OPRJ_ZP_CAND_PTR), r0
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0
        sms     (CB_OPRJ_ZP_REM), raw_cnt

        bra     cb_oprj_y_cache_start
        nop
.align 16
cb_oprj_y_cache_start:
.export cb_oprj_y_cache_start
        cache
_cb_oprj_y_loop:
        ; 1. Check active depth: 4 <= z_half <= 255
        from    raw_ptr
        to      ptr
        add     #CbRawTraffic::z_half
        to      mul_b
        ldw     (ptr)                           ; mul_b = z_half
        ibt     r0, #4
        from    mul_b
        cmp     r0
        blt     @oy_skip_jmp
        nop
        from    mul_b
        hib
        bne     @oy_skip_jmp
        nop
        sms     (CB_OPRJ_ZP_ZHALF), mul_b

        ; 2. Fetch CbSpriteDesc from Bank $6F (ROMBR already $6F!)
        to      val_a
        ldw     (raw_ptr)                       ; desc_id
        moves   val_a, val_a
        bpl     @oy_did_ok
        nop
        ibt     val_a, #0
@oy_did_ok:
        from    val_a
        add     val_a
        add     r0
        add     r0
        add     r0                              ; desc_id * 16
        to      r14
        add     desc_base

        to      val_a
        getb
        inc     r14
        with    val_a
        getbh
        inc     r14
        sms     (CB_OPRJ_ZP_SRC_BANK), val_a

        to      val_b
        getb
        inc     r14
        with    val_b
        getbh
        inc     r14
        sms     (CB_OPRJ_ZP_SRC_ADDR), val_b

        to      dst_w
        getb
        inc     r14
        with    dst_w
        getbh
        inc     r14
        moves   dst_w, dst_w
        bmi     @oy_skip_jmp
        nop
        beq     @oy_skip_jmp
        nop
        sms     (CB_OPRJ_ZP_SRC_W), dst_w

        to      dst_h
        getb
        inc     r14
        with    dst_h
        getbh
        moves   dst_h, dst_h
        bmi     @oy_skip_jmp
        nop
        bne     @oy_sh_ok
        nop
@oy_skip_jmp:
        iwt     r15, #_cb_oprj_y_next
        nop
@oy_sh_ok:
        sms     (CB_OPRJ_ZP_SRC_H), dst_h

        ; 3. Exact CannonBall OTraffic::set_zoom_lookup (otraffic.cpp:531-564) at 0.80x SNES:
        ;    rp = min(127, (z_half >> 1) + 4)
        ;    vtype 0 (Truck, zlk=6): zoom = rp * 2
        ;    vtype 5 (Sedan, zlk=8): zoom = rp * 1
        ;    vtype 1..4 (Cars, zlk=4): zoom = rp + (rp >> 1)
        ;    scale_q8 = (zoom * 410) >> 8  (= (zoom / 128) * 0.8008 * 256)
        from    mul_b
        lsr
        to      val_a
        add     #4                              ; val_a = rp (6..131)
        iwt     r0, #127
        from    val_a
        cmp     r0
        blt     @oy_rp_ok
        nop
        move    val_a, r0
@oy_rp_ok:
        from    raw_ptr
        to      ptr
        add     #CbRawTraffic::veh_type
        ldw     (ptr)                           ; r0 = veh_type (0..5)
        moves   r0, r0
        beq     @oy_vt_truck
        nop
        ibt     ptr, #5
        cmp     ptr
        beq     @oy_zoom_ok                     ; veh_type == 5 (zlk=8): 1.00x
        nop
        from    val_a
        lsr
        with    val_a
        add     r0                              ; veh_type 1..4 (zlk=4): 1.50x
        bra     @oy_zoom_ok
        nop
@oy_vt_truck:
        with    val_a
        add     val_a                           ; veh_type == 0 (zlk=6): 2.00x
@oy_zoom_ok:
        ; scale_q8 (mul_b) = (zoom * 410) >> 8
        iwt     mul_b, #410
        cb_lmult val_a, mul_b                   ; mul_b = scale_q8 (6..406)

        ; dst_h = (src_h * scale_q8) >> 8, dst_w = (src_w * scale_q8) >> 8
        cb_lmult dst_h, dst_h
        cb_lmult dst_w, dst_w

        ; Min floor = 2 px (smooth tiny distant cars, no 8x8 horizon bloat!)
        ibt     r0, #2
        from    dst_h
        cmp     r0
        bge     @oy_dh_min_ok
        nop
        move    dst_h, r0
@oy_dh_min_ok:
        from    dst_w
        cmp     r0
        bge     @oy_dw_min_ok
        nop
        move    dst_w, r0
@oy_dw_min_ok:
        ; Max cap for 5-row (128x40) OBJ arena:
        ;   dst_h > 40 (close Box Truck): cap dst_h = 40 and dst_w <= 48 (preserve boxy aspect!)
        ;   dst_h <= 40 (all cars):       cap dst_w <= 64
        ibt     r0, #41
        from    dst_h
        cmp     r0
        blt     @oy_cap_car
        nop
        ibt     dst_h, #40
        ibt     r0, #48
        bra     @oy_cap_w
        nop
@oy_cap_car:
        ibt     r0, #64
@oy_cap_w:
        from    dst_w
        cmp     r0
        blt     @oy_dw_max_ok
        nop
        move    dst_w, r0
@oy_dw_max_ok:
        sms     (CB_OPRJ_ZP_DST_H), dst_h
        sms     (CB_OPRJ_ZP_DST_W), dst_w

        ; 4. Lane spacing scale z_x = ((z_half * 205) + 128) >> 8 (0.80x road width for dx)
        lms     val_a, (CB_OPRJ_ZP_ZHALF)
        iwt     mul_b, #205
        from    val_a
        lmult                                   ; mul_lo = z_half * 205
        iwt     r0, #128
        add     mul_lo
        to      mul_b
        hib                                     ; mul_b = z_x (0..204)
        sms     (CB_OPRJ_ZP_ZX), mul_b

        ; 5. Exact hill-curved ground_y & hill-crest occlusion clip_bot (otraffic.cpp:452):
        ;    Live road (ROADY_VALID != 0):
        ;      ground_y = CB_SCREEN_H - (CB_SCR_ROAD_Y[z_half * 2] >> 4)
        ;      clip_bot = CB_ROAD_Z_CLIP_Y[z_half] (176 on visible road, crest_y behind hills!)
        ;    Unit-test fallback (ROADY_VALID == 0): cold helper outside 512B cache!
        move    mul_b, val_a                    ; mul_b = z_half
        iwt     clip_bot, #CB_SCREEN_H          ; clip_bot = 176
        lms     r0, (CB_OPRJ_ZP_ROADY_VALID)
        moves   r0, r0
        bne     @oy_live_gy
        nop
        iwt     r15, #_cb_oprj_lin_gy_cold
        nop
@oy_live_gy:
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
        iwt     ptr, #CB_ROAD_Z_CLIP_Y
        from    mul_b
        to      ptr
        add     ptr
        to      clip_bot
        ldb     (ptr)                           ; clip_bot = z_clip_y[z_half] (0..176)

_cb_oprj_calc_sy:
        ; Vertical culls: ground_y < 25, sy = ground_y - dst_h < 0, sy >= clip_bot, vis_h <= 0
        ibt     r0, #25
        from    val_a
        cmp     r0
        blt     @oy_skip2
        nop
        from    val_a
        to      val_b
        sub     dst_h                           ; val_b = screen_y = ground_y - dst_h
        moves   val_b, val_b
        bmi     @oy_skip2
        nop
        from    val_b
        cmp     clip_bot
        bge     @oy_skip2
        nop

        ; vis_h (dst_w reused) = min(dst_h, clip_bot - screen_y)
        from    clip_bot
        to      dst_w
        sub     val_b                           ; clip_bot - screen_y
        from    dst_w
        cmp     dst_h
        blt     @oy_vh_ok
        nop
        move    dst_w, dst_h
@oy_vh_ok:
        moves   dst_w, dst_w
        bmi     @oy_skip2
        nop
        bne     @oy_emit
        nop
@oy_skip2:
        bra     _cb_oprj_y_next
        nop

@oy_emit:
        ; 7. Emit candidate at CB_OPRJ_ZP_CAND_PTR (stashing z_x, ground_y, raw_ptr for Pass 1b)
        lms     ptr, (CB_OPRJ_ZP_CAND_PTR)
        iwt     r0, #255
        sub     mul_b                           ; r0 = z_bucket = 255 - z_half
        stw     (ptr)                           ; +00 z_bucket
        with    ptr
        add     #4                              ; skip +02 sx -> +04 sy
        from    val_b
        stw     (ptr)                           ; +04 sy
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_DST_W)
        stw     (ptr)                           ; +06 dst_w
        inc     ptr
        inc     ptr
        from    dst_w
        stw     (ptr)                           ; +08 vis_h
        inc     ptr
        inc     ptr
        from    dst_h
        stw     (ptr)                           ; +0A dst_h (unclipped!)
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_SRC_BANK)
        stw     (ptr)                           ; +0C src_bank
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_SRC_ADDR)
        stw     (ptr)                           ; +0E src_addr
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_SRC_W)
        stw     (ptr)                           ; +10 src_w
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_SRC_H)
        stw     (ptr)                           ; +12 src_h
        inc     ptr
        inc     ptr
        lms     r0, (CB_OPRJ_ZP_ZX)
        stw     (ptr)                           ; +14 tmp z_x
        inc     ptr
        inc     ptr
        from    val_a
        stw     (ptr)                           ; +16 tmp ground_y
        inc     ptr
        inc     ptr
        from    raw_ptr
        to      val_a
        add     #CbRawTraffic::flags
        ldw     (val_a)
        iwt     val_b, #CB_SPR_FLAG_ENABLED
        or      val_b
        stw     (ptr)                           ; +18 flags
        inc     ptr
        inc     ptr
        inc     val_a
        inc     val_a
        ldw     (val_a)
        stw     (ptr)                           ; +1A pal_idx
        inc     ptr
        inc     ptr
        inc     val_a
        inc     val_a
        ldw     (val_a)
        stw     (ptr)                           ; +1C veh_type
        inc     ptr
        inc     ptr
        from    raw_ptr
        stw     (ptr)                           ; +1E tmp raw_ptr
        inc     ptr
        inc     ptr
        sms     (CB_OPRJ_ZP_CAND_PTR), ptr

        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        inc     r0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

_cb_oprj_y_next:
        ibt     r0, #15
        with    raw_ptr
        add     r0
        inc     raw_ptr                         ; raw_ptr += 16 (sizeof CbRawTraffic)
        lms     r0, (CB_OPRJ_ZP_REM)
        dec     r0
        sms     (CB_OPRJ_ZP_REM), r0
        beq     @oy_done
        nop
        iwt     r15, #_cb_oprj_y_loop
        nop

@oy_done:
        lms     cand_cnt, (CB_OPRJ_ZP_CAND_CNT)
        return  cand_cnt

cb_oprj_y_cache_end:
.export cb_oprj_y_cache_end

; Cold unit-test fallback (ROADY_VALID == 0): linear horizon_y + clip_y[ground_y]
_cb_oprj_lin_gy_cold:
        lms     r0, (CB_OPRJ_ZP_ROAD_SPAN)
        lmult                                   ; mul_lo = road_span * z_half
        from    mul_lo
        hib
        lms     ptr, (CB_OPRJ_ZP_HORIZON_Y)
        to      val_a
        add     ptr                             ; val_a = ground_y
        from    val_a
        cmp     clip_bot
        blt     @oy_gy_ok
        nop
        from    clip_bot
        to      val_a
        sub     #1
@oy_gy_ok:
        lms     r0, (CB_OPRJ_ZP_FB_VALID)
        moves   r0, r0
        beq     @oy_lin_ret
        nop
        iwt     r0, #CB_SRAM_CLIP_Y_OFF
        from    val_a
        to      ptr
        add     r0
        to      ptr
        ldb     (ptr)                           ; ptr = clip_y[ground_y]
        moves   ptr, ptr
        beq     @oy_lin_ret
        nop
        from    ptr
        cmp     clip_bot
        bge     @oy_lin_ret
        nop
        move    clip_bot, ptr                   ; clip_bot = min(clip_bot, clip_y[ground_y])
@oy_lin_ret:
        iwt     r15, #_cb_oprj_calc_sy
        nop
endfunction

; ==============================================================================
; Pass 1b: 512B-Cached Perspective X (Road 0 / Road 1 Split), Cull, Compaction
;          & Bank-$03 Reciprocal Q8.8 u_step / v_step
; In:       cand_cnt = surviving candidates from Pass 1a (>= 1)
; Out:      vis_cnt = horizontally visible candidates compacted at CB_OPRJ_CANDS_OFF
; ==============================================================================
function _cb_oprj_pass_x_uv cand_cnt : vis_cnt
        register mul_b = r6
        register rd_ptr, wr_ptr, ptr, val_a, val_b, val_c, val_d

        ibt     r0, #CB_GSU_PBR
        romb
        iwt     rd_ptr, #CB_OPRJ_CANDS_OFF      ; read ptr
        move    wr_ptr, rd_ptr                  ; write ptr (in-place compaction)
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

        bra     cb_oprj_x_cache_start
        nop
.align 16
cb_oprj_x_cache_start:
.export cb_oprj_x_cache_start
        cache
@ox_loop:
        ; 1. Load stashed z_x (+14), ground_y (+16), raw_ptr (+1E)
        ibt     r0, #CB_OC_USTEP
        from    rd_ptr
        to      ptr
        add     r0
        to      mul_b
        ldw     (ptr)                           ; mul_b = z_x
        inc     ptr
        inc     ptr
        to      val_c
        ldw     (ptr)                           ; val_c = ground_y
        with    ptr
        add     #8                              ; +1E raw_ptr
        to      val_a
        ldw     (ptr)                           ; val_a = raw_ptr (CbRawTraffic*)

        ; Load xw (+02) -> val_d, road_side (+0C) -> ZP_TMP
        inc     val_a
        inc     val_a
        to      val_d
        ldw     (val_a)                         ; val_d = signed xw
        with    val_a
        add     #10                             ; +0C road_side
        ldw     (val_a)
        sms     (CB_OPRJ_ZP_TMP), r0            ; road_side (0 or 1)

        ; 2. Signed dx = (xw * z_x) >> 8 via |xw| clamped <= 2047 + cb_lmult
        move    val_a, val_d
        moves   val_a, val_a
        bpl     @ox_xwp
        nop
        ibt     r0, #0
        to      val_a
        sub     val_a
@ox_xwp:
        iwt     r0, #2047
        from    val_a
        cmp     r0
        blt     @ox_xwc
        nop
        move    val_a, r0
@ox_xwc:
        cb_lmult val_a, val_b                   ; val_b = (|xw| * z_x) >> 8
        moves   val_d, val_d
        bpl     @ox_dxs
        nop
        ibt     r0, #0
        to      val_b
        sub     val_b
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
        to      ptr
        ldw     (rd_ptr)                        ; ptr = z_bucket = 255 - z_half
        iwt     r0, #255
        to      val_d
        sub     ptr                             ; val_d = z_half (0..255)
        lms     r0, (CB_OPRJ_ZP_TMP)            ; road_side (0 or 1)
        moves   r0, r0
        bne     @ox_r1_z
        nop
        lms     ptr, (CB_OPRJ_ZP_R0_BASE)       ; CB_SCR_ROAD0_H (or ROAD1_H)
        bra     @ox_z_lookup
        nop
@ox_r1_z:
        iwt     ptr, #CB_SCR_ROAD1_H
@ox_z_lookup:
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
        to      ptr
        add     ptr
        to      val_a
        ldw     (ptr)                           ; val_a = road*_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      val_a
        sub     val_a                           ; val_a = 128 - road*_h (exact signed px!)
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
        from    val_c
        add     val_c                           ; ground_y * 2
        iwt     ptr, #CB_ROAD_SCREEN_CX_OFF
        to      ptr
        add     ptr
        to      val_a
        ldw     (ptr)
        bra     @ox_chk_cx
        nop

@ox_road1:
        ; Road 1 RHS split anchor via cb_road_scan_rows[ground_y] -> road1_h[y_bg2 * 2]
        iwt     ptr, #CB_ROAD_SCAN_ROWS_OFF
        from    val_c
        to      ptr
        add     ptr
        to      val_d
        ldb     (ptr)                           ; val_d = scan_row (0..255) or $FF sky
        iwt     r0, #$00FF
        from    val_d
        cmp     r0
        bne     @ox_r1_row
        nop
        ibt     val_d, #0
@ox_r1_row:
        from    val_d
        add     val_d
        add     r0
        add     r0                              ; row * 8
        sub     val_d                           ; row * 7
        lsr
        lsr
        lsr                                     ; y_bg2 (0..223)
        add     r0
        add     r0                              ; y_bg2 * 4 bytes
        iwt     ptr, #CB_SCR_ROAD1_H
        to      ptr
        add     ptr
        to      val_a
        ldw     (ptr)                           ; val_a = road1_h[y_bg2 * 2] (1:1 SNES px!)
        iwt     r0, #128
        to      val_a
        sub     val_a                           ; val_a = r1_cx = 128 - r1_h

@ox_chk_cx:
        iwt     r0, #128
        add     val_a
        moves   r0, r0
        bmi     @ox_cfb
        nop
        iwt     ptr, #513
        cmp     ptr
        blt     @ox_cok
        nop
@ox_cfb:
        lms     val_a, (CB_OPRJ_ZP_CX_FALLBACK)
@ox_cok:

        ; 4. Native screen_x = road_cx + dx - (dst_w >> 1) & horizontal cull
        from    rd_ptr
        to      ptr
        add     #CB_OC_DST_W
        to      val_c
        ldw     (ptr)                           ; val_c = dst_w (8..64)
        from    val_c
        lsr                                     ; r0 = dst_w >> 1
        move    val_d, r0
        from    val_a
        add     val_b                           ; road_cx + dx
        to      val_a
        sub     val_d                           ; val_a = screen_x (signed)

        iwt     r0, #256
        from    val_a
        cmp     r0
        bge     @ox_skip
        nop
        from    val_a
        add     val_c                           ; screen_x + dst_w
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
        from    rd_ptr
        to      ptr
        add     #CB_OC_SX
        from    val_a
        stw     (ptr)

        ; 5. Compute Q8.8 u_step = (src_w << 8) / dst_w & v_step = (src_h << 8) / unclipped_dst_h
        ;    (ROMBR is already CB_GSU_PBR = $03!)
        iwt     val_d, #.loword(reciprocal_table)
        from    rd_ptr
        to      ptr
        add     #CB_OC_DST_H
        to      val_b
        ldw     (ptr)                           ; val_b = unclipped dst_h (8..40)
        with    ptr
        add     #6                              ; +10 src_w
        to      val_a
        ldw     (ptr)                           ; val_a = src_w

        from    val_c
        add     val_c
        to      r14
        add     val_d
        to      mul_b
        getb
        inc     r14
        with    mul_b
        getbh
        cb_lmult val_a, val_c                   ; val_c = u_step
        moves   val_c, val_c
        bne     @ox_u_ok
        nop
        ibt     val_c, #1
@ox_u_ok:
        inc     ptr
        inc     ptr                             ; +12 src_h
        to      val_a
        ldw     (ptr)                           ; val_a = src_h
        inc     ptr
        inc     ptr                             ; +14 u_step
        from    val_c
        stw     (ptr)

        from    val_b
        add     val_b
        to      r14
        add     val_d
        to      mul_b
        getb
        inc     r14
        with    mul_b
        getbh
        cb_lmult val_a, val_c                   ; val_c = v_step
        moves   val_c, val_c
        bne     @ox_v_ok
        nop
        ibt     val_c, #1
@ox_v_ok:
        inc     ptr
        inc     ptr                             ; +16 v_step
        from    val_c
        stw     (ptr)

        ; 6. Compact entry rd_ptr -> wr_ptr if any earlier candidate was culled
        from    rd_ptr
        cmp     wr_ptr
        beq     @ox_adv_out
        nop
        move    ptr, rd_ptr
        move    val_a, wr_ptr
        ibt     r12, #15                        ; copy 15 words (+00..+1C)
        move    r13, r15
        ldw     (ptr)
        stw     (val_a)
        inc     ptr
        inc     ptr
        inc     val_a
        loop
        inc     val_a

@ox_adv_out:
        ibt     r0, #15
        with    wr_ptr
        add     r0
        inc     wr_ptr
        with    wr_ptr
        add     r0
        inc     wr_ptr                          ; wr_ptr += 32
        lms     r0, (CB_OPRJ_ZP_CAND_CNT)
        inc     r0
        sms     (CB_OPRJ_ZP_CAND_CNT), r0

@ox_next:
        ibt     r0, #15
        with    rd_ptr
        add     r0
        inc     rd_ptr
        with    rd_ptr
        add     r0
        inc     rd_ptr                          ; rd_ptr += 32
        dec     cand_cnt
        beq     @ox_done
        nop
        iwt     r15, #@ox_loop
        nop

@ox_done:
        lms     vis_cnt, (CB_OPRJ_ZP_CAND_CNT)
        return  vis_cnt
endfunction

cb_oprj_x_cache_end:
.export cb_oprj_x_cache_end

; ==============================================================================
; Pass 2: Single 512B-Cached Nearest-First Sort + 5x16 OBJ Arena Pack & Emit
;         Writes CbObjVehicleCmd ($70:F000) & CbObjOamOut ($70:F200)
; In:       vis_cnt = horizontally visible candidates (>= 1)
; Out:      out_cnt = packed vehicle count committed to CB_SRAM_OBJ_QUEUE_OFF
; ==============================================================================
function _cb_oprj_sort_and_pack vis_cnt : out_cnt
        register ptr_a, ptr_b, val_a, val_b, val_c, idx_i, idx_j, ord_ptr

        ; 1. Initialize order[k] = CB_OPRJ_CANDS_OFF + k * 32 for k = 0..vis_cnt-1
        move    r12, vis_cnt
        iwt     ptr_a, #CB_OPRJ_ORDER_OFF
        iwt     ptr_b, #CB_OPRJ_CANDS_OFF
        ibt     val_a, #15

        bra     cb_oprj_pack_cache_start
        nop
.align 16
cb_oprj_pack_cache_start:
.export cb_oprj_pack_cache_start
        cache
        move    r13, r15
        from    ptr_b
        stw     (ptr_a)
        inc     ptr_a
        inc     ptr_a
        with    ptr_b
        add     val_a
        inc     ptr_b
        with    ptr_b
        add     val_a
        loop
        inc     ptr_b

        ; 2. Insertion sort order[0..vis_cnt-1] ascending by z_bucket (+00)
        ibt     r0, #2
        from    vis_cnt
        cmp     r0
        blt     @os_done
        nop

        ibt     idx_i, #1                       ; i = 1
@os_outer:
        from    idx_i
        cmp     vis_cnt
        bge     @os_done
        nop
        from    idx_i
        add     idx_i                           ; i * 2
        iwt     ptr_a, #CB_OPRJ_ORDER_OFF
        to      ptr_a
        add     ptr_a                           ; &order[i]
        to      val_b
        ldw     (ptr_a)                         ; key_ptr = order[i]
        to      val_c
        ldw     (val_b)                         ; key_zb = key_ptr->z_bucket (+00)

        from    idx_i
        to      idx_j
        sub     #1                              ; j = i - 1
@os_inner:
        moves   idx_j, idx_j
        bmi     @os_place
        nop
        from    idx_j
        add     idx_j
        iwt     ptr_a, #CB_OPRJ_ORDER_OFF
        to      ptr_a
        add     ptr_a                           ; &order[j]
        to      ptr_b
        ldw     (ptr_a)                         ; order[j]
        to      val_a
        ldw     (ptr_b)                         ; order[j]->z_bucket
        from    val_c
        cmp     val_a                           ; key_zb >= cur_zb -> stop (stable!)
        bge     @os_place
        nop
        inc     ptr_a
        inc     ptr_a                           ; &order[j+1]
        from    ptr_b
        stw     (ptr_a)                         ; order[j+1] = order[j]
        dec     idx_j
        bra     @os_inner
        nop

@os_place:
        from    idx_j
        add     #1
        add     r0                              ; (j + 1) * 2
        iwt     ptr_a, #CB_OPRJ_ORDER_OFF
        to      ptr_a
        add     ptr_a
        from    val_b
        stw     (ptr_a)                         ; order[j+1] = key_ptr
        inc     idx_i
        bra     @os_outer
        nop

@os_done:
        ; 3. Clear 5-row arena occupancy bitmap ($70:F410..$70:F418) & init output cursors
        ibt     r0, #0
        iwt     ptr_a, #CB_OPRJ_ARENA_OFF
        ibt     r12, #5
        move    r13, r15
        stw     (ptr_a)
        inc     ptr_a
        loop
        inc     ptr_a

        sms     (CB_OPRJ_ZP_OUT_CNT), r0
        sms     (CB_OPRJ_ZP_USED_ROWS), r0
        iwt     r0, #CB_SRAM_OBJ_QUEUE_OFF
        sms     (CB_OPRJ_ZP_CMD_PTR), r0
        iwt     r0, #CB_SRAM_OBJ_OAM_OUT_OFF
        sms     (CB_OPRJ_ZP_OAM_PTR), r0
        iwt     ord_ptr, #CB_OPRJ_ORDER_OFF     ; &order[k]
        sms     (CB_OPRJ_ZP_REM), vis_cnt

@op_loop:
        to      idx_i
        ldw     (ord_ptr)                       ; idx_i = sorted cand ptr ($F300 + idx*32)
        inc     ord_ptr
        inc     ord_ptr

        ; Compute tile dimensions tw = (dst_w + 7) >> 3 (1..8), th = (vis_h + 7) >> 3 (1..5)
        from    idx_i
        to      ptr_a
        add     #CB_OC_DST_W
        ldw     (ptr_a)
        add     #7
        lsr
        lsr
        lsr
        sms     (CB_OPRJ_ZP_TW), r0
        move    r12, r0                         ; r12 = tw (1..8)

        inc     ptr_a
        inc     ptr_a                           ; +08 vis_h
        ldw     (ptr_a)
        add     #7
        lsr
        lsr
        lsr
        sms     (CB_OPRJ_ZP_TH), r0
        move    vis_cnt, r0                     ; vis_cnt reused as th (1..5)

        ; wmask = (1 << tw) - 1
        ibt     r0, #1
        move    r13, r15
        add     r0
        loop
        nop
        dec     r0
        sms     (CB_OPRJ_ZP_WMASK), r0

        ; Scan ty = 0 .. (5 - th)
        ibt     ptr_b, #0                       ; ptr_b = ty
@op_try_ty:
        from    ptr_b
        add     vis_cnt                         ; ty + th
        ibt     ptr_a, #6
        cmp     ptr_a
        bge     @op_skip_jmp                    ; ty + th > 5 -> arena full!
        nop

        ; occupied (idx_j) = OR(arena_rows[ty .. ty + th - 1])
        from    ptr_b
        add     ptr_b
        iwt     ptr_a, #CB_OPRJ_ARENA_OFF
        to      ptr_a
        add     ptr_a
        ibt     idx_j, #0
        move    r12, vis_cnt
        move    r13, r15
        ldw     (ptr_a)
        to      idx_j
        or      idx_j
        inc     ptr_a
        loop
        inc     ptr_a

        ; Scan tx = 0 .. (16 - tw)
        lms     r0, (CB_OPRJ_ZP_TW)
        ibt     val_c, #17
        with    val_c
        sub     r0                              ; val_c = max_tx_excl = 17 - tw
        ibt     val_b, #0                       ; val_b = tx
        lms     val_a, (CB_OPRJ_ZP_WMASK)       ; val_a = wmask << tx
@op_try_tx:
        from    val_a
        and     idx_j
        beq     @op_found
        nop
        with    val_a
        add     val_a
        inc     val_b
        from    val_b
        cmp     val_c
        blt     @op_try_tx
        nop

        inc     ptr_b
        bra     @op_try_ty
        nop

@op_skip_jmp:
        iwt     r15, #@op_next
        nop

@op_found:
        ; Mark arena_rows[ty .. ty + th - 1] |= val_a
        from    ptr_b
        add     ptr_b
        iwt     ptr_a, #CB_OPRJ_ARENA_OFF
        to      ptr_a
        add     ptr_a
        move    r12, vis_cnt
        move    r13, r15
        ldw     (ptr_a)
        or      val_a
        stw     (ptr_a)
        inc     ptr_a
        loop
        inc     ptr_a

        ; used_rows = max(used_rows, ty + th)
        from    ptr_b
        add     vis_cnt
        lms     ptr_a, (CB_OPRJ_ZP_USED_ROWS)
        cmp     ptr_a
        blt     @op_rows_ok
        nop
        sms     (CB_OPRJ_ZP_USED_ROWS), r0
@op_rows_ok:

        ; Emit CbObjVehicleCmd (32 B) at CB_OPRJ_ZP_CMD_PTR
        ; (val_b = tx, ptr_b = ty, idx_i = cand ptr)
        lms     ptr_a, (CB_OPRJ_ZP_CMD_PTR)
        from    val_b
        add     val_b
        add     r0
        add     r0                              ; arena_x = tx * 8
        stw     (ptr_a)                         ; +00 arena_x
        inc     ptr_a
        inc     ptr_a
        from    ptr_b
        add     ptr_b
        add     r0
        add     r0                              ; arena_y = ty * 8
        stw     (ptr_a)                         ; +02 arena_y
        inc     ptr_a
        inc     ptr_a

        ; Copy dst_w(+06), vis_h(+08) -> cmd +04, +06
        from    idx_i
        to      val_a
        add     #CB_OC_DST_W
        ldw     (val_a)                         ; dst_w
        move    val_c, r0                       ; save dst_w in val_c for punch_lw
        stw     (ptr_a)                         ; +04 dst_w
        inc     ptr_a
        inc     ptr_a
        inc     val_a
        inc     val_a                           ; +08 vis_h
        ldw     (val_a)
        stw     (ptr_a)                         ; +06 dst_h (hill-clipped vis_h!)
        inc     ptr_a
        inc     ptr_a

        ; Copy src_bank(+0C), src_addr(+0E), src_w(+10), src_h(+12), u_step(+14), v_step(+16), flags(+18) -> cmd +08..+14
        with    val_a
        add     #4                              ; +0C src_bank
        ibt     r12, #7
        move    r13, r15
        ldw     (val_a)
        stw     (ptr_a)
        inc     val_a
        inc     val_a
        inc     ptr_a
        loop
        inc     ptr_a

        ; +16 z_bucket, +18 screen_lx (sx >> 1 signed), +1A screen_y, +1C punch_lw ((dst_w+1)>>1), +1E 0
        move    val_a, idx_i
        ldw     (val_a)                         ; +00 z_bucket
        stw     (ptr_a)                         ; +16 z_bucket
        inc     ptr_a
        inc     ptr_a
        inc     val_a
        inc     val_a                           ; +02 sx
        ldw     (val_a)
        asr
        stw     (ptr_a)                         ; +18 screen_lx
        inc     ptr_a
        inc     ptr_a
        inc     val_a
        inc     val_a                           ; +04 sy
        ldw     (val_a)
        stw     (ptr_a)                         ; +1A screen_y
        inc     ptr_a
        inc     ptr_a
        from    val_c
        add     #1
        lsr
        stw     (ptr_a)                         ; +1C punch_lw = (dst_w + 1) >> 1
        inc     ptr_a
        inc     ptr_a
        ibt     r0, #0
        stw     (ptr_a)                         ; +1E reserved = 0
        inc     ptr_a
        inc     ptr_a
        sms     (CB_OPRJ_ZP_CMD_PTR), ptr_a

        ; Emit CbObjOamOut (16 B) at CB_OPRJ_ZP_OAM_PTR
        ; (+00 sx, +02 sy, +04 w, +06 h, +08 z_bucket, +0A tile_off, +0C pal_idx, +0E veh_type)
        lms     ptr_a, (CB_OPRJ_ZP_OAM_PTR)
        from    idx_i
        to      val_a
        add     #CB_OC_SX
        ibt     r12, #4                         ; copy sx, sy, w, vis_h (+02..+08)
        move    r13, r15
        ldw     (val_a)
        stw     (ptr_a)
        inc     val_a
        inc     val_a
        inc     ptr_a
        loop
        inc     ptr_a

        ldw     (idx_i)                         ; +00 z_bucket
        stw     (ptr_a)                         ; +08 z_bucket
        inc     ptr_a
        inc     ptr_a

        from    ptr_b                           ; ty (0..4)
        add     ptr_b
        add     r0
        add     r0
        add     r0                              ; ty << 4
        or      val_b                           ; (ty << 4) | tx (0..79)
        stw     (ptr_a)                         ; +0A tile_off
        inc     ptr_a
        inc     ptr_a

        ibt     r0, #CB_OC_PAL_IDX
        from    idx_i
        to      val_a
        add     r0
        ldw     (val_a)
        stw     (ptr_a)                         ; +0C pal_idx
        inc     ptr_a
        inc     ptr_a
        inc     val_a
        inc     val_a
        ldw     (val_a)
        stw     (ptr_a)                         ; +0E veh_type
        inc     ptr_a
        inc     ptr_a
        sms     (CB_OPRJ_ZP_OAM_PTR), ptr_a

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
        lms     out_cnt, (CB_OPRJ_ZP_OUT_CNT)
        return  out_cnt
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
; Clobbers: r0, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_obj_project_traffic
        register raw_cnt, tmp, horz_y, scan_y, scan_ptr, max_y, sky_mark
        register r0_base, cand_cnt, out_cnt

        ibt     r0, #$00
        ramb

        ; Default outputs to 0
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count), r0
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows), r0

        ; 1. Validate raw_cnt = CannonballSceneDesc + $5C (0..CB_MAX_OBJ_VEHICLES)
        lm      raw_cnt, (CB_SRAM_DESC_OFF + CB_DESC_RAW_TRAFFIC_CNT)
        moves   raw_cnt, raw_cnt
        bmi     @ot_ret_top
        nop
        bne     @ot_cnt_nz
        nop
@ot_ret_top:
        return
@ot_cnt_nz:
        ibt     tmp, #CB_MAX_OBJ_VEHICLES
        from    raw_cnt
        cmp     tmp
        blt     @ot_cnt_ok
        nop
        move    raw_cnt, tmp
@ot_cnt_ok:
        sms     (CB_OPRJ_ZP_RAW_CNT), raw_cnt

        ; 2. Resolve fresh same-frame horizon_y, road_span & hill-crest feedback
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @ot_out1
        nop
        lm      horz_y, (CB_SRAM_OUT0_OFF + CB_OUT_HORIZON_Y_OFF)
        bra     @ot_chk_horz
        nop
@ot_out1:
        lm      horz_y, (CB_SRAM_OUT1_OFF + CB_OUT_HORIZON_Y_OFF)
@ot_chk_horz:
        iwt     tmp, #32
        from    horz_y
        cmp     tmp
        blt     @ot_horz_fb
        nop
        iwt     tmp, #(CB_SCREEN_H - 15)
        from    horz_y
        cmp     tmp
        blt     @ot_horz_ok
        nop
@ot_horz_fb:
        lm      horz_y, (CB_SRAM_DESC_OFF + CannonballSceneDesc::horizon_y)
        iwt     tmp, #32
        from    horz_y
        cmp     tmp
        blt     @ot_horz_def
        nop
        iwt     tmp, #(CB_SCREEN_H - 15)
        from    horz_y
        cmp     tmp
        blt     @ot_horz_ok
        nop
@ot_horz_def:
        iwt     horz_y, #104
@ot_horz_ok:
        sms     (CB_OPRJ_ZP_HORIZON_Y), horz_y
        iwt     r0, #(CB_SCREEN_H - 1)
        sub     horz_y
        sms     (CB_OPRJ_ZP_ROAD_SPAN), r0

        ibt     r0, #0
        sms     (CB_OPRJ_ZP_CREST_ROW), r0
        sms     (CB_OPRJ_ZP_FB_VALID), r0
        sms     (CB_OPRJ_ZP_CREST_TOP), horz_y

        iwt     scan_y, #48
        iwt     scan_ptr, #(CB_ROAD_SCAN_ROWS_OFF + 48)
        iwt     max_y, #CB_SCREEN_H
        iwt     sky_mark, #$00FF
        cache
@ot_scan_crest:
        to      r0
        ldb     (scan_ptr)
        cmp     sky_mark
        bne     @ot_found_crest
        nop
        inc     scan_ptr
        inc     scan_y
        from    scan_y
        cmp     max_y
        blt     @ot_scan_crest
        nop
        bra     @ot_cx_fb
        nop
@ot_found_crest:
        sms     (CB_OPRJ_ZP_CREST_ROW), r0
        sms     (CB_OPRJ_ZP_CREST_TOP), scan_y
        ibt     r0, #1
        sms     (CB_OPRJ_ZP_FB_VALID), r0

@ot_cx_fb:
        ; Check if live CB_SCR_ROAD_Y & CB_ROAD_Z_CLIP_Y are populated (magic == $CB77)
        ibt     r0, #0
        sms     (CB_OPRJ_ZP_ROADY_VALID), r0
        lm      r0, (CB_SCR_Y_CACHE_MAGIC)
        iwt     tmp, #CB_SCR_CACHE_MAGIC_VAL
        cmp     tmp
        bne     @ot_ry_done
        nop
        ibt     r0, #1
        sms     (CB_OPRJ_ZP_ROADY_VALID), r0
        ; Resolve active Road 0/1 base for road_side==0 (matches cb_road_yclip.i)
        iwt     r0_base, #CB_SCR_ROAD0_H
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::road_ctrl)
        ibt     tmp, #CB_ROAD_R1
        cmp     tmp
        beq     @ot_r0_use_r1
        nop
        ibt     tmp, #CB_ROAD_R1_SPLIT
        cmp     tmp
        bne     @ot_r0_st
        nop
@ot_r0_use_r1:
        iwt     r0_base, #CB_SCR_ROAD1_H
@ot_r0_st:
        sms     (CB_OPRJ_ZP_R0_BASE), r0_base
@ot_ry_done:
        ; cx_fallback = 128 - (car_x >> 2)
        lm      tmp, (CB_SRAM_DESC_OFF + CannonballSceneDesc::car_x)
        with    tmp
        asr
        with    tmp
        asr
        iwt     r0, #128
        sub     tmp
        sms     (CB_OPRJ_ZP_CX_FALLBACK), r0

        ; 3. Pass 1a: Bank-$6F descriptor fetch + scale + vertical/hill cull
        call    _cb_oprj_pass_y raw_cnt : cand_cnt
        moves   cand_cnt, cand_cnt
        beq     @ot_early_ret
        nop

        ; 4. Pass 1b: Perspective X (Road 0 / Road 1 split) + horizontal cull + u_step/v_step
        call    _cb_oprj_pass_x_uv cand_cnt : cand_cnt
        moves   cand_cnt, cand_cnt
        beq     @ot_early_ret
        nop

        ; 5. Pass 2: Nearest-first depth sort + 5x16 OBJ arena pack & $70:F000/$70:F200 emit
        call    _cb_oprj_sort_and_pack cand_cnt : out_cnt

        ; 7. Commit output counts to CannonballSceneDesc
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count), out_cnt
        lms     r0, (CB_OPRJ_ZP_USED_ROWS)
        sm      (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows), r0

@ot_early_ret:
        return
endfunction

.endif ; __CB_OBJ_PROJ_I__
