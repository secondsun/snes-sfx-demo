# Clean-Room Bank-$03 FX3 Unit Test for cb_road_render_frame (ORoad + CH1..CH4 HDMA)
name           := Test
debug          := 2

UMBRELLA_ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../../../..)
sfx_opt        := java -jar $(UMBRELLA_ROOT)/sfx-optimizer/target/sfx-optimizer.jar
SFX_OPT_FLAGS  ?= --Werror --stats
override SFX_OPT_FLAGS += -I ../../cannonball-sfx -I ../../cannonball-sfx/include -I ../../cannonball-sfx/src/gsu

ifeq ($(wildcard ../../../libSFX/tools/cc65/bin/ca65),)
libsfx_dir     ?= $(UMBRELLA_ROOT)/snes-sfx-demo/libSFX
else
libsfx_dir     ?= ../../../libSFX
endif

headers        := $(wildcard *.i) $(wildcard ../../cannonball-sfx/src/gsu/cb_road_*.i) ../../cannonball-sfx/include/cb_abi.i

include $(libsfx_dir)/libSFX.make

asflags        += -I ../../cannonball-sfx -I ../../cannonball-sfx/include -I ../../cannonball-sfx/src/gsu
