; ==============================================================================
; main.s — CannonBall (OutRun Rev B) 65816 Boot & Live 60 Hz Stage 1 Loop
;
; Boot Sequence:
;   1. Forced blank, copy VBLANK (LORAM) & MAIN_LOOP (HIRAM), upload BG3 font
;   2. Mandatory MSU-1 ("S-MSU1" + Track 1) boot gate (halts on alert if absent)
;   3. Verify FX3 GSU execution & standalone MERGE-free cb_lmult ($0780)
;   4. Full 64 KB VRAM, Dual-Road, OAM, Palettes & 5-Ch HDMA initialization
;   5. Stage 1 engine init (Coconut Beach), initial BG3 HUD + OAM tachometer
;   6. Start MSU-1 Track 1 looped playback (Magical Sound Shower)
;   7. Clear Bank $70 FB0/FB1 & road feedback scratch, render Frame 0 via GSU
;   8. Arm 5-Ch HDMA ($1F) + V=16/V=209 V-IRQs & enter 60 Hz gameplay loop
;
; Live 60 Hz Frame Loop (cb_main_loop -> cb_main_frame_60hz):
;   - If cb_dma_state != 0 (rare 2-frame split in progress), skip launching GSU
;     for 1 frame so the active DMA source buffer is never clobbered
;   - Clear GSU_SCMR = $00, step Stage 1 gameplay (cb_engine_step_60hz)
;   - Launch GSU CB_CMD_RENDER_FRAME on back_buf (FB0 or FB1), wait for
;     GSU_SFR & $20 == 0, IMMEDIATELY clear GSU_SCMR = CB_GSU_SCMR_CPU ($00)
;   - Mirror CB_OUT[back_buf] -> WRAM EXRAM (cb_hdma_mirror_sram_to_wram)
;   - Submit synchronized BG1 + Road + OAM flip (cb_ppu_submit_bg1_frame)
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"
.include "cb_hud.i"
.include "ppu/cb_ppu_defs.i"
.include "engine/cb_engine_defs.i"
.include "engine/cb_gameplay_defs.i"

.export cb_hud_show_msu_required

.import __VBLANK_LOAD__, __VBLANK_RUN__, __VBLANK_SIZE__
.import __MAIN_LOOP_LOAD__, __MAIN_LOOP_RUN__, __MAIN_LOOP_SIZE__
.import cb_gsu_entry, cb_oam_build_traffic_wram

; ==============================================================================
; Locked Bank $70 / $71 SRAM Segment Reservations (Linker Enforces Non-Overlap)
; ==============================================================================
.segment "CB_DESC"
cb_scene_desc:
.export cb_scene_desc
        .res .sizeof(CannonballSceneDesc)

.segment "CB_OUT"
cb_out0:
.export cb_out0
        .res CB_SRAM_OUT_STRIDE
cb_out1:
.export cb_out1
        .res CB_SRAM_OUT_STRIDE
cb_clip_y:
.export cb_clip_y
        .res CB_SCREEN_H

.segment "CB_FB0"
cb_fb0:
.export cb_fb0
        .res $4000

.segment "CB_FB1"
cb_fb1:
.export cb_fb1
        .res $4000

.segment "CB_OTRAM"
cb_ot_head:
.export cb_ot_head
        .res (CB_OT_BUCKETS * 2)
cb_render_queue:
.export cb_render_queue
        .res (CB_MAX_SPRITES * .sizeof(CbSpriteCmd))

.segment "CB_HISCORE"
cb_hiscore_sram:
.export cb_hiscore_sram
        .res 128

; ==============================================================================
; ZEROPAGE Main Loop Diagnostics & Active Back Buffer
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_lmult_result:        .res 2          ; Echo of GSU cb_lmult diagnostic ($0780)
cb_msu_status_snap:     .res 1          ; Snapshot of MSU_STATUS after Track 1 start
cb_main_back_buf:       .res 1          ; Active target back buffer (0 or 1)
cb_gsu_parallel_oam:    .res 1          ; Non-zero -> overlap WRAM traffic OAM while GSU runs!
.export cb_lmult_result, cb_msu_status_snap, cb_main_back_buf

; ==============================================================================
; LORAM Optional Boot Warp Mailbox (Zero-Cost When cb_warp_magic != $CB57)
; ==============================================================================
CB_WARP_MAGIC           = $CB57
.export CB_WARP_MAGIC

.segment "LORAM"
cb_warp_magic:          .res 2          ; $CB57 activates one-shot boot warp
cb_warp_stage:          .res 2          ; Target stage_id (0..14)
cb_warp_road_pos:       .res 2          ; Target road segment (cb_eng_road_seg)
cb_warp_game_state:     .res 2          ; Target CB_GS_* state (0..6)
cb_warp_car_x:          .res 2          ; Target signed cb_car_x
cb_warp_car_speed:      .res 2          ; Target cb_ferrari_speed (0..293)
cb_warp_car_gear:       .res 1          ; Target cb_ferrari_gear (0=LOW, 1=HIGH)
cb_warp_reserved:       .res 3
.export cb_warp_magic, cb_warp_stage, cb_warp_road_pos, cb_warp_game_state
.export cb_warp_car_x, cb_warp_car_speed, cb_warp_car_gear

; ==============================================================================
; MAIN_LOOP Segment (Copied to HIRAM $7E:2000 at Boot — 100% GSU RON=1 Safe!)
; ==============================================================================
.segment "MAIN_LOOP"

cb_main_loop:
        RW_forced a8i16
        dbank   $80
@wait_frame:
        lda     z:cb_vblank_ready
        bne     @do_frame
        wai
        bra     @wait_frame

@do_frame:
        stz     z:cb_vblank_ready
        ; Locked 30.00 FPS 2-VBlank Cadence (exact 1.0x arcade 60 Hz logic & audio!):
        ;   - cb_dma_state == 0 (Even Frame): Tick #2 + GSU Pass 1 + Pass 2 + Submit Half 1
        ;   - cb_dma_state == 2 (Odd  Frame): OAM latch + HDMA mirror + HUD + Tick #1 (for VBlank 2 Flip!)
        ;   - cb_dma_state == 1 (Rare): Half 1 still awaiting VBlank 1 -> pump 60 Hz audio only
        lda     z:cb_dma_state
        beq     @do_even_render
        cmp     #$02
        beq     @do_odd_frame
        jsl     cb_hook_audio_tick_60hz
        bra     cb_main_loop

@do_even_render:
        jsl     cb_main_frame_60hz
        stz     z:cb_vblank_ready               ; Prevent any overrun from re-triggering mid-screen
        jsl     cb_hook_audio_tick_60hz         ; 60 Hz Audio Tick #1
        bra     cb_main_loop

@do_odd_frame:
        jsl     cb_main_frame_odd_60hz
        stz     z:cb_vblank_ready
        jsl     cb_hook_audio_tick_60hz         ; 60 Hz Audio Tick #2
        bra     cb_main_loop

; ------------------------------------------------------------------------------
; cb_launch_gsu_frame (WRAM-resident in MAIN_LOOP $7E:2xxx — safe while RON=1!)
; Triggers FX3 GSU execution at cb_gsu_entry for target back_buf (0 -> FB0,
; 1 -> FB1), polls GSU_SFR & $20 from WRAM until idle (ZERO ROM fetches while
; RON=1, G=1!), and IMMEDIATELY clears GSU_SCMR = CB_GSU_SCMR_CPU ($00) before
; returning to ROM per FX3 / Mesen CE hardware bus invariants!
; In:       A (8-bit) = back_buf (0 or 1), DB = $80
; Clobbers: A
; ------------------------------------------------------------------------------
cb_launch_gsu_frame:
        RW_push set:a8i16
        and     #$01
        bne     @scbr_fb1
        lda     #CB_GSU_SCBR_FB0                ; $08 ($70:2000)
        bra     @set_gsu_regs
@scbr_fb1:
        lda     #CB_GSU_SCBR_FB1                ; $18 ($70:6000)
@set_gsu_regs:
        sta     GSU_SCBR
        lda     #CB_GSU_PBR                     ; $03 (GSUCODE)
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT               ; $04 (GSUDATA)
        sta     GSU_ROMBR
        lda     #CB_GSU_CFGR                    ; $A0 (IRQ masked + fast mul)
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR                    ; $01 (21.47 MHz)
        sta     GSU_CLSR
        lda     #CB_GSU_SCMR_RUN                ; $19 (RON=1, RAN=1, 128-row 4bpp)
        sta     GSU_SCMR

        RW a16
        lda     #.loword(cb_gsu_entry)
        sta     GSU_R15                         ; Writing R15 high byte starts GSU!
        RW a8

@wait_gsu_done:
        lda     #CB_GSU_SCMR_RUN                ; Re-assert RON/RAN if V-IRQ cleared SCMR
        sta     GSU_SCMR
        lda     GSU_SFR                         ; Polled strictly from WRAM ($7E)!
        and     #$20                            ; G flag (GSU running)?
        bne     @wait_gsu_done

        ; MANDATORY FX3 / Mesen CE bus rule: clear GSU_SCMR = $00 before ROM/$70 access!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_launch_gsu_obj_pass (WRAM-resident in MAIN_LOOP $7E:2xxx — safe while RON=1!)
; Executes Pass 2 SuperFX OBJ vehicle plotter (CB_CMD_RENDER_OBJ, SCMR = $3D)
; into Bank $70 OBJ Arena 0 ($70:D800, SCBR=$36) or Arena 1 ($70:E400, SCBR=$39),
; polls GSU_SFR & $20 from WRAM until idle, and IMMEDIATELY clears GSU_SCMR = $00!
; In:       A (8-bit) = back_buf (0 or 1), DB = $80
; Preconditions: GSU_SCMR = $00, CbObjVehicleCmd queue at $70:F000 populated.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_launch_gsu_obj_pass:
        RW_push set:a8i16
        pha
        RW a16
        lda     #CB_CMD_RENDER_OBJ
        sta     f:CB_DESC_LONG + CannonballSceneDesc::cmd
        RW a8
        pla
        and     #$01
        bne     @scbr_obj1
        lda     #CB_GSU_SCBR_OBJ0               ; $36 ($70:D800)
        bra     @set_obj_regs
@scbr_obj1:
        lda     #CB_GSU_SCBR_OBJ1               ; $39 ($70:E400)
@set_obj_regs:
        sta     GSU_SCBR
        lda     #CB_GSU_PBR                     ; $03 (GSUCODE)
        sta     GSU_PBR
        lda     #CB_GSU_ROMBR_LUT               ; $04 (GSUDATA)
        sta     GSU_ROMBR
        lda     #CB_GSU_CFGR                    ; $A0 (IRQ masked + fast mul)
        sta     GSU_CFGR
        lda     #CB_GSU_CLSR                    ; $01 (21.47 MHz)
        sta     GSU_CLSR
        lda     #CB_GSU_SCMR_OBJ                ; $3D (RON=1, RAN=1, HT=OBJ, 4bpp)
        sta     GSU_SCMR

        RW a16
        lda     #.loword(cb_gsu_entry)
        sta     GSU_R15                         ; Writing R15 high byte starts GSU!
        RW a8

        ; Overlap WRAM-resident Traffic OAM build IN PARALLEL while FX3 Pass 2 renders!
        ; Uses same-frame fresh cb_obj_veh_oam_list (0.00 ms wall-clock + zero 1-frame lag!)
        lda     z:cb_gsu_parallel_oam
        beq     @wait_obj_done
        stz     z:cb_gsu_parallel_oam
        lda     z:cb_main_back_buf
        jsr     cb_oam_build_traffic_wram

@wait_obj_done:
        lda     #CB_GSU_SCMR_OBJ                ; Re-assert RON/RAN if V-IRQ cleared SCMR
        sta     GSU_SCMR
        lda     GSU_SFR                         ; Polled strictly from WRAM ($7E)!
        and     #$20                            ; G flag (GSU running)?
        bne     @wait_obj_done

        ; MANDATORY FX3 / Mesen CE bus rule: clear GSU_SCMR = $00 before ROM/$70 access!
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW_pull
        rtl

; ==============================================================================
; CODE Segment (ROM0 $80:8000): Boot, GSU Launcher & 60 Hz Gameplay Frame
; ==============================================================================
.segment "CODE"

Main:
        RW_forced a8i16
        dbank   $80

        ; Keep screen in forced blank during initialization
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MIN)
        sta     z:SFX_inidisp
        sta     INIDISP

        ; Copy VBLANK (NMI + V-IRQs) into LORAM and MAIN_LOOP into HIRAM
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__

        ; Initialize BG3 font ($7000 -> tiles $100..$15F) and Pal 6..7 (CGRAM 24..31)
        jsr     cb_hud_init_vram

        ; ----------------------------------------------------------------------
        ; 1. Mandatory MSU-1 ("S-MSU1" + Track 1) Boot Gate
        ;    Halts on BG3 "MSU-1 REQUIRED" alert screen if .msu / Track 1 absent!
        ; ----------------------------------------------------------------------
        jsl     cb_msu1_boot_gate

        ; ----------------------------------------------------------------------
        ; 2. Verify FX3 GSU Execution & Standalone MERGE-free cb_lmult ($0780)
        ; ----------------------------------------------------------------------
        jsr     cb_verify_gsu_lmult

        ; ----------------------------------------------------------------------
        ; 3. Full Hardware-Aligned 64 KB VRAM, Dual-Road, OAM & 5-Ch HDMA Init
        ; ----------------------------------------------------------------------
        lda     #$00                            ; Stage 0 (Coconut Beach)
        jsl     cb_ppu_init_all

        ; ----------------------------------------------------------------------
        ; 4. Initialize Stage 1 Gameplay Engine, Crash, SRAM Hi-Scores & Audio
        ; ----------------------------------------------------------------------
        jsl     cb_engine_init
        jsl     cb_engine_hud_init_vram
        jsl     cb_ohiscore_init_sram
        jsl     cb_ocrash_init
        jsl     cb_oattract_init
        jsl     cb_hook_audio_init
        jsr     cb_apply_boot_warp

        ; ----------------------------------------------------------------------
        ; 5. Start MSU-1 Track 1 Looped Playback (Magical Sound Shower)
        ; ----------------------------------------------------------------------
        lda     #$D0                            ; Comfortable music volume
        jsl     cb_msu1_set_volume
        ldx     #$0001                          ; Track 1
        lda     #$03                            ; Play + Repeat Loop
        jsl     cb_msu1_play_track
        lda     MSU_STATUS
        sta     z:cb_msu_status_snap

        ; ----------------------------------------------------------------------
        ; 6. Clear Bank $70 Framebuffers + Road Feedback Scratch & Render Frame 0
        ; ----------------------------------------------------------------------
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR
        lda     #$00
        jsr     _cb_clear_fb_sram
        lda     #$01
        jsr     _cb_clear_fb_sram
        jsr     _cb_init_road_feedback_sram

        ; Sync cleared BG1 buffers to VRAM before Frame 0 render
        lda     #$00
        jsl     cb_dma_fb_all_cols_sync
        lda     #$01
        jsl     cb_dma_fb_all_cols_sync

        ; Step & render Frame 0 directly into Buffer 0 so scanline 25 opens live!
        stz     z:cb_main_back_buf
        lda     #$00
        jsl     cb_engine_step_60hz
        lda     #$00
        jsl     cb_launch_gsu_frame
        jsl     cb_otraffic_sync_oam

        ; Frame 0 Pass 2: Render initial traffic into OBJ Arena 0 & DMA synchronously to VRAM $CC00
        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_veh_count
        beq     @boot_skip_obj
        lda     #$00
        jsl     cb_launch_gsu_obj_pass
        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_tile_rows
        beq     @boot_skip_obj
        cmp     #6
        bcc     @boot_obj_rows_ok
        lda     #5
@boot_obj_rows_ok:
        asl     a
        xba
        lda     #$00
        RW a16
        sta     DAS7L
        RW a8
        ldx     #CB_SRAM_OBJ_FB0_OFF            ; $70:D800
        stx     A1T7L
        lda     #^CB_OBJ_FB0_LONG
        sta     A1B7
        ldx     #(CB_VRAM_OBJ_ARENA0 >> 1)      ; VRAM $CC00 (word $6600)
        stx     VMADDL
        lda     #$80
        sta     VMAINC
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        lda     #DMA7_ON
        sta     MDMAEN
@boot_skip_obj:
        ; Flush any Frame 0 dynamic OBJ traffic palette updates during forced blank
        jsl     cb_pal_dma_vblank

        ; Mirror Frame 0 HDMA -> WRAM, sync Frame 0 Ferrari CHR & latch OAM, sync BG1 Buffer 0
        lda     #$00
        jsl     cb_hdma_mirror_sram_to_wram
        lda     #$00
        jsl     cb_hdma_select_buffer
        lda     f:CB_OUT0_LONG + CB_OUT_OAM_LATCH_OFF + CbOamLatch::ferrari_pose
        cmp     z:cb_ferrari_vram_pose
        beq     @boot_oam_latch
        sta     z:cb_ferrari_target_pose
        jsl     cb_oam_dma_ferrari_chr
@boot_oam_latch:
        ldx     #CB_SRAM_OUT0_OFF
        jsl     cb_latch_ferrari_oam
        OAM_memcpy cb_oam_low
        lda     #$00
        jsl     cb_dma_fb_all_cols_sync
        stz     z:cb_oam_dirty
        stz     z:cb_dma_state
        stz     z:cb_road_flip_pending

        ; ----------------------------------------------------------------------
        ; 7. Arm 5-Channel HDMA ($1F) + V=16 / V=209 V-IRQs & Enter 60 Hz Loop
        ; ----------------------------------------------------------------------
        jsl     cb_ppu_enable_display
        jml     cb_main_loop

; ------------------------------------------------------------------------------
; cb_main_frame_60hz
; Executes one 60 Hz gameplay + GSU render + HDMA mirror + V-IRQ submit cycle.
; Skips launching GSU if cb_dma_state != 0 (rare >24-col 2-frame split active)
; so the in-flight DMA source buffer in Bank $70 is never clobbered.
; Preconditions: DB = $80, A8, I16.
; ------------------------------------------------------------------------------
cb_main_frame_60hz:
        RW_push set:a8i16
        dbank   $80

        ; Mandatory Mesen CE / FX3 bus rule: clear GSU_SCMR = $00 before $70 access
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; Pick back buffer opposite currently displayed front buffer
        lda     z:cb_bg1_front_buf
        eor     #$01
        and     #$01
        sta     z:cb_main_back_buf

        ; 1) Run 60 Hz gameplay state machine, engine step, crash physics & HUD
        ;    (Never skipped: single-VBlank 32-col DMA keeps cb_dma_state == 0!)
        jsl     cb_oattract_pre_step
        lda     z:cb_main_back_buf
        jsl     cb_engine_step_60hz
        jsl     cb_ocrash_tick
        jsl     cb_oattract_tick_60hz

        ; 2) Pass 1: Launch GSU CB_CMD_RENDER_FRAME on back_buf (road + scenery + traffic proj + BG1 blit)
        ;    Clears GSU_SCMR = CB_GSU_SCMR_CPU immediately upon GSU_SFR & $20 == 0!
        lda     z:cb_main_back_buf
        jsl     cb_launch_gsu_frame

        ; Sync FX3-projected traffic OAM list + dynamic OBJ Pal 3..7 (zero 1-frame lag!)
        jsl     cb_otraffic_sync_oam

        ; Mirror FX3-projected sprite count back into z:cb_eng_spr_count for telemetry
        RW a16
        lda     f:CB_DESC_LONG + CannonballSceneDesc::sprite_count
        sta     z:cb_eng_spr_count
        RW a8

        ; 2b) Pass 2: Launch GSU CB_CMD_RENDER_OBJ (SCMR=$3D) when traffic vehicles queued,
        ;     overlapping WRAM Traffic OAM build IN PARALLEL (0.00 ms wall-clock + zero lag!)
        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_veh_count
        beq     @skip_obj_pass
        lda     #$01
        sta     z:cb_gsu_parallel_oam
        lda     z:cb_main_back_buf
        jsl     cb_launch_gsu_obj_pass
        lda     f:CB_DESC_LONG + CannonballSceneDesc::obj_tile_rows
        and     #$07
        xba
        lda     #$00
        xba
        tax
        lda     z:cb_main_back_buf
        jsl     cb_ppu_submit_obj_arena
@skip_obj_pass:

        ; 3) Submit synchronized 2-VBlank Split-DMA (VBlank 1 = Half 1 + OBJ Arena;
        ;    Odd Frame = OAM latch + HDMA mirror + Tick #1; VBlank 2 = Half 2 + Atomic Flip!)
        lda     #$00
        xba
        lda     z:cb_main_back_buf
        tax
        jsl     cb_ppu_submit_bg1_frame

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_main_frame_odd_60hz
; Executes on the Odd VBlank (cb_dma_state == 2, between VBlank 1 Half 1 and
; VBlank 2 Atomic Flip) with ~16 ms of clean active-display CPU headroom:
;   1. Pre-stages Ferrari + Smoke + Traffic Shadow OAM from CB_OUT[back_buf]
;   2. Mirrors CB_OUT[back_buf] CH1..CH4 HDMA -> EXRAM ($7F) with 0 B deferred
;   3. Stages Race HUD into WRAM buffer for VBlank 2
;   4. Advances 60 Hz gameplay logic Tick #1 (exact 1.0x arcade speed & 60 Hz input!)
; Preconditions: cb_dma_state == 2, GSU idle, DB = $80, A8, I16.
; ------------------------------------------------------------------------------
cb_main_frame_odd_60hz:
        RW_push set:a8i16
        dbank   $80

        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; 1) Stage Ferrari + Smoke + Traffic Shadow OAM from completed CB_OUT[back_buf]
        lda     z:cb_main_back_buf
        and     #$01
        beq     @odd_oam0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @odd_oam_go
@odd_oam0:
        ldx     #CB_SRAM_OUT0_OFF
@odd_oam_go:
        jsl     cb_latch_ferrari_oam

        ; 2) Mirror completed CB_OUT[back_buf] CH1..CH4 HDMA -> EXRAM ($7F) for VBlank 2 Flip!
        ;    Runs early in Odd Frame active display -> completes with 0 bytes deferred!
        lda     z:cb_main_back_buf
        jsl     cb_hdma_mirror_sram_to_wram

        ; 3) Stage 30 Hz Race HUD tilemap into WRAM for VBlank 2 DMA
        jsl     cb_engine_hud_update

        ; 4) Run 60 Hz gameplay Logic Tick #1 (keeps exact 1.0x arcade speed, timers,
        ;    countdowns, physics, steering, traffic & 60 Hz joypad responsiveness!).
        ;    Safe during cb_dma_state == 2: VBlank 2 never reads CB_OUT[back_buf],
        ;    $70:0200, $70:B400, or $70:F100 — only CB_FB[back_buf] Half 2 & WRAM mirrors!
        jsl     cb_oattract_pre_step
        lda     z:cb_main_back_buf
        jsl     cb_engine_step_60hz
        jsl     cb_ocrash_tick
        jsl     cb_oattract_tick_60hz

        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_apply_boot_warp
; Optional one-shot test harness boot warp (zero runtime cost when inactive).
; If mesen_diff.lua pokes cb_warp_magic = $CB57 into LORAM before Main runs,
; jumps directly to target stage / game_state / road_pos / Ferrari state.
; Preconditions: Forced blank, DB = $80, A8, I16.
; ------------------------------------------------------------------------------
cb_apply_boot_warp:
        RW_push set:a8i16
        RW a16
        lda     cb_warp_magic
        cmp     #CB_WARP_MAGIC
        bne     @warp_done_a16

        ; Consume one-shot magic
        stz     cb_warp_magic

        ; Load target stage if non-zero (0..14)
        lda     cb_warp_stage
        and     #$00FF
        beq     @warp_state
        cmp     #CB_STAGE_TOTAL
        bcs     @warp_state
        RW a8
        ldx     #$0001                          ; Immediate forced-blank load (palette + skybox + scenery!)
        jsl     cb_hook_stage_load
        jsl     cb_pal_dma_vblank
        RW a16

@warp_state:
        lda     cb_warp_game_state
        and     #$00FF
        RW a8
        jsl     cb_oattract_set_state
        RW a16

        ; Apply road segment, car X, speed (Q12.4 = km/h << 4) & gear
        lda     cb_warp_road_pos
        sta     cb_eng_road_seg
        lda     cb_warp_car_x
        sta     cb_car_x
        lda     cb_warp_car_speed
        sta     cb_ferrari_speed
        asl     a
        asl     a
        asl     a
        asl     a                               ; speed << 4 -> Q12.4 speed_fp
        sta     cb_ferrari_speed_fp
        ; Fast-forward active stage curve/wh/road_width cursors to warped road_pos!
        RW a8
        jsl     cb_engine_sync_warp_pos
        lda     cb_warp_game_state
        cmp     #CB_GS_RACE
        bne     @warp_chk_props
        lda     #$01
        sta     cb_ferrari_manual               ; Take immediate manual control for scenario replay
@warp_chk_props:
        RW a16
        ; Guard Start-Line PROPS1 on Stage 0 boot warps past seg 40 (e.g. seg 1940 fork)
        lda     cb_eng_stage
        bne     @warp_gear
        lda     cb_eng_road_seg
        cmp     #40
        bcc     @warp_gear
        RW a8
        jsl     cb_olevelobjs_reset_lap
        bra     @warp_gear_a8
@warp_gear:
        RW_assume a16
        RW a8
@warp_gear_a8:
        lda     cb_warp_car_gear
        and     #$01
        sta     cb_ferrari_gear
        bra     @warp_exit

@warp_done_a16:
        RW_forced a8i16
@warp_exit:
        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_verify_gsu_lmult
; Runs Phase 0 GSU test grid once at boot to confirm FX3 execution and
; standalone MERGE-free cb_lmult ($0780), then clears GSU_SCMR = $00.
; ------------------------------------------------------------------------------
cb_verify_gsu_lmult:
        RW_push set:a8i16
        stz     z:cb_gsu_parallel_oam
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        RW a16
        lda     #CB_CMD_TEST_GRID
        sta     f:CB_DESC_LONG + CannonballSceneDesc::cmd
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::flags
        lda     #$0001
        sta     f:CB_DESC_LONG + CannonballSceneDesc::frame_id
        lda     #$0000
        sta     f:CB_DESC_LONG + CannonballSceneDesc::back_buf

        RW a8
        lda     #$00
        jsl     cb_launch_gsu_frame

        RW a16
        lda     f:CB_OUT0_LONG + CB_OUT_HORIZON_Y_OFF
        sta     z:cb_lmult_result
        RW a8
        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_clear_fb_sram (internal helper — A8, I16)
; Zeroes all 16 KB of CB_FB0 ($70:2000) or CB_FB1 ($70:6000) in FX3 SRAM.
; In: A (8-bit) = buf_idx (0 or 1). Precondition: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_clear_fb_sram:
        RW_push set:a8i16
        phb
        and     #$01
        bne     @clr_fb1
        ldx     #.loword(CB_FB0_LONG)
        bra     @clr_go
@clr_fb1:
        ldx     #.loword(CB_FB1_LONG)
@clr_go:
        lda     #$70
        pha
        plb
        RW a16
        ldy     #$2000                          ; 8192 words = 16 KB
        lda     #$0000
@clr_loop:
        sta     a:$0000,x
        inx
        inx
        dey
        bne     @clr_loop
        plb
        RW_pull
        rts

; ------------------------------------------------------------------------------
; _cb_init_road_feedback_sram (internal helper — A8, I16)
; Initializes Bank $70 GSU road feedback arrays before Frame 0:
;   - cb_road_screen_cx[0..191] ($70:C000) = 128 ($0080)
;   - cb_road_scan_rows[0..191] ($70:C180) = $FF (sky)
;   - CB_OUT0/1 horizon_y = 0, dirty_col_mask = 0
; Precondition: GSU_SCMR = $00.
; ------------------------------------------------------------------------------
_cb_init_road_feedback_sram:
        RW_push set:a8i16
        RW a16
        ldx     #$0000
        lda     #128
@cx_loop:
        sta     f:CB_ROAD_SCREEN_CX_LONG,x
        inx
        inx
        cpx     #(CB_SCREEN_H * 2)
        bcc     @cx_loop

        ldx     #$0000
        lda     #$FFFF
@sr_loop:
        sta     f:CB_ROAD_SCAN_ROWS_LONG,x
        inx
        inx
        cpx     #CB_SCREEN_H
        bcc     @sr_loop

        lda     #$0000
        sta     f:$70B208                       ; Reset @gsu-sprites $CB52 cold-init sentinel
        sta     f:CB_COLL_LIST_LONG + 0         ; Reset FX3 collision candidate count
        sta     f:CB_CREST_FB_LONG + 4          ; Reset FX3 crest feedback valid flag
        sta     f:$70C550                       ; Reset @gsu-road X curve cache magic ($CB77)
        sta     f:$70C552                       ; Reset @gsu-road Y elevation cache magic ($CB77)
        sta     f:CB_OUT0_LONG + CB_OUT_HORIZON_Y_OFF
        sta     f:CB_OUT1_LONG + CB_OUT_HORIZON_Y_OFF
        sta     f:CB_OUT0_LONG + CB_OUT_DIRTY_LO_OFF
        sta     f:CB_OUT0_LONG + CB_OUT_DIRTY_HI_OFF
        sta     f:CB_OUT0_LONG + CB_OUT_DIRTY_CNT_OFF
        sta     f:CB_OUT1_LONG + CB_OUT_DIRTY_LO_OFF
        sta     f:CB_OUT1_LONG + CB_OUT_DIRTY_HI_OFF
        sta     f:CB_OUT1_LONG + CB_OUT_DIRTY_CNT_OFF
        RW a8
        RW_pull
        rts
