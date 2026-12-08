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
.import cb_gsu_entry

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
.export cb_lmult_result, cb_msu_status_snap, cb_main_back_buf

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
        jsl     cb_main_frame_60hz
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
        lda     GSU_SFR                         ; Polled strictly from WRAM ($7E)!
        and     #$20                            ; G flag (GSU running)?
        bne     @wait_gsu_done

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

        ; Step & render Frame 0 directly into Buffer 0 so scanline 17 opens live!
        stz     z:cb_main_back_buf
        lda     #$00
        jsl     cb_engine_step_60hz
        lda     #$00
        jsl     cb_launch_gsu_frame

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

        ; Guard against clobbering active 2-frame BG1 split DMA source buffer!
        lda     z:cb_dma_state
        bne     @skip_frame_for_split

        ; Mandatory Mesen CE / FX3 bus rule: clear GSU_SCMR = $00 before $70 access
        lda     #CB_GSU_SCMR_CPU
        sta     GSU_SCMR

        ; Pick back buffer opposite currently displayed front buffer
        lda     z:cb_bg1_front_buf
        eor     #$01
        and     #$01
        sta     z:cb_main_back_buf

        ; 1) Run 60 Hz gameplay state machine, engine step, crash physics & HUD
        jsl     cb_oattract_pre_step
        lda     z:cb_main_back_buf
        jsl     cb_engine_step_60hz
        jsl     cb_ocrash_tick
        jsl     cb_oattract_tick_60hz

        ; 2) Launch GSU CB_CMD_RENDER_FRAME on back_buf and wait for completion
        ;    (clears GSU_SCMR = CB_GSU_SCMR_CPU immediately upon GSU_SFR & $20 == 0!)
        lda     z:cb_main_back_buf
        jsl     cb_launch_gsu_frame

        ; 3) Pre-stage Ferrari + Smoke Shadow OAM in active display BEFORE DMA6 mirror
        ;    (100% interruptible by V=16 cb_virq_display, while cb_dma_state==0 & SCMR==0!)
        lda     z:cb_main_back_buf
        and     #$01
        beq     @latch_out0
        ldx     #CB_SRAM_OUT1_OFF
        bra     @do_latch_oam
@latch_out0:
        ldx     #CB_SRAM_OUT0_OFF
@do_latch_oam:
        jsl     cb_latch_ferrari_oam

        ; 4) Mirror GSU-generated CB_OUT[back_buf] CH1..CH4 HDMA -> EXRAM ($7F) via DMA6
        ;    (Runs strictly after V=16 and well before V=208 -> never delays either V-IRQ!)
        lda     z:cb_main_back_buf
        jsl     cb_hdma_mirror_sram_to_wram

        ; 5) Submit synchronized BG1 + Road HDMA + Ferrari OAM flip for V=209 IRQ
        lda     #$00
        xba
        lda     z:cb_main_back_buf
        tax
        jsl     cb_ppu_submit_bg1_frame

@skip_frame_for_split:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_verify_gsu_lmult
; Runs Phase 0 GSU test grid once at boot to confirm FX3 execution and
; standalone MERGE-free cb_lmult ($0780), then clears GSU_SCMR = $00.
; ------------------------------------------------------------------------------
cb_verify_gsu_lmult:
        RW_push set:a8i16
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
