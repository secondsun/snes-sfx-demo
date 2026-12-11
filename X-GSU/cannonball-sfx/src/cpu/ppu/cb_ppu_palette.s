; ==============================================================================
; cb_ppu_palette.s — Stage Palette Loader & 5-Bit RGB555 Stage-Fork Cross-Fader
;
; Manages CGRAM:
;   - CGRAM   1..15 : BG1 Pal 0 (unified 15-color stage sprite palette)
;   - CGRAM  16..23 : BG3 Pal 4 & 5 (Road 1 light/dark, RGB-matched to Road 0)
;   - CGRAM  24..31 : NEVER modified here (BG3 Pal 6 HUD & Pal 7 Alert)
;   - CGRAM  32..127: BG2 Pal 2..7 (Road 0 light/dark + stage skybox)
;   - CGRAM 128..255: OBJ Pal 0..7 (loaded from cb_oam_pals at init)
;   - CH3 Backdrop  : 8-word stage sky/ground colors cross-faded in lockstep
; ==============================================================================

.include "cb_ppu_defs.i"

.ifdef CB_HAS_GEN_ASSETS
.include "cb_assets.i"
.endif

; Export new Workstream 2 runtime palette APIs alongside existing cb_ppu_defs.i globals
.exportzp cb_pal_obj_dirty, cb_pal_cur_scene
.export cb_pal_cur_obj
.export cb_pal_set_bg1_scene
.export cb_pal_set_ferrari_brake
.export cb_pal_set_obj_vehicle_pal

CB_PAL_BLOCK_BYTES      = 256           ; 32 (BG1) + 16 (BG3 R1) + 192 (BG2) + 16 (Backdrop)
CB_PAL_BLOCK_COLORS     = 128
CB_PAL_SLICE_COUNT      = 4             ; 4 time-sliced chunks per alpha step (locked 60 FPS)
CB_PAL_SLICE_BYTES      = 64            ; 32 BGR555 colors (64 B) blended per frame
CB_PAL_FADE_MAX         = 32            ; 5-bit lerp denominator (>> 5)
CB_PAL_OBJ_BYTES        = 256           ; 8 x 16 BGR555 words (OBJ Pal 0..7 -> CGRAM 128..255)
CB_PAL_BG1_ACCENT_OFF   = 18            ; Byte offset of CGRAM slot 9 inside cb_pal_cur_bg1 (9 * 2)
CB_PAL_BG1_ACCENT_WORDS = 7             ; 7 per-scene accent slots (CGRAM 9..15)
CB_PAL_FERRARI_BRAKE_OFF = 22           ; Byte offset of slot 11 inside OBJ Pal 0 (11 * 2)

.ifndef CB_OBJ_VEH_PAL_COUNT
; Clean fallback tables when assembled standalone without regenerated gen/cb_assets.i
CB_OBJ_VEH_PAL_COUNT    = 1
.segment "RODATA"
cb_stage_bg1_scene_accents:
        .res (CB_STAGE_COUNT * 4 * 14), $00
cb_ferrari_brake_cols:
        .word $0010, $0001, $001E, $0001
cb_obj_vehicle_pals:
        .res 32, $00
.endif

; ==============================================================================
; ZEROPAGE State
; ==============================================================================
.segment "ZEROPAGE": zeropage
cb_pal_dirty:           .res 1          ; Non-zero -> V-IRQ DMAs BG1/BG3/BG2 shadow to CGRAM
cb_pal_obj_dirty:       .res 1          ; Non-zero -> V-IRQ DMAs OBJ Pal 0..7 shadow to CGRAM 128..255
cb_pal_cur_stage:       .res 1          ; Current stage ID (0..14)
cb_pal_cur_scene:       .res 1          ; Current stage scene accent ID (0..3)
cb_pal_fade_active:     .res 1          ; Non-zero while stage-fork cross-fade is running
cb_pal_fade_alpha:      .res 1          ; Current blend weight (0..32)
cb_pal_fade_div:        .res 1          ; Frame divider reload (frames per alpha step, >= 1)
cb_pal_fade_cnt:        .res 1          ; Frame divider countdown

; Dedicated main-loop scratch for palette loading / cross-fading (never touched by IRQ)
cb_pal_tmp_src:         .res 2
cb_pal_tmp_dst:         .res 2
cb_pal_tmp_out:         .res 2
cb_pal_tmp_idx:         .res 2
cb_pal_tmp_ptr:         .res 2

; ==============================================================================
; LORAM Shadow Buffers (Contiguous 256 B per snapshot: 128 BGR555 words)
; ==============================================================================
.segment "LORAM"

cb_pal_cur:
cb_pal_cur_bg1:         .res CB_BG1_PAL_STRIDE          ; +000..+031: CGRAM 0..15
cb_pal_cur_bg3_r1:      .res CB_BG3_ROAD1_PAL_STRIDE    ; +032..+047: CGRAM 16..23
cb_pal_cur_bg2:         .res CB_BG2_PAL_STRIDE          ; +048..+239: CGRAM 32..127
cb_backdrop_cur:        .res CB_BACKDROP_STRIDE         ; +240..+255: CH3 sky/ground cols

cb_pal_src:             .res CB_PAL_BLOCK_BYTES
cb_pal_dst:             .res CB_PAL_BLOCK_BYTES
cb_pal_cur_obj:         .res CB_PAL_OBJ_BYTES           ; OBJ Pal 0..7 shadow (CGRAM 128..255)
cb_pal_fade_slice:      .res 1                          ; Current 32-color time-slice index (0..3)
cb_pal_fade_step:       .res 1                          ; Alpha increment per completed 4-slice sweep

; ==============================================================================
; CODE
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; _cb_pal_copy_stage_into (internal helper)
; Copies stage's BG1, BG3 Road 1, BG2, and Backdrop palettes into a 256 B LORAM
; shadow snapshot (cb_pal_cur or cb_pal_dst).
; In:       A (8-bit)  = stage_id (0..14; clamped if >= 15)
;           Y (16-bit) = destination address in Bank $00 LORAM
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
_cb_pal_copy_stage_into:
        RW_push set:a8i16
        cmp     #CB_STAGE_COUNT
        bcc     @stage_ok
        lda     #$00
@stage_ok:
        sty     z:cb_pal_tmp_ptr        ; Save LORAM dest base

        ; 1) BG1 palette: stage * 32 -> dest + 0 (32 bytes = 16 words)
        RW a16
        and     #$00FF
        pha                             ; Keep stage_id (16-bit) on stack (1,s)
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a                       ; stage * 32
        tax
        ldy     z:cb_pal_tmp_ptr
        lda     #16
        sta     z:cb_pal_tmp_idx
@bg1_loop:
        lda     f:cb_stage_bg1_pals,x
        sta     a:$0000,y
        inx
        inx
        iny
        iny
        dec     z:cb_pal_tmp_idx
        bne     @bg1_loop

        ; 2) BG3 Road 1 palettes: stage * 16 -> dest + 32 (16 bytes = 8 words)
        lda     1,s                     ; stage_id
        asl     a
        asl     a
        asl     a
        asl     a                       ; stage * 16
        tax
        lda     #8
        sta     z:cb_pal_tmp_idx
@bg3_loop:
        lda     f:cb_stage_bg3_road1_pals,x
        sta     a:$0000,y
        inx
        inx
        iny
        iny
        dec     z:cb_pal_tmp_idx
        bne     @bg3_loop

        ; 3) BG2 palettes: stage * 192 = (stage << 6) + (stage << 7) -> dest + 48 (192 B = 96 words)
        lda     1,s                     ; stage_id
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a                       ; stage * 64
        sta     z:cb_pal_tmp_src
        asl     a                       ; stage * 128
        clc
        adc     z:cb_pal_tmp_src        ; stage * 192
        tax
        lda     #96
        sta     z:cb_pal_tmp_idx
@bg2_loop:
        lda     f:cb_stage_bg2_pals,x
        sta     a:$0000,y
        inx
        inx
        iny
        iny
        dec     z:cb_pal_tmp_idx
        bne     @bg2_loop

        ; 4) CH3 Backdrop colors: stage * 16 -> dest + 240 (16 bytes = 8 words)
        pla                             ; Pop stage_id
        asl     a
        asl     a
        asl     a
        asl     a                       ; stage * 16
        tax
        lda     #8
        sta     z:cb_pal_tmp_idx
@bd_loop:
        lda     f:cb_stage_backdrop_cols,x
        sta     a:$0000,y
        inx
        inx
        iny
        iny
        dec     z:cb_pal_tmp_idx
        bne     @bd_loop

        RW_pull
        rts

; ------------------------------------------------------------------------------
; cb_pal_load_stage_immediate
; Loads a stage's BG1, BG3 Road 1, BG2, and CH3 backdrop palettes immediately
; into cb_pal_cur, cancels any running cross-fade, and flags cb_pal_dirty = 1.
; In:       A (8-bit) = stage_id (0..14)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_load_stage_immediate:
        RW_push set:a8i16
        cmp     #CB_STAGE_COUNT
        bcc     @ok
        lda     #$00
@ok:
        sta     z:cb_pal_cur_stage
        stz     z:cb_pal_cur_scene
        stz     z:cb_pal_fade_active
        stz     z:cb_pal_fade_alpha
        stz     a:cb_pal_fade_slice

        ldy     #.loword(cb_pal_cur)
        jsr     _cb_pal_copy_stage_into

        lda     #$01
        sta     z:cb_pal_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_upload_all_now
; Initializes cb_pal_cur_obj shadow buffer from cb_oam_pals and synchronously
; DMAs cb_pal_cur (CGRAM 1..23 & 32..127) AND cb_pal_cur_obj (CGRAM 128..255)
; during forced blank at boot. Never touches CGRAM 24..31.
; Preconditions: Forced blank (INIDISP = $80), DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_upload_all_now:
        RW_push set:a8i16
        ; Populate LORAM OBJ palette shadow from ROM cb_oam_pals (256 B = 128 words)
        RW a16
        ldx     #$0000
@copy_obj_boot:
        lda     f:cb_oam_pals,x
        sta     a:cb_pal_cur_obj,x
        inx
        inx
        cpx     #CB_PAL_OBJ_BYTES
        bcc     @copy_obj_boot

        RW a8
        lda     #$01
        sta     z:cb_pal_obj_dirty
        jsl     cb_pal_dma_vblank
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_set_bg1_scene
; Swaps ONLY the 7 BG1 scene-accent colors (CGRAM slots 9..15) for (stage, scene)
; while leaving the 8 pinned stage base colors (CGRAM slots 1..8) untouched!
; In:       A (8-bit)  = stage_id (0..14; clamped to 0 if >= 15)
;           X (16-bit) = scene_id (0..3; masked & 3)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_set_bg1_scene:
        RW_push set:a8i16
        cmp     #CB_STAGE_COUNT
        bcc     @st_ok
        lda     #$00
@st_ok:
        sta     z:cb_pal_cur_stage
        txa
        and     #$03
        sta     z:cb_pal_cur_scene

        ; Compute flat scene index = (stage_id * 4) + scene_id (0..59)
        ; Byte offset = index * 14 = (index << 4) - (index << 1)
        RW a16
        lda     z:cb_pal_cur_stage
        and     #$00FF
        asl     a
        asl     a
        sta     z:cb_pal_tmp_src
        lda     z:cb_pal_cur_scene
        and     #$0003
        ora     z:cb_pal_tmp_src        ; A = index (0..59)
        asl     a                       ; index * 2
        sta     z:cb_pal_tmp_src
        asl     a                       ; index * 4
        asl     a                       ; index * 8
        asl     a                       ; index * 16
        sec
        sbc     z:cb_pal_tmp_src        ; index * 14
        tax

        ldy     #$0000
@accent_loop:
        lda     f:cb_stage_bg1_scene_accents,x
        sta     a:cb_pal_cur_bg1 + CB_PAL_BG1_ACCENT_OFF,y
        inx
        inx
        iny
        iny
        cpy     #(CB_PAL_BG1_ACCENT_WORDS * 2)
        bcc     @accent_loop

        RW a8
        lda     #$01
        sta     z:cb_pal_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_set_ferrari_brake
; Toggles the 2 Ferrari brake-lamp BGR555 words (slots 11 & 12) in-place inside
; OBJ Pal 0 (CGRAM 139..140) without consuming a second OAM palette slot.
; In:       A (8-bit) = 0 (brake OFF) or non-zero (brake ON)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_pal_set_ferrari_brake:
        RW_push set:a8i16
        ldx     #$0000                  ; Normal words at cb_ferrari_brake_cols + 0/+2
        cmp     #$00
        beq     @brake_off
        ldx     #$0004                  ; Brake-lit words at cb_ferrari_brake_cols + 4/+6
@brake_off:
        RW a16
        lda     f:cb_ferrari_brake_cols+0,x
        sta     a:cb_pal_cur_obj + CB_PAL_FERRARI_BRAKE_OFF + 0
        lda     f:cb_ferrari_brake_cols+2,x
        sta     a:cb_pal_cur_obj + CB_PAL_FERRARI_BRAKE_OFF + 2

        RW a8
        lda     #$01
        sta     z:cb_pal_obj_dirty
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_set_obj_vehicle_pal
; Stages an exact 15-color unquantized arcade traffic vehicle palette from
; cb_obj_vehicle_pals into dynamic OBJ Pal slot 3..7 (CGRAM 176..255).
; In:       A (8-bit)  = OAM pal slot (3..7; ignored if outside 3..7)
;           X (16-bit) = traffic palette index (0..CB_OBJ_VEH_PAL_COUNT-1)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_set_obj_vehicle_pal:
        RW_push set:a8i16
        cmp     #CB_OAM_PAL_VEH_BASE    ; Must be >= 3 (protect Ferrari/Pass/Smoke 0..2)
        bcc     @veh_exit
        cmp     #$08                    ; Must be <= 7
        bcs     @veh_exit

        ; Compute dest offset in cb_pal_cur_obj = slot * 32
        RW a16
        and     #$0007
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        tay                             ; Y = dst offset in cb_pal_cur_obj (96..224)

        ; Clamp traffic palette index X to [0..CB_OBJ_VEH_PAL_COUNT-1]
        txa
        cmp     #CB_OBJ_VEH_PAL_COUNT
        bcc     @vpal_ok
        lda     #$0000
@vpal_ok:
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a                       ; src offset = pal_idx * 32
        tax

        lda     #16
        sta     z:cb_pal_tmp_idx
@veh_copy_loop:
        lda     f:cb_obj_vehicle_pals,x
        sta     a:cb_pal_cur_obj,y
        inx
        inx
        iny
        iny
        dec     z:cb_pal_tmp_idx
        bne     @veh_copy_loop

        RW a8
        lda     #$01
        sta     z:cb_pal_obj_dirty
@veh_exit:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_start_crossfade
; Starts a smooth time-sliced per-channel RGB555 cross-fade from current palettes
; to dst_stage_id (4 x 32-color slices = 64 B/frame for locked 60.0 FPS).
; In:       A (8-bit) = dst_stage_id (0..14)
;           X (16-bit) = frames_per_step (1 = ~32-frame fade, 2 = ~64-frame fade)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_start_crossfade:
        RW_push set:a8i16
        cmp     #CB_STAGE_COUNT
        bcc     @stage_ok
        lda     #$00
@stage_ok:
        sta     z:cb_pal_cur_stage
        pha                             ; Save dst_stage_id

        ; Map caller frames_per_step onto 4-slice time-sliced cadence:
        ;   X <= 1 -> step=4, div=1 (8 x 4 slices = ~32 frames)
        ;   X == 2 -> step=2, div=1 (16 x 4 slices = ~64 frames)
        ;   X == 3 -> step=1, div=1 (32 x 4 slices = ~128 frames)
        ;   X >= 4 -> step=1, div=X>>2 (32 x 4 slices x div)
        txa
        cmp     #$02
        bcc     @fast_32f
        beq     @med_64f
        cmp     #$04
        bcc     @slow_div1
        lsr     a
        lsr     a                       ; div = X >> 2 (>= 1)
        sta     z:cb_pal_fade_div
        lda     #$01
        bra     @store_step
@fast_32f:
        lda     #$01
        sta     z:cb_pal_fade_div
        lda     #$04
        bra     @store_step
@med_64f:
        lda     #$01
        sta     z:cb_pal_fade_div
        lda     #$02
        bra     @store_step
@slow_div1:
        lda     #$01
        sta     z:cb_pal_fade_div
@store_step:
        sta     a:cb_pal_fade_step
        sta     z:cb_pal_fade_alpha     ; Start at first non-zero alpha step
        lda     #$01
        sta     z:cb_pal_fade_cnt       ; Blend slice 0 on next cb_pal_tick_crossfade
        stz     a:cb_pal_fade_slice

        ; Snapshot current palettes: cb_pal_cur -> cb_pal_src (256 B)
        RW a16
        ldx     #$0000
@snap_loop:
        lda     a:cb_pal_cur,x
        sta     a:cb_pal_src,x
        inx
        inx
        cpx     #CB_PAL_BLOCK_BYTES
        bcc     @snap_loop

        RW a8
        pla                             ; Restore dst_stage_id
        ldy     #.loword(cb_pal_dst)
        jsr     _cb_pal_copy_stage_into

        lda     #$01
        sta     z:cb_pal_fade_active
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_pal_tick_crossfade
; Advances active stage-fork cross-fade by 1 frame (call once per 60 Hz frame).
; Time-slices the 128-color blend into 4 x 32-color slices (64 B/frame,
; ~0.35 ms/frame on 65816 FastROM), advancing alpha and flagging cb_pal_dirty = 1
; atomically once all 4 slices complete, with exact cb_pal_dst -> cb_pal_cur
; snap at alpha == 32.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_pal_tick_crossfade:
        RW_push set:a8i16
        lda     z:cb_pal_fade_active
        bne     @running
        brl     @tick_exit

@running:
        dec     z:cb_pal_fade_cnt
        beq     @step_slice
        brl     @tick_exit

@step_slice:
        lda     z:cb_pal_fade_div
        sta     z:cb_pal_fade_cnt

        lda     z:cb_pal_fade_alpha
        cmp     #CB_PAL_FADE_MAX
        bcc     @do_slice

        ; Reached alpha == 32: exact copy cb_pal_dst -> cb_pal_cur & finish
        RW a16
        ldx     #$0000
@final_loop:
        lda     a:cb_pal_dst,x
        sta     a:cb_pal_cur,x
        inx
        inx
        cpx     #CB_PAL_BLOCK_BYTES
        bcc     @final_loop
        RW a8
        stz     z:cb_pal_fade_active
        stz     a:cb_pal_fade_slice
        lda     #$01
        sta     z:cb_pal_dirty
        brl     @tick_exit

@do_slice:
        ; Blend one 32-color slice (64 B): X = slice * 64 .. (slice + 1) * 64 - 2
        RW a16
        lda     a:cb_pal_fade_slice
        and     #$0003
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a                       ; slice * 64 (0, 64, 128, 192)
        tax
        clc
        adc     #CB_PAL_SLICE_BYTES     ; slice end offset (64, 128, 192, 256)
        sta     z:cb_pal_tmp_ptr

@color_loop:
        lda     a:cb_pal_src,x
        cmp     a:cb_pal_dst,x
        bne     @need_lerp
        sta     a:cb_pal_cur,x          ; Fast path: identical colors skip multiply!
        brl     @next_color

@need_lerp:
        sta     z:cb_pal_tmp_src
        lda     a:cb_pal_dst,x
        sta     z:cb_pal_tmp_dst

        ; --- Red channel (bits 4..0) ---
        lda     z:cb_pal_tmp_dst
        and     #$001F
        tay
        lda     z:cb_pal_tmp_src
        and     #$001F
        RW a8
        jsr     _cb_lerp_5bit_safe
        RW a16
        and     #$001F
        sta     z:cb_pal_tmp_out

        ; --- Green channel (bits 9..5) ---
        lda     z:cb_pal_tmp_dst
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        and     #$001F
        tay
        lda     z:cb_pal_tmp_src
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        and     #$001F
        RW a8
        jsr     _cb_lerp_5bit_safe
        RW a16
        and     #$001F
        asl     a
        asl     a
        asl     a
        asl     a
        asl     a
        ora     z:cb_pal_tmp_out
        sta     z:cb_pal_tmp_out

        ; --- Blue channel (bits 14..10) ---
        lda     z:cb_pal_tmp_dst
        xba                             ; High byte -> low byte (bits 14..10 now at bits 6..2)
        lsr     a
        lsr     a
        and     #$001F
        tay
        lda     z:cb_pal_tmp_src
        xba
        lsr     a
        lsr     a
        and     #$001F
        RW a8
        jsr     _cb_lerp_5bit_safe
        RW a16
        and     #$001F
        asl     a
        asl     a
        xba                             ; Shift into bits 14..10
        ora     z:cb_pal_tmp_out
        sta     a:cb_pal_cur,x

@next_color:
        inx
        inx
        cpx     z:cb_pal_tmp_ptr
        bcc     @color_loop

        ; Advance slice counter (0..3); commit dirty + advance alpha once all 4 slices complete
        RW a8
        lda     a:cb_pal_fade_slice
        inc     a
        cmp     #CB_PAL_SLICE_COUNT
        bcc     @store_slice

        stz     a:cb_pal_fade_slice
        lda     #$01
        sta     z:cb_pal_dirty
        lda     z:cb_pal_fade_alpha
        clc
        adc     a:cb_pal_fade_step
        sta     z:cb_pal_fade_alpha
        bra     @tick_exit

@store_slice:
        sta     a:cb_pal_fade_slice
@tick_exit:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; _cb_lerp_5bit_safe (A8, I16; preserves X)
; In:  A = src (0..31), Y = dst (0..31), z:cb_pal_fade_alpha = alpha (1..31)
; Out: A = src + (((dst - src) * alpha) >> 5)
; ------------------------------------------------------------------------------
_cb_lerp_5bit_safe:
        sty     z:cb_pal_tmp_idx        ; lo = dst
        sta     z:cb_pal_tmp_idx+1      ; hi = src
        cmp     z:cb_pal_tmp_idx
        beq     @same_val
        bcc     @up_dir

        ; Downward: src > dst
        sec
        sbc     z:cb_pal_tmp_idx        ; src - dst
        sta     WRMPYA
        lda     z:cb_pal_fade_alpha
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        RW a8
        sta     z:cb_pal_tmp_idx
        lda     z:cb_pal_tmp_idx+1      ; src
        sec
        sbc     z:cb_pal_tmp_idx
        rts

@up_dir:
        ; Upward: dst > src
        lda     z:cb_pal_tmp_idx
        sec
        sbc     z:cb_pal_tmp_idx+1      ; dst - src
        sta     WRMPYA
        lda     z:cb_pal_fade_alpha
        sta     WRMPYB
        nop
        nop
        nop
        nop
        RW a16
        lda     RDMPYL
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        lsr     a
        RW a8
        clc
        adc     z:cb_pal_tmp_idx+1      ; src + delta
        rts

@same_val:
        rts

; ==============================================================================
; VBLANK Segment (LORAM Fast Routine — Invoked from V=209 V-IRQ)
; ==============================================================================
.segment "VBLANK"

; ------------------------------------------------------------------------------
; cb_pal_dma_vblank
; DMAs dirty shadow palettes to CGRAM using DMA Channel 7 during forced blank:
;   - Block 1 (cb_pal_dirty):     CGRAM   1..23  ( 46 B: BG1 Pal 0 + BG3 Road 1)
;   - Block 2 (cb_pal_dirty):     CGRAM  32..127 (192 B: BG2 Pal 2..7)
;   - Block 3 (cb_pal_obj_dirty): CGRAM 128..255 (256 B: OBJ Pal 0..7 shadow)
; NEVER touches CGRAM 0 (CH3 HDMA) or CGRAM 24..31 (BG3 HUD / Alert).
; Safe to call from V-IRQ (does NOT touch ZPAD).
; Preconditions: Forced blank (INIDISP = $80), HDMAEN = $00, DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_pal_dma_vblank:
        RW_push set:a8i16
        lda     z:cb_pal_dirty
        ora     z:cb_pal_obj_dirty
        beq     @done

        ; Common DMA7 setup: A->B increment, Mode 0 (1-byte write to CGDATA), Bank $00
        lda     #DMA_TRANS_1
        sta     DMAP7
        lda     #<CGDATA
        sta     BBAD7
        lda     #$00
        sta     A1B7

        lda     z:cb_pal_dirty
        beq     @check_obj

        ; Block 1: CGRAM 1..23 (46 bytes from cb_pal_cur_bg1 + 2)
        lda     #(CB_CGRAM_BG1_PAL + 1)
        sta     CGADD
        ldx     #.loword(cb_pal_cur_bg1 + 2)
        stx     A1T7L
        ldx     #((CB_BG1_PAL_STRIDE - 2) + CB_BG3_ROAD1_PAL_STRIDE)
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN

        ; Block 2: CGRAM 32..127 (192 bytes from cb_pal_cur_bg2)
        lda     #CB_CGRAM_BG2_BASE
        sta     CGADD
        ldx     #.loword(cb_pal_cur_bg2)
        stx     A1T7L
        ldx     #CB_BG2_PAL_STRIDE
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN

        stz     z:cb_pal_dirty

@check_obj:
        lda     z:cb_pal_obj_dirty
        beq     @done

        ; Block 3: CGRAM 128..255 (256 bytes from cb_pal_cur_obj)
        lda     #CB_CGRAM_OBJ_BASE
        sta     CGADD
        ldx     #.loword(cb_pal_cur_obj)
        stx     A1T7L
        ldx     #CB_PAL_OBJ_BYTES
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN

        stz     z:cb_pal_obj_dirty
@done:
        RW_pull
        rtl
