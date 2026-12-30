; ==============================================================================
; BadAppleDemo — 256x192 30 fps MSU-1 + SuperFX RNC Streaming Player
;
; Video:  BadAppleDemo.msu  (BAP1 container: frame table + per-frame RNC Method 1
;                            256x192 1bpp chunks pre-ordered into 8x8 SNES tiles)
; Audio:  BadAppleDemo-1.pcm (44.1 kHz 16-bit stereo PCM, MSU1 header)
;
; Zero-expansion upload:
;   S-CPU DMAs only bp0 (6,144 B/frame) via single-byte VMDATAL DMA (VMAIN=$00)
;   into double-buffered VRAM ($0000 / $4000 byte addr) while bp1 stays 0 forever.
;   Two 3,072-byte halves upload across 2 NTSC VBlanks for locked 30.0 fps.
;
; If MSU-1 or BadAppleDemo.msu / Track 1 is missing, displays a full-screen
; "MSU-1 REQUIRED" alert (matching cannonball-sfx) and halts.
; ==============================================================================

.include "libSFX.i"
.include "../common/cpu_macros.i"
.include "../snes_ui/ui_font_tiles.i"

.import GSU_Code
.import GSU_SecondHalf
.import HALF_READY
.import RNC_SRC_BUF
.import FRAME_BUF
.import __SMPCODE_LOAD__, __SMPCODE_RUN__, __SMPCODE_SIZE__

; VRAM layout (byte addresses)
VRAM_SCREEN_1      = $0000              ; 768 2bpp tiles ($0000..$2FFF byte, $0000..$17FF word)
VRAM_SCREEN_2      = $4000              ; 768 2bpp tiles ($4000..$6FFF byte, $2000..$37FF word)
VRAM_TILEMAP       = $8000              ; BG1 32x32 tilemap ($8000..$87FF byte, $4000..$43FF word)
VRAM_ALERT_FONT    = $2000              ; BG3 font tiles (only used on MSU-1 error screen)
VRAM_ALERT_MAP     = $3000              ; BG3 tilemap (only used on MSU-1 error screen)

HALF_BYTES         = 3072               ; 6,144 / 2 bytes per VBlank half-transfer
HALF_WORDS         = $0C00              ; 3,072 words (1 bp0 byte = 1 VRAM word)
GSU_SCMR_CFG       = %00011000          ; RON=1, RAN=1 (no bitmap mode needed)
MSU_AUDIO_ERR      = $08
MSU_DATA_BUSY      = $80

.segment "ZEROPAGE"
frame_phase:        .res 1              ; 0 = upload half 0, 1 = upload half 1 + flip + request fetch
VRAM_screen_select: .res 1              ; 0 = displaying screen 1 (write screen 2), 1 = vice versa
need_next_frame:   .res 1               ; 1 = main loop should fetch next frame from MSU-1 & start GSU
msu_busy:          .res 1               ; 1 = main loop is copying MSU-1 data to $70 (do not touch GSU_SCMR)
frame_idx:         .res 2               ; Video frame currently being fetched/decoded
target_frame_idx:  .res 2               ; Real-time 30 fps frame index locked to audio clock
frame_count:       .res 2               ; Total frames from BAP1 header (low 16 bits)
cur_comp_size:       .res 2             ; Compressed byte length of fetched frame
tmp_seek:            .res 4             ; Scratch 32-bit MSU_SEEK value
table_cached_frames: .res 2             ; Frame-table entries cached in EXRAM ($7F:0000, max 8191)
cur_msu_pos:         .res 4             ; Current 32-bit MSU_READ stream offset ($FFFFFFFF = invalid)

.segment "CODE"
Main:
        RW_forced a8i16
        lda     #$80
        pha
        plb

        ; Ensure forced blank while initializing
        lda     #inidisp(OFF, DISP_BRIGHTNESS_MAX)
        sta     INIDISP

        ; Scrub and unmute the S-DSP (FLG=$20: RESET=0, MUTE=0, ECEN=1).
        ; On real SNES / FXPAK Pro hardware, cold-boot FLG=$E0 asserts S-DSP
        ; Pin 39 (/MUTE), which clamps the analog mixer and silences MSU-1
        ; cartridge audio on pins 31 & 62.
        SMP_ready
        SMP_exec __SMPCODE_RUN__, __SMPCODE_LOAD__, __SMPCODE_SIZE__, __SMPCODE_RUN__
        ldx     #$55AA
@wait_smp_unmute:
        cpx     SMPIO0
        bne     @wait_smp_unmute

        ; Detect MSU-1 hardware signature "S-MSU1" at $2002..$2007
        jsr     msu_verify_all
        bcs     @msu_ok
        jmp     show_msu_required

@msu_ok:
        ; Copy WRAM-resident handlers (GSUCODE runs cached directly from ROM3)
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__

        ; Cache BAP1 frame offset table in EXRAM ($7F:0000) so sequential
        ; 30 fps video playback issues 0 MSU_SEEKs/frame on FXPAK Pro.
        jsr     msu_cache_frame_table

        ; Zero VRAM $0000..$FFFF so bp1 (high byte of every 2bpp word) stays $00 forever
        VRAM_memset $0000, $FFFF, $00
        VRAM_memcpy VRAM_TILEMAP, Tilemap, (Tilemap_end - Tilemap)

        ; 2-color palette: index 0 = black ($0000), index 1 = white ($7FFF)
        stz     CGADD
        stz     CGDATA
        stz     CGDATA
        lda     #$FF
        sta     CGDATA
        lda     #$7F
        sta     CGDATA

        ; Configure GSU: PBR=$03 (cached ROM3!), ROMBR=$00, no bitmap, RON+RAN, 21.47 MHz
        sfx_init_gsu $03, $00, , GSU_SCMR_CFG

        ; Kick off frame 0 fetch + decompress before enabling display
        stz     z:frame_idx
        stz     z:frame_idx + 1
        stz     z:target_frame_idx
        stz     z:target_frame_idx + 1
        stz     z:frame_phase
        stz     z:VRAM_screen_select
        stz     z:need_next_frame
        stz     z:msu_busy
        jsl     msu_fetch_and_start_gsu_far

        ; Wait for frame 0 (first half + second half) before enabling display
@wait_f0_h1:
        sfx_gsu_running
        bne     @wait_f0_h1
        sfx_gsu_start GSU_SecondHalf
@wait_f0_h2:
        sfx_gsu_running
        bne     @wait_f0_h2

        ; Upload full frame 0 (6,144 bytes bp0) into VRAM_SCREEN_1
        stz     GSU_SCMR
        lda     #$00                    ; VMAIN: increment VMADD on $2118 (VMDATAL) write
        sta     VMAINC
        ldx     #(VRAM_SCREEN_1 >> 1)
        stx     VMADDL
        lda     #$00                    ; DMAP0: 1-byte, increment A-bus, CPU->PPU
        sta     DMAP0
        lda     #$18                    ; BBAD0: VMDATAL ($2118)
        sta     BBAD0
        ldx     #.loword(FRAME_BUF)
        stx     A1T0L
        lda     #^FRAME_BUF
        sta     A1B0
        ldx     #6144
        stx     DAS0L
        lda     #$01
        sta     MDMAEN
        lda     #GSU_SCMR_CFG
        sta     GSU_SCMR

        ; Advance to frame 1 and start GSU decoding frame 1 while frame 0 displays
        ldx     #$0001
        stx     z:frame_idx
        stx     z:target_frame_idx
        jsl     msu_fetch_and_start_gsu_far

        ; Start MSU-1 Track 1 playback now that S-DSP is unmuted and Frame 0 is ready
        lda     #$FF
        sta     MSU_VOLUME
        lda     #$03                    ; Play + loop
        sta     MSU_CONTROL

        jml     __MAIN_LOOP_RUN__

; Verifies "S-MSU1", checks BAP1 header in BadAppleDemo.msu, and starts Track 1.
; Out: C=1 if OK, C=0 if missing/invalid.
msu_verify_all:
        lda     MSU_ID
        cmp     #'S'
        beq     :+
        jmp     @fail
:
        lda     MSU_ID + 1
        cmp     #'-'
        beq     :+
        jmp     @fail
:
        lda     MSU_ID + 2
        cmp     #'M'
        beq     :+
        jmp     @fail
:
        lda     MSU_ID + 3
        cmp     #'S'
        beq     :+
        jmp     @fail
:
        lda     MSU_ID + 4
        cmp     #'U'
        beq     :+
        jmp     @fail
:
        lda     MSU_ID + 5
        cmp     #'1'
        beq     :+
        jmp     @fail
:

        ; Seek to offset 0 of BadAppleDemo.msu and verify magic "BAP1"
        stz     MSU_SEEK
        stz     MSU_SEEK + 1
        stz     MSU_SEEK + 2
        stz     MSU_SEEK + 3
@wait_hdr:
        lda     MSU_STATUS
        bmi     @wait_hdr
        lda     MSU_READ
        cmp     #'B'
        beq     :+
        jmp     @fail
:
        lda     MSU_READ
        cmp     #'A'
        beq     :+
        jmp     @fail
:
        lda     MSU_READ
        cmp     #'P'
        beq     :+
        jmp     @fail
:
        lda     MSU_READ
        cmp     #'1'
        beq     :+
        jmp     @fail
:

        ; Read uint32 LE frame_count (use low 16 bits)
        lda     MSU_READ
        sta     z:frame_count
        lda     MSU_READ
        sta     z:frame_count + 1
        lda     MSU_READ                ; discard upper 16 bits
        lda     MSU_READ
        lda     z:frame_count
        ora     z:frame_count + 1
        bne     :+
        jmp     @fail
:

        ; Verify Track 1 (BadAppleDemo-1.pcm) exists and preload buffer cleanly
        ; (playback begins once S-DSP is unmuted and Frame 0 is ready in VRAM)
        stz     MSU_CONTROL
        ldx     #$0001
        stx     MSU_TRACK
@wait_trk:
        lda     MSU_STATUS
        and     #$40                    ; AUDIO_BUSY
        bne     @wait_trk
        lda     MSU_STATUS
        and     #MSU_AUDIO_ERR
        beq     :+
        jmp     @fail
:
        sec
        rts
@fail:
        clc
        rts

; Caches up to 8,191 BAP1 frame-table entries (65,528 B max) into EXRAM
; ($7F:0000) in 4 KB DATA_BUSY-paced DMA chunks. Eliminates per-frame table
; seeks during playback so FXPAK Pro streams .msu sequentially without
; contending with 44.1 kHz MSU-1 DAC audio refills.
; Clobbers: A, X, Y (a8i16, DB=$80)
msu_cache_frame_table:
        RW_forced a8i16
        RW a16
        lda     z:frame_count
        cmp     #$1FFF
        bcc     :+
        lda     #$1FFF
:       sta     z:table_cached_frames
        asl     a
        asl     a
        asl     a                       ; remaining bytes = entries * 8 (<= $FFF8)
        tay
        lda     #$0010                  ; BAP1 frame table starts at byte offset 16
        sta     z:tmp_seek
        stz     z:tmp_seek + 2
        RW a8

        ; Point WRAM data port ($2180) to EXRAM $7F:0000
        stz     WMADDL
        stz     WMADDM
        lda     #$01                    ; Bank $7F
        sta     WMADDH

@chunk_loop:
        cpy     #$0000
        beq     @done

        ; Flow-controlled seek before each <= 4 KB chunk (safe on all SD cards)
        lda     z:tmp_seek
        sta     MSU_SEEK
        lda     z:tmp_seek + 1
        sta     MSU_SEEK + 1
        lda     z:tmp_seek + 2
        sta     MSU_SEEK + 2
        lda     z:tmp_seek + 3
        sta     MSU_SEEK + 3
@wait_chunk:
        lda     MSU_STATUS
        bmi     @wait_chunk

        ; X = min(Y, 4096)
        cpy     #$1000
        bcc     @last_chunk
        ldx     #$1000
        bra     @do_dma
@last_chunk:
        tyx
@do_dma:
        stx     z:cur_comp_size         ; Save chunk size (1..$1000)
        stx     DAS0L
        lda     #(DMA_DIR_MEM_TO_PPU | DMA_FIXED | DMA_TRANS_1)
        sta     DMAP0
        lda     #<WMDATA
        sta     BBAD0
        ldx     #MSU_READ               ; Fixed A-bus $00:2001 (MSU_READ)
        stx     A1T0L
        stz     A1B0
        lda     #$01
        sta     MDMAEN

        RW a16
        lda     z:tmp_seek
        clc
        adc     z:cur_comp_size
        sta     z:tmp_seek
        lda     z:tmp_seek + 2
        adc     #$0000
        sta     z:tmp_seek + 2
        tya
        sec
        sbc     z:cur_comp_size
        tay
        RW a8
        jmp     @chunk_loop

@done:
        ; Force initial seek to Frame 0 payload on first fetch
        lda     #$FF
        sta     z:cur_msu_pos
        sta     z:cur_msu_pos + 1
        sta     z:cur_msu_pos + 2
        sta     z:cur_msu_pos + 3
        rts

; ==============================================================================
; "MSU-1 REQUIRED" Boot Alert Screen (BG3, matching cannonball-sfx)
; ==============================================================================
show_msu_required:
        VRAM_memset $0000, $8000, $00
        VRAM_memcpy VRAM_ALERT_FONT, ui_font_tiles, (ui_font_tiles_end - ui_font_tiles)

        ; Alert palette (deep crimson fill, white/yellow text)
        stz     CGADD
        lda     #$00
        sta     CGDATA
        lda     #$00
        sta     CGDATA
        lda     #$10                    ; dark crimson
        sta     CGDATA
        lda     #$00
        sta     CGDATA
        lda     #$DF                    ; amber
        sta     CGDATA
        lda     #$11
        sta     CGDATA
        lda     #$FF                    ; bright yellow
        sta     CGDATA
        lda     #$1B
        sta     CGDATA

        ; Mode 0, BG1 uses VRAM_ALERT_FONT/MAP
        lda     #bgmode(BG_MODE_0, BG3_PRIO_NORMAL, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(VRAM_ALERT_MAP, SC_SIZE_32X32)
        sta     BG1SC
        lda     #bg12nba(VRAM_ALERT_FONT, 0)
        sta     BG12NBA
        lda     #tm(ON, OFF, OFF, OFF, OFF)
        sta     TM

        ldx     #.loword(str_msu_title)
        ldy     #(8 * 32 + 9)
        jsr     puts_vram
        ldx     #.loword(str_msu_l1)
        ldy     #(11 * 32 + 6)
        jsr     puts_vram
        ldx     #.loword(str_msu_l2)
        ldy     #(13 * 32 + 4)
        jsr     puts_vram
        ldx     #.loword(str_msu_l3)
        ldy     #(15 * 32 + 4)
        jsr     puts_vram
        ldx     #.loword(str_msu_l4)
        ldy     #(17 * 32 + 4)
        jsr     puts_vram

        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     INIDISP
@halt:
        wai
        bra     @halt

; Writes null-terminated ASCII string at X to VRAM_ALERT_MAP word offset Y.
puts_vram:
        RW_push set:a8i16
        lda     #$80
        sta     VMAINC
        RW a16
        tya
        clc
        adc     #(VRAM_ALERT_MAP >> 1)
        sta     VMADDL
        RW a8
@loop:
        lda     f:$800000, x
        beq     @done
        inx
        sta     VMDATAL
        stz     VMDATAH
        bra     @loop
@done:
        RW_pull
        rts

; FastROM ($80xxxx) 32x-unrolled MSU_READ ($2001) -> RNC_SRC_BUF ($70xxxx) copy.
; Must be called with GSU stopped and GSU_SCMR == 0 (RON=0, RAN=0).
; In:       Y = compressed byte count (> 0, <= RNC_SRC_MAX), a8i16
; Clobbers: A, X, Y (preserves D and DBR)
msu_copy_to_gsuram_fast:
        RW_forced a8i16
        phd
        phb
        pea     $2000
        pld                             ; D = $2000 -> lda z:$01 reads MSU_READ ($002001)
        lda     #^RNC_SRC_BUF
        pha
        plb                             ; DBR = $70 -> sta abs,x writes GSURAM ($70xxxx)
        ldx     #$0000
@loop32:
        cpy     #32
        bcs     :+
        jmp     @rem
:
        .repeat 32, k
            lda     z:$01
            sta     a:.loword(RNC_SRC_BUF) + k, x
        .endrep
        RW a16
        txa
        clc
        adc     #32
        tax
        tya
        sec
        sbc     #32
        tay
        RW a8
        jmp     @loop32
@rem:
        cpy     #$0000
        beq     @done
@rem_loop:
        lda     z:$01
        sta     a:.loword(RNC_SRC_BUF), x
        inx
        dey
        bne     @rem_loop
@done:
        plb
        pld
        rtl

; ==============================================================================
; WRAM-Resident Main Loop
; ==============================================================================
.segment "MAIN_LOOP"
Main2:
        RW_forced a8i16
        lda     #bgmode(BG_MODE_0, BG3_PRIO_NORMAL, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(VRAM_TILEMAP, SC_SIZE_32X32)
        sta     BG1SC
        lda     #bg12nba(VRAM_SCREEN_1, 0)
        sta     BG12NBA
        lda     #tm(ON, OFF, OFF, OFF, OFF)
        sta     TM
        stz     BG1HOFS
        stz     BG1HOFS
        ; Center 192 lines in 224-line NTSC viewport: VOFS = -16 ($FFF0)
        lda     #$F0
        sta     BG1VOFS
        lda     #$FF
        sta     BG1VOFS

        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     z:SFX_inidisp

        VBL_set Vblank
        VBL_on

infinite_loop:
        wai
        lda     z:need_next_frame
        beq     infinite_loop
        stz     z:need_next_frame
        lda     #$01
        sta     z:msu_busy
        jsr     msu_fetch_and_start_gsu
        stz     z:msu_busy
        bra     infinite_loop

; ==============================================================================
; WRAM-Resident VBlank Handler (locked 30 fps: 2 VBlanks per video frame)
; ==============================================================================
.segment "VBLANK"
Vblank:
        RW_forced a8i16
        lda     #$80
        pha
        plb

        ; Free-running real-time 30 fps clock (locked to 60 Hz VBlank / MSU-1 audio)
        ; Every 2nd VBlank increments target_frame_idx regardless of GSU speed.
        lda     z:SFX_tick
        and     #$01
        bne     @skip_tclk
        RW a16
        lda     z:target_frame_idx
        inc     a
        cmp     z:frame_count
        bcc     :+
        lda     #$0000
:       sta     z:target_frame_idx
        RW a8
@skip_tclk:

        lda     z:frame_phase
        bne     @phase1

        ; --- Phase 0 (odd VBlank): wait for half 0 (HALF_READY==1), DMA it, start half 1 ---
        lda     z:msu_busy
        beq     :+
        sfx_end_vblank                  ; Main loop is accessing $70; defer cleanly
:
        sfx_gsu_running
        beq     :+
        sfx_end_vblank                  ; GSU still decoding half 0 — retry next VBlank
:
        stz     GSU_SCMR
        lda     f:HALF_READY
        cmp     #$01
        beq     @p0_go_dma
        ; Half 0 not ready yet; restore bus and retry next VBlank
        lda     #GSU_SCMR_CFG
        sta     GSU_SCMR
        sfx_end_vblank
@p0_go_dma:
        lda     #$00                    ; VMAIN: inc VMADD on $2118 write
        sta     VMAINC
        ; Target inactive VRAM buffer
        lda     z:VRAM_screen_select
        bne     @p0_buf1
        ldx     #(VRAM_SCREEN_2 >> 1)
        bra     @p0_go
@p0_buf1:
        ldx     #(VRAM_SCREEN_1 >> 1)
@p0_go:
        stx     VMADDL
        lda     #$00
        sta     DMAP0
        lda     #$18
        sta     BBAD0
        ldx     #.loword(FRAME_BUF)
        stx     A1T0L
        lda     #^FRAME_BUF
        sta     A1B0
        ldx     #HALF_BYTES
        stx     DAS0L
        lda     #$01
        sta     MDMAEN
        lda     #$00
        sta     f:HALF_READY
        lda     #GSU_SCMR_CFG
        sta     GSU_SCMR

        ; Kick off second half (bytes 3072..6143) immediately while half 0 lives in VRAM!
        sfx_gsu_start GSU_SecondHalf

        lda     #$01
        sta     z:frame_phase
        sfx_end_vblank

@phase1:
        ; --- Phase 1 (even VBlank): wait for half 1 (HALF_READY==2), DMA it, flip, fetch next ---
        sfx_gsu_running
        beq     :+
        sfx_end_vblank
:
        stz     GSU_SCMR
        lda     f:HALF_READY
        cmp     #$02
        beq     @p1_go_dma
        lda     #GSU_SCMR_CFG
        sta     GSU_SCMR
        sfx_end_vblank
@p1_go_dma:
        lda     #$00
        sta     VMAINC
        lda     z:VRAM_screen_select
        bne     @p1_buf1
        ldx     #((VRAM_SCREEN_2 >> 1) + HALF_WORDS)
        bra     @p1_go
@p1_buf1:
        ldx     #((VRAM_SCREEN_1 >> 1) + HALF_WORDS)
@p1_go:
        stx     VMADDL
        lda     #$00
        sta     DMAP0
        lda     #$18
        sta     BBAD0
        ldx     #.loword(FRAME_BUF + HALF_BYTES)
        stx     A1T0L
        lda     #^FRAME_BUF
        sta     A1B0
        ldx     #HALF_BYTES
        stx     DAS0L
        lda     #$01
        sta     MDMAEN
        lda     #$00
        sta     f:HALF_READY

        ; Flip visible VRAM buffer
        lda     z:VRAM_screen_select
        eor     #$01
        sta     z:VRAM_screen_select
        bne     @show_s2
        lda     #bg12nba(VRAM_SCREEN_1, 0)
        bra     @set_nba
@show_s2:
        lda     #bg12nba(VRAM_SCREEN_2, 0)
@set_nba:
        sta     BG12NBA

        ; Snap video frame index to real-time audio-locked target_frame_idx (zero drift!)
        RW a16
        lda     z:target_frame_idx
        sta     z:frame_idx
        RW a8

        ; Request main loop to fetch next compressed frame from MSU-1 & start GSU
        ; during active display (lines 1..20) instead of overrunning VBlank!
        lda     #$01
        sta     z:need_next_frame

        stz     z:frame_phase
        sfx_end_vblank

msu_fetch_and_start_gsu_far:
        jsr     msu_fetch_and_start_gsu
        rtl

msu_fetch_and_start_gsu:
        RW a16
        lda     z:frame_idx
        cmp     z:table_cached_frames
        bcc     @from_exram

        ; Fallback for videos > 8,191 frames: seek BAP1 offset table in MSU-1
        asl     a
        asl     a
        asl     a
        clc
        adc     #$0010
        sta     z:tmp_seek
        lda     #$0000
        adc     #$0000
        sta     z:tmp_seek + 2
        RW a8

        lda     z:tmp_seek
        sta     MSU_SEEK
        lda     z:tmp_seek + 1
        sta     MSU_SEEK + 1
        lda     z:tmp_seek + 2
        sta     MSU_SEEK + 2
        lda     z:tmp_seek + 3
        sta     MSU_SEEK + 3
@wait_tbl:
        lda     MSU_STATUS
        bmi     @wait_tbl

        lda     MSU_READ
        sta     z:tmp_seek
        lda     MSU_READ
        sta     z:tmp_seek + 1
        lda     MSU_READ
        sta     z:tmp_seek + 2
        lda     MSU_READ
        sta     z:tmp_seek + 3

        lda     MSU_READ
        sta     z:cur_comp_size
        lda     MSU_READ
        sta     z:cur_comp_size + 1
        lda     MSU_READ
        lda     MSU_READ

        ; Table seek disturbed sequential payload position
        lda     #$FF
        sta     z:cur_msu_pos
        sta     z:cur_msu_pos + 1
        sta     z:cur_msu_pos + 2
        sta     z:cur_msu_pos + 3
        bra     @check_seek

@from_exram:
        RW_assume a16i16
        asl     a
        asl     a
        asl     a                       ; X = frame_idx * 8 (<= $FFF0)
        tax
        lda     f:$7F0000, x            ; offset[15:0]
        sta     z:tmp_seek
        lda     f:$7F0002, x            ; offset[31:16]
        sta     z:tmp_seek + 2
        lda     f:$7F0004, x            ; comp_size[15:0]
        sta     z:cur_comp_size
        RW a8

@check_seek:
        ; Skip MSU_SEEK when MSU_READ is already at tmp_seek (sequential stream!)
        RW a16
        lda     z:tmp_seek
        cmp     z:cur_msu_pos
        bne     @do_seek
        lda     z:tmp_seek + 2
        cmp     z:cur_msu_pos + 2
        beq     @stream_ready

@do_seek:
        RW a8
        lda     z:tmp_seek
        sta     MSU_SEEK
        lda     z:tmp_seek + 1
        sta     MSU_SEEK + 1
        lda     z:tmp_seek + 2
        sta     MSU_SEEK + 2
        lda     z:tmp_seek + 3
        sta     MSU_SEEK + 3
@wait_dat:
        lda     MSU_STATUS
        bmi     @wait_dat

        RW a16
        lda     z:tmp_seek
        sta     z:cur_msu_pos
        lda     z:tmp_seek + 2
        sta     z:cur_msu_pos + 2

@stream_ready:
        RW_assume a16i16
        ; Advance tracked sequential stream position by cur_comp_size bytes
        lda     z:cur_msu_pos
        clc
        adc     z:cur_comp_size
        sta     z:cur_msu_pos
        lda     z:cur_msu_pos + 2
        adc     #$0000
        sta     z:cur_msu_pos + 2
        RW a8

        stz     GSU_SCMR
        ldy     z:cur_comp_size
        jsl     msu_copy_to_gsuram_fast

        lda     #GSU_SCMR_CFG
        sta     GSU_SCMR
        sfx_gsu_start GSU_Code
        rts

; ==============================================================================
; RODATA: Strings & 32x24 Full-Screen Tilemap (with black border rows 24..31)
; ==============================================================================
.segment "RODATA"
str_msu_title:  .asciiz "MSU-1 REQUIRED"
str_msu_l1:     .asciiz "BAD APPLE!! FX3 30FPS"
str_msu_l2:     .asciiz "MISSING S-MSU1, TRACK 1"
str_msu_l3:     .asciiz "PLACE BADAPPLEDEMO.MSU"
str_msu_l4:     .asciiz "AND BADAPPLEDEMO-1.PCM"

Tilemap:
        .repeat 24 * 32, i
            .word i
        .endrep
        ; Rows 24..31: tile 768 ($0300, permanently zero/black)
        .repeat 8 * 32
            .word $0300
        .endrep
Tilemap_end:
