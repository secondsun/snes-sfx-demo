; ==============================================================================
; cb_sprite_blit.i — 512B-Cached Paired-Scanline (2N / 2N+1) Zoom Blitter &
;                    Top-Level CannonBall Sprite Frame Pipeline
;
; Part of CannonBall-SFX (OutRun Rev B on SuperFX 3 / X-GSU).
; Executes from ROM Bank $03 (GSUCODE) with 0 spills under sfx-optimizer --Werror.
;
; Responsibilities:
;   1. cb_sprite_blit_cmd: Blits unpacked 1B/texel sprites from FX3 linear ROM
;      banks ($48..$6E) into the 256x96 interleaved GSU surface (GSU y = sy>>1,
;      even scanline 2N at GSU x = 2*lx, odd scanline 2N+1 at GSU x = 2*lx + 1)
;      inside a single <=512B cached leaf kernel.
;        - Top vertical clip at Y = 24 (N = 12, preserves BG3 HUD band Y=0..23)
;        - Bottom vertical clip at min(192, cmd.clip_bottom,
;          clip_y[clamp(screen_y + dst_h - 1, 0, 191)]) when CB_SPR_FLAG_CLIP_HILL
;        - Horizontal logical clip lx in [0..127] (all 32 cols 0..31 eligible)
;        - Supports CB_SPR_FLAG_HFLIP ($0001) and CB_SPR_FLAG_SHADOW ($0002)
;   2. cb_sprite_render_frame: Orchestrates differential FB clear, 256-bucket
;      Z-radix OT sort, Far pass (255..z_player+1), cb_punch_ferrari_mask, Near
;      pass (z_player..0), differential dirty-col union, and CB_OUT writeback.
; ==============================================================================

.ifndef ::__CB_SPRITE_BLIT_I__
::__CB_SPRITE_BLIT_I__ = 1

.include "../../include/cb_abi.i"
.include "cb_sprite_ot.i"
.include "cb_sprite_mask.i"

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; cb_sprite_blit_cmd
; Blits a single CbSpriteCmd into the active 256x96 interleaved GSU surface.
; In:       r1 = Bank $70 byte offset of CbSpriteCmd ($A200 + i*32)
; Out:      Pixels plotted; CB_SPR_CUR_DIRTY_LO/HI and CB_SPR_BLIT_COUNT updated
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_blit_cmd
        move    r8, r1

        ; 1. Validate src_w (+16) > 0 and src_h (+18) > 0
        ibt     r1, #CbSpriteCmd::src_w
        from    r1
        to      r1
        add     r8
        to      r2
        ldw     (r1)
        moves   r2, r2
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        sm      (CB_SPR_SCR_SRC_W), r2

        inc     r1
        inc     r1
        to      r3
        ldw     (r1)
        moves   r3, r3
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        from    r3
        sub     #1
        sm      (CB_SPR_SCR_SRC_H_M1), r0

        ; 2. Read flags (+24) and clip_bottom (+26; 0 defaults to 192)
        ibt     r1, #CbSpriteCmd::flags
        with    r1
        add     r8
        to      r9
        ldw     (r1)
        sm      (CB_SPR_SCR_FLAGS), r9

        inc     r1
        inc     r1
        to      r4
        ldw     (r1)
        moves   r4, r4
        bne     @have_clip_bot
        nop
        iwt     r4, #CB_SCREEN_H
        bra     @clip_bot_clamped
        nop

@early_exit_tramp:
        iwt     r15, #blit_done
        nop

@have_clip_bot:
        iwt     r1, #CB_SCREEN_H
        from    r4
        cmp     r1
        blt     @clip_bot_clamped
        nop
        move    r4, r1
@clip_bot_clamped:

        ; 3. Vertical bounds & optional hill-crest clip_y[192] ($70:1C00)
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_y
        to      r5
        ldw     (r1)

        from    r8
        to      r1
        add     #CbSpriteCmd::dst_h
        to      r7
        ldw     (r1)
        moves   r7, r7
        bmi     @early_exit_tramp
        nop
        beq     @early_exit_tramp
        nop
        from    r7
        to      r7
        add     r5                              ; r7 = y_bot_excl = screen_y + dst_h

        from    r9
        and     #CB_SPR_FLAG_CLIP_HILL
        beq     @no_hill_clip
        nop

        ; foot_y = clamp(screen_y + dst_h - 1, 0, 191)
        from    r7
        to      r1
        sub     #1
        moves   r1, r1
        bpl     @foot_nonneg
        nop
        ibt     r1, #0
@foot_nonneg:
        iwt     r2, #(CB_SCREEN_H - 1)
        from    r1
        cmp     r2
        blt     @foot_clamped
        nop
        move    r1, r2
@foot_clamped:
        iwt     r2, #CB_SRAM_CLIP_Y_OFF
        with    r1
        add     r2
        to      r2
        ldb     (r1)                            ; r2 = clip_y[foot_y] (0..192)
        from    r2
        cmp     r4
        bge     @no_hill_clip
        nop
        move    r4, r2
@no_hill_clip:

        ; y0 = max(24, screen_y) -> r2; y1 = min(y_bot_excl, y_end_lim) -> r7
        move    r2, r5
        ibt     r1, #CB_SPR_TOP_CLIP_Y
        from    r2
        cmp     r1
        bge     @y0_ok
        nop
        move    r2, r1
@y0_ok:
        from    r4
        cmp     r7
        bge     @y1_ok
        nop
        move    r7, r4
@y1_ok:
        from    r2
        cmp     r7
        blt     @vert_vis_ok
        nop
        iwt     r15, #blit_done
        nop
@vert_vis_ok:
        sm      (CB_SPR_SCR_Y0), r2
        sm      (CB_SPR_SCR_Y1), r7

        ; 4. Horizontal bounds & logical clip [0 .. 127] (lx1 in [1 .. 128])
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_x
        to      r5
        ldw     (r1)

        from    r8
        to      r1
        add     #CbSpriteCmd::dst_w
        to      r7
        ldw     (r1)
        moves   r7, r7
        bmi     @horiz_culled
        nop
        beq     @horiz_culled
        nop
        from    r7
        to      r7
        add     r5                              ; r7 = screen_x + dst_w

        move    r2, r5
        moves   r2, r2
        bpl     @lx0_ok
        nop
        ibt     r2, #0
@lx0_ok:
        iwt     r1, #CB_LOGICAL_W
        from    r7
        cmp     r1
        blt     @lx1_ok
        nop
        move    r7, r1
@lx1_ok:
        from    r2
        cmp     r7
        blt     @horiz_vis_ok
        nop
@horiz_culled:
        iwt     r15, #blit_done
        nop

@horiz_vis_ok:
        sm      (CB_SPR_SCR_LX0), r2

        ; 5. Mark touched columns [lx0>>2 .. (lx1-1)>>2] in CB_SPR_CUR_DIRTY_LO/HI
        ;    Preserve r8 (cmd_ptr) and r9 (vis_w = lx1 - lx0) across call
        from    r7
        to      r9
        sub     r2                              ; r9 = vis_w (>= 1)

        move    r1, r2
        with    r1
        lsr
        with    r1
        lsr                                     ; r1 = lx0 >> 2 (0..31)

        from    r7
        to      r2
        sub     #1
        with    r2
        lsr
        with    r2
        lsr                                     ; r2 = (lx1 - 1) >> 2 (0..31)
        call    cb_sprite_mark_dirty_cols

        ; Increment blitted sprite counter
        lm      r0, (CB_SPR_BLIT_COUNT)
        inc     r0
        sm      (CB_SPR_BLIT_COUNT), r0

        ; 6. Compute initial v_fp at y0 and u_fp_start at lx0 (Normal / HFLIP)
        ibt     r1, #CbSpriteCmd::u_step
        with    r1
        add     r8
        to      r3
        ldw     (r1)                            ; r3 = u_step

        inc     r1
        inc     r1
        to      r6
        ldw     (r1)                            ; r6 = v_step
        sm      (CB_SPR_SCR_VSTEP), r6

        ; dy = y0 - screen_y (>= 0)
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_y
        to      r1
        ldw     (r1)
        lm      r0, (CB_SPR_SCR_Y0)
        sub     r1
        beq     @vfp_zero
        nop
        moves   r6, r6
        bpl     @vfp_do_lmult
        nop
        sub     #1
        bne     @vfp_sat
        nop
        move    r4, r6
        bra     @vfp_done
        nop
@vfp_do_lmult:
        moves   r0, r0
        bmi     @vfp_sat
        nop
        lmult
        moves   r0, r0
        beq     @vfp_done
        nop
@vfp_sat:
        iwt     r4, #$FFFF
        bra     @vfp_done
        nop
@vfp_zero:
        ibt     r4, #0
@vfp_done:
        sm      (CB_SPR_SCR_VFP), r4

        ; dx = lx0 - screen_x (>= 0) -> dx_off = dx * u_step in r4
        from    r8
        to      r1
        add     #CbSpriteCmd::screen_x
        to      r1
        ldw     (r1)
        lm      r0, (CB_SPR_SCR_LX0)
        sub     r1
        beq     @ufp_off_zero
        nop
        move    r6, r3
        moves   r6, r6
        bpl     @ufp_do_lmult
        nop
        sub     #1
        bne     @ufp_sat
        nop
        move    r4, r6
        bra     @ufp_off_done
        nop
@ufp_do_lmult:
        moves   r0, r0
        bmi     @ufp_sat
        nop
        lmult
        moves   r0, r0
        beq     @ufp_off_done
        nop
@ufp_sat:
        iwt     r4, #$FFFF
        bra     @ufp_off_done
        nop
@ufp_off_zero:
        ibt     r4, #0
@ufp_off_done:

        ; Configure u_fp_start (r7) and u_step_eff (CB_SPR_SCR_USTEP)
        lm      r0, (CB_SPR_SCR_FLAGS)
        and     #CB_SPR_FLAG_HFLIP
        bne     @blit_cfg_hflip
        nop

        sm      (CB_SPR_SCR_USTEP), r3
        move    r7, r4
        bra     @blit_rom_cfg
        nop

@blit_cfg_hflip:
        ; u_step_eff = -u_step; u_fp_start = max(0, (src_w << 8) - 1 - dx_off)
        ibt     r0, #0
        sub     r3
        sm      (CB_SPR_SCR_USTEP), r0

        lm      r0, (CB_SPR_SCR_SRC_W)
        lob
        swap
        sub     #1
        sub     r4
        bcs     @hflip_ufp_ok
        nop
        ibt     r0, #0
@hflip_ufp_ok:
        move    r7, r0

@blit_rom_cfg:
        ; 7. Bind sprite ROM bank (romb) and store src_addr; set CMODE = normal
        from    r8
        to      r1
        add     #CbSpriteCmd::src_bank
        ldw     (r1)
        romb

        from    r8
        to      r1
        add     #CbSpriteCmd::src_addr
        ldw     (r1)
        sm      (CB_SPR_SCR_SRC_ADDR), r0

        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ; r8 = gx_start = 2 * lx0 (even GSU X), r7 = u_fp_start, r9 = vis_w
        lm      r8, (CB_SPR_SCR_LX0)
        with    r8
        add     r8

        ; ======================================================================
        ; 8. Single 512B-Cached Paired-Scanline (2N / 2N+1) Blitter Leaf Kernel
        ;    Span [cb_blit_cache_start .. cb_blit_cache_end] is ~320 B (<= 512 B)
        ; ======================================================================
cb_blit_cache_start:
.export cb_blit_cache_start
        cache

        ; --- Step A: Optional Leading Odd Scanline (when y0 & 1 == 1) ---
        lm      r2, (CB_SPR_SCR_Y0)
        from    r2
        and     #1
        beq     @lead_done
        nop

        ; GSU Y row N = y0 >> 1
        with    r2
        lsr

        ; row_ptr = src_addr + min(v_fp >> 8, src_h - 1) * src_w -> r3
        lm      r0, (CB_SPR_SCR_VFP)
        hib
        lm      r11, (CB_SPR_SCR_SRC_H_M1)
        cmp     r11
        blt     @lead_v_ok
        nop
        move    r0, r11
@lead_v_ok:
        lm      r6, (CB_SPR_SCR_SRC_W)
        lmult
        lm      r0, (CB_SPR_SCR_SRC_ADDR)
        to      r3
        add     r4

        ; Advance v_fp += v_step (saturate at $FFFF)
        lm      r0, (CB_SPR_SCR_VFP)
        lm      r11, (CB_SPR_SCR_VSTEP)
        add     r11
        bcc     @lead_vfp_st
        nop
        iwt     r0, #$FFFF
@lead_vfp_st:
        sm      (CB_SPR_SCR_VFP), r0

        ; Odd scanline plots at odd GSU X = 2*lx + 1 (step +2 via plot + inc r1)
        from    r8
        to      r1
        add     #1
        move    r5, r7
        lm      r6, (CB_SPR_SCR_USTEP)
        move    r12, r9

        lm      r0, (CB_SPR_SCR_FLAGS)
        and     #CB_SPR_FLAG_SHADOW
        bne     @lead_shad
        nop

        move    r13, r15
@lead_x_norm:
        from    r5
        hib
        to      r14
        add     r3
        getc
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop
        bra     @lead_inc_y0
        nop

@lead_shad:
        move    r13, r15
@lead_x_shad:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @lead_sh0
        nop
        ibt     r11, #1
@lead_sh0:
        from    r11
        color
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop

@lead_inc_y0:
        lm      r0, (CB_SPR_SCR_Y0)
        inc     r0
        sm      (CB_SPR_SCR_Y0), r0

@lead_done:
        ; --- Step B: Compute Full (2N, 2N+1) Pair Count & Trailing Even Flag ---
        lm      r2, (CB_SPR_SCR_Y0)             ; Guaranteed EVEN (or == y1)
        lm      r0, (CB_SPR_SCR_Y1)
        sub     r2                              ; r0 = rem_lines >= 0
        move    r11, r0
        and     #1
        sm      (CB_SPR_SCR_TRAIL), r0

        with    r2
        lsr                                     ; r2 = starting GSU Y = y0 >> 1
        from    r11
        lsr                                     ; r0 = pair_cnt = rem_lines >> 1
        sm      (CB_SPR_SCR_PAIR_CNT), r0
        bne     @pair_loop
        nop
        iwt     r15, #@pairs_done
        nop

        ; --- Step C: Hot Paired-Scanline (2N & 2N+1) Outer + Inner Loop ---
@pair_loop:
        ; 1) row_even_ptr -> r3, advance v_fp
        lm      r0, (CB_SPR_SCR_VFP)
        hib
        lm      r11, (CB_SPR_SCR_SRC_H_M1)
        cmp     r11
        blt     @pe_v_ok
        nop
        move    r0, r11
@pe_v_ok:
        lm      r6, (CB_SPR_SCR_SRC_W)
        lmult
        lm      r0, (CB_SPR_SCR_SRC_ADDR)
        to      r3
        add     r4

        lm      r0, (CB_SPR_SCR_VFP)
        lm      r11, (CB_SPR_SCR_VSTEP)
        add     r11
        bcc     @pe_vfp_st
        nop
        iwt     r0, #$FFFF
@pe_vfp_st:
        sm      (CB_SPR_SCR_VFP), r0

        ; 2) row_odd_ptr -> r4 (r6 still holds src_w!), advance v_fp
        hib
        lm      r11, (CB_SPR_SCR_SRC_H_M1)
        cmp     r11
        blt     @po_v_ok
        nop
        move    r0, r11
@po_v_ok:
        lmult
        lm      r0, (CB_SPR_SCR_SRC_ADDR)
        with    r4
        add     r0

        lm      r0, (CB_SPR_SCR_VFP)
        lm      r11, (CB_SPR_SCR_VSTEP)
        add     r11
        bcc     @po_vfp_st
        nop
        iwt     r0, #$FFFF
@po_vfp_st:
        sm      (CB_SPR_SCR_VFP), r0

        ; 3) Inner horizontal loop: plots (2*lx, N) and (2*lx+1, N) sequentially
        move    r1, r8
        move    r5, r7
        lm      r6, (CB_SPR_SCR_USTEP)
        move    r12, r9

        lm      r0, (CB_SPR_SCR_FLAGS)
        and     #CB_SPR_FLAG_SHADOW
        bne     @pair_shad
        nop

        move    r13, r15
@pair_x_norm:
        from    r5
        hib
        to      r14
        add     r3
        getc
        plot
        to      r14
        add     r4
        getc
        plot
        with    r5
        add     r6
        loop
        nop
        bra     @pair_next
        nop

@pair_shad:
        move    r13, r15
@pair_x_shad:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @psh_e0
        nop
        ibt     r11, #1
@psh_e0:
        from    r11
        color
        plot
        to      r14
        add     r4
        to      r11
        getb
        moves   r11, r11
        beq     @psh_o0
        nop
        ibt     r11, #1
@psh_o0:
        from    r11
        color
        plot
        with    r5
        add     r6
        loop
        nop

@pair_next:
        inc     r2
        lm      r0, (CB_SPR_SCR_PAIR_CNT)
        dec     r0
        sm      (CB_SPR_SCR_PAIR_CNT), r0
        beq     @pairs_done
        nop
        iwt     r15, #@pair_loop
        nop

@pairs_done:
        ; --- Step D: Optional Trailing Even Scanline (when rem_lines & 1 == 1) ---
        lm      r0, (CB_SPR_SCR_TRAIL)
        moves   r0, r0
        beq     blit_done
        nop

        ; r2 already equals GSU Y = (y1 - 1) >> 1; compute row_ptr -> r3
        lm      r0, (CB_SPR_SCR_VFP)
        hib
        lm      r11, (CB_SPR_SCR_SRC_H_M1)
        cmp     r11
        blt     @trail_v_ok
        nop
        move    r0, r11
@trail_v_ok:
        lm      r6, (CB_SPR_SCR_SRC_W)
        lmult
        lm      r0, (CB_SPR_SCR_SRC_ADDR)
        to      r3
        add     r4

        ; Even scanline plots at even GSU X = 2*lx (step +2 via plot + inc r1)
        move    r1, r8
        move    r5, r7
        lm      r6, (CB_SPR_SCR_USTEP)
        move    r12, r9

        lm      r0, (CB_SPR_SCR_FLAGS)
        and     #CB_SPR_FLAG_SHADOW
        bne     @trail_shad
        nop

        move    r13, r15
@trail_x_norm:
        from    r5
        hib
        to      r14
        add     r3
        getc
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop
        bra     blit_done
        nop

@trail_shad:
        move    r13, r15
@trail_x_shad:
        from    r5
        hib
        to      r14
        add     r3
        to      r11
        getb
        moves   r11, r11
        beq     @trail_sh0
        nop
        ibt     r11, #1
@trail_sh0:
        from    r11
        color
        plot
        inc     r1
        with    r5
        add     r6
        loop
        nop

cb_blit_cache_end:
.export cb_blit_cache_end

blit_done:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_walk_ot_range
; Walks Z-radix OT buckets from r1 (start_bucket, farthest) down to r2
; (end_bucket, nearest) inclusive, blitting every linked CbSpriteCmd in order.
; In:       r1 = start_bucket (0..255), r2 = end_bucket (0..256)
; Out:      All commands in [end_bucket .. start_bucket] blitted far-to-near
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_walk_ot_range
        from    r1
        cmp     r2
        blt     @walk_ret
        nop

        sm      (CB_SPR_OT_BUCKET_CUR), r1
        sm      (CB_SPR_OT_BUCKET_END), r2

@bucket_loop:
        lm      r1, (CB_SPR_OT_BUCKET_CUR)
        from    r1
        add     r1
        iwt     r2, #CB_SRAM_OT_HEAD_OFF
        with    r2
        add     r0
        to      r1
        ldw     (r2)

@node_loop:
        moves   r1, r1
        beq     @next_bucket
        nop

        ldw     (r1)
        sm      (CB_SPR_OT_NODE_NEXT), r0
        call    cb_sprite_blit_cmd
        lm      r1, (CB_SPR_OT_NODE_NEXT)
        bra     @node_loop
        nop

@next_bucket:
        lm      r1, (CB_SPR_OT_BUCKET_CUR)
        lm      r2, (CB_SPR_OT_BUCKET_END)
        from    r1
        cmp     r2
        beq     @walk_ret
        nop
        dec     r1
        sm      (CB_SPR_OT_BUCKET_CUR), r1
        bra     @bucket_loop
        nop

@walk_ret:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_clamp_z_player
; Loads CannonballSceneDesc::z_player and clamps signed value to [0 .. 255].
; In:       CannonballSceneDesc::z_player at $70:020E
; Out:      r3 = clamped z_player (0..255)
; Clobbers: r0, r3, flags
; ------------------------------------------------------------------------------
function cb_sprite_clamp_z_player
        lm      r3, (CB_SRAM_DESC_OFF + CannonballSceneDesc::z_player)
        moves   r3, r3
        bpl     @zp_nonneg
        nop
        ibt     r3, #0
        return
@zp_nonneg:
        from    r3
        hib
        beq     @zp_ok
        nop
        iwt     r3, #255
@zp_ok:
        return
endfunction

; ------------------------------------------------------------------------------
; cb_sprite_render_frame
; Top-level SuperFX 3 sprite pipeline for CB_CMD_RENDER_FRAME:
;   1. Initializes per-buffer dirty sentinel ($CB52) if needed.
;   2. Optional differential FB clear (cb_sprite_clear_fb) if CB_FLAG_CLEAR_FB.
;   3. If CB_FLAG_DRAW_SPRITES: builds 256-bucket Z-radix OT and runs Far pass
;      (buckets 255 down to z_player + 1).
;   4. If (desc.flags & CB_FLAG_PUNCH_MASK) and (desc.ferrari_mask_fl & 2):
;      runs single-pass cb_punch_ferrari_mask (restores CMODE = $00).
;   5. If CB_FLAG_DRAW_SPRITES: runs Near pass (buckets z_player down to 0).
;   6. Flushes dual 8-pixel plot caches, computes differential dirty union
;      final_dirty = prev_dirty[back_buf] | cur_dirty, updates
;      prev_dirty[back_buf], and writes dirty_lo, dirty_hi, dirty_cnt, spr_cnt,
;      and frame_id to CB_OUT[back_buf].
; In:       CannonballSceneDesc at $70:0200, cb_render_queue at $70:A200
; Out:      Active FB rendered, CB_OUT[back_buf] populated
; Clobbers: r0..r9, r11..r14, flags
; ------------------------------------------------------------------------------
function cb_sprite_render_frame
        call    cb_sprite_init_dirty_if_needed

        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ibt     r0, #0
        sm      (CB_SPR_CUR_DIRTY_LO), r0
        sm      (CB_SPR_CUR_DIRTY_HI), r0
        sm      (CB_SPR_BLIT_COUNT), r0

        ; 1. Optional differential dirty-column FB clear
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @after_clear
        nop
        call    cb_sprite_clear_fb
@after_clear:

        ; 2. Optional OT build + Far pass (255 .. z_player + 1)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_DRAW_SPRITES
        beq     @check_ferrari_mask
        nop

        call    cb_sprite_ot_build
        call    cb_sprite_clamp_z_player
        iwt     r1, #(CB_OT_BUCKETS - 1)
        from    r3
        to      r2
        add     #1
        call    cb_sprite_walk_ot_range

@check_ferrari_mask:
        ; 3. Optional single-pass Ferrari 1-bit cutout mask punch
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_PUNCH_MASK
        beq     @after_ferrari_mask
        nop
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::ferrari_mask_fl)
        and     #2
        beq     @after_ferrari_mask
        nop
        call    cb_punch_ferrari_mask
@after_ferrari_mask:

        ; 4. Optional Near pass (z_player .. 0)
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_DRAW_SPRITES
        beq     @finalize_frame
        nop

        call    cb_sprite_clamp_z_player
        move    r1, r3
        ibt     r2, #0
        call    cb_sprite_walk_ot_range

@finalize_frame:
        ; 5. Restore CMODE = normal (dual rpix flush runs at top-level GSU stop)
        ibt     r0, #CB_CMODE_NORMAL
        cmode

        ; 6. Compute final_dirty = prev_dirty[back_buf] | cur_dirty,
        ;    update prev_dirty[back_buf], and populate CB_OUT[back_buf]
        lm      r4, (CB_SPR_CUR_DIRTY_LO)
        lm      r5, (CB_SPR_CUR_DIRTY_HI)

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::back_buf)
        and     #1
        bne     @fin_buf1
        nop

        lm      r1, (CB_SPR_PREV_DIRTY_LO0)
        lm      r2, (CB_SPR_PREV_DIRTY_HI0)
        with    r1
        or      r4
        with    r2
        or      r5

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd0
        nop
        sm      (CB_SPR_PREV_DIRTY_LO0), r4
        sm      (CB_SPR_PREV_DIRTY_HI0), r5
        bra     @write_out0
        nop
@no_clr_upd0:
        sm      (CB_SPR_PREV_DIRTY_LO0), r1
        sm      (CB_SPR_PREV_DIRTY_HI0), r2
@write_out0:
        iwt     r9, #CB_SRAM_OUT0_OFF
        bra     @emit_out_fields
        nop

@fin_buf1:
        lm      r1, (CB_SPR_PREV_DIRTY_LO1)
        lm      r2, (CB_SPR_PREV_DIRTY_HI1)
        with    r1
        or      r4
        with    r2
        or      r5

        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::flags)
        and     #CB_FLAG_CLEAR_FB
        beq     @no_clr_upd1
        nop
        sm      (CB_SPR_PREV_DIRTY_LO1), r4
        sm      (CB_SPR_PREV_DIRTY_HI1), r5
        bra     @write_out1
        nop
@no_clr_upd1:
        sm      (CB_SPR_PREV_DIRTY_LO1), r1
        sm      (CB_SPR_PREV_DIRTY_HI1), r2
@write_out1:
        iwt     r9, #CB_SRAM_OUT1_OFF

@emit_out_fields:
        ; Write final_dirty (r1 = lo, r2 = hi) to CB_OUT[back_buf]
        iwt     r6, #CB_OUT_DIRTY_LO_OFF
        with    r6
        add     r9
        from    r1
        stw     (r6)
        inc     r6
        inc     r6
        from    r2
        stw     (r6)

        ; Compute popcount32(final_lo, final_hi) -> r3
        call    cb_sprite_popcount32
        iwt     r6, #CB_OUT_DIRTY_CNT_OFF
        with    r6
        add     r9
        from    r3
        stw     (r6)

        ; Write blitted sprite count -> CB_OUT_SPR_CNT_OFF
        lm      r0, (CB_SPR_BLIT_COUNT)
        iwt     r6, #CB_OUT_SPR_CNT_OFF
        with    r6
        add     r9
        stw     (r6)

        ; Echo frame_id -> CB_OUT_FRAME_ID_OFF
        lm      r0, (CB_SRAM_DESC_OFF + CannonballSceneDesc::frame_id)
        iwt     r6, #CB_OUT_FRAME_ID_OFF
        with    r6
        add     r9
        stw     (r6)

        return
endfunction

.endif ; __CB_SPRITE_BLIT_I__
