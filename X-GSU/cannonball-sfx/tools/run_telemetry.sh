#!/usr/bin/env bash
# Run standardized headless Mesen CE telemetry & edge audit on CannonBall.sfc.
#
# Usage:
#   ./tools/run_telemetry.sh [--frames N] [--png-frame F] [--png-out PATH] [--expect-msu 0|1] [--profile-stages] [--assert-budget] [--timeout S] [project_dir]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
UMBRELLA_ROOT="$(cd "${PROJECT_DIR}/../../.." && pwd)"

FRAMES=340
PNG_FRAME=60
PNG_OUT=""
EXPECT_MSU=1
PROFILE_STAGES=0
ASSERT_BUDGET=0
TIMEOUT=15

while [[ $# -gt 0 ]]; do
  case "$1" in
    --frames)         FRAMES="$2"; shift 2 ;;
    --png-frame)      PNG_FRAME="$2"; shift 2 ;;
    --png-out)        PNG_OUT="$2"; shift 2 ;;
    --expect-msu)     EXPECT_MSU="$2"; shift 2 ;;
    --profile-stages) PROFILE_STAGES=1; shift ;;
    --assert-budget)  ASSERT_BUDGET=1; PROFILE_STAGES=1; shift ;;
    --timeout)        TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,6p' "$0"
      exit 0
      ;;
    *)
      PROJECT_DIR="$(cd "$1" && pwd)"
      shift
      ;;
  esac
done

# Locate Mesen CE executable (matching tools/run-sfx-test.sh; skips broken /Applications/Mesen.app)
MESEN_BIN="${MESEN_PATH:-}"
if [[ -z "${MESEN_BIN}" || ! -x "${MESEN_BIN}" ]]; then
  MESEN_BIN=""
  for cand in \
    "${HOME}/Programs/Mesen" \
    "${HOME}/.local/bin/Mesen" \
    "${HOME}/bin/Mesen" \
    "${UMBRELLA_ROOT}/../Mesen2/bin/osx-arm64/Release/osx-arm64/publish/Mesen" \
    "${HOME}/Downloads/Mesen/Contents/MacOS/Mesen" \
    "$(command -v Mesen 2>/dev/null || true)" \
    "$(command -v mesen 2>/dev/null || true)"; do
    if [[ -n "${cand}" && -x "${cand}" ]]; then
      MESEN_BIN="${cand}"
      break
    fi
  done
fi

if [[ -z "${MESEN_BIN}" ]]; then
  echo "Error: Mesen CE executable not found. Set MESEN_PATH or place Mesen in ~/Programs/Mesen." >&2
  exit 1
fi

ROM="${PROJECT_DIR}/CannonBall.sfc"
SYM="${PROJECT_DIR}/CannonBall.cpu.sym"
LUA="${SCRIPT_DIR}/mesen_telemetry.lua"

if [[ ! -f "${ROM}" ]]; then
  echo "Error: ROM not found: ${ROM} (run make first)" >&2
  exit 1
fi

CB_SYM_FILE="${SYM}" \
CB_FRAMES="${FRAMES}" \
CB_PNG_FRAME="${PNG_FRAME}" \
CB_PNG_OUT="${PNG_OUT}" \
CB_EXPECT_MSU="${EXPECT_MSU}" \
CB_PROFILE_STAGES="${PROFILE_STAGES}" \
CB_ASSERT_BUDGET="${ASSERT_BUDGET}" \
  "${MESEN_BIN}" --testrunner --timeout="${TIMEOUT}" "${LUA}" "${ROM}"
