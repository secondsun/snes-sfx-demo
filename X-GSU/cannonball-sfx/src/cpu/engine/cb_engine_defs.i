; ==============================================================================
; cb_engine_defs.i — Shared Constants, Structs & Exports for Stage 1 Engine
;
; Coordinates all 65816 gameplay modules under src/cpu/engine/:
;   - cb_stage1_data.s  : ROM5 Coconut Beach spline, curve rate, hills, scenery
;   - cb_oinitengine.s  : 60 Hz course state machine & CannonballSceneDesc writer
;   - cb_oferrari.s     : Authentic Ferrari physics, gears, steering, auto-cruise
;   - cb_otraffic.s     : 6-slot AI traffic vehicles, lane passing & collision
;   - cb_olevelobjs.s   : Stage 1 scenery streamer & shared perspective projector
;   - cb_engine_hud.s   : Live 60 Hz BG3 top HUD (128 B staging) & OAM tach bar
; ==============================================================================

.ifndef ::__CB_ENGINE_DEFS_DEFINED__
::__CB_ENGINE_DEFS_DEFINED__ = 1

.include "libSFX.i"
.include "cb_abi.i"

; Pull asset mode & sprite descriptor count from gen/cb_assets.i when not already
; compiled alongside cb_ppu_defs.i (which defines duplicate road Y constants)
.ifndef ::__CB_PPU_DEFS_DEFINED__
.ifdef CB_HAS_GEN_ASSETS
CB_ASSETS_ROM_UNIT = 1
.include "cb_assets.i"
.else
CB_ASSETS_SYNTHETIC     = 1
CB_SPRITE_DESC_COUNT    = 32
.endif

; Stage backdrop offsets within cb_backdrop_cur (matches cb_ppu_defs.i)
CB_BD_SKY_TOP           = 0
CB_BD_SKY_MID           = 2
CB_BD_SKY_HORIZON       = 4
CB_BD_GND_LIGHT         = 6
CB_BD_GND_DARK          = 8
CB_BD_SKY_UPPER_MID     = 10
CB_BD_SKY_LOWER_MID     = 12

; PPU driver symbols invoked by engine modules
.global cb_backdrop_cur
.global cb_pal_load_stage_immediate, cb_pal_start_crossfade, cb_pal_tick_crossfade
.global cb_ppu_load_stage_skybox
.global cb_stage_sky_tiles_tbl, cb_stage_sky_map_tbl
.global cb_oam_build_hud_gauges
.globalzp cb_dma_state
.else
.ifndef CB_ASSETS_SYNTHETIC
CB_ASSETS_SYNTHETIC     = 0
.endif
.ifndef CB_SPRITE_DESC_COUNT
CB_SPRITE_DESC_COUNT    = 198
.endif
.endif

; Bank $6F descriptor table symbol (always exported by gen/cb_assets_rom.s)
.global cb_sprite_desc_table
.global cb_ferrari_mask_table

; ==============================================================================
; 1. Frozen Swarm 2 road_reserved (+$46..+$5F) Sub-Layout & GSU Feedback SRAM
; ==============================================================================
CB_DESC_HILL_DELTA0     = $46           ; 6 signed words hill_deltas[0..5] ($46..$51)
CB_DESC_HILL_DELTA1     = $48
CB_DESC_HILL_DELTA2     = $4A
CB_DESC_HILL_DELTA3     = $4C
CB_DESC_HILL_DELTA4     = $4E
CB_DESC_HILL_DELTA5     = $50
CB_DESC_HEIGHT_START    = $52           ; uint16 height_start ($0100 flat, >$0100 crest)
CB_DESC_HEIGHT_END      = $54           ; uint16 height_end ($0100 default)
CB_DESC_SKY_UPPER_MID   = $56           ; uint16 BGR555 from cb_backdrop_cur+10
CB_DESC_SKY_LOWER_MID   = $58           ; uint16 BGR555 from cb_backdrop_cur+12
CB_DESC_SPLINE_LEN      = $5A           ; uint16 entries in cb_stage1_spline (580)

; Bank $70 GSU Road Feedback Written by @gsu-road (Read by CPU while GSU_SCMR=$00)
CB_ROAD_SCREEN_CX_LONG  = $70C000       ; 192 signed words: Road 0 center X (scanlines 0..191)
CB_ROAD_SCAN_ROWS_LONG  = $70C180       ; 192 bytes: road_row (0..255) or $FF sky

; ==============================================================================
; 2. Stage 1 Course, Physics & Sprite Budget Constants
; ==============================================================================
CB_STAGE1_PLAY_SEGS     = 512           ; Playable Stage 1 lap length (segs 0..511)
CB_STAGE1_SPLINE_LEN    = 580           ; 512 playable + 68 lookahead tail entries
CB_STAGE1_HILL_BINS     = 64            ; 64 hill profile bins (seg >> 3)
CB_STAGE1_HILL_STRIDE   = 20            ; 20 bytes/bin in cb_stage1_hill_table

CB_Z_PLAYER             = 64            ; Far pass: Z > 64, Near pass: Z <= 64
CB_FERRARI_BASE_Y       = 168           ; Center Y=168 -> 40 px Testarossa spans Y=148..188
CB_FERRARI_MAX_LO_KMH   = 185           ; Authentic Low gear ceiling (km/h)
CB_FERRARI_MAX_HI_KMH   = 293           ; Authentic High gear ceiling (km/h)
CB_FERRARI_CRUISE_KMH   = 205           ; Headless/Attract auto-cruise target speed

CB_MAX_TRAFFIC          = 6             ; Up to 6 active AI traffic vehicles
CB_MAX_SCENERY          = 24            ; Up to 24 active roadside scenery slots
CB_MAX_QUEUE_EMIT       = 32            ; Cap sprites/frame -> <16.6 ms GSU & <=24 dirty cols

; Gameplay button mask for exiting headless auto-cruise into 100% manual player control
CB_JOY_GAMEPLAY_MASK    = (JOY_LEFT | JOY_RIGHT | JOY_B | JOY_Y | JOY_A | JOY_X | JOY_L | JOY_R | JOY_SELECT | JOY_START)

; Scenery script entry flags (cb_stage1_scenery_script +6)
CB_SCEN_FL_HFLIP        = $01           ; Flip sprite horizontally
CB_SCEN_FL_NO_WIDE_ADD  = $02           ; Do not shift X by +road_width (overhead arches)
CB_SCEN_FL_COLLIDABLE   = $04           ; Roadside bump collision enabled

; ==============================================================================
; 3. Dual-Mode Sprite Descriptor IDs (Bank $6F cb_sprite_desc_table, 16 B/entry)
;    Valid in BOTH Real Rev B (198 entries) and FALLBACK_SYNTHETIC=1 (32 entries)
; ==============================================================================
.if CB_ASSETS_SYNTHETIC
        ; Synthetic clean-room cycle (0..31):
        ;   mod 8: 0=palm, 1=billboard, 2=pillar, 3=rock, 4=bush,
        ;          5=traffic_porsche, 6=traffic_beetle, 7=arch
        CB_SPR_PALM_L           = 0
        CB_SPR_PALM_R           = 8
        CB_SPR_BILLBOARD_1      = 1
        CB_SPR_BILLBOARD_2      = 9
        CB_SPR_PILLAR_L         = 2
        CB_SPR_PILLAR_R         = 10
        CB_SPR_ROCK             = 3
        CB_SPR_BUSH             = 4
        CB_SPR_ARCH_L           = 7
        CB_SPR_ARCH_R           = 15
        CB_SPR_CHECKPOINT       = 23
        CB_SPR_VILLA            = 17
        CB_SPR_ARCH_YW          = 10    ; Synthetic arch elevation (overlaps Ferrari Y=148..172)
        CB_SPR_SINGLE_ARCH      = 1     ; Synthetic uses 1 centered arch sprite
.else
        ; Real OutRun Rev B (0..149 SPRITE_TYPE_TABLE, 150..197 = 6 traffic x 8 frames)
        ; Every selected Stage 0 ID is quantized against Stage 0 Coconut Beach BG1 palette!
        CB_SPR_PALM_L           = 15    ; 88x167 iconic Coconut Beach tall palm
        CB_SPR_PALM_R           = 15    ; HFLIP'd for right side
        CB_SPR_BILLBOARD_1      = 5     ; 64x111 OutRun roadside signpost
        CB_SPR_BILLBOARD_2      = 9     ; 120x79 OutRun wide billboard
        CB_SPR_PILLAR_L         = 13    ; 80x127 Start Lights LHS pillar
        CB_SPR_PILLAR_R         = 119   ; 72x127 Start RHS pillar
        CB_SPR_ROCK             = 38    ; 40x26 beach rock / low shrub
        CB_SPR_BUSH             = 37    ; 72x38 coastal bush
        CB_SPR_ARCH_L           = 112   ; 240x60 Start Sign overhead banner left half
        CB_SPR_ARCH_R           = 113   ; 240x60 Start Sign overhead banner right half
        CB_SPR_CHECKPOINT       = 46    ; 224x50 Checkpoint overhead banner
        CB_SPR_VILLA            = 36    ; 128x85 Coconut Beach resort villa
        CB_SPR_ARCH_YW          = 58    ; Rev B overhead banner elevation above road
        CB_SPR_SINGLE_ARCH      = 0     ; Rev B uses left+right halves (112 & 113)
        CB_SPR_TRAFFIC_BASE     = 150   ; 150..197: 6 vehicles x 8 frames (4 flat + 4 uphill)
.endif

; ==============================================================================
; 4. Shared Runtime State & Module Entry Points
; ==============================================================================

; --- cb_stage1_data.s (ROM5, Bank $85) ---
.global cb_stage1_spline
.global cb_stage1_curve_rate
.global cb_stage1_hill_table
.global cb_stage1_scenery_script, cb_stage1_scenery_script_end
.global cb_stage1_scenery_count

; --- cb_stages_table.s (15-Stage Progression, Branching & Dynamic Skybox) ---
CB_STAGE_TOTAL          = 15            ; Stages 0..14 (OutRun Rev B pyramid)
CB_STAGE_GOAL_START     = 10            ; Stages 10..14 -> Goal Endings E..A (0..4)
CB_STAGE_EVENT_NONE     = 0
CB_STAGE_EVENT_CHECKPT  = 1
CB_STAGE_EVENT_GOAL     = 2

.global cb_eng_stage_lookup, cb_eng_stage_level, cb_eng_stage_col
.global cb_eng_route_bits, cb_eng_goal_reached, cb_eng_goal_id
.global cb_eng_fork_choice, cb_stage_event
.global cb_eng_spline_addr, cb_eng_spline_bank
.global cb_eng_curve_addr, cb_eng_hill_addr
.global cb_sky_swap_state, cb_sky_swap_vofs
.global cb_stages_init, cb_stage_load, cb_stage_fork_check
.global cb_stage_is_goal, cb_stage_get_info, cb_stage_poll_event
.global cb_stage_sky_tick

; --- cb_oinitengine.s (ZP hot state + LORAM state + ROM2 code) ---
.globalzp cb_eng_horizon_y, cb_eng_road_span, cb_eng_crest_top
.globalzp cb_eng_crest_scan_row, cb_eng_road_fb_valid
.globalzp cb_eng_spr_count, cb_eng_queue_off, cb_eng_half_speed, cb_eng_cx_fallback
.global cb_eng_tick, cb_eng_stage, cb_eng_lap, cb_eng_back_buf
.global cb_eng_road_pos_lo, cb_eng_road_pos_frac
.global cb_eng_road_seg, cb_eng_seg_frac, cb_eng_seg_delta
.global cb_eng_road_ctrl, cb_eng_road_width
.global cb_eng_sky_hscroll, cb_eng_sky_hscroll_fp, cb_eng_sky_vscroll
.global cb_eng_cur_curve, cb_eng_incline
.global cb_eng_hill_hbase, cb_eng_hill_hstart, cb_eng_hill_hend
.global cb_eng_hill_deltas
.global cb_eng_timer_sec, cb_eng_timer_sub
.global cb_eng_score_lo, cb_eng_score_hi
.global cb_eng_rng
.global cb_engine_init, cb_engine_step_60hz
.global cb_engine_add_score, cb_engine_next_rng

; --- cb_oferrari.s (LORAM state + ROM2 code) ---
.global cb_ferrari_manual, cb_ferrari_auto_gear, cb_ferrari_gear
.global cb_ferrari_speed_fp, cb_ferrari_speed
.global cb_car_x, cb_ferrari_steer, cb_ferrari_offroad
.global cb_ferrari_x, cb_ferrari_y, cb_ferrari_pose, cb_ferrari_flags
.global cb_ferrari_skid_timer, cb_ferrari_skid_dir
.global cb_ferrari_smoke_on, cb_ferrari_rpm_pips
.global cb_oferrari_init, cb_oferrari_tick, cb_oferrari_bump

; --- cb_otraffic.s (LORAM state + ROM2 code) ---
.global cb_traffic_slots, cb_traffic_active_cnt
.global cb_otraffic_init, cb_otraffic_tick

; --- cb_olevelobjs.s (ZP projector inputs + LORAM pool + ROM2 code) ---
.globalzp cb_proj_desc_id, cb_proj_xw, cb_proj_yw, cb_proj_z_half, cb_proj_flags
.global cb_olevelobjs_init, cb_olevelobjs_reset_lap, cb_olevelobjs_tick
.global cb_eng_project_and_emit

; --- cb_engine_hud.s (ZP flag + LORAM buffer + CODE/ROM2 code) ---
.globalzp cb_hud_dirty
.global cb_hud_tilemap_buf
.global cb_engine_hud_init, cb_engine_hud_init_vram, cb_engine_hud_update
.global cb_hud_dma_vblank

.endif ; __CB_ENGINE_DEFS_DEFINED__
