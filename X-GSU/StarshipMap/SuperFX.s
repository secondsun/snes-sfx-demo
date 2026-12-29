.include "libSFX.i"
.include "pointers.s"
.include "../common/cpu_macros.i"
.import GSU_FRAME_HALF
.import GSU_INIT_FLAG
.import GSU_JOYPAD


;This is the main vector of the Super NES code. it runs from cartidge with the 
;SFX off. It copies the Main loop and VBlank code to RAM, and then jumps to the main loop.
Main:
        ;CLEAR SFX ram
       ; memset       $700000, $2000, $0     
        ;Copy SNES code
        memcpy  __MAIN_LOOP_RUN__, __MAIN_LOOP_LOAD__, __MAIN_LOOP_SIZE__
        memcpy  __VBLANK_RUN__, __VBLANK_LOAD__, __VBLANK_SIZE__
        
        ;Copy Palette
        CGRAM_memcpy 0, Palette, sizeof_Palette
        ;Copy SuperFX tileMap
	VRAM_memcpy VRAM_tilemap, Map, Map_end - Map
        
        stz z:pos_y

        ;Configure GSU
        ;initGSU_4bpp_obj 
        sfx_init_gsu $03, , screenbuffer, %00011101
        
        ;Start running snes cpu from work ram
        jml __MAIN_LOOP_RUN__

.segment "ZEROPAGE"
pos_y: .res 1

VRAM_screen_select: .res 1    ; which VRAM address should be selected, see SFX_VRAM in todo.pointers
                                ; This is where SFX buffers are copied to.
                                ; 0 = screen 1
                                ; 1 = screen 2
SFX_buffer_position: .res 1   ; Where to begin DMA from in work ram; 
                                ; 0 = $700400
                                ; 1 = $702900

FRAME_READY: .res 1

.SEGMENT "MAIN_LOOP"
Main2:
        ;Set up screen mode
        lda     #bgmode(BG_MODE_1, BG3_PRIO_NORMAL, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8, BG_SIZE_8X8)
        sta     BGMODE
        lda     #bgsc(VRAM_tilemap, SC_SIZE_32X32)	;position of map and tiles for images
        sta     BG1SC
        
        ldx     #bg12nba(VRAM_screen_1, 0)
        stx     BG12NBA
        
        lda     #tm(ON, OFF, OFF, OFF, OFF)	;screen buffer use
        sta     TM

        

        ;initialize screen buffer indexes
        stz z:VRAM_screen_select
        stz z:SFX_buffer_position

        ;Set letterbox irq Interrupt
        ;IRQ_V_set 199, Vblank
        ;IRQ_V_on
        
        ;Turn on screen
        lda     #inidisp(ON, DISP_BRIGHTNESS_MAX)
        sta     SFX_inidisp
        

        lda #$0
        sub #$20
        sta BG1VOFS
        sta BG1VOFS
        lda #$0
        sta BG1HOFS
        sta BG1HOFS
        
        ;setup super fx vram buffer positions
        stz z:SFX_buffer_position ;sfx reads from start of work ram
        stz z:VRAM_screen_select ; write to the other screen
        lda #$00
        sta f:GSU_FRAME_HALF
        sta f:GSU_INIT_FLAG
        sta f:GSU_INIT_FLAG+1
        sta f:GSU_JOYPAD
        sta f:GSU_JOYPAD+1
        
        VBL_set Vblank
        VBL_on
        sfx_gsu_start

;infinite loop
infinite_loop:       
   
   sfx_gsu_running
   beq gsu_is_idle
   bra     infinite_loop

gsu_is_idle:
    ; Code to handle the case where the Super FX is NOT running
    ; (e.g., preparing a new program or waiting for activation)
    ldx #1
    stx FRAME_READY
    
    bra     infinite_loop


Vblank:
        

        RW_forced a8i8
        lda #$80 ;make the databank correct for MMIO
        pha
        plb

        
        ;;Scroll POC
        ;lda $213F       
        ;lda z:pos_y
        ;sub #1
        ;sta z:pos_y        
        ;sta BG1VOFS
        ;stz BG1VOFS


        ;prepare for dma to vram
        ;display off

transfer:
        ;if frame finished?
        sfx_gsu_running
        beq :+
        sfx_end_vblank

        ;screen off only when half-frame DMA is ready
:       lda #inidisp(OFF, DISP_BRIGHTNESS_MAX)
        sta INIDISP

        ;Which VRAM bank do we draw to
        RW_push set:a16
        lda z:SFX_joy1cont
        sta f:GSU_JOYPAD
        RW_pull
        stz FRAME_READY
        sfx_vram_double_buffer_flip VRAM_screen_1, VRAM_screen_2, screenbuffer, screenbuffer_len, VRAM_screen_select, SFX_buffer_position, GSU_FRAME_HALF, %00011101
.segment "RODATA"
.include "backgroundMap.s"

.segment "GSUDATA"
textures_binary:
.export textures_binary
    .incbin "Data/TEXTURES.bin"

.segment "RODATA"
   incbin  Palette,        "Data/TEXTURES.pal"
