#!/bin/bash
# build_bootloader.sh — Build the RTL8196E bootloader
#
# Original bootloader sources and build flow:
#   Copyright (C) Realtek Semiconductor Corp.
#
# Adapted and simplified for RTL8196E-only builds:
#   J. Nilo - November 2025
#
# Uses the Lexra/musl toolchain from the project x-tools directory.
#
# Two variants are built, each in its own object directory:
#   - boot:    production flash image            -> */build/
#   - ramtest: RAM-test image (RAMTEST_TRACE)    -> */build-ramtest/
#
# Outputs:
#   boot-img/<board>/boot.bin     - flash image (per-board slot, committed)
#   btcode/build/boot.bin         - the same flash image, as built
#   btcode/build-ramtest/test.bin - RAM-loadable image for RAM testing
#
# Usage:
#   ./build_bootloader.sh          # build all variants
#   ./build_bootloader.sh clean    # clean all build outputs

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Project root is 2 levels up: 31-Bootloader -> 3-Main-SoC -> project root
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

JUMP_ADDR="${JUMP_ADDR:-0x80500000}"
CROSS_PREFIX="mips-lexra-linux-musl-"

# --- Board selection ---------------------------------------------------------
# Per-board constants (DRAM size/top, DDR bring-up) live in
# boards/<board>/board.h — see boards/README.md. Default: the Lidl
# reference board. The build is reproducible: it regenerates the committed
# boot-img/<board>/boot.bin bit-for-bit.

BOARD="${BOARD:-lidl}"
if [ ! -f "$SCRIPT_DIR/boards/$BOARD/board.h" ]; then
    echo "ERROR: unknown BOARD '$BOARD' — no boards/$BOARD/board.h" >&2
    echo "Available boards: $(ls "$SCRIPT_DIR/boards" | grep -v README | tr '\n' ' ')" >&2
    exit 1
fi

# --- HOLD_RF_RESET ----------------------------------------------------------
# Set HOLD_RF_RESET=1 to build a bootloader that holds the board's RF
# reset pad (BOARD_RF_RESET_GPIO in boards/<board>/board.h) LOW from the
# first instruction until userspace releases it — for units with an
# external device (e.g. an ESP32 BLE proxy) wired onto that line and
# ttyS0. It also stamps an "RFHD" marker into the boothold page so the
# gateway's init scripts can tell that the hold is active. See
# boot/main.c and docs/ble-proxy.md. Default: off.
# Flag parsing lives in the shared checker: lib/hold_rf_reset.sh.
LIB_DIR="${SCRIPT_DIR}/../../lib"
if [ ! -f "${LIB_DIR}/hold_rf_reset.sh" ]; then
    echo "ERROR: ${LIB_DIR}/hold_rf_reset.sh not found" >&2
    exit 1
fi
# shellcheck disable=SC1091
. "${LIB_DIR}/hold_rf_reset.sh"
hold_rf_reset_parse || exit 1
HOLD_RF_RESET_VARS=""
[ "$RF_HOLD" = "1" ] && HOLD_RF_RESET_VARS="HOLD_RF_RESET=1"

# Toolchain - check project root first, then walk up the repo tree
find_toolchain() {
    # Check in the project root directory (~/rtl8196e-gateway)
    if [ -d "$PROJECT_ROOT/x-tools/mips-lexra-linux-musl/bin" ]; then
        echo "$PROJECT_ROOT/x-tools/mips-lexra-linux-musl"
        return 0
    fi
    # Fallback: walk up from script directory
    local dir="$SCRIPT_DIR"
    while [ "$dir" != "/" ]; do
        if [ -d "$dir/x-tools/mips-lexra-linux-musl/bin" ]; then
            echo "$dir/x-tools/mips-lexra-linux-musl"
            return 0
        fi
        dir="$(cd "$dir/.." && pwd)"
    done
    return 1
}

TOOLCHAIN_DIR="$(find_toolchain || true)"

# Add toolchain to PATH only if not already available (avoids GLIBC mismatch in Docker)
if ! command -v ${CROSS_PREFIX}gcc >/dev/null 2>&1 && [ -n "$TOOLCHAIN_DIR" ]; then
    export PATH="${TOOLCHAIN_DIR}/bin:$PATH"
fi
export CROSS="${CROSS_PREFIX}"

# --- Locate Realtek tools (cvimg, lzma) ------------------------------------

# These are native tools. A copy built on another distro may fail to start
# here (for example "GLIBC_2.38 not found"), so test that it runs.
native_ok() {
    [ -x "$1" ] || return 1
    "$1" 2>&1 | grep -q 'version .GLIBC_[0-9.]*. not found' && return 1
    return 0
}

REALTEK_TOOLS=""
for dir in \
    "/home/builder/realtek-tools/bin" \
    "${PROJECT_ROOT}/1-Build-Environment/11-realtek-tools/bin"; do
    if native_ok "${dir}/cvimg" && native_ok "${dir}/lzma"; then
        REALTEK_TOOLS="$dir"
        break
    fi
done

# --- Checks ----------------------------------------------------------------

if [ -z "$TOOLCHAIN_DIR" ]; then
    echo "Toolchain not found in parent directories (expected x-tools/mips-lexra-linux-musl)"
    echo ""
    echo "Build the toolchain first:"
    echo "  cd ${PROJECT_ROOT}/1-Build-Environment/10-lexra-toolchain"
    echo "  ./build_toolchain.sh"
    exit 1
fi

if ! command -v "${CROSS_PREFIX}gcc" >/dev/null 2>&1; then
    echo "Compiler not found: ${CROSS_PREFIX}gcc"
    exit 1
fi

# --- Clean target -----------------------------------------------------------

do_clean() {
    echo "Cleaning all build outputs..."
    make -C "$SCRIPT_DIR/boot"   CROSS="$CROSS_PREFIX" clean 2>/dev/null || true
    make -C "$SCRIPT_DIR/btcode" CROSS="$CROSS_PREFIX" clean 2>/dev/null || true
    # boot-img/<board>/boot.bin is a committed artifact, not a build output —
    # clean leaves it alone (git restores it if a build overwrote it).
    echo "Done."
}

if [ "${1:-}" = "clean" ]; then
    do_clean
    exit 0
fi

# --- Build ------------------------------------------------------------------

echo "========================================="
echo "  BUILDING RTL8196E BOOTLOADER"
echo "========================================="
echo ""
echo "Toolchain: $TOOLCHAIN_DIR"
echo "Compiler:  $(${CROSS_PREFIX}gcc --version | head -1)"
echo "Jump addr: $JUMP_ADDR"
echo "Board:     $BOARD"
echo "RF hold:   ${HOLD_RF_RESET:-0} (pin: BOARD_RF_RESET_GPIO in boards/$BOARD/board.h)"
if [ -n "$REALTEK_TOOLS" ]; then
    echo "Realtek:   $REALTEK_TOOLS"
else
    echo "ERROR: Realtek tools (cvimg, lzma) not found"
    echo "  Build them: cd ${PROJECT_ROOT}/1-Build-Environment/11-realtek-tools && ./build_tools.sh"
    exit 1
fi
echo ""

# Pass tool paths to btcode Makefile (overrides hardcoded defaults)
BTCODE_VARS="CROSS=${CROSS_PREFIX} CVIMG=${REALTEK_TOOLS}/cvimg LZMA=${REALTEK_TOOLS}/lzma BOARD=${BOARD}"

# --- boot variant ---
echo "--- Building boot image (board: $BOARD, rf-hold: ${HOLD_RF_RESET:-0}) ---"
make -C "$SCRIPT_DIR/boot" CROSS="$CROSS_PREFIX" clean
make -C "$SCRIPT_DIR/boot" CROSS="$CROSS_PREFIX" boot JUMP_ADDR="$JUMP_ADDR" BOARD="$BOARD" OUTDIR=build $HOLD_RF_RESET_VARS
make -C "$SCRIPT_DIR/btcode" $BTCODE_VARS clean
make -C "$SCRIPT_DIR/btcode" $BTCODE_VARS OUTDIR=build
mkdir -p "$SCRIPT_DIR/boot-img/$BOARD"
cp -f "$SCRIPT_DIR/btcode/build/boot.bin" "$SCRIPT_DIR/boot-img/$BOARD/boot.bin"

# --- ramtest variant (separate object directory, no clean needed) ---
echo ""
echo "--- Building ramtest variant ---"
make -C "$SCRIPT_DIR/boot" CROSS="$CROSS_PREFIX" boot JUMP_ADDR="$JUMP_ADDR" BOARD="$BOARD" OUTDIR=build-ramtest RAMTEST_TRACE=1 $HOLD_RF_RESET_VARS
make -C "$SCRIPT_DIR/btcode" $BTCODE_VARS OUTDIR=build-ramtest RAMTEST_TRACE=1

# --- Include trace check ----------------------------------------------------
# The loader is freestanding and owns every header it uses; the only outside
# files allowed are <stdint.h>, <stddef.h> and <stdarg.h>, plus the bits/*
# headers they include.  GCC 15 from crosstool-ng searches the sysroot before
# its own include directory even under -ffreestanding, so those three come from
# the sysroot (not from lib/gcc/).  Anything else under the sysroot, or outside
# the tree and outside gcc's own include directory, is an error — that is where
# a lost -ffreestanding, or a stray <string.h>, would show first.
echo ""
echo "--- Checking the include trace ---"
dep_files="$(find "$SCRIPT_DIR/boot/build" "$SCRIPT_DIR/boot/build-ramtest" \
                  "$SCRIPT_DIR/btcode/build" "$SCRIPT_DIR/btcode/build-ramtest" -name '*.d')"
n_dep=$(echo "$dep_files" | grep -c .)
outside="$(cat $dep_files | tr ' \\' '\n\n' | grep '^/' | sort -u)"
std_headers='sysroot/usr/include/(stdint|stddef|stdarg)\.h$|sysroot/usr/include/bits/(alltypes|stdint)\.h$'
foreign="$(printf '%s\n' "$outside" | grep -v '^$' | grep -Ev "$std_headers" | grep -v '/lib/gcc/' || true)"
if [ -n "$foreign" ]; then
    echo "ERROR: a unit includes a header from outside the tree and outside gcc's own:" >&2
    echo "$foreign" >&2
    exit 1
fi
echo "$n_dep dependency files, outside headers: $(echo "$outside" | sed 's|.*/||' | tr '\n' ' ')"
