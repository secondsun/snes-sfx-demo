; ==============================================================================
; cb_otraffic.s — FX3-Offloaded Pass 2 OBJ Traffic AI & OAM Sync (8 Slots)
;
; Splits the traffic vehicle pipeline cleanly across 65816 + SuperFX 3:
;   - cb_otraffic_tick (65816, < 0.45 ms/frame):
;       * Steps up to CB_MAX_TRAFFIC (8) concurrent AI vehicles (speed/Z update,
;         lane-passing AI, overtake +2,000 pts, Ferrari bump collision)
;       * Selects authentic unquantized descriptor ID (150..197) + HFLIP
;       * Streams tiny 16-byte CbRawTraffic entries to $70:F100 and writes count
;         to CannonballSceneDesc+$5C (CB_DESC_RAW_TRAFFIC_CNT) for FX3!
;   - cb_obj_project_traffic (FX3 Pass 1, < 0.25 ms/frame in src/gsu/cb_obj_proj.i):
;       * Projects native 256x176 dimensions, hill-crest clip_y, nearest-first
;         sort, and 5-row x 16-col OBJ arena allocation with zero 1-frame lag,
;         writing $70:F000 (CbObjVehicleCmd) and $70:F200 (CbObjOamOut).
;   - cb_otraffic_sync_oam (65816 after Pass 1, < 0.15 ms/frame):
;       * Reads FX3-sorted CbObjOamOut ($70:F200), allocates dynamic OBJ Pal 3..7
;         (calling cb_pal_set_obj_vehicle_pal ONLY on palette miss), and fills
;         cb_obj_veh_oam_list (12 B/entry) for cb_ppu_oam.s!
; ==============================================================================

.include "cb_gameplay_defs.i"

.export cb_otraffic_sync_oam

; Traffic slot layout (16 bytes per slot, CB_MAX_TRAFFIC = 8 -> 128 B)
CB_TRF_ACTIVE           = 0             ; word: 0=free, 1=active
CB_TRF_ZVAL             = 2             ; word: Q8.8 z_half ($0000..$FFFF, hi=0..255)
CB_TRF_XW               = 4             ; signed word: current lane world X
CB_TRF_TARGET_XW        = 6             ; signed word: desired passing lane X
CB_TRF_SPEED            = 8             ; word: cruise speed (100..163 km/h)
CB_TRF_VEH_TYPE         = 10            ; byte: vehicle class (0..5)
CB_TRF_ROAD_SIDE        = 11            ; byte: highway anchor (0=Road 0 / LHS, 1=Road 1 / RHS)
CB_TRF_PAL_IDX          = 12            ; word: index into cb_obj_vehicle_pals
CB_TRF_LANE_CD          = 14            ; byte: lane change cooldown (0..255)
CB_TRF_BUMPED           = 15            ; byte: 1 if already bumped Ferrari this pass
CB_TRF_STRIDE           = 16

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_traffic_slots:       .res (CB_MAX_TRAFFIC * CB_TRF_STRIDE)
cb_traffic_active_cnt:  .res 2
cb_trf_spawn_timer:     .res 2
cb_trf_target_cnt:      .res 2

; Exported nearest-first OBJ OAM list read by cb_latch_ferrari_oam (cb_ppu_oam.s)
cb_obj_veh_oam_cnt:     .res 2
cb_obj_veh_oam_list:    .res (CB_MAX_OBJ_VEHICLES * CB_OBJ_OAM_STRIDE)

; Dynamic OBJ Pal 3..7 cache (maps OAM slot s=0..4 -> cb_obj_vehicle_pals index)
cb_trf_oam_pal_id:      .res 5
cb_trf_pal_used:        .res 5

; Frame-local scratch (main loop only, never touched by IRQ/NMI)
cb_trf_cur_off:         .res 2
cb_trf_rel_sp:          .res 2
cb_trf_tmp:             .res 2
cb_trf_tmp2:            .res 2
cb_trf_car_x_rel:       .res 2          ; Car X relative to active highway center
cb_trf_raw_cnt:         .res 2
cb_trf_raw_off:         .res 2
cb_trf_oam_off:         .res 2
cb_trf_alloc_pal:       .res 2
cb_trf_spawn_side:      .res 2          ; Alternating spawn highway (0=Road 0, 1=Road 1)
cb_trf_cur_side:        .res 2          ; Current slot road_side (0 or 1)

; ==============================================================================
; RODATA Segment (Bank $80 FastROM — directly indexed via DB = $80)
; ==============================================================================
.segment "RODATA"

cb_trf_lane_tbl:
        .word .loword(-96), .loword(0), .loword(96), .loword(0)

.if CB_ASSETS_SYNTHETIC
cb_trf_synth_desc_tbl:
        .word 5, 6, 13, 14, 21, 22      ; traffic_porsche / traffic_beetle variants
.endif

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; _cb_trf_pick_pal_for_veh (internal, ROM2 — A16, I16, DB=$80)
; Picks an authentic TRAFFIC_PROPS palette index into cb_obj_vehicle_pals for
; vehicle class A (0..5) using cb_eng_rng for color variety (0 -> primary).
; In:  A (16-bit) = veh_type (0..5), Y = 0 for primary or non-zero for random
; Out: A (16-bit) = pal_idx (0..CB_OBJ_VEH_PAL_COUNT-1)
; ------------------------------------------------------------------------------
_cb_trf_pick_pal_for_veh:
        RW_assume a16i16
        cmp     #6
        bcc     @vt_ok
        lda     #$0000
@vt_ok:
        asl     a
        asl     a
        asl     a                               ; veh_type * 8
        tax
        lda     f:cb_traffic_veh_pals_tbl,x
        and     #$00FF                          ; count (1..7)
        beq     @pal_zero
        cpy     #$0000
        beq     @pick_first
        sta     a:cb_trf_tmp2                   ; save count
        ; variant = rng % count (fast repeated subtract, count <= 7)
        lda     a:cb_eng_rng
        and     #$0007
@mod_loop:
        cmp     a:cb_trf_tmp2
        bcc     @mod_ok
        sec
        sbc     a:cb_trf_tmp2
        bra     @mod_loop
@mod_ok:
        clc
        adc     #$0001                          ; skip byte 0 (count)
        sta     a:cb_trf_tmp2
        txa
        clc
        adc     a:cb_trf_tmp2
        tax
        lda     f:cb_traffic_veh_pals_tbl,x
        and     #$00FF
        rts
@pick_first:
        lda     f:cb_traffic_veh_pals_tbl + 1,x
        and     #$00FF
        rts
@pal_zero:
        lda     #$0000
        rts

; ------------------------------------------------------------------------------
; cb_otraffic_init
; Clears all 8 traffic slots, initializes dynamic OBJ Pal 3..7 cache to match
; boot cb_oam_pals (indices 0..4), and places 4 iconic Stage 1 traffic cars
; ahead on the Coconut Beach 6-lane straightaway.
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_otraffic_init:
        RW_push set:a8i16
        RW a16
        ldx     #$0000
@clr_loop:
        stz     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        txa
        clc
        adc     #CB_TRF_STRIDE
        tax
        cpx     #(CB_MAX_TRAFFIC * CB_TRF_STRIDE)
        bcc     @clr_loop

        stz     a:cb_obj_veh_oam_cnt
        lda     #$0000
        sta     f:CB_DESC_LONG + CB_DESC_RAW_TRAFFIC_CNT
        lda     #4
        sta     a:cb_traffic_active_cnt
        lda     #5
        sta     a:cb_trf_target_cnt
        lda     #64
        sta     a:cb_trf_spawn_timer
        lda     #$0001                          ; First race spawn flips 1->0 (Road 0)!
        sta     a:cb_trf_spawn_side

        ; Boot cb_oam_pals pre-loads OBJ Pal 3..7 with cb_obj_vehicle_pals[0..4]
        RW a8
        lda     #0
        sta     a:cb_trf_oam_pal_id + 0
        lda     #1
        sta     a:cb_trf_oam_pal_id + 1
        lda     #2
        sta     a:cb_trf_oam_pal_id + 2
        lda     #3
        sta     a:cb_trf_oam_pal_id + 3
        lda     #4
        sta     a:cb_trf_oam_pal_id + 4
        RW a16

        ; Authentic CannonBall OTraffic::init_stage1_traffic():
        ; All 4 Stage 1 start-line cars start on Road 1 (CB_TRF_ROAD_SIDE = 1, right highway)!
        ; Zero cars start on Road 0 (player's highway) until after median foliage (~seg >= 64).
        ; Slot 0: Porsche (veh 5, road_side=1 -> $0105) right highway (z_half = 128)
        ldx     #(0 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(128 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #96
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #118
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #$0105                          ; veh_type=5 (lo), road_side=1 (hi)
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     #5
        ldy     #$0000
        phx
        jsr     _cb_trf_pick_pal_for_veh
        plx
        sta     a:cb_traffic_slots + CB_TRF_PAL_IDX,x
        lda     #$0060                          ; lane_cd = 96, bumped = 0
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x

        ; Slot 1: Beetle (veh 2, road_side=1 -> $0102) right highway (z_half = 160)
        ldx     #(1 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(160 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #.loword(-96)
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #110
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #$0102                          ; veh_type=2 (lo), road_side=1 (hi)
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     #2
        ldy     #$0000
        phx
        jsr     _cb_trf_pick_pal_for_veh
        plx
        sta     a:cb_traffic_slots + CB_TRF_PAL_IDX,x
        lda     #$0070
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x

        ; Slot 2: Corvette (veh 4, road_side=1 -> $0104) right highway (z_half = 96)
        ldx     #(2 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(96 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #0
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #126
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #$0104                          ; veh_type=4 (lo), road_side=1 (hi)
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     #4
        ldy     #$0000
        phx
        jsr     _cb_trf_pick_pal_for_veh
        plx
        sta     a:cb_traffic_slots + CB_TRF_PAL_IDX,x
        lda     #$0080
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x

        ; Slot 3: BMW (veh 3, road_side=1 -> $0103) right highway (z_half = 64)
        ldx     #(3 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(64 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #.loword(-96)
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #134
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #$0103                          ; veh_type=3 (lo), road_side=1 (hi)
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     #3
        ldy     #$0000
        phx
        jsr     _cb_trf_pick_pal_for_veh
        plx
        sta     a:cb_traffic_slots + CB_TRF_PAL_IDX,x
        lda     #$0090
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_trf_try_spawn (internal, ROM2 — A16, I16, DB=$80)
; Spawns a new AI traffic vehicle at horizon (z_half = 14) with strict anti-
; bunching Z-gap (>= 56 on same road_side) and alternating Road 0 / Road 1 side.
; ------------------------------------------------------------------------------
_cb_trf_try_spawn:
        RW_assume a16i16
        lda     a:cb_traffic_active_cnt
        cmp     a:cb_trf_target_cnt
        bcs     @sp_exit

        ; Determine target highway side (0=Road 0, 1=Road 1) from road_ctrl
        lda     a:cb_eng_road_ctrl
        cmp     #CB_ROAD_R0
        beq     @sp_force_r0
        cmp     #CB_ROAD_R0_SPLIT
        beq     @sp_force_r0
        cmp     #CB_ROAD_R1
        beq     @sp_force_r1
        cmp     #CB_ROAD_R1_SPLIT
        beq     @sp_force_r1
        ; Dual road: alternate 0 <-> 1 (authentic OTraffic::spawn_location & 1)
        lda     a:cb_trf_spawn_side
        eor     #$0001
        sta     a:cb_trf_spawn_side
        bra     @sp_side_ok
@sp_force_r0:
        lda     #$0000
        bra     @sp_side_ok
@sp_force_r1:
        lda     #$0001
@sp_side_ok:
        sta     a:cb_trf_cur_side

        ; Anti-bunching horizon gap guard: abort if ANY active car on same road_side
        ; is still near the horizon (z_half < 56)!
        ldx     #$0000
@gap_chk:
        lda     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        beq     @gap_next
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        xba
        and     #$00FF
        cmp     a:cb_trf_cur_side
        bne     @gap_next
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
        cmp     #(56 << 8)
        bcc     @sp_retry_soon                  ; Too close to horizon -> wait before spawning!
@gap_next:
        txa
        clc
        adc     #CB_TRF_STRIDE
        tax
        cpx     #(CB_MAX_TRAFFIC * CB_TRF_STRIDE)
        bcc     @gap_chk

        ldx     #$0000
@find_free:
        lda     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        beq     @do_spawn
        txa
        clc
        adc     #CB_TRF_STRIDE
        tax
        cpx     #(CB_MAX_TRAFFIC * CB_TRF_STRIDE)
        bcc     @find_free
@sp_exit:
        rts

@sp_retry_soon:
        lda     #20
        sta     a:cb_trf_spawn_timer
        rts

@do_spawn:
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(14 << 8)                      ; Start tiny at horizon (z_half = 14, zero pop-in!)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x

        phx
        jsl     cb_engine_next_rng
        plx
        and     #$0003
        asl     a
        tay
        lda     a:cb_trf_lane_tbl,y
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x

        ; Cruise speed = 96 + (rng & 31) -> 96..127 km/h, capped <= ferrari_speed - 32
        ; so spawned traffic approaches smoothly instead of stalling/receding at horizon!
        lda     a:cb_eng_rng
        lsr     a
        lsr     a
        and     #$001F
        clc
        adc     #96
        sta     a:cb_trf_tmp
        lda     a:cb_ferrari_speed
        sec
        sbc     #32
        cmp     #80
        bcs     @sp_cap_ok
        lda     #80
@sp_cap_ok:
        cmp     a:cb_trf_tmp
        bcs     @sp_spd_ok
        sta     a:cb_trf_tmp
@sp_spd_ok:
        lda     a:cb_trf_tmp
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x

        ; Vehicle class 0..5: (rng >> 8) mod 6; pack road_side in high byte!
        lda     a:cb_eng_rng
        xba
        and     #$0007
        cmp     #6
        bcc     @vt_ok
        sec
        sbc     #6
@vt_ok:
        sta     a:cb_trf_tmp                    ; save pure veh_type (0..5)
        lda     a:cb_trf_cur_side
        xba                                     ; road_side << 8
        ora     a:cb_trf_tmp
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     a:cb_trf_tmp
        phx
        ldy     #$0001                          ; Random authentic TRAFFIC_PROPS color variant!
        jsr     _cb_trf_pick_pal_for_veh
        plx
        sta     a:cb_traffic_slots + CB_TRF_PAL_IDX,x

        lda     #$0050                          ; lane_cd = 80, bumped = 0
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        inc     a:cb_traffic_active_cnt
        rts

; ------------------------------------------------------------------------------
; _cb_trf_alloc_obj_pal (internal, ROM2 — A16, I16, DB=$80)
; Maps a traffic vehicle's palette index (0..CB_OBJ_VEH_PAL_COUNT-1) onto
; dynamic OBJ Pal slot 3..7, calling cb_pal_set_obj_vehicle_pal ONLY on miss!
; In:  A (16-bit) = pal_idx, Y (16-bit) = veh_type (0..5)
; Out: A (16-bit) = oam_pal (3..7)
; ------------------------------------------------------------------------------
_cb_trf_alloc_obj_pal:
        RW_assume a16i16
        sta     a:cb_trf_alloc_pal              ; desired pal_idx
        sty     a:cb_trf_tmp2                   ; fallback veh_type

        RW a8
        ; 1. Exact cache hit across slots 0..4?
        ldx     #$0000
@hit_loop:
        lda     a:cb_trf_oam_pal_id,x
        cmp     a:cb_trf_alloc_pal
        beq     @slot_hit
        inx
        cpx     #5
        bcc     @hit_loop

        ; 2. Cache miss: claim first slot not yet used this frame!
        ldx     #$0000
@free_loop:
        lda     a:cb_trf_pal_used,x
        beq     @claim_slot
        inx
        cpx     #5
        bcc     @free_loop

        ; 3. All 5 OBJ Pal slots already in use by 5 closer cars: graceful reuse
        lda     a:cb_trf_tmp2
        cmp     #5
        bcc     @fb_ok
        sec
        sbc     #5
@fb_ok:
        clc
        adc     #CB_OAM_PAL_VEH_BASE
        RW a16
        and     #$0007
        rts

@slot_hit:
        RW_assume a8
        lda     #$01
        sta     a:cb_trf_pal_used,x
        txa
        clc
        adc     #CB_OAM_PAL_VEH_BASE
        RW a16
        and     #$0007
        rts

@claim_slot:
        RW_assume a8
        lda     #$01
        sta     a:cb_trf_pal_used,x
        lda     a:cb_trf_alloc_pal
        sta     a:cb_trf_oam_pal_id,x
        txa
        clc
        adc     #CB_OAM_PAL_VEH_BASE            ; A = OAM pal slot (3..7)
        pha
        ldx     a:cb_trf_alloc_pal              ; X = pal_idx in cb_obj_vehicle_pals
        jsl     cb_pal_set_obj_vehicle_pal
        pla
        RW a16
        and     #$0007
        rts

; Reset libSFX static width tracker after internal a16i16 helpers above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_otraffic_tick
; Steps all 8 AI traffic vehicles (Z movement, lane passing, spawning, Ferrari
; bump collision), selects authentic descriptor IDs (150..197) + HFLIP, and
; writes tiny 16-byte CbRawTraffic entries to $70:F100 + count to $70:025C for
; FX3 Pass 1 cb_obj_project_traffic (< 0.45 ms on 65816!).
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_otraffic_tick:
        RW_push set:a8i16
        RW a16

        ; 0) Authentic OutRun scoring guards (immediately after _cb_advance_course_progress):
        ;    - Keep score at 0 during Attract / Music Select / Countdown (zero drops on race start!)
        ;    - Award 0 distance points while cb_ferrari_offroad != 0!
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @chk_offroad_score
        cmp     #CB_GS_GOAL
        bcs     @after_score_guard              ; Preserve earned score on Goal / GameOver / NameEntry
        stz     a:cb_eng_score_lo
        stz     a:cb_eng_score_hi
        bra     @after_score_guard

@chk_offroad_score:
        lda     a:cb_ferrari_offroad_sub
        beq     @after_score_guard
        ; Subtract exact (speed >> 3) added by _cb_advance_course_progress (guard underflow)
        lda     a:cb_eng_score_lo
        sec
        sbc     a:cb_ferrari_offroad_sub
        sta     a:cb_eng_score_lo
        bcs     @off_sc_clr
        lda     a:cb_eng_score_hi
        beq     @off_sc_zero
        dec     a
        sta     a:cb_eng_score_hi
        bra     @off_sc_clr
@off_sc_zero:
        stz     a:cb_eng_score_lo
@off_sc_clr:
        stz     a:cb_ferrari_offroad_sub

@after_score_guard:
        ; Scale target concurrent traffic by stage pyramid level (5..8)
        lda     a:cb_eng_stage_level
        clc
        adc     #5
        cmp     #CB_MAX_TRAFFIC
        bcc     @tgt_ok
        lda     #CB_MAX_TRAFFIC
@tgt_ok:
        sta     a:cb_trf_target_cnt

        ; Periodic spawning when player is actively racing/cruising (speed >= 120 km/h)
        ; Stage 1 grace period: no Road 0 spawning until seg >= 64 (2nd-3rd median foliage wave!)
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @chk_spawn_seg
        cmp     #CB_GS_ATTRACT
        bne     @skip_spawn
@chk_spawn_seg:
        lda     a:cb_eng_stage
        bne     @chk_spawn_spd
        lda     a:cb_eng_road_seg
        cmp     #64
        bcc     @skip_spawn
@chk_spawn_spd:
        lda     a:cb_ferrari_speed
        cmp     #120
        bcc     @skip_spawn
        dec     a:cb_trf_spawn_timer
        bne     @skip_spawn
        lda     #64                             ; Authentic OutRun 32 ticks @ 30fps = 64 @ 60fps
        sta     a:cb_trf_spawn_timer
        jsr     _cb_trf_try_spawn

@skip_spawn:
        stz     a:cb_traffic_active_cnt
        stz     a:cb_trf_raw_cnt
        stz     a:cb_trf_raw_off
        ldx     #$0000

@trf_chk:
        lda     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        bne     @trf_active
@trf_next_fast:
        txa
        clc
        adc     #CB_TRF_STRIDE
        tax
        cpx     #(CB_MAX_TRAFFIC * CB_TRF_STRIDE)
        bcc     @trf_chk
        brl     @commit_raw_cnt

@trf_active:
        inc     a:cb_traffic_active_cnt

        ; Extract per-slot road_side (0=Road 0, 1=Road 1) and compute player's relative X
        ; to THIS car's highway (exact otraffic.cpp:479-484 match; zero phantom collisions!)
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        xba
        and     #$00FF
        sta     a:cb_trf_cur_side
        lda     a:cb_eng_road_ctrl
        cmp     #CB_ROAD_BOTH_P0
        bcc     @cxr_single
        lda     a:cb_trf_cur_side
        bne     @cxr_rhs
        lda     a:cb_car_x
        clc
        adc     a:cb_eng_road_width             ; Road 0 center is at -road_width -> car_x + rw
        bra     @cxr_st
@cxr_rhs:
        lda     a:cb_car_x
        sec
        sbc     a:cb_eng_road_width             ; Road 1 center is at +road_width -> car_x - rw
        bra     @cxr_st
@cxr_single:
        lda     a:cb_car_x
@cxr_st:
        sta     a:cb_trf_car_x_rel

        ; Freeze traffic Z/AI during GET READY! countdown & Music Select (otraffic.cpp:114-119)
        ; so the Stage 1 right-highway cars stay staged beside Start Line until GO!
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @do_trf_step
        cmp     #CB_GS_ATTRACT
        beq     @do_trf_step
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
        xba
        and     #$00FF
        sta     z:cb_proj_z_half
        brl     @emit_trf

@do_trf_step:
        ; Relative speed = cb_ferrari_speed - traffic_speed (signed)
        lda     a:cb_ferrari_speed
        sec
        sbc     a:cb_traffic_slots + CB_TRF_SPEED,x
        sta     a:cb_trf_rel_sp
        beq     @z_unchanged

        ; dz = ((|rel_sp| >> 1) * max(12, z_half)) >> 4
        bpl     @rel_pos
        eor     #$FFFF
        inc     a
@rel_pos:
        lsr     a
        cmp     #255
        bcc     @rs_ok
        lda     #255
@rs_ok:
        RW a8
        sta     WRMPYA
        lda     a:cb_traffic_slots + CB_TRF_ZVAL + 1,x
        cmp     #12
        bcs     @zh_ok
        lda     #12
@zh_ok:
        sta     WRMPYB
        RW a16
        lda     a:cb_trf_rel_sp
        tay
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        bne     @dz_nz
        lda     #$0004
@dz_nz:
        sta     a:cb_trf_tmp

        tya
        bmi     @z_pull_away

        ; Player faster -> traffic approaches camera (+dz)
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
        clc
        adc     a:cb_trf_tmp
        bcs     @overtaken
        cmp     #$FF00
        bcc     @z_store
@overtaken:
        stz     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        dec     a:cb_traffic_active_cnt
        stx     a:cb_trf_cur_off
        lda     #20000                          ; Authentic OutRun 20,000-pt overtake bonus!
        jsl     cb_engine_add_score
        ldx     a:cb_trf_cur_off
        brl     @trf_next_fast

@z_pull_away:
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
        sec
        sbc     a:cb_trf_tmp
        bcc     @receded
        cmp     #(10 << 8)
        bcs     @z_store
@receded:
        stz     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        dec     a:cb_traffic_active_cnt
        brl     @trf_next_fast

@z_unchanged:
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
@z_store:
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        xba
        and     #$00FF
        sta     z:cb_proj_z_half

        ; Passing / lane-change AI (byte cooldown at CB_TRF_LANE_CD)
        RW a8
        lda     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        beq     @maybe_change_lane
        dec     a
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        RW a16
        bra     @glide_lane

@maybe_change_lane:
        RW_assume a8
        lda     #90
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        RW a16
        lda     z:cb_proj_z_half
        cmp     #130
        bcs     @glide_lane
        phx
        jsl     cb_engine_next_rng
        plx
        and     #$0003
        asl     a
        tay
        lda     a:cb_trf_lane_tbl,y
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x

@glide_lane:
        lda     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        sec
        sbc     a:cb_traffic_slots + CB_TRF_XW,x
        beq     @chk_trf_col
        bmi     @glide_l
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        clc
        adc     #2
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        bra     @chk_trf_col
@glide_l:
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        sec
        sbc     #2
        sta     a:cb_traffic_slots + CB_TRF_XW,x

@chk_trf_col:
        ; Collision check against Ferrari (z_half in [210..245], |xw + car_x| < 72)
        RW a8
        lda     a:cb_traffic_slots + CB_TRF_BUMPED,x
        bne     @emit_trf_a8
        RW a16
        lda     z:cb_proj_z_half
        cmp     #210
        bcc     @emit_trf
        cmp     #246
        bcs     @emit_trf
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        clc
        adc     a:cb_trf_car_x_rel
        sta     a:cb_trf_tmp
        bpl     @tc_abs
        eor     #$FFFF
        inc     a
@tc_abs:
        cmp     #72
        bcs     @emit_trf
        RW a8
        lda     #$01
        sta     a:cb_traffic_slots + CB_TRF_BUMPED,x
        sta     a:cb_crash_is_traffic           ; Traffic hits NEVER cause airborne flip!
        RW a16
        stx     a:cb_trf_cur_off
        lda     a:cb_trf_tmp
        bpl     @trf_push_l
        lda     #$0001
        bra     @trf_bump
@trf_push_l:
        lda     #$FFFF
@trf_bump:
        jsl     cb_oferrari_bump
        ldx     a:cb_trf_cur_off
        bra     @emit_trf

@emit_trf_a8:
        RW_assume a8
        RW a16
@emit_trf:
        ; Select raw unquantized traffic descriptor (150..197) + turning/incline + HFLIP
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        sta     z:cb_proj_xw
        clc
        adc     a:cb_trf_car_x_rel
        sta     a:cb_trf_tmp

        lda     #CB_SPR_FLAG_ENABLED
        sta     z:cb_proj_flags
        lda     a:cb_trf_tmp
        bpl     @ang_mag
        eor     #$FFFF
        inc     a
        pha
        lda     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_ENABLED)
        sta     z:cb_proj_flags
        pla
@ang_mag:
        cmp     #120
        bcc     @ang_chk2
        ldy     #$0003
        bra     @pick_desc
@ang_chk2:
        cmp     #56
        bcc     @ang_chk1
        ldy     #$0002
        bra     @pick_desc
@ang_chk1:
        cmp     #16
        bcc     @ang_zero
        ldy     #$0001
        bra     @pick_desc
@ang_zero:
        ldy     #$0000

@pick_desc:
.if CB_ASSETS_SYNTHETIC
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        and     #$00FF
        asl     a
        tay
        lda     a:cb_trf_synth_desc_tbl,y
        sta     z:cb_proj_desc_id
.else
        tya
        ldy     a:cb_eng_incline
        cpy     #2
        bne     @no_uphill_fr
        clc
        adc     #4
@no_uphill_fr:
        sta     a:cb_trf_tmp
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        and     #$00FF
        asl     a
        asl     a
        asl     a                               ; veh_type * 8
        clc
        adc     #CB_SPR_TRAFFIC_BASE            ; + 150
        clc
        adc     a:cb_trf_tmp
        sta     z:cb_proj_desc_id
.endif

        ; Stream 16-byte CbRawTraffic entry to $70:F100 + cb_trf_raw_off
        ; (Y = slot byte offset in cb_traffic_slots, X = byte offset in $70:F100)
        txy
        ldx     a:cb_trf_raw_off
        lda     z:cb_proj_desc_id
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::desc_id,x
        lda     z:cb_proj_xw
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::xw,x
        lda     z:cb_proj_z_half
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::z_half,x
        lda     z:cb_proj_flags
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::flags,x
        lda     a:cb_traffic_slots + CB_TRF_PAL_IDX,y
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::pal_idx,x
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,y
        and     #$00FF
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::veh_type,x
        lda     a:cb_trf_cur_side               ; 0=Road 0 (LHS), 1=Road 1 (RHS)
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::road_side,x
        lda     #$0000
        sta     f:CB_RAW_TRAFFIC_LONG + CbRawTraffic::reserved,x

        txa
        clc
        adc     #.sizeof(CbRawTraffic)
        sta     a:cb_trf_raw_off
        inc     a:cb_trf_raw_cnt
        tyx
        brl     @trf_next_fast

@commit_raw_cnt:
        lda     a:cb_trf_raw_cnt
        sta     f:CB_DESC_LONG + CB_DESC_RAW_TRAFFIC_CNT
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_otraffic_sync_oam
; Reads FX3 Pass 1 projection results from CannonballSceneDesc ($70:0218/+$1A)
; and sorted CbObjOamOut ($70:F200), updates dynamic OBJ Pal 3..7 ONLY on cache
; miss, and populates the 12-byte cb_obj_veh_oam_list entries for cb_ppu_oam.s.
; Called by main.s right AFTER Pass 1 cb_launch_gsu_frame returns (GSU_SCMR=$00),
; BEFORE cb_launch_gsu_obj_pass / cb_latch_ferrari_oam (< 0.15 ms on 65816!).
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_otraffic_sync_oam:
        RW_push set:a8i16
        RW a16

        ; Mirror FX3-computed obj_veh_count & obj_tile_rows into engine & OAM state
        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_veh_count
        cmp     #CB_MAX_OBJ_VEHICLES
        bcc     @cnt_ok
        lda     #CB_MAX_OBJ_VEHICLES
@cnt_ok:
        sta     a:cb_eng_obj_veh_count
        sta     a:cb_obj_veh_oam_cnt
        sta     a:cb_trf_tmp                    ; remaining vehicles loop count

        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_tile_rows
        sta     a:cb_eng_obj_tile_rows

        lda     a:cb_trf_tmp
        bne     @has_vehicles
        brl     @sync_done

@has_vehicles:
        ; Reset per-frame OBJ Pal 3..7 usage flags
        RW a8
        stz     a:cb_trf_pal_used + 0
        stz     a:cb_trf_pal_used + 1
        stz     a:cb_trf_pal_used + 2
        stz     a:cb_trf_pal_used + 3
        stz     a:cb_trf_pal_used + 4
        RW a16

        ldx     #$0000                          ; X = byte offset in $70:F200 (step 16)
        ldy     #$0000                          ; Y = byte offset in cb_obj_veh_oam_list (step 12)

@sync_loop:
        ; Copy sorted CbObjOamOut ($70:F200, X) -> 12-byte cb_obj_veh_oam_list (Y) directly
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::sx,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_SX,y
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::sy,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_SY,y
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::w,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_W,y
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::h,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_H,y
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::z_bucket,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_ZBUCK,y

        RW a8
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::tile_off,x
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_TILE,y

        ; Fast unrolled 5-slot OBJ Pal 3..7 cache hit check (zero jsr on 99.9% hits!)
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::pal_idx,x
        cmp     a:cb_trf_oam_pal_id + 0
        beq     @pal_hit0
        cmp     a:cb_trf_oam_pal_id + 1
        beq     @pal_hit1
        cmp     a:cb_trf_oam_pal_id + 2
        beq     @pal_hit2
        cmp     a:cb_trf_oam_pal_id + 3
        beq     @pal_hit3
        cmp     a:cb_trf_oam_pal_id + 4
        beq     @pal_hit4

        ; Cache miss: preserve X/Y and invoke full allocator
        stx     a:cb_trf_cur_off
        sty     a:cb_trf_oam_off
        RW a16
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::veh_type,x
        tay
        lda     f:CB_OBJ_OAM_OUT_LONG + CbObjOamOut::pal_idx,x
        jsr     _cb_trf_alloc_obj_pal           ; A = oam_pal (3..7)
        RW a8
        asl     a
        ora     #CB_OAM_ATTR_PRIO2
        ldx     a:cb_trf_cur_off
        ldy     a:cb_trf_oam_off
        bra     @pal_st_attr

@pal_hit0:
        lda     #$01
        sta     a:cb_trf_pal_used + 0
        lda     #(((CB_OAM_PAL_VEH_BASE + 0) << 1) | CB_OAM_ATTR_PRIO2)
        bra     @pal_st_attr
@pal_hit1:
        lda     #$01
        sta     a:cb_trf_pal_used + 1
        lda     #(((CB_OAM_PAL_VEH_BASE + 1) << 1) | CB_OAM_ATTR_PRIO2)
        bra     @pal_st_attr
@pal_hit2:
        lda     #$01
        sta     a:cb_trf_pal_used + 2
        lda     #(((CB_OAM_PAL_VEH_BASE + 2) << 1) | CB_OAM_ATTR_PRIO2)
        bra     @pal_st_attr
@pal_hit3:
        lda     #$01
        sta     a:cb_trf_pal_used + 3
        lda     #(((CB_OAM_PAL_VEH_BASE + 3) << 1) | CB_OAM_ATTR_PRIO2)
        bra     @pal_st_attr
@pal_hit4:
        lda     #$01
        sta     a:cb_trf_pal_used + 4
        lda     #(((CB_OAM_PAL_VEH_BASE + 4) << 1) | CB_OAM_ATTR_PRIO2)

@pal_st_attr:
        sta     a:cb_obj_veh_oam_list + CB_OBJ_OAM_ATTR,y
        RW a16

        txa
        clc
        adc     #.sizeof(CbObjOamOut)
        tax
        tya
        clc
        adc     #CB_OBJ_OAM_STRIDE
        tay

        dec     a:cb_trf_tmp
        beq     @sync_done
        brl     @sync_loop

@sync_done:
        RW_pull
        rtl
