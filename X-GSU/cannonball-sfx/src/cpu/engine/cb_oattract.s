; ==============================================================================
; cb_oattract.s — OutRun Complete Game State Machine, 3-Row BG3 Presentation
;                 Screens & Swarm Integration Hooks
;
; Implements full arcade OutRun presentation & state flow (aligned to cb_oracle):
;   CB_GS_ATTRACT (0)      -> Live Coconut Beach demo + Title / Top-20 ticker
;                             (accepts COIN [SELECT] or START/B/A)
;   CB_GS_MUSIC_SELECT (1) -> 3-row BG3 FM Radio Dial (88.0..108.0 MHz needle +
;                             live MSU-1 Track 1..3 switching)
;   CB_GS_COUNTDOWN (2)    -> 3-2-1-GO! Start Lights (286f aligned to cb_oracle)
;                             with live 20-step Row 2 rev gauge while revving!
;   CB_GS_RACE (3)         -> Live racing + Checkpoint Extend banner + Audio
;   CB_GS_GOAL (4)         -> 5 Distinct Goal Endings (GOAL A..E) + 1,000,000/s
;                             Time Bonus + Post-Race 5-Stage Course Map!
;   CB_GS_GAMEOVER (5)     -> Time Over -> Game Over + Course Map -> Hi-Score
;   CB_GS_NAME_ENTRY (6)   -> 20-Entry BEST OUTRUNNERS 3-Initial Entry (Track 4)
;
; All runtime state resides in LORAM (zero ZPAGE consumption).
; ==============================================================================

.include "cb_gameplay_defs.i"

; BG3 Pal 6 (HUD) & Pal 7 (Alert highlight) + Priority 1 tilemap attribute masks
CB_ATT_HUD_BASE         = (CB_BG3_TILE_BIAS | (CB_BG3_PAL_HUD << 10) | $2000)
CB_ATT_ALERT_BASE       = (CB_BG3_TILE_BIAS | (CB_BG3_PAL_ALERT << 10) | $2000)
CB_ATT_PIP_ON           = (CB_ATT_ALERT_BASE + '=')
CB_ATT_PIP_OFF          = (CB_ATT_HUD_BASE + '-')

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_game_state:              .res 2      ; Active CB_GS_* (0..6)
cb_game_prev_state:         .res 2      ; Previous frame CB_GS_*
cb_game_state_timer:        .res 2      ; Frames elapsed in current state
cb_selected_track:          .res 2      ; Selected MSU-1 track (1, 2, or 3)
cb_checkpoint_banner_timer: .res 2      ; Remaining frames for CHECKPOINT banner
cb_last_goal_id:            .res 2      ; Goal route ID (0=A..4=E, or $FFFF)
cb_goal_bonus_secs:         .res 2      ; Remaining seconds snapshot for Goal bonus display
cb_att_prev_lap:            .res 2      ; Fallback lap tracker when CB_USE_EXT_WORLD=0
cb_att_skid_sfx_on:         .res 1      ; 1 if Voice 1 skid loop active
cb_att_hud_ovr_dirty:       .res 1      ; Non-zero -> refresh state HUD overlay
cb_att_cd_prev_rpm:         .res 1      ; Previous Row 2 rev gauge pips during Countdown
cb_att_pad:                 .res 1
cb_att_tmp:                 .res 2
cb_att_tmp2:                .res 2
cb_att_prev_joy:            .res 2      ; Previous tick SFX_joy1cont (split-safe edge!)
cb_att_joy_edge:            .res 2      ; Rising edges: joy1cont & ~prev_joy
cb_att_hud_cache:           .res 192    ; 192 B cached 3-row state HUD

; ==============================================================================
; RODATA (Bank $80 FastROM): 32-Char BG3 Presentation Strings
; ==============================================================================
.segment "RODATA"

; --- Title / Attract ---
_cb_str_att_row0_a:     .byte "  OUTRUN FX3  -  PRESS START!   "
_cb_str_att_row0_b:     .byte "  OUTRUN FX3                    "
_cb_str_att_row1_top:   .byte "  TOP #1 AAA  00000000  BEST 20 "
_cb_str_att_row2:       .byte "  PRESS START OR COIN TO PLAY   "

; --- FM Radio Dial Music Select ---
_cb_str_mus_row0:       .byte "  RADIO SELECT  <L/R>  START:GO "
_cb_str_mus_dial1:      .byte "  FM 88.0 [==I===========] 108.0"
_cb_str_mus_dial2:      .byte "  FM 88.0 [=======I======] 108.0"
_cb_str_mus_dial3:      .byte "  FM 88.0 [============I=] 108.0"
_cb_str_mus_trk1:       .byte "  > 1. MAGICAL SOUND SHOWER <   "
_cb_str_mus_trk2:       .byte "  > 2. PASSING BREEZE <         "
_cb_str_mus_trk3:       .byte "  > 3. SPLASH WAVE <            "

; --- Start Line Countdown ---
_cb_str_cd_wait:        .byte "  GET READY!  [ ] [ ] [ ]       "
_cb_str_cd_3:           .byte "  GET READY!  [R] [ ] [ ]   3   "
_cb_str_cd_2:           .byte "  GET READY!  [R] [Y] [ ]   2   "
_cb_str_cd_1:           .byte "  GET READY!  [R] [Y] [Y]   1   "
_cb_str_cd_go:          .byte "     GO!!     [G] [G] [G]  GO!! "
_cb_str_cd_row1:        .byte "  STAGE 1: COCONUT BEACH        "
_cb_str_cd_row2:        .byte "RPM -------------------- 12345 E"

; --- Race Checkpoint Extend ---
_cb_str_chk_row0:       .byte "  CHECKPOINT!!  TIME EXTEND!!   "

; --- 5 Distinct Goal Endings (GOAL A..E, indexed by cb_last_goal_id 0..4) ---
_cb_str_goal_a:         .byte " GOAL A! LAKESIDE  1ST TROPHY!! "
_cb_str_goal_b:         .byte " GOAL B! AUTOBAHN  CHAMPION!!   "
_cb_str_goal_c:         .byte " GOAL C! DESOLATION  GENIE!!    "
_cb_str_goal_d:         .byte " GOAL D! DEATH VALLEY  PRANK!!  "
_cb_str_goal_e:         .byte " GOAL E! VINEYARD  VICTORY!!    "
_cb_str_goal_tbl:
        .word .loword(_cb_str_goal_a)
        .word .loword(_cb_str_goal_b)
        .word .loword(_cb_str_goal_c)
        .word .loword(_cb_str_goal_d)
        .word .loword(_cb_str_goal_e)

_cb_str_goal_bonus:     .byte " BONUS: 00 SEC X 1000000 PTS!   "
_cb_str_goal_route:     .byte " ROUTE: 1>->->->-  ->  GOAL A   "

; --- Post-Race Course Map Summary ---
_cb_str_map_row0:       .byte " COURSE MAP  5-STAGE PYRAMID    "
_cb_str_map_row1:       .byte " SCORE 00000000   ENDING GOAL A "
_cb_str_map_row2:       .byte " MAP: [1]-[-]-[-]-[-]-[-] => A  "

; --- Game Over ---
_cb_str_go_row0:        .byte "          GAME OVER             "
_cb_str_go_row1:        .byte "   PRESS START TO CONTINUE      "
_cb_str_go_row2:        .byte " COURSE MAP: STG 1  1>->->->-   "

; --- 20-Entry BEST OUTRUNNERS ---
_cb_str_hs_ent_r0:      .byte " BEST OUTRUNNERS  #01  [AAA]    "
_cb_str_hs_ent_r1:      .byte " L/R:CHAR  B/START:OK  A:BACK   "
_cb_str_hs_ent_r2:      .byte " SCORE 00000000  BEST 20 SRAM   "
_cb_str_hs_shw_r0:      .byte " BEST OUTRUNNERS  TOP 20 SAVED! "
_cb_str_hs_shw_r1:      .byte " #1 AAA 00000000   PRESS START  "
_cb_str_hs_shw_r2:      .byte " #2 AAA 00000000   BEST OUTRUN  "

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM)
; ==============================================================================
.segment "ROM2"

; ==============================================================================
; 1. Clean Swarm 3 Integration Wrappers (@spc-audio & @world-stages)
; ==============================================================================

cb_hook_audio_init:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_init
.else
        rtl
.endif

cb_hook_audio_tick_60hz:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_tick_60hz
.else
        rtl
.endif

cb_hook_audio_play_sfx:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_play_sfx
.else
        rtl
.endif

cb_hook_audio_play_loop:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_play_loop
.else
        rtl
.endif

cb_hook_audio_stop_loop:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_stop_loop
.else
        rtl
.endif

cb_hook_audio_set_engine_rpm:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_set_engine_rpm
.else
        rtl
.endif

cb_hook_audio_stop_all:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_stop_all
.else
        rtl
.endif

cb_hook_audio_play_music:
.if CB_USE_EXT_AUDIO
        jml     cb_audio_play_music
.else
        RW_push set:a8i16
        cmp     #$00
        bne     @msu_play
        jsl     cb_msu1_stop
        lda     #$01
        bra     @msu_done
@msu_play:
        jsl     cb_msu1_play_track
@msu_done:
        RW_pull
        rtl
.endif

cb_hook_stage_load:
.if CB_USE_EXT_WORLD
        jml     cb_stage_load
.else
        RW_push set:a8i16
        RW a16
        and     #$000F
        sta     a:cb_eng_stage
        RW a8
        RW_pull
        rtl
.endif

cb_hook_stage_fork_check:
.if CB_USE_EXT_WORLD
        jml     cb_stage_fork_check
.else
        RW_push set:a8i16
        lda     a:cb_eng_lap
        cmp     #6
        bcs     @fb_goal
        lda     a:cb_eng_stage
        inc     a
        cmp     #15
        bcc     @fb_ok
        lda     #14
@fb_ok:
        sta     a:cb_eng_stage
        bra     @fb_done
@fb_goal:
        lda     #$80                            ; High bit marks goal fallback
@fb_done:
        RW_pull
        cmp     #$80
        bcs     @fb_ret_goal
        clc
        rtl
@fb_ret_goal:
        lda     #$00
        sec
        rtl
.endif

cb_hook_stage_is_goal:
.if CB_USE_EXT_WORLD
        jml     cb_stage_is_goal
.else
        RW_push set:a8i16
        lda     a:cb_eng_lap
        cmp     #6
        bcs     @is_goal_yes
        lda     #$FF
        bra     @is_goal_done
@is_goal_yes:
        lda     #$00
@is_goal_done:
        RW_pull
        cmp     #$FF
        beq     @is_goal_nc
        sec
        rtl
@is_goal_nc:
        clc
        rtl
.endif

cb_hook_stage_poll_event:
.if CB_USE_EXT_WORLD
        jml     cb_stage_poll_event
.else
        RW_push set:a8i16
        RW a16
        lda     a:cb_eng_lap
        cmp     a:cb_att_prev_lap
        beq     @ev_none
        sta     a:cb_att_prev_lap
        cmp     #6
        bcs     @ev_goal
        RW a8
        lda     #$01
        bra     @ev_done
@ev_goal:
        RW_assume a16
        RW a8
        lda     #$02
        bra     @ev_done
@ev_none:
        RW_assume a16
        RW a8
        lda     #$00
@ev_done:
        RW_pull
        rtl
.endif

; ==============================================================================
; 2. Internal 3-Row BG3 HUD Overlay Helpers (192-Byte cb_hud_tilemap_buf)
; ==============================================================================

; _cb_att_copy_row (Pal 6 HUD) / _cb_att_copy_row_alert (Pal 7 Alert)
; In: X = RODATA source offset, Y = dest offset (0=Row0, 64=Row1, 128=Row2).
_cb_att_copy_row:
        RW_assume a8i16
        RW a16
        lda     #CB_ATT_HUD_BASE
        bra     _cb_att_copy_row_common

_cb_att_copy_row_alert:
        RW_assume a8i16
        RW a16
        lda     #CB_ATT_ALERT_BASE

_cb_att_copy_row_common:
        RW_assume a16i16
        sta     a:cb_att_tmp2                   ; Base attribute word
        RW a8
        stz     z:cb_hud_dirty
        RW a16
        lda     #32
        sta     a:cb_att_tmp
@cpy_loop:
        lda     a:$0000,x
        and     #$00FF
        clc
        adc     a:cb_att_tmp2
        sta     a:cb_hud_tilemap_buf,y
        inx
        iny
        iny
        dec     a:cb_att_tmp
        bne     @cpy_loop
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; _cb_att_save_hud_cache / _cb_att_restore_hud_cache (192 B pure A16 copy)
_cb_att_save_hud_cache:
        RW_assume a8i16
        RW a16
        ldx     #$0000
@sv_loop:
        lda     a:cb_hud_tilemap_buf,x
        sta     a:cb_att_hud_cache,x
        inx
        inx
        cpx     #192
        bcc     @sv_loop
        RW a8
        rts

_cb_att_restore_hud_cache:
        RW_assume a8i16
        stz     z:cb_hud_dirty
        RW a16
        ldx     #$0000
@rs_loop:
        lda     a:cb_att_hud_cache,x
        sta     a:cb_hud_tilemap_buf,x
        inx
        inx
        cpx     #192
        bcc     @rs_loop
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; _cb_att_fmt_score8 (internal, ROM2 — A16, I16, DB=$80)
; Formats 32-bit unsigned score (cb_att_tmp = lo, cb_att_tmp2 = hi) as 8 ASCII
; digits (0..99,999,999) into cb_hud_tilemap_buf + Y using CB_ATT_HUD_BASE.
_cb_att_fmt_score8:
        RW_assume a16i16
        ; 10,000,000 ($0098:9680)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d10m:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d10m_done
        lda     a:cb_att_tmp2
        cmp     #.hiword(10000000)
        bcc     @d10m_done
        bne     @d10m_sub
        lda     a:cb_att_tmp
        cmp     #.loword(10000000)
        bcc     @d10m_done
@d10m_sub:
        lda     a:cb_att_tmp
        sec
        sbc     #.loword(10000000)
        sta     a:cb_att_tmp
        lda     a:cb_att_tmp2
        sbc     #.hiword(10000000)
        sta     a:cb_att_tmp2
        inx
        bra     @d10m
@d10m_done:
        txa
        sta     a:cb_hud_tilemap_buf + 0,y

        ; 1,000,000 ($000F:4240)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d1m:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d1m_done
        lda     a:cb_att_tmp2
        cmp     #.hiword(1000000)
        bcc     @d1m_done
        bne     @d1m_sub
        lda     a:cb_att_tmp
        cmp     #.loword(1000000)
        bcc     @d1m_done
@d1m_sub:
        lda     a:cb_att_tmp
        sec
        sbc     #.loword(1000000)
        sta     a:cb_att_tmp
        lda     a:cb_att_tmp2
        sbc     #.hiword(1000000)
        sta     a:cb_att_tmp2
        inx
        bra     @d1m
@d1m_done:
        txa
        sta     a:cb_hud_tilemap_buf + 2,y

        ; 100,000 ($0001:86A0)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d100k:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d100k_done
        lda     a:cb_att_tmp2
        cmp     #.hiword(100000)
        bcc     @d100k_done
        bne     @d100k_sub
        lda     a:cb_att_tmp
        cmp     #.loword(100000)
        bcc     @d100k_done
@d100k_sub:
        lda     a:cb_att_tmp
        sec
        sbc     #.loword(100000)
        sta     a:cb_att_tmp
        lda     a:cb_att_tmp2
        sbc     #.hiword(100000)
        sta     a:cb_att_tmp2
        inx
        bra     @d100k
@d100k_done:
        txa
        sta     a:cb_hud_tilemap_buf + 4,y

        ; 10,000 ($0000:2710)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d10k:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d10k_done
        lda     a:cb_att_tmp2
        bne     @d10k_sub
        lda     a:cb_att_tmp
        cmp     #10000
        bcc     @d10k_done
@d10k_sub:
        lda     a:cb_att_tmp
        sec
        sbc     #10000
        sta     a:cb_att_tmp
        lda     a:cb_att_tmp2
        sbc     #$0000
        sta     a:cb_att_tmp2
        inx
        bra     @d10k
@d10k_done:
        txa
        sta     a:cb_hud_tilemap_buf + 6,y

        ; Remaining 0..9999 -> divide by 100 via hardware WRDIV
        lda     a:cb_att_tmp
        sta     WRDIVL
        RW a8
        lda     #100
        sta     WRDIVB
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        nop
        lda     RDDIVL
        pha
        lda     RDMPYL
        pha

        ; 10^3 and 10^2
        lda     2,s
        ldx     #$0000
@div10_a:
        cmp     #10
        bcc     @div10_a_done
        sec
        sbc     #10
        inx
        bra     @div10_a
@div10_a_done:
        pha
        txa
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 8,y
        RW a8
        pla
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 10,y

        ; 10^1 and 10^0
        RW a8
        pla
        sta     a:cb_att_tmp
        pla
        lda     a:cb_att_tmp
        ldx     #$0000
@div10_b:
        cmp     #10
        bcc     @div10_b_done
        sec
        sbc     #10
        inx
        bra     @div10_b
@div10_b_done:
        pha
        txa
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 12,y
        RW a8
        pla
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 14,y
        rts

; Reset static tracker after A16 helper
RW_assume a8i16

; _cb_att_fmt_hs_entry (internal, ROM2 — A8, I16, DB=$80)
; Patches cb_hs_table_ram[A] initials & 8-digit score into cb_hud_tilemap_buf
; at X (initials byte offset) and Y (8-digit score byte offset).
_cb_att_fmt_hs_entry:
        RW_assume a8i16
        RW a16
        and     #$001F
        asl     a
        asl     a
        asl     a                               ; entry_idx * 8
        phx                                     ; Save init dest offset (3,s)
        phy                                     ; Save score dest offset (1,s)
        tax                                     ; X = src offset in cb_hs_table_ram
        lda     a:cb_hs_table_ram + CB_HS_OFF_SCORE_LO,x
        sta     a:cb_att_tmp
        lda     a:cb_hs_table_ram + CB_HS_OFF_SCORE_HI,x
        sta     a:cb_att_tmp2

        ; Copy 3 initials to dest offset (3,s)
        lda     3,s
        tay
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT0,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 0,y
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT1,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 2,y
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT2,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 4,y

        ply                                     ; Y = score dest offset
        plx                                     ; Discard saved init offset
        jsr     _cb_att_fmt_score8
        RW a8
        rts

; _cb_att_patch_route_chars (internal, ROM2 — A8, I16, DB=$80)
; Patches 4 fork directions ('L' or 'R', or '-' if not yet reached) from
; cb_eng_route_bits (bits 3..0 = forks 0..3) into cb_hud_tilemap_buf starting
; at byte offset Y with stride X bytes (4 for "L>R>L>R" or 8 for "[L]-[R]-[L]-[R]").
_cb_att_patch_route_chars:
        RW_assume a8i16
        RW a16
        stx     a:cb_att_tmp2                   ; stride
        lda     a:cb_eng_route_bits
        sta     a:cb_att_tmp
        ; Loop fork f = 0..3; bit index = (3 - f) when level >= 4, else (level - 1 - f)
        ldx     #$0000
@rt_loop:
        cpx     a:cb_eng_stage_level
        bcc     @rt_has_fork
        lda     #(CB_ATT_HUD_BASE + '-')
        bra     @rt_wr
@rt_has_fork:
        ; Shift top bit out of route_bits aligned to stage_level
        ; If stage_level == 4, bits 3,2,1,0 are forks 0,1,2,3.
        ; Compute shift = (stage_level - 1 - X)
        phx
        lda     a:cb_eng_stage_level
        dec     a
        sec
        sbc     1,s
        tax
        lda     a:cb_att_tmp
@rt_shr:
        cpx     #$0000
        beq     @rt_bit_ok
        lsr     a
        dex
        bra     @rt_shr
@rt_bit_ok:
        plx
        and     #$0001
        bne     @rt_left
        lda     #(CB_ATT_ALERT_BASE + 'R')
        bra     @rt_wr
@rt_left:
        lda     #(CB_ATT_ALERT_BASE + 'L')
@rt_wr:
        sta     a:cb_hud_tilemap_buf,y
        tya
        clc
        adc     a:cb_att_tmp2
        tay
        inx
        cpx     #4
        bcc     @rt_loop
        RW a8
        rts

; _cb_att_draw_cd_rpm (internal, ROM2 — A8, I16, DB=$80)
; Updates Row 2 20-step Rev Gauge (cols 4..23) live while revving at Start Line!
_cb_att_draw_cd_rpm:
        RW_assume a8i16
        stz     z:cb_hud_dirty
        lda     a:cb_ferrari_rpm_pips
        cmp     #21
        bcc     @cd_p_ok
        lda     #20
@cd_p_ok:
        RW a16
        and     #$00FF
        asl     a
        sta     a:cb_att_tmp
        ldx     #$0000
        lda     #CB_ATT_PIP_ON
@cd_on:
        cpx     a:cb_att_tmp
        bcs     @cd_off_st
        sta     a:cb_hud_tilemap_buf + 128 + (4 * 2),x
        inx
        inx
        bra     @cd_on
@cd_off_st:
        lda     #CB_ATT_PIP_OFF
@cd_off:
        cpx     #40
        bcs     @cd_rpm_done
        sta     a:cb_hud_tilemap_buf + 128 + (4 * 2),x
        inx
        inx
        bra     @cd_off
@cd_rpm_done:
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; ==============================================================================
; 3. Public State Machine API
; ==============================================================================

; ------------------------------------------------------------------------------
; cb_oattract_init
; Initializes game state machine into CB_GS_ATTRACT (live auto-cruise demo).
; Preconditions: DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_oattract_init:
        RW_push set:a8i16
        RW a16
        lda     #CB_GS_ATTRACT
        sta     a:cb_game_state
        sta     a:cb_game_prev_state
        stz     a:cb_game_state_timer
        lda     #$0001
        sta     a:cb_selected_track
        sta     a:cb_att_prev_lap
        stz     a:cb_checkpoint_banner_timer
        stz     a:cb_goal_bonus_secs
        stz     a:cb_att_prev_joy
        stz     a:cb_att_joy_edge
        lda     #$FFFF
        sta     a:cb_last_goal_id
        RW a8
        stz     a:cb_att_skid_sfx_on
        lda     #$FF
        sta     a:cb_att_cd_prev_rpm
        lda     #$01
        sta     a:cb_att_hud_ovr_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oattract_set_state
; Transitions cleanly to a new CB_GS_* state with entry side-effects.
; In: A (8-bit) = target CB_GS_* (0..6).
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_oattract_set_state:
        RW_push set:a8i16
        RW a16
        and     #$00FF
        sta     a:cb_game_state
        stz     a:cb_game_state_timer
        stz     a:cb_checkpoint_banner_timer
        RW a8
        lda     #$01
        sta     a:cb_att_hud_ovr_dirty

        ; Dispatch entry actions
        lda     a:cb_game_state
        cmp     #CB_GS_ATTRACT
        bne     @chk_em
        brl     @enter_attract
@chk_em:
        cmp     #CB_GS_MUSIC_SELECT
        bne     @chk_ecd
        brl     @enter_music
@chk_ecd:
        cmp     #CB_GS_COUNTDOWN
        bne     @chk_er
        brl     @enter_countdown
@chk_er:
        cmp     #CB_GS_RACE
        bne     @chk_eg
        brl     @enter_race
@chk_eg:
        cmp     #CB_GS_GOAL
        bne     @chk_ego
        brl     @enter_goal
@chk_ego:
        cmp     #CB_GS_GAMEOVER
        bne     @chk_ehs
        brl     @enter_gameover
@chk_ehs:
        cmp     #CB_GS_NAME_ENTRY
        bne     @chk_edone
        brl     @enter_hiscore
@chk_edone:
        brl     @set_done

@enter_attract:
        jsl     cb_ocrash_reset
        jsl     cb_hook_audio_stop_all
        stz     a:cb_att_skid_sfx_on
        stz     a:cb_ferrari_manual
        ldx     #$0001
        lda     #$03
        jsl     cb_hook_audio_play_music
        brl     @set_done

@enter_music:
        jsl     cb_ocrash_reset
        jsl     cb_hook_audio_stop_all
        stz     a:cb_att_skid_sfx_on
        stz     a:cb_ferrari_manual
        ; Preview currently selected FM Radio track (1..3)
        ldx     a:cb_selected_track
        lda     #$03
        jsl     cb_hook_audio_play_music
        brl     @set_done

@enter_countdown:
        ; Reset Stage 0 (Coconut Beach), course pos, timer=80, score=0, crash=0
        ; (cb_engine_init already loads Stage 0 + 68 Start Line sprites — zero double-load!)
        jsl     cb_engine_init
        jsl     cb_ocrash_reset
        RW a16
        lda     #$0001
        sta     a:cb_att_prev_lap
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_prev_sp_fp
        stz     a:cb_ferrari_speed
        stz     a:cb_ferrari_revs_q7
        ; Keep Ferrari centered on left-hand Road 0 (-road_width = -450) matching CannonBall Start Line!
        lda     #$0000
        sec
        sbc     a:cb_eng_road_width
        sta     a:cb_car_x
        lda     a:cb_eng_road_width
        sta     a:cb_ferrari_rw_old
        lda     #80
        sta     a:cb_eng_timer_sec
        lda     #60
        sta     a:cb_eng_timer_sub
        RW a8
        lda     #$FF
        sta     a:cb_att_cd_prev_rpm
        lda     #$01
        sta     a:cb_ferrari_manual
        ; Ensure selected music track (1..3) is playing looped
        ldx     a:cb_selected_track
        lda     #$03
        jsl     cb_hook_audio_play_music
        lda     #CB_SFX_VOICE_GETREADY
        jsl     cb_hook_audio_play_sfx
        brl     @set_done

@enter_race:
        lda     #$01
        sta     a:cb_ferrari_manual
        ; Clear start-light OAM slots 60..62 (CB_OAM_HIDDEN_Y = $E0)
        lda     #$E0
        sta     a:cb_oam_low + (60 * 4) + 1
        sta     a:cb_oam_low + (61 * 4) + 1
        sta     a:cb_oam_low + (62 * 4) + 1
        lda     #$01
        sta     z:cb_oam_dirty
        ; Restore clean 3-row race HUD template (20-step Rev Gauge + Pyramid)
        jsl     cb_engine_hud_init
        brl     @set_done

@enter_goal:
        jsl     cb_hook_audio_stop_loop
        stz     a:cb_att_skid_sfx_on
        ldx     #$0000
        lda     #$00
        jsl     cb_hook_audio_set_engine_rpm
        lda     #CB_SFX_CHEERS
        jsl     cb_hook_audio_play_sfx
        lda     #CB_SFX_VOICE_CONGRATS
        jsl     cb_hook_audio_play_sfx
        ; Authentic OutRun Goal Time Remaining Bonus: 1,000,000 PTS/sec ($000F:4240)
        ; Added directly to 32-bit cb_eng_score_hi:cb_eng_score_lo (clamped at 99,999,999)!
        RW a16
        lda     a:cb_eng_timer_sec
        cmp     #100
        bcc     @gb_sec_ok
        lda     #99
@gb_sec_ok:
        sta     a:cb_goal_bonus_secs
        beq     @goal_done_a16
        tay
@goal_bonus_loop:
        lda     a:cb_eng_score_lo
        clc
        adc     #.loword(1000000)               ; $4240
        sta     a:cb_eng_score_lo
        lda     a:cb_eng_score_hi
        adc     #.hiword(1000000)               ; $000F
        sta     a:cb_eng_score_hi
        ; Clamp at 99,999,999 ($05F5:E0FF)
        cmp     #.hiword(99999999)
        bcc     @gb_next
        bne     @gb_clamp
        lda     a:cb_eng_score_lo
        cmp     #.loword(99999999)
        bcc     @gb_next
@gb_clamp:
        lda     #.hiword(99999999)
        sta     a:cb_eng_score_hi
        lda     #.loword(99999999)
        sta     a:cb_eng_score_lo
        bra     @goal_done_a16
@gb_next:
        dey
        bne     @goal_bonus_loop
@goal_done_a16:
        RW a8
        bra     @set_done

@enter_gameover:
        jsl     cb_hook_audio_stop_all
        stz     a:cb_att_skid_sfx_on
        bra     @set_done

@enter_hiscore:
        jsl     cb_hook_audio_stop_all
        stz     a:cb_att_skid_sfx_on
        jsl     cb_ohiscore_begin_entry

@set_done:
        RW_assume a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oattract_pre_step
; Called once per 60 Hz frame immediately BEFORE cb_engine_step_60hz.
; Enforces manual/auto-cruise locking & countdown standstill cleanly.
; Preconditions: DB = $80.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_oattract_pre_step:
        RW_push set:a8i16
        lda     a:cb_game_state
        cmp     #CB_GS_RACE
        beq     @pre_race
        cmp     #CB_GS_COUNTDOWN
        beq     @pre_countdown

        ; Non-race states (Attract / Music Select / Goal / GameOver / Name Entry):
        stz     a:cb_ferrari_manual
        cmp     #CB_GS_MUSIC_SELECT
        bne     @pre_chk_stop
        ; Gentle radio-screen cruise cap (~75 km/h)
        RW a16
        lda     a:cb_ferrari_speed_fp
        cmp     #(75 << 4)
        bcc     @pre_done_a16
        lda     #(75 << 4)
        sta     a:cb_ferrari_speed_fp
        lda     #75
        sta     a:cb_ferrari_speed
        RW a8
        bra     @pre_done

@pre_chk_stop:
        cmp     #CB_GS_GOAL
        beq     @pre_decel
        cmp     #CB_GS_GAMEOVER
        beq     @pre_decel
        cmp     #CB_GS_NAME_ENTRY
        beq     @pre_decel
        bra     @pre_done

@pre_decel:
        RW a16
        lda     a:cb_ferrari_speed_fp
        cmp     #32
        bcc     @pre_zero_sp
        sec
        sbc     #32
        sta     a:cb_ferrari_speed_fp
        bra     @pre_done_a16
@pre_zero_sp:
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        RW a8
        bra     @pre_done

@pre_countdown:
        lda     #$01
        sta     a:cb_ferrari_manual
        RW a16
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        ; Preserve right-road car_x = +road_width ($01C2) during start countdown!
        lda     #80
        sta     a:cb_eng_timer_sec
        lda     #60
        sta     a:cb_eng_timer_sub
@pre_done_a16:
        RW_assume a16
        RW a8
        bra     @pre_done

@pre_race:
        lda     #$01
        sta     a:cb_ferrari_manual

@pre_done:
        RW_assume a8
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_oattract_tick_60hz
; Called once per 60 Hz frame AFTER cb_engine_step_60hz & cb_ocrash_tick.
; Advances OutRun game state machine, writes 3-row BG3 presentation overlays,
; and pumps 60 Hz SPC700 audio queue.
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_oattract_tick_60hz:
        RW_push set:a8i16
        RW a16
        inc     a:cb_game_state_timer
        ; Split-safe rising edge: cb_att_joy_edge = joy1cont & ~prev_joy
        lda     a:cb_att_prev_joy
        eor     #$FFFF
        and     z:SFX_joy1cont
        sta     a:cb_att_joy_edge
        lda     z:SFX_joy1cont
        sta     a:cb_att_prev_joy
        RW a8

        lda     a:cb_game_state
        cmp     #CB_GS_ATTRACT
        bne     @not_att
        brl     @st_attract
@not_att:
        cmp     #CB_GS_MUSIC_SELECT
        bne     @not_mus
        brl     @st_music
@not_mus:
        cmp     #CB_GS_COUNTDOWN
        bne     @not_cd
        brl     @st_countdown
@not_cd:
        cmp     #CB_GS_RACE
        bne     @not_race
        brl     @st_race
@not_race:
        cmp     #CB_GS_GOAL
        bne     @not_goal
        brl     @st_goal
@not_goal:
        cmp     #CB_GS_GAMEOVER
        bne     @not_go
        brl     @st_gameover
@not_go:
        brl     @st_name_entry

        ; ----------------------------------------------------------------------
        ; CB_GS_ATTRACT: Live Coconut Beach Demo + Flashing Title / Top-20 Banner
        ; Accepts COIN (SELECT, after 1-frame settle matching cb_oracle!) OR
        ; 1-button START / B / A to enter FM Radio Music Select!
        ; ----------------------------------------------------------------------
@st_attract:
        RW a16
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B | JOY_A)
        bne     @att_go_music
        ; COIN (SELECT) held/pressed on timer >= 3 enters Music Select (matches cb_oracle f=2!)
        lda     a:cb_game_state_timer
        cmp     #3
        bcc     @att_draw_hud
        lda     z:SFX_joy1cont
        bit     #JOY_SELECT
        beq     @att_draw_hud
@att_go_music:
        RW a8
        lda     #CB_SFX_UI_CONFIRM
        jsl     cb_hook_audio_play_sfx
        lda     #CB_GS_MUSIC_SELECT
        jsl     cb_oattract_set_state
        brl     @tick_audio

@att_draw_hud:
        RW_assume a16
        ; Refresh attract banner on entry (dirty) or blink Row 0 every 32 frames
        ; (Top-3 ticker Row 1 only changes every 256 frames; Row 2 is static!)
        lda     a:cb_game_state_timer
        and     #$001F
        beq     @att_do_hud
        RW a8
        lda     a:cb_att_hud_ovr_dirty
        bne     @att_do_hud_a8
        brl     @tick_audio
@att_do_hud:
        RW_assume a16
        RW a8
@att_do_hud_a8:
        lda     a:cb_att_hud_ovr_dirty
        pha                                     ; Save full-redraw flag (1 = entry)
        stz     a:cb_att_hud_ovr_dirty
        lda     a:cb_game_state_timer
        and     #$20
        bne     @att_r0_blink
        ldx     #.loword(_cb_str_att_row0_a)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        bra     @att_chk_r1
@att_r0_blink:
        ldx     #.loword(_cb_str_att_row0_b)
        ldy     #$0000
        jsr     _cb_att_copy_row
@att_chk_r1:
        ; Redraw Row 1 + Row 2 ONLY on entry (dirty != 0) or Top-3 cycle (timer_lo == 0)!
        pla
        bne     @att_wr_r1_full
        lda     a:cb_game_state_timer
        beq     @att_wr_r1_only
        brl     @tick_audio
@att_wr_r1_full:
        ldx     #.loword(_cb_str_att_row2)
        ldy     #128
        jsr     _cb_att_copy_row
@att_wr_r1_only:
        ldx     #.loword(_cb_str_att_row1_top)
        ldy     #64
        jsr     _cb_att_copy_row
        ; Cycle Top #1..#3 entry every ~4 seconds (timer >> 8 mod 3)
        lda     a:cb_game_state_timer+1
        and     #$03
        cmp     #3
        bcc     @att_rk_ok
        lda     #$00
@att_rk_ok:
        pha
        clc
        adc     #'1'
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_ALERT_BASE
        sta     a:cb_hud_tilemap_buf + 64 + (7 * 2)
        RW a8
        pla                                     ; A = entry index (0..2)
        ldx     #(64 + 9 * 2)
        ldy     #(64 + 14 * 2)
        jsr     _cb_att_fmt_hs_entry
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_MUSIC_SELECT: Multi-Row BG3 FM Radio Dial (MSU-1 Tracks 1..3)
        ; ----------------------------------------------------------------------
@st_music:
        RW a16
        ; Confirm on START or B (or 15-second timeout = 900 frames)
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B)
        bne     @mus_confirm
        lda     a:cb_game_state_timer
        cmp     #900
        bcs     @mus_confirm

        ; Tune FM Radio Dial LEFT / RIGHT across Tracks 1..3 (live MSU-1 switch!)
        lda     a:cb_att_joy_edge
        bit     #JOY_LEFT
        beq     @mus_chk_r
        lda     a:cb_selected_track
        dec     a
        bne     @mus_trk_changed
        lda     #$0003
        bra     @mus_trk_changed

@mus_chk_r:
        bit     #JOY_RIGHT
        beq     @mus_hud
        lda     a:cb_selected_track
        inc     a
        cmp     #4
        bcc     @mus_trk_changed
        lda     #$0001

@mus_trk_changed:
        sta     a:cb_selected_track
        tax
        RW a8
        lda     #$03                            ; Play + Repeat Loop
        jsl     cb_hook_audio_play_music
        lda     #CB_SFX_UI_TICK
        jsl     cb_hook_audio_play_sfx
        lda     #$01
        sta     a:cb_att_hud_ovr_dirty
        bra     @mus_hud_a8

@mus_confirm:
        RW_assume a16
        RW a8
        lda     #CB_SFX_UI_CONFIRM
        jsl     cb_hook_audio_play_sfx
        lda     #CB_GS_COUNTDOWN
        jsl     cb_oattract_set_state
        brl     @tick_audio

@mus_hud:
        RW_assume a16
        RW a8
@mus_hud_a8:
        lda     a:cb_att_hud_ovr_dirty
        bne     @mus_do_hud
        brl     @tick_audio
@mus_do_hud:
        stz     a:cb_att_hud_ovr_dirty
        ; Row 0: Header
        ldx     #.loword(_cb_str_mus_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ; Row 1: FM 88.0 [====|====] 108.0 Dial + Highlighted Moving Needle!
        ; Row 2: Selected Track Title in Pal 7 Alert!
        lda     a:cb_selected_track
        cmp     #$02
        beq     @mus_s2
        cmp     #$03
        beq     @mus_s3
        ldx     #.loword(_cb_str_mus_dial1)
        ldy     #64
        jsr     _cb_att_copy_row
        RW a16
        lda     #(CB_ATT_ALERT_BASE + 'I')
        sta     a:cb_hud_tilemap_buf + 64 + (13 * 2)
        RW a8
        ldx     #.loword(_cb_str_mus_trk1)
        bra     @mus_wr2
@mus_s2:
        ldx     #.loword(_cb_str_mus_dial2)
        ldy     #64
        jsr     _cb_att_copy_row
        RW a16
        lda     #(CB_ATT_ALERT_BASE + 'I')
        sta     a:cb_hud_tilemap_buf + 64 + (18 * 2)
        RW a8
        ldx     #.loword(_cb_str_mus_trk2)
        bra     @mus_wr2
@mus_s3:
        ldx     #.loword(_cb_str_mus_dial3)
        ldy     #64
        jsr     _cb_att_copy_row
        RW a16
        lda     #(CB_ATT_ALERT_BASE + 'I')
        sta     a:cb_hud_tilemap_buf + 64 + (23 * 2)
        RW a8
        ldx     #.loword(_cb_str_mus_trk3)
@mus_wr2:
        ldy     #128
        jsr     _cb_att_copy_row_alert
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_COUNTDOWN: Start Lights (3-2-1-GO!, 286f aligned to cb_oracle!)
        ; ----------------------------------------------------------------------
@st_countdown:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #1
        beq     @cd_init_hud
        cmp     #100
        beq     @cd_beep3
        cmp     #160
        bne     @cd_chk_220
        brl     @cd_beep2
@cd_chk_220:
        cmp     #220
        bne     @cd_chk_272
        brl     @cd_beep1
@cd_chk_272:
        cmp     #270
        bne     @cd_chk_283
        brl     @cd_go_sfx
@cd_chk_283:
        cmp     #283
        bcc     @cd_wait
        brl     @cd_to_race

@cd_wait:
        ; Update Row 2 20-step Rev Gauge live while player revs engine at Start Line!
        RW a8
        lda     a:cb_ferrari_rpm_pips
        cmp     a:cb_att_cd_prev_rpm
        beq     @cd_wait_done
        sta     a:cb_att_cd_prev_rpm
        jsr     _cb_att_draw_cd_rpm
@cd_wait_done:
        brl     @tick_audio

@cd_init_hud:
        RW_assume a16
        RW a8
        ldx     #.loword(_cb_str_cd_wait)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_cd_row1)
        ldy     #64
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_cd_row2)
        ldy     #128
        jsr     _cb_att_copy_row
        lda     a:cb_ferrari_rpm_pips
        sta     a:cb_att_cd_prev_rpm
        jsr     _cb_att_draw_cd_rpm
        brl     @tick_audio

@cd_beep3:
        RW_assume a16
        RW a8
        lda     #CB_SFX_COUNTDOWN_BEEP
        jsl     cb_hook_audio_play_sfx
        ldx     #.loword(_cb_str_cd_3)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ; Light 1 OAM pip at X=108, Y=60 (slot 60, tile $C1, Pal 7 Prio 3)
        lda     #108
        sta     a:cb_oam_low + (60 * 4) + 0
        lda     #60
        sta     a:cb_oam_low + (60 * 4) + 1
        lda     #$C1
        sta     a:cb_oam_low + (60 * 4) + 2
        lda     #$3E
        sta     a:cb_oam_low + (60 * 4) + 3
        lda     #$01
        sta     z:cb_oam_dirty
        brl     @tick_audio

@cd_beep2:
        RW_assume a16
        RW a8
        lda     #CB_SFX_COUNTDOWN_BEEP
        jsl     cb_hook_audio_play_sfx
        ldx     #.loword(_cb_str_cd_2)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ; Light 2 OAM pip at X=124, Y=60 (slot 61)
        lda     #124
        sta     a:cb_oam_low + (61 * 4) + 0
        lda     #60
        sta     a:cb_oam_low + (61 * 4) + 1
        lda     #$C1
        sta     a:cb_oam_low + (61 * 4) + 2
        lda     #$3E
        sta     a:cb_oam_low + (61 * 4) + 3
        lda     #$01
        sta     z:cb_oam_dirty
        brl     @tick_audio

@cd_beep1:
        RW_assume a16
        RW a8
        lda     #CB_SFX_COUNTDOWN_BEEP
        jsl     cb_hook_audio_play_sfx
        ldx     #.loword(_cb_str_cd_1)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ; Light 3 OAM pip at X=140, Y=60 (slot 62)
        lda     #140
        sta     a:cb_oam_low + (62 * 4) + 0
        lda     #60
        sta     a:cb_oam_low + (62 * 4) + 1
        lda     #$C1
        sta     a:cb_oam_low + (62 * 4) + 2
        lda     #$3E
        sta     a:cb_oam_low + (62 * 4) + 3
        lda     #$01
        sta     z:cb_oam_dirty
        brl     @tick_audio

@cd_go_sfx:
        RW_assume a16
        RW a8
        lda     #CB_SFX_COUNTDOWN_GO
        jsl     cb_hook_audio_play_sfx
        ldx     #.loword(_cb_str_cd_go)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        brl     @tick_audio

@cd_to_race:
        RW_assume a16
        RW a8
        lda     #CB_GS_RACE
        jsl     cb_oattract_set_state
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_RACE: Live Racing, Checkpoint Extend, Goal, Game Over & Audio
        ; ----------------------------------------------------------------------
@st_race:
        ; 1) Poll stage fork / checkpoint / goal events
        jsl     cb_hook_stage_poll_event
        cmp     #$01
        beq     @race_checkpoint
        cmp     #$02
        beq     @race_goal
        bra     @race_banner

@race_checkpoint:
        RW a16
        lda     #120                            ; 2-second CHECKPOINT banner
        sta     a:cb_checkpoint_banner_timer
        RW a8
        lda     #CB_SFX_VOICE_CHECKPOINT
        jsl     cb_hook_audio_play_sfx
        bra     @race_banner

@race_goal:
        jsl     cb_hook_stage_is_goal
        RW a16
        and     #$00FF
        sta     a:cb_last_goal_id
        RW a8
        lda     #CB_GS_GOAL
        jsl     cb_oattract_set_state
        brl     @tick_audio

@race_banner:
        RW a16
        lda     a:cb_checkpoint_banner_timer
        beq     @race_audio
        dec     a:cb_checkpoint_banner_timer
        beq     @race_restore_hud
        RW a8
        ldx     #.loword(_cb_str_chk_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        bra     @race_audio_a8
@race_restore_hud:
        RW a8
        jsl     cb_engine_hud_init
        bra     @race_audio_a8

@race_audio:
        RW_assume a16
        RW a8
@race_audio_a8:
        ; 2) Drive Ferrari engine loop RPM (0..511) & auto-scaled volume ($FF)
        RW a16
        lda     a:cb_ferrari_speed
        asl     a
        cmp     #511
        bcc     @rpm_ok
        lda     #511
@rpm_ok:
        tax
        RW a8
        lda     #$FF
        jsl     cb_hook_audio_set_engine_rpm

        ; 3) Horn SFX on SELECT during Race
        RW a16
        lda     a:cb_att_joy_edge
        bit     #JOY_SELECT
        beq     @chk_skid_a16
        RW a8
        lda     #CB_SFX_HORN
        jsl     cb_hook_audio_play_sfx
        bra     @chk_skid_sfx
@chk_skid_a16:
        RW_assume a16
        RW a8

@chk_skid_sfx:
        ; 4) Tire skid loop when smoking (outside active crash which owns Voice 1)
        jsl     cb_ocrash_is_active
        bne     @chk_time_over
        RW a16
        lda     a:cb_ferrari_smoke_on
        RW a8
        beq     @skid_off
        lda     a:cb_att_skid_sfx_on
        bne     @chk_time_over
        lda     #$01
        sta     a:cb_att_skid_sfx_on
        lda     #CB_SFX_TYRES
        ldx     #$0050
        jsl     cb_hook_audio_play_loop
        bra     @chk_time_over
@skid_off:
        lda     a:cb_att_skid_sfx_on
        beq     @chk_time_over
        stz     a:cb_att_skid_sfx_on
        jsl     cb_hook_audio_stop_loop

@chk_time_over:
        ; 5) Timer expiry -> wait until Ferrari coasts to 0 km/h -> GAME OVER
        RW a16
        lda     a:cb_eng_timer_sec
        bne     @race_done_a16
        lda     a:cb_ferrari_speed
        bne     @race_done_a16
        RW a8
        lda     #CB_GS_GAMEOVER
        jsl     cb_oattract_set_state
        brl     @tick_audio
@race_done_a16:
        RW_assume a16
        RW a8
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_GOAL: 5 Distinct Goal Endings (A..E) + 1M/s Bonus + Course Map!
        ;   Frames   0..149: Ending Banner A..E + "XX SEC X 1000000 PTS!" + Route
        ;   Frames 150..299: Post-Race 5-Stage Pyramid Course Map + Total Score!
        ; ----------------------------------------------------------------------
@st_goal:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #150
        bne     @goal_chk_dirty
        RW a8
        lda     #$01
        sta     a:cb_att_hud_ovr_dirty          ; Trigger Phase 2 Course Map draw!
        bra     @goal_draw_chk
@goal_chk_dirty:
        RW_assume a16
        RW a8
@goal_draw_chk:
        lda     a:cb_att_hud_ovr_dirty
        bne     @goal_do_draw
        brl     @goal_chk_end
@goal_do_draw:
        stz     a:cb_att_hud_ovr_dirty

        RW a16
        lda     a:cb_game_state_timer
        cmp     #150
        bcc     @goal_phase1
        brl     @goal_phase2_map

@goal_phase1:
        ; Row 0 (Pal 7 Alert): Distinct Goal A..E Ending Banner
        lda     a:cb_last_goal_id
        cmp     #5
        bcc     @gid_ok
        lda     #$0000
@gid_ok:
        asl     a
        tax
        lda     a:_cb_str_goal_tbl,x
        tax
        RW a8
        ldy     #$0000
        jsr     _cb_att_copy_row_alert

        ; Row 1: " BONUS: XX SEC X 1000000 PTS!   "
        ldx     #.loword(_cb_str_goal_bonus)
        ldy     #64
        jsr     _cb_att_copy_row
        ; Patch 2-digit remaining seconds at cols 8..9
        lda     a:cb_goal_bonus_secs
        ldx     #$0000
@gb_div10:
        cmp     #10
        bcc     @gb_d10_ok
        sec
        sbc     #10
        inx
        bra     @gb_div10
@gb_d10_ok:
        pha                                     ; ones
        txa
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 64 + (8 * 2)
        RW a8
        pla
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 64 + (9 * 2)
        RW a8

        ; Row 2: " ROUTE: 1>L>R>L>R  ->  GOAL X   "
        ldx     #.loword(_cb_str_goal_route)
        ldy     #128
        jsr     _cb_att_copy_row
        ldy     #(128 + 10 * 2)
        ldx     #4                              ; 2 chars stride ("L>")
        jsr     _cb_att_patch_route_chars
        ; Patch Goal letter 'A'..'E' at col 28
        RW a16
        lda     a:cb_last_goal_id
        cmp     #5
        bcc     @gl_ch_ok
        lda     #$0000
@gl_ch_ok:
        clc
        adc     #(CB_ATT_ALERT_BASE + 'A')
        sta     a:cb_hud_tilemap_buf + 128 + (28 * 2)
        RW a8
        bra     @goal_chk_end

@goal_phase2_map:
        RW_assume a16
        RW a8
        ; Row 0: " COURSE MAP  5-STAGE PYRAMID    "
        ldx     #.loword(_cb_str_map_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ; Row 1: " SCORE 00000000   ENDING GOAL X "
        ldx     #.loword(_cb_str_map_row1)
        ldy     #64
        jsr     _cb_att_copy_row
        RW a16
        lda     a:cb_eng_score_lo
        sta     a:cb_att_tmp
        lda     a:cb_eng_score_hi
        sta     a:cb_att_tmp2
        ldy     #(64 + 7 * 2)
        jsr     _cb_att_fmt_score8
        lda     a:cb_last_goal_id
        cmp     #5
        bcc     @mp_gid_ok
        lda     #$0000
@mp_gid_ok:
        clc
        adc     #(CB_ATT_ALERT_BASE + 'A')
        sta     a:cb_hud_tilemap_buf + 64 + (30 * 2)
        RW a8

        ; Row 2: " MAP: [1]-[L]-[R]-[L]-[R] => X  "
        ldx     #.loword(_cb_str_map_row2)
        ldy     #128
        jsr     _cb_att_copy_row
        ldy     #(128 + 11 * 2)
        ldx     #8                              ; 4 chars stride ("[-]-")
        jsr     _cb_att_patch_route_chars
        RW a16
        lda     a:cb_last_goal_id
        cmp     #5
        bcc     @mp_gid2_ok
        lda     #$0000
@mp_gid2_ok:
        clc
        adc     #(CB_ATT_ALERT_BASE + 'A')
        sta     a:cb_hud_tilemap_buf + 128 + (29 * 2)
        RW a8

@goal_chk_end:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #300
        bcs     @goal_next
        cmp     #60
        bcc     @goal_stay
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B)
        bne     @goal_next
@goal_stay:
        RW a8
        brl     @tick_audio
@goal_next:
        RW_assume a16
        RW a8
        lda     #CB_GS_NAME_ENTRY
        jsl     cb_oattract_set_state
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_GAMEOVER: Game Over + Course Map Summary -> Hi-Score or Attract
        ; ----------------------------------------------------------------------
@st_gameover:
        lda     a:cb_att_hud_ovr_dirty
        beq     @go_chk_end
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_go_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ldx     #.loword(_cb_str_go_row1)
        ldy     #64
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_go_row2)
        ldy     #128
        jsr     _cb_att_copy_row
        ; Patch reached stage (1..5) at col 17 & forks taken at cols 22,24,26,28
        RW a16
        lda     a:cb_eng_stage_level
        inc     a
        clc
        adc     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 128 + (17 * 2)
        RW a8
        ldy     #(128 + 22 * 2)
        ldx     #4
        jsr     _cb_att_patch_route_chars

@go_chk_end:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #180
        bcs     @go_exit
        cmp     #60
        bcc     @go_stay
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B)
        bne     @go_exit
@go_stay:
        RW a8
        brl     @tick_audio
@go_exit:
        RW_assume a16
        RW a8
        jsl     cb_ohiscore_check_qualifies
        bcs     @go_to_hs
        lda     #CB_GS_ATTRACT
        jsl     cb_oattract_set_state
        brl     @tick_audio
@go_to_hs:
        lda     #CB_GS_NAME_ENTRY
        jsl     cb_oattract_set_state
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_NAME_ENTRY: 20-Entry BEST OUTRUNNERS 3-Initial Entry (Track 4)
        ; ----------------------------------------------------------------------
@st_name_entry:
        jsl     cb_ohiscore_tick
        cmp     #CB_HS_ST_DONE
        bne     @hs_draw_hud
        lda     #CB_GS_ATTRACT
        jsl     cb_oattract_set_state
        brl     @tick_audio

@hs_draw_hud:
        cmp     #CB_HS_ST_SHOW
        bne     @hs_ent_chk
        brl     @hs_show_hud

@hs_ent_chk:
        lda     a:cb_att_hud_ovr_dirty
        bne     @hs_ent_draw
        lda     a:cb_game_state_timer
        and     #$03
        beq     @hs_ent_draw
        brl     @tick_audio
@hs_ent_draw:
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_hs_ent_r0)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ldx     #.loword(_cb_str_hs_ent_r1)
        ldy     #64
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_hs_ent_r2)
        ldy     #128
        jsr     _cb_att_copy_row

        ; Patch player's 8-digit score on Row 2 col 7
        RW a16
        lda     a:cb_eng_score_lo
        sta     a:cb_att_tmp
        lda     a:cb_eng_score_hi
        sta     a:cb_att_tmp2
        ldy     #(128 + 7 * 2)
        jsr     _cb_att_fmt_score8

        ; Patch 2-digit rank (#01..#20) at Row 0 cols 19..20 and 3 initials at cols 24..26
        lda     a:cb_hs_rank
        bpl     @rk_valid
        jmp     @hs_ent_done_a16
@rk_valid:
        inc     a                               ; 1-based rank (1..20)
        cmp     #20
        bcc     @rk_lt20
        lda     #(CB_ATT_ALERT_BASE + '2')
        sta     a:cb_hud_tilemap_buf + (19 * 2)
        lda     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (20 * 2)
        bra     @patch_inits
@rk_lt20:
        cmp     #10
        bcc     @rk_1dig
        sec
        sbc     #10
        clc
        adc     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (20 * 2)
        lda     #(CB_ATT_ALERT_BASE + '1')
        sta     a:cb_hud_tilemap_buf + (19 * 2)
        bra     @patch_inits
@rk_1dig:
        clc
        adc     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (20 * 2)
        lda     #(CB_ATT_ALERT_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (19 * 2)

@patch_inits:
        lda     a:cb_hs_rank
        asl     a
        asl     a
        asl     a
        tax
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT0,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_ALERT_BASE
        sta     a:cb_hud_tilemap_buf + (24 * 2)
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT1,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_ALERT_BASE
        sta     a:cb_hud_tilemap_buf + (25 * 2)
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT2,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_ALERT_BASE
        sta     a:cb_hud_tilemap_buf + (26 * 2)

        ; Blink active initial slot with '_' every 16 frames
        lda     a:cb_game_state_timer
        and     #$0010
        beq     @hs_ent_done_a16
        lda     a:cb_hs_cur_init
        asl     a
        tax
        lda     #(CB_ATT_HUD_BASE + '_')
        sta     a:cb_hud_tilemap_buf + (24 * 2),x
@hs_ent_done_a16:
        RW a8
        bra     @tick_audio

@hs_show_hud:
        RW_assume a8
        lda     a:cb_att_hud_ovr_dirty
        bne     @hs_show_draw
        lda     a:cb_game_state_timer
        and     #$0F
        bne     @tick_audio
@hs_show_draw:
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_hs_shw_r0)
        ldy     #$0000
        jsr     _cb_att_copy_row_alert
        ldx     #.loword(_cb_str_hs_shw_r1)
        ldy     #64
        jsr     _cb_att_copy_row
        lda     #$00                            ; Entry #1
        ldx     #(64 + 4 * 2)
        ldy     #(64 + 8 * 2)
        jsr     _cb_att_fmt_hs_entry
        ldx     #.loword(_cb_str_hs_shw_r2)
        ldy     #128
        jsr     _cb_att_copy_row
        lda     #$01                            ; Entry #2
        ldx     #(128 + 4 * 2)
        ldy     #(128 + 8 * 2)
        jsr     _cb_att_fmt_hs_entry

        ; ----------------------------------------------------------------------
        ; Note: cb_hook_audio_tick_60hz now runs in main.s right AFTER
        ; cb_ppu_submit_bg1_frame so SPC700 BRR streaming (~0.75 ms) never
        ; delays the V=200 V-IRQ frame submission critical path!
        ; ----------------------------------------------------------------------
@tick_audio:
        RW_assume a8
        RW_pull
        rtl
