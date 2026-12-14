#!/bin/bash
# pack_downloads.sh — rebuild the two Silicon Labs archives from an install
#
# silabs.com answers 403 Forbidden to curl and wget, so `install_silabs.sh` and
# the `Dockerfile` read the two archives from `downloads/` instead.  If the
# tools are already installed in `<project>/silabs-tools`, this script packs
# them back into archives with the names those installers expect.  No download
# and no browser are needed.
#
# Usage: ./pack_downloads.sh [install_dir]
#
# Default install_dir: <project>/silabs-tools

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
INSTALL_DIR="${1:-${PROJECT_ROOT}/silabs-tools}"
DOWNLOADS_DIR="${SCRIPT_DIR}/downloads"
SLC_ZIP="${DOWNLOADS_DIR}/slc_cli_linux.zip"
COMMANDER_ZIP="${DOWNLOADS_DIR}/SimplicityCommander-Linux.zip"

echo "========================================="
echo "  PACK SILICON LABS ARCHIVES"
echo "========================================="
echo ""
echo "Install directory: ${INSTALL_DIR}"
echo "Output directory:  ${DOWNLOADS_DIR}"
echo ""

if [ ! -x "${INSTALL_DIR}/slc_cli/slc" ]; then
    echo "ERROR: ${INSTALL_DIR}/slc_cli/slc not found."
    echo "Run 12-silabs-toolchain/install_silabs.sh first."
    exit 1
fi
if [ ! -x "${INSTALL_DIR}/commander/commander" ]; then
    echo "ERROR: ${INSTALL_DIR}/commander/commander not found."
    echo "Run 12-silabs-toolchain/install_silabs.sh first."
    exit 1
fi

mkdir -p "${DOWNLOADS_DIR}"

# Work in a temp directory; the Commander archive is packed from there.
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/silabs-pack.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

# --- slc-cli ---------------------------------------------------------------
# The archive must contain a top-level slc_cli/ directory: the Dockerfile and
# install_silabs.sh unzip it as it is.
if [ -f "${SLC_ZIP}" ]; then
    echo "slc_cli_linux.zip already exists, skipping (delete it to repack)."
else
    echo "Packing slc_cli_linux.zip ..."
    (cd "${INSTALL_DIR}" && zip -qr "${SLC_ZIP}" slc_cli)
fi

# --- Simplicity Commander --------------------------------------------------
# The Commander archive must contain SimplicityCommander-Linux/Commander_linux_x86_64_*.tar.bz,
# and that tarball must hold a top-level commander/ directory. The version in
# the file name is not used, so a plain "repack" name is written.
if [ -f "${COMMANDER_ZIP}" ]; then
    echo "SimplicityCommander-Linux.zip already exists, skipping (delete it to repack)."
else
    echo "Packing SimplicityCommander-Linux.zip ..."
    mkdir -p "${WORK_DIR}/SimplicityCommander-Linux"
    tar cjf "${WORK_DIR}/SimplicityCommander-Linux/Commander_linux_x86_64_repack.tar.bz" \
        -C "${INSTALL_DIR}" commander
    (cd "${WORK_DIR}" && zip -qr "${COMMANDER_ZIP}" SimplicityCommander-Linux)
fi

echo ""
echo "Archives in ${DOWNLOADS_DIR}:"
ls -lh "${SLC_ZIP}" "${COMMANDER_ZIP}"
echo ""
echo "Sha256:"
sha256sum "${SLC_ZIP}" "${COMMANDER_ZIP}"
echo ""
echo "Now run the Docker build, or install_silabs.sh, again."
