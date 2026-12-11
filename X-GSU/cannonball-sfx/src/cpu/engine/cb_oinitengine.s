; ==============================================================================
; cb_oinitengine.s — Authentic OutRun Rev B Course Engine, 12-State Road Split,
;                    Stateful Heightmap Projector & CannonballSceneDesc Writer
;
; Implements:
;   - Authentic 15-stage course progression (~0x79C segments/stage) reading
;     extracted Rev B rom0/rom1 curve, width/height & HEIGHTMAP_DATA tables
;   - Full CannonBall 12-state rd_split_state machine (oinitengine.cpp:333-775):
;       0=NONE, 1=INIT, 2=CHOICE1, 3=CHOICE2, 4=WIDEN, 5=REMOVE_OTHER,
;       6=SINGLE_STRAIGHT, 7=FINAL_CURVE, 8=INIT_MERGE, 9/10=MERGE, 11=CHECKPT
;   - Authentic ORoad::setup_road_y() stateful heightmap driver (ctrl2 0..4)
;   - Smooth split lateral bias keeping active road centered inside cb_oferrari
;     bounds with zero teleport across fork choice, merge, and checkpoint!
;   - Exports cb_rd_split_state / cb_eng_rd_split_state and cb_road0_h for
;     lockstep diff_oracle.py verification against ref/cannonball.
; ==============================================================================

.include "cb_engine_defs.i"

; ==============================================================================
; ZEROPAGE Hot Per-Frame Engine State (Read Inside Sprite Projector Loop!)
; ==============================================================================
.segment "ZEROPAGE": zeropage

cb_eng_horizon_y:       .res 2          ; Effective horizon Y from @gsu-road (48..160, default 104)
cb_eng_road_span:       .res 2          ; Precomputed (175 - cb_eng_horizon_y) for sprite ground Y
cb_eng_crest_top:       .res 2          ; Topmost visible road scanline (crest ridge Y)
cb_eng_crest_scan_row:  .res 2          ; scan_rows[crest_top] (0..255; >4 means crest occlusion!)
cb_eng_road_fb_valid:   .res 2          ; 1 if @gsu-road feedback in Bank $70 is live
cb_eng_spr_count:       .res 2          ; Number of CbSpriteCmd entries emitted this frame
cb_eng_queue_off:       .res 2          ; Running byte offset in cb_render_queue (spr_count * 32)
cb_eng_raw_scen_cnt:    .res 2          ; Active CbWorldSprite entries at $70:B400 for FX3 proj
cb_eng_half_speed:      .res 2          ; Precomputed z-advance speed for scenery
cb_eng_cx_fallback:     .res 2          ; Precomputed 128 - (cb_car_x >> 2) for Frame 0 fallback

; ==============================================================================
; LORAM Engine State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_eng_tick:            .res 2          ; 60 Hz frame counter
cb_eng_stage:           .res 2          ; Current stage ID (0..14)
cb_eng_lap:             .res 2          ; Stage/lap counter (1..9)
cb_eng_back_buf:        .res 2          ; Active target buffer (0 or 1)

cb_eng_road_pos_lo:     .res 2          ; Road stripe phase scroll (sent to GSU road_pos_lo)
cb_eng_road_pos_frac:   .res 2          ; Sub-unit stripe accumulator (0..31)
cb_eng_road_seg:        .res 2          ; Current spline segment index (0..$079C or 0..$0181 split)
cb_eng_seg_frac:        .res 2          ; 16-bit fractional segment accumulator (CAR_BASE_INC)
cb_eng_seg_delta:       .res 2          ; Whole segments advanced on current frame (0..1)

cb_eng_road_ctrl:       .res 2          ; Current CB_ROAD_* (0..8)
cb_eng_road_width:      .res 2          ; Current road_width >> 16 ($0000..$0308+)
cb_eng_rw_lo:           .res 2          ; Low 16 bits of 32-bit road_width accumulator
cb_eng_rw_next:         .res 2          ; Target width for active WH width transition
cb_eng_rw_adj:          .res 2          ; Signed adjustment speed for active WH transition
cb_eng_change_width:    .res 2          ; Non-zero while width ramp is in progress

; Exported under both names so mesen_diff.lua (cb_rd_split_state) and ABI docs match
cb_rd_split_state:
cb_eng_rd_split_state:  .res 2          ; Authentic 12-state rd_split_state (0..11)
cb_road0_h:             .res 2          ; Signed road0_h[32] - road0_h[223] matching cb_oracle!

cb_eng_rw_orig:         .res 2          ; Saved width/pos at split or merge entry
cb_eng_rw_merge:        .res 2          ; road_width >> 3 saved at merge entry
cb_eng_route_selected:  .res 2          ; $FFFF = Left, $0000 = Right
cb_eng_route_updated:   .res 2          ; Bit 0 = route choice committed at pos > $0168
cb_eng_split_x_bias:    .res 2          ; Smooth lateral camera bias during wide split/merge
cb_eng_split_prev_rw:   .res 2          ; Previous road_width during split/merge for delta tracking

; Authentic rom0 curve & width/height table cursors
cb_eng_curve_off:       .res 2          ; Byte offset into active curve table (ROM10)
cb_eng_wh_off:          .res 2          ; Byte offset into active width/height table (ROM10)
cb_eng_road_curve:      .res 2          ; Authentic raw road_curve word (0=straight, >0=bend)
cb_eng_road_type:       .res 2          ; Authentic 1=STRAIGHT, 2=RIGHT, 3=LEFT

cb_eng_sky_hscroll:     .res 2          ; BG2 skybox horizontal scroll (0..511)
cb_eng_sky_hscroll_fp:  .res 2          ; Signed 16-bit fractional skybox H-scroll
cb_eng_sky_vscroll:     .res 2          ; BG2 skybox vertical parallax (0..16)

cb_eng_cur_curve:       .res 2          ; Signed instantaneous curve rate (-24..+24) for Ferrari/sky
cb_eng_incline:         .res 2          ; Road slope: 0=downhill, 1=flat, 2=uphill

; Authentic ORoad::setup_road_y() stateful heightmap driver state
cb_eng_pos_fine:        .res 2          ; Granular position (advances speed / 128 per 60 Hz frame)
cb_eng_pos_fine_rem:    .res 2          ; Sub-unit remainder (0..127)
cb_eng_pos_fine_diff:   .res 2          ; Delta pos_fine this frame (0..2)
cb_eng_height_ctrl:     .res 2          ; 0=clear, 1=init, 2=elev, 3=delay, 4=mixed, 5=horizon
cb_eng_height_ctrl2:    .res 2          ; Block mode from ROM10 heightmap header (0..4)
cb_eng_height_lookup:   .res 2          ; Pending compact heightmap index (0..N-1)
cb_eng_height_lkp_wrk:  .res 2          ; Working compact heightmap index
cb_eng_height_addr:     .res 2          ; 16-bit ROM10 offset of active heightmap data words
cb_eng_height_index:    .res 2          ; Current word index within active heightmap block
cb_eng_height_inc:      .res 2          ; Pending +1 increment to height_index
cb_eng_height_step:     .res 2          ; Progress counter within current height entry
cb_eng_height_delay:    .res 2          ; Signed hold counter for ctrl2=1/2/3
cb_eng_do_height_inc:   .res 2          ; Part 1/2 (1) vs Part 3 (0) flag for delay/mixed
cb_eng_step_adjust:     .res 2          ; Divisor from heightmap block header (>= 1)
cb_eng_down_mult:       .res 2          ; Descent speed multiplier (>= 1)
cb_eng_up_mult:         .res 2          ; Ascent speed multiplier (>= 1)
cb_eng_elevation:       .res 2          ; -1=DOWN, 0=NO_CHANGE, +1=UP
cb_eng_hbase_cur:       .res 2          ; Persistent horizon base ($0240 default, updated by ctrl2=4)
cb_eng_horizon_mod:     .res 2          ; Signed (target_horizon - hbase_cur) for ctrl2=4

; Descriptor elevation outputs written to CannonballSceneDesc
cb_eng_hill_hbase:      .res 2          ; Effective horizon_base sent to GSU
cb_eng_hill_hstart:     .res 2          ; Effective height_start ($0100..$01FF)
cb_eng_hill_hend:       .res 2          ; Effective height_end ($0100..$01FF)
cb_eng_hill_deltas:     .res 12         ; 6 signed words hill_deltas[0..5]

cb_eng_timer_sec:       .res 2          ; Countdown seconds (0..99, starts 80)
cb_eng_timer_sub:       .res 2          ; 60 Hz frame sub-counter (60..1)
cb_eng_score_lo:        .res 2          ; 32-bit score low word
cb_eng_score_hi:        .res 2          ; 32-bit score high word
cb_eng_obj_veh_count:   .res 2          ; Pass 2 SuperFX OBJ vehicle cmd count (0..8)
cb_eng_obj_tile_rows:   .res 2          ; Pass 2 SuperFX OBJ arena allocated rows (0..5)
cb_eng_prev_brake:      .res 1          ; Previous Ferrari brake-lamp state (0/2) for CGRAM toggle
cb_eng_brake_pad:       .res 1

cb_eng_rng:             .res 2          ; 16-bit Galois LFSR deterministic PRNG
cb_eng_tmp:             .res 2          ; Internal scratch
cb_eng_tmp2:            .res 2          ; Internal scratch 2
cb_eng_tmp3:            .res 2          ; Internal scratch 3

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM — 65816 Engine Logic)
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; cb_engine_next_rng
; Advances 16-bit Galois LFSR PRNG and returns next pseudo-random word in A (16-bit).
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
; cb_engine_on_stage_loaded
; Resets active stage curve, width/height, split, and heightmap cursors when
; cb_stage_load activates a new stage (0..14).
; Preconditions: DB = $80.
; ------------------------------------------------------------------------------
cb_engine_on_stage_loaded:
        RW_push set:a8i16
        RW a16
        stz     a:cb_eng_curve_off
        stz     a:cb_eng_wh_off
        stz     a:cb_eng_road_curve
        lda     #$0001
        sta     a:cb_eng_road_type
        stz     a:cb_eng_cur_curve
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_change_width
        stz     a:cb_rd_split_state
        stz     a:cb_eng_split_x_bias
        stz     a:cb_eng_route_updated
        stz     a:cb_eng_route_selected
        stz     a:cb_eng_height_lookup
        stz     a:cb_eng_height_ctrl
        lda     #$0001
        sta     a:cb_eng_incline
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_engine_init
; Initializes Stage 0 (Coconut Beach) course, Ferrari, traffic, scenery, and HUD.
; Preconditions: GSU_SCMR = $00, DB = $80.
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
        lda     #$01C2                          ; Authentic Coconut Beach start width (450)!
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_rw_next
        stz     a:cb_eng_rw_adj
        stz     a:cb_eng_change_width

        stz     a:cb_rd_split_state
        stz     a:cb_road0_h
        stz     a:cb_eng_rw_orig
        stz     a:cb_eng_rw_merge
        stz     a:cb_eng_route_selected
        stz     a:cb_eng_route_updated
        stz     a:cb_eng_split_x_bias
        stz     a:cb_eng_split_prev_rw

        stz     a:cb_eng_curve_off
        stz     a:cb_eng_wh_off
        stz     a:cb_eng_road_curve
        lda     #$0001
        sta     a:cb_eng_road_type

        stz     a:cb_eng_sky_hscroll
        stz     a:cb_eng_sky_hscroll_fp
        stz     a:cb_eng_sky_vscroll
        stz     a:cb_eng_cur_curve
        lda     #$0001                          ; Level road
        sta     a:cb_eng_incline

        lda     #104                            ; Flat horizon for horizon_base = $0240 at 176 H
        sta     z:cb_eng_horizon_y
        sta     z:cb_eng_crest_top
        lda     #((CB_SCREEN_H - 1) - 104)
        sta     z:cb_eng_road_span
        stz     z:cb_eng_crest_scan_row
        stz     z:cb_eng_road_fb_valid

        stz     a:cb_eng_pos_fine
        stz     a:cb_eng_pos_fine_rem
        stz     a:cb_eng_pos_fine_diff
        stz     a:cb_eng_height_ctrl
        stz     a:cb_eng_height_ctrl2
        stz     a:cb_eng_height_lookup
        stz     a:cb_eng_height_lkp_wrk
        stz     a:cb_eng_height_addr
        stz     a:cb_eng_height_index
        stz     a:cb_eng_height_inc
        stz     a:cb_eng_height_step
        stz     a:cb_eng_height_delay
        stz     a:cb_eng_do_height_inc
        lda     #$0003
        sta     a:cb_eng_step_adjust
        sta     a:cb_eng_down_mult
        sta     a:cb_eng_up_mult
        stz     a:cb_eng_elevation
        lda     #$0240
        sta     a:cb_eng_hbase_cur
        sta     a:cb_eng_hill_hbase
        stz     a:cb_eng_horizon_mod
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
        stz     a:cb_eng_obj_veh_count
        stz     a:cb_eng_obj_tile_rows
        stz     a:cb_eng_prev_brake

        stz     z:cb_eng_spr_count
        stz     z:cb_eng_queue_off
        stz     z:cb_eng_raw_scen_cnt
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
; _cb_recompute_cur_curve (internal, ROM2 — A8, I16, DB=$80)
; Derives cb_eng_cur_curve (-24..+24) for cb_oferrari centrifugal pull & sky
; parallax from authentic (cb_eng_road_curve, cb_eng_road_type, cb_eng_road_ctrl).
; ------------------------------------------------------------------------------
_cb_recompute_cur_curve:
        RW_assume a8i16
        RW a16
        lda     a:cb_eng_road_type
        cmp     #2
        bcc     @cc_zero                        ; 0 or 1 = STRAIGHT
        lda     a:cb_eng_road_curve
        beq     @cc_zero
        ; mag = clamp(1024 / road_curve, 4, 24)
        cmp     #256
        bcc     @cc_div
        lda     #4
        bra     @cc_apply_sign
@cc_div:
        sta     a:cb_eng_tmp
        lda     #1024
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_tmp
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     RDDIVL
        cmp     #4
        bcs     @cc_chk_hi
        lda     #4
@cc_chk_hi:
        cmp     #25
        bcc     @cc_apply_sign
        lda     #24
@cc_apply_sign:
        sta     a:cb_eng_tmp                    ; unsigned mag (4..24)
        ; road_type == 2 (RIGHT) -> +mag, road_type == 3 (LEFT) -> -mag
        lda     a:cb_eng_road_type
        cmp     #3
        bne     @cc_chk_r1inv
        lda     a:cb_eng_tmp
        eor     #$FFFF
        inc     a
        sta     a:cb_eng_tmp
@cc_chk_r1inv:
        ; On CB_ROAD_R1_SPLIT (8), Road 1 bends opposite to Road 0 -> negate curve sign!
        lda     a:cb_eng_road_ctrl
        cmp     #CB_ROAD_R1_SPLIT
        bne     @cc_store
        lda     a:cb_eng_tmp
        eor     #$FFFF
        inc     a
        sta     a:cb_eng_tmp
@cc_store:
        lda     a:cb_eng_tmp
        sta     a:cb_eng_cur_curve
        RW a8
        rts
@cc_zero:
        RW_assume a16
        stz     a:cb_eng_cur_curve
        RW a8
        rts

; ------------------------------------------------------------------------------
; cb_engine_sync_warp_pos
; Fast-forwards active stage's width/height and curve tables up to cb_eng_road_seg
; (matching cb_oracle.cpp:1042-1065) after a boot warp!
; Preconditions: DB = $80, cb_eng_road_seg & active stage descriptors set.
; ------------------------------------------------------------------------------
cb_engine_sync_warp_pos:
        RW_push set:a8i16
        RW a16
        stz     a:cb_eng_curve_off
        stz     a:cb_eng_wh_off
        stz     a:cb_eng_change_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_rd_split_state
        stz     a:cb_eng_split_x_bias
        stz     a:cb_eng_road_curve
        lda     #$0001
        sta     a:cb_eng_road_type
        stz     a:cb_eng_height_lookup
        stz     a:cb_eng_height_ctrl

        ; 1) Fast-forward width/height table up to cb_eng_road_seg
        lda     a:cb_eng_wh_addr
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_eng_track_meta_bank
        sta     z:ZPAD+2
        RW a16
@warp_wh_loop:
        ldy     a:cb_eng_wh_off
        lda     [ZPAD],y                        ; pos
        cmp     #$7FFF
        bcs     @warp_wh_done
        cmp     a:cb_eng_road_seg
        beq     @warp_wh_take
        bcs     @warp_wh_done
@warp_wh_take:
        iny
        iny
        lda     [ZPAD],y                        ; is_width
        beq     @warp_wh_next                   ; skip height triggers on warp
        iny
        iny
        lda     [ZPAD],y                        ; width
        sta     a:cb_eng_road_width
@warp_wh_next:
        lda     a:cb_eng_wh_off
        clc
        adc     #8
        sta     a:cb_eng_wh_off
        bra     @warp_wh_loop
@warp_wh_done:

        ; 2) Fast-forward curve table up to cb_eng_road_seg
        lda     a:cb_eng_curve_addr
        sta     z:ZPAD+0
@warp_crv_loop:
        ldy     a:cb_eng_curve_off
        lda     [ZPAD],y                        ; pos
        cmp     #$7FFF
        bcs     @warp_crv_done
        cmp     a:cb_eng_road_seg
        beq     @warp_crv_take
        bcs     @warp_crv_done
@warp_crv_take:
        iny
        iny
        lda     [ZPAD],y                        ; road_curve
        sta     a:cb_eng_road_curve
        iny
        iny
        lda     [ZPAD],y                        ; road_type
        sta     a:cb_eng_road_type
        lda     a:cb_eng_curve_off
        clc
        adc     #6
        sta     a:cb_eng_curve_off
        bra     @warp_crv_loop
@warp_crv_done:
        RW a8
        jsr     _cb_recompute_cur_curve
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_read_gsu_road_feedback (internal, ROM2 — A8, I16, DB=$80)
; Reads previous frame's horizon_snes_y, crest feedback, and cb_road0_h
; (= CB_SCR_ROAD0_H[223] - CB_SCR_ROAD0_H[32], exact sign match to cb_oracle!).
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_read_gsu_road_feedback:
        RW_assume a8i16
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
        ; Export authentic curve scalar cb_road0_h = CB_SCR_ROAD0_H[192] - CB_SCR_ROAD0_H[0]
        ; (exact sign match to cb_oracle's horizon vs bottom road0_h_sample; guard Frame 0!)
        lda     a:cb_eng_tick
        beq     @fb_r0h_zero
        lda     f:$70CC00 + (192 * 2)
        sec
        sbc     f:$70CC00 + (0 * 2)
        bra     @fb_r0h_st
@fb_r0h_zero:
        lda     #$0000
@fb_r0h_st:
        sta     a:cb_road0_h

        lda     f:$700000 + CB_OUT_HORIZON_Y_OFF,x
        cmp     #16
        bcc     @fb_invalid
        cmp     #(CB_SCREEN_H - 15)
        bcs     @fb_invalid
        sta     z:cb_eng_horizon_y
        lda     #(CB_SCREEN_H - 1)
        sec
        sbc     z:cb_eng_horizon_y
        sta     z:cb_eng_road_span

        lda     f:CB_CREST_FB_LONG + 4          ; fb_valid (0 or 1)
        beq     @fb_invalid
        sta     z:cb_eng_road_fb_valid
        lda     f:CB_CREST_FB_LONG + 0          ; crest_top (48..175)
        sta     z:cb_eng_crest_top
        lda     f:CB_CREST_FB_LONG + 2          ; crest_scan_row (0..254)
        sta     z:cb_eng_crest_scan_row
        RW a8
        rts

@fb_invalid:
        RW_assume a16
        lda     #104
        sta     z:cb_eng_horizon_y
        sta     z:cb_eng_crest_top
        lda     #((CB_SCREEN_H - 1) - 104)
        sta     z:cb_eng_road_span
        stz     z:cb_eng_crest_scan_row
        stz     z:cb_eng_road_fb_valid
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_check_road_split (internal, ROM2 — A8, I16, DB=$80)
; Exact 1:1 port of CannonBall OInitEngine::check_road_split() (states 0..11).
; ------------------------------------------------------------------------------
_cb_check_road_split:
        RW_assume a8i16
        RW a16
        lda     a:cb_rd_split_state
        cmp     #12
        bcc     @sp_dispatch
        stz     a:cb_rd_split_state
        lda     #$0000
@sp_dispatch:
        asl     a
        tax
        jmp     (.loword(@sp_jump_tbl),x)

@sp_jump_tbl:
        .word   .loword(@sp_state0)             ; 0: SPLIT_NONE
        .word   .loword(@sp_init_split1)        ; 1: SPLIT_INIT
        .word   .loword(@sp_state2)             ; 2: SPLIT_CHOICE1 (wait seg >= $3F)
        .word   .loword(@sp_init_split2)        ; 3: SPLIT_CHOICE2 (widen to > $FF)
        .word   .loword(@sp_init_split3)        ; 4: WIDEN (> $168 commit route, > $300 remove other)
        .word   .loword(@sp_state5)             ; 5: REMOVE_OTHER (wait !road_curve)
        .word   .loword(@sp_init_split5)        ; 6: SINGLE_STRAIGHT (wait road_curve != 0)
        .word   .loword(@sp_init_split6)        ; 7: FINAL_CURVE (wait !road_curve)
        .word   .loword(@sp_state8)             ; 8: INIT_MERGE -> 9
        .word   .loword(@sp_init_split9)        ; 9: MERGE
        .word   .loword(@sp_init_split9)        ; 10: MERGE (narrowing to $D4)
        .word   .loword(@sp_init_split10)       ; 11: CHECKPT (wait seg > $180 -> next stage)

; --- State 0: Check if road_seg > ROAD_END ($079C) ---
@sp_state0:
        RW_assume a16
        lda     a:cb_eng_road_seg
        cmp     #(CB_ROAD_END_SEG + 1)
        bcs     @sp_reached_end
        brl     @sp_ret
@sp_reached_end:
        ; Level 4 (Stages 10..14) -> Goal Ending!
        lda     a:cb_eng_stage_level
        cmp     #4
        bcc     @sp_init_split1
        RW a8
        lda     #$00
        jsl     cb_stage_fork_check
        lda     a:cb_ferrari_manual
        bne     @sp_goal_hold
        ; Attract auto-cruise loops smoothly back to Stage 0
        lda     #$00
        ldx     #$0000
        jsl     cb_stage_load
        RW a16
        lda     #80
        sta     a:cb_eng_timer_sec
        lda     #$0001
        sta     a:cb_eng_lap
        brl     @sp_ret
@sp_goal_hold:
        RW_assume a8
        RW a16
        lda     #CB_ROAD_END_SEG
        sta     a:cb_eng_road_seg
        brl     @sp_ret

; --- State 1: init_split1 — Enter curved ROAD_DATA_SPLIT Y-fork ---
@sp_init_split1:
        RW_assume a16
        lda     #$0002                          ; SPLIT_CHOICE1
        sta     a:cb_rd_split_state
        lda     #CB_ROAD_BOTH_P0_INV            ; 5: Both roads, invert Road 1!
        sta     a:cb_eng_road_ctrl
        lda     a:cb_eng_road_width
        sta     a:cb_eng_rw_orig
        sta     a:cb_eng_split_prev_rw
        stz     a:cb_eng_split_x_bias
        stz     a:cb_eng_road_seg
        stz     a:cb_eng_seg_frac
        stz     a:cb_eng_change_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_route_updated
        stz     a:cb_eng_route_selected

        ; Bind curved ROAD_DATA_SPLIT spline + curve + wh tables (all in ROM10!)
        lda     #.loword(cb_split_spline)
        sta     a:cb_eng_spline_addr
        lda     #(^cb_split_spline & $00FF)
        sta     a:cb_eng_spline_bank
        lda     #CB_SPLIT_SPLINE_LEN
        sta     a:cb_eng_spline_len
        lda     #.loword(cb_split_curve)
        sta     a:cb_eng_curve_addr
        lda     #.loword(cb_split_wh)
        sta     a:cb_eng_wh_addr
        stz     a:cb_eng_curve_off
        stz     a:cb_eng_wh_off
        stz     a:cb_eng_road_curve
        lda     #$0001
        sta     a:cb_eng_road_type
        stz     a:cb_eng_cur_curve
        brl     @sp_ret

; --- State 2: SPLIT_CHOICE1 — Approach fork until seg >= $3F ---
@sp_state2:
        RW_assume a16
        lda     a:cb_eng_road_seg
        cmp     #$003F
        bcs     @sp_init_split2
        brl     @sp_ret

; --- State 3: init_split2 — Begin widening fork; player chooses branch ---
@sp_init_split2:
        RW_assume a16
        lda     #$0003                          ; SPLIT_CHOICE2
        sta     a:cb_rd_split_state
        lda     a:cb_eng_road_seg
        sec
        sbc     #$003F
        bpl     @s2_pos
        lda     #$0000
@s2_pos:
        asl     a
        asl     a
        asl     a                               ; (seg - $3F) << 3
        clc
        adc     a:cb_eng_rw_orig
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        cmp     #$0100                          ; pos > $FF?
        bcs     @s2_to_s3
        brl     @sp_ret
@s2_to_s3:
        stz     a:cb_eng_route_updated
        ; Fall through into init_split3!

; --- State 4: init_split3 — Physical Y-fork split & route commitment ---
@sp_init_split3:
        RW_assume a16
        lda     #$0004
        sta     a:cb_rd_split_state
        lda     a:cb_eng_road_seg
        sec
        sbc     #$003F
        bpl     @s3_pos
        lda     #$0000
@s3_pos:
        asl     a
        asl     a
        asl     a
        clc
        adc     a:cb_eng_rw_orig
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo

        ; Check if route choice should be committed (pos > $0168 and !route_updated)
        lda     a:cb_eng_route_updated
        and     #$0001
        bne     @s3_track_bias
        lda     a:cb_eng_road_width
        cmp     #$0169                          ; > $0168?
        bcc     @s3_chk_300

        ; Commit Left (cb_car_x < 0) vs Right (cb_car_x >= 0)!
        lda     #$0001
        sta     a:cb_eng_route_updated
        stz     a:cb_eng_route_selected
        stz     a:cb_eng_fork_choice
        lda     a:cb_car_x
        bpl     @s3_chose_right
        ; Player chose LEFT branch (Road 0)!
        lda     #$FFFF
        sta     a:cb_eng_route_selected
        lda     #$0001
        sta     a:cb_eng_fork_choice
        inc     a:cb_eng_stage_lookup           ; Authentic +1 lookup during Left split!
@s3_chose_right:
        lda     a:cb_eng_road_width
        sta     a:cb_eng_split_prev_rw
        bra     @s3_chk_300

@s3_track_bias:
        ; Smoothly shift lateral camera bias by delta_rw so chosen branch stays centered
        ; inside cb_oferrari.s's +-420 clamp as road_width widens from $168 to $308!
        lda     a:cb_eng_road_width
        sec
        sbc     a:cb_eng_split_prev_rw
        bmi     @s3_chk_300
        beq     @s3_chk_300
        sta     a:cb_eng_tmp                    ; delta_rw > 0
        lda     a:cb_eng_road_width
        sta     a:cb_eng_split_prev_rw
        lda     a:cb_eng_route_selected
        beq     @s3_bias_right
        ; Left branch: bias -= delta_rw
        lda     a:cb_eng_split_x_bias
        sec
        sbc     a:cb_eng_tmp
        sta     a:cb_eng_split_x_bias
        bra     @s3_chk_300
@s3_bias_right:
        ; Right branch: bias += delta_rw
        lda     a:cb_eng_split_x_bias
        clc
        adc     a:cb_eng_tmp
        sta     a:cb_eng_split_x_bias

@s3_chk_300:
        lda     a:cb_eng_road_width
        cmp     #$0301                          ; > $0300?
        bcs     @sp_init_split4
        brl     @sp_ret

; --- State 5: init_split4 — Road fully split; disable other road! ---
@sp_init_split4:
        RW_assume a16
        lda     #$0005
        sta     a:cb_rd_split_state
        lda     a:cb_eng_route_selected
        beq     @s4_r1_split
        lda     #CB_ROAD_R0_SPLIT               ; 7: Road 0 ON, Road 1 OFF!
        bra     @s4_set_rc
@s4_r1_split:
        lda     #CB_ROAD_R1_SPLIT               ; 8: Road 0 OFF, Road 1 ON!
@s4_set_rc:
        sta     a:cb_eng_road_ctrl
        ; Fall through check: if !road_curve -> init_split5
@sp_state5:
        RW_assume a16
        lda     a:cb_eng_road_curve
        beq     @sp_init_split5
        brl     @sp_ret

; --- State 6: init_split5 — Single road straight; wait for final curve ---
@sp_init_split5:
        RW_assume a16
        lda     #$0006
        sta     a:cb_rd_split_state
        lda     a:cb_eng_road_curve
        bne     @sp_init_split6
        brl     @sp_ret

; --- State 7: init_split6 — On final curve of split; wait for straight ---
@sp_init_split6:
        RW_assume a16
        lda     #$0007
        sta     a:cb_rd_split_state
        lda     a:cb_eng_road_curve
        beq     @sp_init_split7
        brl     @sp_ret

; --- State 8: init_split7 — Init pre-checkpoint road merge ---
@sp_init_split7:
        RW_assume a16
        lda     #$0008
        sta     a:cb_rd_split_state
        lda     #CB_ROAD_BOTH_P0                ; 3: Both roads merge smoothly!
        sta     a:cb_eng_road_ctrl
        lda     a:cb_eng_road_seg
        sta     a:cb_eng_rw_orig
        lda     a:cb_eng_road_width
        sta     a:cb_eng_split_prev_rw
        lsr     a
        lsr     a
        lsr     a                               ; road_width >> 3
        sta     a:cb_eng_rw_merge
        brl     @sp_ret

@sp_state8:
        RW_assume a16
        lda     #$0009
        sta     a:cb_rd_split_state
        brl     @sp_ret

; --- States 9 & 10: init_split9 — Narrow road_width smoothly back to $00D4 ---
@sp_init_split9:
        RW_assume a16
        lda     #$000A                          ; State 10
        sta     a:cb_rd_split_state
        ; d0 = (road_width_merge - (road_seg - road_width_orig)) << 3
        lda     a:cb_eng_road_seg
        sec
        sbc     a:cb_eng_rw_orig
        sta     a:cb_eng_tmp
        lda     a:cb_eng_rw_merge
        sec
        sbc     a:cb_eng_tmp
        bmi     @s9_done_merge
        asl     a
        asl     a
        asl     a
        cmp     #$00D5                          ; <= $00D4 (RD_WIDTH_MERGE)?
        bcc     @s9_done_merge

        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        ; Unwind split_x_bias smoothly toward 0 by delta_rw = prev_rw - new_rw
        lda     a:cb_eng_split_prev_rw
        sec
        sbc     a:cb_eng_road_width
        bmi     @s9_ret
        beq     @s9_ret
        sta     a:cb_eng_tmp                    ; delta_rw > 0
        lda     a:cb_eng_road_width
        sta     a:cb_eng_split_prev_rw
        lda     a:cb_eng_split_x_bias
        beq     @s9_ret
        bpl     @s9_unw_pos
        ; Negative bias (Left branch): add delta_rw, clamp <= 0
        clc
        adc     a:cb_eng_tmp
        bmi     @s9_st_bias
        lda     #$0000
        bra     @s9_st_bias
@s9_unw_pos:
        ; Positive bias (Right branch): sub delta_rw, clamp >= 0
        sec
        sbc     a:cb_eng_tmp
        bpl     @s9_st_bias
        lda     #$0000
@s9_st_bias:
        sta     a:cb_eng_split_x_bias
@s9_ret:
        brl     @sp_ret

@s9_done_merge:
        lda     #$00D4
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_split_x_bias
        ; Fall through into init_split10!

; --- State 11: init_split10 — Checkpoint Sign -> Next Stage! ---
@sp_init_split10:
        RW_assume a16
        lda     #$000B                          ; State 11
        sta     a:cb_rd_split_state
        lda     a:cb_eng_road_seg
        cmp     #$0181                          ; > $0180 (384)?
        bcc     @sp_ret

        ; Checkpoint crossed! Advance cleanly along committed branch!
        stz     a:cb_rd_split_state
        stz     a:cb_eng_split_x_bias
        lda     a:cb_eng_route_selected
        bne     @s10_go_left
        RW a8
        lda     #$02                            ; Force Right (committed in State 4)
        bra     @s10_do_fork
@s10_go_left:
        RW_assume a16
        RW a8
        lda     #$01                            ; Force Left (committed in State 4)
@s10_do_fork:
        jsl     cb_stage_fork_check
        RW a16

@sp_ret:
        RW_assume a16
        ; Authentic CannonBall single-branch road-edge clamp during wide split (states 4..7):
        ; keeps effective world car X within +-320 of chosen branch center (+-road_width),
        ; matching oferrari.cpp so the car never drifts into the central desert during splits!
        ; Skip while stopped/recovering from crash (speed < 16) so cb_ocrash can re-center car_x.
        lda     a:cb_ferrari_speed
        cmp     #16
        bcc     @sp_ret_a8
        lda     a:cb_rd_split_state
        cmp     #4
        bcc     @sp_ret_a8
        cmp     #8
        bcs     @sp_ret_a8
        lda     a:cb_eng_route_updated
        and     #$0001
        beq     @sp_ret_a8
        lda     a:cb_eng_road_width
        cmp     #$0169
        bcc     @sp_ret_a8
        lda     a:cb_eng_route_selected
        beq     @sp_clamp_right
        ; Left branch (Road 0 centered at -road_width): clamp car_x_eff <= -road_width + 320
        ; => cb_car_x <= 320 - road_width - split_x_bias
        lda     #320
        sec
        sbc     a:cb_eng_road_width
        sec
        sbc     a:cb_eng_split_x_bias
        sta     a:cb_eng_tmp                    ; max allowed cb_car_x (signed)
        sec
        sbc     a:cb_car_x                      ; max - cb_car_x
        bpl     @sp_ret_a8
        lda     a:cb_eng_tmp
        sta     a:cb_car_x
        bra     @sp_ret_a8
@sp_clamp_right:
        ; Right branch (Road 1 centered at +road_width): clamp car_x_eff >= +road_width - 320
        ; => cb_car_x >= road_width - 320 - split_x_bias
        lda     a:cb_eng_road_width
        sec
        sbc     #320
        sec
        sbc     a:cb_eng_split_x_bias
        sta     a:cb_eng_tmp                    ; min allowed cb_car_x (signed)
        lda     a:cb_car_x
        sec
        sbc     a:cb_eng_tmp                    ; cb_car_x - min
        bpl     @sp_ret_a8
        lda     a:cb_eng_tmp
        sta     a:cb_car_x
@sp_ret_a8:
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_mul_s16_u8_shr8 (internal, ROM2 — A16, I16, DB=$80)
; Computes signed 16-bit (cb_eng_tmp * cb_eng_tmp2) >> 8 where cb_eng_tmp is
; signed 16-bit (-2048..+2048) and cb_eng_tmp2 is unsigned 8-bit (0..255).
; Out:      A (16-bit) = signed result
; ------------------------------------------------------------------------------
_cb_mul_s16_u8_shr8:
        RW_assume a16i16
        stz     a:cb_eng_tmp3                   ; sign flag
        lda     a:cb_eng_tmp
        bpl     @ms_pos
        eor     #$FFFF
        inc     a
        sta     a:cb_eng_tmp
        inc     a:cb_eng_tmp3
@ms_pos:
        ; Split |v| = hi*256 + lo; (|v| * f) >> 8 = hi*f + ((lo*f) >> 8)
        RW a8
        lda     a:cb_eng_tmp                    ; lo byte
        sta     WRMPYA
        lda     a:cb_eng_tmp2                   ; u8 factor
        sta     WRMPYB
        nop
        nop
        nop
        nop
        lda     RDMPYH                          ; (lo * f) >> 8
        sta     a:cb_eng_tmp3+1                 ; Save u8 partial (tmp3 lo holds sign flag 0/1)
        lda     a:cb_eng_tmp+1                  ; hi byte
        sta     WRMPYA
        lda     a:cb_eng_tmp2
        sta     WRMPYB
        lda     a:cb_eng_tmp3+1                 ; Move saved (lo * f) >> 8 into u16 cb_eng_tmp2
        sta     a:cb_eng_tmp2
        stz     a:cb_eng_tmp2+1
        stz     a:cb_eng_tmp3+1
        nop
        nop
        RW a16
        lda     RDMPYL                          ; hi * f
        clc
        adc     a:cb_eng_tmp2
        ldx     a:cb_eng_tmp3
        beq     @ms_ret
        eor     #$FFFF
        inc     a
@ms_ret:
        rts

; Reset static tracker for a8i16 routines below
RW_assume a8i16

; ------------------------------------------------------------------------------
; _cb_setup_road_y (internal, ROM2 — A8, I16, DB=$80)
; Authentic stateful port of ORoad::setup_road_y() reading ROM10 HEIGHTMAP_DATA
; blocks (ctrl2 = 0, 1, 2, 3, 4) and populating cb_eng_hill_* + cb_eng_incline.
; ------------------------------------------------------------------------------
_cb_setup_road_y:
        RW_assume a8i16
        RW a16

        ; Point ZPAD+2 at ROM10 (^cb_heightmap_ptrs)
        RW a8
        lda     #^cb_heightmap_ptrs
        sta     z:ZPAD+2
        RW a16

        ; Dispatch on cb_eng_height_ctrl (0..5)
        lda     a:cb_eng_height_ctrl
        beq     @hy_ctrl0
        cmp     #1
        beq     @hy_init_seg
        cmp     #2
        bne     @hy_chk3
        brl     @hy_do_elev
@hy_chk3:
        cmp     #3
        bne     @hy_chk4
        brl     @hy_do_delay
@hy_chk4:
        cmp     #4
        bne     @hy_chk5
        brl     @hy_do_mixed
@hy_chk5:
        brl     @hy_do_horz

; --- ctrl 0: Reset height_lookup = 0 & init segment 0 ---
@hy_ctrl0:
        stz     a:cb_eng_height_lookup

; --- ctrl 1: init_height_seg (oroad.cpp:677) ---
@hy_init_seg:
        stz     a:cb_eng_height_index
        stz     a:cb_eng_height_inc
        stz     a:cb_eng_elevation
        lda     #$0001
        sta     a:cb_eng_height_step

        lda     a:cb_eng_height_lookup
        cmp     #CB_HEIGHTMAP_COUNT
        bcc     @hy_lkp_ok
        lda     #$0000
@hy_lkp_ok:
        sta     a:cb_eng_height_lkp_wrk
        asl     a
        tax
        lda     f:cb_heightmap_ptrs,x
        sta     z:ZPAD+0                        ; ZPAD -> active heightmap block in ROM10

        ; +0 = ctrl2 (u8), +1 = step_adjust (u8 >= 1)
        ldy     #$0000
        lda     [ZPAD],y
        pha
        and     #$00FF
        sta     a:cb_eng_height_ctrl2
        pla
        xba
        and     #$00FF
        bne     @hy_sa_ok
        lda     #$0001
@hy_sa_ok:
        sta     a:cb_eng_step_adjust

        lda     a:cb_eng_height_ctrl2
        beq     @hy_init_c0
        cmp     #3
        bcc     @hy_init_c12
        beq     @hy_init_c3
        ; ctrl2 == 4: init_horizon_adjust
        ldy     #$0002
        lda     [ZPAD],y                        ; target_horizon
        sec
        sbc     a:cb_eng_hbase_cur
        sta     a:cb_eng_horizon_mod
        lda     z:ZPAD+0
        clc
        adc     #2
        sta     a:cb_eng_height_addr
        lda     #5
        sta     a:cb_eng_height_ctrl
        brl     @hy_do_horz

@hy_init_c0:
        ; ctrl2 == 0: +2 = down_mult (u8), +3 = up_mult (u8), +4.. = s16[]
        ldy     #$0002
        lda     [ZPAD],y
        pha
        and     #$00FF
        bne     @hy_dm_ok
        lda     #$0001
@hy_dm_ok:
        sta     a:cb_eng_down_mult
        pla
        xba
        and     #$00FF
        bne     @hy_um_ok
        lda     #$0001
@hy_um_ok:
        sta     a:cb_eng_up_mult
        lda     z:ZPAD+0
        clc
        adc     #4
        sta     a:cb_eng_height_addr
        lda     #2
        sta     a:cb_eng_height_ctrl
        brl     @hy_do_elev

@hy_init_c12:
        ; ctrl2 == 1/2: +2 = height_delay (s16), +4.. = s16[]
        ldy     #$0002
        lda     [ZPAD],y
        sta     a:cb_eng_height_delay
        lda     z:ZPAD+0
        clc
        adc     #4
        sta     a:cb_eng_height_addr
        lda     #$0001
        sta     a:cb_eng_do_height_inc
        lda     #$0100
        sta     a:cb_eng_hill_hend
        lda     #3
        sta     a:cb_eng_height_ctrl
        brl     @hy_do_delay

@hy_init_c3:
        ; ctrl2 == 3: mixed elevation
        ldy     #$0002
        lda     [ZPAD],y
        sta     a:cb_eng_height_delay
        lda     z:ZPAD+0
        clc
        adc     #4
        sta     a:cb_eng_height_addr
        lda     #$0001
        sta     a:cb_eng_do_height_inc
        lda     #4
        sta     a:cb_eng_height_ctrl
        brl     @hy_do_mixed

; --- ctrl 2: do_elevation (oroad.cpp:738) ---
@hy_do_elev:
        RW_assume a16
        ; height_step += pos_fine_diff * 12
        lda     a:cb_eng_pos_fine_diff
        asl     a
        asl     a                               ; *4
        sta     a:cb_eng_tmp
        asl     a                               ; *8
        clc
        adc     a:cb_eng_tmp                    ; *12
        clc
        adc     a:cb_eng_height_step
        sta     a:cb_eng_height_step

        ; d3 = step_adjust * (up_mult if UP, down_mult if DOWN, else 1)
        lda     a:cb_eng_step_adjust
        sta     a:cb_eng_tmp
        lda     a:cb_eng_elevation
        beq     @he_d3_ok
        bpl     @he_mul_up
        RW a8
        lda     a:cb_eng_tmp
        sta     WRMPYA
        lda     a:cb_eng_down_mult
        bra     @he_do_mul
@he_mul_up:
        RW_assume a16
        RW a8
        lda     a:cb_eng_tmp
        sta     WRMPYA
        lda     a:cb_eng_up_mult
@he_do_mul:
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        bne     @he_st_d3
        lda     #$0001
@he_st_d3:
        sta     a:cb_eng_tmp
@he_d3_ok:
        ; d1 = min($FF, height_step / d3) + $0100
        lda     a:cb_eng_height_step
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_tmp
        bne     @he_div_nz
        lda     #$01
@he_div_nz:
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     RDDIVL
        cmp     #$0100
        bcc     @he_d1_ok
        lda     #$00FF
@he_d1_ok:
        clc
        adc     #$0100
        sta     a:cb_eng_hill_hstart
        sta     a:cb_eng_hill_hend

        lda     a:cb_eng_height_index
        clc
        adc     a:cb_eng_height_inc
        sta     a:cb_eng_height_index
        stz     a:cb_eng_height_inc

        lda     a:cb_eng_hill_hstart
        cmp     #$01FF
        bne     @he_chk_lkp
        lda     #$0001
        sta     a:cb_eng_height_step
        sta     a:cb_eng_height_inc
        stz     a:cb_eng_elevation
        brl     @hy_emit_std

@he_chk_lkp:
        lda     a:cb_eng_height_lookup
        beq     @he_go_emit
        lda     a:cb_eng_height_lkp_wrk
        bne     @he_go_emit
        lda     #$0001
        sta     a:cb_eng_height_ctrl
@he_go_emit:
        brl     @hy_emit_std

; --- ctrl 3: do_elevation_delay (oroad.cpp:811) ---
@hy_do_delay:
        RW_assume a16
        lda     a:cb_eng_pos_fine_diff
        asl     a
        asl     a
        sta     a:cb_eng_tmp
        asl     a
        clc
        adc     a:cb_eng_tmp
        sta     a:cb_eng_tmp2                   ; tmp2 = pos_fine_diff * 12

        lda     a:cb_eng_height_index
        clc
        adc     a:cb_eng_height_inc
        sta     a:cb_eng_height_index
        stz     a:cb_eng_height_inc

        lda     a:cb_eng_height_index
        beq     @hd_part13
        lda     a:cb_eng_do_height_inc
        beq     @hd_part13

        ; Part 2: Hold at $01FF while decrementing height_delay
        lda     a:cb_eng_tmp2
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_step_adjust
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     a:cb_eng_height_delay
        sec
        sbc     RDDIVL
        sta     a:cb_eng_height_delay
        lda     #$01FF
        sta     a:cb_eng_hill_hstart
        lda     a:cb_eng_height_delay
        bpl     @hd_go_emit
        stz     a:cb_eng_do_height_inc
@hd_go_emit:
        brl     @hy_emit_delay

@hd_part13:
        lda     a:cb_eng_height_step
        clc
        adc     a:cb_eng_tmp2
        sta     a:cb_eng_height_step
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_step_adjust
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     RDDIVL
        cmp     #$0100
        bcc     @hd_d1_ok
        lda     #$00FF
@hd_d1_ok:
        sta     a:cb_eng_tmp
        cmp     #$00FF
        bcc     @hd_chk_p3
        lda     #$00FF
        sta     a:cb_eng_tmp
        lda     #$0001
        sta     a:cb_eng_height_step
        sta     a:cb_eng_height_inc
        stz     a:cb_eng_elevation
@hd_chk_p3:
        lda     a:cb_eng_height_index
        beq     @hd_set_hs
        ; Part 3: invert counter ($FF - d1)
        lda     #$00FF
        sec
        sbc     a:cb_eng_tmp
        sta     a:cb_eng_tmp
        ; If Part 3 finished (height_index >= 2), end block cleanly
        lda     a:cb_eng_height_index
        cmp     #2
        bcc     @hd_set_hs
        lda     a:cb_eng_height_lookup
        cmp     a:cb_eng_height_lkp_wrk
        bne     @hd_end_set
        stz     a:cb_eng_height_lookup
@hd_end_set:
        lda     #$0001
        sta     a:cb_eng_height_ctrl
        stz     a:cb_eng_tmp
@hd_set_hs:
        lda     a:cb_eng_tmp
        clc
        adc     #$0100
        sta     a:cb_eng_hill_hstart
        brl     @hy_emit_delay

; --- ctrl 4: do_elevation_mixed (oroad.cpp:882) ---
@hy_do_mixed:
        RW_assume a16
        lda     a:cb_eng_pos_fine_diff
        asl     a
        asl     a
        sta     a:cb_eng_tmp
        asl     a
        clc
        adc     a:cb_eng_tmp
        sta     a:cb_eng_tmp2

        lda     a:cb_eng_height_index
        clc
        adc     a:cb_eng_height_inc
        sta     a:cb_eng_height_index
        stz     a:cb_eng_height_inc

        lda     a:cb_eng_height_index
        cmp     #6
        bcs     @hm_part23

        ; Part 1: look ahead at entries 0..5 with divisor 4
        lda     a:cb_eng_height_step
        clc
        adc     a:cb_eng_tmp2
        sta     a:cb_eng_height_step
        lsr     a
        lsr     a
        cmp     #$0100
        bcc     @hm_p1_ok
        lda     #$00FF
@hm_p1_ok:
        clc
        adc     #$0100
        sta     a:cb_eng_hill_hstart
        sta     a:cb_eng_hill_hend
        cmp     #$01FF
        bcc     @hm_p1_emit
        lda     #$0001
        sta     a:cb_eng_height_step
        sta     a:cb_eng_height_inc
        stz     a:cb_eng_elevation
@hm_p1_emit:
        brl     @hy_emit_std

@hm_part23:
        lda     a:cb_eng_do_height_inc
        beq     @hm_part3
        ; Part 2: hold on entry 6
        lda     a:cb_eng_tmp2
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_step_adjust
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     a:cb_eng_height_delay
        sec
        sbc     RDDIVL
        sta     a:cb_eng_height_delay
        lda     #$01FF
        sta     a:cb_eng_hill_hstart
        lda     #$0100
        sta     a:cb_eng_hill_hend
        lda     a:cb_eng_height_delay
        bpl     @hm_p23_emit
        lda     a:cb_eng_height_addr
        clc
        adc     #12
        sta     a:cb_eng_height_addr
        stz     a:cb_eng_do_height_inc
@hm_p23_emit:
        brl     @hy_emit_delay

@hm_part3:
        lda     a:cb_eng_height_step
        clc
        adc     a:cb_eng_tmp2
        sta     a:cb_eng_height_step
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_step_adjust
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     RDDIVL
        cmp     #$0100
        bcc     @hm_p3_ok
        lda     #$00FF
@hm_p3_ok:
        sta     a:cb_eng_tmp
        lda     #$01FF
        sec
        sbc     a:cb_eng_tmp
        sta     a:cb_eng_hill_hstart
        cmp     #$0100
        bne     @hm_p3_emit
        lda     a:cb_eng_height_lookup
        cmp     a:cb_eng_height_lkp_wrk
        bne     @hm_p3_end
        stz     a:cb_eng_height_lookup
@hm_p3_end:
        lda     #$0001
        sta     a:cb_eng_height_ctrl
@hm_p3_emit:
        brl     @hy_emit_delay

; --- ctrl 5: do_horizon_adjust (oroad.cpp:962, Gateway) ---
@hy_do_horz:
        RW_assume a16
        lda     a:cb_eng_pos_fine_diff
        asl     a
        asl     a
        sta     a:cb_eng_tmp
        asl     a
        clc
        adc     a:cb_eng_tmp
        clc
        adc     a:cb_eng_height_step
        sta     a:cb_eng_height_step
        sta     WRDIVL
        RW a8
        lda     a:cb_eng_step_adjust
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        RW a16
        lda     RDDIVL
        cmp     #$0100
        bcc     @hh_d1_ok
        lda     #$00FF
@hh_d1_ok:
        sta     a:cb_eng_tmp2                   ; 0..255
        lda     a:cb_eng_horizon_mod
        sta     a:cb_eng_tmp
        jsr     _cb_mul_s16_u8_shr8             ; (horizon_mod * d1) >> 8
        clc
        adc     a:cb_eng_hbase_cur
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
        lda     #$0001
        sta     a:cb_eng_incline

        ; End of horizon transition at d1 == $FF -> commit new horizon_base_cur!
        lda     a:cb_eng_tmp2
        cmp     #$00FF
        bcs     @hh_commit
        brl     @hy_exit_a16
@hh_commit:
        lda     a:cb_eng_height_addr
        sta     z:ZPAD+0
        ldy     #$0000
        lda     [ZPAD],y
        sta     a:cb_eng_hbase_cur
        lda     a:cb_eng_height_lookup
        cmp     a:cb_eng_height_lkp_wrk
        bne     @hh_done_ctrl
        stz     a:cb_eng_height_lookup
@hh_done_ctrl:
        lda     #$0001
        sta     a:cb_eng_height_ctrl
        brl     @hy_exit_a16

; --- Emit standard 6-entry hill_deltas[0..5] from ROM10 heightmap ---
@hy_emit_std:
        RW_assume a16
        lda     a:cb_eng_hbase_cur
        sta     a:cb_eng_hill_hbase
        lda     a:cb_eng_height_index
        asl     a
        clc
        adc     a:cb_eng_height_addr
        sta     z:ZPAD+0

        ; Copy 6 signed deltas, zeroing on -1 ($FFFF) sentinel
        ldx     #$0000
        ldy     #$0000
        stz     a:cb_eng_tmp                    ; hit_end flag
@hy_cp_loop:
        lda     a:cb_eng_tmp
        bne     @hy_cp_zero
        lda     [ZPAD],y
        cmp     #$FFFF
        bne     @hy_cp_store
        inc     a:cb_eng_tmp
@hy_cp_zero:
        lda     #$0000
@hy_cp_store:
        sta     a:cb_eng_hill_deltas,x
        iny
        iny
        inx
        inx
        cpx     #12
        bcc     @hy_cp_loop

        ; Check 7th word ([ZPAD],y) or hit_end for end of height segment (oroad.cpp:1114)
        lda     a:cb_eng_tmp
        bne     @hy_end_blk
        lda     [ZPAD],y
        cmp     #$FFFF
        bne     @hy_set_elev
@hy_end_blk:
        lda     a:cb_eng_height_lookup
        cmp     a:cb_eng_height_lkp_wrk
        bne     @hy_set_c1
        stz     a:cb_eng_height_lookup
@hy_set_c1:
        lda     #$0001
        sta     a:cb_eng_height_ctrl

@hy_set_elev:
        ; Update elevation & Ferrari incline pose from hill_deltas[0]
        lda     a:cb_eng_hill_deltas+0
        beq     @hy_el_flat
        bmi     @hy_el_down
        lda     #$0001
        sta     a:cb_eng_elevation
        lda     #$0002                          ; Uphill pose
        sta     a:cb_eng_incline
        bra     @hy_exit_a16
@hy_el_down:
        lda     #$FFFF
        sta     a:cb_eng_elevation
        stz     a:cb_eng_incline                ; Downhill pose
        bra     @hy_exit_a16
@hy_el_flat:
        stz     a:cb_eng_elevation
        lda     #$0001                          ; Level pose
        sta     a:cb_eng_incline
        bra     @hy_exit_a16

; --- Emit delayed/hold uniform hill_deltas[0..5] = (v0 * (hstart-$100)) >> 8 ---
@hy_emit_delay:
        RW_assume a16
        lda     a:cb_eng_hbase_cur
        sta     a:cb_eng_hill_hbase
        lda     a:cb_eng_height_addr
        sta     z:ZPAD+0
        ldy     #$0000
        lda     [ZPAD],y                        ; v0
        sta     a:cb_eng_tmp
        lda     a:cb_eng_hill_hstart
        sec
        sbc     #$0100
        and     #$00FF
        sta     a:cb_eng_tmp2
        jsr     _cb_mul_s16_u8_shr8             ; A = d_scaled
        sta     a:cb_eng_hill_deltas+0
        sta     a:cb_eng_hill_deltas+2
        sta     a:cb_eng_hill_deltas+4
        sta     a:cb_eng_hill_deltas+6
        sta     a:cb_eng_hill_deltas+8
        sta     a:cb_eng_hill_deltas+10
        lda     #$0100
        sta     a:cb_eng_hill_hstart
        sta     a:cb_eng_hill_hend
        ; Set incline from d_scaled
        lda     a:cb_eng_hill_deltas+0
        beq     @hd_inc_flat
        bmi     @hd_inc_dn
        lda     #$0002
        bra     @hd_inc_st
@hd_inc_dn:
        lda     #$0000
        bra     @hd_inc_st
@hd_inc_flat:
        lda     #$0001
@hd_inc_st:
        sta     a:cb_eng_incline

@hy_exit_a16:
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_update_road (internal, ROM2 — A8, I16, DB=$80)
; Exact port of OInitEngine::update_road() (split state, WH width/height table,
; curve table) + ORoad::setup_road_y() stateful heightmap update.
; ------------------------------------------------------------------------------
_cb_update_road:
        RW_assume a8i16

        ; 1) Process 12-state road split state machine
        jsr     _cb_check_road_split

        ; 2) Check active width/height table entry at wh_addr + wh_off (ROM10)
        RW a16
        lda     a:cb_eng_wh_addr
        sta     z:ZPAD+0
        RW a8
        lda     a:cb_eng_track_meta_bank
        sta     z:ZPAD+2
        RW a16

        ldy     a:cb_eng_wh_off
        lda     [ZPAD],y                        ; pos
        cmp     #$7FFF
        bcs     @ur_rw_ramp
        cmp     a:cb_eng_road_seg
        beq     @ur_wh_trigger
        bcs     @ur_rw_ramp

@ur_wh_trigger:
        iny
        iny
        lda     [ZPAD],y                        ; is_width
        bne     @ur_wh_width
        ; is_width == 0 -> trigger heightmap section if height_lookup == 0
        lda     a:cb_eng_height_lookup
        bne     @ur_wh_adv
        iny
        iny
        lda     [ZPAD],y                        ; compact height_lookup index
        sta     a:cb_eng_height_lookup
        bra     @ur_wh_adv

@ur_wh_width:
        iny
        iny
        lda     [ZPAD],y                        ; target width
        sta     a:cb_eng_tmp
        iny
        iny
        lda     [ZPAD],y                        ; adjustment speed
        sta     a:cb_eng_tmp2
        lda     a:cb_eng_tmp
        cmp     a:cb_eng_road_width
        beq     @ur_wh_adv
        bpl     @ur_w_cmp_s
@ur_w_cmp_s:
        ; Signed compare target width <= current road_width -> negate change
        sec
        sbc     a:cb_eng_road_width
        bpl     @ur_chg_pos
        lda     a:cb_eng_tmp2
        eor     #$FFFF
        inc     a
        sta     a:cb_eng_tmp2
@ur_chg_pos:
        lda     a:cb_eng_tmp
        sta     a:cb_eng_rw_next
        lda     a:cb_eng_tmp2
        sta     a:cb_eng_rw_adj
        lda     #$FFFF
        sta     a:cb_eng_change_width

@ur_wh_adv:
        lda     a:cb_eng_wh_off
        clc
        adc     #8
        sta     a:cb_eng_wh_off

        ; 3) Step smooth width transition if active & car moving (oinitengine.cpp:189)
@ur_rw_ramp:
        lda     a:cb_eng_change_width
        bne     @ur_rw_chk_spd
        brl     @ur_chk_curve
@ur_rw_chk_spd:
        lda     a:cb_ferrari_speed
        bne     @ur_rw_go
        brl     @ur_chk_curve
@ur_rw_go:

        ; 32-bit signed delta = (speed * rw_adj) << 3 (60 Hz = half of 30 Hz << 4)
        stz     a:cb_eng_tmp3                   ; sign flag
        lda     a:cb_eng_rw_adj
        bpl     @ur_adj_pos
        eor     #$FFFF
        inc     a
        inc     a:cb_eng_tmp3
@ur_adj_pos:
        sta     a:cb_eng_tmp                    ; |rw_adj| (u8)
        ; speed (0..293) * |rw_adj|: split speed = hi*256 + lo
        RW a8
        lda     a:cb_ferrari_speed
        sta     WRMPYA
        lda     a:cb_eng_tmp
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        sta     a:cb_eng_tmp2                   ; lo * |adj|
        RW a8
        lda     a:cb_ferrari_speed+1
        beq     @ur_no_hi_sp
        sta     WRMPYA
        lda     a:cb_eng_tmp
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        xba
        and     #$FF00
        clc
        adc     a:cb_eng_tmp2
        sta     a:cb_eng_tmp2
        bra     @ur_shl3
@ur_no_hi_sp:
        RW_assume a8
        RW a16
@ur_shl3:
        ; Shift 16-bit product << 3 into 32-bit (tmp : tmp2)
        stz     a:cb_eng_tmp
        asl     a:cb_eng_tmp2
        rol     a:cb_eng_tmp
        asl     a:cb_eng_tmp2
        rol     a:cb_eng_tmp
        asl     a:cb_eng_tmp2
        rol     a:cb_eng_tmp

        lda     a:cb_eng_tmp3
        bne     @ur_sub_rw

        ; Positive width increase
        lda     a:cb_eng_rw_lo
        clc
        adc     a:cb_eng_tmp2
        sta     a:cb_eng_rw_lo
        lda     a:cb_eng_road_width
        adc     a:cb_eng_tmp
        sta     a:cb_eng_road_width
        ; If road_width > rw_next -> snap & clear change_width
        lda     a:cb_eng_rw_next
        sec
        sbc     a:cb_eng_road_width
        bpl     @ur_chk_curve
        lda     a:cb_eng_rw_next
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_change_width
        bra     @ur_chk_curve

@ur_sub_rw:
        ; Negative width decrease
        lda     a:cb_eng_rw_lo
        sec
        sbc     a:cb_eng_tmp2
        sta     a:cb_eng_rw_lo
        lda     a:cb_eng_road_width
        sbc     a:cb_eng_tmp
        sta     a:cb_eng_road_width
        ; If rw_next >= road_width -> snap & clear change_width
        lda     a:cb_eng_rw_next
        sec
        sbc     a:cb_eng_road_width
        bmi     @ur_chk_curve
        lda     a:cb_eng_rw_next
        sta     a:cb_eng_road_width
        stz     a:cb_eng_rw_lo
        stz     a:cb_eng_change_width

        ; 4) Check active curve table entry at curve_addr + curve_off (ROM10)
@ur_chk_curve:
        lda     a:cb_eng_curve_addr
        sta     z:ZPAD+0
        ldy     a:cb_eng_curve_off
        lda     [ZPAD],y                        ; seg_pos
        cmp     #$7FFF
        bcs     @ur_run_y
        cmp     a:cb_eng_road_seg
        beq     @ur_crv_take
        bcs     @ur_run_y
@ur_crv_take:
        iny
        iny
        lda     [ZPAD],y                        ; road_curve
        sta     a:cb_eng_road_curve
        iny
        iny
        lda     [ZPAD],y                        ; road_type
        sta     a:cb_eng_road_type
        lda     a:cb_eng_curve_off
        clc
        adc     #6
        sta     a:cb_eng_curve_off

@ur_run_y:
        RW a8
        jsr     _cb_recompute_cur_curve
        jsr     _cb_setup_road_y
        rts

; ------------------------------------------------------------------------------
; _cb_advance_course_progress (internal, ROM2 — A8, I16, DB=$80)
; Advances road stripe phase, authentic CAR_BASE_INC ($12F/2 ~= 152) segment
; progress, granular pos_fine, skybox parallax, 80s countdown timer, and score.
; ------------------------------------------------------------------------------
_cb_advance_course_progress:
        RW_assume a8i16
        RW a16

        ; 1) Stripe phase: road_pos_frac += speed; carry >> 5 into road_pos_lo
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

        ; 2) Authentic CannonBall segment progress: seg_frac16 += speed * 152
        ;    (152 = 128 + 16 + 8 -> 304 / 2 ticks == CAR_BASE_INC $12F = 303 to 0.3%!)
        stz     a:cb_eng_seg_delta
        lda     a:cb_ferrari_speed
        beq     @after_seg_adv
        asl     a
        asl     a
        asl     a                               ; speed * 8
        sta     a:cb_eng_tmp
        asl     a                               ; speed * 16
        sta     a:cb_eng_tmp2
        asl     a
        asl     a
        asl     a                               ; speed * 128
        clc
        adc     a:cb_eng_tmp2                   ; * 144
        clc
        adc     a:cb_eng_tmp                    ; * 152 (<= 44,536 < 65,536!)
        clc
        adc     a:cb_eng_seg_frac
        sta     a:cb_eng_seg_frac
        bcc     @after_seg_adv
        inc     a:cb_eng_seg_delta
        inc     a:cb_eng_road_seg

@after_seg_adv:
        ; 2b) Authentic granular pos_fine: rem += speed; diff = rem >> 7; rem &= $7F
        lda     a:cb_eng_pos_fine_rem
        clc
        adc     a:cb_ferrari_speed
        sta     a:cb_eng_tmp
        and     #$007F
        sta     a:cb_eng_pos_fine_rem
        lda     a:cb_eng_tmp
        asl     a
        xba
        and     #$0003                          ; >> 7 (0..3)
        sta     a:cb_eng_pos_fine_diff
        clc
        adc     a:cb_eng_pos_fine
        sta     a:cb_eng_pos_fine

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
        ; Keep sky_vscroll <= 0 (0 in steady state, 0..-64 during stage sky swap):
        ; sky_dist = horizon_snes - Y already anchors the 64px skybox to the true
        ; horizon; positive sky_vscroll would push raw > 63 and smear the bottom
        ; ocean row into vertical stripes!
        lda     a:cb_sky_swap_vofs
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
; (+$46..+$5E), and CB_OUT[back_buf] + CB_OUT_OAM_LATCH_OFF.
; Preconditions: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_write_scene_desc_and_latch:
        RW_assume a8i16
        RW a16

        ; --- Header (+00..+1F) ---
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
        and     #$0001
        ora     #$0002
        sta     f:CB_DESC_LONG + CannonballSceneDesc::ferrari_mask_fl
        lda     a:cb_eng_obj_veh_count
        sta     f:CB_DESC_LONG + CannonballSceneDesc::obj_veh_count
        lda     a:cb_eng_obj_tile_rows
        sta     f:CB_DESC_LONG + CannonballSceneDesc::obj_tile_rows
        lda     z:cb_eng_raw_scen_cnt
        sta     f:CB_DESC_LONG + CannonballSceneDesc::raw_scenery_cnt
        lda     z:cb_eng_half_speed
        ora     #$8000                          ; Bit 15 = 30 Hz GSU 2x scenery Z-advance (exact 1.0x arcade speed!)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::scenery_z_speed

        ; --- ORoad Projection Inputs (+20..+45) ---
        lda     a:cb_eng_road_pos_lo
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_lo
        lda     a:cb_eng_road_seg
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_hi
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_pos_fine
        lda     a:cb_eng_road_ctrl
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_ctrl
        lda     a:cb_eng_road_width
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_width
        ; Effective world car X = cb_car_x + cb_eng_split_x_bias (smooth split branch tracking!)
        lda     a:cb_car_x
        clc
        adc     a:cb_eng_split_x_bias
        sta     f:CB_DESC_LONG + CannonballSceneDesc::car_x
        lda     z:cb_eng_horizon_y
        sta     f:CB_DESC_LONG + CannonballSceneDesc::horizon_y
        lda     a:cb_eng_hill_hbase
        sta     f:CB_DESC_LONG + CannonballSceneDesc::horizon_base
        lda     a:cb_eng_height_lookup
        sta     f:CB_DESC_LONG + CannonballSceneDesc::height_lookup
        lda     a:cb_eng_road_seg
        sta     f:CB_DESC_LONG + CannonballSceneDesc::road_data_off
        lda     a:cb_eng_sky_hscroll
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_hscroll
        lda     a:cb_eng_sky_vscroll
        sta     f:CB_DESC_LONG + CannonballSceneDesc::sky_vscroll
        lda     a:cb_eng_spline_bank            ; Active stage/split ROM bank ($85..$8A)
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

        ; --- Frozen road_reserved (+$46..+$5E) ---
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
        lda     a:cb_eng_spline_len
        sta     f:CB_DESC_LONG + CB_DESC_SPLINE_LEN
        lda     a:cb_rd_split_state
        sta     f:CB_DESC_LONG + CB_DESC_SPLIT_STATE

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
        lda     #(CB_FERRARI_BASE_Y + 4)
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_y
        sta     f:$700000 + CbOamLatch::smoke_l_y,x

        lda     a:cb_eng_tick
        lsr     a
        lsr     a
        and     #$0003
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_l_frame
        sta     f:$700000 + CbOamLatch::smoke_l_frame,x

        lda     a:cb_ferrari_x
        clc
        adc     #14
        sta     f:CB_DESC_LONG + CannonballSceneDesc::oam_latch + CbOamLatch::smoke_r_x
        sta     f:$700000 + CbOamLatch::smoke_r_x,x
        lda     #(CB_FERRARI_BASE_Y + 4)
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
; Advances gameplay by 1 frame (60 Hz) and populates CannonballSceneDesc,
; cb_render_queue ($70:A200), CB_OUT[back_buf]::oam_latch, palette fade, and HUD.
; In:       A (8-bit) = back_buf (0 or 1)
; Preconditions: GSU_SCMR = $00 (RAN/RON cleared), DB = $80.
; ------------------------------------------------------------------------------
cb_engine_step_60hz:
        RW_push set:a8i16
        and     #$01
        sta     a:cb_eng_back_buf
        stz     a:cb_eng_back_buf+1

        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; 0) Step dynamic BG2 skybox vertical-swap & chunked VBlank-window DMA
        jsl     cb_stage_sky_tick

        ; 1) Read previous frame's @gsu-road feedback (horizon_y, crest & cb_road0_h)
        jsr     _cb_read_gsu_road_feedback

        ; 2) Step Ferrari physics, gears, steering, auto-cruise & pose selection
        jsl     cb_oferrari_tick

        ; 2b) Toggle Ferrari brake-lamp RGB words in-place inside OBJ Pal 0 on state change
        lda     a:cb_ferrari_flags
        and     #$02
        cmp     a:cb_eng_prev_brake
        beq     @no_brake_pal
        sta     a:cb_eng_prev_brake
        jsl     cb_pal_set_ferrari_brake
@no_brake_pal:

        ; 3) Advance road position, segments, granular pos_fine, parallax, timer & score
        jsr     _cb_advance_course_progress

        ; 4) Update authentic road split state, width/height & curve tables, and setup_road_y
        jsr     _cb_update_road

        ; 5) Build fresh sprite render queue ($70:A200): AI traffic + stage scenery
        RW a16
        stz     z:cb_eng_spr_count
        stz     z:cb_eng_queue_off
        stz     z:cb_eng_raw_scen_cnt
        stz     a:cb_eng_obj_veh_count
        stz     a:cb_eng_obj_tile_rows
        lda     a:cb_ferrari_speed
        asl     a
        clc
        adc     a:cb_ferrari_speed              ; speed * 3 (0..879)
        lsr     a
        lsr     a                               ; >> 2 (0..219)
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

        ; 6) Tick stage palette cross-fader
        jsl     cb_pal_tick_crossfade

        ; 7) Populate CannonballSceneDesc ($70:0200) & CB_OUT[back_buf]::oam_latch
        jsr     _cb_write_scene_desc_and_latch

        ; 8) Advance 60 Hz engine tick (Race HUD staging runs post-submit in cb_main_loop!)
        RW a16
        inc     a:cb_eng_tick
        RW a8

        RW_pull
        rtl
