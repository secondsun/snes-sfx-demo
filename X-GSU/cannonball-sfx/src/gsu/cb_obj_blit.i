; ==============================================================================
; cb_obj_blit.i — Pass 2 SuperFX Native 1x1 OBJ Traffic Vehicle Plotter
;
; Invoked from SuperFX.sgs on CB_CMD_RENDER_OBJ ($0004) with hardware registers:
;   - GSU_SCMR = CB_GSU_SCMR_OBJ ($3D: RON=1, RAN=1, HT=OBJ (11), MD=4bpp (01))
;   - GSU_SCBR = CB_GSU_SCBR_OBJ0 ($36 -> $70:D800) or CB_GSU_SCBR_OBJ1 ($39 -> $70:E400)
;
; Renders up to CB_MAX_OBJ_VEHICLES (8) traffic vehicles from CbObjVehicleCmd
; ($70:F000, 32 B/entry) at native 1x1 pixel resolution into the 128x40 (5 x 16
; tile rows) SNES OBJ arena in Bank $70, clearing ONLY `obj_tile_rows * 512 B`
; (0..2,560 B) before plotting!
;
; Top-level SuperFX.sgs finishes with `rpix; rpix` + 8 `nop`s + `stop`.
; ==============================================================================

.ifndef ::__CB_OBJ_BLIT_I__
::__CB_OBJ_BLIT_I__ = 1

.include "../../include/cb_abi.i"

; Arena geometry constants (5 x 16-tile rows = 128x40 px = 2,560 B max)
CB_OBJ_ARENA_W          = 128
CB_OBJ_ARENA_H          = 40
CB_OBJ_MAX_ROWS         = 5

; Ephemeral Bank $70 ZP scratch ($70:0020..$70:003E, word-aligned)
CB_OBJ_ZP_CMD_PTR       = $0020
CB_OBJ_ZP_CMD_REM       = $0022
CB_OBJ_ZP_VFP           = $0024
CB_OBJ_ZP_VSTEP         = $0026
CB_OBJ_ZP_USTEP         = $0028
CB_OBJ_ZP_SRC_ADDR      = $002A
CB_OBJ_ZP_SRC_W         = $002C
CB_OBJ_ZP_SRC_H_M1      = $002E
CB_OBJ_ZP_PREV_VINT     = $0030
CB_OBJ_ZP_PREV_RPTR     = $0032
CB_OBJ_ZP_ROWS_REM      = $0034

.segment "GSUCODE"

; ==============================================================================
; Single 512B-Cached Native 1x1 OBJ Blitter Window
; ==============================================================================
.align 16
cb_obj_cache_start:
.export cb_obj_cache_start

function _cb_obj_prime_cache
        cache
        return
endfunction

; ------------------------------------------------------------------------------
; _cb_obj_blit_one_hot
; Plots one vehicle into the active SCMR=$3D OBJ arena at native 1x1 resolution
; using a zero-stall R14-pipelined inner loop (9 cycles/pixel, skips color 0).
; In:       CB_OBJ_ZP_* populated, romb set, CMODE = CB_CMODE_NORMAL ($00),
;           r2 = start arena_y, r7 = u_fp_start, r8 = start arena_x, r9 = vis_w
; Clobbers: r0..r6, r11..r14, flags
; ------------------------------------------------------------------------------
function _cb_obj_blit_one_hot
        ibt     r0, #<(-1)
        sms     (CB_OBJ_ZP_PREV_VINT), r0

@obj_row_loop:
        ; Compute v_int = min(v_fp >> 8, src_h - 1), reuse row_ptr if unchanged!
        lms     r0, (CB_OBJ_ZP_VFP)
        hib
        lms     r11, (CB_OBJ_ZP_SRC_H_M1)
        cmp     r11
        blt     @ov_clamped
        nop
        move    r0, r11
@ov_clamped:
        lms     r11, (CB_OBJ_ZP_PREV_VINT)
        cmp     r11
        bne     @ov_calc
        nop
        lms     r3, (CB_OBJ_ZP_PREV_RPTR)
        bra     @ov_adv
        nop
@ov_calc:
        sms     (CB_OBJ_ZP_PREV_VINT), r0
        lms     r6, (CB_OBJ_ZP_SRC_W)
        lmult
        lms     r0, (CB_OBJ_ZP_SRC_ADDR)
        to      r3
        add     r4
        sms     (CB_OBJ_ZP_PREV_RPTR), r3

@ov_adv:
        lms     r0, (CB_OBJ_ZP_VFP)
        lms     r11, (CB_OBJ_ZP_VSTEP)
        add     r11
        bcc     @ov_vfp_st
        nop
        iwt     r0, #$FFFF
@ov_vfp_st:
        sms     (CB_OBJ_ZP_VFP), r0

        ; Pipelined R14 1x1 native pixel loop (CMODE=$00 skips color 0!)
        move    r1, r8                          ; r1 = arena_x
        move    r5, r7                          ; r5 = u_fp_start
        lms     r6, (CB_OBJ_ZP_USTEP)           ; r6 = +-u_step
        move    r12, r9                         ; r12 = vis_w

        ; Pre-issue ROM fetch for pixel 0
        from    r5
        hib
        to      r14
        add     r3
        with    r5
        add     r6

        move    r13, r15
@obj_x_loop:
        getc                                    ; pixel i ready!
        from    r5
        hib
        to      r14
        add     r3                              ; start ROM fetch for pixel i+1
        plot                                    ; plot pixel i at (r1++, r2)
        with    r5
        add     r6                              ; advance u_fp (overlaps fetch!)
        loop                                    ; (overlaps fetch!)
        nop                                     ; (overlaps fetch! -> 5 cyc before getc!)

        inc     r2
        lms     r0, (CB_OBJ_ZP_ROWS_REM)
        dec     r0
        sms     (CB_OBJ_ZP_ROWS_REM), r0
        bne     @obj_row_loop
        nop

        return
endfunction

cb_obj_cache_end:
.export cb_obj_cache_end

; ------------------------------------------------------------------------------
; _cb_obj_clear_arena
; Clears ONLY `obj_tile_rows * 512 B` (0..2,560 B) of the active OBJ arena
; ($70:D800 for back_buf==0, $70:E400 for back_buf==1) via 4x-unrolled stw loop.
; In:       CannonballSceneDesc::back_buf, CannonballSceneDesc::obj_tile_rows
; Clobbers: r0..r2, r12, r13, flags
; ------------------------------------------------------------------------------
function _cb_obj_clear_arena
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows)
        moves   r2, r2
        bmi     @clr_ret
        nop
        beq     @clr_ret
        nop
        ibt     r1, #CB_OBJ_MAX_ROWS
        from    r2
        cmp     r1
        blt     @rows_ok
        nop
        move    r2, r1
@rows_ok:
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @clr_buf1
        nop
        iwt     r1, #CB_SRAM_OBJ_FB0_OFF        ; $70:D800
        bra     @clr_go
        nop
@clr_buf1:
        iwt     r1, #CB_SRAM_OBJ_FB1_OFF        ; $70:E400
@clr_go:
        ; Each row = 512 B = 256 words = 64 iterations of 4 words (r2 << 6)
        from    r2
        add     r2
        .repeat 5
            add r0
        .endrepeat
        move    r12, r0
        ibt     r0, #0

        cache
        move    r13, r15
        stw     (r1)
        inc     r1
        inc     r1
        stw     (r1)
        inc     r1
        inc     r1
        stw     (r1)
        inc     r1
        inc     r1
        stw     (r1)
        inc     r1
        loop
        inc     r1

@clr_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_obj_render_vehicles
; Top-level Pass 2 SuperFX OBJ vehicle plotter (CB_CMD_RENDER_OBJ, SCMR = $3D):
;   1. Clears `obj_tile_rows * 512 B` of the active OBJ arena ($70:D800/$E400).
;   2. Primes the 512B OBJ blitter cache ONCE.
;   3. Iterates 0..obj_veh_count-1 over CbObjVehicleCmd at $70:F000 and plots
;      each enabled vehicle at native 1x1 resolution (skipping color 0, HFLIP).
; In:       CannonballSceneDesc at $70:0200, CbObjVehicleCmd queue at $70:F000,
;           SCMR = $3D and SCBR = $36/$39 configured by 65816
; Out:      Active OBJ arena populated in Bank $70 (caller runs rpix;rpix+8 NOP+stop)
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_obj_render_vehicles
        ibt     r0, #$00
        ramb
        ibt     r0, #CB_CMODE_NORMAL            ; Color 0 transparent
        cmode

        ; 1. Clear ONLY allocated 16-tile rows (obj_tile_rows * 512 B <= 2,560 B)
        call    _cb_obj_clear_arena

        ; 2. Validate obj_veh_count in [1 .. CB_MAX_OBJ_VEHICLES (8)]
        lm      r1, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count)
        moves   r1, r1
        bmi     @obj_done_tramp
        nop
        beq     @obj_done_tramp
        nop
        ibt     r2, #CB_MAX_OBJ_VEHICLES
        from    r1
        cmp     r2
        blt     @vc_ok
        nop
        move    r1, r2
@vc_ok:
        sms     (CB_OBJ_ZP_CMD_REM), r1
        iwt     r0, #CB_SRAM_OBJ_QUEUE_OFF      ; $70:F000
        sms     (CB_OBJ_ZP_CMD_PTR), r0

        ; 3. Prime the 512B blitter cache ONCE for all vehicles!
        call    _cb_obj_prime_cache
        bra     @veh_loop
        nop

@obj_done_tramp:
        iwt     r15, #@obj_all_done
        nop
@veh_next_tramp:
        iwt     r15, #@veh_next
        nop

@veh_loop:
        lms     r8, (CB_OBJ_ZP_CMD_PTR)

        ; Check CB_SPR_FLAG_ENABLED ($0080)
        ibt     r1, #CbObjVehicleCmd::flags
        with    r1
        add     r8
        to      r9
        ldw     (r1)                            ; r9 = flags
        iwt     r2, #CB_SPR_FLAG_ENABLED
        from    r9
        and     r2
        beq     @veh_next_tramp
        nop

        ; Validate src_w (+12) > 0 and src_h (+14) > 0
        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_w
        to      r2
        ldw     (r1)
        moves   r2, r2
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        sms     (CB_OBJ_ZP_SRC_W), r2

        inc     r1
        inc     r1
        to      r3
        ldw     (r1)
        moves   r3, r3
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        from    r3
        sub     #1
        sms     (CB_OBJ_ZP_SRC_H_M1), r0

        ; Validate & clamp arena_x (+0), dst_w (+4) inside [0 .. 128)
        to      r4
        ldw     (r8)                            ; r4 = arena_x
        moves   r4, r4
        bmi     @veh_next_tramp
        nop
        iwt     r1, #CB_OBJ_ARENA_W
        from    r4
        cmp     r1
        bge     @veh_next_tramp
        nop
        from    r8
        to      r1
        add     #CbObjVehicleCmd::dst_w
        to      r5
        ldw     (r1)                            ; r5 = dst_w
        moves   r5, r5
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        iwt     r1, #CB_OBJ_ARENA_W
        from    r1
        sub     r4                              ; max_w = 128 - arena_x
        cmp     r5
        bge     @vw_ok
        nop
        move    r5, r0                          ; clamp vis_w <= 128 - arena_x
@vw_ok:

        ; Validate & clamp arena_y (+2), dst_h (+6) inside [0 .. 40)
        from    r8
        to      r1
        add     #CbObjVehicleCmd::arena_y
        to      r2
        ldw     (r1)                            ; r2 = arena_y
        moves   r2, r2
        bmi     @veh_next_tramp
        nop
        ibt     r1, #CB_OBJ_ARENA_H
        from    r2
        cmp     r1
        bge     @veh_next_tramp
        nop
        from    r8
        to      r1
        add     #CbObjVehicleCmd::dst_h
        to      r6
        ldw     (r1)                            ; r6 = dst_h
        moves   r6, r6
        bmi     @veh_next_mid
        nop
        beq     @veh_next_mid
        nop
        ibt     r1, #CB_OBJ_ARENA_H
        from    r1
        sub     r2                              ; max_h = 40 - arena_y
        cmp     r6
        bge     @vh_ok
        nop
        move    r6, r0
@vh_ok:
        bra     @vh_go
        nop
@veh_next_mid:
        iwt     r15, #@veh_next
        nop
@vh_go:
        sms     (CB_OBJ_ZP_ROWS_REM), r6

        ; Setup v_fp = 0, v_step (+18), u_step (+16) + HFLIP handling
        ibt     r0, #0
        sms     (CB_OBJ_ZP_VFP), r0

        ibt     r1, #CbObjVehicleCmd::v_step
        with    r1
        add     r8
        ldw     (r1)
        sms     (CB_OBJ_ZP_VSTEP), r0

        ibt     r1, #CbObjVehicleCmd::u_step
        with    r1
        add     r8
        to      r3
        ldw     (r1)                            ; r3 = u_step

        from    r9
        and     #CB_SPR_FLAG_HFLIP
        bne     @veh_hflip
        nop
        sms     (CB_OBJ_ZP_USTEP), r3
        ibt     r7, #0                          ; u_fp_start = 0
        bra     @veh_rom_cfg
        nop

@veh_hflip:
        ibt     r0, #0
        sub     r3
        sms     (CB_OBJ_ZP_USTEP), r0           ; -u_step
        lms     r0, (CB_OBJ_ZP_SRC_W)
        lob
        swap
        to      r7
        sub     #1                              ; u_fp_start = (src_w << 8) - 1

@veh_rom_cfg:
        ; Bind raw unquantized traffic ROM bank & offset
        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_bank
        ldw     (r1)
        romb

        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_addr
        ldw     (r1)
        sms     (CB_OBJ_ZP_SRC_ADDR), r0

        ; Invoke cached native 1x1 blitter: r2=arena_y, r7=u_fp_start, r8=arena_x, r9=vis_w
        move    r8, r4
        move    r9, r5
        call    _cb_obj_blit_one_hot

@veh_next:
        lms     r0, (CB_OBJ_ZP_CMD_PTR)
        ibt     r1, #.sizeof(CbObjVehicleCmd)
        add     r1
        sms     (CB_OBJ_ZP_CMD_PTR), r0
        lms     r0, (CB_OBJ_ZP_CMD_REM)
        dec     r0
        sms     (CB_OBJ_ZP_CMD_REM), r0
        beq     @obj_all_done
        nop
        iwt     r15, #@veh_loop
        nop

@obj_all_done:
        return
endfunction

.endif ; __CB_OBJ_BLIT_I__
