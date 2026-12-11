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
.global cb_pal_set_bg1_scene, cb_pal_set_ferrari_brake, cb_pal_set_obj_vehicle_pal
.global cb_ppu_load_stage_skybox
.global cb_stage_sky_tiles_tbl, cb_stage_sky_map_tbl
.global cb_oam_build_hud_gauges
.globalzp cb_dma_state, cb_pal_fade_active
.else
.ifndef CB_ASSETS_SYNTHETIC
CB_ASSETS_SYNTHETIC     = 0
.endif
.ifndef CB_SPRITE_DESC_COUNT
CB_SPRITE_DESC_COUNT    = 321
.endif
.endif

; Bank $6F descriptor table & SNES_F6 scenery symbols (exported by gen/cb_assets_rom.s)
.global cb_sprite_desc_table
.global cb_ferrari_mask_table
.global cb_startline_props1
.global cb_stage_scenery_tbl
.global cb_scenery_pat_ptrs
.global cb_scenery_patterns
.global cb_traffic_veh_pals_tbl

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
; 2. Stage Course, Physics & Sprite Budget Constants (Authentic OutRun Rev B)
; ==============================================================================
.ifndef CB_ROAD_END_SEG
CB_ROAD_END_SEG         = $079C         ; 1948 playable segments per stage
.endif
.ifndef CB_STAGE_SPLINE_LEN
CB_STAGE_SPLINE_LEN     = 2020          ; 1948 playable + 72 lookahead segments
.endif
.ifndef CB_SPLIT_SPLINE_LEN
CB_SPLIT_SPLINE_LEN     = 512           ; Curved Y-fork split spline length
.endif
.ifndef CB_BONUS_SPLINE_LEN
CB_BONUS_SPLINE_LEN     = 512           ; Bonus finish spline length
.endif
.ifndef CB_HEIGHTMAP_COUNT
CB_HEIGHTMAP_COUNT      = 50
.endif

CB_STAGE1_PLAY_SEGS     = CB_ROAD_END_SEG
CB_STAGE1_SPLINE_LEN    = CB_STAGE_SPLINE_LEN

.ifndef CB_Z_PLAYER
CB_Z_PLAYER             = 18            ; Far pass: Z > 18, Near pass: Z <= 18 (Ferrari rear bumper)
.endif
CB_FERRARI_BASE_Y       = 152           ; Center Y=152 -> 40 px Testarossa spans Y=132..172 (inside 176 H)
CB_FERRARI_MAX_LO_KMH   = 185           ; Authentic Low gear ceiling (km/h)
CB_FERRARI_MAX_HI_KMH   = 293           ; Authentic High gear ceiling (km/h)
CB_FERRARI_CRUISE_KMH   = 205           ; Headless/Attract auto-cruise target speed

CB_MAX_TRAFFIC          = 8             ; Up to 8 active AI traffic vehicles (Pass 2 OBJ pipeline)
CB_MAX_SCENERY          = 80            ; Up to 80 active roadside scenery slots (68 Start Line + stream)
CB_MAX_QUEUE_EMIT       = 96            ; Up to 96 BG1 scenery sprites/frame (CB_MAX_SPRITES = 128)

; Gameplay button mask for exiting headless auto-cruise into 100% manual player control
CB_JOY_GAMEPLAY_MASK    = (JOY_LEFT | JOY_RIGHT | JOY_B | JOY_Y | JOY_A | JOY_X | JOY_L | JOY_R | JOY_SELECT | JOY_START)

; Scenery script entry flags (cb_startline_props1 / cb_scenery_patterns +6)
CB_SCEN_FL_HFLIP        = $01           ; Flip sprite horizontally
CB_SCEN_FL_NO_WIDE_ADD  = $02           ; Do not shift X by +-(road_width>>1) (overhead arches/towers)
CB_SCEN_FL_COLLIDABLE   = $04           ; Roadside bump collision enabled
CB_SCEN_FL_ZOOM2        = $08           ; Half-scale zoom (z_half >> 1: crowds & debris)

; Pass 2 OBJ Traffic OAM list entry layout (12 B/entry in LORAM, sorted nearest-first)
CB_OBJ_OAM_SX           = 0             ; signed word: native screen X (-64..255)
CB_OBJ_OAM_SY           = 2             ; signed word: native screen Y (0..175)
CB_OBJ_OAM_W            = 4             ; word: scaled native width (8..64)
CB_OBJ_OAM_H            = 6             ; word: scaled/clipped height (1..40)
CB_OBJ_OAM_TILE         = 8             ; byte: arena tile offset (0..79)
CB_OBJ_OAM_ATTR         = 9             ; byte: CB_OAM_ATTR_PRIO2 | (pal<<1), HFLIP=0
CB_OBJ_OAM_ZBUCK        = 10            ; word: z_bucket (0..255; <=CB_Z_PLAYER is Near)
CB_OBJ_OAM_STRIDE       = 12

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

; --- cb_stage1_data.s (legacy scenery fallback symbol) ---
.global cb_stage1_scenery_script, cb_stage1_scenery_script_end
.global cb_stage1_scenery_count

; --- cb_stages_table.s (15-Stage Progression, Branching & Dynamic Skybox) ---
CB_STAGE_TOTAL          = 15            ; Stages 0..14 (OutRun Rev B pyramid)
CB_STAGE_GOAL_START     = 10            ; Stages 10..14 -> Goal Endings E..A (4..0)
CB_STAGE_EVENT_NONE     = 0
CB_STAGE_EVENT_CHECKPT  = 1
CB_STAGE_EVENT_GOAL     = 2

.global cb_eng_stage_lookup, cb_eng_stage_level, cb_eng_stage_col
.global cb_eng_route_bits, cb_eng_goal_reached, cb_eng_goal_id
.global cb_eng_fork_choice, cb_stage_event
.global cb_eng_spline_addr, cb_eng_spline_bank, cb_eng_spline_len
.global cb_eng_curve_addr, cb_eng_wh_addr, cb_eng_track_meta_bank
.global cb_sky_swap_state, cb_sky_swap_vofs
.global cb_stages_init, cb_stage_load, cb_stage_fork_check
.global cb_stage_is_goal, cb_stage_get_info, cb_stage_poll_event
.global cb_stage_sky_tick

; --- cb_oinitengine.s (ZP hot state + LORAM state + ROM2 code) ---
.globalzp cb_eng_horizon_y, cb_eng_road_span, cb_eng_crest_top
.globalzp cb_eng_crest_scan_row, cb_eng_road_fb_valid
.globalzp cb_eng_spr_count, cb_eng_queue_off, cb_eng_raw_scen_cnt, cb_eng_half_speed, cb_eng_cx_fallback
.global cb_eng_tick, cb_eng_stage, cb_eng_lap, cb_eng_back_buf
.global cb_eng_road_pos_lo, cb_eng_road_pos_frac
.global cb_eng_road_seg, cb_eng_seg_frac, cb_eng_seg_delta
.global cb_eng_road_ctrl, cb_eng_road_width
.global cb_rd_split_state, cb_eng_rd_split_state, cb_road0_h
.global cb_eng_sky_hscroll, cb_eng_sky_hscroll_fp, cb_eng_sky_vscroll
.global cb_eng_cur_curve, cb_eng_incline
.global cb_eng_hill_hbase, cb_eng_hill_hstart, cb_eng_hill_hend
.global cb_eng_hill_deltas
.global cb_eng_timer_sec, cb_eng_timer_sub
.global cb_eng_score_lo, cb_eng_score_hi
.global cb_eng_obj_veh_count, cb_eng_obj_tile_rows
.global cb_eng_rng
.global cb_engine_init, cb_engine_step_60hz
.global cb_engine_on_stage_loaded, cb_engine_sync_warp_pos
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
.global cb_obj_veh_oam_cnt, cb_obj_veh_oam_list
.global cb_otraffic_init, cb_otraffic_tick, cb_otraffic_sync_oam

; --- cb_olevelobjs.s (ZP projector inputs + LORAM pool + ROM2 code) ---
.globalzp cb_proj_desc_id, cb_proj_xw, cb_proj_yw, cb_proj_z_half, cb_proj_flags, cb_proj_dprops
.global cb_olevelobjs_init, cb_olevelobjs_reset_lap, cb_olevelobjs_tick
.global cb_eng_project_and_emit, _cb_z_x_scale_lut

; --- cb_engine_hud.s (ZP flag + LORAM buffer + CODE/ROM2 code) ---
.globalzp cb_hud_dirty
.global cb_hud_tilemap_buf
.global cb_engine_hud_init, cb_engine_hud_init_vram, cb_engine_hud_update
.global cb_hud_dma_vblank

.endif ; __CB_ENGINE_DEFS_DEFINED__
