# CannonBall (OutRun Rev B) on X-GSU & SuperFX 3
name           := CannonBall
debug          := 2

# Both snes-sfx-demo/X-GSU/cannonball-sfx and wt-<worker>/X-GSU/cannonball-sfx sit 3 levels below UMBRELLA_ROOT
UMBRELLA_ROOT  := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../../..)
OUTRUN_ROM_DIR ?= $(UMBRELLA_ROOT)/outrun
CANNONBALL_REF ?= $(UMBRELLA_ROOT)/ref/cannonball

sfx_opt        := java -jar $(UMBRELLA_ROOT)/sfx-optimizer/target/sfx-optimizer.jar
SFX_OPT_FLAGS  ?= --Werror --stats
override SFX_OPT_FLAGS += -I ../ -I include -I gen

# Worktrees lack untracked libSFX/tools binaries; fall back to umbrella snes-sfx-demo/libSFX
ifeq ($(wildcard ../../libSFX/tools/cc65/bin/ca65),)
libsfx_dir     ?= $(UMBRELLA_ROOT)/snes-sfx-demo/libSFX
else
libsfx_dir     ?= ../../libSFX
endif

# Asset extraction mode (set FALLBACK_SYNTHETIC=1 to force clean-room synthetic banks)
FALLBACK_SYNTHETIC ?= 0
ifeq ($(FALLBACK_SYNTHETIC),1)
ASSET_MODE          := synth
ASSET_EXTRACT_FLAGS := --rom-dir "$(OUTRUN_ROM_DIR)" --out-dir gen --cannonball-ref "$(CANNONBALL_REF)" --msu-prefix "$(name)" --fallback-synthetic
else
ASSET_MODE          := auto
ASSET_EXTRACT_FLAGS := --rom-dir "$(OUTRUN_ROM_DIR)" --out-dir gen --cannonball-ref "$(CANNONBALL_REF)" --msu-prefix "$(name)"
endif
ifdef MSU_MAX_SECONDS
ASSET_EXTRACT_FLAGS += --msu-max-seconds $(MSU_MAX_SECONDS)
endif

ASSET_STAMP    := gen/.assets_$(ASSET_MODE).stamp

# Explicitly scope src & headers so cold-start builds never miss gen/cb_assets_rom.s
# and mode switches (real <-> synthetic) never capture stale gen/bin/*.bin files
rwildcard_pre   = $(strip $(filter $(if $2,$2,%),$(foreach f,$(wildcard $1*),$(eval t = $(call rwildcard_pre,$f/)) $(if $t,$t,$f))))
src            := $(call rwildcard_pre, src/,%.s) gen/cb_assets_rom.s
headers        := $(call rwildcard_pre, include/,%.i) $(call rwildcard_pre, src/,%.i) $(call rwildcard_pre, src/,%.i700) $(call rwildcard_pre, src/,%.bin) $(call rwildcard_pre, src/,%.pal)
derived_files  := gen/cb_assets_rom.s gen/cb_assets.i
clean_files    := $(name).msu $(name)-1.pcm $(name)-2.pcm $(name)-3.pcm $(name)-4.pcm
clean_dirs     := gen

include $(libsfx_dir)/libSFX.make

asflags        += -I ../ -I include -I gen -D CB_HAS_GEN_ASSETS=1

$(ASSET_STAMP): tools/extract_assets.py tools/gen_golden_vectors.py tools/synth_msu1.cpp
	@mkdir -p gen
	python3 -B tools/extract_assets.py $(ASSET_EXTRACT_FLAGS)
	@ln -sf gen/$(name).msu $(name).msu
	@ln -sf gen/$(name)-1.pcm $(name)-1.pcm
	@ln -sf gen/$(name)-2.pcm $(name)-2.pcm
	@ln -sf gen/$(name)-3.pcm $(name)-3.pcm
	@ln -sf gen/$(name)-4.pcm $(name)-4.pcm
	@touch $@

gen/cb_assets_rom.s gen/cb_assets.i: $(ASSET_STAMP)
	@test -f $@ || (rm -f $(ASSET_STAMP) && $(MAKE) FALLBACK_SYNTHETIC=$(FALLBACK_SYNTHETIC) $(ASSET_STAMP))
