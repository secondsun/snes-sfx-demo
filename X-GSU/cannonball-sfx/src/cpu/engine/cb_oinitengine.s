; ==============================================================================
; cb_oinitengine.s — Stage 1 Course State Machine & CannonballSceneDesc Writer
;
; Drives the 60 Hz gameplay loop for Stage 1 (Coconut Beach):
;   - Reads previous frame's @gsu-road feedback (horizon_snes_y, scan_rows[192])
;     for hill-crest sprite occlusion and live curve alignment
;   - Advances road stripe phase & 512-segment Stage 1 course progress
;   - Schedules Stage 1 road_width / road_ctrl (6-lane merge -> 3-lane ->
;     Hill 1 crest/dip -> coastal curves -> Hill 2 + S-bend -> split fork)
;   - Runs 80s countdown timer, speed-proportional score, checkpoint lap loop,
;     and speed-scaled BG2 skybox parallax
;   - Orchestrates cb_oferrari_tick, cb_otraffic_tick, cb_olevelobjs_tick,
;     cb_pal_tick_crossfade, and cb_engine_hud_update
;   - Populates ALL CannonballSceneDesc ($70:0200) fields + frozen road_reserved
;     (+$46..+$5A) + CB_OUT[back_buf]::oam_latch before GSU CB_CMD_RENDER_FRAME
; ==============================================================================

.include "cb_engine_defs.i"

; ==============================================================================
; ZEROPAGE Hot Per-Frame Engine State (Read Inside Sprite Projector Loop!)
; ==============================================================================
.segment "ZEROPAGE": zeropage

cb_eng_horizon_y:       .res 2          ; Effective horizon Y from @gsu-road (48..160, default 120)
cb_eng_road_span:       .res 2          ; Precomputed (191 - cb_eng_horizon_y) for sprite ground Y
cb_eng_crest_top:       .res 2          ; Topmost visible road scanline (crest ridge Y)
cb_eng_crest_scan_row:  .res 2          ; scan_rows[crest_top] (0..255; >4 means crest occlusion!)
cb_eng_road_fb_valid:   .res 2          ; 1 if @gsu-road feedback in Bank $70 is live
cb_eng_spr_count:       .res 2          ; Number of CbSpriteCmd entries emitted this frame
cb_eng_queue_off:       .res 2          ; Running byte offset in cb_render_queue (spr_count * 32)
cb_eng_half_speed:      .res 2          ; Precomputed (cb_ferrari_speed >> 1) for Z-advance
cb_eng_cx_fallback:     .res 2          ; Precomputed 128 - (cb_car_x >> 2) for Frame 0 fallback

; ==============================================================================
; LORAM Engine State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_eng_tick:            .res 2          ; 60 Hz frame counter
cb_eng_stage:           .res 2          ; Current stage ID (0 = Stage 1 Coconut Beach)
cb_eng_lap:             .res 2          ; Lap counter (1..9)
cb_eng_back_buf:        .res 2          ; Active target buffer (0 or 1)

cb_eng_road_pos_lo:     .res 2          ; Road stripe phase scroll (sent to GSU road_pos_lo)
cb_eng_road_pos_frac:   .res 2          ; Sub-unit stripe accumulator (0..31)
cb_eng_road_seg:        .res 2          ; Current Stage 1 spline index (0..511)
cb_eng_seg_frac:        .res 2          ; Sub-segment accumulator (0..255)
cb_eng_seg_delta:       .res 2          ; Segments advanced on current frame

cb_eng_road_ctrl:       .res 2          ; Current CB_ROAD_*
cb_eng_road_width:      .res 2          ; Current road_width ($0000..$0120)

cb_eng_sky_hscroll:     .res 2          ; BG2 skybox horizontal scroll (0..511)
cb_eng_sky_hscroll_fp:  .res 2          ; Signed 16-bit fractional skybox H-scroll
cb_eng_sky_vscroll:     .res 2          ; BG2 skybox vertical parallax (0..16)

cb_eng_cur_curve:       .res 2          ; Signed instantaneous curve rate (-24..+24)
cb_eng_incline:         .res 2          ; Road slope: 0=downhill, 1=flat, 2=uphill

cb_eng_hill_hbase:      .res 2          ; Current horizon_base ($0240 default)
cb_eng_hill_hstart:     .res 2          ; Current height_start ($0100 flat, >$0100 crest)
cb_eng_hill_hend:       .res 2          ; Current height_end ($0100)
cb_eng_hill_deltas:     .res 12         ; 6 signed words hill_deltas[0..5]

cb_eng_timer_sec:       .res 2          ; Countdown seconds (0..99, starts 80)
cb_eng_timer_sub:       .res 2          ; 60 Hz frame sub-counter (60..1)
cb_eng_score_lo:        .res 2          ; 32-bit score low word
cb_eng_score_hi:        .res 2          ; 32-bit score high word

cb_eng_rng:             .res 2          ; 16-bit Galois LFSR deterministic PRNG
cb_eng_tmp:             .res 2          ; Internal scratch

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM — 65816 Engine Logic)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_engine_next_rng
; Advances 16-bit Galois LFSR PRNG and returns next pseudo-random word in A (16-bit).
; Out:      A (16-bit when called from A16, or read a:cb_eng_rng)
; Clobbers: A
; ------------------------------------------------------------------------------
cb_engine_next_rng:
        php
        RW_forced a16i16
        lda     a:cb_eng_rng
        lsr     a
        bcc     @no_xor
        eor     #$B400
@no_xor:
        bne     @store_rng
        lda     #$ACE1
@store_rng:
        sta     a:cb_eng_rng
        plp
        RW_assume a8i16
        rtl

; ------------------------------------------------------------------------------
; cb_engine_add_score
; Adds unsigned 16-bit delta in A (16-bit) to 32-bit score (clamped at 9,999,999).
; In:       A (16-bit) = points to add
; Clobbers: A
; ------------------------------------------------------------------------------
cb_engine_add_score:
        php
        RW_forced a16i16
        clc
        adc     a:cb_eng_score_lo
        sta     a:cb_eng_score_lo
        bcc     @chk_cap
        inc     a:cb_eng_score_hi
@chk_cap:
        ; Clamp to 9,999,999 ($0098:967F)
        lda     a:cb_eng_score_hi
        cmp     #$0098
        bcc     @done
        bne     @clamp
        lda     a:cb_eng_score_lo
        cmp     #$967F
        bcc     @done
@clamp:
        lda     #$0098
        sta     a:cb_eng_score_hi
        lda     #$967F
        sta     a:cb_eng_score_lo
@done:
        plp
        RW_assume a8i16
        rtl

; ------------------------------------------------------------------------------
; cb_engine_init
; Initializes Stage 1 (Coconut Beach) course, Ferrari, traffic, scenery, and HUD.
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_engine_init:
        RW_push set:a8i16
        RW a16
        stz     a:cb_eng_tick
        stz     a:cb_eng_stage
        lda     #$0001
        sta     a:cb_eng_lap
        stz     a:cb_eng_back_buf

        stz     a:cb_eng_road_pos_lo
        stz     a:cb_eng_road_pos_frac
        stz     a:cb_eng_road_seg
        stz     a:cb_eng_seg_frac
        stz     a:cb_eng_seg_delta

        lda     #CB_ROAD_BOTH_P0
        sta     a:cb_eng_road_ctrl
        lda     #$00D4                          ; Iconic 6-lane Coconut Beach start!
        sta     a:cb_eng_road_width

        stz     a:cb_eng_sky_hscroll
        stz     a:cb_eng_sky_hscroll_fp
        stz     a:cb_eng_sky_vscroll
        stz     a:cb_eng_cur_curve
        lda     #$0001                          ; Level road
        sta     a:cb_eng_incline

        lda     #120                            ; Flat horizon for horizon_base = $0240
        sta     z:cb_eng_horizon_y
        sta     z:cb_eng_crest_top
        lda     #(191 - 120)
        sta     z:cb_eng_road_span
        stz     z:cb_eng_crest_scan_row
        stz     z:cb_eng_road_fb_valid

        lda     #$0240
        sta     a:cb_eng_hill_hbase
        lda     #$0100
        sta     a:cb_eng_hill_hstart
        sta     a:cb_eng_hill_hend
        stz     a:cb_eng_hill_deltas+0
        stz     a:cb_eng_hill_deltas+2
        stz     a:cb_eng_hill_deltas+4
        stz     a:cb_eng_hill_deltas+6
        stz     a:cb_eng_hill_deltas+8
        stz     a:cb_eng_hill_deltas+10

        lda     #80                             ; 80-second Stage 1 countdown
        sta     a:cb_eng_timer_sec
        lda     #60
        sta     a:cb_eng_timer_sub
        stz     a:cb_eng_score_lo
        stz     a:cb_eng_score_hi

        stz     z:cb_eng_spr_count
        stz     z:cb_eng_queue_off
        stz     z:cb_eng_half_speed
        lda     #$C0C0                          ; Deterministic PRNG seed
        sta     a:cb_eng_rng

        RW a8
        jsl     cb_stages_init
        jsl     cb_oferrari_init
        jsl     cb_otraffic_init
        jsl     cb_olevelobjs_init
        jsl     cb_engine_hud_init

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_read_gsu_road_feedback (internal, ROM2 — A8, I16, DB=$80)
; Reads previous frame's horizon_snes_y (CB_OUT[front]::horizon_y) and scans
; cb_road_scan_rows[192] ($70:C180) to find hill crest ridge (crest_top & row).
; Falls back safely to flat defaults (120 / 0) before first GSU road frame.
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_read_gsu_road_feedback:
        RW_assume a8i16
        ; Front buffer is opposite cb_eng_back_buf
        lda     a:cb_eng_back_buf
        eor     #$01
        and     #$01
        beq     @fb_out0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @fb_chk_horz
@fb_out0:
        ldx     #CB_SRAM_OUT0_OFF
@fb_chk_horz:
        RW a16
        lda     f:$700000 + CB_OUT_HORIZON_Y_OFF,x
        cmp     #48
        bcc     @fb_invalid
        cmp     #161
        bcs     @fb_invalid
        sta     z:cb_eng_horizon_y
        lda     #191
        sec
        sbc     z:cb_eng_horizon_y
        sta     z:cb_eng_road_span

        ; Scan cb_road_scan_rows[48..191] for topmost road scanline (first != $FF)
        RW a8
        ldx     #48
@scan_crest:
        lda     f:CB_ROAD_SCAN_ROWS_LONG,x
        cmp     #$FF
        bne     @found_crest
        inx
        cpx     #CB_SCREEN_H
        bcc     @scan_crest

        ; No road rows written (e.g. Swarm 1 stub SuperFX.sgs) -> keep safe fallback
        RW a16
@fb_invalid:
        RW_assume a16
        lda     #120
        sta     z:cb_eng_horizon_y
        sta     z:cb_eng_crest_top
        lda     #(191 - 120)
        sta     z:cb_eng_road_span
        stz     z:cb_eng_crest_scan_row
        stz     z:cb_eng_road_fb_valid
        RW a8
        rts

@found_crest:
        RW_assume a8
        ; A = scan_row (0..254), X = crest_top scanline (48..191)
        stx     z:cb_eng_crest_top
        RW a16
        and     #$00FF
        sta     z:cb_eng_crest_scan_row
        lda     #$0001
        sta     z:cb_eng_road_fb_valid
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_sample_stage1_profile (internal, ROM2 — A8, I16, DB=$80)
; Samples curve rate, hill profile (hbase/hstart/hend/hill_deltas/incline),
; and road_ctrl / road_width progression for current cb_eng_road_seg (0..511).
; ------------------------------------------------------------------------------
_cb_sample_stage1_profile:
        RW_assume a8i16
        ; 1) Curve rate: active stage curve_rate[seg] via 24-bit [ZPAD],y
        RW a16
        lda     a:cb_eng_curve_addr
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_eng_spline_bank
        sta     z:ZPAD+2
        ldy     a:cb_eng_road_seg
        lda     [ZPAD],y
        RW a16
        and     #$00FF
        bit     #$0080
        beq     @cr_pos
        ora     #$FF00
@cr_pos:
        sta     a:cb_eng_cur_curve

        ; 2) Hill bin: active stage hill_table[(seg >> 3) * 20] via 24-bit [ZPAD],y
        lda     a:cb_eng_hill_addr
        sta     z:ZPAD+0
        lda     a:cb_eng_road_seg
        lsr     a
        lsr     a
        lsr     a
        and     #$003F                          ; 0..63
        asl     a
        asl     a                               ; bin * 4
        sta     a:cb_eng_tmp
        asl     a
        asl     a                               ; bin * 16
        clc
        adc     a:cb_eng_tmp                    ; bin * 20
        tay

        lda     [ZPAD],y
        sta     a:cb_eng_hill_hbase
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_hstart
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_hend
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+0
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+2
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+4
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+6
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+8
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_hill_deltas+10
        iny
        iny
        lda     [ZPAD],y
        sta     a:cb_eng_incline

        ; 3) Stage 1 road_ctrl & road_width progression:
        ;    Seg   0.. 39: CB_ROAD_BOTH_P0,     road_width = $00D4 (6-lane CH4 active!)
        ;    Seg  40.. 69: CB_ROAD_BOTH_P0->R0, road_width = $00D4 - (seg-40)*7 -> 0
        ;    Seg  70..359: CB_ROAD_R0,          road_width = $0000 (3-lane hills & curves)
        ;    Seg 360..409: CB_ROAD_BOTH_P0_INV, road_width = (seg-360)*5 ($00 -> $F5, crosses $F0!)
        ;    Seg 410..439: CB_ROAD_R0_SPLIT,    road_width = $F5 + (seg-410)*3/2 ($F5 -> $120)
        ;    Seg 440..511: CB_ROAD_R0_SPLIT,    road_width = $0120 (wide split fork!)
        lda     a:cb_eng_road_seg
        cmp     #40
        bcs     @chk_narrow
        lda     #CB_ROAD_BOTH_P0
        sta     a:cb_eng_road_ctrl
        lda     #$00D4
        sta     a:cb_eng_road_width
        brl     @prof_done

@chk_narrow:
        cmp     #70
        bcs     @chk_3lane
        ; Narrowing $D4 -> 0: sub = (seg - 40) * 7
        sec
        sbc     #40
        sta     a:cb_eng_tmp
        asl     a                               ; *2
        asl     a                               ; *4
        asl     a                               ; *8
        sec
        sbc     a:cb_eng_tmp                    ; *7
        sta     a:cb_eng_tmp
        lda     #$00D4
        sec
        sbc     a:cb_eng_tmp
        bpl     @nar_pos
        lda     #$0000
@nar_pos:
        sta     a:cb_eng_road_width
        beq     @nar_r0
        lda     #CB_ROAD_BOTH_P0
        sta     a:cb_eng_road_ctrl
        brl     @prof_done
@nar_r0:
        lda     #CB_ROAD_R0
        sta     a:cb_eng_road_ctrl
        brl     @prof_done

@chk_3lane:
        cmp     #360
        bcs     @chk_fork_ramp
        lda     #CB_ROAD_R0
        sta     a:cb_eng_road_ctrl
        stz     a:cb_eng_road_width
        brl     @prof_done

@chk_fork_ramp:
        ; On Level 4 Goal stages (10..14), widen into a 6-lane Finish Boulevard!
        lda     a:cb_eng_stage_level
        cmp     #4
        bcc     @not_goal_fin
        lda     #CB_ROAD_BOTH_P0
        sta     a:cb_eng_road_ctrl
        lda     #$00D4
        sta     a:cb_eng_road_width
        brl     @prof_done
@not_goal_fin:
        lda     a:cb_eng_road_seg
        cmp     #410
        bcs     @chk_split_wide
        ; Ramp $00 -> $F5 crossing $F0 cleanly (CH4 turns off smoothly past $F0!)
        sec
        sbc     #360                            ; 0..49
        sta     a:cb_eng_tmp
        asl     a
        asl     a                               ; *4
        clc
        adc     a:cb_eng_tmp                    ; *5 (0..245 = $00..$F5)
        sta     a:cb_eng_road_width
        lda     #CB_ROAD_BOTH_P0_INV
        sta     a:cb_eng_road_ctrl
        bra     @prof_done

@chk_split_wide:
        lda     #CB_ROAD_R0_SPLIT
        sta     a:cb_eng_road_ctrl
        lda     a:cb_eng_road_seg
        cmp     #440
        bcs     @split_hold
        sec
        sbc     #410                            ; 0..29
        sta     a:cb_eng_tmp
        asl     a                               ; *2
        clc
        adc     a:cb_eng_tmp                    ; *3
        lsr     a                               ; *1.5 (0..43)
        clc
        adc     #$00F5                          ; $F5 -> $120
        cmp     #$0120
        bcc     @split_st
@split_hold:
        lda     #$0120
@split_st:
        sta     a:cb_eng_road_width

@prof_done:
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_advance_course_progress (internal, ROM2 — A8, I16, DB=$80)
; Advances road stripe phase, Stage 1 segment position, skybox parallax,
; 80s countdown timer, and speed-proportional score.
; ------------------------------------------------------------------------------
_cb_advance_course_progress:
        RW_assume a8i16
        RW a16

        ; 1) Stripe phase: road_pos_frac += speed; carry >> 5 into road_pos_lo
        ;    (At 205 km/h -> +6.4/frame; at 293 km/h -> +9.1/frame)
        lda     a:cb_eng_road_pos_frac
        clc
        adc     a:cb_ferrari_speed
        sta     a:cb_eng_tmp
        and     #$001F
        sta     a:cb_eng_road_pos_frac
        lda     a:cb_eng_tmp
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        clc
        adc     a:cb_eng_road_pos_lo
        sta     a:cb_eng_road_pos_lo

        ; 2) Segment progress: seg_frac += (speed * 3) >> 3
        ;    (At 205 km/h -> +76/256 ~= 0.30 seg/frame -> ~28s full 512-seg lap!)
        lda     a:cb_ferrari_speed
        asl     a
        clc
        adc     a:cb_ferrari_speed              ; speed * 3
        lsr     a
        lsr     a
        lsr     a                               ; >> 3
        clc
        adc     a:cb_eng_seg_frac
        sta     a:cb_eng_tmp
        and     #$00FF
        sta     a:cb_eng_seg_frac
        lda     a:cb_eng_tmp
        xba
        and     #$00FF                          ; Whole segments advanced (0..1)
        sta     a:cb_eng_seg_delta
        beq     @after_seg_wrap

        clc
        adc     a:cb_eng_road_seg
        cmp     #CB_STAGE1_PLAY_SEGS
        bcc     @store_seg

        ; --- Stage Checkpoint Fork / Goal Ending Transition! ---
        RW a8
        lda     #$00                            ; 0 = auto-detect Left/Right from cb_car_x
        jsl     cb_stage_fork_check
        bcc     @fork_next_stage

        ; Level 4 Goal Ending reached!
        ; In headless/attract auto-cruise mode, loop smoothly back to Stage 0
        lda     a:cb_ferrari_manual
        bne     @goal_hold_manual
        lda     #$00                            ; Stage 0 (Coconut Beach)
        ldx     #$0000                          ; Live smooth crossfade + skybox swap
        jsl     cb_stage_load
        RW a16
        lda     #80
        sta     a:cb_eng_timer_sec
        lda     #$0001
        sta     a:cb_eng_lap
        bra     @after_seg_wrap

@goal_hold_manual:
        RW a16
        lda     #(CB_STAGE1_PLAY_SEGS - 1)
        sta     a:cb_eng_road_seg
        bra     @after_seg_wrap

@fork_next_stage:
        RW a16
        bra     @after_seg_wrap

@store_seg:
        sta     a:cb_eng_road_seg

@after_seg_wrap:
        ; 3) Speed-scaled BG2 skybox horizontal parallax:
        ;    sky_hscroll_fp += (cur_curve * (speed >> 5))
        lda     a:cb_eng_cur_curve
        beq     @sky_v_only
        lda     a:cb_ferrari_speed
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a                               ; speed_scale (0..9)
        beq     @sky_v_only
        RW a8
        sta     WRMPYA
        lda     a:cb_eng_cur_curve
        bpl     @sc_pos
        eor     #$FF
        inc     a
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     a:cb_eng_sky_hscroll_fp
        sec
        sbc     RDMPYL
        sta     a:cb_eng_sky_hscroll_fp
        bra     @sky_h_mask
@sc_pos:
        RW_assume a8
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     a:cb_eng_sky_hscroll_fp
        clc
        adc     RDMPYL
        sta     a:cb_eng_sky_hscroll_fp
@sky_h_mask:
        lsr     a
        lsr     a
        lsr     a
        and     #$01FF
        sta     a:cb_eng_sky_hscroll

@sky_v_only:
        ; Subtle skybox vertical parallax on hills: clamp((horizon_y - 112) >> 1, 0, 12)
        lda     z:cb_eng_horizon_y
        sec
        sbc     #112
        bpl     @sv_pos
        lda     #$0000
@sv_pos:
        lsr     a
        cmp     #13
        bcc     @sv_ok
        lda     #12
@sv_ok:
        ; Add glitch-free vertical-swap offset (0 normal, -64 during VBlank skybox DMA)
        clc
        adc     a:cb_sky_swap_vofs
        sta     a:cb_eng_sky_vscroll

        ; 4) Score accumulation proportional to speed (speed >> 3 per frame)
        lda     a:cb_ferrari_speed
        lsr     a
        lsr     a
        lsr     a
        beq     @do_timer
        jsl     cb_engine_add_score

@do_timer:
        ; 5) 80-second countdown timer (1s every 60 frames)
        dec     a:cb_eng_timer_sub
        bne     @prog_done
        lda     #60
        sta     a:cb_eng_timer_sub
        lda     a:cb_eng_timer_sec
        beq     @timer_zero
        dec     a:cb_eng_timer_sec
        bra     @prog_done
@timer_zero:
        ; In auto-cruise attract mode, loop timer cleanly back to 80s
        RW a8
        lda     a:cb_ferrari_manual
        bne     @prog_done_a8
        RW a16
        lda     #80
        sta     a:cb_eng_timer_sec
@prog_done:
        RW a8
@prog_done_a8:
        rts

; ------------------------------------------------------------------------------
; _cb_write_scene_desc_and_latch (internal, ROM2 — A8, I16, DB=$80)
; Populates ALL fields of CannonballSceneDesc ($70:0200), frozen road_reserved
; (+$46..+$5A), and CB_OUT[back_buf] + CB_OUT_OAM_LATCH_OFF.
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_write_scene_desc_and_latch:
        RW_assume a8i16
        RW a16

        ; --- Header (+00..+17) ---
        lda     #CB_CMD_RENDER_FRAME
        sta     f:CB_DESC_LONG + CannonballSceneDesc::cmd
        lda     #(CB_FLAG_DRAW_ROAD | CB_FLAG_DRAW_SPRITES | CB_FLAG_PUNCH_MASK | CB_FLAG_CLEAR_FB)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::flags
        lda     a:cb_eng_tick
        sta     f:CB_DESC_LONG + CannonballSceneDesc::frame_id
        lda     a:cb_eng_back_buf
        and     #$0001
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf
        lda     a:cb_eng_stage
        sta     f:CB_DESC_LONG + CannonballSceneDesc::stage_id
        lda     a:cb_eng_stage_lookup
        sta     f:CB_DESC_LONG + CannonballSceneDesc::stage_lookup
        lda     z:cb_eng_spr_count
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sprite_count
        lda     #CB_Z_PLAYER
        sta     f:CB_DESC_LONG + CannonballSceneDesc::z_player

        ; Ferrari 1-bit cutout mask parameters (matches CbOamLatch!)
        lda     a:cb_ferrari_pose
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_id
        lda     a:cb_ferrari_x
        lsr     a                               ; Logical X (0..127)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_x
        lda     a:cb_ferrari_y
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_y
        lda     a:cb_ferrari_flags
        and     #$0001                          ; Bit 0 = HFLIP matching Ferrari
        ora     #$0002                          ; Bit 1 = enable mask punch
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_fl

        ; --- ORoad Projection Inputs (+20..+45) ---
        lda     a:cb_eng_road_pos_lo
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_lo
        lda     a:cb_eng_road_seg
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_hi
        lda     #$0000                          ; Keep 0 so road_pos_lo + road_pos_fine has zero $FF->$00 pop!
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_fine
        lda     a:cb_eng_road_ctrl
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_ctrl
        lda     a:cb_eng_road_width
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_width
        lda     a:cb_car_x
        sta     f:CB_DESC_LONG + CannonballSceneDesc::car_x
        lda     z:cb_eng_horizon_y
        sta     f:CB_DESC_LONG + CannonballSceneDesc::horizon_y
        lda     a:cb_eng_hill_hbase
        sta     f:CB_DESC_LONG + CannonballSceneDesc::horizon_base
        lda     a:cb_eng_road_seg
        lsr     a
        lsr     a
        lsr     a
        sta     f:CB_DESC_LONG + CannonballSceneDesc::height_lookup
        lda     a:cb_eng_road_seg
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_data_off
        lda     a:cb_eng_sky_hscroll
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_hscroll
        lda     a:cb_eng_sky_vscroll
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_vscroll
        lda     a:cb_eng_spline_bank            ; Active stage ROM bank ($85..$88)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::spline_bank
        lda     a:cb_eng_spline_addr
        sta     f:CB_DESC_LONG + CannonballSceneDesc::spline_addr

        ; Copy live stage backdrop colors from cb_backdrop_cur
        lda     a:cb_backdrop_cur + CB_BD_SKY_TOP
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_col_top
        lda     a:cb_backdrop_cur + CB_BD_SKY_MID
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_col_mid
        lda     a:cb_backdrop_cur + CB_BD_SKY_HORIZON
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_col_horizon
        lda     a:cb_backdrop_cur + CB_BD_GND_LIGHT
        sta     f:CB_DESC_LONG + CannonballSceneDesc::gnd_col_light
        lda     a:cb_backdrop_cur + CB_BD_GND_DARK
        sta     f:CB_DESC_LONG + CannonballSceneDesc::gnd_col_dark

        ; --- Frozen road_reserved (+$46..+$5A) ---
        lda     a:cb_eng_hill_deltas+0
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA0
        lda     a:cb_eng_hill_deltas+2
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA1
        lda     a:cb_eng_hill_deltas+4
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA2
        lda     a:cb_eng_hill_deltas+6
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA3
        lda     a:cb_eng_hill_deltas+8
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA4
        lda     a:cb_eng_hill_deltas+10
        sta     f:CB_DESC_LONG + CB_DESC_HILL_DELTA5
        lda     a:cb_eng_hill_hstart
        sta     f:CB_DESC_LONG + CB_DESC_HEIGHT_START
        lda     a:cb_eng_hill_hend
        sta     f:CB_DESC_LONG + CB_DESC_HEIGHT_END
        lda     a:cb_backdrop_cur + CB_BD_SKY_UPPER_MID
        sta     f:CB_DESC_LONG + CB_DESC_SKY_UPPER_MID
        lda     a:cb_backdrop_cur + CB_BD_SKY_LOWER_MID
        sta     f:CB_DESC_LONG + CB_DESC_SKY_LOWER_MID
        lda     #CB_STAGE1_SPLINE_LEN
        sta     f:CB_DESC_LONG + CB_DESC_SPLINE_LEN

        ; --- Write CbOamLatch into BOTH CannonballSceneDesc::oam_latch AND CB_OUT[back] ---
        lda     a:cb_eng_back_buf
        and     #$0001
        beq     @lat_out0
        ldx     #(CB_SRAM_OUT1_OFF + CB_OUT_OAM_LATCH_OFF)
        bra     @lat_wr
@lat_out0:
        ldx     #(CB_SRAM_OUT0_OFF + CB_OUT_OAM_LATCH_OFF)
@lat_wr:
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

        ; Rear-wheel tire smoke / off-road dust puffs (hidden = $FFFF when clean tarmac)
        lda     a:cb_ferrari_smoke_on
        bne     @emit_smoke
        lda     #$FFFF
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_frame
        sta     f:$700000 + CbOamLatch::smoke_l_frame,x
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_frame
        sta     f:$700000 + CbOamLatch::smoke_r_frame,x
        bra     @desc_done

@emit_smoke:
        lda     a:cb_ferrari_x
        sec
        sbc     #30
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_x
        sta     f:$700000 + CbOamLatch::smoke_l_x,x
        lda     #172
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_y
        sta     f:$700000 + CbOamLatch::smoke_l_y,x

        lda     a:cb_eng_tick
        lsr     a
        lsr     a
        and     #$0003                          ; Frames 0..3 (Pal 4 tire smoke)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_frame
        sta     f:$700000 + CbOamLatch::smoke_l_frame,x

        lda     a:cb_ferrari_x
        clc
        adc     #14
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_x
        sta     f:$700000 + CbOamLatch::smoke_r_x,x
        lda     #172
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_y
        sta     f:$700000 + CbOamLatch::smoke_r_y,x

        lda     a:cb_eng_tick
        lsr     a
        lsr     a
        clc
        adc     #2
        and     #$0003
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_frame
        sta     f:$700000 + CbOamLatch::smoke_r_frame,x

@desc_done:
        RW a8
        rts

; ------------------------------------------------------------------------------
; cb_engine_step_60hz
; Advances Stage 1 gameplay by 1 frame (60 Hz) and populates CannonballSceneDesc,
; cb_render_queue ($70:A200), CB_OUT[back_buf]::oam_latch, palette fade, and HUD.
; In:       A (8-bit) = back_buf (0 or 1)
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_engine_step_60hz:
        RW_push set:a8i16
        and     #$01
        sta     a:cb_eng_back_buf
        stz     a:cb_eng_back_buf+1

        ; Ensure CPU owns Bank $70 SRAM
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; 0) Step dynamic BG2 skybox vertical-swap & chunked VBlank-window DMA
        ;    (Runs first while PPU is still in VBlank/top-overscan forced blank!)
        jsl     cb_stage_sky_tick

        ; 1) Read previous frame's @gsu-road feedback (horizon_y & hill crest scan_rows)
        jsr     _cb_read_gsu_road_feedback

        ; 2) Sample Stage 1 curve rate, hill profile & road_ctrl/road_width
        jsr     _cb_sample_stage1_profile

        ; 3) Step Ferrari physics, gears, steering, auto-cruise & pose selection
        jsl     cb_oferrari_tick

        ; 4) Advance road position, segments, checkpoint/lap, parallax, timer & score
        jsr     _cb_advance_course_progress

        ; 5) Refresh Stage 1 profile if segment rolled over
        lda     a:cb_eng_seg_delta
        beq     @no_resamp
        jsr     _cb_sample_stage1_profile
@no_resamp:

        ; 6) Build fresh sprite render queue ($70:A200): AI traffic + Stage 1 scenery
        ;    z_speed = (speed * 3) >> 2 (153 @ 205 km/h, 219 @ 293 km/h -> ~1.35s OutRun zoom!)
        RW a16
        stz     z:cb_eng_spr_count
        stz     z:cb_eng_queue_off
        lda     a:cb_ferrari_speed
        asl     a
        clc
        adc     a:cb_ferrari_speed              ; speed * 3 (0..879)
        lsr     a
        lsr     a                               ; >> 2 (0..219, always fits in 8 bits!)
        sta     z:cb_eng_half_speed
        lda     a:cb_car_x
        cmp     #$8000
        ror     a
        cmp     #$8000
        ror     a
        eor     #$FFFF
        sec
        adc     #128
        sta     z:cb_eng_cx_fallback
        RW a8
        jsl     cb_otraffic_tick
        jsl     cb_olevelobjs_tick

        ; 7) Tick stage palette cross-fader
        jsl     cb_pal_tick_crossfade

        ; 8) Populate CannonballSceneDesc ($70:0200) & CB_OUT[back_buf]::oam_latch
        jsr     _cb_write_scene_desc_and_latch

        ; 9) Refresh BG3 Top HUD staging buffer & Priority-3 OAM bottom tachometer
        jsl     cb_engine_hud_update

        ; 10) Advance 60 Hz engine tick
        RW a16
        inc     a:cb_eng_tick
        RW a8

        RW_pull
        rtl
