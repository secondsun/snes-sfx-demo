; ==============================================================================
; cb_stage1_data.s — Legacy Stage 1 Scenery Script Stub
;
; Authentic 15-stage OutRun Rev B road splines (~0x79C + lookahead), split/bonus
; splines, curve tables, width/height tables, and HEIGHTMAP_DATA blocks are now
; extracted by tools/extract_assets.py into gen/cb_assets_rom.s (ROM5..ROM10).
; ==============================================================================

.include "cb_engine_defs.i"

.segment "RODATA"

cb_stage1_scenery_script:
cb_stage1_scenery_script_end:
cb_stage1_scenery_count:
        .word $0000
