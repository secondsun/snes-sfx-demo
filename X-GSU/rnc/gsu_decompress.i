; SuperFX
; Summers Pittman <secondsun@gmail.com>
; RNC method 1 with 0x4000 dictsize Decompress utility functions
;
.ifndef ::__GSU_DECOMPRESS_DEFINED__
::__GSU_DECOMPRESS_DEFINED__ = 1   

.include "libSFX.i"
.include "../common/stack.i"
.include "../common/var.i"
.include "../common/function.i"
.include "../common/util.i"



    .segment "GSURAM"
RNC_HEADER:
        .res .sizeof(rnc_header)
RNC_WORD_BUFFER:
        .res .sizeof(rncbuffer)
RNC_STREAM_STATE:
        .res .sizeof(rnc_stream_state)
literalTable:
        .res .sizeof(hufftree)
; Note: RNC Method 1 stores distance/offset in table 2 and match length in table 3.
; Existing symbol names are retained for compatibility with test suites.
lengthTable:
        .res .sizeof(hufftree)
positionTable:
        .res .sizeof(hufftree)

    .segment "GSUCODE"



; Sets up a two-byte RNC buffer for stream decompression
; In:       data_addr = start of compressed RNC data, bank = bank of compressed data, size_hi = high word of size, size_lo = low word of size
; Out:      Initializes RNC_WORD_BUFFER in GSURAM
; Clobbers: allocated registers
function initialize_buffer data_addr, bank, size_hi, size_lo
        register tmp

        with data_addr
        add #9 ; move to start of compressed data
        with data_addr
        add #9 ; move to start of compressed data

        sm (RNC_WORD_BUFFER + rncbuffer::bank), bank
        sm (RNC_WORD_BUFFER + rncbuffer::address), data_addr
        sm (RNC_WORD_BUFFER + rncbuffer::size), size_hi
        sm (RNC_WORD_BUFFER + rncbuffer::size + 2), size_lo
        iwt tmp, #$12
        sm (RNC_WORD_BUFFER + rncbuffer::index + 2), tmp

        ; initialize index, word, count to 0 (index/size are metadata only; reads track bank/address)
        iwt tmp, #$0
        sm (RNC_WORD_BUFFER + rncbuffer::index), tmp
        sm (RNC_WORD_BUFFER + rncbuffer::word), tmp ; word
        sm (RNC_WORD_BUFFER + rncbuffer::count), tmp ; count

        return
    endfunction


; Reads an RNC header from ROM and stores unpacked fields into RNC_HEADER (ROMB must be set)
; In:       rom_addr = start of header data in ROM
; Out:      header_out = address of header (RNC_HEADER)
; Clobbers: r0, r14, allocated registers
function parseHeader rom_addr : header_out
    register tmp

    from rom_addr
    to r14
    add #4

    ;read uncompressed size
    _romreadword tmp
    sm (RNC_HEADER), tmp
    _romreadword tmp
    sm (RNC_HEADER+2), tmp

    ;read compressed size
    _romreadword tmp
    sm (RNC_HEADER+4), tmp
    _romreadword tmp
    sm (RNC_HEADER+6), tmp

    with r14
    add #5
    
    ;read packs size
    _romreadbyte tmp
    sm (RNC_HEADER+8), tmp

    iwt header_out, #RNC_HEADER
    return header_out
endfunction

; Decompresses an RNC-compressed data stream to destination buffer
; In:       data_addr = start of compressed data, bank = bank of compressed data, output = start of uncompressed buffer, outCounter = byte count
; Out:      Decompressed data written to destination buffer at output
; Clobbers: All
function decompress data_addr, bank, output, outCounter
        register header, bits_arg, subchunks, table_addr, literalLength
        register out_ptr, byte_val, offset, match_count, src_ptr

        from bank
        romb
        call parseHeader data_addr : header

        move out_ptr, output

        ; Consume the 2 RNC lock/key bits (does not reduce outCounter)
        iwt bits_arg, #$2
        call read_buffer bits_arg

        ; do {
        outCounterLoop:
            iwt table_addr, #(literalTable)
            call init_hufftree table_addr
            iwt table_addr, #(lengthTable)
            call init_hufftree table_addr
            iwt table_addr, #(positionTable)
            call init_hufftree table_addr

            iwt bits_arg, #16
            call read_buffer bits_arg : subchunks

            subchunksLoop:
                ; while (subchunks-- > 0)
                with subchunks
                sub #$0
                bne :+
                nop
                iwt r15, #endSubchunksLoop
                nop
                :
                bpl :+
                nop
                iwt r15, #endSubchunksLoop
                nop
                :
                dec subchunks

                ; Copy literalLength raw bytes from source stream
                iwt table_addr, #literalTable
                call decode_next table_addr : literalLength

                literalLengthLoop:
                    with outCounter
                    sub #$0
                    bne :+
                    nop
                    iwt r15, #endOutCounterLoop
                    nop
                    :
                    bpl :+
                    nop
                    iwt r15, #endOutCounterLoop
                    nop
                    :

                    with literalLength
                    sub #$0
                    beq endLiteralLengthLoop
                    nop
                    bmi endLiteralLengthLoop
                    nop
                    dec literalLength

                    call read_source_byte : byte_val
                    from byte_val
                    stb (out_ptr)
                    inc out_ptr
                    dec outCounter
                    bra literalLengthLoop
                    nop
                endLiteralLengthLoop:

                ; If subchunks > 0, copy LZ77 back-reference match
                with subchunks
                sub #$0
                beq skipMatchCopy
                nop
                bmi skipMatchCopy
                nop
                    iwt table_addr, #lengthTable
                    call decode_next table_addr : offset
                    inc offset

                    iwt table_addr, #positionTable
                    call decode_next table_addr : match_count
                    inc match_count
                    inc match_count

                    matchCopyLoop:
                        with outCounter
                        sub #$0
                        bne :+
                        nop
                        iwt r15, #endOutCounterLoop
                        nop
                        :
                        bpl :+
                        nop
                        iwt r15, #endOutCounterLoop
                        nop
                        :

                        with match_count
                        sub #$0
                        beq skipMatchCopy
                        nop
                        bmi skipMatchCopy
                        nop
                        dec match_count

                        from out_ptr
                        to src_ptr
                        sub offset
                        ldb (src_ptr)
                        stb (out_ptr)
                        inc out_ptr
                        dec outCounter
                        bra matchCopyLoop
                        nop
                skipMatchCopy:

                iwt r15, #subchunksLoop
                nop
            endSubchunksLoop:

            ; } while (outCounter > 0)
            with outCounter
            sub #$0
            beq endOutCounterLoop
            nop
            bmi endOutCounterLoop
            nop
            iwt r15, #outCounterLoop
            nop
        endOutCounterLoop:

        return
    endfunction

; Initializes resumable streaming RNC decompression state into a circular lookback buffer.
; Caller must call initialize_buffer first.
; In:       data_addr = start of compressed RNC data, bank = bank of compressed data,
;           buf_base = base address of circular lookback buffer in GSURAM,
;           buf_size = size of circular lookback buffer (e.g. $4000 or 2 * $1800),
;           out_counter = total uncompressed byte count to stream
; Out:      Initializes RNC_STREAM_STATE in GSURAM and consumes the 2 RNC lock/key bits
; Clobbers: r0, r12, r13, r14, allocated registers
function decompress_stream_init data_addr, bank, buf_base, buf_size, out_counter
        register tmp

        from bank
        romb
        call parseHeader data_addr : tmp

        iwt tmp, #2
        call read_buffer tmp

        iwt tmp, #0
        sm (RNC_STREAM_STATE + rnc_stream_state::subchunks), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::literal_length), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::pending_offset), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::pending_count), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::out_index), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp ; RNC_STATE_INIT_CHUNK

        sm (RNC_STREAM_STATE + rnc_stream_state::out_counter), out_counter
        iwt tmp, #0
        sm (RNC_STREAM_STATE + rnc_stream_state::out_counter_hi), tmp
        sm (RNC_STREAM_STATE + rnc_stream_state::buf_base), buf_base
        sm (RNC_STREAM_STATE + rnc_stream_state::buf_size), buf_size

        return
    endfunction

; Sets the 32-bit remaining uncompressed byte count on RNC_STREAM_STATE.
; Call after decompress_stream_init to stream > 32,767 bytes (e.g. full RNC assets).
; In:       total_hi = high 16 bits, total_lo = low 16 bits
; Out:      Updates RNC_STREAM_STATE::out_counter and out_counter_hi
; Clobbers: none
function decompress_stream_set_count total_hi, total_lo
        sm (RNC_STREAM_STATE + rnc_stream_state::out_counter_hi), total_hi
        sm (RNC_STREAM_STATE + rnc_stream_state::out_counter), total_lo
        return
    endfunction

; Leaf helper: copies count literal bytes from RNC_WORD_BUFFER ROM stream into circular buffer.
; In:       count = bytes to copy (> 0), dst_ptr = start address in ring,
;           buf_base = ring start address, buf_end = ring end address (exclusive)
; Out:      dst_out = updated dst_ptr (wrapped within [buf_base..buf_end))
; Clobbers: r0, r12, r14, allocated registers
function _rnc_copy_literals_run count, dst_ptr, buf_base, buf_end : dst_out
        register rnc_bank

        move r12, count
        move dst_out, dst_ptr

        lm rnc_bank, (RNC_WORD_BUFFER + rncbuffer::bank)
        from rnc_bank
        romb
        lm r14, (RNC_WORD_BUFFER + rncbuffer::address)

        lit_run_loop:
            getb ; r0 = byte
            inc r14
            bne lit_run_nobank
            nop
                inc rnc_bank
                from rnc_bank
                romb
                iwt r14, #$8000
            lit_run_nobank:
            stb (dst_out)
            inc dst_out
            from dst_out
            cmp buf_end
            bne :+
            nop
                move dst_out, buf_base
            :
            dec r12
            bne lit_run_loop
            nop

        sm (RNC_WORD_BUFFER + rncbuffer::bank), rnc_bank
        sm (RNC_WORD_BUFFER + rncbuffer::address), r14
        return dst_out
    endfunction

; Leaf helper: copies count LZ77 match bytes inside circular buffer [buf_base..buf_end).
; In:       count = bytes to copy (> 0), src_ptr = match source in ring,
;           dst_ptr = destination in ring, buf_base = ring start, buf_end = ring end (exclusive)
; Out:      dst_out = updated dst_ptr (wrapped within [buf_base..buf_end))
; Clobbers: r0, r12, allocated registers
function _rnc_copy_match_run count, src_ptr, dst_ptr, buf_base, buf_end : dst_out
        move r12, count
        move dst_out, dst_ptr

        match_run_loop:
            ldb (src_ptr) ; r0 = byte
            inc src_ptr
            from src_ptr
            cmp buf_end
            bne :+
            nop
                move src_ptr, buf_base
            :
            stb (dst_out)
            inc dst_out
            from dst_out
            cmp buf_end
            bne :+
            nop
                move dst_out, buf_base
            :
            dec r12
            bne match_run_loop
            nop

        return dst_out
    endfunction

; Decompresses up to frame_bytes into the circular lookback buffer configured by
; decompress_stream_init, then yields with all resumable state persisted in RNC_STREAM_STATE.
; Supports 32-bit out_counter (out_counter_hi:out_counter) and register-hoisted inner loops.
; In:       frame_bytes = max bytes to decompress in this call (positive 16-bit)
; Out:      produced = number of bytes actually written (<= frame_bytes; 0 when stream finished)
; Clobbers: All
function decompress_frame frame_bytes : produced
        register tmp, ptr, out_index, remaining

        iwt produced, #0

        ; if (frame_bytes <= 0) return 0
        with frame_bytes
        sub #0
        beq stream_early_zero
        nop
        bmi stream_early_zero
        nop

        ; Compute remaining = min(frame_bytes, (out_counter_hi:out_counter))
        lm ptr, (RNC_STREAM_STATE + rnc_stream_state::out_counter_hi)
        lm tmp, (RNC_STREAM_STATE + rnc_stream_state::out_counter)
        with ptr
        add #0
        bne stream_hi_nonzero
        nop
            ; out_counter_hi == 0: check out_counter == 0
            with tmp
            add #0
            beq stream_early_zero
            nop
            ; Unsigned min(out_counter, frame_bytes):
            ; if out_counter has bit 15 set, it is >= positive signed frame_bytes.
            bmi stream_hi_nonzero
            nop
            from tmp
            cmp frame_bytes
            bpl stream_hi_nonzero
            nop
                move remaining, tmp
                bra stream_have_remaining
                nop
        stream_hi_nonzero:
            move remaining, frame_bytes
            bra stream_have_remaining
            nop
        stream_early_zero:
            iwt r15, #stream_done_zero
            nop
        stream_have_remaining:

        lm out_index, (RNC_STREAM_STATE + rnc_stream_state::out_index)

        stream_dispatch:
            with remaining
            sub #0
            beq stream_yield_jump
            nop
            bmi stream_yield_jump
            nop
            bra :+
            nop
            stream_yield_jump:
            iwt r15, #stream_yield
            nop
            :

            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::state)
            from tmp
            sub #RNC_STATE_INIT_CHUNK
            bne :+
            nop
            iwt r15, #stream_init_chunk
            nop
            :
            from tmp
            sub #RNC_STATE_READ_LITERAL
            bne :+
            nop
            iwt r15, #stream_read_literal
            nop
            :
            from tmp
            sub #RNC_STATE_COPY_LITERALS
            bne :+
            nop
            iwt r15, #stream_copy_literals
            nop
            :
            from tmp
            sub #RNC_STATE_READ_MATCH
            bne :+
            nop
            iwt r15, #stream_read_match
            nop
            :
            iwt r15, #stream_copy_match
            nop

        ; --- State 0: RNC_STATE_INIT_CHUNK ---
        stream_init_chunk:
            iwt ptr, #(literalTable)
            call init_hufftree ptr
            iwt ptr, #(lengthTable)
            call init_hufftree ptr
            iwt ptr, #(positionTable)
            call init_hufftree ptr

            iwt tmp, #16
            call read_buffer tmp : ptr
            sm (RNC_STREAM_STATE + rnc_stream_state::subchunks), ptr

            with ptr
            sub #0
            beq :+
            nop
            bmi :+
            nop
                iwt tmp, #RNC_STATE_READ_LITERAL
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
            :
            iwt r15, #stream_dispatch
            nop

        ; --- State 1: RNC_STATE_READ_LITERAL ---
        stream_read_literal:
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::subchunks)
            with ptr
            sub #0
            beq stream_back_to_init
            nop
            bmi stream_back_to_init
            nop
            bra :+
            nop
            stream_back_to_init:
                iwt tmp, #RNC_STATE_INIT_CHUNK
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                iwt r15, #stream_dispatch
                nop
            :
            dec ptr
            sm (RNC_STREAM_STATE + rnc_stream_state::subchunks), ptr

            iwt ptr, #literalTable
            call decode_next ptr : tmp
            sm (RNC_STREAM_STATE + rnc_stream_state::literal_length), tmp

            with tmp
            sub #0
            beq :+
            nop
                iwt tmp, #RNC_STATE_COPY_LITERALS
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                iwt r15, #stream_dispatch
                nop
            :
            iwt tmp, #RNC_STATE_READ_MATCH
            sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
            iwt r15, #stream_dispatch
            nop

        ; --- State 2: RNC_STATE_COPY_LITERALS (delegates to leaf helper) ---
        stream_copy_literals:
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::literal_length)
            with tmp
            add #0
            beq stream_lit_done
            nop
            bmi stream_lit_done
            nop

            ; Batch count = min(remaining, literal_length)
            from tmp
            cmp remaining
            bpl :+
            nop
                move r12, tmp
                bra :++
                nop
            :
                move r12, remaining
            :
            with tmp
            sub r12
            sm (RNC_STREAM_STATE + rnc_stream_state::literal_length), tmp
            with remaining
            sub r12
            with produced
            add r12

            ; Call _rnc_copy_literals_run(count, dst_ptr, buf_base, buf_end) : dst_out
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::buf_base)
            from ptr
            to out_index
            add out_index
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::buf_size)
            from ptr
            add tmp ; r0 = buf_end
            move r13, r0
            call _rnc_copy_literals_run r12, out_index, ptr, r13 : out_index
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::buf_base)
            with out_index
            sub ptr

            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::literal_length)
            with tmp
            add #0
            beq stream_lit_done
            nop
            iwt r15, #stream_yield
            nop

            stream_lit_done:
                iwt tmp, #RNC_STATE_READ_MATCH
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                iwt r15, #stream_dispatch
                nop

        ; --- State 3: RNC_STATE_READ_MATCH ---
        stream_read_match:
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::subchunks)
            with ptr
            sub #0
            beq stream_match_back_to_init
            nop
            bmi stream_match_back_to_init
            nop

            iwt ptr, #lengthTable
            call decode_next ptr : tmp
            inc tmp
            sm (RNC_STREAM_STATE + rnc_stream_state::pending_offset), tmp

            iwt ptr, #positionTable
            call decode_next ptr : tmp
            inc tmp
            inc tmp
            sm (RNC_STREAM_STATE + rnc_stream_state::pending_count), tmp

            iwt tmp, #RNC_STATE_COPY_MATCH
            sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
            iwt r15, #stream_dispatch
            nop

            stream_match_back_to_init:
                iwt tmp, #RNC_STATE_INIT_CHUNK
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                iwt r15, #stream_dispatch
                nop

        ; --- State 4: RNC_STATE_COPY_MATCH (delegates to leaf helper) ---
        stream_copy_match:
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::pending_count)
            with tmp
            add #0
            beq stream_match_done
            nop
            bmi stream_match_done
            nop

            ; Batch count = min(remaining, pending_count)
            from tmp
            cmp remaining
            bpl :+
            nop
                move r12, tmp
                bra :++
                nop
            :
                move r12, remaining
            :
            with tmp
            sub r12
            sm (RNC_STREAM_STATE + rnc_stream_state::pending_count), tmp
            with remaining
            sub r12
            with produced
            add r12

            ; src_index = out_index - pending_offset (wrap if < 0)
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::pending_offset)
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::buf_size)
            from out_index
            sub tmp
            bpl :+
            nop
                add ptr
            :
            ; Call _rnc_copy_match_run(count, src_ptr, dst_ptr, buf_base, buf_end) : dst_out
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::buf_base)
            with out_index
            add tmp ; dst_ptr
            add tmp ; r0 = src_ptr
            move r13, r0
            with ptr
            add tmp ; ptr = buf_end
            call _rnc_copy_match_run r12, r13, out_index, tmp, ptr : out_index
            lm ptr, (RNC_STREAM_STATE + rnc_stream_state::buf_base)
            with out_index
            sub ptr

            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::pending_count)
            with tmp
            add #0
            beq stream_match_done
            nop
            iwt r15, #stream_yield
            nop

            stream_match_done:
                lm ptr, (RNC_STREAM_STATE + rnc_stream_state::subchunks)
                with ptr
                sub #0
                beq :+
                nop
                bmi :+
                nop
                    iwt tmp, #RNC_STATE_READ_LITERAL
                    sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                    iwt r15, #stream_dispatch
                    nop
                :
                iwt tmp, #RNC_STATE_INIT_CHUNK
                sm (RNC_STREAM_STATE + rnc_stream_state::state), tmp
                iwt r15, #stream_dispatch
                nop

        stream_yield:
            sm (RNC_STREAM_STATE + rnc_stream_state::out_index), out_index
            ; 32-bit subtract: (out_counter_hi:out_counter) -= produced
            lm tmp, (RNC_STREAM_STATE + rnc_stream_state::out_counter)
            from tmp
            sub produced
            bcs :+
            nop
                ; borrow from high word
                lm ptr, (RNC_STREAM_STATE + rnc_stream_state::out_counter_hi)
                dec ptr
                sm (RNC_STREAM_STATE + rnc_stream_state::out_counter_hi), ptr
            :
            sm (RNC_STREAM_STATE + rnc_stream_state::out_counter), r0

        stream_done_zero:
            return produced
    endfunction

; Reads one raw byte from the RNC source stream without disturbing word/count bit buffer
; In:       None (reads RNC_WORD_BUFFER bank/address)
; Out:      byte_out = byte read (zero-extended)
; Clobbers: r0, r14, allocated registers
function read_source_byte : byte_out
        register rnc_bank

        lm rnc_bank, (RNC_WORD_BUFFER + rncbuffer::bank)
        from rnc_bank
        romb
        lm r14, (RNC_WORD_BUFFER + rncbuffer::address)

        to byte_out
        getb
        inc r14
        bne noBankChangeSrc
        nop
            inc rnc_bank
            from rnc_bank
            romb
            iwt r14, #$8000
        noBankChangeSrc:

        sm (RNC_WORD_BUFFER + rncbuffer::bank), rnc_bank
        sm (RNC_WORD_BUFFER + rncbuffer::address), r14
        return byte_out
    endfunction

; Reads specified number of bits from the RNC bitstream
; In:       bit_count = number of bits to read
; Out:      out = bits read
; Clobbers: r0, r12, r13, r14, allocated registers
function read_buffer bit_count : out
        register rnc_bank, bitflag, rnc_word, rnc_count
    
        lm rnc_bank, (RNC_WORD_BUFFER + rncbuffer::bank); bank
        from rnc_bank
        romb
        lm r14, (RNC_WORD_BUFFER + rncbuffer::address); address

        iwt out, #0 ; out
        iwt bitflag, #1 ; bitflag
        lm rnc_word, (RNC_WORD_BUFFER + rncbuffer::word); word
        lm rnc_count, (RNC_WORD_BUFFER + rncbuffer::count); count
        break_for_word1:
        forR bit_count
            with rnc_count
            add #0
            bne countFine
            nop
                ; Refill 16-bit little-endian word with LoROM bank wrap ($FFFF -> bank+1:$8000)
                to rnc_word
                getb
                inc r14
                bne noBankChangeLo
                nop
                    inc rnc_bank
                    from rnc_bank
                    romb
                    iwt r14, #$8000
                noBankChangeLo:

                with rnc_word
                getbh
                inc r14
                bne noBankChangeHi
                nop
                    inc rnc_bank
                    from rnc_bank
                    romb
                    iwt r14, #$8000
                noBankChangeHi:

                ;count = 16
                iwt rnc_count, #16
            countFine:
            from rnc_word
            and #1
            beq afterWrite
            nop
                ;out = out or bitflag
                with out
                or bitflag
            afterWrite:

            ;word = word shr 1
            with rnc_word
            lsr
            ;bitflag = bitflag shl 1
            shl bitflag
            ;count -= 1
            dec rnc_count
        endfor

        sm (RNC_WORD_BUFFER + rncbuffer::bank), rnc_bank ; bank
        sm (RNC_WORD_BUFFER + rncbuffer::address), r14 ; address
        sm (RNC_WORD_BUFFER + rncbuffer::word), rnc_word ; word
        sm (RNC_WORD_BUFFER + rncbuffer::count), rnc_count ; count
        break_for_word2:
        return out
    endfunction

; Peeks specified number of bits from the RNC bitstream without advancing RNC_WORD_BUFFER
; In:       bit_count = number of bits to peek
; Out:      out = bits peeked
; Clobbers: r0, r12, r13, r14, allocated registers
function peek_buffer bit_count : out
        register rnc_bank, bitflag, rnc_word, rnc_count

        lm rnc_bank, (RNC_WORD_BUFFER + rncbuffer::bank)
        from rnc_bank
        romb
        lm r14, (RNC_WORD_BUFFER + rncbuffer::address)

        iwt out, #0
        iwt bitflag, #1
        lm rnc_word, (RNC_WORD_BUFFER + rncbuffer::word)
        lm rnc_count, (RNC_WORD_BUFFER + rncbuffer::count)
        forR bit_count
            with rnc_count
            add #0
            bne peekCountFine
            nop
                to rnc_word
                getb
                inc r14
                bne peekNoBankChangeLo
                nop
                    inc rnc_bank
                    from rnc_bank
                    romb
                    iwt r14, #$8000
                peekNoBankChangeLo:

                with rnc_word
                getbh
                inc r14
                bne peekNoBankChangeHi
                nop
                    inc rnc_bank
                    from rnc_bank
                    romb
                    iwt r14, #$8000
                peekNoBankChangeHi:

                iwt rnc_count, #16
            peekCountFine:
            from rnc_word
            and #1
            beq peekAfterWrite
            nop
                with out
                or bitflag
            peekAfterWrite:

            with rnc_word
            lsr
            shl bitflag
            dec rnc_count
        endfor

        return out
    endfunction

; Decodes the next symbol from the RNC bitstream using a Huffman table
; In:       table_addr = address of hufftree structure
; Out:      value = decoded RNC symbol value
; Clobbers: All
function decode_next table_addr : value
        register node_ptr, idx, peek16, depth, enc, mask, shift_cnt, hi_bit

        iwt shift_cnt, #16
        call peek_buffer shift_cnt : peek16

        from table_addr
        to node_ptr
        add #hufftree::nodes
        iwt idx, #0

        decodeNextLoop:
            ; Bounds check: guard against idx >= nodeCount on corrupt streams
            ldw (table_addr)
            cmp idx
            beq decodeNextNotFoundJump
            nop
            bpl :+
            nop
            decodeNextNotFoundJump:
            iwt r15, #decodeNextNotFound
            nop
            :

            ; Load node.depth
            to depth
            ldw (node_ptr)
            with depth
            add #0
            beq decodeNextAdvance
            nop

            ; Build mask = (1 << depth) - 1
            iwt mask, #0
            forR depth
                shl mask
                with mask
                or #1
            endfor

            ; Load node.encoding (at node_ptr + node::encoding)
            inc node_ptr
            inc node_ptr
            to enc
            ldw (node_ptr)
            dec node_ptr
            dec node_ptr

            ; Check (peek16 & mask) == encoding
            from peek16
            and mask
            cmp enc
            beq decodeNextMatched
            nop

        decodeNextAdvance:
            with node_ptr
            add #.sizeof(node)
            inc idx
            bra decodeNextLoop
            nop

        decodeNextNotFound:
            iwt value, #0
            return value

        decodeNextMatched:
            ; Advance bitstream by matched node's bitdepth
            call read_buffer depth

            ; if (i < 2) return i
            from idx
            sub #2
            bpl decodeNextExtra
            nop
                move value, idx
                return value

        decodeNextExtra:
            ; return read_buffer(i - 1) | (1 << (i - 1))
            move shift_cnt, idx
            dec shift_cnt
            call read_buffer shift_cnt : value

            iwt hi_bit, #1
            forR shift_cnt
                shl hi_bit
            endfor

            with value
            or hi_bit
            return value
    endfunction

; Reads Huffman tree header and builds decoding table for RNC stream
; In:       address = address of hufftree structure to initialize
; Out:      Hufftree structure at address populated
; Clobbers: All
function init_hufftree address
        register ptr, node_ptr, node_count, bits_arg, bit_depth
        register div, value, bits_count, idx, enc_ptr, shift_div, shift_val, encoding

        move ptr, address ; ptr = address of hufftree
        ; Clear hufftree buffer (word writes, so loop size/2 times)
        for (.sizeof(hufftree) / 2)
            iwt r0, #0
            stw (ptr)
            inc ptr
            inc ptr
        endfor
        iwt bits_arg, #$5 ; bits to read
        call read_buffer bits_arg : node_count

        from node_count ; node count
        stw (address) ; store node count
        
        ;set node_ptr to start of nodes for hufftree (at address)
        from address
        to node_ptr
        add #hufftree::nodes ; node_ptr = address of nodes

        forR node_count ; for each node in hufftree 
            ;read node
            iwt bits_arg, #$4 ; bits to read
            call read_buffer bits_arg : bit_depth
            from bit_depth ;save bitdepth to node
            stw (node_ptr)    
            with node_ptr
            add #.sizeof(node) ;point node_ptr at next node
        endfor

        ;var div = 0x8000u
        ;var value = 0u;
        ;var bits_count = 1;

        iwt div, #$8000 ; div
        iwt value, #0 ; value
        iwt bits_count, #$1 ; bits_count

        ;while (bits_count <= 16) 
        init_encoding:
        iwt r0, #16
        cmp bits_count
        bmi end_init_encoding
        nop
            ;var i = 0
            iwt idx, #0 ; idx = i
            init_encoding_loop: 
            ;while (true) {
                ;if (i >= nodeCount) {
                    ldw (address) ; r0 = nodeCount
                    cmp idx       ; nodeCount - idx
                    beq :+
                    nop
                    bpl set_encoding
                    nop
                    :
                    ;bits_count++
                    inc bits_count
                    ;div = div shr 1
                    with div
                    lsr
                    ;break
                    bra end_init_encoding_loop
                    nop
                ;} endif
                set_encoding:    
                ;nodes[i].bitdepth
                ;set enc_ptr to start of nodes for hufftree (at address)
                from address
                add #hufftree::nodes ; r0 = address of nodes[0]

                from idx ; idx = i
                to enc_ptr
                mult #.sizeof(node) ; enc_ptr = offset of nodes[i]
                to enc_ptr
                add enc_ptr ; enc_ptr = r0 + enc_ptr = address of nodes[i] 

                ldw (enc_ptr) ; r0 = nodes[i].bitdepth
                cmp bits_count ; bits_count
                bne skip_encoding
                nop
                ;if (nodes[i].bitdepth == bits_count) {
                ;   nodes[i].encoding = inverse_bits(value / div, bits_count)
                
                with enc_ptr
                add #node::encoding ; enc_ptr = address of nodes[i].encoding
                move shift_div, div
                move shift_val, value ; shift_val = value
                ;shift_val = value / div (div is always a power of 2, so we can just shift right)
                :
                    from shift_div
                    sub #1
                    beq :+
                    nop
                    with shift_val
                    lsr
                    with shift_div
                    lsr
                    bra :-
                    nop
                :    
                ; inverse_bits(value / div, bits_count)
                call inverse_bits shift_val, bits_count : encoding
                saveEncoding:
                
                from encoding
                stw (enc_ptr)

                ;   value += div
                with value
                add div
                ;}
                skip_encoding:
                inc idx ; i++
            bra init_encoding_loop
            nop ; } endwhile 
            end_init_encoding_loop:
        ; } endwhile
        bra init_encoding
        nop            
        end_init_encoding:
    
    return
    endfunction

; Reverses bit order of a given value up to bit count
; In:       val = value to invert, bits_count = bit count
; Out:      out = bit-reversed value
; Clobbers: r0, allocated registers
function inverse_bits val, bits_count : out
        ;var i = 0
        iwt out, #0 ; out = i = 0
        ;while (bitsCount-- != 0) {
        inverse_bits_loop:
        with bits_count
        add #0
        beq end_inverse_bits_loop
        nop
            ;    i = i shl 1
            shl out
            ;    if (value and 1u != 0u) {
            from val
            and #1
            beq inverse_bits_if
                nop
                ; i = i or 1
                with out
                or #1
            inverse_bits_if:    
            ;    }
            ;    value = value shr 1
            with val
            lsr
            ;}
        dec bits_count
        bra inverse_bits_loop
        nop
        end_inverse_bits_loop:
        ;return i
    return out
    endfunction

; ==============================================================================
; RAM-Source RNC Method 1 Decompressor (Single-Window Cached + 256B Prefix LUTs)
;
; Decompresses a single or multi-pack RNC Method 1 stream residing in GSURAM
; ($70xxxx) into a flat destination buffer in GSURAM (e.g. MSU-1 staged frames).
; No ROMB switching, no LoROM bank wrapping, no circular ring-buffer checks.
;
; Cache layout:
;   Cold setup (_rnc_ram_read_bits, _rnc_ram_peek16, _rnc_ram_decode_slow,
;   _rnc_ram_inv, _rnc_ram_init_huff, _rnc_ram_init_pack) sits BEFORE the hot
;   window. Inside _rnc_ram_run_slice, a single inline `cache` instruction at
;   16-byte-aligned `_rnc_ram_hot_start` locks CBR to the entire per-symbol
;   subchunk loop, O(1) 8-bit Huffman LUT decoder, literal copy, and LZ77 match
;   copy (with offset==1 RLE fast path) — all fitting inside <= 512 bytes.
;   CBR stays locked across Half 0, Half 1, and every subsequent frame with zero
;   redundant cache flushes.
; ==============================================================================

.segment "GSURAM"
RNC_RAM_SRC:        .res 2              ; Next compressed byte address in GSURAM
RNC_RAM_WORD:       .res 2              ; Current 16-bit LE bit buffer (upper bits 0)
RNC_RAM_COUNT:      .res 2              ; Remaining valid bits in RNC_RAM_WORD (0..16)
RNC_RAM_DST:        .res 2              ; Current flat output write cursor in GSURAM
RNC_RAM_REM:        .res 2              ; Remaining total uncompressed bytes in frame
RNC_RAM_SUB:        .res 2              ; Remaining subchunks in active pack
RNC_RAM_LIT:        .res 2              ; Remaining literal bytes in active run
RNC_RAM_MOFF:       .res 2              ; Active LZ77 match offset (1-based)
RNC_RAM_MLEN:       .res 2              ; Remaining match bytes in active run
RNC_RAM_STATE:      .res 2              ; Resumable FSM state (0..4)
RNC_RAM_SLICE_REM:  .res 2              ; Requested slice byte count (produced output)
RNC_RAM_DEEP_TBL:   .res 2              ; Slow-path Huffman table ptr (depth >= 9)
RNC_RAM_DEEP_VAL:   .res 2              ; Slow-path decoded value output
RNC_POW2_TAB:       .res 32             ; 16 words: 1 << i (i = 0..15)
RNC_MASK_TAB:       .res 32             ; 16 words: (1 << i) - 1 (i = 0..15)
RNC_LUT_LIT:        .res 256            ; 8-bit prefix LUT for literalTable
RNC_LUT_OFF:        .res 256            ; 8-bit prefix LUT for lengthTable (offset)
RNC_LUT_LEN:        .res 256            ; 8-bit prefix LUT for positionTable (length)

.segment "GSUCODE"

; Cold helper: reads bit_count bits (LSB-first) from GSURAM RNC bitstream.
function _rnc_ram_read_bits bit_count : out
    register src_ptr, bitflag, rnc_word, rnc_count

    iwt out, #0
    with bit_count
    add #0
    beq rr_done
    nop

    lm src_ptr, (RNC_RAM_SRC)
    lm rnc_word, (RNC_RAM_WORD)
    lm rnc_count, (RNC_RAM_COUNT)
    iwt bitflag, #1

    forR bit_count
        with rnc_count
        add #0
        bne rr_cnt_ok
        nop
            to rnc_word
            ldb (src_ptr)
            inc src_ptr
            ldb (src_ptr)
            inc src_ptr
            swap
            or rnc_word
            move rnc_word, r0
            iwt rnc_count, #16
        rr_cnt_ok:
        from rnc_word
        and #1
        beq rr_zero
        nop
            with out
            or bitflag
        rr_zero:
        with rnc_word
        lsr
        shl bitflag
        dec rnc_count
    endfor

    sm (RNC_RAM_SRC), src_ptr
    sm (RNC_RAM_WORD), rnc_word
    sm (RNC_RAM_COUNT), rnc_count
rr_done:
    return out
endfunction

; Cold helper: peeks 16 bits (LSB-first) from GSURAM bitstream without advancing state.
function _rnc_ram_peek16 : out
    register src_ptr, bitflag, rnc_word, rnc_count, cnt

    lm src_ptr, (RNC_RAM_SRC)
    lm rnc_word, (RNC_RAM_WORD)
    lm rnc_count, (RNC_RAM_COUNT)
    iwt out, #0
    iwt bitflag, #1
    iwt cnt, #16

    forR cnt
        with rnc_count
        add #0
        bne rp_cnt_ok
        nop
            to rnc_word
            ldb (src_ptr)
            inc src_ptr
            ldb (src_ptr)
            inc src_ptr
            swap
            or rnc_word
            move rnc_word, r0
            iwt rnc_count, #16
        rp_cnt_ok:
        from rnc_word
        and #1
        beq rp_zero
        nop
            with out
            or bitflag
        rp_zero:
        with rnc_word
        lsr
        shl bitflag
        dec rnc_count
    endfor

    return out
endfunction

; Cold fallback: decodes any 1..16-bit Huffman symbol from RNC_RAM_DEEP_TBL
; and writes the decoded RNC value into RNC_RAM_DEEP_VAL.
function _rnc_ram_decode_slow
    register table_addr, node_ptr, idx, peek16, depth, enc, mask, shift_cnt, hi_bit, value

    lm table_addr, (RNC_RAM_DEEP_TBL)
    call _rnc_ram_peek16 : peek16
    from table_addr
    to node_ptr
    add #hufftree::nodes
    iwt idx, #0

rrds_loop:
    ldw (table_addr)
    cmp idx
    beq rrds_notfound_j
    nop
    bpl :+
    nop
rrds_notfound_j:
    iwt r15, #rrds_notfound
    nop
:
    to depth
    ldw (node_ptr)
    with depth
    add #0
    beq rrds_adv
    nop

    ; Load mask = (depth == 16) ? $FFFF : RNC_MASK_TAB[depth]
    from depth
    sub #15
    sub #1
    bne :+
    nop
        iwt mask, #$FFFF
        bra rrds_have_mask
        nop
    :
    from depth
    add depth
    iwt mask, #RNC_MASK_TAB
    to mask
    add mask
    to mask
    ldw (mask)

rrds_have_mask:
    inc node_ptr
    inc node_ptr
    to enc
    ldw (node_ptr)
    dec node_ptr
    dec node_ptr

    from peek16
    and mask
    cmp enc
    beq rrds_match
    nop

rrds_adv:
    with node_ptr
    add #.sizeof(node)
    inc idx
    bra rrds_loop
    nop

rrds_notfound:
    iwt value, #0
    sm (RNC_RAM_DEEP_VAL), value
    return

rrds_match:
    call _rnc_ram_read_bits depth
    from idx
    sub #2
    bpl rrds_extra
    nop
    sm (RNC_RAM_DEEP_VAL), idx
    return

rrds_extra:
    move shift_cnt, idx
    dec shift_cnt
    call _rnc_ram_read_bits shift_cnt : value
    from shift_cnt
    add shift_cnt
    iwt hi_bit, #RNC_POW2_TAB
    to hi_bit
    add hi_bit
    to hi_bit
    ldw (hi_bit)
    with value
    or hi_bit
    sm (RNC_RAM_DEEP_VAL), value
    return
endfunction

; Cold helper: reverses bits_count bits of val.
function _rnc_ram_inv val, bits_count : out
    iwt out, #0
    rri_loop:
        with bits_count
        add #0
        beq rri_done
        nop
        shl out
        from val
        and #1
        beq :+
        nop
            with out
            or #1
        :
        with val
        lsr
        dec bits_count
        bra rri_loop
        nop
    rri_done:
    return out
endfunction

; Cold helper: fills 256-byte prefix LUT at (RNC_RAM_DEEP_TBL) for one symbol
; with 1 <= bits_count <= 8 and idx < 16.
function _rnc_ram_fill_lut bits_count, idx, encoding
    register entry, stride, ptr

    ; entry = (bits_count << 4) | idx
    from bits_count
    add bits_count
    add r0
    add r0
    add r0
    to entry
    or idx

    ; stride = RNC_POW2_TAB[bits_count] (2..256)
    from bits_count
    add bits_count
    iwt stride, #RNC_POW2_TAB
    to stride
    add stride
    to stride
    ldw (stride)

    ; r12 = count = 256 >> bits_count = RNC_POW2_TAB[8 - bits_count] (1..128)
    ibt r0, #8
    sub bits_count
    add r0
    iwt ptr, #RNC_POW2_TAB
    add ptr
    to r12
    ldw (r0)

    ; ptr = lut_addr + encoding
    lm ptr, (RNC_RAM_DEEP_TBL)
    with ptr
    add encoding

    move r13, r15
    from entry
    stb (ptr)
    with ptr
    add stride
    loop
    nop
    return
endfunction

; Cold helper: builds an RNC Huffman decode table at table_addr AND its
; 256-byte O(1) prefix LUT at lut_addr from the GSURAM bitstream.
function _rnc_ram_init_huff table_addr, lut_addr
    register ptr, count_tmp, div, value, bits_count, idx, enc_ptr, nonzero_cnt

    sm (RNC_RAM_DEEP_TBL), lut_addr

    ; Clear hufftree (word-wide)
    move ptr, table_addr
    iwt r12, #(.sizeof(hufftree) / 2)
    iwt r0, #0
    move r13, r15
    stw (ptr)
    inc ptr
    loop
    inc ptr

    ; Clear 256-byte LUT (128 words = 0 -> deep fallback)
    lm ptr, (RNC_RAM_DEEP_TBL)
    iwt r12, #128
    iwt r0, #0
    move r13, r15
    stw (ptr)
    inc ptr
    loop
    inc ptr

    iwt count_tmp, #5
    call _rnc_ram_read_bits count_tmp : count_tmp
    from count_tmp
    stw (table_addr)

    with count_tmp
    add #0
    bne :+
    nop
        iwt r15, #rrih_done
        nop
    :

    from table_addr
    to ptr
    add #hufftree::nodes
    iwt nonzero_cnt, #0

    forR count_tmp
        iwt enc_ptr, #4
        call _rnc_ram_read_bits enc_ptr : enc_ptr
        from enc_ptr
        stw (ptr)
        with enc_ptr
        add #0
        beq :+
        nop
            inc nonzero_cnt
        :
        with ptr
        add #.sizeof(node)
    endfor

    with nonzero_cnt
    add #0
    bne :+
    nop
        iwt r15, #rrih_done
        nop
    :

    iwt div, #$8000
    iwt value, #0
    iwt bits_count, #1

rrih_outer:
    with nonzero_cnt
    add #0
    bne :+
    nop
        iwt r15, #rrih_done
        nop
    :
    iwt r0, #16
    cmp bits_count
    bpl :+
    nop
        iwt r15, #rrih_done
        nop
    :
    iwt idx, #0

rrih_inner:
    ldw (table_addr)
    cmp idx
    beq rrih_next_bc
    nop
    bpl :+
    nop
rrih_next_bc:
    inc bits_count
    with div
    lsr
    bra rrih_outer
    nop
:
    from table_addr
    add #hufftree::nodes
    from idx
    to enc_ptr
    mult #.sizeof(node)
    to enc_ptr
    add enc_ptr

    ldw (enc_ptr)
    cmp bits_count
    beq :+
    nop
        iwt r15, #rrih_skip
        nop
    :
    with enc_ptr
    add #node::encoding

    ; shift_val = value >> (16 - bits_count)
    iwt r0, #16
    to r12
    sub bits_count
    move r0, value
    with r12
    add #0
    beq :+
    nop
        move r13, r15
        loop
        lsr
    :
    move count_tmp, r0
    call _rnc_ram_inv count_tmp, bits_count : count_tmp
    from count_tmp
    stw (enc_ptr)

    ; Populate 256-byte prefix LUT if bits_count <= 8 and idx < 16
    from bits_count
    sub #9
    bpl rrih_no_lut
    nop
    from idx
    sub #15
    sub #1
    bpl rrih_no_lut
    nop
        call _rnc_ram_fill_lut bits_count, idx, count_tmp

rrih_no_lut:
    with value
    add div
    dec nonzero_cnt

rrih_skip:
    inc idx
    iwt r15, #rrih_inner
    nop

rrih_done:
    return
endfunction

; Cold helper: initializes all 3 Huffman tables + 256B LUTs and reads 16-bit subchunks.
function _rnc_ram_init_pack
    register tbl, lut, cnt, tmp

    iwt tbl, #literalTable
    iwt lut, #RNC_LUT_LIT
    call _rnc_ram_init_huff tbl, lut

    iwt tbl, #lengthTable
    iwt lut, #RNC_LUT_OFF
    call _rnc_ram_init_huff tbl, lut

    iwt tbl, #positionTable
    iwt lut, #RNC_LUT_LEN
    call _rnc_ram_init_huff tbl, lut

    iwt tmp, #16
    call _rnc_ram_read_bits tmp : cnt
    sm (RNC_RAM_SUB), cnt

    iwt tmp, #0
    with cnt
    add #0
    beq :+
    nop
    bmi :+
    nop
        iwt tmp, #1
    :
    sm (RNC_RAM_STATE), tmp
    return
endfunction

; ==============================================================================
; Hot Slice Kernel — Single 16-byte-aligned 512-byte Instruction Cache Window
;
; Persistent registers across the entire slice:
;   r1 = src_ptr  (RNC_RAM_SRC)
;   r2 = bitbuf   (RNC_RAM_WORD, upper 16-bitcnt bits always 0)
;   r3 = bitcnt   (RNC_RAM_COUNT, 0..16)
;   r4 = dst_ptr  (RNC_RAM_DST)
;   r5 = rem      (remaining bytes to produce in this slice)
;   r6 = sub      (RNC_RAM_SUB, remaining subchunks in pack)
;   r7..r9 = scratch, r11 = internal link for _hot_decode, r12/r13 = loop
; ==============================================================================
function _rnc_ram_run_slice
    ; Cold prologue (before .align 16 — runs once per slice)
    lm r1, (RNC_RAM_SRC)
    lm r2, (RNC_RAM_WORD)
    lm r3, (RNC_RAM_COUNT)
    lm r4, (RNC_RAM_DST)
    lm r5, (RNC_RAM_SLICE_REM)
    lm r6, (RNC_RAM_SUB)
    lm r0, (RNC_RAM_STATE)
    bra _rnc_ram_hot_start
    nop

.align 16, $01
_rnc_ram_hot_start:
    ; Single inline `cache` instruction — locks CBR permanently to this 512B window.
    ; On Half 1 and all subsequent frames CBR already matches, avoiding flushes.
    cache

    ; One-time resume dispatch (r0 = state 1..4)
    dec r0
    beq hot_sub_loop
    nop
    dec r0
    beq hot_resume_lit
    nop
    dec r0
    beq hot_read_match
    nop
    iwt r15, #hot_resume_match
    nop

hot_resume_lit:
    lm r7, (RNC_RAM_LIT)
    bra hot_copy_lit_entry
    nop

; --- State 1: decode literal run length ---
hot_sub_loop:
    with r6
    add #0
    bne :+
    nop
        iwt r15, #_cold_next_pack
        nop
    :
    dec r6

    iwt r7, #RNC_LUT_LIT
    link #4
    iwt r15, #_hot_decode
    nop
    with r7
    add #0
    beq hot_read_match
    nop

; --- State 2: copy literal bytes via hardware `loop` ---
hot_copy_lit_entry:
    from r7
    cmp r5
    bmi hot_lit_lt
    nop
    beq hot_lit_eq
    nop
    ; r7 > r5: partial literal run, yield in state 2
    from r7
    to r9
    sub r5
    move r12, r5
    iwt r5, #0
    bra hot_lit_do
    nop
hot_lit_eq:
    iwt r9, #0
    move r12, r5
    iwt r5, #0
    bra hot_lit_do
    nop
hot_lit_lt:
    iwt r9, #0
    with r5
    sub r7
    move r12, r7
hot_lit_do:
    move r13, r15
    ldb (r1)
    inc r1
    stb (r4)
    loop
    inc r4

    with r5
    add #0
    bne hot_read_match
    nop
    ; rem == 0 -> yield (state 2 if r9 > 0 else state 3)
    with r9
    add #0
    beq :+
    nop
        sm (RNC_RAM_LIT), r9
        ibt r0, #2
        iwt r15, #_cold_yield
        nop
    :
    ibt r0, #3
    iwt r15, #_cold_yield
    nop

; --- State 3: decode LZ77 match offset & length ---
hot_read_match:
    with r6
    add #0
    bne :+
    nop
        iwt r15, #_cold_next_pack
        nop
    :
    iwt r7, #RNC_LUT_OFF
    link #4
    iwt r15, #_hot_decode
    nop
    inc r7
    sm (RNC_RAM_MOFF), r7

    iwt r7, #RNC_LUT_LEN
    link #4
    iwt r15, #_hot_decode
    nop
    inc r7
    inc r7
    bra hot_copy_match_entry
    nop

hot_resume_match:
    lm r7, (RNC_RAM_MLEN)

; --- State 4: copy LZ77 match bytes (RLE offset==1 fast path + hardware `loop`) ---
hot_copy_match_entry:
    from r7
    cmp r5
    bmi hot_m_lt
    nop
    beq hot_m_eq
    nop
    from r7
    to r9
    sub r5
    move r12, r5
    iwt r5, #0
    bra hot_m_do
    nop
hot_m_eq:
    iwt r9, #0
    move r12, r5
    iwt r5, #0
    bra hot_m_do
    nop
hot_m_lt:
    iwt r9, #0
    with r5
    sub r7
    move r12, r7
hot_m_do:
    lm r8, (RNC_RAM_MOFF)
    from r8
    sub #1
    bne hot_m_gen
    nop
    ; Fast offset==1 RLE fill (~5-6 cycles/byte)
    from r4
    to r8
    sub #1
    ldb (r8)
    move r13, r15
    stb (r4)
    loop
    inc r4
    bra hot_m_after
    nop
hot_m_gen:
    from r4
    to r8
    sub r8
    move r13, r15
    ldb (r8)
    inc r8
    stb (r4)
    loop
    inc r4
hot_m_after:
    with r5
    add #0
    beq hot_m_yield
    nop
    iwt r15, #hot_sub_loop
    nop
hot_m_yield:
    with r9
    add #0
    beq hot_m_yield_done
    nop
        sm (RNC_RAM_MLEN), r9
        ibt r0, #4
        iwt r15, #_cold_yield
        nop
hot_m_yield_done:
    ibt r0, #1
    with r6
    add #0
    bne :+
    nop
        ibt r0, #0
    :
    iwt r15, #_cold_yield
    nop

; --- Fast O(1) Huffman LUT + register-resident bit-buffer decoder ---
; In:  r7 = LUT base (RNC_LUT_LIT / RNC_LUT_OFF / RNC_LUT_LEN), r11 = return addr
; Out: r7 = decoded RNC symbol value, r1/r2/r3 updated
_hot_decode:
    ; 1. Refill 16 bits if bitcnt == 0
    with r3
    add #0
    bne _hd_have_bits
    nop
        to r2
        ldb (r1)
        inc r1
        ldb (r1)
        inc r1
        swap
        to r2
        or r2
        ibt r3, #16
_hd_have_bits:
    ; 2. Compute peek8 in r0
    from r3
    sub #8
    bpl _hd_peek_fast
    nop
    ; bitcnt is 1..7: peek8 = (bitbuf | (ldb(r1) << bitcnt)) & $FF
    from r3
    add r3
    iwt r8, #RNC_POW2_TAB
    to r8
    add r8
    to r8
    ldw (r8)
    ldb (r1)
    umult r8
    or r2
    bra _hd_lookup
    lob
_hd_peek_fast:
    from r2
    lob
_hd_lookup:
    to r8
    add r7
    to r9
    ldb (r8)
    with r9
    add #0
    bne :+
    nop
        iwt r15, #_cold_decode_deep
        nop
    :
    ; r8 = depth (1..8), r9 = sym (0..15)
    from r9
    lsr
    lsr
    lsr
    to r8
    lsr
    with r9
    and #15

    ; 3. Consume depth (r8, 1..8) bits
    from r3
    sub r8
    bmi _hd_refill_d
    nop
    move r3, r0
    move r12, r8
    move r0, r2
    move r13, r15
    loop
    lsr
    move r2, r0
    bra _hd_after_d
    nop
_hd_refill_d:
    from r8
    to r12
    sub r3
    ibt r3, #16
    with r3
    sub r12
    to r2
    ldb (r1)
    inc r1
    ldb (r1)
    inc r1
    swap
    or r2
    move r13, r15
    loop
    lsr
    move r2, r0
_hd_after_d:
    ; 4. If sym < 2, return sym in r7
    from r9
    sub #2
    bpl _hd_extra
    nop
    move r7, r9
    jmp (r11)
    nop
_hd_extra:
    ; sym >= 2: read n = sym - 1 (1..14) extra bits, add (1 << n)
    dec r9
    from r3
    sub r9
    bmi _hd_extra_refill
    nop
    ; Fast extra (n <= bitcnt)
    move r3, r0
    from r9
    add r9
    iwt r8, #RNC_MASK_TAB
    to r8
    add r8
    to r8
    ldw (r8)
    from r2
    to r7
    and r8
    move r12, r9
    move r0, r2
    move r13, r15
    loop
    lsr
    move r2, r0
_hd_add_hibit:
    from r9
    add r9
    iwt r8, #RNC_POW2_TAB
    to r8
    add r8
    ldw (r8)
    to r7
    or r7
    jmp (r11)
    nop
_hd_extra_refill:
    move r7, r2
    from r9
    to r8
    sub r3
    to r2
    ldb (r1)
    inc r1
    ldb (r1)
    inc r1
    swap
    to r2
    or r2
    from r8
    add r8
    iwt r12, #RNC_MASK_TAB
    add r12
    to r12
    ldw (r0)
    from r2
    and r12
    with r3
    add #0
    beq _hd_er_noshift
    nop
        move r12, r3
        move r13, r15
        loop
        add r0
_hd_er_noshift:
    to r7
    or r7
    move r12, r8
    move r0, r2
    move r13, r15
    loop
    lsr
    move r2, r0
    ibt r3, #16
    with r3
    sub r8
    bra _hd_add_hibit
    nop

_rnc_ram_hot_end:

; --- Cold exits / rare fallbacks (OUTSIDE 512B cache window, never touch `cache`) ---
_cold_decode_deep:
    ; Map LUT base in r7 -> hufftree addr in RNC_RAM_DEEP_TBL
    iwt r8, #RNC_LUT_LIT
    from r7
    cmp r8
    bne :+
    nop
        iwt r8, #literalTable
        bra _cdd_have_tbl
        nop
    :
    iwt r8, #RNC_LUT_OFF
    from r7
    cmp r8
    bne :+
    nop
        iwt r8, #lengthTable
        bra _cdd_have_tbl
        nop
    :
    iwt r8, #positionTable
_cdd_have_tbl:
    sm (RNC_RAM_DEEP_TBL), r8
    sm (RNC_RAM_SRC), r1
    sm (RNC_RAM_WORD), r2
    sm (RNC_RAM_COUNT), r3
    gsu_stack_push r4
    gsu_stack_push r5
    gsu_stack_push r6
    gsu_stack_push r11
    call _rnc_ram_decode_slow
    gsu_stack_pop r11
    gsu_stack_pop r6
    gsu_stack_pop r5
    gsu_stack_pop r4
    lm r1, (RNC_RAM_SRC)
    lm r2, (RNC_RAM_WORD)
    lm r3, (RNC_RAM_COUNT)
    lm r7, (RNC_RAM_DEEP_VAL)
    jmp (r11)
    nop

_cold_next_pack:
    sm (RNC_RAM_SRC), r1
    sm (RNC_RAM_WORD), r2
    sm (RNC_RAM_COUNT), r3
    gsu_stack_push r4
    gsu_stack_push r5
    call _rnc_ram_init_pack
    gsu_stack_pop r5
    gsu_stack_pop r4
    lm r1, (RNC_RAM_SRC)
    lm r2, (RNC_RAM_WORD)
    lm r3, (RNC_RAM_COUNT)
    lm r6, (RNC_RAM_SUB)
    iwt r15, #hot_sub_loop
    nop

_cold_yield:
    sm (RNC_RAM_STATE), r0
    sm (RNC_RAM_SRC), r1
    sm (RNC_RAM_WORD), r2
    sm (RNC_RAM_COUNT), r3
    sm (RNC_RAM_DST), r4
    sm (RNC_RAM_SUB), r6
    return
endfunction

; Initializes resumable RAM-source RNC Method 1 state (tables + skips 18B header & 2 lock bits).
; In:       src_addr  = start of 18-byte RNC header in GSURAM
;           dst_addr  = flat destination buffer in GSURAM
;           out_count = total uncompressed byte count (positive 16-bit, e.g. 6144)
; Clobbers: All
function decompress_ram_init src_addr, dst_addr, out_count
    register tmp, ptr, ptr2, val

    ; Populate RNC_POW2_TAB (1<<i) and RNC_MASK_TAB ((1<<i)-1) for i=0..15
    iwt ptr, #RNC_POW2_TAB
    iwt ptr2, #RNC_MASK_TAB
    iwt val, #1
    iwt r12, #16
    move r13, r15
        from val
        stw (ptr)
        from val
        sub #1
        stw (ptr2)
        inc ptr
        inc ptr
        inc ptr2
        inc ptr2
        with val
        add val
    loop
    nop

    iwt tmp, #18
    with src_addr
    add tmp
    sm (RNC_RAM_SRC), src_addr
    sm (RNC_RAM_DST), dst_addr
    sm (RNC_RAM_REM), out_count

    iwt tmp, #0
    sm (RNC_RAM_WORD), tmp
    sm (RNC_RAM_COUNT), tmp
    sm (RNC_RAM_SUB), tmp
    sm (RNC_RAM_LIT), tmp
    sm (RNC_RAM_MOFF), tmp
    sm (RNC_RAM_MLEN), tmp
    sm (RNC_RAM_STATE), tmp

    iwt tmp, #2
    call _rnc_ram_read_bits tmp
    return
endfunction

; Decompresses up to slice_bytes from the resumable RAM-source RNC stream initialized
; by decompress_ram_init, locking the 512-byte hot decode window via a single inline `cache`.
; In:       slice_bytes = max bytes to write this slice (e.g. 3072 for half frame)
; Out:      produced    = bytes actually written (<= slice_bytes; 0 when complete)
; Clobbers: All
function decompress_ram_slice slice_bytes : produced
    register tmp, rem

    iwt produced, #0

    with slice_bytes
    add #0
    beq drs_done
    nop
    bmi drs_done
    nop

    lm tmp, (RNC_RAM_REM)
    with tmp
    add #0
    beq drs_done
    nop
    bmi drs_done
    nop

    ; rem = min(slice_bytes, RNC_RAM_REM)
    from tmp
    cmp slice_bytes
    bpl :+
    nop
        move rem, tmp
        bra :++
        nop
    :
        move rem, slice_bytes
    :
    sm (RNC_RAM_SLICE_REM), rem

    ; If starting a new pack (state == 0), build Huffman tables + 256B LUTs before entering cache
    lm tmp, (RNC_RAM_STATE)
    with tmp
    add #0
    bne :+
    nop
        call _rnc_ram_init_pack
    :

    call _rnc_ram_run_slice

    lm produced, (RNC_RAM_SLICE_REM)
    lm tmp, (RNC_RAM_REM)
    with tmp
    sub produced
    sm (RNC_RAM_REM), tmp

drs_done:
    return produced
endfunction

; Convenience one-shot wrapper: decompresses an entire RNC Method 1 chunk from GSURAM.
function decompress_ram src_addr, dst_addr, out_count
    call decompress_ram_init src_addr, dst_addr, out_count
    call decompress_ram_slice out_count
    return
endfunction

.endif