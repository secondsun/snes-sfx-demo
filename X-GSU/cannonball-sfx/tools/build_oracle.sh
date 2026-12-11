#!/usr/bin/env bash
# =============================================================================
# build_oracle.sh — Build headless CannonBall C++ reference oracle (gen/cb_oracle)
#
# Compiles directly against ref/cannonball/src/main/engine/, hwvideo/,
# trackloader.cpp, roms.cpp, and utils.cpp with zero SDL2/OpenGL/Boost deps.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
UMBRELLA_ROOT="$(cd "$PROJECT_DIR/../../.." && pwd)"
CB_SRC="${CANNONBALL_REF:-$UMBRELLA_ROOT/ref/cannonball}/src/main"
GEN_DIR="$PROJECT_DIR/gen"
SHIM_DIR="$GEN_DIR/oracle_shim"
OUT_BIN="$GEN_DIR/cb_oracle"

if [[ ! -d "$CB_SRC/engine" ]]; then
    echo "[build_oracle] ERROR: CannonBall reference tree not found at $CB_SRC" >&2
    exit 1
fi

mkdir -p "$GEN_DIR" "$SHIM_DIR"

# Generate minimal headless SDL.h typedef stub in gitignored gen/oracle_shim/
cat > "$SHIM_DIR/SDL.h" << 'EOF'
#pragma once
// Headless typedef-only SDL2 shim for cb_oracle (zero SDL2 runtime/header dependency).
#include <cstdint>

struct SDL_Keysym { int sym; };
struct SDL_JoyAxisEvent { uint8_t axis; int16_t value; };
struct SDL_JoyButtonEvent { uint8_t button; };
struct SDL_JoyHatEvent { uint8_t value; };
struct SDL_ControllerAxisEvent { uint8_t axis; int16_t value; };
struct SDL_ControllerButtonEvent { uint8_t button; };
struct SDL_Joystick;
struct SDL_GameController;
struct SDL_Haptic;
typedef int SDL_GameControllerAxis;
typedef int SDL_GameControllerButton;
typedef uint32_t SDL_AudioDeviceID;
EOF

CXX="${CXX:-clang++}"
CXXFLAGS=(
    -std=c++17
    -O2
    -Wno-deprecated-declarations
    -Wno-sign-compare
    -Wno-unused-variable
    -Wno-unused-function
    -Wno-reorder
    -Wno-dangling-else
    -Wno-parentheses
    -Wno-logical-not-parentheses
    -Wno-invalid-source-encoding
    -Wno-tautological-constant-out-of-range-compare
    -I"$SHIM_DIR"
    -I"$SCRIPT_DIR/shim"
    -I"$CB_SRC"
)

ENGINE_SRCS=(
    "$CB_SRC/engine/oanimseq.cpp"
    "$CB_SRC/engine/oattractai.cpp"
    "$CB_SRC/engine/obonus.cpp"
    "$CB_SRC/engine/ocrash.cpp"
    "$CB_SRC/engine/oferrari.cpp"
    "$CB_SRC/engine/ohiscore.cpp"
    "$CB_SRC/engine/ohud.cpp"
    "$CB_SRC/engine/oinitengine.cpp"
    "$CB_SRC/engine/oinputs.cpp"
    "$CB_SRC/engine/olevelobjs.cpp"
    "$CB_SRC/engine/ologo.cpp"
    "$CB_SRC/engine/omap.cpp"
    "$CB_SRC/engine/omusic.cpp"
    "$CB_SRC/engine/ooutputs.cpp"
    "$CB_SRC/engine/opalette.cpp"
    "$CB_SRC/engine/oroad.cpp"
    "$CB_SRC/engine/osmoke.cpp"
    "$CB_SRC/engine/osprite.cpp"
    "$CB_SRC/engine/osprites.cpp"
    "$CB_SRC/engine/ostats.cpp"
    "$CB_SRC/engine/otiles.cpp"
    "$CB_SRC/engine/otraffic.cpp"
    "$CB_SRC/engine/outils.cpp"
    "$CB_SRC/engine/outrun.cpp"
    "$CB_SRC/hwvideo/hwroad.cpp"
    "$CB_SRC/hwvideo/hwsprites.cpp"
    "$CB_SRC/hwvideo/hwtiles.cpp"
    "$CB_SRC/trackloader.cpp"
    "$CB_SRC/roms.cpp"
    "$CB_SRC/utils.cpp"
    "$SCRIPT_DIR/cb_oracle.cpp"
)

echo "[build_oracle] Compiling ${#ENGINE_SRCS[@]} translation units -> $OUT_BIN"
"$CXX" "${CXXFLAGS[@]}" "${ENGINE_SRCS[@]}" -o "$OUT_BIN"
echo "[build_oracle] Built $OUT_BIN successfully."
