; ==============================================================================
; cb_ocrash.s — OutRun Rev B Crash / Spinout / Flip Physics & Passenger State
;
; Ported from ref/cannonball/src/main/engine/ocrash.cpp for 65816 + FX3:
;   - 3 collision tiers by impact speed:
;       0 = CRASH_BUMP (<100 km/h): parabolic rise/stall + smoke + recovery
;       1 = CRASH_SPIN (100..199 km/h): multi-spin slide + road bounce + smoke
;       2 = CRASH_FLIP (>=200 km/h): 3-rollover arc + passenger ejection +
;           girl-pointing-finger delay + smooth camera pan to road center
;   - Syncs overridden Ferrari X/Y/pose/flags/smoke into CannonballSceneDesc
;     and CB_OUT[back_buf]::oam_latch while GSU_SCMR = $00.
;   - All runtime state resides in LORAM (zero ZPAGE consumption).
; ==============================================================================

.include "cb_gameplay_defs.i"

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_crash_state:         .res 2          ; CB_CRASH_ST_* (0..7)
cb_crash_type:          .res 2          ; CB_CRASH_TYPE_* (0=BUMP, 1=SPIN, 2=FLIP)
cb_crash_counter:       .res 2          ; Frame counter within active crash
cb_crash_invuln:        .res 2          ; Post-recovery invulnerability frames
cb_crash_spin_cnt:      .res 2          ; Spins / flips remaining (spinflipcount1)
cb_crash_frame_div:     .res 2          ; Frame divider counter (spinflipcount2)
cb_crash_frame_pace:    .res 2          ; Current divider reload (1..4)
cb_crash_frame:         .res 2          ; Animation step index (0..7)
cb_crash_slide:         .res 2          ; Signed lateral slide velocity
cb_crash_delay:         .res 2          ; Post-crash delay frames (smoke / finger)
cb_crash_y_off:         .res 2          ; Vertical lift offset in pixels (0..40)
cb_crash_lookup_idx:    .res 2          ; Parabolic arc table index (0..15)
cb_crash_side:          .res 2          ; 0 = RHS impact, 1 = LHS impact
cb_crash_total_count:   .res 2          ; Cumulative crashes this session
cb_crash_prev_skid:     .res 2          ; Previous frame cb_ferrari_skid_timer
cb_crash_is_traffic:    .res 1          ; 1 if fresh bump came from traffic (spin/bump only, NEVER flip!)
cb_crash_pad:           .res 1

; Passenger ejection / animation state (man + girl)
cb_pass_state:          .res 2          ; CB_PASS_ST_* (0..5)
cb_pass1_x:             .res 2          ; Driver screen X
cb_pass1_y:             .res 2          ; Driver screen Y
cb_pass1_vx:            .res 2          ; Driver horizontal velocity
cb_pass1_vy:            .res 2          ; Driver vertical velocity
cb_pass2_x:             .res 2          ; Girl screen X
cb_pass2_y:             .res 2          ; Girl screen Y
cb_pass2_vx:            .res 2          ; Girl horizontal velocity
cb_pass2_vy:            .res 2          ; Girl vertical velocity

cb_crash_tmp:           .res 2

; ==============================================================================
; RODATA (Bank $80 FastROM): Authentic Parabolic Height & Pose Tables
; ==============================================================================
.segment "RODATA"

; Low-speed bump vertical lift (16 frames, px above CB_FERRARI_BASE_Y)
_cb_crash_bump_y:
        .word 0, 5, 10, 14, 17, 19, 20, 20, 19, 17, 14, 10, 5, 2, 0, 0

; High-speed flip vertical lift per rollover arc (16 frames, px above road)
_cb_crash_flip_y:
        .word 0, 8, 16, 23, 28, 32, 35, 36, 35, 32, 28, 23, 16, 8, 3, 0

; Spin animation pose table (8 steps: pose 0..11)
_cb_crash_spin_pose:
        .word 9, 10, 11, 10, 9, 10, 11, 10

; Spin animation HFLIP table (0 = normal, 1 = HFLIP)
_cb_crash_spin_hflip:
        .word 0, 0, 0, 1, 1, 1, 1, 0

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_ocrash_init
; Full cold initialization of crash module (clears cumulative stats too).
; Preconditions: DB = $80.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_ocrash_init:
        RW_push set:a8i16
        RW a16
        stz     a:cb_crash_total_count
        RW a8
        jsl     cb_ocrash_reset
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ocrash_reset
; Clears active crash, spinout, flip, and passenger state (keeps total_count).
; Preconditions: DB = $80.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_ocrash_reset:
        RW_push set:a8i16
        RW a16
        stz     a:cb_crash_state
        stz     a:cb_crash_type
        stz     a:cb_crash_counter
        stz     a:cb_crash_invuln
        stz     a:cb_crash_spin_cnt
        stz     a:cb_crash_frame_div
        stz     a:cb_crash_frame_pace
        stz     a:cb_crash_frame
        stz     a:cb_crash_slide
        stz     a:cb_crash_delay
        stz     a:cb_crash_y_off
        stz     a:cb_crash_lookup_idx
        stz     a:cb_crash_side
        stz     a:cb_crash_prev_skid
        stz     a:cb_crash_is_traffic
        stz     a:cb_pass_state
        lda     #120
        sta     a:cb_pass1_x
        lda     #136
        sta     a:cb_pass2_x
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_pass1_y
        sta     a:cb_pass2_y
        stz     a:cb_pass1_vx
        stz     a:cb_pass1_vy
        stz     a:cb_pass2_vx
        stz     a:cb_pass2_vy
        RW a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_ocrash_is_active
; Out: A (8-bit) = 1 (Z=0) if a crash sequence is active, 0 (Z=1) otherwise.
; ------------------------------------------------------------------------------
cb_ocrash_is_active:
        RW_push set:a8i16
        lda     a:cb_crash_state
        beq     @inactive
        lda     #$01
        bra     @exit
@inactive:
        lda     #$00
@exit:
        RW_pull
        cmp     #$00
        rtl

; ------------------------------------------------------------------------------
; cb_ocrash_trigger
; Initiates a bump, spinout, or high-speed flip sequence.
; In:       A (8-bit)  = mode: 0=auto from cb_ferrari_speed, 1=BUMP, 2=SPIN, 3=FLIP
;           X (16-bit) = signed impact direction (<0 hit from right / push left,
;                        >=0 hit from left / push right)
; Preconditions: DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_ocrash_trigger:
        RW_push set:a8i16
        ; Ignore if already crashing
        ldy     a:cb_crash_state
        beq     @trig_go
        brl     @trig_exit
@trig_go:

        ; Determine crash_type (0=BUMP, 1=SPIN, 2=FLIP)
        cmp     #$00
        bne     @explicit_mode

        ; Auto-classify by current Ferrari speed (km/h)
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #185
        bcs     @set_flip
        cmp     #95
        bcs     @set_spin
        lda     #CB_CRASH_TYPE_BUMP
        bra     @store_type
@set_spin:
        lda     #CB_CRASH_TYPE_SPIN
        bra     @store_type
@set_flip:
        lda     #CB_CRASH_TYPE_FLIP
        bra     @store_type

@explicit_mode:
        RW_assume a8
        dec     a                               ; 1->0(BUMP), 2->1(SPIN), 3->2(FLIP)
        RW a16
        and     #$0003
        cmp     #$0003
        bcc     @store_type
        lda     #CB_CRASH_TYPE_FLIP

@store_type:
        RW_assume a16
        sta     a:cb_crash_type
        lda     #CB_CRASH_ST_INIT
        sta     a:cb_crash_state
        stz     a:cb_crash_counter
        stz     a:cb_crash_frame
        stz     a:cb_crash_y_off
        stz     a:cb_crash_lookup_idx
        inc     a:cb_crash_total_count

        ; Record impact side & initial slide direction from X
        txa
        bmi     @hit_rhs
        ; Push right (car hit on LHS -> slide = +10)
        lda     #$0001
        sta     a:cb_crash_side
        lda     #10
        sta     a:cb_crash_slide
        bra     @setup_tier
@hit_rhs:
        ; Push left (car hit on RHS -> slide = -10)
        stz     a:cb_crash_side
        lda     #.loword(-10)
        sta     a:cb_crash_slide

@setup_tier:
        lda     a:cb_crash_type
        cmp     #CB_CRASH_TYPE_BUMP
        beq     @setup_bump
        cmp     #CB_CRASH_TYPE_SPIN
        beq     @setup_spin

        ; --- High-Speed Flip setup ---
        lda     #3                              ; 3 rollovers
        sta     a:cb_crash_spin_cnt
        lda     #2
        sta     a:cb_crash_frame_pace
        sta     a:cb_crash_frame_div
        RW a8
        lda     #CB_SFX_CRASH1
        jsl     cb_hook_audio_play_sfx
        lda     #CB_SFX_SLIP
        ldx     #$0058
        jsl     cb_hook_audio_play_loop
        bra     @trig_exit

@setup_spin:
        RW_assume a16
        lda     #2                              ; 2 full spins
        sta     a:cb_crash_spin_cnt
        lda     #2
        sta     a:cb_crash_frame_pace
        sta     a:cb_crash_frame_div
        RW a8
        lda     #CB_SFX_CRASH2
        jsl     cb_hook_audio_play_sfx
        lda     #CB_SFX_SKID
        ldx     #$0060
        jsl     cb_hook_audio_play_loop
        bra     @trig_exit

@setup_bump:
        RW_assume a16
        lda     #1
        sta     a:cb_crash_spin_cnt
        sta     a:cb_crash_frame_pace
        sta     a:cb_crash_frame_div
        ; Immediately cut speed by 50% on low-speed bump
        lda     a:cb_ferrari_speed_fp
        lsr     a
        sta     a:cb_ferrari_speed_fp
        RW a8
        lda     #CB_SFX_REBOUND
        jsl     cb_hook_audio_play_sfx

@trig_exit:
        RW a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_crash_step_passengers (internal, ROM2 — A16, I16, DB=$80)
; Steps ejected passenger ballistic arc & post-crash situp/pointing states.
; ------------------------------------------------------------------------------
_cb_crash_step_passengers:
        RW_assume a16i16
        lda     a:cb_pass_state
        cmp     #CB_PASS_ST_EJECTED
        beq     @pass_launch
        cmp     #CB_PASS_ST_AIRBORNE
        beq     @pass_fly
        rts

@pass_launch:
        lda     a:cb_ferrari_x
        sec
        sbc     #8
        sta     a:cb_pass1_x
        lda     a:cb_ferrari_x
        clc
        adc     #8
        sta     a:cb_pass2_x
        lda     a:cb_ferrari_y
        sta     a:cb_pass1_y
        sta     a:cb_pass2_y
        lda     #.loword(-2)
        sta     a:cb_pass1_vx
        lda     #2
        sta     a:cb_pass2_vx
        lda     #.loword(-7)
        sta     a:cb_pass1_vy
        lda     #.loword(-6)
        sta     a:cb_pass2_vy
        lda     #CB_PASS_ST_AIRBORNE
        sta     a:cb_pass_state
        rts

@pass_fly:
        ; Update driver (pass1), clamped to on-screen [16..240]
        lda     a:cb_pass1_x
        clc
        adc     a:cb_pass1_vx
        cmp     #16
        bpl     @p1_xhi
        lda     #16
        bra     @p1_xst
@p1_xhi:
        cmp     #240
        bcc     @p1_xst
        lda     #240
@p1_xst:
        sta     a:cb_pass1_x
        lda     a:cb_pass1_y
        clc
        adc     a:cb_pass1_vy
        cmp     #CB_FERRARI_BASE_Y
        bcc     @p1_air
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_pass1_y
        stz     a:cb_pass1_vy
        bra     @p2_upd
@p1_air:
        sta     a:cb_pass1_y
        inc     a:cb_pass1_vy

@p2_upd:
        ; Update girl (pass2), clamped to on-screen [16..240]
        lda     a:cb_pass2_x
        clc
        adc     a:cb_pass2_vx
        cmp     #16
        bpl     @p2_xhi
        lda     #16
        bra     @p2_xst
@p2_xhi:
        cmp     #240
        bcc     @p2_xst
        lda     #240
@p2_xst:
        sta     a:cb_pass2_x
        lda     a:cb_pass2_y
        clc
        adc     a:cb_pass2_vy
        cmp     #CB_FERRARI_BASE_Y
        bcc     @p2_air
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_pass2_y
        stz     a:cb_pass2_vy
        ; Both landed?
        lda     a:cb_pass1_vy
        bne     @p_done
        lda     #CB_PASS_ST_LANDED
        sta     a:cb_pass_state
        rts
@p2_air:
        sta     a:cb_pass2_y
        inc     a:cb_pass2_vy
@p_done:
        rts

; ------------------------------------------------------------------------------
; _cb_crash_sync_latch (internal, ROM2 — A16, I16, DB=$80)
; Overwrites CannonballSceneDesc::ferrari_mask_*, oam_latch, and
; CB_OUT[back_buf]::oam_latch with live crash Ferrari coordinates, pose & smoke.
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_crash_sync_latch:
        RW_assume a16i16
        ; Keep integer speed synced to speed_fp >> 4
        lda     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_ferrari_speed

        ; Update SceneDesc car_x so GSU road reflects slide/pan immediately
        lda     a:cb_car_x
        sta     f:CB_DESC_LONG + CannonballSceneDesc::car_x

        ; Effective Ferrari screen Y = CB_FERRARI_BASE_Y - cb_crash_y_off
        lda     #CB_FERRARI_BASE_Y
        sec
        sbc     a:cb_crash_y_off
        sta     a:cb_ferrari_y

        ; Update Ferrari 1-bit cutout mask in SceneDesc
        lda     a:cb_ferrari_pose
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_id
        lda     a:cb_ferrari_x
        lsr     a
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_x
        lda     a:cb_ferrari_y
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_y
        lda     a:cb_ferrari_flags
        and     #$0001
        ora     #$0002
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_fl

        ; Select CB_OUT[back_buf] OAM latch offset
        lda     a:cb_eng_back_buf
        and     #$0001
        beq     @sync_out0
        ldx     #(CB_SRAM_OUT1_OFF + CB_OUT_OAM_LATCH_OFF)
        bra     @sync_wr
@sync_out0:
        ldx     #(CB_SRAM_OUT0_OFF + CB_OUT_OAM_LATCH_OFF)
@sync_wr:
        lda     a:cb_ferrari_x
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::ferrari_x
        sta     f:$700000 + CbOamLatch::ferrari_x,x

        lda     a:cb_ferrari_y
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::ferrari_y
        sta     f:$700000 + CbOamLatch::ferrari_y,x

        lda     a:cb_ferrari_pose
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::ferrari_pose
        sta     f:$700000 + CbOamLatch::ferrari_pose,x

        lda     a:cb_ferrari_flags
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::ferrari_flags
        sta     f:$700000 + CbOamLatch::ferrari_flags,x

        ; Force smoke puffs while crash smoke active
        lda     a:cb_ferrari_smoke_on
        beq     @sync_done
        lda     a:cb_ferrari_x
        sec
        sbc     #28
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_x
        sta     f:$700000 + CbOamLatch::smoke_l_x,x
        lda     #172
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_y
        sta     f:$700000 + CbOamLatch::smoke_l_y,x
        lda     a:cb_crash_counter
        lsr     a
        lsr     a
        and     #$0003
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_frame
        sta     f:$700000 + CbOamLatch::smoke_l_frame,x

        lda     a:cb_ferrari_x
        clc
        adc     #12
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_x
        sta     f:$700000 + CbOamLatch::smoke_r_x,x
        lda     #172
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_y
        sta     f:$700000 + CbOamLatch::smoke_r_y,x
        lda     a:cb_crash_counter
        lsr     a
        lsr     a
        clc
        adc     #2
        and     #$0003
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_frame
        sta     f:$700000 + CbOamLatch::smoke_r_frame,x

@sync_done:
        rts

; Reset libSFX static width tracker after internal a16i16 helper above
RW_assume a8i16

; ------------------------------------------------------------------------------
; cb_ocrash_tick
; Called once per 60 Hz frame after cb_engine_step_60hz (while GSU_SCMR = $00).
; Detects high-speed collisions in GS_RACE and steps active bump/spin/flip/pan.
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_ocrash_tick:
        RW_push set:a8i16
        RW a16

        ; Tick post-crash invulnerability timer
        lda     a:cb_crash_invuln
        beq     @chk_active
        dec     a:cb_crash_invuln

@chk_active:
        lda     a:cb_crash_state
        beq     @chk_coll
        brl     @run_active_crash

@chk_coll:
        ; ----------------------------------------------------------------------
        ; Collision Detection (only in active GS_RACE and when not invulnerable)
        ; ----------------------------------------------------------------------
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @chk_inv_ok
        brl     @idle_done_save
@chk_inv_ok:
        lda     a:cb_crash_invuln
        bne     @idle_done_save

        ; 1) Detect fresh cb_oferrari_bump trigger (skid_timer jumped 0 -> >=14)
        ;    (NO fake |car_x| >= 390 invisible-wall crash! Only scenery & traffic collide!)
        lda     a:cb_ferrari_skid_timer
        cmp     #14
        bcc     @clear_trf_idle
        lda     a:cb_crash_prev_skid
        bne     @clear_trf_idle

        ; Check whether collision source was Traffic (spin/bump ONLY, NEVER flip!) vs Scenery
        RW a8
        lda     a:cb_crash_is_traffic
        stz     a:cb_crash_is_traffic
        bne     @traffic_hit

        ; --- Scenery Collision (low=BUMP, mid=SPIN, high=FLIP with passenger ejection!) ---
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #120                            ; Pre-bump >= ~192 km/h -> FLIP!
        bcs     @esc_flip
        cmp     #62                             ; Pre-bump >= ~100 km/h -> SPIN!
        bcs     @esc_spin
        bra     @esc_bump

@traffic_hit:
        RW_assume a8
        ; --- Traffic Collision (NEVER FLIP per ref/cannonball ocrash.cpp!) ---
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #85                             ; High-speed traffic hit -> SPIN only!
        bcs     @esc_spin
        bra     @esc_bump

@esc_bump:
        ldx     a:cb_ferrari_skid_dir
        RW a8
        lda     #1                              ; Force BUMP
        jsl     cb_ocrash_trigger
        RW a16
        bra     @run_active_crash

@esc_flip:
        ldx     a:cb_ferrari_skid_dir
        RW a8
        lda     #3                              ; Force FLIP
        jsl     cb_ocrash_trigger
        RW a16
        bra     @run_active_crash

@esc_spin:
        ldx     a:cb_ferrari_skid_dir
        RW a8
        lda     #2                              ; Force SPIN
        jsl     cb_ocrash_trigger
        RW a16
        bra     @run_active_crash

@clear_trf_idle:
        RW_assume a16
        RW a8
        stz     a:cb_crash_is_traffic
        RW a16
@idle_done_save:
        RW_assume a16
        lda     a:cb_ferrari_skid_timer
        sta     a:cb_crash_prev_skid
        RW a8
        brl     @tick_exit

        ; ----------------------------------------------------------------------
        ; Active Crash State Machine (States 1..7)
        ; ----------------------------------------------------------------------
@run_active_crash:
        RW_assume a16
        inc     a:cb_crash_counter
        jsr     _cb_crash_step_passengers

        ; Smooth speed decay during active crash: speed_fp -= (speed_fp >> 5) + 4
        lda     a:cb_ferrari_speed_fp
        beq     @sp_dec_done
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        clc
        adc     #4
        sta     a:cb_crash_tmp
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     a:cb_crash_tmp
        bpl     @sp_store
        lda     #$0000
@sp_store:
        sta     a:cb_ferrari_speed_fp
@sp_dec_done:

        ; Dispatch on cb_crash_state (1..7)
        lda     a:cb_crash_state
        cmp     #CB_CRASH_ST_INIT
        bne     @chk_st_flip
        brl     @st_init
@chk_st_flip:
        cmp     #CB_CRASH_ST_FLIP
        bne     @chk_st_smoke
        brl     @st_flip
@chk_st_smoke:
        cmp     #CB_CRASH_ST_SMOKE
        bne     @chk_st_post
        brl     @st_smoke
@chk_st_post:
        cmp     #CB_CRASH_ST_POST
        bne     @chk_st_pan
        brl     @st_post
@chk_st_pan:
        cmp     #CB_CRASH_ST_PAN
        bne     @chk_st_end
        brl     @st_pan
@chk_st_end:
        brl     @st_end

        ; ----------------------------------------------------------------------
        ; State 1: CB_CRASH_ST_INIT (Bump parabolic hop OR Spinout slide)
        ; ----------------------------------------------------------------------
@st_init:
        lda     a:cb_crash_type
        bne     @do_spin_step

        ; --- Low-speed bump (16-frame parabolic hop) ---
        lda     a:cb_crash_lookup_idx
        asl     a
        tax
        lda     a:_cb_crash_bump_y,x
        sta     a:cb_crash_y_off
        lda     #$0009                          ; Bump/skid pose
        sta     a:cb_ferrari_pose
        lda     #$0004                          ; Visible
        ldx     a:cb_crash_side
        beq     @bump_fl
        ora     #$0001                          ; HFLIP on LHS hit
@bump_fl:
        sta     a:cb_ferrari_flags
        lda     #$0001
        sta     a:cb_ferrari_smoke_on

        inc     a:cb_crash_lookup_idx
        lda     a:cb_crash_lookup_idx
        cmp     #16
        bcc     @sync_and_exit_br
        stz     a:cb_crash_y_off
        lda     #CB_CRASH_ST_SMOKE
        sta     a:cb_crash_state
        brl     @sync_and_exit

@sync_and_exit_br:
        brl     @sync_and_exit

@do_spin_step:
        ; Apply lateral slide to car_x & soft outer bound (±500)
        lda     a:cb_car_x
        clc
        adc     a:cb_crash_slide
        cmp     #500
        bmi     @spin_chk_neg_w
        lda     #500
        sta     a:cb_car_x
        lda     a:cb_crash_slide
        eor     #$FFFF
        inc     a
        sta     a:cb_crash_slide
        bra     @spin_anim
@spin_chk_neg_w:
        cmp     #.loword(-500)
        bpl     @spin_store_x
        lda     #.loword(-500)
        sta     a:cb_car_x
        lda     a:cb_crash_slide
        eor     #$FFFF
        inc     a
        sta     a:cb_crash_slide
        bra     @spin_anim
@spin_store_x:
        sta     a:cb_car_x

@spin_anim:
        ; Select spin pose & HFLIP from 8-step table
        lda     a:cb_crash_frame
        and     #$0007
        asl     a
        tax
        lda     a:_cb_crash_spin_pose,x
        sta     a:cb_ferrari_pose
        lda     a:_cb_crash_spin_hflip,x
        ora     #$0004                          ; Visible
        sta     a:cb_ferrari_flags
        lda     #$0001
        sta     a:cb_ferrari_smoke_on

        ; Advance frame divider
        dec     a:cb_crash_frame_div
        bne     @sync_and_exit_br
        lda     a:cb_crash_frame_pace
        sta     a:cb_crash_frame_div
        inc     a:cb_crash_frame

        ; If FLIP tier reaches frame 2, launch into 3-rollover FLIP state!
        lda     a:cb_crash_type
        cmp     #CB_CRASH_TYPE_FLIP
        bne     @spin_decay_slide
        lda     a:cb_crash_frame
        cmp     #2
        bne     @spin_decay_slide
        lda     #CB_CRASH_ST_FLIP
        sta     a:cb_crash_state
        stz     a:cb_crash_lookup_idx
        lda     #CB_PASS_ST_EJECTED
        sta     a:cb_pass_state
        RW a8
        lda     #CB_SFX_CRASH3
        jsl     cb_hook_audio_play_sfx
        RW a16
        brl     @sync_and_exit

@spin_decay_slide:
        ; Decay slide magnitude by 1 toward zero
        lda     a:cb_crash_slide
        beq     @spin_chk_wrap
        bpl     @slide_dec_pos
        inc     a
        sta     a:cb_crash_slide
        bra     @spin_chk_wrap
@slide_dec_pos:
        dec     a
        sta     a:cb_crash_slide

@spin_chk_wrap:
        lda     a:cb_crash_frame
        cmp     #8
        bcs     @spin_wrap_do
        brl     @sync_and_exit
@spin_wrap_do:
        stz     a:cb_crash_frame
        inc     a:cb_crash_frame_pace           ; Slow spin slightly each revolution
        dec     a:cb_crash_spin_cnt
        beq     @spin_finished
        brl     @sync_and_exit
@spin_finished:

        ; Spin finished -> stop skid loop and enter smoke settle
        RW a8
        jsl     cb_hook_audio_stop_loop
        RW a16
        lda     #CB_CRASH_ST_SMOKE
        sta     a:cb_crash_state
        brl     @sync_and_exit

        ; ----------------------------------------------------------------------
        ; State 2: CB_CRASH_ST_FLIP (High-speed 3-rollover airborne flip)
        ; ----------------------------------------------------------------------
@st_flip:
        lda     a:cb_crash_lookup_idx
        and     #$000F
        asl     a
        tax
        lda     a:_cb_crash_flip_y,x
        sta     a:cb_crash_y_off

        ; Cycle rollover pose every 2 frames
        lda     a:cb_crash_lookup_idx
        lsr     a
        and     #$0007
        asl     a
        tax
        lda     a:_cb_crash_spin_pose,x
        sta     a:cb_ferrari_pose
        lda     a:_cb_crash_spin_hflip,x
        ora     #$0004                          ; Visible
        sta     a:cb_ferrari_flags
        lda     #$0001
        sta     a:cb_ferrari_smoke_on

        ; Apply reduced lateral drift during rollover (±500 soft bound)
        lda     a:cb_car_x
        clc
        adc     a:cb_crash_slide
        cmp     #500
        bmi     @fl_chk_neg
        lda     #500
        bra     @fl_stx
@fl_chk_neg:
        cmp     #.loword(-500)
        bpl     @fl_stx
        lda     #.loword(-500)
@fl_stx:
        sta     a:cb_car_x

        inc     a:cb_crash_lookup_idx
        lda     a:cb_crash_lookup_idx
        cmp     #16
        bcs     @fl_arc_done
        brl     @sync_and_exit
@fl_arc_done:
        stz     a:cb_crash_lookup_idx
        dec     a:cb_crash_spin_cnt
        beq     @fl_all_done
        brl     @sync_and_exit
@fl_all_done:

        ; All 3 rollovers finished -> trigger smoke cloud & passenger situp
        stz     a:cb_crash_y_off
        RW a8
        jsl     cb_hook_audio_stop_loop
        RW a16
        lda     #CB_CRASH_ST_SMOKE
        sta     a:cb_crash_state
        brl     @sync_and_exit

        ; ----------------------------------------------------------------------
        ; State 4: CB_CRASH_ST_SMOKE (Trigger smoke cloud & halt car)
        ; ----------------------------------------------------------------------
@st_smoke:
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        stz     a:cb_crash_y_off
        lda     #$0001
        sta     a:cb_ferrari_smoke_on
        lda     #$0009
        sta     a:cb_ferrari_pose
        lda     #$0004
        sta     a:cb_ferrari_flags
        lda     #CB_PASS_ST_SITUP
        sta     a:cb_pass_state
        lda     #32                             ; 32-frame post-crash settle
        sta     a:cb_crash_delay
        lda     #CB_CRASH_ST_POST
        sta     a:cb_crash_state
        RW a8
        lda     #CB_SFX_CRASH4
        jsl     cb_hook_audio_play_sfx
        RW a16
        brl     @sync_and_exit

        ; ----------------------------------------------------------------------
        ; State 5: CB_CRASH_ST_POST (Delay + Girl Pointing Finger animation)
        ; ----------------------------------------------------------------------
@st_post:
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        lda     #$0001
        sta     a:cb_ferrari_smoke_on
        dec     a:cb_crash_delay
        lda     a:cb_crash_delay
        cmp     #16
        bcc     @post_point
        brl     @sync_and_exit
@post_point:
        lda     #CB_PASS_ST_POINTING            ; Girl points finger at driver!
        sta     a:cb_pass_state
        lda     a:cb_crash_delay
        beq     @post_to_pan
        brl     @sync_and_exit
@post_to_pan:
        lda     #CB_CRASH_ST_PAN
        sta     a:cb_crash_state
        brl     @sync_and_exit

        ; ----------------------------------------------------------------------
        ; State 6: CB_CRASH_ST_PAN (Smooth camera pan back to road center X=0)
        ; ----------------------------------------------------------------------
@st_pan:
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        stz     a:cb_ferrari_smoke_on
        lda     #$0001                          ; Straight level Ferrari pose
        sta     a:cb_ferrari_pose
        lda     #$0004
        sta     a:cb_ferrari_flags
        lda     #128
        sta     a:cb_ferrari_x

        ; Compute nearest asphalt center target (matching ocrash.cpp:796-806):
        ; if road_width > $0118 -> ±road_width, else 0
        lda     a:cb_eng_road_width
        cmp     #$0119
        bcc     @pan_tgt_zero
        ldx     a:cb_car_x
        bpl     @pan_tgt_set
        eor     #$FFFF
        inc     a
        bra     @pan_tgt_set
@pan_tgt_zero:
        lda     #$0000
@pan_tgt_set:
        sta     a:cb_crash_tmp                  ; target_x

        lda     a:cb_car_x
        sec
        sbc     a:cb_crash_tmp                  ; diff = car_x - target_x
        beq     @pan_done
        bmi     @pan_from_neg
        cmp     #16
        bcc     @pan_snap
        lda     a:cb_car_x
        sec
        sbc     #16
        sta     a:cb_car_x
        bra     @sync_and_exit
@pan_from_neg:
        cmp     #.loword(-16)
        bcs     @pan_snap
        lda     a:cb_car_x
        clc
        adc     #16
        sta     a:cb_car_x
        bra     @sync_and_exit
@pan_snap:
        lda     a:cb_crash_tmp
        sta     a:cb_car_x
@pan_done:
        lda     #CB_CRASH_ST_END
        sta     a:cb_crash_state
        bra     @sync_and_exit

        ; ----------------------------------------------------------------------
        ; State 7: CB_CRASH_ST_END (Restore full control + invulnerability)
        ; ----------------------------------------------------------------------
@st_end:
        ; Keep car_x centered on nearest road (already snapped in @st_pan!)
        stz     a:cb_ferrari_steer
        stz     a:cb_ferrari_skid_timer
        stz     a:cb_ferrari_smoke_on
        stz     a:cb_crash_y_off
        stz     a:cb_crash_state
        stz     a:cb_crash_counter
        stz     a:cb_pass_state
        lda     #128
        sta     a:cb_ferrari_x
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_ferrari_y
        lda     #$0001
        sta     a:cb_ferrari_pose
        lda     #$0004
        sta     a:cb_ferrari_flags
        lda     #45                             ; 0.75 s post-crash invulnerability
        sta     a:cb_crash_invuln
        RW a8
        stz     a:cb_ferrari_gear               ; Reset to LOW gear for clean launch
        RW a16

@sync_and_exit:
        RW_assume a16
        lda     a:cb_ferrari_skid_timer
        sta     a:cb_crash_prev_skid
        jsr     _cb_crash_sync_latch
        RW a8

@tick_exit:
        RW_assume a8
        RW_pull
        rtl
