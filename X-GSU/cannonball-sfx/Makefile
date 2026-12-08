# CannonBall (OutRun Rev B) on X-GSU & SuperFX 3
name           := CannonBall
debug          := 2

# Both snes-sfx-demo/X-GSU/cannonball-sfx and wt-<worker>/X-GSU/cannonball-sfx sit 3 levels below UMBRELLA_ROOT
UMBRELLA_ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../../..)
OUTRUN_ROM_DIR ?= $(UMBRELLA_ROOT)/outrun
CANNONBALL_REF ?= $(UMBRELLA_ROOT)/ref/cannonball

sfx_opt        := java -jar $(UMBRELLA_ROOT)/sfx-optimizer/target/sfx-optimizer.jar
SFX_OPT_FLAGS  ?= --Werror --stats
override SFX_OPT_FLAGS += -I ../ -I include

libsfx_dir     := ../../libSFX
include $(libsfx_dir)/libSFX.make

asflags        += -I ../ -I include
