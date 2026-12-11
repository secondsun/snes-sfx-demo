; ==============================================================================
; cb_gameplay_defs.i — Shared Declarations for Swarm 3 Gameplay Flow Modules
;
; Coordinates:
;   - cb_ocrash.s    : OutRun Rev B crash / spinout / flip physics & passengers
;   - cb_ohiscore.s  : Persistent $71:FF80 SRAM high-score table & Name Entry
;   - cb_oattract.s  : Complete OutRun state machine & BG3 state HUD overlays
;   - main.s         : Boot init & 60 Hz frame dispatch
;
; Isolated worktree linking:
;   CB_USE_EXT_WORLD = 0 / CB_USE_EXT_AUDIO = 0 use local fallback hooks in
;   cb_oattract.s so wt-gameplay-flow links cleanly standalone. Flip either to
;   1 (or pass -D CB_USE_EXT_WORLD=1 -D CB_USE_EXT_AUDIO=1) when merged with
;   @world-stages and @spc-audio.
; ==============================================================================

.ifndef ::__CB_GAMEPLAY_DEFS_DEFINED__
::__CB_GAMEPLAY_DEFS_DEFINED__ = 1

.include "cb_engine_defs.i"

.ifndef CB_USE_EXT_WORLD
CB_USE_EXT_WORLD        = 1
.endif

.ifndef CB_USE_EXT_AUDIO
CB_USE_EXT_AUDIO        = 1
.endif

; ==============================================================================
; 1. OutRun Game State Machine Constants
; ==============================================================================
CB_GS_ATTRACT           = 0             ; Title / Attract live auto-cruise demo
CB_GS_MUSIC_SELECT      = 1             ; Radio Music Select (MSU-1 Tracks 1..3)
CB_GS_COUNTDOWN         = 2             ; Start Lights 3-2-1-GO!
CB_GS_RACE              = 3             ; Active Racing (with Checkpoint Extend banner)
CB_GS_GOAL              = 4             ; Goal Reached + Time Remaining Bonus
CB_GS_GAMEOVER          = 5             ; Timer Expired -> Game Over
CB_GS_NAME_ENTRY        = 6             ; Best OutRunners 3-Initial Entry (Track 4)

; ==============================================================================
; 2. Crash / Spinout / Flip Physics Constants (Matches ref/cannonball ocrash.hpp)
; ==============================================================================
CB_CRASH_TYPE_BUMP      = 0             ; Low-speed scenery bump (<100 km/h)
CB_CRASH_TYPE_SPIN      = 1             ; Mid-speed spinout & slide (100..199 km/h)
CB_CRASH_TYPE_FLIP      = 2             ; High-speed rollover/flip + passenger eject (>=200 km/h)

CB_CRASH_ST_NONE        = 0             ; No crash active
CB_CRASH_ST_INIT        = 1             ; Bump / Spin in progress
CB_CRASH_ST_FLIP        = 2             ; Car flipping / airborne rollover
CB_CRASH_ST_SLIDE       = 3             ; Slide / settle
CB_CRASH_ST_SMOKE       = 4             ; Trigger smoke cloud + passenger landing
CB_CRASH_ST_POST        = 5             ; Post-crash delay / girl pointing finger
CB_CRASH_ST_PAN         = 6             ; Smooth camera pan back to road center
CB_CRASH_ST_END         = 7             ; Ready to restore control & invulnerability

; Passenger animation states during crash
CB_PASS_ST_SEATED       = 0
CB_PASS_ST_EJECTED      = 1
CB_PASS_ST_AIRBORNE     = 2
CB_PASS_ST_LANDED       = 3
CB_PASS_ST_SITUP        = 4
CB_PASS_ST_POINTING     = 5

; ==============================================================================
; 3. Persistent $71:FF80 High-Score SRAM Layout (Exact 128 Bytes)
;    WRAM holds all 20 BEST OUTRUNNERS entries (160 B); SRAM persists top 15:
;    Header (8 B): magic_lo($4243), magic_hi($524F), version($0001), checksum
;    Entries (15 x 8 B = 120 B): score_lo(2), score_hi(2), init[3], stage_route(1)
; ==============================================================================
CB_HS_HDR_SIZE          = 8
CB_HS_ENTRY_SIZE        = 8
CB_HS_MAX_ENTRIES       = 20
CB_HS_SRAM_ENTRIES      = 15
CB_HS_VERSION           = $0001
CB_HS_CHECKSUM_XOR      = $A55A

; Entry field offsets
CB_HS_OFF_SCORE_LO      = 0
CB_HS_OFF_SCORE_HI      = 2
CB_HS_OFF_INIT0         = 4
CB_HS_OFF_INIT1         = 5
CB_HS_OFF_INIT2         = 6
CB_HS_OFF_STAGE         = 7

; Name Entry sub-states
CB_HS_ST_IDLE           = 0
CB_HS_ST_ENTER          = 1
CB_HS_ST_SHOW           = 2
CB_HS_ST_DONE           = 3

; ==============================================================================
; 4. @spc-audio SFX ID Constants (Locked Contract — Board #6)
; ==============================================================================
CB_SFX_CRASH1           = 0
CB_SFX_GURGLE           = 1
CB_SFX_SLIP             = 2
CB_SFX_CRASH2           = 3
CB_SFX_CRASH3           = 4
CB_SFX_SKID             = 5
CB_SFX_REBOUND          = 6
CB_SFX_HORN             = 7
CB_SFX_TYRES            = 8
CB_SFX_SAFETY           = 9
CB_SFX_LOSKID           = 10
CB_SFX_CHEERS           = 11
CB_SFX_VOICE_CHECKPOINT = 12
CB_SFX_VOICE_CONGRATS   = 13
CB_SFX_VOICE_GETREADY   = 14
CB_SFX_VOICE4           = 15
CB_SFX_WAVE             = 16
CB_SFX_CRASH4           = 17
CB_SFX_ENGINE_LOOP      = 18
CB_SFX_COUNTDOWN_BEEP   = 19
CB_SFX_COUNTDOWN_GO     = 20
CB_SFX_UI_TICK          = 21
CB_SFX_UI_CONFIRM       = 22

; ==============================================================================
; 5. Shared PPU / MSU-1 Symbols Needed by Gameplay Modules
; ==============================================================================
.global cb_msu1_play_track, cb_msu1_set_volume, cb_msu1_stop
.global cb_oam_low
.globalzp cb_oam_dirty
.global cb_pal_start_crossfade

; ==============================================================================
; 6. Exported Symbols: cb_ocrash.s, cb_ohiscore.s, cb_oattract.s
; ==============================================================================

; --- cb_ocrash.s ---
.global cb_crash_state, cb_crash_type, cb_crash_counter, cb_crash_invuln
.global cb_crash_spin_cnt, cb_crash_slide, cb_crash_frame, cb_crash_delay
.global cb_crash_y_off, cb_crash_total_count, cb_crash_is_traffic
.global cb_pass_state, cb_pass1_x, cb_pass1_y, cb_pass2_x, cb_pass2_y
.global cb_ocrash_init, cb_ocrash_reset, cb_ocrash_trigger
.global cb_ocrash_is_active, cb_ocrash_tick

; --- cb_oferrari.s extra Workstream 6A exports ---
.global cb_ferrari_offroad_sub, cb_ferrari_rw_old, cb_ferrari_revs_q7
.global cb_ferrari_tq_idx, cb_ferrari_prev_sp_fp

; --- cb_ohiscore.s ---
.global cb_hs_state, cb_hs_rank, cb_hs_char_idx, cb_hs_cur_init
.global cb_hs_timer, cb_hs_valid_flag, cb_hs_table_ram
.global cb_ohiscore_init_sram, cb_ohiscore_save_sram, cb_ohiscore_load_defaults
.global cb_ohiscore_check_qualifies, cb_ohiscore_begin_entry, cb_ohiscore_tick
.global cb_ohiscore_get_top_score

; --- cb_oattract.s ---
.global cb_game_state, cb_game_prev_state, cb_game_state_timer
.global cb_selected_track, cb_checkpoint_banner_timer, cb_last_goal_id
.global cb_att_joy_edge
.global cb_oattract_init, cb_oattract_set_state
.global cb_oattract_pre_step, cb_oattract_tick_60hz
.global cb_hook_audio_init, cb_hook_audio_tick_60hz
.global cb_hook_audio_play_sfx, cb_hook_audio_play_loop, cb_hook_audio_stop_loop
.global cb_hook_audio_set_engine_rpm, cb_hook_audio_stop_all, cb_hook_audio_play_music
.global cb_hook_stage_load, cb_hook_stage_fork_check
.global cb_hook_stage_is_goal, cb_hook_stage_poll_event

; --- Optional External Swarm 3 Imports ---
.if CB_USE_EXT_WORLD
.global cb_stage_load, cb_stage_fork_check, cb_stage_is_goal, cb_stage_poll_event
.endif

.if CB_USE_EXT_AUDIO
.global cb_audio_init, cb_audio_tick_60hz, cb_audio_play_sfx
.global cb_audio_play_loop, cb_audio_stop_loop, cb_audio_set_engine_rpm
.global cb_audio_stop_all, cb_audio_play_music
.endif

.endif ; __CB_GAMEPLAY_DEFS_DEFINED__
