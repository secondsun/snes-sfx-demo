; ==============================================================================
; cb_stages_table.s — 15-Stage OutRun Rev B Progression, Branching & Skybox Swap
;
; Implements:
;   - 15-stage master descriptor table (Stages 0..14, lookup $00..$24, Levels 0..4)
;   - Branching A/B/C/D/E checkpoint forks based on player car_x (<0 Left, >=0 Right)
;   - All 5 Goal Endings (Stages 10..14 -> Goal IDs 0..4: E, D, C, B, A)
;   - Smooth 64-frame palette crossfades via cb_pal_start_crossfade
;   - Glitch-free dynamic BG2 skybox reload via vertical-swap (0 -> -64 -> 0) +
;     chunked 512 B VBlank-window DMA (zero VRAM writes during active display!)
;   - Public 65816 jsl API for @gameplay-flow (main.s) and @verifier:
;       cb_stage_load, cb_stage_fork_check, cb_stage_is_goal,
;       cb_stage_get_info, cb_stage_poll_event
; ==============================================================================

.include "cb_engine_defs.i"

; ------------------------------------------------------------------------------
; cb_stage_desc_tbl: 15-Stage OutRun Rev B Pyramid Descriptor Table
; Splines live in ROM5..ROM9 (gen/cb_assets_rom.s); curve & width/height tables
; live in ROM10 ($8A). Goal IDs follow OutRun Rev B end_seq = 4 - (lookup & 7)
; (0=Goal A [4 Left], 1=Goal B, 2=Goal C, 3=Goal D, 4=Goal E [4 Right]).
; ------------------------------------------------------------------------------
.import cb_track_spline_00, cb_track_curve_00, cb_track_wh_00
.import cb_track_spline_01, cb_track_curve_01, cb_track_wh_01
.import cb_track_spline_02, cb_track_curve_02, cb_track_wh_02
.import cb_track_spline_03, cb_track_curve_03, cb_track_wh_03
.import cb_track_spline_04, cb_track_curve_04, cb_track_wh_04
.import cb_track_spline_05, cb_track_curve_05, cb_track_wh_05
.import cb_track_spline_06, cb_track_curve_06, cb_track_wh_06
.import cb_track_spline_07, cb_track_curve_07, cb_track_wh_07
.import cb_track_spline_08, cb_track_curve_08, cb_track_wh_08
.import cb_track_spline_09, cb_track_curve_09, cb_track_wh_09
.import cb_track_spline_10, cb_track_curve_10, cb_track_wh_10
.import cb_track_spline_11, cb_track_curve_11, cb_track_wh_11
.import cb_track_spline_12, cb_track_curve_12, cb_track_wh_12
.import cb_track_spline_13, cb_track_curve_13, cb_track_wh_13
.import cb_track_spline_14, cb_track_curve_14, cb_track_wh_14

; Descriptor field offsets (16 bytes/stage in cb_stage_desc_tbl)
CB_SD_SPLINE_ADDR       = 0             ; word: 16-bit offset of authentic spline in ROM5..ROM9
CB_SD_SPLINE_BANK       = 2             ; byte: ROM bank ($85..$89)
CB_SD_LOOKUP            = 3             ; byte: OutRun stage_lookup_off ($00..$24)
CB_SD_CURVE_ADDR        = 4             ; word: 16-bit offset of curve table in ROM10
CB_SD_WH_ADDR           = 6             ; word: 16-bit offset of width/height table in ROM10
CB_SD_LEVEL             = 8             ; byte: pyramid level (0..4)
CB_SD_COL               = 9             ; byte: pyramid column (0..4)
CB_SD_RIGHT_NEXT        = 10            ; byte: next stage_id on Right fork ($FF=goal)
CB_SD_LEFT_NEXT         = 11            ; byte: next stage_id on Left fork ($FF=goal)
CB_SD_GOAL_ID           = 12            ; byte: goal ending 4..0 (E..A = 4 - (lookup & 7)) or $FF
CB_SD_TIME_EXT          = 13            ; byte: checkpoint time extension (sec)
CB_SD_START_WIDTH       = 14            ; word: initial road_width ($01C2 Stage 0, $00D4 Stages 1..14)

; BG2 Skybox VRAM word targets (matches cb_ppu_init.s & include/cb_abi.i)
CB_SKY_VRAM_TILES_W     = (CB_VRAM_BG2_TILES >> 1)              ; $4000
CB_SKY_VRAM_MAP_P0_W    = (CB_VRAM_BG2_MAP >> 1)                ; $7000
CB_SKY_VRAM_MAP_P1_W    = ((CB_VRAM_BG2_MAP + $0800) >> 1)      ; $7400
CB_SKY_CHUNK_BYTES      = 512           ; 512 B/chunk (~3.1 scanlines DMA7)
CB_SKY_TOTAL_CHUNKS     = 10            ; 8 tile chunks (4096 B) + 2 map chunks (1024 B)

; Skybox vertical-swap state machine values
CB_SKY_SWAP_IDLE        = 0
CB_SKY_SWAP_DOWN        = 1
CB_SKY_SWAP_DMA         = 2
CB_SKY_SWAP_UP          = 3

; ==============================================================================
; LORAM State (Bank $00, accessible via a:sym with DB = $80 — zero ZPAGE used!)
; ==============================================================================
.segment "LORAM"

cb_eng_stage_lookup:    .res 2          ; OutRun stage_lookup_off ($00..$24)
cb_eng_stage_level:     .res 2          ; Pyramid level (0..4)
cb_eng_stage_col:       .res 2          ; Pyramid column (0..4)
cb_eng_route_bits:      .res 2          ; Bitfield of fork choices (bit 3..0 = L0..L3)
cb_eng_goal_reached:    .res 2          ; 0 = racing, 1 = Goal Ending reached
cb_eng_goal_id:         .res 2          ; 0..4 (Endings E..A) or $FFFF
cb_eng_fork_choice:     .res 2          ; Last fork choice (0 = Right, 1 = Left)
cb_stage_event:         .res 2          ; One-shot latched event (0/1/2)

; Active stage ROM pointers (updated by cb_stage_load)
cb_eng_spline_addr:     .res 2          ; 16-bit offset of active stage/split spline
cb_eng_spline_bank:     .res 2          ; Lo byte = ROM bank ($85..$8A), hi = 0
cb_eng_spline_len:      .res 2          ; Active spline entry count (2020 stage / 512 split)
cb_eng_curve_addr:      .res 2          ; 16-bit offset of active curve table in ROM10
cb_eng_wh_addr:         .res 2          ; 16-bit offset of active width/height table in ROM10
cb_eng_track_meta_bank: .res 2          ; Lo byte = ROM10 bank (^cb_track_curve_00), hi = 0

; Dynamic BG2 skybox vertical-swap + chunked VBlank DMA state
cb_sky_swap_state:      .res 2          ; 0=idle, 1=down, 2=dma, 3=up
cb_sky_swap_stage:      .res 2          ; Target stage ID (0..14)
cb_sky_swap_chunk:      .res 2          ; Current DMA chunk (0..9)
cb_sky_swap_vofs:       .res 2          ; Signed offset added to sky_vscroll (0..-64)
cb_sky_dma_src_lo:      .res 2          ; Internal DMA scratch
cb_sky_dma_src_bk:      .res 2
cb_sky_dma_len:         .res 2
cb_sky_dma_vram_w:      .res 2
cb_stage_tmp:           .res 2
cb_stage_tmp2:          .res 2

; ==============================================================================
; RODATA (Bank $80 FastROM): Master 15-Stage Pyramid Descriptor Table (240 B)
; ==============================================================================
.segment "RODATA"

.macro cb_stage_desc spl, crv, hll, lkp, lvl, col, rnext, lnext, gid, text, sw
        .word .loword(spl)
        .byte ^spl, lkp
        .word .loword(crv), .loword(hll)
        .byte lvl, col, rnext, lnext, gid, text
        .word sw
.endmacro

cb_stage_desc_tbl:
        ; Level 0 (Stage 1 — Start)
        cb_stage_desc cb_track_spline_00, cb_track_curve_00, cb_track_wh_00, $00, 0, 0,  1,  2, $FF, 40, $01C2 ;  0: Coconut Beach
        ; Level 1 (Stage 2: $08=Right Gateway, $09=Left Devil's Canyon)
        cb_stage_desc cb_track_spline_01, cb_track_curve_01, cb_track_wh_01, $08, 1, 0,  3,  4, $FF, 40, $00D4 ;  1: Gateway (Right)
        cb_stage_desc cb_track_spline_02, cb_track_curve_02, cb_track_wh_02, $09, 1, 1,  4,  5, $FF, 40, $00D4 ;  2: Devil's Canyon (Left)
        ; Level 2 (Stage 3)
        cb_stage_desc cb_track_spline_03, cb_track_curve_03, cb_track_wh_03, $10, 2, 0,  6,  7, $FF, 40, $00D4 ;  3: Desert
        cb_stage_desc cb_track_spline_04, cb_track_curve_04, cb_track_wh_04, $11, 2, 1,  7,  8, $FF, 40, $00D4 ;  4: Alps
        cb_stage_desc cb_track_spline_05, cb_track_curve_05, cb_track_wh_05, $12, 2, 2,  8,  9, $FF, 40, $00D4 ;  5: Cloudy Mountain
        ; Level 3 (Stage 4)
        cb_stage_desc cb_track_spline_06, cb_track_curve_06, cb_track_wh_06, $18, 3, 0, 10, 11, $FF, 40, $00D4 ;  6: Wilderness
        cb_stage_desc cb_track_spline_07, cb_track_curve_07, cb_track_wh_07, $19, 3, 1, 11, 12, $FF, 40, $00D4 ;  7: Old Capital
        cb_stage_desc cb_track_spline_08, cb_track_curve_08, cb_track_wh_08, $1A, 3, 2, 12, 13, $FF, 40, $00D4 ;  8: Wheat Field
        cb_stage_desc cb_track_spline_09, cb_track_curve_09, cb_track_wh_09, $1B, 3, 3, 13, 14, $FF, 40, $00D4 ;  9: Seaside Town
        ; Level 4 (Stage 5 — 5 Goal Endings: end_seq = 4 - (lookup & 7): 4=E [4R] .. 0=A [4L])
        cb_stage_desc cb_track_spline_10, cb_track_curve_10, cb_track_wh_10, $20, 4, 0, $FF, $FF, 4,  0, $00D4 ; 10: Vineyard (Goal E = 4)
        cb_stage_desc cb_track_spline_11, cb_track_curve_11, cb_track_wh_11, $21, 4, 1, $FF, $FF, 3,  0, $00D4 ; 11: Death Valley (Goal D = 3)
        cb_stage_desc cb_track_spline_12, cb_track_curve_12, cb_track_wh_12, $22, 4, 2, $FF, $FF, 2,  0, $00D4 ; 12: Desolation Hill (Goal C = 2)
        cb_stage_desc cb_track_spline_13, cb_track_curve_13, cb_track_wh_13, $23, 4, 3, $FF, $FF, 1,  0, $00D4 ; 13: Autobahn (Goal B = 1)
        cb_stage_desc cb_track_spline_14, cb_track_curve_14, cb_track_wh_14, $24, 4, 4, $FF, $FF, 0,  0, $00D4 ; 14: Lakeside (Goal A = 0)

; ==============================================================================
; ROM2 Segment (Bank $82 FastROM): Public Stage Controller & Skybox Streamer
; ==============================================================================
.segment "ROM2"

; ------------------------------------------------------------------------------
; _cb_apply_stage_desc (internal, ROM2 — A8, I16, DB=$80)
; Populates active stage metadata & ROM pointers from cb_stage_desc_tbl[A].
; In:       A (8-bit) = clamped stage_id (0..14)
; Clobbers: A, X
; ------------------------------------------------------------------------------
_cb_apply_stage_desc:
        RW_assume a8i16
        RW a16
        and     #$00FF
        sta     a:cb_eng_stage
        asl     a
        asl     a
        asl     a
        asl     a                               ; stage_id * 16
        tax

        lda     f:cb_stage_desc_tbl + CB_SD_SPLINE_ADDR,x
        sta     a:cb_eng_spline_addr
        lda     f:cb_stage_desc_tbl + CB_SD_SPLINE_BANK,x
        and     #$00FF
        sta     a:cb_eng_spline_bank
        lda     #CB_STAGE_SPLINE_LEN
        sta     a:cb_eng_spline_len
        lda     f:cb_stage_desc_tbl + CB_SD_LOOKUP,x
        and     #$00FF
        sta     a:cb_eng_stage_lookup
        lda     f:cb_stage_desc_tbl + CB_SD_CURVE_ADDR,x
        sta     a:cb_eng_curve_addr
        lda     f:cb_stage_desc_tbl + CB_SD_WH_ADDR,x
        sta     a:cb_eng_wh_addr
        lda     #(^cb_track_curve_00 & $00FF)
        sta     a:cb_eng_track_meta_bank

        lda     f:cb_stage_desc_tbl + CB_SD_LEVEL,x
        and     #$00FF
        sta     a:cb_eng_stage_level
        lda     f:cb_stage_desc_tbl + CB_SD_COL,x
        and     #$00FF
        sta     a:cb_eng_stage_col

        ; goal_id: $FF -> $FFFF, else 0..4
        lda     f:cb_stage_desc_tbl + CB_SD_GOAL_ID,x
        and     #$00FF
        cmp     #$00FF
        bne     @has_gid
        lda     #$FFFF
@has_gid:
        sta     a:cb_eng_goal_id

        lda     f:cb_stage_desc_tbl + CB_SD_START_WIDTH,x
        sta     a:cb_eng_road_width
        lda     #CB_ROAD_BOTH_P0
        sta     a:cb_eng_road_ctrl
        RW a8
        rts

; ------------------------------------------------------------------------------
; cb_stages_init
; Initializes Stage 0 (Coconut Beach) metadata, spline pointers & skybox swapper
; without touching VRAM/CGRAM (already loaded by cb_ppu_init_all at boot).
; Preconditions: DB = $80.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_stages_init:
        RW_push set:a8i16
        RW a16
        stz     a:cb_eng_route_bits
        stz     a:cb_eng_goal_reached
        stz     a:cb_eng_fork_choice
        stz     a:cb_stage_event
        stz     a:cb_sky_swap_state
        stz     a:cb_sky_swap_stage
        stz     a:cb_sky_swap_chunk
        stz     a:cb_sky_swap_vofs
        RW a8
        lda     #$00
        jsr     _cb_apply_stage_desc
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_stage_load
; Loads any OutRun Rev B stage (0..14), updating spline/curve/hill pointers,
; resetting course segment & scenery streamer, and triggering palette + BG2
; skybox transition.
; In:       A (8-bit)  = stage_id (0..14; clamped to 0 if >= 15)
;           X (16-bit) = flags:
;                        0 = live smooth transition (64-frame cb_pal_start_crossfade
;                            + glitch-free vertical-swap chunked VBlank skybox DMA)
;                        1 = immediate forced-blank load (cb_pal_load_stage_immediate
;                            + cb_ppu_load_stage_skybox; caller MUST hold INIDISP=$80)
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_stage_load:
        RW_push set:a8i16
        stx     a:cb_stage_tmp                  ; Save flags
        cmp     #CB_STAGE_TOTAL
        bcc     @st_ok
        lda     #$00
@st_ok:
        pha                                     ; Save clamped stage_id
        jsr     _cb_apply_stage_desc

        ; Reset course segment progress, track table cursors & goal_reached flag for fresh stage
        RW a16
        stz     a:cb_eng_road_seg
        stz     a:cb_eng_seg_frac
        stz     a:cb_eng_seg_delta
        stz     a:cb_eng_goal_reached
        RW a8
        jsl     cb_engine_on_stage_loaded

        ; Reset scenery streamer for the new stage
        jsl     cb_olevelobjs_reset_lap

        ; Check immediate (flags != 0) vs live smooth transition (flags == 0)
        lda     a:cb_stage_tmp
        bne     @load_immediate

        ; --- Live Smooth Transition ---
        ; 1) 64-frame RGB555 crossfade (BG1, BG3 R1, BG2, CH3 sky/ground)
        pla
        pha
        ldx     #$0002                          ; 2 frames/step * 32 = 64 frames
        jsl     cb_pal_start_crossfade

        ; 2) Arm glitch-free vertical-swap BG2 skybox reload (0 -> -64 -> DMA -> 0)
        pla
        RW a16
        and     #$00FF
        sta     a:cb_sky_swap_stage
        stz     a:cb_sky_swap_chunk
        lda     #CB_SKY_SWAP_DOWN
        sta     a:cb_sky_swap_state
        RW a8
        bra     @load_done

@load_immediate:
        ; --- Immediate Forced-Blank Load (Boot / Menu / Reset) ---
        RW a16
        stz     a:cb_sky_swap_state
        stz     a:cb_sky_swap_chunk
        stz     a:cb_sky_swap_vofs
        RW a8
        pla
        pha
        jsl     cb_pal_load_stage_immediate
        pla
        jsl     cb_ppu_load_stage_skybox

@load_done:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_stage_fork_check
; Evaluates checkpoint fork at the end of the current stage (0..14):
;   - Stages 0..9 (Levels 0..3): chooses Left (<0) or Right (>=0) branch,
;     records fork bit in cb_eng_route_bits, calls cb_stage_load (live mode),
;     extends countdown timer (+40s capped at 99s), awards +10,000 bonus,
;     increments cb_eng_lap, latches CB_STAGE_EVENT_CHECKPT, returns C=0, A=next.
;   - Stages 10..14 (Level 4): sets cb_eng_goal_reached = 1, cb_eng_goal_id = 0..4,
;     latches CB_STAGE_EVENT_GOAL, returns C=1, A=goal_id (0..4: E..A).
; In:       A (8-bit) = fork_dir (0=auto from cb_car_x, 1=force Left, 2=force Right)
; Out:      C=0, A (8-bit) = new stage_id (1..14)  OR
;           C=1, A (8-bit) = goal_id (0..4: 0=E, 1=D, 2=C, 3=B, 4=A)
; Preconditions: GSU_SCMR = $00, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_stage_fork_check:
        RW_push set:a8i16
        ; Determine fork choice: 0 = Right, 1 = Left
        cmp     #$01
        beq     @choose_left
        cmp     #$02
        beq     @choose_right
        ; Auto-detect from signed cb_car_x (< 0 -> Left, >= 0 -> Right)
        lda     a:cb_car_x+1
        bmi     @choose_left
@choose_right:
        lda     #$00
        bra     @got_dir
@choose_left:
        lda     #$01
@got_dir:
        sta     a:cb_eng_fork_choice
        stz     a:cb_eng_fork_choice+1

        ; Index cb_stage_desc_tbl[cb_eng_stage * 16]
        RW a16
        lda     a:cb_eng_stage
        asl     a
        asl     a
        asl     a
        asl     a
        tax
        RW a8

        ; Check if current stage is a Level 4 Goal stage (goal_id != $FF)
        lda     f:cb_stage_desc_tbl + CB_SD_GOAL_ID,x
        cmp     #$FF
        bne     @reached_goal

        ; --- Non-Goal Stage (0..9): Advance along chosen fork ---
        ; Record fork bit in cb_eng_route_bits: shift left and OR fork_choice
        RW a16
        lda     a:cb_eng_route_bits
        asl     a
        ora     a:cb_eng_fork_choice
        and     #$000F
        sta     a:cb_eng_route_bits
        RW a8

        ; Pick left_next or right_next
        lda     a:cb_eng_fork_choice
        bne     @pick_left
        lda     f:cb_stage_desc_tbl + CB_SD_RIGHT_NEXT,x
        bra     @do_transition
@pick_left:
        lda     f:cb_stage_desc_tbl + CB_SD_LEFT_NEXT,x
@do_transition:
        sta     a:cb_stage_tmp2                 ; Save next_stage_id

        ; Time extension from descriptor (+40s, capped at 99s)
        lda     f:cb_stage_desc_tbl + CB_SD_TIME_EXT,x
        RW a16
        and     #$00FF
        clc
        adc     a:cb_eng_timer_sec
        cmp     #100
        bcc     @t_ok
        lda     #99
@t_ok:
        sta     a:cb_eng_timer_sec
        inc     a:cb_eng_lap
        lda     #10000
        jsl     cb_engine_add_score
        lda     #CB_STAGE_EVENT_CHECKPT
        sta     a:cb_stage_event
        RW a8

        ; Load next stage with live smooth crossfade + BG2 skybox vertical swap
        lda     a:cb_stage_tmp2
        ldx     #$0000
        jsl     cb_stage_load

        lda     a:cb_stage_tmp2                 ; Return A = new_stage_id
        ldx     #$0000                          ; C = 0 (advanced to next stage)
        bra     @fork_ret

@reached_goal:
        RW_assume a8
        ; A = goal_id (0..4)
        sta     a:cb_eng_goal_id
        stz     a:cb_eng_goal_id+1
        RW a16
        lda     #$0001
        sta     a:cb_eng_goal_reached
        lda     #CB_STAGE_EVENT_GOAL
        sta     a:cb_stage_event
        RW a8
        lda     a:cb_eng_goal_id                ; Return A = goal_id (0..4)
        ldx     #$0001                          ; C = 1 (goal reached!)

@fork_ret:
        RW_pull
        cpx     #$0001
        rtl

; ------------------------------------------------------------------------------
; cb_stage_is_goal
; Queries whether the player has completed a Level 4 stage (Goal Ending).
; Out:      C=1, A (8-bit) = goal_id (0..4: E..A) if goal reached;
;           C=0, A (8-bit) = $FF otherwise.
; Clobbers: A
; ------------------------------------------------------------------------------
cb_stage_is_goal:
        RW_push set:a8i16
        lda     a:cb_eng_goal_reached
        beq     @not_goal
        lda     a:cb_eng_goal_id
        bra     @goal_ret
@not_goal:
        lda     #$FF
@goal_ret:
        RW_pull
        cmp     #$FF
        beq     @goal_no
        sec
        rtl
@goal_no:
        clc
        rtl

; ------------------------------------------------------------------------------
; cb_stage_get_info
; Queries OutRun Rev B pyramid metadata for any stage_id (0..14).
; In:       A (8-bit) = stage_id (0..14; clamped to 0 if >= 15)
; Out:      A (8-bit)  = stage_lookup_off ($00..$24)
;           X (16-bit) = (level << 8) | col
;           Y (16-bit) = goal_id (0..4 for stages 10..14, $FFFF otherwise)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_stage_get_info:
        RW_push set:a8i16
        cmp     #CB_STAGE_TOTAL
        bcc     @ok
        lda     #$00
@ok:
        RW a16
        and     #$00FF
        asl     a
        asl     a
        asl     a
        asl     a
        tax
        ; Y = goal_id ($FFFF or 0..4)
        lda     f:cb_stage_desc_tbl + CB_SD_GOAL_ID,x
        and     #$00FF
        cmp     #$00FF
        bne     @y_ok
        lda     #$FFFF
@y_ok:
        tay
        ; Save lookup byte in cb_stage_tmp, build (level << 8) | col into X
        lda     f:cb_stage_desc_tbl + CB_SD_LOOKUP,x
        and     #$00FF
        sta     a:cb_stage_tmp
        lda     f:cb_stage_desc_tbl + CB_SD_LEVEL,x
        and     #$00FF
        xba                                     ; hi = level
        sta     a:cb_stage_tmp2
        lda     f:cb_stage_desc_tbl + CB_SD_COL,x
        and     #$00FF
        ora     a:cb_stage_tmp2
        tax
        RW a8
        lda     a:cb_stage_tmp
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_stage_poll_event
; Returns and clears the one-shot stage progression event latch.
; Out:      A (8-bit) = 0 (none), 1 (checkpoint/fork crossed), 2 (goal reached)
; Clobbers: A
; ------------------------------------------------------------------------------
cb_stage_poll_event:
        RW_push set:a8i16
        lda     a:cb_stage_event
        stz     a:cb_stage_event
        stz     a:cb_stage_event+1
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_stage_sky_tick
; Steps the glitch-free BG2 skybox vertical-swap & chunked VBlank-window DMA.
; Must be called once per frame at the top of cb_engine_step_60hz (right after
; V=225 NMI wakes cb_main_loop, while PPU is in VBlank/top-overscan forced blank).
;
; States:
;   0 (IDLE): cb_sky_swap_vofs = 0
;   1 (DOWN): ramp cb_sky_swap_vofs 0 -> -64 (-4/frame) so CH4 masks BG2 sky
;   2 (DMA):  if cb_dma_state == 0 and scanline V in [225..255] or [0..8],
;             DMA one 512 B chunk (3.1 scanlines) via DMA7 -> VRAM $8000/$E000/$E800
;   3 (UP):   ramp cb_sky_swap_vofs -64 -> 0 (+4/frame) revealing new skybox!
;
; Preconditions: DB = $80, GSU_SCMR = $00.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_stage_sky_tick:
        RW_push set:a8i16
        lda     a:cb_sky_swap_state
        bne     @sky_active
        brl     @sky_exit

@sky_active:
        cmp     #CB_SKY_SWAP_DOWN
        bne     @chk_dma
        ; --- State 1: Slide old skybox down behind horizon (0 -> -64) ---
        RW a16
        lda     a:cb_sky_swap_vofs
        sec
        sbc     #4
        cmp     #.loword(-64)
        bpl     @down_store                     ; signed >= -64?
        lda     #.loword(-64)
        sta     a:cb_sky_swap_vofs
        lda     #CB_SKY_SWAP_DMA
        sta     a:cb_sky_swap_state
        stz     a:cb_sky_swap_chunk
        bra     @down_done
@down_store:
        sta     a:cb_sky_swap_vofs
@down_done:
        RW a8
        brl     @sky_exit

@chk_dma:
        cmp     #CB_SKY_SWAP_DMA
        beq     @do_dma_state
        brl     @do_slide_up

@do_dma_state:
        ; --- State 2: Stream 1 x 512 B chunk only during guaranteed forced blank ---
        ; Never touch DMA7 if a 2-frame BG1 split DMA is active
        lda     z:cb_dma_state
        beq     @dma_no_split
        brl     @sky_exit
@dma_no_split:
        ; Latch exact current scanline V (0..261) via STAT78 + SLHV + OPVCT
        lda     STAT78
        lda     SLHV
        lda     OPVCT
        sta     a:cb_stage_tmp
        lda     OPVCT
        and     #$01
        sta     a:cb_stage_tmp+1

        ; Safe window 1: V <= 8 (top overscan forced blank, >=8 lines before V=16)
        ; Safe window 2: 225 <= V <= 255 (VBlank forced blank, >=22 lines before V=16)
        RW a16
        lda     a:cb_stage_tmp
        cmp     #9
        bcc     @scan_safe
        cmp     #225
        bcc     @scan_unsafe
        cmp     #256
        bcc     @scan_safe
@scan_unsafe:
        RW a8
        brl     @sky_exit

@scan_safe:
        RW_assume a16
        ; Prepare chunk source (ROM) & destination (VRAM word addr)
        lda     a:cb_sky_swap_stage
        asl     a
        asl     a
        asl     a                               ; stage * 8 (desc offset in sky tables)
        tax

        lda     a:cb_sky_swap_chunk
        cmp     #8
        bcc     @prep_tile_chunk
        beq     @prep_map_p0

        ; --- Chunk 9: Skybox Map Page 1 (512 B -> VRAM $E800) ---
        lda     f:cb_stage_sky_map_tbl+4,x      ; 512 B
        sta     a:cb_sky_dma_len
        clc
        adc     f:cb_stage_sky_map_tbl+0,x      ; lo16 + 512
        sta     a:cb_sky_dma_src_lo
        lda     f:cb_stage_sky_map_tbl+2,x
        and     #$00FF
        sta     a:cb_sky_dma_src_bk
        lda     #CB_SKY_VRAM_MAP_P1_W
        sta     a:cb_sky_dma_vram_w
        bra     @exec_chunk_dma

@prep_map_p0:
        ; --- Chunk 8: Skybox Map Page 0 (512 B -> VRAM $E000) ---
        lda     f:cb_stage_sky_map_tbl+4,x      ; 512 B
        sta     a:cb_sky_dma_len
        lda     f:cb_stage_sky_map_tbl+0,x
        sta     a:cb_sky_dma_src_lo
        lda     f:cb_stage_sky_map_tbl+2,x
        and     #$00FF
        sta     a:cb_sky_dma_src_bk
        lda     #CB_SKY_VRAM_MAP_P0_W
        sta     a:cb_sky_dma_vram_w
        bra     @exec_chunk_dma

@prep_tile_chunk:
        ; --- Chunks 0..7: Skybox Tiles (chunk * 512 -> VRAM $8000 + chunk * 256 words) ---
        ; byte_off = chunk << 9
        xba                                     ; chunk << 8
        asl     a                               ; chunk << 9 (0..3584)
        sta     a:cb_stage_tmp                  ; byte_off

        ; Clamp transfer length against total tile_size_bytes
        lda     f:cb_stage_sky_tiles_tbl+4,x
        sec
        sbc     a:cb_stage_tmp
        bcc     @skip_empty_chunk
        beq     @skip_empty_chunk
        cmp     #CB_SKY_CHUNK_BYTES
        bcc     @tlen_ok
        lda     #CB_SKY_CHUNK_BYTES
@tlen_ok:
        sta     a:cb_sky_dma_len

        lda     f:cb_stage_sky_tiles_tbl+0,x
        clc
        adc     a:cb_stage_tmp
        sta     a:cb_sky_dma_src_lo
        lda     f:cb_stage_sky_tiles_tbl+2,x
        and     #$00FF
        sta     a:cb_sky_dma_src_bk

        lda     a:cb_stage_tmp
        lsr     a                               ; byte_off >> 1 (word offset)
        clc
        adc     #CB_SKY_VRAM_TILES_W
        sta     a:cb_sky_dma_vram_w

@exec_chunk_dma:
        ; Execute 512 B DMA7 atomically within forced blank (3.1 scanlines)
        RW a8
        php
        sei
        lda     #$80
        sta     VMAINC
        ldx     a:cb_sky_dma_vram_w
        stx     VMADDL
        lda     #DMA_TRANS_2_LH
        sta     DMAP7
        lda     #<VMDATAL
        sta     BBAD7
        ldx     a:cb_sky_dma_src_lo
        stx     A1T7L
        lda     a:cb_sky_dma_src_bk
        sta     A1B7
        ldx     a:cb_sky_dma_len
        stx     DAS7L
        lda     #DMA7_ON
        sta     MDMAEN
        plp
        RW a16

@skip_empty_chunk:
        RW_assume a16
        inc     a:cb_sky_swap_chunk
        lda     a:cb_sky_swap_chunk
        cmp     #CB_SKY_TOTAL_CHUNKS
        bcc     @dma_step_done
        lda     #CB_SKY_SWAP_UP
        sta     a:cb_sky_swap_state
@dma_step_done:
        RW a8
        bra     @sky_exit

@do_slide_up:
        RW_assume a8
        ; --- State 3: Rise new skybox cleanly above horizon (-64 -> 0) ---
        RW a16
        lda     a:cb_sky_swap_vofs
        clc
        adc     #4
        bmi     @up_store
        stz     a:cb_sky_swap_vofs
        stz     a:cb_sky_swap_state
        bra     @up_done
@up_store:
        sta     a:cb_sky_swap_vofs
@up_done:
        RW a8

@sky_exit:
        RW_pull
        rtl
