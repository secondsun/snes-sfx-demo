; ==============================================================================
; cb_ppu_defs.i — Internal Shared Declarations for CannonBall PPU Driver
;
; Matches frozen include/cb_abi.i and locked Swarm 1 gen/cb_assets_rom.s ABI.
; ==============================================================================

.ifndef ::__CB_PPU_DEFS_DEFINED__
::__CB_PPU_DEFS_DEFINED__ = 1

.include "libSFX.i"
.include "cb_abi.i"
.ifdef CB_HAS_GEN_ASSETS
.include "cb_assets.i"
.endif

; ==============================================================================
; 1. Locked Asset ABI Constants (matches gen/cb_assets.i / board #4)
; ==============================================================================
.ifndef CB_STAGE_COUNT
CB_STAGE_COUNT          = 15
.endif
.ifndef CB_FERRARI_POSE_COUNT
CB_FERRARI_POSE_COUNT   = 12
.endif

CB_BG1_PAL_STRIDE       = 32            ; 16 BGR555 words/stage -> CGRAM 0..15
CB_BG2_PAL_STRIDE       = 192           ; 96 BGR555 words/stage -> CGRAM 32..127
CB_BG3_ROAD1_PAL_STRIDE = 16            ;  8 BGR555 words/stage -> CGRAM 16..23
CB_BACKDROP_STRIDE      = 16            ;  8 BGR555 words/stage (sky/ground gradient)

; BG2 Road 0 64x64 tilemap Y partitions (centered at X = 256)
CB_BG2_SKY_Y            = 0             ; Y =   0..63  ( 64 rows): stage skybox
.ifndef CB_BG2_ROAD0_LIGHT_Y
CB_BG2_ROAD0_LIGHT_Y    = 64            ; Y =  64..287 (224 rows): Light Road 0 (Pal 2, prio 0)
.endif
.ifndef CB_BG2_ROAD0_DARK_Y
CB_BG2_ROAD0_DARK_Y     = 288           ; Y = 288..511 (224 rows): Dark  Road 0 (Pal 3, prio 0)
.endif
.ifndef CB_BG2_ROAD0_ROWS
CB_BG2_ROAD0_ROWS       = 224
.endif

; BG3 Road 1 64x32 tilemap Y partitions (centered at X = 256)
CB_BG3_HUD_Y            = 0             ; Y =   0..23  ( 24 rows): Top HUD (Pal 6, prio 1)
.ifndef CB_BG3_ROAD1_LIGHT_Y
CB_BG3_ROAD1_LIGHT_Y    = 24            ; Y =  24..135 (112 rows): Light Road 1 (Pal 4, prio 0)
.endif
.ifndef CB_BG3_ROAD1_DARK_Y
CB_BG3_ROAD1_DARK_Y     = 136           ; Y = 136..247 (112 rows): Dark  Road 1 (Pal 5, prio 0)
.endif
.ifndef CB_BG3_ROAD1_BLANK_Y
CB_BG3_ROAD1_BLANK_Y    = 248           ; Y = 248..255 (  8 rows): Transparent blank (prio 0)
.endif
.ifndef CB_BG3_ROAD1_ROWS
CB_BG3_ROAD1_ROWS       = 112
.endif

CB_ROAD_MAP_CENTER_X    = 256

; Stage backdrop struct offsets within cb_stage_backdrop_cols[stage * 16]
CB_BD_SKY_TOP           = 0
CB_BD_SKY_MID           = 2
CB_BD_SKY_HORIZON       = 4
CB_BD_GND_LIGHT         = 6
CB_BD_GND_DARK          = 8
CB_BD_SKY_UPPER_MID     = 10
CB_BD_SKY_LOWER_MID     = 12

; OAM hardware Y offset: screen Y=0 sits at V=25 -> OAM_Y = 24 (PPU draws at OAM_Y + 1)
CB_OAM_Y_OFFSET         = (CB_ACTIVE_START_V - 1)
CB_OAM_HIDDEN_Y         = $E0
.ifndef CB_Z_PLAYER
CB_Z_PLAYER             = 18            ; Matches cb_engine_defs.i (Near <= 18, Far > 18)
.endif

; ==============================================================================
; 2. External Asset Symbols (from gen/cb_assets_rom.s or cb_ppu_stub_assets.s)
; ==============================================================================
.global cb_stage_bg1_pals
.global cb_stage_bg2_pals
.global cb_stage_bg3_road1_pals
.global cb_stage_backdrop_cols
.global cb_stage_sky_tiles_tbl
.global cb_stage_sky_map_tbl
.global cb_bg2_road0_tiles, cb_bg2_road0_tiles_end
.global cb_bg2_road0_map, cb_bg2_road0_map_end
.global cb_bg3_road1_tiles, cb_bg3_road1_tiles_end
.global cb_bg3_road1_map, cb_bg3_road1_map_end
.global cb_oam_pals
.global cb_oam_smoke_chr, cb_oam_smoke_chr_end
.global cb_oam_ferrari_frames
.global cb_oam_ferrari_metasprites

; ==============================================================================
; 3. Shared PPU Driver Functions & Runtime State
; ==============================================================================

; Bank $70/$71 locked segment symbols (defined in main.s)
.global cb_scene_desc, cb_out0, cb_out1, cb_clip_y, cb_fb0, cb_fb1
.global cb_ot_head, cb_render_queue, cb_hiscore_sram

; cb_msu1.s
.globalzp cb_msu_detected, cb_msu_volume, cb_msu_cur_track
.global cb_msu1_probe, cb_msu1_boot_gate
.global cb_msu1_play_track, cb_msu1_set_volume, cb_msu1_stop

; cb_ppu_init.s
.global cb_ppu_init_all, cb_ppu_load_stage_skybox, cb_ppu_upload_bg1_static_map
.global cb_ppu_enable_display

; cb_ppu_virq_dma.s
.globalzp cb_target_inidisp, cb_hdma_active_mask
.globalzp cb_frame_counter, cb_virq_blank_count, cb_virq_disp_count
.globalzp cb_vblank_ready, cb_front_buf, cb_bg1_front_buf, cb_dma_state
.globalzp cb_dma_pending_lo, cb_dma_pending_hi, cb_dma_target_buf, cb_dma_target_out
.globalzp cb_dma_last_cols, cb_dma_split_count, cb_dma_end_scanline
.globalzp cb_road_flip_pending, cb_road_flip_buf
.globalzp cb_obj_front_buf, cb_obj_dma_pending, cb_obj_dma_buf, cb_obj_dma_rows
.global cb_vblank_nmi, cb_virq_display, cb_virq_blank
.global cb_ppu_submit_bg1_frame, cb_ppu_submit_road_only_frame, cb_ppu_submit_obj_arena
.global cb_ppu_virq_init_state, cb_dma_fb_all_cols_sync

; cb_ppu_hdma.s
.globalzp cb_hdma_mir_rem
.global cb_hdma_ch24_r0_mask
.global cb_hdma_ch0_mosaic
.global cb_wram_hdma0, cb_wram_hdma1
.global cb_hdma_init, cb_hdma_init_empty_tables
.global cb_hdma_select_buffer, cb_hdma_mirror_sram_to_wram
.global cb_hdma_flush_mirror_vblank
.global cb_hdma_build_dual_road

; cb_ppu_oam.s
.globalzp cb_oam_dirty, cb_ferrari_vram_pose, cb_ferrari_target_pose
.globalzp cb_ferrari_chr_pending, cb_ferrari_chr_deferred
.global cb_oam_low, cb_oam_high
.global cb_oam_init, cb_latch_ferrari_oam, cb_oam_dma_ferrari_chr
.global cb_oam_clear_hud_slots, cb_oam_set_hud_sprite, cb_oam_build_hud_gauges

; cb_ppu_palette.s
.globalzp cb_pal_dirty, cb_pal_obj_dirty, cb_pal_cur_stage, cb_pal_cur_scene
.globalzp cb_pal_fade_active, cb_pal_fade_alpha
.global cb_pal_cur_bg1, cb_pal_cur_bg3_r1, cb_pal_cur_bg2, cb_backdrop_cur, cb_pal_cur_obj
.global cb_pal_load_stage_immediate, cb_pal_upload_all_now
.global cb_pal_start_crossfade, cb_pal_tick_crossfade, cb_pal_dma_vblank
.global cb_pal_set_bg1_scene, cb_pal_set_ferrari_brake, cb_pal_set_obj_vehicle_pal

; Pass 2 OBJ Traffic OAM list exported by cb_otraffic.s (consumed by cb_ppu_oam.s)
.global cb_obj_veh_oam_cnt, cb_obj_veh_oam_list

.endif ; __CB_PPU_DEFS_DEFINED__
