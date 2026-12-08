; ==============================================================================
; cb_stage1_data.s — Clean-Room Stage 1 (Coconut Beach) Spline, Hills & Scenery
;
; Placed in .segment "ROM5" (Bank $85:8000, FastROM / GSU ROMBR $05).
; Verified 0/512 sentinel gaps under ORoad::setup_x_data (step_len = 4096).
; ==============================================================================

.include "cb_engine_defs.i"

.segment "ROM5"

; ------------------------------------------------------------------------------
; cb_stage1_spline — 580 signed 16-bit LE (dx, dy) pairs (4 B/entry, 2,320 B)
;   Seg   0.. 39: Straight 6-lane Coconut Beach start
;   Seg  40.. 99: Narrowing 6->3 lane + Hill 1 crest & dip
;   Seg 100..219: Sweeping right & left coastal curves
;   Seg 220..359: Hill 2 crest + sweeping coastal S-bend
;   Seg 360..511: Checkpoint split-highway fork
;   Seg 512..579: 68-segment straight lookahead tail
; ------------------------------------------------------------------------------
cb_stage1_spline:
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg   0..  3
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg   4..  7
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg   8.. 11
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  12.. 15
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  16.. 19
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  20.. 23
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  24.. 27
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  28.. 31
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  32.. 35
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  36.. 39
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  40.. 43
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  44.. 47
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  48.. 51
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  52.. 55
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  56.. 59
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  60.. 63
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  64.. 67
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  68.. 71
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  72.. 75
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  76.. 79
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  80.. 83
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  84.. 87
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  88.. 91
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  92.. 95
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg  96.. 99
        .word $0000, $1000, $0005, $1000, $000E, $1000, $001C, $1000 ; seg 100..103
        .word $002F, $1000, $0046, $0FFF, $0062, $0FFF, $0082, $0FFE ; seg 104..107
        .word $00A7, $0FFD, $00D0, $0FFB, $00FD, $0FF8, $012E, $0FF5 ; seg 108..111
        .word $0163, $0FF1, $019B, $0FEB, $01D7, $0FE5, $0216, $0FDD ; seg 112..115
        .word $0259, $0FD4, $029E, $0FC9, $02E6, $0FBC, $0330, $0FAE ; seg 116..119
        .word $037C, $0F9E, $03CA, $0F8B, $041A, $0F77, $046B, $0F61 ; seg 120..123
        .word $04BD, $0F48, $0510, $0F2E, $0563, $0F11, $05B7, $0EF2 ; seg 124..127
        .word $060A, $0ED1, $065D, $0EAE, $06AF, $0E89, $0701, $0E63 ; seg 128..131
        .word $0751, $0E3B, $07A0, $0E11, $07ED, $0DE6, $0838, $0DBA ; seg 132..135
        .word $0881, $0D8E, $08C8, $0D60, $090C, $0D32, $094E, $0D04 ; seg 136..139
        .word $098D, $0CD6, $09C9, $0CA9, $0A02, $0C7C, $0A39, $0C4F ; seg 140..143
        .word $0A6C, $0C24, $0A9C, $0BFA, $0AC9, $0BD2, $0AF2, $0BAB ; seg 144..147
        .word $0B19, $0B87, $0B3C, $0B65, $0B5C, $0B45, $0B78, $0B28 ; seg 148..151
        .word $0B92, $0B0D, $0BA8, $0AF6, $0BBB, $0AE1, $0BCB, $0AD0 ; seg 152..155
        .word $0BD8, $0AC2, $0BE1, $0AB8, $0BE7, $0AB1, $0BEA, $0AAD ; seg 156..159
        .word $0BEA, $0AAD, $0BE7, $0AB1, $0BE1, $0AB8, $0BD8, $0AC2 ; seg 160..163
        .word $0BCB, $0AD0, $0BBB, $0AE1, $0BA8, $0AF6, $0B92, $0B0D ; seg 164..167
        .word $0B78, $0B28, $0B5C, $0B45, $0B3C, $0B65, $0B19, $0B87 ; seg 168..171
        .word $0AF2, $0BAB, $0AC9, $0BD2, $0A9C, $0BFA, $0A6C, $0C24 ; seg 172..175
        .word $0A39, $0C4F, $0A02, $0C7C, $09C9, $0CA9, $098D, $0CD6 ; seg 176..179
        .word $094E, $0D04, $090C, $0D32, $08C8, $0D60, $0881, $0D8E ; seg 180..183
        .word $0838, $0DBA, $07ED, $0DE6, $07A0, $0E11, $0751, $0E3B ; seg 184..187
        .word $0701, $0E63, $06AF, $0E89, $065D, $0EAE, $060A, $0ED1 ; seg 188..191
        .word $05B7, $0EF2, $0563, $0F11, $0510, $0F2E, $04BD, $0F48 ; seg 192..195
        .word $046B, $0F61, $041A, $0F77, $03CA, $0F8B, $037C, $0F9E ; seg 196..199
        .word $0330, $0FAE, $02E6, $0FBC, $029E, $0FC9, $0259, $0FD4 ; seg 200..203
        .word $0216, $0FDD, $01D7, $0FE5, $019B, $0FEB, $0163, $0FF1 ; seg 204..207
        .word $012E, $0FF5, $00FD, $0FF8, $00D0, $0FFB, $00A7, $0FFD ; seg 208..211
        .word $0082, $0FFE, $0062, $0FFF, $0046, $0FFF, $002F, $1000 ; seg 212..215
        .word $001C, $1000, $000E, $1000, $0005, $1000, $0000, $1000 ; seg 216..219
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 220..223
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 224..227
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 228..231
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 232..235
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 236..239
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 240..243
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 244..247
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 248..251
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 252..255
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 256..259
        .word $0000, $1000, $0006, $1000, $0012, $1000, $0025, $1000 ; seg 260..263
        .word $003D, $1000, $005C, $0FFF, $0080, $0FFE, $00AA, $0FFC ; seg 264..267
        .word $00D9, $0FFA, $010E, $0FF7, $0147, $0FF3, $0186, $0FED ; seg 268..271
        .word $01C9, $0FE6, $0210, $0FDE, $025B, $0FD3, $02A9, $0FC7 ; seg 272..275
        .word $02FB, $0FB8, $034F, $0FA7, $03A6, $0F94, $03FF, $0F7E ; seg 276..279
        .word $0459, $0F66, $04B5, $0F4B, $0511, $0F2D, $056D, $0F0D ; seg 280..283
        .word $05C9, $0EEB, $0624, $0EC6, $067E, $0EA0, $06D7, $0E77 ; seg 284..287
        .word $072D, $0E4D, $0782, $0E21, $07D4, $0DF4, $0823, $0DC7 ; seg 288..291
        .word $086F, $0D99, $08B8, $0D6A, $08FD, $0D3C, $093F, $0D0F ; seg 292..295
        .word $097C, $0CE3, $09B5, $0CB8, $09EA, $0C8F, $0A1B, $0C67 ; seg 296..299
        .word $0A48, $0C43, $0A70, $0C20, $0A94, $0C01, $0AB3, $0BE6 ; seg 300..303
        .word $0ACE, $0BCD, $0AE4, $0BB9, $0AF6, $0BA8, $0B03, $0B9B ; seg 304..307
        .word $0B0C, $0B93, $0B11, $0B8E, $0B11, $0B8E, $0B0C, $0B93 ; seg 308..311
        .word $0B03, $0B9B, $0AF6, $0BA8, $0AE4, $0BB9, $0ACE, $0BCD ; seg 312..315
        .word $0AB3, $0BE6, $0A94, $0C01, $0A70, $0C20, $0A48, $0C43 ; seg 316..319
        .word $0A1B, $0C67, $09EA, $0C8F, $09B5, $0CB8, $097C, $0CE3 ; seg 320..323
        .word $093F, $0D0F, $08FD, $0D3C, $08B8, $0D6A, $086F, $0D99 ; seg 324..327
        .word $0823, $0DC7, $07D4, $0DF4, $0782, $0E21, $072D, $0E4D ; seg 328..331
        .word $06D7, $0E77, $067E, $0EA0, $0624, $0EC6, $05C9, $0EEB ; seg 332..335
        .word $056D, $0F0D, $0511, $0F2D, $04B5, $0F4B, $0459, $0F66 ; seg 336..339
        .word $03FF, $0F7E, $03A6, $0F94, $034F, $0FA7, $02FB, $0FB8 ; seg 340..343
        .word $02A9, $0FC7, $025B, $0FD3, $0210, $0FDE, $01C9, $0FE6 ; seg 344..347
        .word $0186, $0FED, $0147, $0FF3, $010E, $0FF7, $00D9, $0FFA ; seg 348..351
        .word $00AA, $0FFC, $0080, $0FFE, $005C, $0FFF, $003D, $1000 ; seg 352..355
        .word $0025, $1000, $0012, $1000, $0006, $1000, $0000, $1000 ; seg 356..359
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 360..363
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 364..367
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 368..371
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 372..375
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 376..379
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 380..383
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 384..387
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 388..391
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 392..395
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 396..399
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 400..403
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 404..407
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 408..411
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 412..415
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 416..419
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 420..423
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 424..427
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 428..431
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 432..435
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 436..439
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 440..443
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 444..447
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 448..451
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 452..455
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 456..459
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 460..463
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 464..467
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 468..471
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 472..475
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 476..479
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 480..483
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 484..487
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 488..491
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 492..495
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 496..499
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 500..503
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 504..507
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 508..511
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 512..515
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 516..519
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 520..523
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 524..527
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 528..531
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 532..535
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 536..539
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 540..543
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 544..547
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 548..551
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 552..555
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 556..559
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 560..563
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 564..567
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 568..571
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 572..575
        .word $0000, $1000, $0000, $1000, $0000, $1000, $0000, $1000 ; seg 576..579

; ------------------------------------------------------------------------------
; cb_stage1_curve_rate — 512 signed bytes (-24..+24) for centrifugal pull & sky
; ------------------------------------------------------------------------------
cb_stage1_curve_rate:
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg   0.. 15
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg  16.. 31
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg  32.. 47
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg  48.. 63
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg  64.. 79
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg  80.. 95
        .byte $00, $00, $00, $00, $00, $01, $02, $03, $04, $05, $06, $07, $08, $09, $0A, $0B ; seg  96..111
        .byte $0C, $0C, $0D, $0E, $0F, $0F, $10, $11, $11, $12, $12, $12, $13, $13, $13, $14 ; seg 112..127
        .byte $14, $14, $14, $14, $14, $14, $13, $13, $13, $12, $12, $12, $11, $11, $10, $0F ; seg 128..143
        .byte $0F, $0E, $0D, $0C, $0C, $0B, $0A, $09, $08, $07, $06, $05, $04, $03, $02, $01 ; seg 144..159
        .byte $00, $FF, $FE, $FD, $FC, $FB, $FA, $F9, $F8, $F7, $F6, $F5, $F4, $F4, $F3, $F2 ; seg 160..175
        .byte $F1, $F1, $F0, $EF, $EF, $EE, $EE, $EE, $ED, $ED, $ED, $EC, $EC, $EC, $EC, $EC ; seg 176..191
        .byte $EC, $EC, $ED, $ED, $ED, $EE, $EE, $EE, $EF, $EF, $F0, $F1, $F1, $F2, $F3, $F4 ; seg 192..207
        .byte $F4, $F5, $F6, $F7, $F8, $F9, $FA, $FB, $FC, $FD, $FE, $FF, $00, $00, $00, $00 ; seg 208..223
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 224..239
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 240..255
        .byte $00, $00, $00, $00, $00, $01, $03, $04, $05, $07, $08, $09, $0A, $0C, $0D, $0E ; seg 256..271
        .byte $0F, $10, $11, $11, $12, $13, $14, $14, $15, $15, $15, $15, $16, $16, $16, $15 ; seg 272..287
        .byte $15, $15, $15, $14, $14, $13, $12, $11, $11, $10, $0F, $0E, $0D, $0C, $0A, $09 ; seg 288..303
        .byte $08, $07, $05, $04, $03, $01, $00, $FF, $FD, $FC, $FB, $F9, $F8, $F7, $F6, $F4 ; seg 304..319
        .byte $F3, $F2, $F1, $F0, $EF, $EF, $EE, $ED, $EC, $EC, $EB, $EB, $EB, $EB, $EA, $EA ; seg 320..335
        .byte $EA, $EB, $EB, $EB, $EB, $EC, $EC, $ED, $EE, $EF, $EF, $F0, $F1, $F2, $F3, $F4 ; seg 336..351
        .byte $F6, $F7, $F8, $F9, $FB, $FC, $FD, $FF, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 352..367
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 368..383
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 384..399
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 400..415
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 416..431
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 432..447
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 448..463
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 464..479
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 480..495
        .byte $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00, $00 ; seg 496..511

; ------------------------------------------------------------------------------
; cb_stage1_hill_table — 64 bins (seg >> 3), 20 bytes/entry (1,280 B)
;   +00 horizon_base, +02 height_start, +04 height_end,
;   +06..+11 hill_deltas[0..5], +12 incline_mode (0=down, 1=flat, 2=up)
; ------------------------------------------------------------------------------
cb_stage1_hill_table:
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  0 (seg   0..  7)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  1 (seg   8.. 15)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  2 (seg  16.. 23)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  3 (seg  24.. 31)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  4 (seg  32.. 39)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin  5 (seg  40.. 47)
        .word $024C, $0180, $0100, $003C, $001E, $FED4, $FE98, $FF24, $FF9C, $0002 ; bin  6 (seg  48.. 55)
        .word $0254, $0210, $0100, $0055, $002D, $FDF8, $FDA8, $FE84, $FF4C, $0002 ; bin  7 (seg  56.. 63)
        .word $0250, $0280, $0100, $0064, $003C, $FD80, $FD30, $FE20, $FF10, $0002 ; bin  8 (seg  64.. 71)
        .word $0250, $0280, $0100, $0064, $003C, $FD80, $FD30, $FE20, $FF10, $0002 ; bin  9 (seg  72.. 79)
        .word $0244, $0260, $0100, $0050, $0028, $FDD0, $FD80, $FE5C, $FF38, $0001 ; bin 10 (seg  80.. 87)
        .word $021C, $0180, $0100, $FFD8, $FFE2, $003C, $0050, $0028, $0014, $0000 ; bin 11 (seg  88.. 95)
        .word $022E, $0140, $0100, $FFEC, $FFF1, $001E, $0028, $0014, $000A, $0000 ; bin 12 (seg  96..103)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 13 (seg 104..111)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 14 (seg 112..119)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 15 (seg 120..127)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 16 (seg 128..135)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 17 (seg 136..143)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 18 (seg 144..151)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 19 (seg 152..159)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 20 (seg 160..167)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 21 (seg 168..175)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 22 (seg 176..183)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 23 (seg 184..191)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 24 (seg 192..199)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 25 (seg 200..207)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 26 (seg 208..215)
        .word $024A, $0170, $0100, $0032, $0019, $FEFC, $FEC0, $FF42, $FFA6, $0002 ; bin 27 (seg 216..223)
        .word $024C, $0260, $0100, $005A, $0032, $FDBC, $FD6C, $FE48, $FF24, $0002 ; bin 28 (seg 224..231)
        .word $024C, $0260, $0100, $005A, $0032, $FDBC, $FD6C, $FE48, $FF24, $0002 ; bin 29 (seg 232..239)
        .word $023E, $0220, $0100, $0044, $0022, $FE34, $FDE4, $FEAC, $FF60, $0001 ; bin 30 (seg 240..247)
        .word $0220, $0160, $0100, $FFE0, $FFE8, $0032, $0040, $0020, $0010, $0000 ; bin 31 (seg 248..255)
        .word $022E, $0140, $0100, $FFEC, $FFF1, $001E, $0028, $0014, $000A, $0000 ; bin 32 (seg 256..263)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 33 (seg 264..271)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 34 (seg 272..279)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 35 (seg 280..287)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 36 (seg 288..295)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 37 (seg 296..303)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 38 (seg 304..311)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 39 (seg 312..319)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 40 (seg 320..327)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 41 (seg 328..335)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 42 (seg 336..343)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 43 (seg 344..351)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 44 (seg 352..359)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 45 (seg 360..367)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 46 (seg 368..375)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 47 (seg 376..383)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 48 (seg 384..391)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 49 (seg 392..399)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 50 (seg 400..407)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 51 (seg 408..415)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 52 (seg 416..423)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 53 (seg 424..431)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 54 (seg 432..439)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 55 (seg 440..447)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 56 (seg 448..455)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 57 (seg 456..463)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 58 (seg 464..471)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 59 (seg 472..479)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 60 (seg 480..487)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 61 (seg 488..495)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 62 (seg 496..503)
        .word $0240, $0100, $0100, $0000, $0000, $0000, $0000, $0000, $0000, $0001 ; bin 63 (seg 504..511)

; ------------------------------------------------------------------------------
; cb_stage1_scenery_script — Sorted Stage 1 Roadside & Overhead Scenery (8 B/entry)
;   +00 seg_pos (word, 0..511), +02 xw (signed word),
;   +04 desc_id (byte), +05 yw_elev (byte), +06 flags (byte), +07 pad (0)
; ------------------------------------------------------------------------------
.macro cb_scen seg, xw, desc, yw, fl
        .word seg, .loword(xw)
        .byte desc, yw, fl, 0
.endmacro

cb_stage1_scenery_script:
        cb_scen   4, -300, CB_SPR_PILLAR_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen   4,  300, CB_SPR_PILLAR_R, 0, CB_SCEN_FL_COLLIDABLE
.if CB_SPR_SINGLE_ARCH
        cb_scen 4, 0, CB_SPR_ARCH_L, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
.else
        cb_scen 4, -128, CB_SPR_ARCH_L, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
        cb_scen 4,  128, CB_SPR_ARCH_R, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
.endif
        cb_scen  12, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  14,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  16, -390, CB_SPR_BUSH, 0, 0
        cb_scen  18, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  20,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  22,  380, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen  24, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  26,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  28, -390, CB_SPR_BUSH, 0, 0
        cb_scen  30, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  32,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  34,  380, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen  36, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  38,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  40, -390, CB_SPR_BUSH, 0, 0
        cb_scen  42, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  45,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  48, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  51,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  54, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  55, -380, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen  57,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  60, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  62,  390, CB_SPR_VILLA, 0, 0
        cb_scen  63,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  66, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  69,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  70, -340, CB_SPR_ROCK, 0, 0
        cb_scen  72, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  73, -380, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen  75,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  78, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  80,  390, CB_SPR_VILLA, 0, 0
        cb_scen  81,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  84, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  87,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  88, -340, CB_SPR_ROCK, 0, 0
        cb_scen  90, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  91, -380, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen  93,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen  96, -320, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen  99,  320, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 104, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 107,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 108, -370, CB_SPR_ROCK, 0, 0
        cb_scen 111, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 113, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 114,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 118, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 121,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 123,  390, CB_SPR_BUSH, 0, 0
        cb_scen 125, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 128,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 129, -370, CB_SPR_ROCK, 0, 0
        cb_scen 132, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 134, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 135,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 139, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 142,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 144,  390, CB_SPR_BUSH, 0, 0
        cb_scen 146, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 149,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 150, -370, CB_SPR_ROCK, 0, 0
        cb_scen 153, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 154, -290, CB_SPR_PILLAR_L, 0, CB_SCEN_FL_NO_WIDE_ADD | CB_SCEN_FL_COLLIDABLE
        cb_scen 154,  290, CB_SPR_PILLAR_R, 0, CB_SCEN_FL_NO_WIDE_ADD | CB_SCEN_FL_COLLIDABLE
.if CB_SPR_SINGLE_ARCH
        cb_scen 154, 0, CB_SPR_ARCH_R, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
.else
        cb_scen 154, 0, CB_SPR_CHECKPOINT, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
.endif
        cb_scen 155, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 156,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 160, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 163,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 165,  390, CB_SPR_BUSH, 0, 0
        cb_scen 167, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 170,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 171, -370, CB_SPR_ROCK, 0, 0
        cb_scen 174, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 176, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 177,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 181, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 184,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 186,  390, CB_SPR_BUSH, 0, 0
        cb_scen 188, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 191,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 192, -370, CB_SPR_ROCK, 0, 0
        cb_scen 195, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 197, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 198,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 202, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 205,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 207,  390, CB_SPR_BUSH, 0, 0
        cb_scen 209, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 212,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 213, -370, CB_SPR_ROCK, 0, 0
        cb_scen 216, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 218, -400, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 219,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 222, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 225,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 229, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 232,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 236, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 237,  390, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen 239,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 243, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 246,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 250, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 253,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 255, -390, CB_SPR_VILLA, 0, 0
        cb_scen 257, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 260,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 264, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 265,  390, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen 267,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 271, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 274,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 278, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 280,  350, CB_SPR_ROCK, 0, 0
        cb_scen 281,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 285, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 288,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 292, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 295,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 297, -390, CB_SPR_VILLA, 0, 0
        cb_scen 299, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 302,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 306, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 307,  390, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen 309,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 313, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 316,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 320, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 323,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 325, -390, CB_SPR_VILLA, 0, 0
        cb_scen 327, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 330,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 334, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 335,  390, CB_SPR_BILLBOARD_2, 0, 0
        cb_scen 337,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 341, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 344,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 348, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 350,  350, CB_SPR_ROCK, 0, 0
        cb_scen 351,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 355, -330, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 358,  330, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 364, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 368,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 370,  380, CB_SPR_BUSH, 0, 0
        cb_scen 372, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 374, -390, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 376,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 380, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 384,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 386,  380, CB_SPR_BUSH, 0, 0
        cb_scen 388, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 392,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 394,  380, CB_SPR_BUSH, 0, 0
        cb_scen 396, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 400,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 402,  380, CB_SPR_BUSH, 0, 0
        cb_scen 404, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 406, -390, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 408,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 412, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 416,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 418,  380, CB_SPR_BUSH, 0, 0
        cb_scen 420, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 424,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 426,  380, CB_SPR_BUSH, 0, 0
        cb_scen 428, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 432,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 434,  380, CB_SPR_BUSH, 0, 0
        cb_scen 436, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 438, -390, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 440,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 444, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 448,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 450,  380, CB_SPR_BUSH, 0, 0
        cb_scen 452, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 456,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 458,  380, CB_SPR_BUSH, 0, 0
        cb_scen 460, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 464,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 466,  380, CB_SPR_BUSH, 0, 0
        cb_scen 468, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 470, -390, CB_SPR_BILLBOARD_1, 0, 0
        cb_scen 472,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 476, -340, CB_SPR_PALM_L, 0, CB_SCEN_FL_COLLIDABLE
        cb_scen 480,  340, CB_SPR_PALM_R, 0, CB_SCEN_FL_HFLIP | CB_SCEN_FL_COLLIDABLE
        cb_scen 482,  380, CB_SPR_BUSH, 0, 0
        cb_scen 492, -290, CB_SPR_PILLAR_L, 0, CB_SCEN_FL_NO_WIDE_ADD | CB_SCEN_FL_COLLIDABLE
        cb_scen 492,  290, CB_SPR_PILLAR_R, 0, CB_SCEN_FL_NO_WIDE_ADD | CB_SCEN_FL_COLLIDABLE
        cb_scen 492,    0, CB_SPR_CHECKPOINT, CB_SPR_ARCH_YW, CB_SCEN_FL_NO_WIDE_ADD
cb_stage1_scenery_script_end:

cb_stage1_scenery_count:
        .word ((cb_stage1_scenery_script_end - cb_stage1_scenery_script) / 8)
