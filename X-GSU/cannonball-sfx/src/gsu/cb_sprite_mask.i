; ==============================================================================
; cb_sprite_mask.i — Single-Pass Interleaved 2x1 Ferrari Cutout Mask Puncher
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes strictly BETWEEN the Far pass (buckets 255 .. z_player+1) and the
; Near pass (buckets z_player .. 0) when (desc.flags & CB_FLAG_PUNCH_MASK) and
; (desc.ferrari_mask_fl & 2) are set.
;
; Punches dilated 1-bit Ferrari silhouettes from Bank $6F (cb_ferrari_mask_table)
; into the active 256x96 interleaved BG1 framebuffer as opaque color 0
; (CMODE = CB_CMODE_PLOT0 = $01), so OAM Priority 2 Ferrari & tire smoke show
; cleanly in front of Far BG1 sprites while Near BG1 sprites (Start Arch,
; foreground palms/pillars) render OVER the Ferrari on the subsequent Near pass.
; ==============================================================================

.ifndef ::__CB_SPRITE_MASK_I__
::__CB_SPRITE_MASK_I__ = 1

.include "../../include/cb_abi.i"
.include "cb_sprite_ot.i"

.import cb_ferrari_mask_table

CB_FERRARI_MASK_COUNT   = 12

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; cb_punch_ferrari_mask
; Reads 8-byte entry cb_ferrari_mask_table[clamp_or_wrap(ferrari_mask_id, 0..11)]
; from ROM Bank $6F (CB_ROM_BANK_MASK_DIR):
;   +0: uint16 mask_addr (offset in Bank $6F)
;   +2: uint16 width_bytes (bytes per GSU row; 4 logical pairs = 8 GSU px/byte)
;   +4: uint16 height_gsu (GSU rows)
;   +6: int8 anchor_lx (low byte), int8 anchor_gy (high byte)
; Placement:
;   base_gx = (ferrari_mask_x + sext8(anchor_lx)) * 2
;   base_gy = (ferrari_mask_y >> 1) + sext8(anchor_gy)
; Supports HFLIP (ferrari_mask_fl & 1): reverses logical pixel pairs horizontally
; while preserving even (2N) / odd (2N+1) GSU X parity.
; Clamps plot coords to 0 <= r1 < 256, 12 <= r2 < 96, marks touched columns in
; CB_SPR_CUR_DIRTY_LO/HI, and restores CMODE = CB_CMODE_NORMAL ($00) on exit.
; In:       CannonballSceneDesc at $70:0200
; Out:      Active FB punched with color 0 under mask; CMODE restored to $00
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_punch_ferrari_mask
        ibt     r0, #$00
        ramb

        ; 1. Load and clamp/wrap ferrari_mask_id to [0 .. 11]
        lm      r2, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_id)
        moves   r2, r2
        bpl     @id_nonneg
        nop
        ibt     r2, #0
        bra     @id_ready
        nop
@id_nonneg:
        ibt     r1, #CB_FERRARI_MASK_COUNT
        from    r2
        cmp     r1
        blt     @id_ready
        nop
        ibt     r2, #0
@id_ready:

        ; 2. Read 8-byte descriptor at cb_ferrari_mask_table + (mask_id * 8) in Bank $6F
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb

        from    r2
        add     r2
        add     r0
        add     r0
        iwt     r1, #.loword(cb_ferrari_mask_table)
        to      r14
        add     r1

        ; +0: mask_addr -> r3
        to      r3
        getb
        inc     r14
        with    r3
        getbh
        inc     r14

        ; +2: width_bytes -> r4
        to      r4
        getb
        inc     r14
        with    r4
        getbh
        inc     r14

        ; +4: height_gsu -> r5
        to      r5
        getb
        inc     r14
        with    r5
        getbh
        inc     r14

        ; +6: sext8(anchor_lx) -> r6, +7: sext8(anchor_gy) -> r7
        to      r6
        getb
        inc     r14
        with    r6
        sex

        to      r7
        getb
        with    r7
        sex

        ; Validate dimensions > 0
        moves   r4, r4
        bmi     @mask_early_ret
        nop
        beq     @mask_early_ret
        nop
        moves   r5, r5
        bmi     @mask_early_ret
        nop
        beq     @mask_early_ret
        nop

        ; 3. Compute base_gx (r8, signed even) and base_gy (r9, signed GSU Y)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_x)
        add     r6
        to      r8
        add     r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_y)
        asr
        to      r9
        add     r7

        ; 4. Bounding-box cull against [0..255] x [12..95]
        ; gx_max = base_gx + (width_bytes * 8) - 1 -> r2
        from    r4
        add     r4
        add     r0
        add     r0
        add     r8
        to      r2
        sub     #1

        moves   r2, r2
        bmi     @mask_early_ret
        nop
        iwt     r1, #CB_GSU_SURFACE_W
        from    r8
        cmp     r1
        bge     @mask_early_ret
        nop

        ibt     r1, #CB_GSU_SURFACE_H
        from    r9
        cmp     r1
        bge     @mask_early_ret
        nop
        from    r9
        add     r5
        ibt     r1, #CB_SPR_TOP_CLIP_GY
        cmp     r1
        blt     @mask_early_ret
        nop
        beq     @mask_early_ret
        nop
        bra     @mask_vis_ok
        nop

@mask_early_ret:
        ibt     r0, #CB_CMODE_NORMAL
        cmode
        return

@mask_vis_ok:
        ; Persist mask parameters across dirty-column marking call
        sm      (CB_SPR_SCR_SRC_ADDR), r3
        sm      (CB_SPR_SCR_MASK_W), r4
        sm      (CB_SPR_SCR_MASK_H), r5
        sm      (CB_SPR_SCR_Y0), r9

        ; Configure horizontal scan direction (Normal vs HFLIP bit 0)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_fl)
        and     #1
        bne     @cfg_hflip
        nop

        ; Normal: start_gx = base_gx (even), step_gx = +2
        sm      (CB_SPR_SCR_MASK_STARTX), r8
        ibt     r0, #2
        sm      (CB_SPR_SCR_MASK_STEPX), r0
        bra     @mark_mask_dirty
        nop

@cfg_hflip:
        ; HFLIP: start_gx = gx_max - 1 = base_gx + width_bytes*8 - 2 (even!), step_gx = -2
        from    r2
        sub     #1
        sm      (CB_SPR_SCR_MASK_STARTX), r0
        ibt     r0, #<(-2)
        sm      (CB_SPR_SCR_MASK_STEPX), r0

@mark_mask_dirty:
        ; Clamp [r8 .. r2] to [0 .. 255] and mark columns [gx0>>3 .. gx1>>3] dirty
        move    r1, r8
        moves   r1, r1
        bpl     @gx0_ok
        nop
        ibt     r1, #0
@gx0_ok:
        iwt     r3, #(CB_GSU_SURFACE_W - 1)
        from    r2
        cmp     r3
        blt     @gx1_ok
        nop
        move    r2, r3
@gx1_ok:
        with    r1
        lsr
        with    r1
        lsr
        with    r1
        lsr
        with    r2
        lsr
        with    r2
        lsr
        with    r2
        lsr
        call    cb_sprite_mark_dirty_cols

        ; 5. Execute 512B-cached 1-bit Ferrari cutout punch loop
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        lm      r14, (CB_SPR_SCR_SRC_ADDR)
        lm      r2, (CB_SPR_SCR_Y0)
        lm      r6, (CB_SPR_SCR_MASK_W)
        lm      r7, (CB_SPR_SCR_MASK_H)
        lm      r8, (CB_SPR_SCR_MASK_STARTX)
        lm      r9, (CB_SPR_SCR_MASK_STEPX)

        ibt     r0, #CB_CMODE_PLOT0
        cmode
        ibt     r0, #0
        color

        cache
@mask_row_loop:
        ; Top clip at GSU Y = 12 (screen Y = 24, preserving BG3 top HUD band)
        ibt     r3, #CB_SPR_TOP_CLIP_GY
        from    r2
        cmp     r3
        bge     @mask_chk_bot
        nop
        with    r14
        add     r6
        bra     @mask_next_row
        nop

@mask_chk_bot:
        ; Bottom clip at GSU Y = 96 (screen Y = 192)
        ibt     r3, #CB_GSU_SURFACE_H
        from    r2
        cmp     r3
        bge     @mask_rows_done
        nop

        move    r4, r8
        move    r11, r6

@mask_byte_loop:
        to      r5
        getb
        inc     r14
        moves   r5, r5
        bne     @mask_byte_nz
        nop

        ; Fast skip empty 0x00 mask byte: r4 += 4 * step_gx (+8 or -8)
        from    r9
        add     r9
        add     r0
        with    r4
        add     r0
        bra     @mask_next_byte
        nop

@mask_byte_nz:
        with    r5
        swap
        ibt     r12, #4
        move    r13, r15
@mask_pair_loop:
        ; Since r4 is always even, (r4 >> 8) == 0 iff r4 is in [0 .. 254]
        from    r4
        hib
        bne     @mask_pair_oob
        nop

        ; Even scanline (2N) bit -> plot at even GSU X = r4
        from    r5
        to      r5
        add     r5
        bcc     @mask_odd_bit
        nop
        move    r1, r4
        plot

@mask_odd_bit:
        ; Odd scanline (2N+1) bit -> plot at odd GSU X = r4 + 1
        from    r5
        to      r5
        add     r5
        bcc     @mask_adv_pair
        nop
        from    r4
        to      r1
        add     #1
        plot
        bra     @mask_adv_pair
        nop

@mask_pair_oob:
        with    r5
        add     r5
        with    r5
        add     r5

@mask_adv_pair:
        with    r4
        add     r9
        loop
        nop

@mask_next_byte:
        dec     r11
        bne     @mask_byte_loop
        nop

@mask_next_row:
        inc     r2
        dec     r7
        bne     @mask_row_loop
        nop

@mask_rows_done:
        ; IMMEDIATELY restore CMODE = CB_CMODE_NORMAL ($00) before Near pass
        ibt     r0, #CB_CMODE_NORMAL
        cmode
        return
endfunction

; ------------------------------------------------------------------------------
; cb_punch_obj_vehicle
; Conditional Pass 1 BG1 color-0 silhouette punch (CMODE = $01) for a Pass 2
; SuperFX OBJ traffic vehicle at its exact z_bucket.
; Executes a fast column-overlap check against CB_SPR_CUR_DIRTY_LO/HI first:
; when no Far BG1 scenery has touched the vehicle's columns, returns immediately
; with zero ROM reads, zero CMODE toggles, and zero cache disturbance!
; In:       r1 = proxy node ptr in CB_OBJ_PUNCH_NODES ($B240 + i*8)
; Out:      Overlapping BG1 pixels under vehicle silhouette punched to color 0;
;           CMODE restored to CB_CMODE_NORMAL ($00)
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_punch_obj_vehicle
        ; Fast 3-instruction overlap check: (node.lo & cur_lo) | (node.hi & cur_hi) == 0 -> skip!
        from    r1
        to      r2
        add     #4
        to      r3
        ldw     (r2)                            ; r3 = node->col_mask_lo
        lm      r0, (CB_SPR_CUR_DIRTY_LO)
        to      r3
        and     r3
        inc     r2
        inc     r2
        to      r4
        ldw     (r2)                            ; r4 = node->col_mask_hi
        lm      r0, (CB_SPR_CUR_DIRTY_HI)
        and     r4
        or      r3
        bne     @obj_punch_overlap
        nop
        return

@obj_punch_overlap:

        ; Overlap detected! Load veh_cmd_ptr (r8 = node->veh_cmd_ptr)
        from    r1
        to      r2
        add     #2
        to      r8
        ldw     (r2)

        ; Read src_w (+12), src_h (+14), screen_y (+26), dst_h (+6)
        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_w
        to      r2
        ldw     (r1)
        moves   r2, r2
        bmi     @obj_punch_skip
        nop
        beq     @obj_punch_skip
        nop
        sms     (CB_SPR_ZP_SRC_W), r2

        inc     r1
        inc     r1
        to      r3
        ldw     (r1)
        moves   r3, r3
        bmi     @obj_punch_skip
        nop
        beq     @obj_punch_skip
        nop
        from    r3
        sub     #1
        sms     (CB_SPR_ZP_SRC_H_M1), r0

        ibt     r1, #CbObjVehicleCmd::screen_y
        with    r1
        add     r8
        to      r5
        ldw     (r1)                            ; r5 = screen_y
        from    r8
        to      r1
        add     #CbObjVehicleCmd::dst_h
        to      r7
        ldw     (r1)                            ; r7 = dst_h
        from    r7
        to      r7
        add     r5                              ; r7 = y_bot_excl

        ; Clip Y to [CB_SPR_TOP_CLIP_Y (24) .. CB_SCREEN_H (176))
        move    r2, r5
        ibt     r1, #CB_SPR_TOP_CLIP_Y
        from    r2
        cmp     r1
        bge     @op_y0_ok
        nop
        move    r2, r1
@op_y0_ok:
        iwt     r1, #CB_SCREEN_H
        from    r7
        cmp     r1
        blt     @op_y1_ok
        nop
        move    r7, r1
@op_y1_ok:
        from    r2
        cmp     r7
        bge     @obj_punch_skip
        nop
        sms     (CB_SPR_ZP_Y0), r2
        sms     (CB_SPR_ZP_Y1), r7

        ; Clip logical X to [0 .. CB_LOGICAL_W (128))
        ibt     r1, #CbObjVehicleCmd::screen_lx
        with    r1
        add     r8
        to      r5
        ldw     (r1)                            ; r5 = screen_lx
        ibt     r1, #CbObjVehicleCmd::punch_lw
        with    r1
        add     r8
        to      r7
        ldw     (r1)                            ; r7 = punch_lw
        from    r7
        to      r7
        add     r5                              ; r7 = lx1_excl

        move    r2, r5
        moves   r2, r2
        bpl     @op_lx0_ok
        nop
        ibt     r2, #0
@op_lx0_ok:
        iwt     r1, #CB_LOGICAL_W
        from    r7
        cmp     r1
        blt     @op_lx1_ok
        nop
        move    r7, r1
@op_lx1_ok:
        from    r2
        cmp     r7
        blt     @op_vis_ok
        nop
@obj_punch_skip:
        return

@op_vis_ok:
        sms     (CB_SPR_ZP_LX0), r2
        from    r7
        to      r9
        sub     r2                              ; r9 = vis_lw (>= 1)

        ; Compute initial v_fp = (y0 - screen_y) * v_step
        ibt     r1, #CbObjVehicleCmd::v_step
        with    r1
        add     r8
        to      r6
        ldw     (r1)
        sms     (CB_SPR_ZP_VSTEP), r6
        ibt     r1, #CbObjVehicleCmd::screen_y
        with    r1
        add     r8
        to      r1
        ldw     (r1)
        lms     r0, (CB_SPR_ZP_Y0)
        sub     r1
        beq     @op_vfp0
        nop
        lmult
        bra     @op_vfp_st
        nop
@op_vfp0:
        ibt     r4, #0
@op_vfp_st:
        sms     (CB_SPR_ZP_VFP), r4

        ; Logical BG1 u_step = native u_step << 1 (2x1 mosaic space)
        ibt     r1, #CbObjVehicleCmd::u_step
        with    r1
        add     r8
        to      r3
        ldw     (r1)
        with    r3
        add     r3                              ; r3 = u_step_bg1

        ; dx = lx0 - screen_lx -> dx * u_step_bg1 in r4
        ibt     r1, #CbObjVehicleCmd::screen_lx
        with    r1
        add     r8
        to      r1
        ldw     (r1)
        lms     r0, (CB_SPR_ZP_LX0)
        sub     r1
        beq     @op_ufp0
        nop
        move    r6, r3
        lmult
        bra     @op_ufp_st
        nop
@op_ufp0:
        ibt     r4, #0
@op_ufp_st:

        ; Normal vs HFLIP (flags bit 0)
        ibt     r1, #CbObjVehicleCmd::flags
        with    r1
        add     r8
        ldw     (r1)
        and     #CB_SPR_FLAG_HFLIP
        bne     @op_hflip
        nop
        sms     (CB_SPR_ZP_USTEP), r3
        move    r7, r4
        bra     @op_rom_cfg
        nop
@op_hflip:
        ibt     r0, #0
        sub     r3
        sms     (CB_SPR_ZP_USTEP), r0
        lms     r0, (CB_SPR_ZP_SRC_W)
        lob
        swap
        sub     #1
        sub     r4
        bcs     @op_hf_ok
        nop
        ibt     r0, #0
@op_hf_ok:
        move    r7, r0

@op_rom_cfg:
        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_bank
        ldw     (r1)
        romb
        from    r8
        to      r1
        add     #CbObjVehicleCmd::src_addr
        ldw     (r1)
        sms     (CB_SPR_ZP_SRC_ADDR), r0

        ; Punch opaque color 0 (CMODE = $01) for every non-zero vehicle texel
        ; (No `cache` here so we never disturb the main blitter's 512B cache!)
        ibt     r0, #CB_CMODE_PLOT0
        cmode
        ibt     r0, #0
        color

        lms     r8, (CB_SPR_ZP_LX0)
        with    r8
        add     r8                              ; r8 = base even GSU X = 2 * lx0

@op_row_loop:
        lms     r2, (CB_SPR_ZP_Y0)
        lms     r0, (CB_SPR_ZP_Y1)
        from    r2
        cmp     r0
        bge     @op_done
        nop

        ; Compute row_ptr = src_addr + min(v_fp >> 8, src_h - 1) * src_w -> r3
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     r11, (CB_SPR_ZP_SRC_H_M1)
        cmp     r11
        blt     @op_v_ok
        nop
        move    r0, r11
@op_v_ok:
        lms     r6, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      r3
        add     r4

        ; Advance v_fp += v_step (saturate at $FFFF)
        lms     r0, (CB_SPR_ZP_VFP)
        lms     r11, (CB_SPR_ZP_VSTEP)
        add     r11
        bcc     @op_vfp_wr
        nop
        iwt     r0, #$FFFF
@op_vfp_wr:
        sms     (CB_SPR_ZP_VFP), r0

        ; GSU X start = r8 + (sy & 1), GSU Y = sy >> 1
        lms     r2, (CB_SPR_ZP_Y0)
        from    r2
        and     #1
        to      r1
        add     r8
        with    r2
        lsr

        move    r5, r7
        lms     r6, (CB_SPR_ZP_USTEP)
        move    r12, r9
        move    r13, r15
@op_x_loop:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @op_x_skip
        nop
        plot
        bra     @op_x_adv
        nop
@op_x_skip:
        inc     r1
@op_x_adv:
        inc     r1
        with    r5
        add     r6
        loop
        nop

        lms     r0, (CB_SPR_ZP_Y0)
        inc     r0
        sms     (CB_SPR_ZP_Y0), r0
        bra     @op_row_loop
        nop

@op_done:
        ibt     r0, #CB_CMODE_NORMAL
        cmode
        return
endfunction

.endif ; __CB_SPRITE_MASK_I__
