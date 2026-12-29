; ==============================================================================
; X-GSU/common/cpu_macros.i — Shared 65816 / S-CPU macros for SuperFX projects
;
; Consolidates GSU register setup, execution control, and hardware-safe
; GSURAM ($70xxxx) -> VRAM DMA helpers previously duplicated across
; IsoEngine, StarshipMap, RamMapDemo, and ProtagonistRoom.
; ==============================================================================
.ifndef ::__XGSU_CPU_MACROS_DEFINED__
::__XGSU_CPU_MACROS_DEFINED__ = 1

; Configures GSU control registers.
; In:       pbr     = GSU program bank (e.g. $70 for GSURAM, $03 for ROM)
;           rombr   = initial GSU ROM bank (optional; omit to leave unchanged)
;           scbr_addr = screenbuffer base address in GSURAM (e.g. screenbuffer),
;                       divided by $400 for GSU_SCBR (pass 0 to skip)
;           scmr    = GSU_SCMR value (e.g. %00011101 for 4bpp 160-line + RON/RAN)
;           cfgr    = GSU_CFGR value (optional; default %10100000: IRQ mask + HS mult)
;           clsr    = GSU_CLSR value (optional; default $01: 21.47 MHz)
; Clobbers: A (8-bit)
.macro sfx_init_gsu pbr, rombr, scbr_addr, scmr, cfgr, clsr
        lda     #(pbr)
        sta     GSU_PBR
.ifnblank rombr
        lda     #(rombr)
        sta     GSU_ROMBR
.endif
.ifnblank scbr_addr
        lda     #(.loword(scbr_addr) / $400)
        sta     GSU_SCBR
.endif
        lda     #(scmr)
        sta     GSU_SCMR
.ifnblank cfgr
        lda     #(cfgr)
.else
        lda     #%10100000      ; GSU IRQ masked, High-Speed Multiply enabled
.endif
        sta     GSU_CFGR
.ifnblank clsr
        lda     #(clsr)
.else
        lda     #$01            ; 21.47 MHz clock speed
.endif
        sta     GSU_CLSR
.endmac

; Starts GSU execution at entry_label (defaults to GSU_Code).
; Clobbers: None (registers preserved via RW_push/RW_pull)
.macro sfx_gsu_start entry_label
        RW_push set:a16
.ifnblank entry_label
        lda     #.loword(entry_label)
.else
        lda     #.loword(GSU_Code)
.endif
        sta     GSU_R15
        RW_pull
.endmac

; Stops GSU execution by clearing GSU_SFR.
; Clobbers: None (registers preserved via RW_push/RW_pull)
.macro sfx_gsu_stop
        RW_push set:a16
        lda     #$0000
        sta     GSU_SFR
        RW_pull
.endmac

; Tests whether the GSU is currently running (Z=1 if idle, Z=0 if running).
; Clobbers: A (8-bit), Flags
.macro sfx_gsu_running
        lda     GSU_SFR
        and     #%00100000
.endmac

; Returns from a libSFX VBlank NMI trampoline.
.macro sfx_end_vblank
        rtl
.endmac

; Hardware-safe DMA transfer from GSURAM ($70xxxx) to VRAM while the GSU is idle.
; Temporarily clears GSU_SCMR (releasing RAN so S-CPU can read bank $70), runs
; VRAM_memcpy, and optionally restores GSU_SCMR.
; In:       vram_dst     = VRAM destination byte address
;           gsu_src      = GSURAM source label (24-bit address in bank $70)
;           size_bytes   = transfer length in bytes
;           restore_scmr = optional GSU_SCMR value to restore after DMA
; Clobbers: A, X, Y (via VRAM_memcpy)
.macro sfx_dma_vram_from_gsuram vram_dst, gsu_src, size_bytes, restore_scmr
        stz     GSU_SCMR
        VRAM_memcpy vram_dst, gsu_src, size_bytes
.ifnblank restore_scmr
        lda     #(restore_scmr)
        sta     GSU_SCMR
.endif
.endmac

; Performs the 4-way double-buffered half-frame VRAM DMA flip used by
; IsoEngine, StarshipMap, RamMapDemo, and ProtagonistRoom.
; Call from VBLANK when the GSU is idle (with GSU_SCMR already cleared or
; using restore_scmr to re-acquire RAN/RON before restarting the GSU).
; In:       screen1_vram  = VRAM base for buffer 1
;           screen2_vram  = VRAM base for buffer 2
;           src_buf       = GSURAM source half-screen buffer
;           half_len      = half-screen byte count
;           screen_sel_zp = ZP byte selecting active VRAM buffer (0 or 1)
;           buf_pos_zp    = ZP byte selecting half (0 or 1)
;           gsu_half_sym  = GSURAM symbol storing current half for GSU
;           scmr_val      = GSU_SCMR value to restore before sfx_gsu_start
;           entry_label   = GSU entry point label (optional; defaults to GSU_Code)
.macro sfx_vram_double_buffer_flip screen1_vram, screen2_vram, src_buf, half_len, screen_sel_zp, buf_pos_zp, gsu_half_sym, scmr_val, entry_label
        .local dbf_screen2, dbf_s1_half, dbf_s2_start
        lda     z:screen_sel_zp
        beq     :+
        jmp     dbf_screen2
:
        ; --- Screen 1 ---
        lda     z:buf_pos_zp
        beq     :+
        jmp     dbf_s1_half
:
        sfx_dma_vram_from_gsuram screen1_vram, src_buf, half_len, scmr_val
        lda     #$01
        sta     z:buf_pos_zp
        sta     f:gsu_half_sym
        sfx_gsu_start entry_label
        sfx_end_vblank
dbf_s1_half:
        sfx_dma_vram_from_gsuram (screen1_vram + half_len), src_buf, half_len, scmr_val
        stz     z:buf_pos_zp
        lda     #$00
        sta     f:gsu_half_sym
        lda     #$01
        sta     z:screen_sel_zp
        lda     #bg12nba(screen1_vram, 0)
        sta     BG12NBA
        sfx_gsu_start entry_label
        sfx_end_vblank
dbf_screen2:
        ; --- Screen 2 ---
        lda     z:buf_pos_zp
        bne     :+
        jmp     dbf_s2_start
:
        sfx_dma_vram_from_gsuram (screen2_vram + half_len), src_buf, half_len, scmr_val
        stz     z:buf_pos_zp
        lda     #$00
        sta     f:gsu_half_sym
        stz     z:screen_sel_zp
        lda     #bg12nba(screen2_vram, 0)
        sta     BG12NBA
        sfx_gsu_start entry_label
        sfx_end_vblank
dbf_s2_start:
        sfx_dma_vram_from_gsuram screen2_vram, src_buf, half_len, scmr_val
        lda     #$01
        sta     z:buf_pos_zp
        sta     f:gsu_half_sym
        sfx_gsu_start entry_label
        sfx_end_vblank
.endmac

.endif
