#!/usr/bin/env bash
# Build the Linux installer payload from this Rockbox tree (FTL v2).
#
#   utils/ipodnano3g/installer/linux/build-payload.sh
#
# The Linux counterpart of ../prepare_payload.ps1, except that it builds
# everything itself instead of collecting it from existing build folders.
# Output goes to build-nano3g-linux/ at the top of the tree (git ignores it):
#
#   build-nano3g-linux/payload/bootloader.bin              v2 bootloader, run from RAM via DFU
#   build-nano3g-linux/payload/bootloader-ipodnano3g.ipod  v2 bootloader, written to NOR
#   build-nano3g-linux/payload/eraser.bin                  NANO3G_ERASE_ALL image (uninstall)
#   build-nano3g-linux/payload/check.bin                   NAND_CHECK image (read-only probe)
#   build-nano3g-linux/payload/rockbox_files/.rockbox      v2 main firmware + support files
#   build-nano3g-linux/payload/SHA256SUMS                  what nano3g-install.sh verifies
#
# The NOR bootloader and rockbox.ipod must both be FTL v2: a v1 bootloader
# cannot mount a v2 NAND and vice versa. This script checks that after building.
#
# Needs: an ARM toolchain (tools/rockboxdev.sh's arm-elf-eabi, or a
# distribution's arm-none-eabi-gcc), perl, zip, and libusb-1.0 development
# files for mks5lboot. CROSS=prefix- overrides the toolchain choice.
set -euo pipefail

ROOT=$(cd "$(dirname "$(readlink -f "$0")")/../../../.." && pwd)
WORK="$ROOT/build-nano3g-linux"
PAYLOAD="$WORK/payload"
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo ">> $*"; }

# Rockbox's own toolchain if it is on PATH, else a distribution's arm-none-eabi.
CROSS=${CROSS:-}
if [ -z "$CROSS" ] && ! command -v arm-elf-eabi-gcc > /dev/null 2>&1 \
   && command -v arm-none-eabi-gcc > /dev/null 2>&1; then
    CROSS=arm-none-eabi-
fi
for t in perl zip make sha256sum; do
    command -v "$t" > /dev/null || die "missing tool: $t"
done

# Rockbox's "Generating dependencies" step passes every source path, each
# prefixed with the tree's absolute path, to the shell as one argument, and
# Linux caps a single argument at 128 KiB. From a deep checkout the main
# firmware goes over ("/bin/sh: Argument list too long"). configure keeps the
# path it is invoked through, so configure through a short symlink instead.
# It lives in the user's own runtime directory and is kept, so the build
# directories (which record the path) stay valid and rebuilds incremental.
if [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -O "$XDG_RUNTIME_DIR" ]; then
    SHORT="$XDG_RUNTIME_DIR/nano3g-rb"
    ln -sfn "$ROOT" "$SHORT"
else
    tmp=$(mktemp -d /tmp/rbXXXX)
    trap 'rm -rf "$tmp"' EXIT
    SHORT="$tmp/r"
    ln -s "$ROOT" "$SHORT"
fi

# build NAME TYPE DEFINES... : configure ipodnano3g into $WORK/NAME, add the
# defines to EXTRA_DEFINES (tools/configure has no option for that), make.
build() {
    local name=$1 type=$2; shift 2
    local dir="$WORK/$name" d
    # a build directory configured through another path has stale dependencies
    if [ -f "$dir/Makefile" ] && ! grep -qx "export ROOTDIR=$SHORT" "$dir/Makefile"; then
        rm -rf "$dir"
    fi
    mkdir -p "$dir"
    info "building $name ($type: ${*:-no extra defines})"
    (
        cd "$dir"
        if [ ! -f Makefile ]; then
            "$SHORT/tools/configure" --target=ipodnano3g --type="$type" \
                ${CROSS:+--compiler-prefix=$CROSS} < /dev/null > configure.log 2>&1 \
                || { cat configure.log; exit 1; }
        fi
        for d in "$@"; do
            grep -q -- "^export EXTRA_DEFINES=.* -D$d\b" Makefile || \
                sed -i "s|^export EXTRA_DEFINES=\(.*\)|export EXTRA_DEFINES=\1 -D$d|" Makefile
        done
        make -j"$JOBS" > make.log 2>&1 || { tail -40 make.log; exit 1; }
    ) || die "$name failed to build; see $dir"
}

# A v2 image contains the v2 FTL's messages; a v1 image never does.
need_v2() {
    grep -aq "ftl2_" "$1" || die "$1 was not built with FTL_NANO3G_V2"
}

build boot  b FTL_NANO3G_V2
build check b NAND_CHECK FTL_NANO3G_V2
build erase b NANO3G_ERASE_ALL
build main  n FTL_NANO3G_V2

need_v2 "$WORK/boot/bootloader.bin"
need_v2 "$WORK/main/rockbox.ipod"

info "building mks5lboot"
make -C "$ROOT/utils/mks5lboot" > /dev/null

info "staging payload in $PAYLOAD"
rm -rf "$PAYLOAD"
mkdir -p "$PAYLOAD/rockbox_files"
cp "$WORK/boot/bootloader.bin" "$WORK/boot/bootloader-ipodnano3g.ipod" "$PAYLOAD/"
cp "$WORK/erase/bootloader.bin" "$PAYLOAD/eraser.bin"
cp "$WORK/check/bootloader.bin" "$PAYLOAD/check.bin"
make -C "$WORK/main" fullinstall PREFIX="$PAYLOAD/rockbox_files" > "$WORK/main/install.log" 2>&1 \
    || { tail -20 "$WORK/main/install.log"; die "staging .rockbox failed"; }
[ -f "$PAYLOAD/rockbox_files/.rockbox/rockbox.ipod" ] || die "no rockbox.ipod in the staged tree"
if find "$PAYLOAD/rockbox_files" -type l | grep -q .; then
    die "staged .rockbox contains symlinks, which FAT cannot store"
fi

(
    cd "$PAYLOAD"
    sha256sum bootloader.bin bootloader-ipodnano3g.ipod eraser.bin check.bin \
        rockbox_files/.rockbox/rockbox.ipod > SHA256SUMS
)

info "payload ready: $(du -sh "$PAYLOAD" | cut -f1), $(find "$PAYLOAD" -type f | wc -l) files"
sed -n 's/^Version: /   version: /p' "$PAYLOAD/rockbox_files/.rockbox/rockbox-info.txt"
info "next: utils/ipodnano3g/installer/linux/nano3g-install.sh preflight"
