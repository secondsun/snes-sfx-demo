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
;           arena_y = start Y (pinned r2 for plot), u_fp_start, arena_x, vis_w
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_obj_blit_one_hot arena_y, u_fp_start, arena_x, vis_w
        register plot_x = r1, arena_y = r2, mul_lo = r4, mul_b = r6
        register row_ptr, u_fp, tmp

        ibt     r0, #<(-1)
        sms     (CB_OBJ_ZP_PREV_VINT), r0

@obj_row_loop:
        ; Compute v_int = min(v_fp >> 8, src_h - 1), reuse row_ptr if unchanged!
        lms     r0, (CB_OBJ_ZP_VFP)
        hib
        lms     tmp, (CB_OBJ_ZP_SRC_H_M1)
        cmp     tmp
        blt     @ov_clamped
        nop
        move    r0, tmp
@ov_clamped:
        lms     tmp, (CB_OBJ_ZP_PREV_VINT)
        cmp     tmp
        bne     @ov_calc
        nop
        lms     row_ptr, (CB_OBJ_ZP_PREV_RPTR)
        bra     @ov_adv
        nop
@ov_calc:
        sms     (CB_OBJ_ZP_PREV_VINT), r0
        lms     mul_b, (CB_OBJ_ZP_SRC_W)
        lmult
        lms     r0, (CB_OBJ_ZP_SRC_ADDR)
        to      row_ptr
        add     mul_lo
        sms     (CB_OBJ_ZP_PREV_RPTR), row_ptr

@ov_adv:
        lms     r0, (CB_OBJ_ZP_VFP)
        lms     tmp, (CB_OBJ_ZP_VSTEP)
        add     tmp
        bcc     @ov_vfp_st
        nop
        iwt     r0, #$FFFF
@ov_vfp_st:
        sms     (CB_OBJ_ZP_VFP), r0

        ; Pipelined R14 1x1 native pixel loop (CMODE=$00 skips color 0!)
        move    plot_x, arena_x                 ; plot X = arena_x
        move    u_fp, u_fp_start                ; u_fp = u_fp_start
        lms     mul_b, (CB_OBJ_ZP_USTEP)        ; mul_b = +-u_step
        move    r12, vis_w                      ; r12 = vis_w

        ; Pre-issue ROM fetch for pixel 0
        from    u_fp
        hib
        to      r14
        add     row_ptr
        with    u_fp
        add     mul_b

        move    r13, r15
@obj_x_loop:
        getc                                    ; pixel i ready!
        from    u_fp
        hib
        to      r14
        add     row_ptr                         ; start ROM fetch for pixel i+1
        plot                                    ; plot pixel i at (plot_x++, arena_y)
        with    u_fp
        add     mul_b                           ; advance u_fp (overlaps fetch!)
        loop                                    ; (overlaps fetch!)
        nop                                     ; (overlaps fetch! -> 5 cyc before getc!)

        inc     arena_y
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
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function _cb_obj_clear_arena
        register num_rows, ptr

        lm      num_rows, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_tile_rows)
        moves   num_rows, num_rows
        bmi     @clr_ret
        nop
        beq     @clr_ret
        nop
        ibt     ptr, #CB_OBJ_MAX_ROWS
        from    num_rows
        cmp     ptr
        blt     @rows_ok
        nop
        move    num_rows, ptr
@rows_ok:
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @clr_buf1
        nop
        iwt     ptr, #CB_SRAM_OBJ_FB0_OFF       ; $70:D800
        bra     @clr_go
        nop
@clr_buf1:
        iwt     ptr, #CB_SRAM_OBJ_FB1_OFF       ; $70:E400
@clr_go:
        ; Each row = 512 B = 256 words = 64 iterations of 4 words (num_rows << 6)
        from    num_rows
        add     num_rows
        .repeat 5
            add r0
        .endrepeat
        move    r12, r0
        ibt     r0, #0

        ; Runs inside the single 512B window primed by _cb_obj_prime_cache (ZERO extra flush!)
        move    r13, r15
        stw     (ptr)
        inc     ptr
        inc     ptr
        stw     (ptr)
        inc     ptr
        inc     ptr
        stw     (ptr)
        inc     ptr
        inc     ptr
        stw     (ptr)
        inc     ptr
        loop
        inc     ptr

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
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_obj_render_vehicles
        register cmd_ptr, ptr, tmp, flags
        register arena_x, arena_y, vis_w, dst_h, u_step, u_fp_start

        ibt     r0, #$00
        ramb
        ibt     r0, #CB_CMODE_NORMAL            ; Color 0 transparent
        cmode

        ; 1. Prime the 512B OBJ cache ONCE (covers _cb_obj_blit_one_hot, _cb_obj_clear_arena,
        ;    and cb_obj_render_vehicles in a single <= 512B window — zero mid-pass flushes!)
        call    _cb_obj_prime_cache

        ; 2. Clear ONLY allocated 16-tile rows (obj_tile_rows * 512 B <= 2,560 B)
        call    _cb_obj_clear_arena

        ; 3. Validate obj_veh_count in [1 .. CB_MAX_OBJ_VEHICLES (8)]
        lm      ptr, (CB_SRAM_DESC_OFF + CannonballSceneDesc::obj_veh_count)
        moves   ptr, ptr
        bmi     @obj_done_tramp
        nop
        beq     @obj_done_tramp
        nop
        ibt     tmp, #CB_MAX_OBJ_VEHICLES
        from    ptr
        cmp     tmp
        blt     @vc_ok
        nop
        move    ptr, tmp
@vc_ok:
        sms     (CB_OBJ_ZP_CMD_REM), ptr
        iwt     r0, #CB_SRAM_OBJ_QUEUE_OFF      ; $70:F000
        sms     (CB_OBJ_ZP_CMD_PTR), r0

        bra     @veh_loop
        nop

@obj_done_tramp:
        iwt     r15, #@obj_all_done
        nop
@veh_next_tramp:
        iwt     r15, #@veh_next
        nop

@veh_loop:
        lms     cmd_ptr, (CB_OBJ_ZP_CMD_PTR)

        ; Check CB_SPR_FLAG_ENABLED ($0080)
        ibt     ptr, #CbObjVehicleCmd::flags
        with    ptr
        add     cmd_ptr
        to      flags
        ldw     (ptr)
        iwt     tmp, #CB_SPR_FLAG_ENABLED
        from    flags
        and     tmp
        beq     @veh_next_tramp
        nop

        ; Validate src_w (+12) > 0 and src_h (+14) > 0
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_w
        to      tmp
        ldw     (ptr)
        moves   tmp, tmp
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        sms     (CB_OBJ_ZP_SRC_W), tmp

        inc     ptr
        inc     ptr
        to      tmp
        ldw     (ptr)
        moves   tmp, tmp
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        from    tmp
        sub     #1
        sms     (CB_OBJ_ZP_SRC_H_M1), r0

        ; Validate & clamp arena_x (+0), dst_w (+4) inside [0 .. 128)
        to      arena_x
        ldw     (cmd_ptr)                       ; arena_x
        moves   arena_x, arena_x
        bmi     @veh_next_tramp
        nop
        iwt     ptr, #CB_OBJ_ARENA_W
        from    arena_x
        cmp     ptr
        bge     @veh_next_tramp
        nop
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::dst_w
        to      vis_w
        ldw     (ptr)                           ; dst_w
        moves   vis_w, vis_w
        bmi     @veh_next_tramp
        nop
        beq     @veh_next_tramp
        nop
        iwt     ptr, #CB_OBJ_ARENA_W
        from    ptr
        sub     arena_x                         ; max_w = 128 - arena_x
        cmp     vis_w
        bge     @vw_ok
        nop
        move    vis_w, r0                       ; clamp vis_w <= 128 - arena_x
@vw_ok:

        ; Validate & clamp arena_y (+2), dst_h (+6) inside [0 .. 40)
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::arena_y
        to      arena_y
        ldw     (ptr)                           ; arena_y
        moves   arena_y, arena_y
        bmi     @veh_next_tramp
        nop
        ibt     ptr, #CB_OBJ_ARENA_H
        from    arena_y
        cmp     ptr
        bge     @veh_next_tramp
        nop
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::dst_h
        to      dst_h
        ldw     (ptr)                           ; dst_h
        moves   dst_h, dst_h
        bmi     @veh_next_mid
        nop
        beq     @veh_next_mid
        nop
        ibt     ptr, #CB_OBJ_ARENA_H
        from    ptr
        sub     arena_y                         ; max_h = 40 - arena_y
        cmp     dst_h
        bge     @vh_ok
        nop
        move    dst_h, r0
@vh_ok:
        bra     @vh_go
        nop
@veh_next_mid:
        iwt     r15, #@veh_next
        nop
@vh_go:
        sms     (CB_OBJ_ZP_ROWS_REM), dst_h

        ; Setup v_fp = 0, v_step (+18), u_step (+16) + HFLIP handling
        ibt     r0, #0
        sms     (CB_OBJ_ZP_VFP), r0

        ibt     ptr, #CbObjVehicleCmd::v_step
        with    ptr
        add     cmd_ptr
        ldw     (ptr)
        sms     (CB_OBJ_ZP_VSTEP), r0

        ibt     ptr, #CbObjVehicleCmd::u_step
        with    ptr
        add     cmd_ptr
        to      u_step
        ldw     (ptr)

        from    flags
        and     #CB_SPR_FLAG_HFLIP
        bne     @veh_hflip
        nop
        sms     (CB_OBJ_ZP_USTEP), u_step
        ibt     u_fp_start, #0                  ; u_fp_start = 0
        bra     @veh_rom_cfg
        nop

@veh_hflip:
        ibt     r0, #0
        sub     u_step
        sms     (CB_OBJ_ZP_USTEP), r0           ; -u_step
        lms     r0, (CB_OBJ_ZP_SRC_W)
        lob
        swap
        to      u_fp_start
        sub     #1                              ; u_fp_start = (src_w << 8) - 1

@veh_rom_cfg:
        ; Bind raw unquantized traffic ROM bank & offset
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_bank
        ldw     (ptr)
        romb

        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_addr
        ldw     (ptr)
        sms     (CB_OBJ_ZP_SRC_ADDR), r0

        ; Invoke cached native 1x1 blitter
        call    _cb_obj_blit_one_hot arena_y, u_fp_start, arena_x, vis_w

@veh_next:
        lms     r0, (CB_OBJ_ZP_CMD_PTR)
        ibt     ptr, #.sizeof(CbObjVehicleCmd)
        add     ptr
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
