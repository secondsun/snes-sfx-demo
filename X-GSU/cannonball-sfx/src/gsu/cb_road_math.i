; ==============================================================================
; cb_road_math.i — Clean-Room FX3 Fixed-Point & Integer Division Helpers for ORoad
;
; Included inside cb_road_setup_x_data's single 512-byte CBR window so all hot
; leaf loops (isqrt32, sdiv32_16, div_recip8, interp_seg) execute in 1-cycle
; instruction cache residency with zero per-call cache flushes!
; ==============================================================================

.ifndef ::__CB_ROAD_MATH_DEFINED__
::__CB_ROAD_MATH_DEFINED__ = 1

.segment "GSUCODE"

; ------------------------------------------------------------------------------
; Cold/Non-Loop Road Math Helpers (Reside OUTSIDE the 512B spline-walk window)
; ------------------------------------------------------------------------------

; ------------------------------------------------------------------------------
; cb_road_isqrt32
; Exact 16-iteration restoring binary integer square root matching math.isqrt().
; Called ONCE per road_x miss (before spline walk cache warm).
; In:       n_hi, n_lo = unsigned 32-bit radicand
; Out:      root = floor(sqrt(N))
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_road_isqrt32 n_hi, n_lo : root
        register rem_hi, rem_lo, trial_hi, trial_lo

        ibt     root, #0
        ibt     rem_hi, #0
        ibt     rem_lo, #0

        iwt     r12, #16
        move    r13, r15
        with    n_lo
        add     n_lo
        with    n_hi
        adc     n_hi
        with    rem_lo
        adc     rem_lo
        with    rem_hi
        adc     rem_hi

        with    n_lo
        add     n_lo
        with    n_hi
        adc     n_hi
        with    rem_lo
        adc     rem_lo
        with    rem_hi
        adc     rem_hi

        with    root
        add     root

        ibt     trial_hi, #0
        from    root
        to      trial_lo
        add     root
        with    trial_hi
        adc     #0
        with    trial_lo
        or      #1

        from    rem_lo
        sub     trial_lo
        move    trial_lo, r0
        from    rem_hi
        sbc     trial_hi
        bcc     @isqrt_skip
        nop
        move    rem_hi, r0
        move    rem_lo, trial_lo
        inc     root
@isqrt_skip:
        loop
        nop

        return  root
endfunction

; ------------------------------------------------------------------------------
; cb_road_div_recip8
; Fast exact signed 16-by-8 truncating division cdiv(num16, steps8) for steps8
; in 1..255 using gsu_recip.i::reciprocal_lookup_rom + 1-step remainder check.
; In:       num = signed 16-bit dividend, den = unsigned 8-bit divisor (1..255)
; Out:      quot = signed 16-bit quotient cdiv(num, den)
; Clobbers: r0, r4, r6, r14, allocated registers, flags (sets ROMBR = $03)
; ------------------------------------------------------------------------------
function cb_road_div_recip8 num, den : quot
        register mul_b = r6, mul_lo = r4
        register orig_num, abs_q, cmp_tmp

        moves   r0, num
        beq     @dr8_zero
        nop
        moves   r0, den
        bne     @dr8_nz
        nop
@dr8_zero:
        ibt     quot, #0
        return  quot

@dr8_nz:
        move    orig_num, num
        moves   r0, num
        bpl     @dr8_abs_ok
        nop
        with    num
        not
        inc     num
@dr8_abs_ok:

        ibt     cmp_tmp, #1
        from    den
        cmp     cmp_tmp
        bne     @dr8_chk2
        nop
        move    abs_q, num
        bra     @dr8_apply_sign
        nop

@dr8_chk2:
        ibt     cmp_tmp, #2
        from    den
        cmp     cmp_tmp
        bne     @dr8_lut
        nop
        from    num
        to      abs_q
        lsr
        bra     @dr8_apply_sign
        nop

@dr8_lut:
        reciprocal_lookup_rom den, mul_b
        from    num
        to      abs_q
        lmult

        move    mul_b, den
        from    abs_q
        lmult

        from    num
        cmp     mul_lo
        bcs     @dr8_chk_inc
        nop
        dec     abs_q
        bra     @dr8_apply_sign
        nop

@dr8_chk_inc:
        from    num
        sub     mul_lo
        cmp     den
        bcc     @dr8_apply_sign
        nop
        inc     abs_q

@dr8_apply_sign:
        moves   r0, orig_num
        bpl     @dr8_pos
        nop
        from    abs_q
        not
        add     #1
        move    quot, r0
        return  quot

@dr8_pos:
        move    quot, abs_q
        return  quot
endfunction

; ------------------------------------------------------------------------------
; cb_road_interp_seg (inlined by sfx-optimizer inside _cb_road_spline_walk_cached)
; Cached inner scanline curve segment stepper (up to 133 steps per segment).
; In:       xinc = fixed step per scanline, steps = curve_steps
; Out:      term = 0 (continue outer walk) or 1 (done/terminated)
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
inline function cb_road_interp_seg xinc, steps : term
        register cur_x, scanline, ptr, min_x, max_x

        move    r12, steps
        inc     r12                             ; r12 = curve_steps + 1
        lms     cur_x, (CB_ZP_CURVE_INC_OLD)    ; cur_x
        lms     scanline, (CB_ZP_SCANLINE)      ; scanline (447..0)

        from    scanline
        add     scanline
        iwt     ptr, #CB_SCR_ROAD_X
        with    ptr
        add     r0

        iwt     min_x, #$CE00                   ; -$3200
        iwt     max_x, #$3200                   ; +$3200

        move    r13, r15
        with    cur_x
        add     xinc

        from    cur_x
        cmp     min_x
        blt     @seg_term
        nop
        from    max_x
        cmp     cur_x
        blt     @seg_term
        nop

        from    cur_x
        stw     (ptr)
        dec     ptr
        dec     ptr
        dec     scanline
        bmi     @seg_term
        nop

        loop
        nop

        sms     (CB_ZP_SCANLINE), scanline
        ibt     term, #0
        return  term

@seg_term:
        ibt     term, #1
        return  term
endfunction

; ==============================================================================
; Single 512B-Cached Spline-Walk Window (spans cb_road_math.i -> cb_road_curve.i)
; Houses: cb_road_sdiv32_16 + _cb_road_spline_walk_cached (with inlined interp_seg
;         & inline pair read, <= 512 B!)
; ==============================================================================
.align 16
cb_road_spline_cache_start:
.export cb_road_spline_cache_start
cb_road_spline_cache_prime:
        cache
        jmp     r11
        nop

; ------------------------------------------------------------------------------
; cb_road_sdiv32_16
; Exact C++/68000 truncating signed 32-by-16 integer division: s16(cdiv(num, den)).
; Fast-paths num == 0 in 5 cycles (eliminates 33 divisions on straightaways!).
; In:       num_hi, num_lo = signed 32-bit numerator, den = signed 16-bit divisor
; Out:      quot = signed 16-bit quotient s16(cdiv(num, den)) (0 if den == 0)
; Clobbers: r0, r12, r13, allocated registers, flags
; ------------------------------------------------------------------------------
function cb_road_sdiv32_16 num_hi, num_lo, den : quot
        register sign_flag, rem

        from    num_hi
        or      num_lo
        beq     @sdiv_ret0
        nop
        moves   r0, den
        bne     @sdiv_nz
        nop
@sdiv_ret0:
        ibt     quot, #0
        return  quot

@sdiv_nz:
        from    num_hi
        to      sign_flag
        xor     den

        moves   r0, num_hi
        bpl     @num_pos
        nop
        with    num_lo
        not
        with    num_hi
        not
        with    num_lo
        add     #1
        with    num_hi
        adc     #0
@num_pos:

        moves   r0, den
        bpl     @den_pos
        nop
        with    den
        not
        inc     den
@den_pos:

        from    num_hi
        cmp     den
        bcc     @rem_ready
        nop

        ibt     rem, #0
        ibt     r12, #16
        move    r13, r15
        with    num_hi
        add     num_hi
        with    rem
        adc     rem
        bcs     @hi_sub
        nop
        from    rem
        cmp     den
        bcc     @hi_next
        nop
@hi_sub:
        with    rem
        sub     den
@hi_next:
        loop
        nop
        move    num_hi, rem

@rem_ready:
        move    rem, num_hi
        ibt     quot, #0
        ibt     r12, #16
        move    r13, r15
        with    quot
        add     quot
        with    num_lo
        add     num_lo
        with    rem
        adc     rem
        bcs     @lo_sub
        nop
        from    rem
        cmp     den
        bcc     @lo_next
        nop
@lo_sub:
        with    rem
        sub     den
        inc     quot
@lo_next:
        loop
        nop

        moves   r0, sign_flag
        bpl     @quo_pos
        nop
        from    quot
        not
        to      quot
        add     #1
@quo_pos:
        return  quot
endfunction

.endif ; __CB_ROAD_MATH_DEFINED__
