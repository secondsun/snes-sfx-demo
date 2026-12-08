; ==============================================================================
; cb_otraffic.s — Stage 1 AI Traffic Vehicles (6 Slots, Passing AI & Projection)
;
; Manages up to 6 active AI traffic vehicles on Stage 1 lanes:
;   - Real Rev B (CB_ASSETS_SYNTHETIC == 0): 6 vehicles x 8 frames (desc 150..197:
;     Lorry, Pickup, Beetle, BMW, Corvette, Porsche — 4 turning + 4 uphill views!)
;   - Synthetic  (CB_ASSETS_SYNTHETIC == 1): cycles traffic_porsche & traffic_beetle
;     descriptors (5, 6, 13, 14, 21, 22)
;   - Lane speed & passing AI (rear faster car smoothly changes lanes around
;     slower ahead vehicle)
;   - Overtake score bonus (+2,000 pts) & collision bump rebound with Ferrari
;   - Uses Q8.8 z_half fixed-point Z-advance & direct A16 cb_eng_project_and_emit
; ==============================================================================

.include "cb_engine_defs.i"

; Traffic slot layout (16 bytes per slot, CB_MAX_TRAFFIC = 6 -> 96 B)
; CB_TRF_ZVAL is Q8.8 fixed point of z_half (high byte = z_half = 0..255).
CB_TRF_ACTIVE           = 0             ; word: 0=free, 1=active
CB_TRF_ZVAL             = 2             ; word: Q8.8 z_half ($0000..$FFFF, hi=0..255)
CB_TRF_XW               = 4             ; signed word: current lane world X
CB_TRF_TARGET_XW        = 6             ; signed word: desired passing lane X
CB_TRF_SPEED            = 8             ; word: cruise speed (100..163 km/h)
CB_TRF_VEH_TYPE         = 10            ; word: vehicle class (0..5)
CB_TRF_LANE_CD          = 12            ; word: lane change cooldown
CB_TRF_BUMPED           = 14            ; word: 1 if already bumped Ferrari this pass
CB_TRF_STRIDE           = 16

CB_TRAFFIC_TARGET_CNT   = 3             ; Keep 3 concurrent AI cars active (max 6) for <=20 dirty cols

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_traffic_slots:       .res (CB_MAX_TRAFFIC * CB_TRF_STRIDE)
cb_traffic_active_cnt:  .res 2
cb_trf_spawn_timer:     .res 2
cb_trf_cur_off:         .res 2
cb_trf_rel_sp:          .res 2
cb_trf_tmp:             .res 2

; ==============================================================================
; RODATA Segment (Bank $80 FastROM — directly indexed via DB = $80)
; ==============================================================================
.segment "RODATA"

cb_trf_lane_tbl:
        .word .loword(-104), .loword(-24), .loword(56), .loword(128)

.if CB_ASSETS_SYNTHETIC
cb_trf_synth_desc_tbl:
        .word 5, 6, 13, 14, 21, 22      ; traffic_porsche / traffic_beetle variants
.endif

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_otraffic_init
; Clears all 6 traffic slots and pre-places 3 iconic Stage 1 traffic vehicles
; ahead on the Coconut Beach 6-lane start so Frame 0 immediately showcases live
; traffic ahead of the Ferrari!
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

        lda     #3
        sta     a:cb_traffic_active_cnt
        lda     #40
        sta     a:cb_trf_spawn_timer

        ; Slot 0: Porsche ahead on right-center lane (z_half = 88 -> z_hi = 176)
        ldx     #(0 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(88 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #72
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #130
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #5                              ; Porsche
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        stz     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        stz     a:cb_traffic_slots + CB_TRF_BUMPED,x

        ; Slot 1: Beetle ahead on left lane (z_half = 58 -> z_hi = 116)
        ldx     #(1 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(58 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #.loword(-84)
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #110
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #2                              ; Beetle
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        stz     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        stz     a:cb_traffic_slots + CB_TRF_BUMPED,x

        ; Slot 2: Corvette further ahead on far right lane (z_half = 31 -> z_hi = 62)
        ldx     #(2 * CB_TRF_STRIDE)
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(31 << 8)
        sta     a:cb_traffic_slots + CB_TRF_ZVAL,x
        lda     #136
        sta     a:cb_traffic_slots + CB_TRF_XW,x
        sta     a:cb_traffic_slots + CB_TRF_TARGET_XW,x
        lda     #142
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x
        lda     #4                              ; Corvette
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        stz     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        stz     a:cb_traffic_slots + CB_TRF_BUMPED,x

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_trf_try_spawn (internal, ROM2 — A16, I16, DB=$80)
; Spawns a new AI traffic vehicle at horizon (z_half = 14) into first free slot.
; ------------------------------------------------------------------------------
_cb_trf_try_spawn:
        RW_assume a16i16
        lda     a:cb_traffic_active_cnt
        cmp     #CB_TRAFFIC_TARGET_CNT
        bcs     @sp_exit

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

@do_spawn:
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        lda     #(14 << 8)                      ; Start at horizon (z_half = 14)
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

        ; Cruise speed = 100 + (rng & 63) -> 100..163 km/h
        lda     a:cb_eng_rng
        lsr     a
        lsr     a
        and     #$003F
        clc
        adc     #100
        sta     a:cb_traffic_slots + CB_TRF_SPEED,x

        ; Vehicle class 0..5: (rng >> 8) mod 6
        lda     a:cb_eng_rng
        xba
        and     #$0007
        cmp     #6
        bcc     @vt_ok
        sec
        sbc     #6
@vt_ok:
        sta     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        lda     #45
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        stz     a:cb_traffic_slots + CB_TRF_BUMPED,x
        inc     a:cb_traffic_active_cnt
        rts

; Reset libSFX static width tracker after internal a16i16 helper above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_otraffic_tick
; Steps all 6 AI traffic vehicles (Q8.8 z_half movement, passing lane changes,
; player collision rebound, overtake score bonus) and emits CbSpriteCmds via
; direct A16 cb_eng_project_and_emit.
; Preconditions: GSU_SCMR = $00, DB = $80.
; ------------------------------------------------------------------------------
cb_otraffic_tick:
        RW_push set:a8i16
        RW a16

        ; Periodic spawning when player is moving (speed >= 50 km/h)
        lda     a:cb_ferrari_speed
        cmp     #50
        bcc     @skip_spawn
        dec     a:cb_trf_spawn_timer
        bne     @skip_spawn
        lda     #50
        sta     a:cb_trf_spawn_timer
        jsr     _cb_trf_try_spawn

@skip_spawn:
        stz     a:cb_traffic_active_cnt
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
        brl     @trf_done

@trf_active:
        inc     a:cb_traffic_active_cnt

        ; Relative speed = cb_ferrari_speed - traffic_speed (signed)
        lda     a:cb_ferrari_speed
        sec
        sbc     a:cb_traffic_slots + CB_TRF_SPEED,x
        sta     a:cb_trf_rel_sp
        beq     @z_unchanged

        ; dz = ((|rel_sp| >> 1) * max(12, z_half)) >> 4 (Q8.8 z_half scale!)
        bpl     @rel_pos
        eor     #$FFFF
        inc     a
@rel_pos:
        lsr     a                               ; |rel_sp| / 2 (0..146)
        cmp     #255
        bcc     @rs_ok
        lda     #255
@rs_ok:
        RW a8
        sta     WRMPYA
        lda     a:cb_traffic_slots + CB_TRF_ZVAL + 1,x ; High byte = z_half directly!
        cmp     #12
        bcs     @zh_ok
        lda     #12
@zh_ok:
        sta     WRMPYB                          ; [0] 8 cycles
        RW a16                                  ; 3 cyc
        lda     a:cb_trf_rel_sp                 ; 5 cyc -> 8 cycles!
        tay                                     ; 2 cyc -> 10 cycles! RDMPYL ready
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a                               ; >> 4 (~2-3s overtake!)
        bne     @dz_nz
        lda     #$0004
@dz_nz:
        sta     a:cb_trf_tmp

        ; Add or subtract dz depending on sign of rel_sp (in Y!)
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
        ; Overtaken! Award +2,000 pts and deactivate
        stz     a:cb_traffic_slots + CB_TRF_ACTIVE,x
        dec     a:cb_traffic_active_cnt
        stx     a:cb_trf_cur_off
        lda     #2000
        jsl     cb_engine_add_score
        ldx     a:cb_trf_cur_off
        brl     @trf_next_fast

@z_pull_away:
        ; Traffic faster -> recedes toward horizon (-dz)
        lda     a:cb_traffic_slots + CB_TRF_ZVAL,x
        sec
        sbc     a:cb_trf_tmp
        bcc     @receded
        cmp     #(8 << 8)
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

        ; Passing / lane-change AI: periodically pick adjacent lane to weave smoothly
        lda     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        beq     @maybe_change_lane
        dec     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        bra     @glide_lane

@maybe_change_lane:
        lda     #90
        sta     a:cb_traffic_slots + CB_TRF_LANE_CD,x
        lda     z:cb_proj_z_half
        cmp     #130                            ; Mid-distance (z_hi < 260)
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
        ; Smoothly step xw toward target_xw by +-2/frame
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
        lda     a:cb_traffic_slots + CB_TRF_BUMPED,x
        bne     @emit_trf
        lda     z:cb_proj_z_half
        cmp     #210
        bcc     @emit_trf
        cmp     #246
        bcs     @emit_trf
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        clc
        adc     a:cb_car_x
        sta     a:cb_trf_tmp
        bpl     @tc_abs
        eor     #$FFFF
        inc     a
@tc_abs:
        cmp     #72
        bcs     @emit_trf
        lda     #$0001
        sta     a:cb_traffic_slots + CB_TRF_BUMPED,x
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

@emit_trf:
        ; Select dual-mode sprite descriptor & authentic turning/incline frame + HFLIP
        lda     a:cb_traffic_slots + CB_TRF_XW,x
        sta     z:cb_proj_xw
        clc
        adc     a:cb_car_x
        sta     a:cb_trf_tmp

        lda     #CB_SPR_FLAG_CLIP_HILL          ; Traffic clips behind hill crests!
        sta     z:cb_proj_flags
        lda     a:cb_trf_tmp
        bpl     @ang_mag
        eor     #$FFFF
        inc     a
        pha
        lda     #(CB_SPR_FLAG_HFLIP | CB_SPR_FLAG_CLIP_HILL)
        sta     z:cb_proj_flags
        pla
@ang_mag:
        ; A = |rel_x| -> angle_frame 0..3 (straight / mild / med / steep)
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
        asl     a
        tay
        lda     a:cb_trf_synth_desc_tbl,y
        sta     z:cb_proj_desc_id
.else
        ; Real Rev B: desc = 150 + veh_type * 8 + angle_frame + (incline==2 ? 4 : 0)
        tya
        ldy     a:cb_eng_incline
        cpy     #2
        bne     @no_uphill_fr
        clc
        adc     #4
@no_uphill_fr:
        sta     a:cb_trf_tmp
        lda     a:cb_traffic_slots + CB_TRF_VEH_TYPE,x
        asl     a
        asl     a
        asl     a                               ; veh_type * 8
        clc
        adc     #CB_SPR_TRAFFIC_BASE            ; + 150
        clc
        adc     a:cb_trf_tmp
        sta     z:cb_proj_desc_id
.endif

        stz     z:cb_proj_yw
        stx     a:cb_trf_cur_off
        jsl     cb_eng_project_and_emit         ; Direct A16/I16 fast call!
        ldx     a:cb_trf_cur_off
        brl     @trf_next_fast

@trf_done:
        RW_pull
        rtl
