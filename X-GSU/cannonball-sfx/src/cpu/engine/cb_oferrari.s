; ==============================================================================
; cb_oferrari.s — Authentic OutRun Ferrari Testarossa Physics & Auto-Cruise AI
;
; Implements:
;   - Auto / Manual transmission (Start toggles; L/R/Select shifts LO <-> HI)
;   - Realistic Low (0..185 km/h) & High (up to 293 km/h) acceleration curves
;   - Throttle (B/Y), Brake (A/X) with brake lights & tire smoke, Coast drag
;   - Steering inertia (Left/Right) + speed-scaled centrifugal curve pull
;   - Dynamic road bounds & off-road drag + rear-wheel tire smoke/dust
;   - Traffic/roadside bump rebound skid state (poses 9..11)
;   - Steering + hill incline pose selection (poses 0..8 = turn*3 + incline)
;   - Headless / Attract Auto-Cruise Fallback (~205 km/h smooth lane centering)
;     until ANY gameplay button is pressed -> instant 100% manual player control!
; ==============================================================================

.include "cb_engine_defs.i"

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_ferrari_manual:      .res 1          ; 0 = Headless/Attract Auto-Cruise, 1 = Manual Player
cb_ferrari_auto_gear:   .res 1          ; 1 = AUTO transmission, 0 = MANUAL transmission
cb_ferrari_gear:        .res 1          ; 0 = LOW gear, 1 = HIGH gear
cb_ferrari_offroad:     .res 1          ; 0 = on road, 1 = 1 wheel off, 2 = fully offroad
cb_ferrari_rpm_pips:    .res 1          ; Bottom OAM tachometer filled segments (0..8)
cb_ferrari_pad:         .res 1

cb_ferrari_speed_fp:    .res 2          ; Unsigned speed in Q12.4 (speed_kmh = speed_fp >> 4)
cb_ferrari_speed:       .res 2          ; Integer speed in km/h (0..293)
cb_car_x:               .res 2          ; Signed world car X offset (-420..+420)
cb_ferrari_steer:       .res 2          ; Signed steering angle (-64..+64)

cb_ferrari_x:           .res 2          ; Screen center X (typically 120..136)
cb_ferrari_y:           .res 2          ; Screen center Y (CB_FERRARI_BASE_Y = 168)
cb_ferrari_pose:        .res 2          ; Ferrari OAM pose & 1-bit mask ID (0..11)
cb_ferrari_flags:       .res 2          ; Bit0=HFLIP, Bit1=Brake lights, Bit2=Visible
cb_ferrari_skid_timer:  .res 2          ; Remaining bump/skid frames (0 = normal)
cb_ferrari_skid_dir:    .res 2          ; Signed rebound direction (-1 left, +1 right)
cb_ferrari_smoke_on:    .res 2          ; Non-zero -> show rear-wheel tire smoke puffs

cb_ferrari_throttle:    .res 1          ; Active throttle flag (0 or 1)
cb_ferrari_braking:     .res 1          ; Active brake flag (0 or 1)
cb_ferrari_steer_in:    .res 2          ; Desired steer direction (-1, 0, +1)
cb_ferrari_tmp:         .res 2
cb_ferrari_bound:       .res 2

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_oferrari_init
; Initializes Ferrari for Stage 1 start (rolling auto-cruise at 128 km/h so
; headless captures immediately drive cleanly through the Start Arch; instant
; 100% manual takeover on any button press).
; ------------------------------------------------------------------------------
cb_oferrari_init:
        RW_push set:a8i16
        stz     a:cb_ferrari_manual             ; Start in headless/attract auto-cruise
        lda     #$01
        sta     a:cb_ferrari_auto_gear          ; AUTO transmission default
        stz     a:cb_ferrari_gear               ; Start in LOW gear
        stz     a:cb_ferrari_offroad
        lda     #4
        sta     a:cb_ferrari_rpm_pips

        RW a16
        lda     #(128 << 4)                     ; Rolling attract launch (128 km/h)
        sta     a:cb_ferrari_speed_fp
        lda     #128
        sta     a:cb_ferrari_speed
        stz     a:cb_car_x
        stz     a:cb_ferrari_steer

        lda     #128
        sta     a:cb_ferrari_x
        lda     #CB_FERRARI_BASE_Y
        sta     a:cb_ferrari_y
        lda     #$0001                          ; Straight level pose (turn=0, incline=1)
        sta     a:cb_ferrari_pose
        lda     #$0004                          ; Visible, no HFLIP, no brake
        sta     a:cb_ferrari_flags
        stz     a:cb_ferrari_skid_timer
        stz     a:cb_ferrari_skid_dir
        stz     a:cb_ferrari_smoke_on

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oferrari_bump
; Applies authentic OutRun traffic/roadside collision rebound & speed drop.
; In:       A (16-bit) = signed rebound direction (<0 push left, >=0 push right)
; Clobbers: A
; ------------------------------------------------------------------------------
cb_oferrari_bump:
        php
        RW_forced a16i16
        ; Ignore if already skidding
        ldx     a:cb_ferrari_skid_timer
        bne     @bump_exit

        cmp     #$0000
        bpl     @dir_pos
        lda     #$FFFF                          ; -1 (push left)
        bra     @set_dir
@dir_pos:
        lda     #$0001                          ; +1 (push right)
@set_dir:
        sta     a:cb_ferrari_skid_dir
        lda     #16                             ; 16-frame skid/rebound recovery
        sta     a:cb_ferrari_skid_timer

        ; Drop speed by ~37.5% (speed_fp = speed_fp - (speed_fp >> 2) - (speed_fp >> 3))
        lda     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a                               ; /4
        sta     a:cb_ferrari_tmp
        lsr     a                               ; /8
        clc
        adc     a:cb_ferrari_tmp                ; 3/8
        sta     a:cb_ferrari_tmp
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     a:cb_ferrari_tmp
        bpl     @sp_ok
        lda     #$0000
@sp_ok:
        sta     a:cb_ferrari_speed_fp
@bump_exit:
        plp
        RW_assume a8i16
        rtl

; ------------------------------------------------------------------------------
; cb_oferrari_tick
; Steps Ferrari controls (auto-cruise or manual), acceleration/braking/gears,
; steering + centrifugal curve pull, road bounds, smoke, pose (0..11) & RPM.
; Preconditions: DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_oferrari_tick:
        RW_push set:a8i16

        ; 1) Detect first gameplay button press -> immediate 100% manual takeover!
        RW a16
        lda     z:SFX_joy1cont
        bit     #CB_JOY_GAMEPLAY_MASK
        beq     @chk_mode
        RW a8
        lda     #$01
        sta     a:cb_ferrari_manual
        RW a16

@chk_mode:
        stz     a:cb_ferrari_steer_in
        RW a8
        stz     a:cb_ferrari_throttle
        stz     a:cb_ferrari_braking

        lda     a:cb_ferrari_manual
        bne     @read_manual_input

        ; ----------------------------------------------------------------------
        ; Headless / Attract Auto-Cruise AI (~205 km/h + smooth lane centering)
        ; ----------------------------------------------------------------------
        RW a16
        ; Accelerate toward CB_FERRARI_CRUISE_KMH (205 km/h), ease slightly on sharp curves
        lda     a:cb_ferrari_speed
        cmp     #CB_FERRARI_CRUISE_KMH
        bcs     @ai_steer
        RW a8
        lda     #$01
        sta     a:cb_ferrari_throttle
        RW a16

@ai_steer:
        ; Gentle lane centering: counter car_x and anticipate curves smoothly
        ; desired_x = 0; steer toward center if |car_x| > 10 or follow curve gently
        lda     a:cb_car_x
        clc
        adc     a:cb_eng_cur_curve              ; Feed-forward curve anticipation
        cmp     #10
        bmi     @ai_chk_neg
        ; car_x > +10 (shifted right in road coords -> steer left to center)
        lda     #$FFFF
        sta     a:cb_ferrari_steer_in
        brl     @after_inputs
@ai_chk_neg:
        cmp     #.loword(-10)
        bmi     @ai_steer_r
        brl     @after_inputs
@ai_steer_r:
        lda     #$0001
        sta     a:cb_ferrari_steer_in
        brl     @after_inputs

        ; ----------------------------------------------------------------------
        ; 100% Manual Player Controls
        ; ----------------------------------------------------------------------
@read_manual_input:
        RW_assume a8
        RW a16
        ; Start button: toggle AUTO / MANUAL gear mode (also resets timer if 0)
        lda     z:SFX_joy1trig
        bit     #JOY_START
        beq     @chk_shift
        RW a8
        lda     a:cb_ferrari_auto_gear
        eor     #$01
        sta     a:cb_ferrari_auto_gear
        RW a16
        lda     a:cb_eng_timer_sec
        bne     @chk_shift
        lda     #80
        sta     a:cb_eng_timer_sec

@chk_shift:
        ; Manual shift via L / R / Select when in MANUAL transmission mode
        RW a8
        lda     a:cb_ferrari_auto_gear
        bne     @chk_pedals
        RW a16
        lda     z:SFX_joy1trig
        bit     #(JOY_L | JOY_R | JOY_SELECT)
        beq     @chk_pedals_a16
        RW a8
        lda     a:cb_ferrari_gear
        eor     #$01
        sta     a:cb_ferrari_gear

@chk_pedals:
        RW a16
@chk_pedals_a16:
        ; Throttle: B or Y (disabled if timer expired in manual mode)
        lda     a:cb_eng_timer_sec
        beq     @chk_brake
        lda     z:SFX_joy1cont
        bit     #(JOY_B | JOY_Y)
        beq     @chk_brake
        RW a8
        lda     #$01
        sta     a:cb_ferrari_throttle
        RW a16

@chk_brake:
        ; Brake: A or X
        lda     z:SFX_joy1cont
        bit     #(JOY_A | JOY_X)
        beq     @chk_dpad
        RW a8
        lda     #$01
        sta     a:cb_ferrari_braking
        RW a16

@chk_dpad:
        lda     z:SFX_joy1cont
        bit     #JOY_LEFT
        beq     @chk_right
        lda     #$FFFF
        sta     a:cb_ferrari_steer_in
        bra     @after_inputs
@chk_right:
        bit     #JOY_RIGHT
        beq     @after_inputs
        lda     #$0001
        sta     a:cb_ferrari_steer_in

@after_inputs:
        RW_assume a16
        ; ----------------------------------------------------------------------
        ; 2) Automatic Transmission Shift Logic (if auto_gear == 1 or auto-cruise)
        ; ----------------------------------------------------------------------
        RW a8
        lda     a:cb_ferrari_manual
        beq     @do_auto_shift
        lda     a:cb_ferrari_auto_gear
        beq     @gear_done
@do_auto_shift:
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #170
        bcc     @chk_downshift
        RW a8
        lda     #$01                            ; Shift to HIGH gear
        sta     a:cb_ferrari_gear
        bra     @gear_done
@chk_downshift:
        RW_assume a16
        cmp     #135
        bcs     @gear_done_a16
        RW a8
        stz     a:cb_ferrari_gear               ; Shift to LOW gear
        bra     @gear_done
@gear_done_a16:
        RW_assume a16
        RW a8
@gear_done:

        ; ----------------------------------------------------------------------
        ; 3) Authentic Low (0..185 km/h) & High (up to 293 km/h) Speed Physics
        ;    Speed is stored in Q12.4 (cb_ferrari_speed_fp = km/h * 16)
        ; ----------------------------------------------------------------------
        stz     a:cb_ferrari_smoke_on
        stz     a:cb_ferrari_smoke_on+1

        lda     a:cb_ferrari_throttle
        beq     @coast_drag

        ; Accelerating! Choose LOW vs HIGH gear torque curve
        lda     a:cb_ferrari_gear
        bne     @accel_high_gear

        ; --- LOW GEAR (0..185 km/h): strong launch torque, tapers at 185 km/h ---
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #80
        bcs     @lo_mid
        ; Launch tire smoke when accelerating hard from standstill (< 65 km/h)
        cmp     #65
        bcs     @lo_no_smoke
        inc     a:cb_ferrari_smoke_on
@lo_no_smoke:
        lda     #44                             ; +2.75 km/h/frame punchy launch
        bra     @apply_accel_lo
@lo_mid:
        cmp     #140
        bcs     @lo_top
        lda     #28                             ; +1.75 km/h/frame
        bra     @apply_accel_lo
@lo_top:
        cmp     #CB_FERRARI_MAX_LO_KMH
        bcs     @lo_rev_limit
        lda     #12                             ; +0.75 km/h/frame tapering into redline
@apply_accel_lo:
        clc
        adc     a:cb_ferrari_speed_fp
        cmp     #(CB_FERRARI_MAX_LO_KMH << 4)
        bcc     @store_sp_a
        lda     #(CB_FERRARI_MAX_LO_KMH << 4)
        bra     @store_sp_a
@lo_rev_limit:
        ; Engine braking if shifted down into LOW while going > 185 km/h
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     #24
        bra     @store_sp_a

        ; --- HIGH GEAR (0..293 km/h): tall gearing, sluggish <110, peaks at 293 ---
@accel_high_gear:
        RW_assume a8
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #110
        bcs     @hi_mid
        lda     #8                              ; +0.50 km/h/frame (authentic OutRun bog!)
        bra     @apply_accel_hi
@hi_mid:
        cmp     #220
        bcs     @hi_top
        lda     #22                             ; +1.375 km/h/frame strong pull
        bra     @apply_accel_hi
@hi_top:
        cmp     #CB_FERRARI_MAX_HI_KMH
        bcs     @hi_cap
        lda     #10                             ; +0.625 km/h/frame top-end surge
@apply_accel_hi:
        clc
        adc     a:cb_ferrari_speed_fp
        cmp     #(CB_FERRARI_MAX_HI_KMH << 4)
        bcc     @store_sp_a
@hi_cap:
        lda     #(CB_FERRARI_MAX_HI_KMH << 4)
@store_sp_a:
        sta     a:cb_ferrari_speed_fp
        bra     @apply_brake_and_drag

@coast_drag:
        RW_assume a8
        RW a16
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     #8                              ; -0.50 km/h/frame natural rolling drag
        bpl     @coast_ok
        lda     #$0000
@coast_ok:
        sta     a:cb_ferrari_speed_fp

@apply_brake_and_drag:
        RW_assume a16
        ; Apply braking (A/X)
        RW a8
        lda     a:cb_ferrari_braking
        beq     @chk_offroad_drag
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #55
        bcc     @brk_no_smoke
        inc     a:cb_ferrari_smoke_on           ; Hard braking tire smoke!
@brk_no_smoke:
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     #56                             ; -3.5 km/h/frame crisp Ferrari brakes
        bpl     @brk_ok
        lda     #$0000
@brk_ok:
        sta     a:cb_ferrari_speed_fp
        RW a8

@chk_offroad_drag:
        lda     a:cb_ferrari_offroad
        beq     @speed_finalize
        RW a16
        lda     a:cb_ferrari_speed
        cmp     #35
        bcc     @off_no_smoke
        inc     a:cb_ferrari_smoke_on           ; Off-road sand / tire smoke!
@off_no_smoke:
        cmp     #115                            ; Off-road drag slows car toward ~115 km/h
        bcc     @speed_finalize_a16
        lda     a:cb_ferrari_speed_fp
        sec
        sbc     #36                             ; -2.25 km/h/frame off-road sand drag
        bpl     @off_ok
        lda     #$0000
@off_ok:
        sta     a:cb_ferrari_speed_fp
        bra     @speed_finalize_a16

@speed_finalize:
        RW_assume a8
        RW a16
@speed_finalize_a16:
        ; Extract integer speed (0..293 km/h) = speed_fp >> 4
        lda     a:cb_ferrari_speed_fp
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        cmp     #(CB_FERRARI_MAX_HI_KMH + 1)
        bcc     @sp_int_ok
        lda     #CB_FERRARI_MAX_HI_KMH
@sp_int_ok:
        sta     a:cb_ferrari_speed

        ; ----------------------------------------------------------------------
        ; 4) Steering Inertia, Centrifugal Curve Pull & Skid Rebound
        ; ----------------------------------------------------------------------
        lda     a:cb_ferrari_steer_in
        beq     @steer_center
        bpl     @steer_right

        ; Steering left (-6/frame toward -64)
        lda     a:cb_ferrari_steer
        sec
        sbc     #6
        cmp     #.loword(-64)
        bpl     @st_save
        lda     #.loword(-64)
        bra     @st_save

@steer_right:
        ; Steering right (+6/frame toward +64)
        lda     a:cb_ferrari_steer
        clc
        adc     #6
        cmp     #64
        bmi     @st_save
        lda     #64
        bra     @st_save

@steer_center:
        ; Self-center toward 0 by 6/frame
        lda     a:cb_ferrari_steer
        beq     @st_save
        bpl     @ctr_pos
        clc
        adc     #6
        bmi     @st_save
        lda     #$0000
        bra     @st_save
@ctr_pos:
        sec
        sbc     #6
        bpl     @st_save
        lda     #$0000
@st_save:
        sta     a:cb_ferrari_steer

        ; Apply lateral steering motion only while moving (speed >= 8 km/h)
        lda     a:cb_ferrari_speed
        cmp     #8
        bcc     @apply_skid

        ; car_x += steer >> 3 (arithmetic shift -> -8..+8/frame)
        lda     a:cb_ferrari_steer
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        clc
        adc     a:cb_car_x
        sta     a:cb_car_x

        ; Centrifugal curve pull: on right curve (cur_curve > 0), pulls car left (-car_x)
        ; pull = (cur_curve * (speed >> 5)) >> 4
        lda     a:cb_eng_cur_curve
        beq     @apply_skid
        lda     a:cb_ferrari_speed
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a                               ; 0..9
        beq     @apply_skid
        RW a8
        sta     WRMPYA
        lda     a:cb_eng_cur_curve
        bpl     @cf_pos
        ; Left curve (cur_curve < 0) pulls car right (+car_x)
        eor     #$FF
        inc     a
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        clc
        adc     a:cb_car_x
        sta     a:cb_car_x
        bra     @apply_skid

@cf_pos:
        RW_assume a8
        ; Right curve (cur_curve > 0) pulls car left (-car_x)
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        sta     a:cb_ferrari_tmp
        lda     a:cb_car_x
        sec
        sbc     a:cb_ferrari_tmp
        sta     a:cb_car_x

@apply_skid:
        RW_assume a16
        lda     a:cb_ferrari_skid_timer
        beq     @clamp_bounds
        dec     a:cb_ferrari_skid_timer
        inc     a:cb_ferrari_smoke_on           ; Rebound skid tire smoke!
        lda     a:cb_ferrari_skid_dir
        bpl     @skid_r
        lda     a:cb_car_x
        sec
        sbc     #5
        sta     a:cb_car_x
        bra     @clamp_bounds
@skid_r:
        lda     a:cb_car_x
        clc
        adc     #5
        sta     a:cb_car_x

        ; ----------------------------------------------------------------------
        ; 5) Dynamic Road Bounds & Off-Road Detection
        ; ----------------------------------------------------------------------
@clamp_bounds:
        ; Asphalt half-width ~= 130 + road_width (for 3-lane ~130, 6-lane ~340)
        lda     a:cb_eng_road_width
        clc
        adc     #130
        sta     a:cb_ferrari_bound

        ; Hard outer fence = asphalt_half + 96 (capped <= 420)
        clc
        adc     #96
        cmp     #420
        bcc     @fence_ok
        lda     #420
@fence_ok:
        sta     a:cb_ferrari_tmp                ; fence_max

        lda     a:cb_car_x
        bpl     @chk_pos_fence
        ; Negative car_x: compare against -fence_max
        eor     #$FFFF
        inc     a                               ; |car_x|
        cmp     a:cb_ferrari_tmp
        bcc     @chk_offroad_abs
        lda     a:cb_ferrari_tmp
        eor     #$FFFF
        inc     a
        sta     a:cb_car_x
        lda     a:cb_ferrari_tmp                ; |car_x| = fence_max
        bra     @chk_offroad_abs
@chk_pos_fence:
        cmp     a:cb_ferrari_tmp
        bcc     @chk_offroad_abs
        lda     a:cb_ferrari_tmp
        sta     a:cb_car_x

@chk_offroad_abs:
        ; A = |car_x|; off-road if |car_x| > cb_ferrari_bound
        cmp     a:cb_ferrari_bound
        bcc     @on_tarmac
        RW a8
        lda     #$02
        sta     a:cb_ferrari_offroad
        RW a16
        bra     @select_pose
@on_tarmac:
        RW a8
        stz     a:cb_ferrari_offroad
        RW a16

        ; ----------------------------------------------------------------------
        ; 6) Ferrari Screen X/Y, Pose (0..11), HFLIP, Brake Lights & Tachometer
        ; ----------------------------------------------------------------------
@select_pose:
        ; Screen X = 128 + (steer >> 3), Y = 168 (+ 1px rumble when offroad)
        lda     a:cb_ferrari_steer
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        clc
        adc     #128
        sta     a:cb_ferrari_x

        RW a8
        lda     a:cb_ferrari_offroad
        beq     @y_flat
        lda     a:cb_eng_tick
        and     #$01
        RW a16
        and     #$0001
        clc
        adc     #CB_FERRARI_BASE_Y
        bra     @store_fy
@y_flat:
        RW_assume a8
        RW a16
        lda     #CB_FERRARI_BASE_Y
@store_fy:
        sta     a:cb_ferrari_y

        ; Base flags = Visible ($0004) + optional Brake Lights ($0002)
        RW a8
        lda     a:cb_ferrari_braking
        beq     @fl_nobrk
        RW a16
        lda     #$0006                          ; Visible + Brake lamp lit (OBJ Pal 1)
        bra     @fl_st
@fl_nobrk:
        RW_assume a8
        RW a16
        lda     #$0004                          ; Visible only
@fl_st:
        sta     a:cb_ferrari_flags

        ; Skid poses (9..11) if rebounding from bump
        lda     a:cb_ferrari_skid_timer
        beq     @normal_pose
        cmp     #11
        bcs     @skid_p11
        cmp     #5
        bcs     @skid_p10
        lda     #$0009
        bra     @skid_set_p
@skid_p10:
        lda     #$000A
        bra     @skid_set_p
@skid_p11:
        lda     #$000B
@skid_set_p:
        sta     a:cb_ferrari_pose
        lda     a:cb_ferrari_skid_dir
        bpl     @calc_rpm
        lda     a:cb_ferrari_flags
        ora     #$0001                          ; HFLIP on left skid
        sta     a:cb_ferrari_flags
        bra     @calc_rpm

@normal_pose:
        ; Normal 9-pose matrix: pose = turn_idx * 3 + incline_idx (0..8)
        lda     a:cb_ferrari_steer
        bpl     @steer_abs_r
        ; Steering left: set HFLIP if steer <= -16
        eor     #$FFFF
        inc     a                               ; |steer|
        cmp     #16
        bcc     @turn_mag
        pha
        lda     a:cb_ferrari_flags
        ora     #$0001                          ; HFLIP = 1
        sta     a:cb_ferrari_flags
        pla
        bra     @turn_mag
@steer_abs_r:
@turn_mag:
        ; A = |steer| (0..64) -> turn_base = 0, 3, or 6
        cmp     #42
        bcc     @chk_turn_mid
        lda     #$0006
        bra     @add_incline
@chk_turn_mid:
        cmp     #16
        bcc     @turn_zero
        lda     #$0003
        bra     @add_incline
@turn_zero:
        lda     #$0000
@add_incline:
        clc
        adc     a:cb_eng_incline                ; +0 downhill, +1 level, +2 uphill
        sta     a:cb_ferrari_pose

@calc_rpm:
        ; Bottom OAM tachometer pips (0..8) via SNES hardware divider
        RW a8
        lda     a:cb_ferrari_gear
        bne     @rpm_hi
        ; Low gear: pips = (speed * 8) / 185
        RW a16
        lda     a:cb_ferrari_speed
        asl     a
        asl     a
        asl     a
        sta     WRDIVL
        RW a8
        lda     #CB_FERRARI_MAX_LO_KMH
        sta     WRDIVB
        bra     @rpm_wait
@rpm_hi:
        ; High gear: pips = (max(0, speed - 40) * 8) / 253
        RW a16
        lda     a:cb_ferrari_speed
        sec
        sbc     #40
        bpl     @rpm_hi_pos
        lda     #$0000
@rpm_hi_pos:
        asl     a
        asl     a
        asl     a
        sta     WRDIVL
        RW a8
        lda     #253
        sta     WRDIVB
@rpm_wait:
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        lda     RDDIVL
        bne     @rpm_nz
        lda     #$01                            ; 1 idle pip when engine running
@rpm_nz:
        cmp     #9
        bcc     @rpm_ok
        lda     #8
@rpm_ok:
        sta     a:cb_ferrari_rpm_pips

        RW_pull
        rtl
