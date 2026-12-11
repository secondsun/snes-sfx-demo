; ==============================================================================
; cb_audio_defs.i — Public 65816 Audio Driver Contract (SPC700 SFX + MSU-1 Sync)
;
; All entrypoints use jsl/rtl, a8i16, DB = $80.
; State lives in LORAM (zero ZPAGE consumption).
; ==============================================================================

.ifndef ::__CB_AUDIO_DEFS_DEFINED__
::__CB_AUDIO_DEFS_DEFINED__ = 1

; ------------------------------------------------------------------------------
; 1. SFX ID Constants (0..18 = cb_sfx_brr_table, 19..22 = built-in SPC700 synth)
; ------------------------------------------------------------------------------
CB_SFX_CRASH1           = 0             ; Crash impact 1 (one-shot)
CB_SFX_GURGLE           = 1             ; Engine gurgle / sputter (one-shot)
CB_SFX_SLIP             = 2             ; Tire slip / off-road gravel (looped)
CB_SFX_CRASH2           = 3             ; Crash impact 2 (one-shot)
CB_SFX_CRASH3           = 4             ; Crash impact 3 (one-shot)
CB_SFX_SKID             = 5             ; Tire screech / skid
CB_SFX_REBOUND          = 6             ; Bumper / guardrail rebound (one-shot)
CB_SFX_HORN             = 7             ; Traffic / Ferrari horn (one-shot)
CB_SFX_TYRES            = 8             ; Heavy tire squeal (one-shot)
CB_SFX_SAFETY           = 9             ; Safety zone / rumble (looped)
CB_SFX_LOSKID           = 10            ; Low-speed tire skid (one-shot)
CB_SFX_CHEERS           = 11            ; Crowd cheers (looped)
CB_SFX_VOICE_CHECKPOINT = 12            ; "Checkpoint!" voice (Voice 2)
CB_SFX_VOICE_CONGRATS   = 13            ; "Congratulations!" voice (Voice 2)
CB_SFX_VOICE_GETREADY   = 14            ; "Get Ready!" voice (Voice 2)
CB_SFX_VOICE4           = 15            ; Voice 4 announcement (Voice 2)
CB_SFX_WAVE             = 16            ; Ocean wave ambiance
CB_SFX_CRASH4           = 17            ; Heavy crash / rollover (one-shot)
CB_SFX_ENGINE_LOOP      = 18            ; Ferrari engine loop (Voice 0 dedicated)
CB_SFX_COUNTDOWN_BEEP   = 19            ; Start lights 3-2-1 beep (Voice 2 synth)
CB_SFX_COUNTDOWN_GO     = 20            ; Start lights GO! tone (Voice 2 synth)
CB_SFX_UI_TICK          = 21            ; UI / name-entry cursor tick (Voice 2 synth)
CB_SFX_UI_CONFIRM       = 22            ; UI / music-select / name confirm (Voice 2 synth)

; ------------------------------------------------------------------------------
; 2. MSU-1 Music Track IDs (synchronized via cb_audio_play_music)
; ------------------------------------------------------------------------------
CB_MUSIC_NONE           = 0
CB_MUSIC_MAGICAL_SOUND  = 1             ; Track 1: Magical Sound Shower
CB_MUSIC_PASSING_BREEZE = 2             ; Track 2: Passing Breeze
CB_MUSIC_SPLASH_WAVE    = 3             ; Track 3: Splash Wave
CB_MUSIC_LAST_WAVE      = 4             ; Track 4: Last Wave (High Score / Ending)

; ------------------------------------------------------------------------------
; 3. Exported 65816 Audio Driver Functions (all jsl/rtl, a8i16, DB=$80)
; ------------------------------------------------------------------------------
.global cb_audio_init
.global cb_audio_tick_60hz
.global cb_audio_play_sfx
.global cb_audio_play_sfx_vol
.global cb_audio_play_loop
.global cb_audio_stop_loop
.global cb_audio_set_engine_rpm
.global cb_audio_stop_all
.global cb_audio_set_master_vol
.global cb_audio_play_music

; Diagnostic / status symbols & authentic pitch LUT
.global cb_audio_ready
.global cb_audio_cur_music
.global cb_audio_samples_loaded
.global cb_sfx_pitch_table

.endif ; __CB_AUDIO_DEFS_DEFINED__
