; ==============================================================================
; cb_oattract.s — OutRun Complete Game State Machine, BG3 Overlays & Swarm Hooks
;
; Implements full OutRun gameplay state flow:
;   CB_GS_ATTRACT (0)      -> Live Coconut Beach demo + Title / Hi-Score banner
;   CB_GS_MUSIC_SELECT (1) -> Radio Track 1..3 select via cb_msu1_play_track
;   CB_GS_COUNTDOWN (2)    -> 3-2-1-GO! Start Lights (BG3 + OAM Prio-3 pips)
;   CB_GS_RACE (3)         -> Live racing + Checkpoint Extend banner + Audio
;   CB_GS_GOAL (4)         -> Goal reached + Time Remaining bonus
;   CB_GS_GAMEOVER (5)     -> Time Over -> Game Over -> Hi-Score check
;   CB_GS_NAME_ENTRY (6)   -> Best OutRunners 3-Initial Entry (MSU-1 Track 4)
;
; Also hosts clean Swarm 3 integration wrappers (cb_hook_audio_* &
; cb_hook_stage_*) guarded by CB_USE_EXT_AUDIO / CB_USE_EXT_WORLD so isolated
; worktrees link cleanly and Coordinator merge wires directly to @spc-audio
; and @world-stages.
;
; All runtime state resides in LORAM (zero ZPAGE consumption).
; ==============================================================================

.include "cb_gameplay_defs.i"

; BG3 Pal 6 + Priority 1 tilemap attribute mask (matches cb_engine_hud.s)
CB_ATT_HUD_BASE         = (CB_BG3_TILE_BIAS | (CB_BG3_PAL_HUD << 10) | $2000)
CB_ATT_ALERT_BASE       = (CB_BG3_TILE_BIAS | (CB_BG3_PAL_ALERT << 10) | $2000)

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80)
; ==============================================================================
.segment "LORAM"

cb_game_state:              .res 2      ; Active CB_GS_* (0..6)
cb_game_prev_state:         .res 2      ; Previous frame CB_GS_*
cb_game_state_timer:        .res 2      ; Frames elapsed in current state
cb_selected_track:          .res 2      ; Selected MSU-1 track (1, 2, or 3)
cb_checkpoint_banner_timer: .res 2      ; Remaining frames for CHECKPOINT banner
cb_last_goal_id:            .res 2      ; Goal route ID (0..4, or $FFFF)
cb_att_prev_lap:            .res 2      ; Fallback lap tracker when CB_USE_EXT_WORLD=0
cb_att_skid_sfx_on:         .res 1      ; 1 if Voice 1 skid loop active
cb_att_hud_ovr_dirty:       .res 1      ; Non-zero -> refresh state HUD overlay
cb_att_tmp:                 .res 2
cb_att_prev_joy:            .res 2      ; Previous tick SFX_joy1cont (split-safe edge!)
cb_att_joy_edge:            .res 2      ; Rising edges: joy1cont & ~prev_joy
cb_att_hud_cache:           .res 128    ; 128 B cached state HUD (fast A16 restore)

; ==============================================================================
; RODATA (Bank $80 FastROM): 32-Char BG3 Overlay Strings
; ==============================================================================
.segment "RODATA"

_cb_str_att_row0_a:     .byte "  OUTRUN FX3  -  PRESS START!   "
_cb_str_att_row0_b:     .byte "  OUTRUN FX3                    "
_cb_str_att_row1_tmpl:  .byte "  TOP SCORE  AAA   0000000      "

_cb_str_mus_row0:       .byte "  MUSIC SELECT  <L/R>  B:START  "
_cb_str_mus_trk1:       .byte "  1. MAGICAL SOUND SHOWER       "
_cb_str_mus_trk2:       .byte "  2. PASSING BREEZE             "
_cb_str_mus_trk3:       .byte "  3. SPLASH WAVE                "

_cb_str_cd_3:           .byte "  GET READY!  [R] [ ] [ ]   3   "
_cb_str_cd_2:           .byte "  GET READY!  [R] [Y] [ ]   2   "
_cb_str_cd_1:           .byte "  GET READY!  [R] [Y] [Y]   1   "
_cb_str_cd_go:          .byte "     GO!!     [G] [G] [G]  GO!! "
_cb_str_cd_row1:        .byte "  STAGE 1: COCONUT BEACH        "

_cb_str_chk_row0:       .byte "  CHECKPOINT!!  TIME EXTEND!!   "

_cb_str_goal_row0:      .byte "  GOAL!!   CONGRATULATIONS!!    "
_cb_str_goal_row1:      .byte "  TIME BONUS AWARDED!           "

_cb_str_go_row0:        .byte "          GAME OVER             "
_cb_str_go_row1:        .byte "   PRESS START TO CONTINUE      "

_cb_str_hs_ent_r0:      .byte " BEST OUTRUNNERS  #01  [AAA]    "
_cb_str_hs_ent_r1:      .byte " L/R:CHAR  B/START:OK  A:BACK   "
_cb_str_hs_shw_r0:      .byte " BEST OUTRUNNERS  SRAM SAVED!   "
_cb_str_hs_shw_r1:      .byte " #1 AAA  0000000   PRESS START  "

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
        lda     #$00                            ; Goal E fallback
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
        ; Standalone fallback: detect cb_eng_lap increment
        RW_push set:a8i16
        RW a16
        lda     a:cb_eng_lap
        cmp     a:cb_att_prev_lap
        beq     @ev_none
        sta     a:cb_att_prev_lap
        cmp     #6
        bcs     @ev_goal
        RW a8
        lda     #$01                            ; Checkpoint crossed
        bra     @ev_done
@ev_goal:
        RW_assume a16
        RW a8
        lda     #$02                            ; Goal reached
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
; 2. Internal BG3 HUD Row Overlay Helpers (Writes directly to cb_hud_tilemap_buf)
; ==============================================================================

; _cb_att_copy_row (internal, ROM2 — A8, I16, DB=$80)
; Copies 32 ASCII bytes from Bank $80 RODATA [X] into cb_hud_tilemap_buf[Y]
; using CB_ATT_HUD_BASE (Pal 6, Prio 1) and sets z:cb_hud_dirty = 1.
; In: X = RODATA source offset, Y = dest offset (0 for Row 0, 64 for Row 1).
_cb_att_copy_row:
        RW_assume a8i16
        stz     z:cb_hud_dirty
        lda     #32
        sta     a:cb_att_tmp
@cpy_loop:
        lda     a:$0000,x
        inx
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf,y
        iny
        iny
        RW a8
        dec     a:cb_att_tmp
        bne     @cpy_loop
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; _cb_att_save_hud_cache / _cb_att_restore_hud_cache (internal, ROM2 — A8, I16)
; Fast 64-word A16 copy between cb_hud_tilemap_buf and cb_att_hud_cache (~0.1 ms).
_cb_att_save_hud_cache:
        RW_assume a8i16
        RW a16
        ldx     #$0000
@sv_loop:
        lda     a:cb_hud_tilemap_buf,x
        sta     a:cb_att_hud_cache,x
        inx
        inx
        cpx     #128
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
        cpx     #128
        bcc     @rs_loop
        RW a8
        lda     #$01
        sta     z:cb_hud_dirty
        rts

; _cb_att_fmt_top_score_row1 (internal, ROM2 — A8, I16, DB=$80)
; Patches #1 initials (3 chars) & 7-digit decimal score into Row 1 at
; offsets Y_init (13*2 or 4*2) and Y_score (19*2 or 9*2).
; In: X = byte offset for initials in cb_hud_tilemap_buf,
;     Y = byte offset for 7-digit score in cb_hud_tilemap_buf.
_cb_att_fmt_top_score_row1:
        RW_assume a8i16
        ; Copy 3 initials from cb_hs_table_ram[0]
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT0
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 0,x
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT1
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 2,x
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT2
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + 4,x

        ; Simple 7-digit formatting for top score (cb_hs_table_ram[0])
        ; Extract 10^6, 10^5, 10^4, 10^3, 10^2, 10^1, 10^0 via repeated subtract
        lda     a:cb_hs_table_ram + CB_HS_OFF_SCORE_LO
        sta     a:cb_att_tmp
        lda     a:cb_hs_table_ram + CB_HS_OFF_SCORE_HI
        pha                                     ; 1,s = val_hi

        ; 1,000,000 ($000F:4240)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d1m:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d1m_done
        lda     1,s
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
        lda     1,s
        sbc     #.hiword(1000000)
        sta     1,s
        inx
        bra     @d1m
@d1m_done:
        txa
        sta     a:cb_hud_tilemap_buf + 0,y

        ; 100,000 ($0001:86A0)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d100k:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d100k_done
        lda     1,s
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
        lda     1,s
        sbc     #.hiword(100000)
        sta     1,s
        inx
        bra     @d100k
@d100k_done:
        txa
        sta     a:cb_hud_tilemap_buf + 2,y

        ; 10,000 ($0000:2710)
        ldx     #(CB_ATT_HUD_BASE + '0')
@d10k:
        cpx     #(CB_ATT_HUD_BASE + '9')
        bcs     @d10k_done
        lda     1,s
        bne     @d10k_sub
        lda     a:cb_att_tmp
        cmp     #10000
        bcc     @d10k_done
@d10k_sub:
        lda     a:cb_att_tmp
        sec
        sbc     #10000
        sta     a:cb_att_tmp
        lda     1,s
        sbc     #$0000
        sta     1,s
        inx
        bra     @d10k
@d10k_done:
        txa
        sta     a:cb_hud_tilemap_buf + 4,y
        pla                                     ; Pop val_hi (now 0)

        ; Remaining 0..9999 -> divide by 100 via WRDIV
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
        ; RDDIVL = 0..99 (thousands & hundreds), RDMPYL = 0..99 (tens & ones)
        lda     RDDIVL
        pha
        lda     RDMPYL
        pha

        ; Format 10^3 and 10^2
        lda     2,s                             ; 0..99
        ldx     #$0000
@div10_a:
        cmp     #10
        bcc     @div10_a_done
        sec
        sbc     #10
        inx
        bra     @div10_a
@div10_a_done:
        pha                                     ; ones (10^2)
        txa
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 6,y
        RW a8
        pla
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 8,y

        ; Format 10^1 and 10^0
        RW a8
        pla                                     ; RDMPYL (0..99)
        sta     a:cb_att_tmp
        pla                                     ; Discard saved RDDIVL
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
        pha                                     ; 10^0
        txa
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 10,y
        RW a8
        pla
        RW a16
        and     #$00FF
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + 12,y
        RW a8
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
        stz     a:cb_att_prev_joy
        stz     a:cb_att_joy_edge
        lda     #$FFFF
        sta     a:cb_last_goal_id
        RW a8
        stz     a:cb_att_skid_sfx_on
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
        ; Resume MSU-1 Track 1 looped for Attract demo
        ldx     #$0001
        lda     #$03
        jsl     cb_hook_audio_play_music
        brl     @set_done

@enter_music:
        jsl     cb_ocrash_reset
        jsl     cb_hook_audio_stop_all
        stz     a:cb_att_skid_sfx_on
        stz     a:cb_ferrari_manual
        ; Preview currently selected track (1..3)
        ldx     a:cb_selected_track
        lda     #$03
        jsl     cb_hook_audio_play_music
        brl     @set_done

@enter_countdown:
        ; Reset Stage 0 (Coconut Beach), course pos, timer=80, score=0, crash=0
        jsl     cb_engine_init
        jsl     cb_ocrash_reset
        lda     #$00                            ; Stage 0
        ldx     #$0000                          ; Live smooth load
        jsl     cb_hook_stage_load
        RW a16
        lda     #$0001
        sta     a:cb_att_prev_lap
        stz     a:cb_ferrari_speed_fp
        stz     a:cb_ferrari_speed
        stz     a:cb_car_x
        lda     #80
        sta     a:cb_eng_timer_sec
        RW a8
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
        ; Restore clean race HUD template immediately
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
        ; Award Time Remaining Bonus: timer_sec * 1000 points
        RW a16
        lda     a:cb_eng_timer_sec
        beq     @goal_done_a16
        tay
@goal_bonus_loop:
        lda     #1000
        jsl     cb_engine_add_score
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
        ; Keep Ferrari in auto-cruise (no player hijack)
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
        stz     a:cb_car_x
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
; Advances OutRun game state machine, writes BG3 state overlays, and pumps
; 60 Hz SPC700 audio queue.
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
        ; CB_GS_ATTRACT: Live Coconut Beach Demo + Flashing "PRESS START!"
        ; ----------------------------------------------------------------------
@st_attract:
        RW a16
        lda     a:cb_att_joy_edge
        bit     #(JOY_START | JOY_B | JOY_A)
        beq     @att_draw_hud
        RW a8
        lda     #CB_SFX_UI_CONFIRM
        jsl     cb_hook_audio_play_sfx
        lda     #CB_GS_MUSIC_SELECT
        jsl     cb_oattract_set_state
        brl     @tick_audio

@att_draw_hud:
        RW_assume a16
        ; Refresh attract banner on entry or every 32 frames (blink)
        lda     a:cb_game_state_timer
        and     #$001F
        beq     @att_do_hud
        RW a8
        lda     a:cb_att_hud_ovr_dirty
        bne     @att_do_hud_a8
        ; If engine HUD mutated cb_hud_tilemap_buf, fast-restore cached banner (~0.1 ms)
        lda     z:cb_hud_dirty
        beq     @att_skip_hud
        jsr     _cb_att_restore_hud_cache
@att_skip_hud:
        brl     @tick_audio
@att_do_hud:
        RW_assume a16
        RW a8
@att_do_hud_a8:
        stz     a:cb_att_hud_ovr_dirty
        lda     a:cb_game_state_timer
        and     #$20
        bne     @att_r0_blink
        ldx     #.loword(_cb_str_att_row0_a)
        bra     @att_wr_r0
@att_r0_blink:
        ldx     #.loword(_cb_str_att_row0_b)
@att_wr_r0:
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_att_row1_tmpl)
        ldy     #64
        jsr     _cb_att_copy_row
        ; Patch #1 initials & 7-digit top score into Row 1
        ldx     #(64 + 13 * 2)
        ldy     #(64 + 19 * 2)
        jsr     _cb_att_fmt_top_score_row1
        jsr     _cb_att_save_hud_cache
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_MUSIC_SELECT: Radio Track 1..3 Selection via cb_msu1_play_track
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

        ; Cycle tracks 1..3 on LEFT / RIGHT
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
        ora     z:cb_hud_dirty
        bne     @mus_do_hud
        brl     @tick_audio
@mus_do_hud:
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_mus_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        lda     a:cb_selected_track
        cmp     #$02
        beq     @mus_s2
        cmp     #$03
        beq     @mus_s3
        ldx     #.loword(_cb_str_mus_trk1)
        bra     @mus_wr1
@mus_s2:
        ldx     #.loword(_cb_str_mus_trk2)
        bra     @mus_wr1
@mus_s3:
        ldx     #.loword(_cb_str_mus_trk3)
@mus_wr1:
        ldy     #64
        jsr     _cb_att_copy_row
        brl     @tick_audio

        ; ----------------------------------------------------------------------
        ; CB_GS_COUNTDOWN: Start Lights (3-2-1-GO!)
        ; ----------------------------------------------------------------------
@st_countdown:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #1
        beq     @cd_beep3
        cmp     #60
        beq     @cd_beep2
        cmp     #120
        bne     @cd_chk_160
        brl     @cd_beep1
@cd_chk_160:
        cmp     #160
        bne     @cd_chk_180
        brl     @cd_go_sfx
@cd_chk_180:
        cmp     #180
        bcc     @cd_wait
        brl     @cd_to_race
@cd_wait:
        RW a8
        lda     z:cb_hud_dirty
        beq     @cd_wait_done
        jsr     _cb_att_restore_hud_cache
@cd_wait_done:
        brl     @tick_audio

@cd_beep3:
        RW_assume a16
        RW a8
        lda     #CB_SFX_COUNTDOWN_BEEP
        jsl     cb_hook_audio_play_sfx
        ldx     #.loword(_cb_str_cd_3)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_cd_row1)
        ldy     #64
        jsr     _cb_att_copy_row
        jsr     _cb_att_save_hud_cache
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
        jsr     _cb_att_copy_row
        jsr     _cb_att_save_hud_cache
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
        jsr     _cb_att_copy_row
        jsr     _cb_att_save_hud_cache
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
        jsr     _cb_att_copy_row
        jsr     _cb_att_save_hud_cache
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
        RW a8
        ldx     #.loword(_cb_str_chk_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        bra     @race_audio_a8

@race_audio:
        RW_assume a16
        RW a8
@race_audio_a8:
        ; 2) Drive Ferrari engine loop RPM (0..511) & auto-scaled volume ($FF)
        RW a16
        lda     a:cb_ferrari_speed
        asl     a                               ; 0..586
        cmp     #511
        bcc     @rpm_ok
        lda     #511
@rpm_ok:
        tax
        RW a8
        lda     #$FF                            ; Auto-scale volume from RPM
        jsl     cb_hook_audio_set_engine_rpm

        ; 3) Horn SFX on SELECT when in AUTO gear mode
        lda     a:cb_ferrari_auto_gear
        beq     @chk_skid_sfx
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
        ; CB_GS_GOAL: Goal Celebration + Time Bonus -> Name Entry
        ; ----------------------------------------------------------------------
@st_goal:
        lda     a:cb_att_hud_ovr_dirty
        ora     z:cb_hud_dirty
        beq     @goal_chk_end
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_goal_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_goal_row1)
        ldy     #64
        jsr     _cb_att_copy_row
@goal_chk_end:
        RW a16
        lda     a:cb_game_state_timer
        cmp     #240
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
        ; CB_GS_GAMEOVER: Game Over -> Name Entry (if qualified) or Attract
        ; ----------------------------------------------------------------------
@st_gameover:
        lda     a:cb_att_hud_ovr_dirty
        ora     z:cb_hud_dirty
        beq     @go_chk_end
        stz     a:cb_att_hud_ovr_dirty
        ldx     #.loword(_cb_str_go_row0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_go_row1)
        ldy     #64
        jsr     _cb_att_copy_row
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
        ; CB_GS_NAME_ENTRY: Best OutRunners 3-Initial Entry (Track 4 Last Wave)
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
        ; Refresh Name Entry HUD every 4 frames or whenever engine HUD mutated
        lda     z:cb_hud_dirty
        bne     @hs_ent_draw
        lda     a:cb_game_state_timer
        and     #$03
        beq     @hs_ent_draw
        brl     @tick_audio
@hs_ent_draw:
        ldx     #.loword(_cb_str_hs_ent_r0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_hs_ent_r1)
        ldy     #64
        jsr     _cb_att_copy_row

        ; Patch rank (1..15) at cols 19..20 and 3 initials at cols 24..26
        RW a16
        lda     a:cb_hs_rank
        bmi     @hs_ent_done_a16
        inc     a                               ; 1-based rank (1..15)
        cmp     #10
        bcc     @rk_1dig
        sec
        sbc     #10
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (20 * 2)
        lda     #(CB_ATT_HUD_BASE + '1')
        sta     a:cb_hud_tilemap_buf + (19 * 2)
        bra     @patch_inits
@rk_1dig:
        clc
        adc     #(CB_ATT_HUD_BASE + '0')
        sta     a:cb_hud_tilemap_buf + (20 * 2)
        lda     #(CB_ATT_HUD_BASE + '0')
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
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + (24 * 2)
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT1,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
        sta     a:cb_hud_tilemap_buf + (25 * 2)
        RW a8
        lda     a:cb_hs_table_ram + CB_HS_OFF_INIT2,x
        RW a16
        and     #$00FF
        clc
        adc     #CB_ATT_HUD_BASE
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
        lda     z:cb_hud_dirty
        bne     @hs_show_draw
        lda     a:cb_game_state_timer
        and     #$0F
        bne     @tick_audio
@hs_show_draw:
        ldx     #.loword(_cb_str_hs_shw_r0)
        ldy     #$0000
        jsr     _cb_att_copy_row
        ldx     #.loword(_cb_str_hs_shw_r1)
        ldy     #64
        jsr     _cb_att_copy_row
        ldx     #(64 + 4 * 2)
        ldy     #(64 + 9 * 2)
        jsr     _cb_att_fmt_top_score_row1

        ; ----------------------------------------------------------------------
        ; Pump 60 Hz SPC700 Audio Command Queue
        ; ----------------------------------------------------------------------
@tick_audio:
        RW_assume a8
        jsl     cb_hook_audio_tick_60hz
        RW_pull
        rtl
