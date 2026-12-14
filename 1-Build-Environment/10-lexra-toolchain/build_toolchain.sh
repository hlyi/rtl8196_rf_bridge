#!/bin/bash
# build_toolchain.sh — Build Lexra MIPS toolchain with crosstool-ng
#
# This script automates the complete toolchain build process including:
#   - Patch deployment to ~/.crosstool-ng/
#   - Toolchain compilation
#
# Output: ${PROJECT_ROOT}/x-tools/mips-lexra-linux-musl/
#
# J. Nilo - November 2025

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# Determine project root (parent of 1-Build-Environment)
if [ -n "$PROJECT_ROOT" ]; then
    # Use environment variable if set
    :
else
    # Auto-detect: go up from 10-lexra-toolchain -> 1-Build-Environment -> project root
    PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
fi

TOOLCHAIN_PREFIX="${PROJECT_ROOT}/x-tools/mips-lexra-linux-musl"

# musl is downloaded here first: musl-libc.org is often unreachable (timeout,
# not 404), and crosstool-ng then aborts the whole build in
# "Retrieving needed toolchain components' tarballs". The tarball goes into a
# cache (x-tools/ is git-ignored) and crosstool-ng still checks its sha512.
MUSL_VERSION=$(sed -n 's/^CT_MUSL_VERSION="\(.*\)"$/\1/p' "${SCRIPT_DIR}/crosstool-ng.config")
MUSL_MIRRORS="https://www.musl-libc.org/releases https://musl.libc.org/releases https://sources.buildroot.net/musl"
TARBALL_DIR="${PROJECT_ROOT}/x-tools/tarballs"

fetch_musl_tarball() {
    local tarball="${TARBALL_DIR}/musl-${MUSL_VERSION}.tar.gz"
    local mirror part
    part="${tarball}.part"

    if [ -s "$tarball" ] && tar tzf "$tarball" >/dev/null 2>&1; then
        echo "Using cached $(basename "$tarball")"
        return 0
    fi

    mkdir -p "$TARBALL_DIR"
    for mirror in $MUSL_MIRRORS; do
        echo "Downloading $(basename "$tarball") from ${mirror}"
        if curl -fsSL --retry 2 --connect-timeout 20 \
                -o "$part" "${mirror}/musl-${MUSL_VERSION}.tar.gz" \
           && tar tzf "$part" >/dev/null 2>&1; then
            mv -f "$part" "$tarball"
            echo "Saved to $tarball"
            return 0
        fi
        rm -f "$part"
        echo "  failed, trying next mirror"
    done

    echo "ERROR: could not download musl-${MUSL_VERSION}.tar.gz from any mirror."
    echo "Download it in a browser and save it here:"
    echo "  $tarball"
    exit 1
}

echo "========================================="
echo "  LEXRA MIPS TOOLCHAIN BUILD"
echo "========================================="
echo ""
echo "Project root: ${PROJECT_ROOT}"
echo "Toolchain will be installed to: ${TOOLCHAIN_PREFIX}"
echo ""

# Check if crosstool-ng is installed
if ! command -v ct-ng >/dev/null 2>&1; then
    echo "ERROR: crosstool-ng not found in PATH"
    echo ""
    echo "Run install_deps.sh first to install all dependencies"
    echo "including crosstool-ng."
    echo ""
    exit 1
fi

echo "crosstool-ng found: $(ct-ng version)"
echo ""

# Check if toolchain already exists
if [ -d "$TOOLCHAIN_PREFIX" ]; then
    echo "Toolchain already exists at: $TOOLCHAIN_PREFIX"
    echo "Skipping build."
    exit 0
fi

# Deploy Lexra patches to crosstool-ng patches directory
echo "Deploying Lexra patches to ~/.crosstool-ng/..."
mkdir -p ~/.crosstool-ng/
cp -f -a "${SCRIPT_DIR}/patches" ~/.crosstool-ng/
echo "Patches deployed"
echo ""

# Build in the user's home, not /tmp: the build writes several GB. Override
# with BUILD_TMP if needed. TMPDIR also moves crosstool-ng's own temp files.
BUILD_TMP="${BUILD_TMP:-${HOME}/tmp}"
mkdir -p "$BUILD_TMP"
export TMPDIR="$BUILD_TMP"

# Create temporary build directory (kept on failure for inspection)
BUILD_DIR=$(mktemp -d "${BUILD_TMP}/toolchain-build.XXXXXX")
cleanup() { [ $? -eq 0 ] && rm -rf "$BUILD_DIR" || echo "Build dir kept for inspection: $BUILD_DIR"; }
trap cleanup EXIT

cd "$BUILD_DIR"
echo "Build directory: $BUILD_DIR"
echo ""

# Generate config with correct prefix path
echo "Generating configuration..."
sed "s|CT_PREFIX_DIR=.*|CT_PREFIX_DIR=\"${TOOLCHAIN_PREFIX}\"|" \
    "${SCRIPT_DIR}/crosstool-ng.config" > .config

# Keep downloaded tarballs in the cache above instead of ~/src
sed -i "s|CT_LOCAL_TARBALLS_DIR=.*|CT_LOCAL_TARBALLS_DIR=\"${TARBALL_DIR}\"|" .config

echo "Configuration loaded"
echo ""

# Show configuration summary
echo "========================================="
echo "  TOOLCHAIN CONFIGURATION"
echo "========================================="
ct-ng show-config 2>/dev/null | grep -E "(Target|Vendor|OS|Kernel|C library|GCC|Binutils)" || true
echo "========================================="
echo ""

fetch_musl_tarball
echo ""

# Build toolchain
echo ""
echo "Building toolchain..."
echo "This will take approximately 30 minutes..."
echo ""

ct-ng build

echo ""
echo "========================================="
echo "  BUILD COMPLETE!"
echo "========================================="
echo ""
echo "Toolchain installed to: $TOOLCHAIN_PREFIX"
echo ""
echo "Add to your ~/.bashrc:"
echo "  export PATH=\"$TOOLCHAIN_PREFIX/bin:\$PATH\""
echo ""
echo "Verify installation:"
echo "  mips-lexra-linux-musl-gcc --version"
echo ""
