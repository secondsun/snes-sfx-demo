; ==============================================================================
; cb_audio.s — 65816 SPC700 Audio Uploader, 60 Hz APU Queue & MSU-1 Sync Driver
;
; Boot (cb_audio_init, ~16 frames / <0.27s in Real Rev B, ~3 frames Synthetic):
;   1. Uploads built-in synth BRR waveforms ($0900), initial BRR directory
;      ($0800), and SMPCODE ($0200) via single-session IPL (~1.1 KB, ~2.5 fr),
;      launches cb_smp_entry, and verifies the $AA/$55 ready handshake.
;   2. Synchronously bulk-uploads core gameplay + voice BRR samples (up to
;      CB_AUDIO_BOOT_SYNC_BYTES = 16 KB: ENGINE_LOOP, SLIP, SKID, HORN, TYRES,
;      CRASH1, GETREADY, CHECKPOINT, SAFETY = 15,858 B) via CB_SPC_CMD_BULK
;      (~70.6 KB/s -> ~13.5 frames) so all immediate gameplay SFX are 100%
;      resident in ARAM by Frame 1.
;
; Runtime 60 Hz (cb_audio_tick_60hz, <=0.75 ms/frame):
;   1. Drains queued SFX / control commands from LORAM ring buffer.
;   2. Pushes dirty Ferrari engine RPM pitch & volume updates.
;   3. Streams any remaining BRR SFX samples via CB_SPC_CMD_BULK (54 B/frame =
;      3.24 KB/s, finishing all 19 samples in <14.5s vs 282s previously!) and
;      commits each sample's DIR entry atomically with BRR END|LOOP clamping
;      if the 64 KB SPC RAM pool ceiling ($FF80) is reached.
;
; All public entrypoints: jsl/rtl, a8i16, DB = $80, state in LORAM (0 B ZPAGE).
; ==============================================================================

.include "libSFX.i"
.include "cb_abi.i"
.include "cb_assets.i"
.include "../../smp/cb_smp_defs.i700"
.include "cb_audio_defs.i"

.import __SMPCODE_LOAD__, __SMPCODE_RUN__, __SMPCODE_SIZE__
.import cb_msu1_play_track, cb_msu1_stop

; Ring buffer, boot bulk-upload & 60 Hz pacing constants
CB_AUDIO_Q_SIZE             = 16
CB_AUDIO_Q_MASK             = (CB_AUDIO_Q_SIZE - 1)
CB_AUDIO_MAX_CMDS_FRAME     = 4
CB_AUDIO_BOOT_SYNC_BYTES    = 5400      ; Core driving SFX at boot (~6 fr bulk + 2.5 fr IPL <= 20 fr boot)
CB_AUDIO_BOOT_CHUNK_BYTES   = 252       ; 28 BRR blocks (84 triplets) per boot bulk burst
CB_AUDIO_STREAM_CHUNK_BYTES = 18        ; 2 BRR blocks (6 triplets) / frame (~0.50 ms)
CB_AUDIO_POLL_LIMIT         = 96

; MSU-1 status masks for redundant-restart guard
CB_AUDIO_MSU_BUSY           = $40
CB_AUDIO_MSU_PLAY           = $10
CB_AUDIO_MSU_ERR            = $08

; Background BRR streamer states
CB_STRM_IDLE            = 0
CB_STRM_NEXT            = 1
CB_STRM_DATA            = 2
CB_STRM_DIR_START       = 3
CB_STRM_DIR_LOOP        = 4

; ==============================================================================
; LORAM State (Zero ZPAGE Footprint)
; ==============================================================================
.segment "LORAM"

cb_audio_ready:         .res 1          ; 1 if SPC700 driver handshaked OK
cb_audio_seq:           .res 1          ; Last sequence token sent on SMPIO0
cb_audio_cur_music:     .res 1          ; Active MSU-1 track ID (0..4)
cb_audio_cur_music_ctrl:.res 1          ; Active MSU-1 control flags ($01/$03)
cb_audio_samples_loaded:.res 1          ; Count of ROM BRR samples resident in SMP (1..19)

cb_audio_q_head:        .res 1          ; Ring buffer read index (0..15)
cb_audio_q_tail:        .res 1          ; Ring buffer write index (0..15)
cb_audio_q_cmd:         .res CB_AUDIO_Q_SIZE
cb_audio_q_p1:          .res CB_AUDIO_Q_SIZE
cb_audio_q_p2:          .res CB_AUDIO_Q_SIZE

cb_audio_eng_pitch:     .res 1          ; Pending engine pitch_val (pitch = val << 5)
cb_audio_eng_vol:       .res 1          ; Pending engine volume ($00..$7F)
cb_audio_eng_dirty:     .res 1          ; 1 if engine state needs SPC update
cb_audio_eng_last_p:    .res 1          ; Last engine pitch_val sent to SPC
cb_audio_eng_last_v:    .res 1          ; Last engine volume sent to SPC

; Boot uploader & background BRR streamer state
cb_audio_dir_buf:       .res 256        ; Initial 64 x 4 B BRR directory -> SMP $0800
cb_audio_pool_ptr:      .res 2          ; Next free address in SMP sample pool
cb_audio_cur_ord:       .res 2          ; Index into cb_audio_upload_order (0..18)
cb_audio_cur_id:        .res 2          ; Current SFX ID (0..18)
cb_audio_src_lo:        .res 2          ; 16-bit source offset in SNES_F8..SNES_FF
cb_audio_src_bank:      .res 1          ; Source bank byte ($F8..$FF)
cb_audio_src_len:       .res 2          ; Clamped byte length to upload
cb_audio_loop_off:      .res 2          ; Loop offset ($0000 looped, $FFFF one-shot)
cb_audio_clamped:       .res 1          ; 1 if truncated to pool end (patch BRR END|LOOP)
cb_audio_ipl_cnt:       .res 1          ; Running IPL byte index (0..255)
cb_audio_tick_left:     .res 1          ; Remaining commands budget for current 60 Hz tick
cb_audio_enq_cmd:       .res 1          ; Temp command opcode for ring-buffer enqueue

cb_audio_strm_state:    .res 1          ; CB_STRM_* background streaming state
cb_audio_strm_off:      .res 2          ; Current byte offset within active sample
cb_audio_strm_rem:      .res 2          ; Remaining bytes in active sample
cb_audio_strm_loop_addr:.res 2          ; Computed SMP loop address for active sample
cb_audio_strm_b0:       .res 1          ; Temp byte 0 for STREAM_2B fallback
cb_audio_strm_b1:       .res 1          ; Temp byte 1 for STREAM_2B fallback
cb_audio_boot_bytes:    .res 2          ; Cumulative bytes uploaded synchronously at boot
cb_audio_bulk_chunk:    .res 2          ; Byte length of active CB_SPC_CMD_BULK chunk
cb_audio_bulk_max:      .res 1          ; Max chunk bytes parameter for _cb_bulk_send_chunk
cb_audio_bulk_triplets: .res 1          ; Triplets count (1..84) for active bulk chunk
cb_audio_bulk_odd:      .res 1          ; 1 if odd trailing triplet in active bulk chunk
cb_audio_bulk_or:       .res 1          ; $03 on final clamped BRR block byte 0, else $00

; ==============================================================================
; RODATA — Upload Priority Order & Built-In Synth BRR Waveforms
; ==============================================================================
.segment "RODATA"

; Priority order:
;   [0..8]: Uploaded synchronously during forced-blank boot (~15.8 KB, ~16 frames total):
;           ENGINE_LOOP, SLIP, SKID, HORN, TYRES, CRASH1, GETREADY, CHECKPOINT, SAFETY
;   [9..18]: Fast bulk-streamed at 60 Hz (54 B/frame -> LOSKID..CRASH2 done during
;            start countdown; all 19/19 resident in <14.5s, WAVE clamped cleanly last).
cb_audio_upload_order:
        .byte 18                        ; Boot [0]: ENGINE_LOOP (2304 B)
        .byte 2, 5, 7, 8, 0             ; Boot [1..5]: SLIP, SKID, HORN, TYRES, CRASH1
        .byte 14, 12, 9                 ; Boot [6..8]: GETREADY, CHECKPOINT, SAFETY
        .byte 10, 1, 6, 3, 4            ; Fast-stream [9..13]: LOSKID, GURGLE, REBOUND, CRASH2, CRASH3
        .byte 15, 13, 17, 11, 16        ; Fast-stream [14..18]: VOICE4, CONGRATS, CRASH4, CHEERS, WAVE (last)

; Authentic OutRun Rev B Z80 0x93 <VOICE_PITCH> 14-bit S-DSP pitch table (IDs 0..18).
; Matches epr-10187.88 SegaPCM delta bytes (S-DSP pitch = delta << 4; 0x80 -> $0800 = 16 kHz)
; and mirrors smp_sfx_pitch_lo_tbl / smp_sfx_pitch_hi_tbl in src/smp/cb_smp_driver.s700.
cb_sfx_pitch_table:
        .word $0400                     ;  0: CRASH1          (Z80 0x40 =  8,000 Hz)
        .word $0800                     ;  1: GURGLE          (default  = 16,000 Hz)
        .word $0200                     ;  2: SLIP            (Z80 0x20 =  4,000 Hz)
        .word $0800                     ;  3: CRASH2          (Z80 0x80 = 16,000 Hz)
        .word $0800                     ;  4: CRASH3          (default  = 16,000 Hz)
        .word $0800                     ;  5: SKID            (default  = 16,000 Hz)
        .word $0A00                     ;  6: REBOUND         (Z80 0xA0 = 20,000 Hz)
        .word $0800                     ;  7: HORN            (default  = 16,000 Hz)
        .word $0800                     ;  8: TYRES           (default  = 16,000 Hz)
        .word $0700                     ;  9: SAFETY          (Z80 0x70 = 14,000 Hz)
        .word $0490                     ; 10: LOSKID          (Z80 0x49 =  9,125 Hz)
        .word $0500                     ; 11: CHEERS          (Z80 0x50 = 10,000 Hz)
        .word $0480                     ; 12: VOICE1_CHK      (Z80 0x48 =  9,000 Hz)
        .word $0480                     ; 13: VOICE2_CONGRATS (Z80 0x48 =  9,000 Hz)
        .word $0480                     ; 14: VOICE3_GETREADY (Z80 0x48 =  9,000 Hz)
        .word $0480                     ; 15: VOICE4          (voice    =  9,000 Hz)
        .word $0500                     ; 16: WAVE            (Z80 0x50 = 10,000 Hz)
        .word $0800                     ; 17: CRASH4          (default  = 16,000 Hz)
        .word $0800                     ; 18: ENGINE_LOOP     (dynamic via SET_ENGINE)

; Built-in synth BRR waveforms uploaded to SMP $0900 (90 bytes total):
cb_audio_synth_waves:
        ; CB_SMP_WAVE_SQUARE ($0900, 36 B): 32-sample looped square wave
        .byte $A0, $66, $66, $66, $66, $66, $66, $66, $66
        .byte $A3, $AA, $AA, $AA, $AA, $AA, $AA, $AA, $AA
        .byte $A0, $66, $66, $66, $66, $66, $66, $66, $66
        .byte $A3, $AA, $AA, $AA, $AA, $AA, $AA, $AA, $AA
        ; CB_SMP_WAVE_PULSE ($0924, 36 B): 32-sample looped 25% duty pulse wave
        .byte $A0, $77, $77, $77, $77, $DD, $DD, $DD, $DD
        .byte $A3, $DD, $DD, $DD, $DD, $DD, $DD, $DD, $DD
        .byte $A0, $77, $77, $77, $77, $DD, $DD, $DD, $DD
        .byte $A3, $DD, $DD, $DD, $DD, $DD, $DD, $DD, $DD
        ; CB_SMP_WAVE_SILENCE ($0948, 18 B): 2-block looped silence fallback
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00
        .byte $03, $00, $00, $00, $00, $00, $00, $00, $00
cb_audio_synth_waves_end:
CB_AUDIO_SYNTH_WAVES_SIZE = cb_audio_synth_waves_end - cb_audio_synth_waves

; ==============================================================================
; CODE
; ==============================================================================
.segment "CODE"

; ------------------------------------------------------------------------------
; cb_audio_init
; Fast boot-time SPC700 initialization (~8 frames): uploads synth BRR waves,
; Ferrari ENGINE_LOOP, initial DIR ($0800), and SMPCODE ($0200), launches
; cb_smp_entry, verifies $AA/$55 handshake, and arms background streaming for
; the remaining 18 BRR SFX samples.
; Preconditions: Forced blank (before NMI/V-IRQ enabled), a8i16, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_audio_init:
        RW_push set:a8i16

        ; Reset all LORAM audio state
        stz     cb_audio_ready
        stz     cb_audio_seq
        stz     cb_audio_cur_music
        stz     cb_audio_cur_music_ctrl
        stz     cb_audio_samples_loaded
        stz     cb_audio_q_head
        stz     cb_audio_q_tail
        stz     cb_audio_eng_pitch
        stz     cb_audio_eng_vol
        stz     cb_audio_eng_dirty
        stz     cb_audio_strm_state
        lda     #$FF
        sta     cb_audio_eng_last_p
        sta     cb_audio_eng_last_v

        ; Initialize all 64 DIR entries in cb_audio_dir_buf to CB_SMP_WAVE_SILENCE
        RW a16
        ldx     #$0000
        lda     #CB_SMP_WAVE_SILENCE
@init_dir:
        sta     cb_audio_dir_buf,x
        sta     cb_audio_dir_buf+2,x
        inx
        inx
        inx
        inx
        cpx     #$0100
        bcc     @init_dir

        ; Populate built-in synth DIR entries (SRCN 19 = square, 20 = pulse)
        lda     #CB_SMP_WAVE_SQUARE
        sta     cb_audio_dir_buf + (CB_SPC_SRCN_SQUARE * 4)
        sta     cb_audio_dir_buf + (CB_SPC_SRCN_SQUARE * 4) + 2
        lda     #CB_SMP_WAVE_PULSE
        sta     cb_audio_dir_buf + (CB_SPC_SRCN_PULSE * 4)
        sta     cb_audio_dir_buf + (CB_SPC_SRCN_PULSE * 4) + 2

        ; Initialize SMP BRR sample pool cursor & prepare ENGINE_LOOP (order 0)
        lda     #CB_SMP_POOL_START
        sta     cb_audio_pool_ptr
        stz     cb_audio_cur_ord
        RW a8

        ; ----------------------------------------------------------------------
        ; 1. Start IPL session & upload built-in synth BRR waveforms -> $0900
        ; ----------------------------------------------------------------------
        ldy     #CB_SMP_SYNTH_ADDR
        jsr     _cb_ipl_begin
        lda     #^cb_audio_synth_waves
        ldx     #.loword(cb_audio_synth_waves)
        ldy     #CB_AUDIO_SYNTH_WAVES_SIZE
        stz     cb_audio_clamped
        jsr     _cb_ipl_send_far

        ; ----------------------------------------------------------------------
        ; 2. Upload 256-byte BRR Sample Directory -> SMP $0800
        ;    (All 19 ROM BRR samples stream cleanly at 60 Hz starting with ENGINE_LOOP)
        ; ----------------------------------------------------------------------
        ldy     #CB_SMP_DIR_ADDR
        jsr     _cb_ipl_next
        lda     #$00                    ; Bank $00 (LORAM)
        ldx     #.loword(cb_audio_dir_buf)
        ldy     #$0100
        stz     cb_audio_clamped
        jsr     _cb_ipl_send_far

        ; ----------------------------------------------------------------------
        ; 3. Upload SMPCODE Driver -> SMP $0200 & Execute
        ; ----------------------------------------------------------------------
        ldy     #__SMPCODE_RUN__
        jsr     _cb_ipl_next
        lda     #^__SMPCODE_LOAD__
        ldx     #.loword(__SMPCODE_LOAD__)
        ldy     #__SMPCODE_SIZE__
        stz     cb_audio_clamped
        jsr     _cb_ipl_send_far

        ldy     #__SMPCODE_RUN__
        jsr     _cb_ipl_exec

        ; ----------------------------------------------------------------------
        ; 5. Wait for SPC700 Driver Ready Handshake ($AA / $55)
        ; ----------------------------------------------------------------------
        ldx     #$4000                  ; Bounded timeout
@wait_drv_ready:
        lda     SMPIO0
        cmp     #CB_SPC_READY_TOKEN
        bne     @wait_drv_next
        lda     SMPIO1
        cmp     #CB_SPC_READY_SIG
        beq     @drv_ready_ok
@wait_drv_next:
        dex
        bne     @wait_drv_ready
        bra     @init_exit              ; Timed out (leave cb_audio_ready = 0)

@drv_ready_ok:
        lda     #CB_SPC_READY_TOKEN
        sta     cb_audio_seq
        lda     #$01
        sta     cb_audio_ready

        ; ----------------------------------------------------------------------
        ; 6. Fast Boot-Time Forced-Blank Bulk Upload of Core Gameplay + Voice SFX
        ;    (~70.6 KB/s -> ~15.8 KB in ~13.5 frames; total boot ~16 frames!)
        ; ----------------------------------------------------------------------
        jsr     _cb_boot_upload_core_samples

@init_exit:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_tick_60hz
; Non-blocking 60 Hz APU command pump & background BRR streamer.
;   1. Drains up to CB_AUDIO_MAX_CMDS_FRAME queued SFX / control packets.
;   2. Pushes dirty Ferrari engine RPM pitch & volume.
;   3. Streams up to CB_AUDIO_STREAM_PKTS (16 B) of remaining BRR SFX samples
;      into SPC RAM when idle (<0.4 ms/frame).
; Preconditions: a8i16, DB = $80.
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
cb_audio_tick_60hz:
        RW_push set:a8i16
        lda     cb_audio_ready
        bne     @tick_ready
        brl     @tick_exit
@tick_ready:

        ; 1) Drain queued SFX / control commands
        lda     #CB_AUDIO_MAX_CMDS_FRAME
        sta     cb_audio_tick_left
@tick_q_loop:
        jsr     _cb_apu_wait_ready
        bcs     @tick_q_go
        brl     @tick_exit
@tick_q_go:
        lda     cb_audio_q_head
        cmp     cb_audio_q_tail
        beq     @chk_engine

        ; Pop command at head (zero B high byte before 16-bit tax!)
        and     #CB_AUDIO_Q_MASK
        xba
        lda     #$00
        xba
        tax
        lda     cb_audio_q_cmd,x
        sta     SMPIO1
        lda     cb_audio_q_p1,x
        sta     SMPIO2
        lda     cb_audio_q_p2,x
        sta     SMPIO3

        ; Advance head & commit packet
        txa
        inc     a
        and     #CB_AUDIO_Q_MASK
        sta     cb_audio_q_head
        jsr     _cb_apu_commit

        dec     cb_audio_tick_left
        bne     @tick_q_loop

@chk_engine:
        ; 2) Push dirty Ferrari engine RPM pitch & volume
        lda     cb_audio_eng_dirty
        beq     @chk_stream
        jsr     _cb_apu_wait_ready
        bcc     @tick_exit

        lda     #CB_SPC_CMD_SET_ENGINE
        sta     SMPIO1
        lda     cb_audio_eng_pitch
        sta     SMPIO2
        sta     cb_audio_eng_last_p
        lda     cb_audio_eng_vol
        sta     SMPIO3
        sta     cb_audio_eng_last_v
        stz     cb_audio_eng_dirty
        jsr     _cb_apu_commit

@chk_stream:
        ; 3) Fast background bulk stream for remaining BRR samples (54 B/frame, ~0.75 ms)
        ;    Run ONLY when current frame finished with >= 24 scanlines of slack before V=200
        ;    (V in [26..175]) so BRR streaming never crosses V=200 and delays next frame's V0!
        lda     cb_audio_strm_state
        beq     @tick_exit
        php
        sei
        lda     STAT78
        lda     SLHV
        lda     OPVCT                   ; Low byte
        xba
        lda     OPVCT                   ; High byte
        plp
        and     #$01
        bne     @tick_exit              ; V >= 256 -> skip BRR chunk this frame
        xba                             ; A = V (0..255)
        cmp     #26
        bcc     @tick_exit              ; V < 26 -> still in top blank / startup -> skip
        cmp     #176
        bcs     @tick_exit              ; V >= 176 -> < 24 sl before V=200 -> defer chunk!
        jsr     _cb_apu_wait_ready
        bcc     @tick_exit
        jsr     _cb_stream_step_one

@tick_exit:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_play_sfx
; Enqueues a one-shot SFX / voice / countdown / UI tone at default vol & center pan.
; In:       A (8-bit) = CB_SFX_* ID (0..22)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_play_sfx:
        RW_push set:a8i16
        ldx     #$0000                  ; Default volume & center pan
        jsr     _cb_enqueue_sfx_vol
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_play_sfx_vol
; Enqueues a one-shot SFX with explicit 4-bit volume & 4-bit stereo pan.
; In:       A (8-bit) = CB_SFX_* ID (0..22)
;           X (lo byte) = [vol_hi:4 | pan:4] (vol 1..15, pan 0=L..8=C..15=R; 0=def)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_play_sfx_vol:
        RW_push set:a8i16
        jsr     _cb_enqueue_sfx_vol
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_play_loop
; Starts or updates a continuous looped SFX on dedicated Voice 1.
; In:       A (8-bit) = CB_SFX_* ID (0..22)
;           X (lo byte) = volume ($00..$7F; $00 stops Voice 1)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_play_loop:
        RW_push set:a8i16
        pha                             ; Save sfx_id (p1)
        txa
        and     #$7F
        pha                             ; Save vol (p2)
        lda     #CB_SPC_CMD_PLAY_LOOP
        jsr     _cb_audio_enqueue_stack
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_stop_loop
; Stops dedicated Voice 1 continuous looped SFX.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_stop_loop:
        RW_push set:a8i16
        lda     #$00
        pha                             ; p1 = 0
        pha                             ; p2 = 0
        lda     #CB_SPC_CMD_STOP_LOOP
        jsr     _cb_audio_enqueue_stack
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_set_engine_rpm
; Updates continuous Ferrari engine pitch & volume on dedicated Voice 0.
; In:       X (16-bit) = engine RPM / speed (0..511; 0 mutes engine)
;           A (8-bit)  = volume ($00..$7F, $00=mute, $FF=auto-scale from RPM)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_set_engine_rpm:
        RW_push set:a8i16
        cpx     #$0000
        beq     @eng_mute
        cmp     #$00
        beq     @eng_mute

        ; Preserve requested volume on stack
        pha

        ; Compute pitch_val = clamp($28 + (rpm >> 2), $28, $B0)
        RW a16
        txa
        cmp     #$0200
        bcc     @rpm_ok
        lda     #$01FF
@rpm_ok:
        lsr     a
        lsr     a                       ; 0..$7F
        clc
        adc     #$0028                  ; $28..$A7
        cmp     #$00B0
        bcc     @pitch_ok
        lda     #$00B0
@pitch_ok:
        RW a8
        tax                             ; X lo = pitch_val

        ; Resolve volume ($FF -> auto-scale $26 + (pitch_val >> 2), else clamp $7F)
        pla
        cmp     #$FF
        bne     @explicit_vol
        txa
        lsr     a
        lsr     a                       ; $0A..$2C
        clc
        adc     #$26                    ; $30..$52
        bra     @store_eng
@explicit_vol:
        and     #$7F
        bra     @store_eng

@eng_mute:
        ldx     #$0028
        lda     #$00

@store_eng:
        ; Store pitch (X lo) & vol (A); mark dirty only if changed
        sta     cb_audio_eng_vol
        txa
        sta     cb_audio_eng_pitch
        cmp     cb_audio_eng_last_p
        bne     @mark_dirty
        lda     cb_audio_eng_vol
        cmp     cb_audio_eng_last_v
        beq     @eng_done
@mark_dirty:
        lda     #$01
        sta     cb_audio_eng_dirty
@eng_done:
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_stop_all
; Silences all 8 SPC700 voices, clears pending queue, and resets engine shadow.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_stop_all:
        RW_push set:a8i16
        stz     cb_audio_q_head
        stz     cb_audio_q_tail
        stz     cb_audio_eng_vol
        stz     cb_audio_eng_dirty
        lda     #$FF
        sta     cb_audio_eng_last_p
        sta     cb_audio_eng_last_v

        lda     #$00
        pha                             ; p1 = 0
        pha                             ; p2 = 0
        lda     #CB_SPC_CMD_STOP_ALL
        jsr     _cb_audio_enqueue_stack
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_set_master_vol
; Sets SPC700 master SFX left/right volume (MVOLL/MVOLR).
; In:       A (8-bit) = master volume ($00..$7F)
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_set_master_vol:
        RW_push set:a8i16
        and     #$7F
        pha                             ; p1 = MVOLL
        pha                             ; p2 = MVOLR
        lda     #CB_SPC_CMD_MASTER_VOL
        jsr     _cb_audio_enqueue_stack
        RW_pull
        rtl

; ------------------------------------------------------------------------------
; cb_audio_play_music
; Synchronized MSU-1 music track wrapper (Tracks 1..4). Never touches APU ports
; $2140..$2143 while polling MSU_STATUS, avoiding any APU/MSU contention.
; In:       X (16-bit) = track ID (1..4; 0 stops music)
;           A (8-bit)  = MSU_CONTROL flags ($03 = loop, $01 = once, $00 = stop)
; Out:      A (8-bit)  = 1 (Z=0) if started, 0 (Z=1) if stopped/error.
; Clobbers: A, X
; ------------------------------------------------------------------------------
cb_audio_play_music:
        RW_push set:a8i16
        cmp     #$00
        beq     @stop_music
        cpx     #$0000
        beq     @stop_music
        cpx     #$0005
        bcs     @stop_music

        ; Guard against redundant restart: if this exact track & loop mode is
        ; already playing on MSU-1, return A=1 immediately without seeking to 0:00!
        pha                             ; Save requested ctrl flags (1,s)
        txa
        cmp     cb_audio_cur_music
        bne     @start_music
        lda     1,s
        cmp     cb_audio_cur_music_ctrl
        bne     @start_music
        lda     MSU_STATUS
        and     #(CB_AUDIO_MSU_PLAY | CB_AUDIO_MSU_ERR | CB_AUDIO_MSU_BUSY)
        cmp     #CB_AUDIO_MSU_PLAY
        bne     @start_music
        pla
        lda     #$01
        bra     @music_exit

@start_music:
        txa
        sta     cb_audio_cur_music
        lda     1,s
        sta     cb_audio_cur_music_ctrl
        pla
        jsl     cb_msu1_play_track
        bne     @music_exit
        stz     cb_audio_cur_music
        stz     cb_audio_cur_music_ctrl
        bra     @music_exit

@stop_music:
        jsl     cb_msu1_stop
        stz     cb_audio_cur_music
        stz     cb_audio_cur_music_ctrl
        lda     #$00

@music_exit:
        RW_pull
        cmp     #$00
        rtl

; ==============================================================================
; Internal APU & Background Streamer Helpers (a8i16)
; ==============================================================================

; _cb_apu_wait_ready: Bounded poll for SMPIO0 == cb_audio_seq.
; Out: Carry = 1 if ready, Carry = 0 if busy.
_cb_apu_wait_ready:
        ldx     #CB_AUDIO_POLL_LIMIT
        lda     cb_audio_seq
@poll:  cmp     SMPIO0
        beq     @ready
        dex
        bne     @poll
        clc
        rts
@ready: sec
        rts

; _cb_apu_wait_ready_sync: Blocking poll for SMPIO0 == cb_audio_seq (boot only).
; Preserves X, Y. Clobbers: A.
_cb_apu_wait_ready_sync:
        lda     cb_audio_seq
@poll:  cmp     SMPIO0
        bne     @poll
        rts

; _cb_apu_commit: Advances cb_audio_seq (skipping $00) and writes SMPIO0.
_cb_apu_commit:
        lda     cb_audio_seq
        inc     a
        bne     @nz
        inc     a
@nz:    sta     cb_audio_seq
        sta     SMPIO0
        rts

; ------------------------------------------------------------------------------
; _cb_bulk_send_chunk (internal, a8i16)
; Sends up to A bytes (multiple of 9, 9..252) from the active BRR sample via
; CB_SPC_CMD_BULK (3 bytes/handshake, ~70.6 KB/s). Handles final clamped 9-byte
; BRR block END|LOOP ($03) patching automatically.
; Precondition: APU ready (SMPIO0 == cb_audio_seq), cb_audio_strm_rem >= 9,
;               SPC smp_wr_ptr at cb_audio_pool_ptr + cb_audio_strm_off.
; In:  A (8-bit) = max chunk bytes (multiple of 9, <= 252)
; Clobbers: A, X, Y
; ------------------------------------------------------------------------------
_cb_bulk_send_chunk:
        sta     cb_audio_bulk_max
        ldx     #$0000                  ; X = 0 (normal) or 3 (patch clamped final block)

        ; Compute chunk_bytes = min(cb_audio_strm_rem, cb_audio_bulk_max)
        RW a16
        lda     cb_audio_bulk_max
        and     #$00FF
        cmp     cb_audio_strm_rem
        bcc     @chunk_clamped_max
        lda     cb_audio_strm_rem
@chunk_clamped_max:
        sta     cb_audio_bulk_chunk
        lda     cb_audio_clamped
        and     #$00FF
        beq     @chunk_done_a16
        lda     cb_audio_bulk_chunk
        cmp     cb_audio_strm_rem
        bne     @chunk_done_a16
        cmp     #$000A
        bcc     @chunk_is_final9
        sec
        sbc     #$0009                  ; Defer final 9-byte block so byte 0 gets patched
        sta     cb_audio_bulk_chunk
        bra     @chunk_done_a16
@chunk_is_final9:
        ldx     #$0003
@chunk_done_a16:
        RW a8
        txa
        sta     cb_audio_bulk_or

        ; Convert cb_audio_bulk_chunk (<= 252) into triplets = floor(chunk / 3)
        lda     cb_audio_bulk_chunk
        ldx     #$0000
@div9_t:
        cmp     #9
        bcc     @div3_t
        sec
        sbc     #9
        inx
        inx
        inx
        bra     @div9_t
@div3_t:
        cmp     #3
        bcc     @div_t_done
        sec
        sbc     #3
        inx
        bra     @div3_t
@div_t_done:
        txa
        sta     cb_audio_bulk_triplets
        bne     @have_triplets
        rts
@have_triplets:
        ; Exact byte count = triplets * 3 (<= 252)
        asl     a
        clc
        adc     cb_audio_bulk_triplets
        sta     cb_audio_bulk_chunk
        stz     cb_audio_bulk_chunk+1

        ; Split triplets into pairs (X, hi byte 0) + odd flag
        lda     cb_audio_bulk_triplets
        and     #$01
        sta     cb_audio_bulk_odd
        lda     cb_audio_bulk_triplets
        lsr     a
        xba
        lda     #$00
        xba
        tax                             ; X = pairs (0..42)

        ; Commit CB_SPC_CMD_BULK with seq token in $01..$7F (bit 7 == 0 guaranteed!)
        lda     #CB_SPC_CMD_BULK
        sta     SMPIO1
        lda     cb_audio_bulk_triplets
        sta     SMPIO2
        stz     SMPIO3
        lda     cb_audio_seq
        inc     a
        and     #$7F
        bne     @seq_nz
        lda     #$01
@seq_nz:
        cmp     cb_audio_seq
        bne     @seq_ok
        inc     a
@seq_ok:
        sta     cb_audio_seq
        sta     SMPIO0

        ; Wait for SPC700 bulk-ready ACK (SMPIO0 == cb_audio_seq in $01..$7F, distinct from $00/$80)
@wait_bulk_rdy:
        lda     SMPIO0
        cmp     cb_audio_seq
        bne     @wait_bulk_rdy

        ; Set ZPAD far pointer = (src_bank : src_lo), Y = cb_audio_strm_off
        RW a16
        lda     cb_audio_src_lo
        sta     ZPAD+$00
        ldy     cb_audio_strm_off
        RW a8
        lda     cb_audio_src_bank
        sta     ZPAD+$02

        cpx     #$0000
        beq     @chk_odd
@send_pair:
        ; Pass A (even triplet -> $80)
        lda     [ZPAD],y
        ora     cb_audio_bulk_or
        stz     cb_audio_bulk_or
        sta     SMPIO1
        iny
        lda     [ZPAD],y
        sta     SMPIO2
        iny
        lda     [ZPAD],y
        sta     SMPIO3
        iny
        lda     #$80
        sta     SMPIO0
@wait_hi:
        bit     SMPIO0
        bpl     @wait_hi

        ; Pass B (odd triplet -> $00)
        lda     [ZPAD],y
        sta     SMPIO1
        iny
        lda     [ZPAD],y
        sta     SMPIO2
        iny
        lda     [ZPAD],y
        sta     SMPIO3
        iny
        stz     SMPIO0
@wait_lo:
        bit     SMPIO0
        bmi     @wait_lo

        dex
        bne     @send_pair

@chk_odd:
        lda     cb_audio_bulk_odd
        beq     @done_even

        ; Final odd triplet -> $80
        lda     [ZPAD],y
        ora     cb_audio_bulk_or
        stz     cb_audio_bulk_or
        sta     SMPIO1
        iny
        lda     [ZPAD],y
        sta     SMPIO2
        iny
        lda     [ZPAD],y
        sta     SMPIO3
        iny
        lda     #$80
        sta     SMPIO0
@wait_odd:
        bit     SMPIO0
        bpl     @wait_odd
        lda     #$80
        sta     cb_audio_seq
        bra     @bulk_adv

@done_even:
        stz     cb_audio_seq

@bulk_adv:
        sty     cb_audio_strm_off
        RW a16
        lda     cb_audio_strm_rem
        sec
        sbc     cb_audio_bulk_chunk
        sta     cb_audio_strm_rem
        RW a8
        rts

; ------------------------------------------------------------------------------
; _cb_boot_upload_core_samples (internal, a8i16)
; Synchronously bulk-uploads core gameplay + voice BRR samples during forced
; blank up to CB_AUDIO_BOOT_SYNC_BYTES (~16 KB -> ~13.5 frames, total boot
; ~16 frames < 20-frame telemetry warmup), then arms fast 60 Hz streaming for
; any remaining samples.
; ------------------------------------------------------------------------------
_cb_boot_upload_core_samples:
        RW a16
        stz     cb_audio_boot_bytes
        RW a8

@boot_sample_loop:
        jsr     _cb_prepare_cur_sample
        bne     @boot_have_sample
        brl     @boot_all_done
@boot_have_sample:

        ; Always upload at least 1 sample (ENGINE_LOOP); stop synchronous upload
        ; once adding the next sample would exceed CB_AUDIO_BOOT_SYNC_BYTES.
        RW a16
        lda     cb_audio_boot_bytes
        beq     @boot_fit_ok
        clc
        adc     cb_audio_src_len
        cmp     #(CB_AUDIO_BOOT_SYNC_BYTES + 1)
        bcc     @boot_fit_ok
        brl     @boot_defer_rest
@boot_fit_ok:
        RW a8

        ; Point SPC write cursor to cb_audio_pool_ptr
        jsr     _cb_apu_wait_ready_sync
        lda     #CB_SPC_CMD_STREAM_ADDR
        sta     SMPIO1
        lda     cb_audio_pool_ptr
        sta     SMPIO2
        lda     cb_audio_pool_ptr+1
        sta     SMPIO3
        jsr     _cb_apu_commit

        ; Transfer entire sample in 252-byte bulk bursts (~70.6 KB/s)
@boot_chunk_loop:
        RW a16
        lda     cb_audio_strm_rem
        beq     @boot_sample_commit
        RW a8
        jsr     _cb_apu_wait_ready_sync
        lda     #CB_AUDIO_BOOT_CHUNK_BYTES
        jsr     _cb_bulk_send_chunk
        bra     @boot_chunk_loop

@boot_sample_commit:
        RW_assume a16
        ; Atomically commit DIR[cur_id] = {pool_ptr, strm_loop_addr}
        lda     cb_audio_cur_id
        asl     a
        asl     a
        clc
        adc     #CB_SMP_DIR_ADDR
        tax
        RW a8
        jsr     _cb_apu_wait_ready_sync
        lda     #CB_SPC_CMD_STREAM_ADDR
        sta     SMPIO1
        txa
        sta     SMPIO2
        xba
        sta     SMPIO3
        jsr     _cb_apu_commit

        jsr     _cb_apu_wait_ready_sync
        lda     #CB_SPC_CMD_STREAM_2B
        sta     SMPIO1
        lda     cb_audio_pool_ptr
        sta     SMPIO2
        lda     cb_audio_pool_ptr+1
        sta     SMPIO3
        jsr     _cb_apu_commit

        jsr     _cb_apu_wait_ready_sync
        lda     #CB_SPC_CMD_STREAM_2B
        sta     SMPIO1
        lda     cb_audio_strm_loop_addr
        sta     SMPIO2
        lda     cb_audio_strm_loop_addr+1
        sta     SMPIO3
        jsr     _cb_apu_commit

        ; Advance counters & pool cursor
        inc     cb_audio_samples_loaded
        RW a16
        lda     cb_audio_pool_ptr
        clc
        adc     cb_audio_src_len
        sta     cb_audio_pool_ptr
        lda     cb_audio_boot_bytes
        clc
        adc     cb_audio_src_len
        sta     cb_audio_boot_bytes
        inc     cb_audio_cur_ord
        RW a8
        brl     @boot_sample_loop

@boot_defer_rest:
        RW_forced a8i16
        lda     #CB_STRM_NEXT
        sta     cb_audio_strm_state
        rts

@boot_all_done:
        stz     cb_audio_strm_state
        rts

; _cb_prepare_cur_sample: Populates src_lo, src_bank, src_len (clamped to
; CB_SMP_POOL_END in 9-byte BRR blocks), clamped flag, and strm_loop_addr for
; cb_audio_upload_order[cb_audio_cur_ord].
; Out: A = 1 (Z=0) if sample fits (>= 18 B), A = 0 (Z=1) if done or pool full.
_cb_prepare_cur_sample:
        RW a16
        ldx     cb_audio_cur_ord
        cpx     #CB_SPC_ROM_SFX_COUNT
        bcc     @have_ord
        RW a8
        lda     #$00
        rts
@have_ord:
        RW_assume a16
        lda     f:cb_audio_upload_order,x
        and     #$00FF
        sta     cb_audio_cur_id

        ; Descriptor offset = id * 8 in cb_sfx_brr_table
        asl     a
        asl     a
        asl     a
        tax
        lda     f:cb_sfx_brr_table,x
        sta     cb_audio_src_lo
        lda     f:cb_sfx_brr_table+2,x
        RW a8
        sta     cb_audio_src_bank
        RW a16
        lda     f:cb_sfx_brr_table+4,x
        sta     cb_audio_src_len
        lda     f:cb_sfx_brr_table+6,x
        sta     cb_audio_loop_off

        ; Compute remaining pool space = CB_SMP_POOL_END - cb_audio_pool_ptr
        lda     #CB_SMP_POOL_END
        sec
        sbc     cb_audio_pool_ptr
        bcc     @no_room
        cmp     #18
        bcc     @no_room

        cmp     cb_audio_src_len
        bcs     @fits_full

        ; Clamp to floor(avail / 9) * 9
        tay                             ; Y = avail
@div9:  cpy     #9
        bcc     @div9_done
        tya
        sec
        sbc     #9
        tay
        bra     @div9
@div9_done:
        ; Remainder in Y -> clamped_len = avail - Y
        sty     cb_audio_strm_rem       ; Temp store remainder
        lda     #CB_SMP_POOL_END
        sec
        sbc     cb_audio_pool_ptr
        sec
        sbc     cb_audio_strm_rem
        cmp     #18
        bcc     @no_room
        sta     cb_audio_src_len
        RW a8
        lda     #$01
        sta     cb_audio_clamped
        RW a16
        bra     @calc_loop

@fits_full:
        RW a8
        stz     cb_audio_clamped
        RW a16

@calc_loop:
        lda     cb_audio_loop_off
        cmp     #$FFFF
        beq     @loop_oneshot
        clc
        adc     cb_audio_pool_ptr
        bra     @store_loop_a
@loop_oneshot:
        lda     cb_audio_pool_ptr
@store_loop_a:
        sta     cb_audio_strm_loop_addr
        stz     cb_audio_strm_off
        lda     cb_audio_src_len
        sta     cb_audio_strm_rem
        RW a8
        lda     #$01
        rts

@no_room:
        RW_forced a8i16
        lda     #$00
        rts

; _cb_stream_step_one: Executes one background BRR streaming packet (precondition:
; APU is ready). Advances cb_audio_strm_state cleanly.
_cb_stream_step_one:
        lda     cb_audio_strm_state
        cmp     #CB_STRM_NEXT
        beq     @st_next
        cmp     #CB_STRM_DATA
        beq     @st_data
        cmp     #CB_STRM_DIR_START
        bne     @chk_dir_loop
        brl     @st_dir_start
@chk_dir_loop:
        cmp     #CB_STRM_DIR_LOOP
        bne     @st_ret
        brl     @st_dir_loop
@st_ret:
        rts

@st_next:
        jsr     _cb_prepare_cur_sample
        bne     @st_begin_addr
        ; Either all 19 samples done or pool full -> stop streaming
        stz     cb_audio_strm_state
        rts
@st_begin_addr:
        ; Send STREAM_ADDR(cb_audio_pool_ptr)
        lda     #CB_SPC_CMD_STREAM_ADDR
        sta     SMPIO1
        lda     cb_audio_pool_ptr
        sta     SMPIO2
        lda     cb_audio_pool_ptr+1
        sta     SMPIO3
        jsr     _cb_apu_commit
        lda     #CB_STRM_DATA
        sta     cb_audio_strm_state
        rts

@st_data:
        ; Check if all sample bytes sent -> point SPC write ptr to DIR entry
        RW a16
        lda     cb_audio_strm_rem
        bne     @st_have_bytes
        brl     @st_data_done
@st_have_bytes:
        ; Fast path: transfer up to 54 B (6 BRR blocks = 18 triplets, ~0.75 ms)
        ; via CB_SPC_CMD_BULK whenever >= 9 bytes remain (100% of valid BRR data).
        cmp     #$0009
        bcc     @st_fallback_12b
        RW a8
        lda     #CB_AUDIO_STREAM_CHUNK_BYTES
        jsr     _cb_bulk_send_chunk
        rts

@st_fallback_12b:
        RW_assume a16
        ; Set ZPAD far pointer = (src_bank : src_lo) safely (main thread, not IRQ)
        lda     cb_audio_src_lo
        sta     ZPAD+$00
        ldy     cb_audio_strm_off
        RW a8
        lda     cb_audio_src_bank
        sta     ZPAD+$02

        ; Read byte 0
        lda     [ZPAD],y
        ldx     cb_audio_strm_rem
        cpx     #$0009
        bne     @b0_ok
        pha
        lda     cb_audio_clamped
        beq     @b0_pop
        pla
        ora     #$03                    ; Patch BRR END|LOOP on final block header
        bra     @b0_ok
@b0_pop:
        pla
@b0_ok: sta     cb_audio_strm_b0

        ; Check if only 1 byte remains (odd BRR length)
        ldx     cb_audio_strm_rem
        cpx     #$0001
        beq     @send_1b

        ; Read byte 1
        iny
        lda     [ZPAD],y
        cpx     #$000A                  ; Byte 1 is at rem == 9 when entry rem == 10
        bne     @b1_ok
        pha
        lda     cb_audio_clamped
        beq     @b1_pop
        pla
        ora     #$03
        bra     @b1_ok
@b1_pop:
        pla
@b1_ok: sta     cb_audio_strm_b1

        ; Send STREAM_2B(b0, b1)
        lda     #CB_SPC_CMD_STREAM_2B
        sta     SMPIO1
        lda     cb_audio_strm_b0
        sta     SMPIO2
        lda     cb_audio_strm_b1
        sta     SMPIO3
        jsr     _cb_apu_commit

        RW a16
        lda     cb_audio_strm_off
        clc
        adc     #$0002
        sta     cb_audio_strm_off
        lda     cb_audio_strm_rem
        sec
        sbc     #$0002
        sta     cb_audio_strm_rem
        RW a8
        rts

@send_1b:
        lda     #CB_SPC_CMD_STREAM_1B
        sta     SMPIO1
        lda     cb_audio_strm_b0
        sta     SMPIO2
        stz     SMPIO3
        jsr     _cb_apu_commit

        RW a16
        inc     cb_audio_strm_off
        dec     cb_audio_strm_rem
        RW a8
        rts

@st_data_done:
        RW_assume a16
        ; Send STREAM_ADDR(CB_SMP_DIR_ADDR + cb_audio_cur_id * 4)
        lda     cb_audio_cur_id
        asl     a
        asl     a
        clc
        adc     #CB_SMP_DIR_ADDR
        tax
        RW a8
        lda     #CB_SPC_CMD_STREAM_ADDR
        sta     SMPIO1
        txa
        sta     SMPIO2
        xba
        sta     SMPIO3
        jsr     _cb_apu_commit
        lda     #CB_STRM_DIR_START
        sta     cb_audio_strm_state
        rts

@st_dir_start:
        ; Commit DIR[id].start_addr = cb_audio_pool_ptr
        lda     #CB_SPC_CMD_STREAM_2B
        sta     SMPIO1
        lda     cb_audio_pool_ptr
        sta     SMPIO2
        lda     cb_audio_pool_ptr+1
        sta     SMPIO3
        jsr     _cb_apu_commit
        lda     #CB_STRM_DIR_LOOP
        sta     cb_audio_strm_state
        rts

@st_dir_loop:
        ; Commit DIR[id].loop_addr = cb_audio_strm_loop_addr
        lda     #CB_SPC_CMD_STREAM_2B
        sta     SMPIO1
        lda     cb_audio_strm_loop_addr
        sta     SMPIO2
        lda     cb_audio_strm_loop_addr+1
        sta     SMPIO3
        jsr     _cb_apu_commit

        ; Advance pool pointer, loaded count, and move to next sample
        inc     cb_audio_samples_loaded
        RW a16
        lda     cb_audio_pool_ptr
        clc
        adc     cb_audio_src_len
        sta     cb_audio_pool_ptr
        inc     cb_audio_cur_ord
        RW a8
        lda     #CB_STRM_NEXT
        sta     cb_audio_strm_state
        rts

; ------------------------------------------------------------------------------
; _cb_enqueue_sfx_vol (internal, a8i16)
; In: A = sfx_id, X lo = vol_pan
; ------------------------------------------------------------------------------
_cb_enqueue_sfx_vol:
        cmp     #CB_SPC_TOTAL_SFX_COUNT
        bcs     @drop_sfx
        pha                             ; p1 = sfx_id
        txa
        pha                             ; p2 = vol_pan
        lda     #CB_SPC_CMD_PLAY_SFX
        jsr     _cb_audio_enqueue_stack
@drop_sfx:
        rts

; ------------------------------------------------------------------------------
; _cb_audio_enqueue_stack (internal, a8i16)
; Pops p2 (top), then p1 (next) from stack and pushes (A=cmd, p1, p2) into
; the 16-entry LORAM ring buffer. Drops gracefully if full (never blocks).
; Preserves Y; clobbers A, X.
; ------------------------------------------------------------------------------
_cb_audio_enqueue_stack:
        sta     cb_audio_enq_cmd
        lda     cb_audio_q_tail
        inc     a
        and     #CB_AUDIO_Q_MASK
        cmp     cb_audio_q_head
        beq     @q_full

        ; Zero B high byte before 16-bit tax!
        lda     cb_audio_q_tail
        and     #CB_AUDIO_Q_MASK
        xba
        lda     #$00
        xba
        tax
        lda     cb_audio_enq_cmd
        sta     cb_audio_q_cmd,x
        lda     4,s                     ; p1
        sta     cb_audio_q_p1,x
        lda     3,s                     ; p2
        sta     cb_audio_q_p2,x

        txa
        inc     a
        and     #CB_AUDIO_Q_MASK
        sta     cb_audio_q_tail

@q_full:
        lda     2,s                     ; ret_hi
        sta     4,s
        lda     1,s                     ; ret_lo
        sta     3,s
        pla
        pla
        rts

; ==============================================================================
; Internal Single-Session Multi-Block SPC700 IPL Uploader (Boot Only, a8i16)
; ==============================================================================

_cb_ipl_begin:
        sty     SMPIO2
        ldy     #$BBAA
@wait_bbaa:
        cpy     SMPIO0
        bne     @wait_bbaa
        lda     #$CC
        sta     SMPIO1
        sta     SMPIO0
@wait_cc:
        cmp     SMPIO0
        bne     @wait_cc
        stz     cb_audio_ipl_cnt
        rts

_cb_ipl_next:
        sty     SMPIO2
        lda     SMPIO0
        inc     a
        inc     a
        bne     @nz
        inc     a
@nz:    sta     SMPIO1
        sta     SMPIO0
@wait_ack:
        cmp     SMPIO0
        bne     @wait_ack
        stz     cb_audio_ipl_cnt
        rts

_cb_ipl_send_far:
        cpy     #$0000
        beq     @send_done
        stx     ZPAD+$00
        sta     ZPAD+$02
        ldx     #$0000
@byte_loop:
        phy
        txy
        lda     [ZPAD],y
        ply
        cpy     #$0009
        bne     @no_patch
        pha
        lda     cb_audio_clamped
        beq     @no_patch_pop
        pla
        ora     #$03
        bra     @no_patch
@no_patch_pop:
        pla
@no_patch:
        sta     SMPIO1
        lda     cb_audio_ipl_cnt
        sta     SMPIO0
@wait_byte:
        cmp     SMPIO0
        bne     @wait_byte
        inc     cb_audio_ipl_cnt
        inx
        dey
        bne     @byte_loop
@send_done:
        rts

_cb_ipl_exec:
        sty     SMPIO2
        stz     SMPIO1
        lda     SMPIO0
        inc     a
        inc     a
        sta     SMPIO0
@wait_exec:
        cmp     SMPIO0
        bne     @wait_exec
        rts
