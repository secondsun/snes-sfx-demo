; ==============================================================================
; cb_sprite_mask.i — Single-Pass Interleaved 2x1 Ferrari Cutout Mask Puncher
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes strictly BETWEEN the Far pass (buckets 255 .. z_player+1) and the
; Near pass (buckets z_player .. 0) when (desc.flags & CB_FLAG_PUNCH_MASK) and
; (desc.ferrari_mask_fl & 2) are set.
;
; Punches dilated 1-bit Ferrari silhouettes from Bank $6F (cb_ferrari_mask_table)
; into the active 256x88 interleaved BG1 framebuffer as opaque color 0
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
; Clamps plot coords to 0 <= r1 < 256, 12 <= r2 < 88, marks touched columns in
; CB_SPR_CUR_DIRTY_LO/HI, and restores CMODE = CB_CMODE_NORMAL ($00) on exit.
; In:       CannonballSceneDesc at $70:0200
; Out:      Active FB punched with color 0 under mask; CMODE restored to $00
; Clobbers: r0, r1, r2, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_punch_ferrari_mask
        register plot_x = r1, plot_y = r2
        register mask_id, tmp, mask_addr, w_bytes, h_gsu, anc_x, anc_y
        register base_gx, base_gy, gx_max, cx0, cx1
        register cur_gx, byte_rem, mask_byte, step_gx, start_gx

        ibt     r0, #$00
        ramb

        ; 1. Load and clamp/wrap ferrari_mask_id to [0 .. 11]
        lm      mask_id, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_id)
        moves   mask_id, mask_id
        bpl     @id_nonneg
        nop
        ibt     mask_id, #0
        bra     @id_ready
        nop
@id_nonneg:
        ibt     tmp, #CB_FERRARI_MASK_COUNT
        from    mask_id
        cmp     tmp
        blt     @id_ready
        nop
        ibt     mask_id, #0
@id_ready:

        ; 2. Read 8-byte descriptor at cb_ferrari_mask_table + (mask_id * 8) in Bank $6F
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb

        from    mask_id
        add     mask_id
        add     r0
        add     r0
        iwt     tmp, #.loword(cb_ferrari_mask_table)
        to      r14
        add     tmp

        ; +0: mask_addr
        to      mask_addr
        getb
        inc     r14
        with    mask_addr
        getbh
        inc     r14

        ; +2: width_bytes
        to      w_bytes
        getb
        inc     r14
        with    w_bytes
        getbh
        inc     r14

        ; +4: height_gsu
        to      h_gsu
        getb
        inc     r14
        with    h_gsu
        getbh
        inc     r14

        ; +6: sext8(anchor_lx), +7: sext8(anchor_gy)
        to      anc_x
        getb
        inc     r14
        with    anc_x
        sex

        to      anc_y
        getb
        with    anc_y
        sex

        ; Validate dimensions > 0
        moves   w_bytes, w_bytes
        bmi     @mask_early_ret
        nop
        beq     @mask_early_ret
        nop
        moves   h_gsu, h_gsu
        bmi     @mask_early_ret
        nop
        beq     @mask_early_ret
        nop

        ; 3. Compute base_gx (signed even) and base_gy (signed GSU Y)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_x)
        add     anc_x
        to      base_gx
        add     r0

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_y)
        asr
        to      base_gy
        add     anc_y

        ; 4. Bounding-box cull against [0..255] x [12..87]
        ; gx_max = base_gx + (width_bytes * 8) - 1
        from    w_bytes
        add     w_bytes
        add     r0
        add     r0
        add     base_gx
        to      gx_max
        sub     #1

        moves   gx_max, gx_max
        bmi     @mask_early_ret
        nop
        iwt     tmp, #CB_GSU_SURFACE_W
        from    base_gx
        cmp     tmp
        bge     @mask_early_ret
        nop

        ibt     tmp, #CB_GSU_SURFACE_H
        from    base_gy
        cmp     tmp
        bge     @mask_early_ret
        nop
        from    base_gy
        add     h_gsu
        ibt     tmp, #CB_SPR_TOP_CLIP_GY
        cmp     tmp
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
        sm      (CB_SPR_SCR_SRC_ADDR), mask_addr
        sm      (CB_SPR_SCR_MASK_W), w_bytes
        sm      (CB_SPR_SCR_MASK_H), h_gsu
        sm      (CB_SPR_SCR_Y0), base_gy

        ; Configure horizontal scan direction (Normal vs HFLIP bit 0)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_fl)
        and     #1
        bne     @cfg_hflip
        nop

        ; Normal: start_gx = base_gx (even), step_gx = +2
        sm      (CB_SPR_SCR_MASK_STARTX), base_gx
        ibt     r0, #2
        sm      (CB_SPR_SCR_MASK_STEPX), r0
        bra     @mark_mask_dirty
        nop

@cfg_hflip:
        ; HFLIP: start_gx = gx_max - 1 = base_gx + width_bytes*8 - 2 (even!), step_gx = -2
        from    gx_max
        sub     #1
        sm      (CB_SPR_SCR_MASK_STARTX), r0
        ibt     r0, #<(-2)
        sm      (CB_SPR_SCR_MASK_STEPX), r0

@mark_mask_dirty:
        ; Clamp [base_gx .. gx_max] to [0 .. 255] and mark columns [gx0>>3 .. gx1>>3] dirty
        move    cx0, base_gx
        moves   cx0, cx0
        bpl     @gx0_ok
        nop
        ibt     cx0, #0
@gx0_ok:
        move    cx1, gx_max
        iwt     tmp, #(CB_GSU_SURFACE_W - 1)
        from    cx1
        cmp     tmp
        blt     @gx1_ok
        nop
        move    cx1, tmp
@gx1_ok:
        with    cx0
        lsr
        with    cx0
        lsr
        with    cx0
        lsr
        with    cx1
        lsr
        with    cx1
        lsr
        with    cx1
        lsr
        call    cb_sprite_mark_dirty_cols cx0, cx1

        ; 5. Execute 512B-cached 1-bit Ferrari cutout punch loop
        ibt     r0, #CB_ROM_BANK_MASK_DIR
        romb
        lm      r14, (CB_SPR_SCR_SRC_ADDR)
        lm      plot_y, (CB_SPR_SCR_Y0)
        lm      w_bytes, (CB_SPR_SCR_MASK_W)
        lm      h_gsu, (CB_SPR_SCR_MASK_H)
        lm      start_gx, (CB_SPR_SCR_MASK_STARTX)
        lm      step_gx, (CB_SPR_SCR_MASK_STEPX)

        ibt     r0, #CB_CMODE_PLOT0
        cmode
        ibt     r0, #0
        color

        cache
@mask_row_loop:
        ; Top clip at GSU Y = 12 (screen Y = 24, preserving BG3 top HUD band)
        ibt     tmp, #CB_SPR_TOP_CLIP_GY
        from    plot_y
        cmp     tmp
        bge     @mask_chk_bot
        nop
        with    r14
        add     w_bytes
        bra     @mask_next_row
        nop

@mask_chk_bot:
        ; Bottom clip at GSU Y = 88 (screen Y = 176)
        ibt     tmp, #CB_GSU_SURFACE_H
        from    plot_y
        cmp     tmp
        bge     @mask_rows_done
        nop

        move    cur_gx, start_gx
        move    byte_rem, w_bytes

@mask_byte_loop:
        to      mask_byte
        getb
        inc     r14
        moves   mask_byte, mask_byte
        bne     @mask_byte_nz
        nop

        ; Fast skip empty 0x00 mask byte: cur_gx += 4 * step_gx (+8 or -8)
        from    step_gx
        add     step_gx
        add     r0
        with    cur_gx
        add     r0
        bra     @mask_next_byte
        nop

@mask_byte_nz:
        with    mask_byte
        swap
        ibt     r12, #4
        move    r13, r15
@mask_pair_loop:
        ; Since cur_gx is always even, (cur_gx >> 8) == 0 iff cur_gx is in [0 .. 254]
        from    cur_gx
        hib
        bne     @mask_pair_oob
        nop

        ; Even scanline (2N) bit -> plot at even GSU X = cur_gx
        with    mask_byte
        add     mask_byte
        bcc     @mask_odd_bit
        nop
        move    plot_x, cur_gx
        plot

@mask_odd_bit:
        ; Odd scanline (2N+1) bit -> plot at odd GSU X = cur_gx + 1
        with    mask_byte
        add     mask_byte
        bcc     @mask_adv_pair
        nop
        from    cur_gx
        to      plot_x
        add     #1
        plot
        bra     @mask_adv_pair
        nop

@mask_pair_oob:
        with    mask_byte
        add     mask_byte
        with    mask_byte
        add     mask_byte

@mask_adv_pair:
        with    cur_gx
        add     step_gx
        loop
        nop

@mask_next_byte:
        dec     byte_rem
        bne     @mask_byte_loop
        nop

@mask_next_row:
        inc     plot_y
        dec     h_gsu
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
; In:       proxy_node = proxy node ptr in CB_OBJ_PUNCH_NODES ($B240 + i*8)
; Out:      Overlapping BG1 pixels under vehicle silhouette punched to color 0;
;           CMODE restored to CB_CMODE_NORMAL ($00)
; Clobbers: r0, r1, r2, r4, r6, r12, r13, r14, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_punch_obj_vehicle proxy_node
        register plot_x = r1, plot_y = r2, mul_lo = r4, mul_b = r6
        register ptr, val_a, val_b, cmd_ptr, vis_lw, u_fp_start, gx_base, u_fp, tmp

        ; Fast 3-instruction overlap check: (node.lo & cur_lo) | (node.hi & cur_hi) == 0 -> skip!
        from    proxy_node
        to      ptr
        add     #4
        to      val_a
        ldw     (ptr)                           ; node->col_mask_lo
        lm      r0, (CB_SPR_CUR_DIRTY_LO)
        to      val_a
        and     val_a
        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)                           ; node->col_mask_hi
        lm      r0, (CB_SPR_CUR_DIRTY_HI)
        and     val_b
        or      val_a
        bne     @obj_punch_overlap
        nop
        return

@obj_punch_overlap:
        ; Overlap detected! Load veh_cmd_ptr (cmd_ptr = node->veh_cmd_ptr)
        from    proxy_node
        to      ptr
        add     #2
        to      cmd_ptr
        ldw     (ptr)

        ; Read src_w (+12), src_h (+14), screen_y (+26), dst_h (+6)
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_w
        to      val_a
        ldw     (ptr)
        moves   val_a, val_a
        bmi     @obj_punch_skip
        nop
        beq     @obj_punch_skip
        nop
        sms     (CB_SPR_ZP_SRC_W), val_a

        inc     ptr
        inc     ptr
        to      val_b
        ldw     (ptr)
        moves   val_b, val_b
        bmi     @obj_punch_skip
        nop
        beq     @obj_punch_skip
        nop
        from    val_b
        sub     #1
        sms     (CB_SPR_ZP_SRC_H_M1), r0

        ibt     ptr, #CbObjVehicleCmd::screen_y
        with    ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)                           ; screen_y
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::dst_h
        to      val_b
        ldw     (ptr)                           ; dst_h
        with    val_b
        add     val_a                           ; y_bot_excl

        ; Clip Y to [CB_SPR_TOP_CLIP_Y (24) .. CB_SCREEN_H (176))
        ibt     ptr, #CB_SPR_TOP_CLIP_Y
        from    val_a
        cmp     ptr
        bge     @op_y0_ok
        nop
        move    val_a, ptr
@op_y0_ok:
        iwt     ptr, #CB_SCREEN_H
        from    val_b
        cmp     ptr
        blt     @op_y1_ok
        nop
        move    val_b, ptr
@op_y1_ok:
        from    val_a
        cmp     val_b
        bge     @obj_punch_skip
        nop
        sms     (CB_SPR_ZP_Y0), val_a
        sms     (CB_SPR_ZP_Y1), val_b

        ; Clip logical X to [0 .. CB_LOGICAL_W (128))
        ibt     ptr, #CbObjVehicleCmd::screen_lx
        with    ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)                           ; screen_lx
        ibt     ptr, #CbObjVehicleCmd::punch_lw
        with    ptr
        add     cmd_ptr
        to      val_b
        ldw     (ptr)                           ; punch_lw
        with    val_b
        add     val_a                           ; lx1_excl

        moves   val_a, val_a
        bpl     @op_lx0_ok
        nop
        ibt     val_a, #0
@op_lx0_ok:
        iwt     ptr, #CB_LOGICAL_W
        from    val_b
        cmp     ptr
        blt     @op_lx1_ok
        nop
        move    val_b, ptr
@op_lx1_ok:
        from    val_a
        cmp     val_b
        blt     @op_vis_ok
        nop
@obj_punch_skip:
        return

@op_vis_ok:
        sms     (CB_SPR_ZP_LX0), val_a
        from    val_b
        to      vis_lw
        sub     val_a                           ; vis_lw (>= 1)

        ; Compute initial v_fp = (y0 - screen_y) * v_step
        ibt     ptr, #CbObjVehicleCmd::v_step
        with    ptr
        add     cmd_ptr
        to      mul_b
        ldw     (ptr)
        sms     (CB_SPR_ZP_VSTEP), mul_b
        ibt     ptr, #CbObjVehicleCmd::screen_y
        with    ptr
        add     cmd_ptr
        to      ptr
        ldw     (ptr)
        lms     r0, (CB_SPR_ZP_Y0)
        sub     ptr
        beq     @op_vfp0
        nop
        lmult
        bra     @op_vfp_st
        nop
@op_vfp0:
        ibt     mul_lo, #0
@op_vfp_st:
        sms     (CB_SPR_ZP_VFP), mul_lo

        ; Logical BG1 u_step = native u_step << 1 (2x1 mosaic space)
        ibt     ptr, #CbObjVehicleCmd::u_step
        with    ptr
        add     cmd_ptr
        to      val_a
        ldw     (ptr)
        with    val_a
        add     val_a                           ; u_step_bg1

        ; dx = lx0 - screen_lx -> dx * u_step_bg1 in mul_lo
        ibt     ptr, #CbObjVehicleCmd::screen_lx
        with    ptr
        add     cmd_ptr
        to      ptr
        ldw     (ptr)
        lms     r0, (CB_SPR_ZP_LX0)
        sub     ptr
        beq     @op_ufp0
        nop
        move    mul_b, val_a
        lmult
        bra     @op_ufp_st
        nop
@op_ufp0:
        ibt     mul_lo, #0
@op_ufp_st:

        ; Normal vs HFLIP (flags bit 0)
        ibt     ptr, #CbObjVehicleCmd::flags
        with    ptr
        add     cmd_ptr
        ldw     (ptr)
        and     #CB_SPR_FLAG_HFLIP
        bne     @op_hflip
        nop
        sms     (CB_SPR_ZP_USTEP), val_a
        move    u_fp_start, mul_lo
        bra     @op_rom_cfg
        nop
@op_hflip:
        ibt     r0, #0
        sub     val_a
        sms     (CB_SPR_ZP_USTEP), r0
        lms     r0, (CB_SPR_ZP_SRC_W)
        lob
        swap
        sub     #1
        sub     mul_lo
        bcs     @op_hf_ok
        nop
        ibt     r0, #0
@op_hf_ok:
        move    u_fp_start, r0

@op_rom_cfg:
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_bank
        ldw     (ptr)
        romb
        from    cmd_ptr
        to      ptr
        add     #CbObjVehicleCmd::src_addr
        ldw     (ptr)
        sms     (CB_SPR_ZP_SRC_ADDR), r0

        ; Punch opaque color 0 (CMODE = $01) for every non-zero vehicle texel
        ; (No `cache` here so we never disturb the main blitter's 512B cache!)
        ibt     r0, #CB_CMODE_PLOT0
        cmode
        ibt     r0, #0
        color

        lms     gx_base, (CB_SPR_ZP_LX0)
        with    gx_base
        add     gx_base                         ; base even GSU X = 2 * lx0

@op_row_loop:
        lms     plot_y, (CB_SPR_ZP_Y0)
        lms     r0, (CB_SPR_ZP_Y1)
        from    plot_y
        cmp     r0
        bge     @op_done
        nop

        ; Compute row_ptr = src_addr + min(v_fp >> 8, src_h - 1) * src_w -> val_a
        lms     r0, (CB_SPR_ZP_VFP)
        hib
        lms     tmp, (CB_SPR_ZP_SRC_H_M1)
        cmp     tmp
        blt     @op_v_ok
        nop
        move    r0, tmp
@op_v_ok:
        lms     mul_b, (CB_SPR_ZP_SRC_W)
        lmult
        lms     r0, (CB_SPR_ZP_SRC_ADDR)
        to      val_a
        add     mul_lo

        ; Advance v_fp += v_step (saturate at $FFFF)
        lms     r0, (CB_SPR_ZP_VFP)
        lms     tmp, (CB_SPR_ZP_VSTEP)
        add     tmp
        bcc     @op_vfp_wr
        nop
        iwt     r0, #$FFFF
@op_vfp_wr:
        sms     (CB_SPR_ZP_VFP), r0

        ; GSU X start = gx_base + (sy & 1), GSU Y = sy >> 1
        lms     plot_y, (CB_SPR_ZP_Y0)
        from    plot_y
        and     #1
        to      plot_x
        add     gx_base
        with    plot_y
        lsr

        move    u_fp, u_fp_start
        lms     mul_b, (CB_SPR_ZP_USTEP)
        move    r12, vis_lw
        move    r13, r15
@op_x_loop:
        from    u_fp
        hib
        to      r14
        add     val_a
        to      tmp
        getb
        moves   tmp, tmp
        beq     @op_x_skip
        nop
        plot
        bra     @op_x_adv
        nop
@op_x_skip:
        inc     plot_x
@op_x_adv:
        inc     plot_x
        with    u_fp
        add     mul_b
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
