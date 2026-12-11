# cb_sprite_proj — SuperFX 3 (Bank $03) Unit Test for cb_sprite_project_world
name           := Test
debug          := 2

UMBRELLA_ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../../../..)
sfx_opt        := java -jar $(UMBRELLA_ROOT)/sfx-optimizer/target/sfx-optimizer.jar
SFX_OPT_FLAGS  ?= --Werror --stats
override SFX_OPT_FLAGS += -I ../../ -I ../../cannonball-sfx/include

ifeq ($(wildcard ../../../libSFX/tools/cc65/bin/ca65),)
libsfx_dir     ?= $(UMBRELLA_ROOT)/snes-sfx-demo/libSFX
else
libsfx_dir     ?= ../../../libSFX
endif

headers        := $(wildcard *.i) ../../cannonball-sfx/src/gsu/cb_sprite_proj.i ../../cannonball-sfx/include/cb_abi.i

include $(libsfx_dir)/libSFX.make

asflags        += -I ../../ -I ../../cannonball-sfx/include
