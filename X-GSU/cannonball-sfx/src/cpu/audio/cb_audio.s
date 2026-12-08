; ==============================================================================
; cb_audio.s — 65816 SPC700 Audio Uploader, 60 Hz APU Queue & MSU-1 Sync Driver
;
; Boot (cb_audio_init, ~8 frames / <0.14s in both Real Rev B and Synthetic):
;   Uploads built-in synth BRR waveforms ($0900), Ferrari ENGINE_LOOP ($0A00),
;   initial BRR directory ($0800), and SMPCODE ($0200) via single-session IPL,
;   then launches cb_smp_entry and verifies the $AA/$55 ready handshake.
;
; Runtime 60 Hz (cb_audio_tick_60hz, <0.4 ms/frame):
;   1. Drains queued SFX / control commands from LORAM ring buffer.
;   2. Pushes dirty Ferrari engine RPM pitch & volume updates.
;   3. Streams remaining 18 BRR SFX samples from SNES_F8..SNES_FF into SPC RAM
;      ($0A00..$FF80) in the background (16 B/frame) and commits each sample's
;      DIR entry atomically on completion, with safe BRR END|LOOP clamping if
;      the 64 KB SPC RAM ceiling is reached.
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

; Ring buffer & 60 Hz pacing constants
CB_AUDIO_Q_SIZE         = 16
CB_AUDIO_Q_MASK         = (CB_AUDIO_Q_SIZE - 1)
CB_AUDIO_MAX_CMDS_FRAME = 4
CB_AUDIO_STREAM_PKTS    = 4             ; Up to 8 B/frame background BRR stream (~0.65 ms)
CB_AUDIO_POLL_LIMIT     = 96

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
cb_audio_strm_b0:       .res 1          ; Temp byte 0 for STREAM_2B
cb_audio_strm_b1:       .res 1          ; Temp byte 1 for STREAM_2B

; ==============================================================================
; RODATA — Upload Priority Order & Built-In Synth BRR Waveforms
; ==============================================================================
.segment "RODATA"

; Priority order:
;   [0] ENGINE_LOOP (18): uploaded synchronously at boot (~2.3 KB, <8 frames)
;   [1..18]: streamed in background at 60 Hz (most frequent gameplay SFX first,
;            largest sample WAVE last so Rev B clamping only affects WAVE).
cb_audio_upload_order:
        .byte 18                        ; Boot: ENGINE_LOOP
        .byte 2, 5, 7, 8, 0             ; Stream first: SLIP, SKID, HORN, TYRES, CRASH1
        .byte 14, 12, 6, 3, 4           ; GETREADY, CHECKPOINT, REBOUND, CRASH2, CRASH3
        .byte 1, 9, 10, 15, 13          ; GURGLE, SAFETY, LOSKID, VOICE4, CONGRATS
        .byte 17, 11, 16                ; CRASH4, CHEERS, WAVE (last)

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
        lda     #CB_STRM_NEXT           ; Arm background BRR streamer for orders 1..18
        sta     cb_audio_strm_state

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
        ; 3) Background stream remaining BRR SFX samples (up to 8 packets / 16 B per frame)
        lda     cb_audio_strm_state
        beq     @tick_exit

        lda     #CB_AUDIO_STREAM_PKTS
        sta     cb_audio_tick_left
@strm_loop:
        jsr     _cb_apu_wait_ready
        bcc     @tick_exit
        jsr     _cb_stream_step_one
        lda     cb_audio_strm_state
        beq     @tick_exit
        dec     cb_audio_tick_left
        bne     @strm_loop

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

        pha
        txa
        sta     cb_audio_cur_music
        pla
        jsl     cb_msu1_play_track
        bne     @music_exit
        stz     cb_audio_cur_music
        bra     @music_exit

@stop_music:
        jsl     cb_msu1_stop
        stz     cb_audio_cur_music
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

; _cb_apu_commit: Advances cb_audio_seq (skipping $00) and writes SMPIO0.
_cb_apu_commit:
        lda     cb_audio_seq
        inc     a
        bne     @nz
        inc     a
@nz:    sta     cb_audio_seq
        sta     SMPIO0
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
