#!/usr/bin/env bash
# Linux installer for Rockbox on the iPod Nano 3G (FTL v2).
# A port of ../nano3g_installer.py to the command line, split into steps.
# Build the payload first: ./build-payload.sh
#
#   ./nano3g-install.sh preflight             check payload, tools, permissions   (no iPod needed)
#   sudo ./nano3g-install.sh run-bootloader   DFU: bootloader into RAM, expose disk (writes nothing)
#   sudo ./nano3g-install.sh find-disk        show the disk it would use          (read-only)
#   sudo ./nano3g-install.sh files [--dry-run]
#                                             FORMAT, copy .rockbox, flush, verify <-- point of no return
#   sudo ./nano3g-install.sh test-boot        DFU: boot Rockbox from RAM off the NAND (NOR untouched)
#   sudo ./nano3g-install.sh nor              DFU: write the Rockbox bootloader to NOR
#   sudo ./nano3g-install.sh uninstall-nor    DFU: put Apple's bootloader back in NOR
#   sudo ./nano3g-install.sh erase            DFU: blank the NAND so iTunes can restore
#   ./nano3g-install.sh status                show which steps have completed
#   sudo ./nano3g-install.sh selftest         run format/copy/verify on a loop device (no iPod)
#   sudo ./nano3g-install.sh cleanup          remove the udev rule and any selftest/files leftovers
#
# Install = preflight, run-bootloader, files, test-boot, nor
# Go back = uninstall-nor, erase, then an iTunes restore on Windows/macOS
#
# DFU: iPod plugged in, hold MENU+SELECT until the screen stays black.
# Keep the HOLD switch OFF the whole time, and never boot with it on afterwards.
set -euo pipefail
umask 022

ROOT=$(cd "$(dirname "$(readlink -f "$0")")/../../../.." && pwd)
WORK="$ROOT/build-nano3g-linux"      # build-payload.sh's output; git ignores it
MKS5L="$ROOT/utils/mks5lboot/mks5lboot"
PAYLOAD="$WORK/payload"
BOOT_BIN="$PAYLOAD/bootloader.bin"
BOOT_IPOD="$PAYLOAD/bootloader-ipodnano3g.ipod"
ERASER_BIN="$PAYLOAD/eraser.bin"
RBDIR="$PAYLOAD/rockbox_files/.rockbox"
STATE="$WORK/state"
LOGDIR="$WORK/logs"

# The disk the RAM bootloader exposes: SCSI vendor "Apple", model named after
# a validated NAND maker (never "iPod", Apple's own firmware), on USB, 1-20 GB.
MAKERS="Micronas Hynix Toshiba Intel"
DISK_MIN=$((1 * 1024 ** 3))
DISK_MAX=$((20 * 1024 ** 3))
# Rockbox's NAND sector is 2048; with no FAT yet it advertises 4096 (Apple's
# virtual sector, DEFAULT_VIRT_SECTOR_SIZE). Anything else is unexpected.
OK_SECTORS="2048 4096"

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo ">> $*"; }
warn() { echo "!! $*" >&2; }

need_root() { [ "$(id -u)" -eq 0 ] || die "run with sudo"; }
need() { for f in "$@"; do [ -e "$f" ] || die "missing $f"; done; }

start_log() {
    mkdir -p "$LOGDIR"
    LOG="$LOGDIR/$(date +%Y%m%d-%H%M%S)-$1.log"
    exec > >(tee -a "$LOG") 2>&1
    info "log: $LOG"
}

mark()   { mkdir -p "$STATE"; date -Is > "$STATE/$1"; }
marked() { [ -f "$STATE/$1" ]; }
unmark() { rm -f "$STATE/$1"; }

confirm() {  # confirm WORD "message"
    echo
    echo "$2"
    local a; read -r -p "Type $1 to continue: " a
    [ "$a" = "$1" ] || die "aborted"
}

ask_yes() {  # ask_yes "question"  -> 0 on yes
    local a; read -r -p "$1 [yes/no]: " a
    [ "$a" = "yes" ]
}

verify_payload() {
    [ -f "$PAYLOAD/SHA256SUMS" ] || die "no payload at $PAYLOAD; build it first: $(dirname "$0")/build-payload.sh"
    need "$PAYLOAD/SHA256SUMS" "$BOOT_BIN" "$BOOT_IPOD" "$ERASER_BIN" "$RBDIR/rockbox.ipod"
    (cd "$PAYLOAD" && sha256sum --quiet -c SHA256SUMS) \
        || die "payload does not match $PAYLOAD/SHA256SUMS (rebuild it: build-payload.sh)"
    if find "$RBDIR" -type l | grep -q .; then
        die ".rockbox contains symlinks, which FAT cannot store"
    fi
}

dfu_state() {  # prints the numeric DFU state, or nothing
    "$MKS5L" --dfuscan 2>&1 | sed -n 's/.*DFU device state: *\([0-9]*\).*/\1/p' | head -1
}

wait_dfu() {
    info "Put the iPod in DFU: plugged in, hold MENU+SELECT until the screen stays black."
    local s
    for _ in $(seq 1 120); do
        s=$(dfu_state || true)   # dfuscan exits non-zero while no iPod is in DFU yet
        if [ "$s" = "2" ]; then info "iPod is in DFU (state 2, idle)"; return 0; fi
        [ -n "$s" ] && warn "DFU state $s, need 2; power-cycle and re-enter DFU"
        sleep 2
    done
    die "no iPod in idle DFU after 4 minutes"
}

send_raw() {  # send_raw file.bin "what"
    local tmp out
    tmp=$(mktemp --suffix=.dfu)
    "$MKS5L" --mkdfu-raw "$1" "$tmp" > /dev/null 2>&1 || { rm -f "$tmp"; die "could not build DFU image from $1"; }
    out=$("$MKS5L" --dfusend "$tmp" 2>&1) || true
    rm -f "$tmp"
    echo "$out" | grep -q "sent successfully" || { echo "$out"; die "sending $2 failed"; }
    info "$2 sent"
}

# Prints the one matching /dev/sdX, or nothing. Dies if more than one matches.
rockbox_disk() {
    local found=() dev name vendor model size tran
    for dev in /sys/block/sd*; do
        [ -e "$dev/device/vendor" ] || continue
        name=${dev##*/}
        # a disk still enumerating (or just unplugged) is skipped, not fatal
        vendor=$(tr -d ' ' < "$dev/device/vendor" 2>/dev/null) || continue
        model=$(sed 's/ *$//' < "$dev/device/model" 2>/dev/null) || continue
        [ "$vendor" = "Apple" ] || continue
        case " $MAKERS " in *" ${model%% *} "*) ;; *) continue ;; esac
        tran=$(lsblk -dno TRAN "/dev/$name" 2>/dev/null || true)
        [ "$tran" = "usb" ] || continue
        size=$(blockdev --getsize64 "/dev/$name" 2>/dev/null) || continue
        if [ "$size" -lt "$DISK_MIN" ] || [ "$size" -gt "$DISK_MAX" ]; then
            die "/dev/$name ($vendor $model) is $size bytes, outside the safety range"
        fi
        found+=("/dev/$name")
    done
    [ "${#found[@]}" -le 1 ] || die "more than one candidate disk: ${found[*]}"
    if [ "${#found[@]}" -eq 1 ]; then echo "${found[0]}"; fi
}

# A fingerprint that must not change between the moment you approve a disk
# and the moment it is written: name, USB ids, serial, size, sector size.
fingerprint() {
    local d=$1 s=/sys/block/${1##*/}
    printf '%s|%s|%s|%s|%s|%s\n' \
        "$(tr -s ' ' < "$s/device/vendor")$(sed 's/ *$//' < "$s/device/model")" \
        "$(udevadm info -q property -n "$d" | sed -n 's/^ID_VENDOR_ID=//p')" \
        "$(udevadm info -q property -n "$d" | sed -n 's/^ID_MODEL_ID=//p')" \
        "$(udevadm info -q property -n "$d" | sed -n 's/^ID_SERIAL=//p')" \
        "$(blockdev --getsize64 "$d")" \
        "$(blockdev --getss "$d")"
}

describe() {
    local d=$1
    IFS='|' read -r n vid pid serial size ss <<< "$(fingerprint "$d")"
    echo "  device : $d"
    echo "  name   : $n"
    echo "  usb id : $vid:$pid   serial: $serial"
    echo "  size   : $size bytes ($(lsblk -dno SIZE "$d" | tr -d ' '))   logical sector: $ss"
    echo "  parts  : $(lsblk -nro NAME,FSTYPE "$d" | tr '\n' ' ')"
}

not_mounted() {
    if lsblk -nro MOUNTPOINTS "$1" | grep -q .; then
        die "$1 or a partition on it is mounted (an automounter?). Unmount it first."
    fi
}

flush_device() {  # make the iPod commit its FTL cache to NAND
    local d=$1
    sync
    blockdev --flushbufs "$d"
    # The Rockbox disk reports no write cache, so Linux never sends SCSI
    # SYNCHRONIZE CACHE by itself, and that command is what runs ftl_sync().
    if [ -n "${SELFTEST:-}" ]; then info "(selftest: skipping SYNCHRONIZE CACHE on a loop device)"; return 0; fi
    sg_sync "$d" || die "SYNCHRONIZE CACHE failed on $d - do not unplug; retry 'sg_sync $d'"
    info "device cache committed (SYNCHRONIZE CACHE ok)"
}

# ---------------------------------------------------------------------------

cmd_preflight() {
    local ok=1
    for t in "$MKS5L" ; do [ -x "$t" ] || { warn "missing $t (make -C utils/mks5lboot, or run build-payload.sh)"; ok=0; }; done
    for t in mkfs.fat wipefs lsblk blockdev udevadm sg_sync sha256sum diff findmnt; do
        command -v "$t" > /dev/null || { warn "missing tool: $t"; ok=0; }
    done
    command -v sg_sync > /dev/null || warn "  sg_sync is in your distribution's sg3_utils (sg3-utils) package"
    verify_payload
    info "payload matches SHA256SUMS ($(du -sh "$RBDIR" | cut -f1) .rockbox)"
    if pgrep -x udiskie > /dev/null; then
        info "udiskie is running; run-bootloader/files add a temporary udev rule so it ignores the iPod"
    fi
    [ $ok -eq 1 ] || die "preflight failed"
    info "preflight ok"
}

# Tell udisks (and so udiskie --automount) to leave the Rockbox disk alone.
# Lives in /run, so it is gone after a reboot; 'cleanup' removes it sooner.
UDEV_RULE=/run/udev/rules.d/99-nano3g-rockbox-noautomount.rules
ignore_automount() {  # ignore_automount [/dev/X]: with a device, also pin it by name and verify
    mkdir -p /run/udev/rules.d
    {
        echo '# nano3g-install.sh: keep automounters off the iPod Nano 3G Rockbox disk'
        echo 'SUBSYSTEM=="block", ENV{ID_BUS}=="usb", ENV{ID_VENDOR}=="Apple", ENV{ID_MODEL}=="Micronas*|Hynix*|Toshiba*|Intel*", ENV{UDISKS_IGNORE}="1", ENV{UDISKS_AUTO}="0"'
        [ -n "${1:-}" ] && echo "SUBSYSTEM==\"block\", KERNEL==\"${1##*/}\", ENV{UDISKS_IGNORE}=\"1\", ENV{UDISKS_AUTO}=\"0\""
    } > "$UDEV_RULE"
    udevadm control --reload
    [ -n "${1:-}" ] || return 0
    udevadm trigger --action=change "$1"
    udevadm settle
    udevadm info -q property -n "$1" | grep -qx 'UDISKS_IGNORE=1' \
        || die "could not make udisks ignore $1; stop your automounter (udiskie) and retry"
    info "automounters told to ignore $1"
}

# udisks may still mount a volume in the gap after we unmount it; refuse to go on.
settle_unmounted() {
    sleep 2; udevadm settle
    not_mounted "$1"
}

cmd_run_bootloader() {
    need_root; start_log run-bootloader; verify_payload
    ignore_automount
    wait_dfu
    send_raw "$BOOT_BIN" "temporary bootloader (RAM only)"
    info "waiting for the Rockbox disk (up to 3 minutes)..."
    local d=""
    for _ in $(seq 1 90); do
        d=$(rockbox_disk)
        [ -n "$d" ] && break
        sleep 2
    done
    [ -n "$d" ] || die "no Rockbox disk appeared. Check the iPod screen and 'dmesg | tail -30'."
    info "found:"; describe "$d"
    case " $OK_SECTORS " in *" $(blockdev --getss "$d") "*) ;; *)
        die "unexpected logical sector size $(blockdev --getss "$d"); stopping" ;; esac
    fingerprint "$d" > "$STATE.disk"
    info "recorded this disk; 'files' will refuse any other"
}

cmd_find_disk() {
    local d; d=$(rockbox_disk)
    [ -n "$d" ] || die "no Rockbox disk (run 'run-bootloader' first)"
    describe "$d"
}

cmd_files() {
    local dry=0; [ "${1:-}" = "--dry-run" ] && dry=1
    need_root; [ $dry -eq 1 ] || start_log files
    verify_payload
    [ -n "${SELFTEST:-}" ] || command -v sg_sync > /dev/null || die "sg_sync missing: install sg3_utils (sg3-utils)"
    local d; d=$(rockbox_disk)
    [ -n "$d" ] || die "no Rockbox disk (run 'run-bootloader' first)"
    [ -f "$STATE.disk" ] || die "no recorded disk; run 'run-bootloader' first"
    [ "$(fingerprint "$d")" = "$(cat "$STATE.disk")" ] \
        || die "this disk does not match the one 'run-bootloader' recorded"
    describe "$d"
    ignore_automount "$d"
    not_mounted "$d"
    if [ $dry -eq 1 ]; then
        echo; echo "dry run; would do, in order:"
        echo "  wipefs -a $d"
        echo "  mkfs.fat -F 32 -I -n IPOD $d   (whole disk, no partition table, $(blockdev --getss "$d")-byte sectors)"
        echo "  mount; cp -r .rockbox; sync; umount; sg_sync"
        echo "  drop caches; mount ro; diff -r against the payload; umount; sg_sync"
        return 0
    fi
    confirm ERASE "This FORMATS $d. From here on Apple's firmware is gone; going back
needs 'uninstall-nor', 'erase' and an iTunes restore on Windows/macOS."

    # Re-check identity immediately before writing.
    [ "$(fingerprint "$d")" = "$(cat "$STATE.disk")" ] || die "disk changed under us; stopping"
    unmark files; unmark test-boot

    info "formatting $d as FAT32"
    wipefs -a "$d" > /dev/null
    mkfs.fat -F 32 -I -n IPOD "$d"
    flush_device "$d"
    settle_unmounted "$d"

    local mnt; mnt=$(mktemp -d /run/nano3g.XXXX)
    # shellcheck disable=SC2064
    trap "set +e; mountpoint -q '$mnt' && umount '$mnt'; rmdir '$mnt' 2>/dev/null; true" EXIT
    trap 'die "interrupted - nothing is lost yet, but re-run files before test-boot"' INT TERM
    mount -t vfat -o flush "$d" "$mnt"
    info "copying $(du -sh "$RBDIR" | cut -f1) - slow by design (512 KB rewrite per write), expect tens of minutes"
    cp -r "$RBDIR" "$mnt/"
    info "syncing..."
    sync
    umount "$mnt"
    flush_device "$d"
    settle_unmounted "$d"

    info "verifying every file after dropping caches"
    echo 3 > /proc/sys/vm/drop_caches
    mount -t vfat -o ro "$d" "$mnt"
    if ! diff -r -q "$RBDIR" "$mnt/.rockbox"; then
        umount "$mnt"; die "files on the iPod differ from the payload"
    fi
    local a b
    a=$(sha256sum < "$mnt/.rockbox/rockbox.ipod" | cut -d' ' -f1)
    b=$(sha256sum < "$RBDIR/rockbox.ipod" | cut -d' ' -f1)
    umount "$mnt"
    [ "$a" = "$b" ] || die "rockbox.ipod hash mismatch"
    flush_device "$d"
    mark files
    info "files verified (rockbox.ipod $a)"
    info "next: sudo $0 test-boot   (it reboots the iPod, which proves the files reached NAND)"
}

cmd_test_boot() {
    need_root; start_log test-boot; verify_payload
    marked files || die "run 'files' first"
    echo "This reboots the iPod into DFU (RAM is lost, so only what reached NAND survives),"
    echo "then runs the bootloader from RAM. It should load rockbox.ipod from the NAND"
    echo "and start Rockbox. NOR is not touched."
    wait_dfu
    send_raw "$BOOT_BIN" "temporary bootloader (RAM only)"
    echo
    echo "Watch the iPod: 'Loading Rockbox...', 'Rockbox loaded.', then the Rockbox UI."
    echo "If it shows 'No partition found' or 'Can't load rockbox.ipod', answer no."
    if ask_yes "Did Rockbox start and respond to the click wheel?"; then
        mark test-boot
        info "test-boot ok. Next: sudo $0 nor"
    else
        unmark test-boot
        die "test-boot failed. NOR is untouched; hold MENU+SELECT, then re-run run-bootloader + files, or stop here."
    fi
}

cmd_nor() {
    need_root; start_log nor; verify_payload
    marked files || die "run 'files' first"
    marked test-boot || die "run 'test-boot' first (Rockbox must have started from RAM)"
    ask_yes "Is the battery well charged and the HOLD switch off?" || die "charge it / switch HOLD off first"
    confirm INSTALL "This writes the Rockbox bootloader to the iPod's NOR chip."
    wait_dfu
    local out; out=$("$MKS5L" --bl-inst "$BOOT_IPOD" 2>&1) || true
    echo "$out"
    echo "$out" | grep -q "sent successfully" || die "NOR install failed to send (NOR not written)"
    mark nor
    echo
    echo "Do not unplug. Listen to the iPod:"
    echo "  two beeps (1000 Hz + 2000 Hz), then reboot = installed"
    echo "  one low 330 Hz tone                        = failed, NOR still intact"
    echo "  three low 330 Hz tones                     = NOR corrupted, needs an iTunes restore"
    echo "Never boot with the HOLD switch on from now on."
}

cmd_uninstall_nor() {
    need_root; start_log uninstall-nor; need "$MKS5L"
    confirm UNINSTALL "This puts Apple's bootloader back into NOR (step 1 of 2 of going back)."
    wait_dfu
    local out; out=$("$MKS5L" --bl-uninst ipodnano3g 2>&1) || true
    echo "$out"
    echo "$out" | grep -q "sent successfully" || die "could not restore Apple's bootloader"
    unmark nor
    info "done. Re-enter DFU, then: sudo $0 erase"
}

cmd_erase() {
    need_root; start_log erase; verify_payload
    marked nor && die "Rockbox's bootloader is still in NOR; run 'uninstall-nor' first"
    confirm ERASE "This erases the whole NAND so iTunes can restore it (step 2 of 2)."
    wait_dfu
    send_raw "$ERASER_BIN" "NAND eraser"
    unmark files; unmark test-boot
    info "erasing on the iPod (~40 s). Leave it plugged in. When it says"
    info "'Hold MENU + SELECT to reboot', do that, then restore with iTunes."
}

# Runs the real format/copy/verify code against a 4096-byte-sector loop device
# instead of the iPod. Touches no iPod and no real disk.
cmd_selftest() {
    need_root; start_log selftest; verify_payload
    local img loop
    img=$(mktemp /var/tmp/nano3g-selftest.XXXX.img)
    truncate -s 1200M "$img"
    loop=$(losetup --find --show --sector-size 4096 "$img")
    # shellcheck disable=SC2064
    trap "set +e; lsblk -nro MOUNTPOINTS '$loop' | grep . | xargs -r -d '\n' umount; losetup -d '$loop' 2>/dev/null; rm -f '$img' '$UDEV_RULE'; udevadm control --reload; true" EXIT
    info "loop device $loop, $(blockdev --getss "$loop")-byte sectors"
    rockbox_disk() { echo "$loop"; }
    fingerprint() { echo "selftest|$loop|$(blockdev --getsize64 "$loop")"; }
    describe() { echo "  device : $1 (selftest loop device)"; }
    fingerprint "$loop" > "$STATE.selftest-disk"
    STATE_SAVE=$STATE; STATE="$WORK/state-selftest"
    cp "$STATE_SAVE.selftest-disk" "$STATE.disk"
    SELFTEST=1
    # subshell: cmd_files sets its own traps; ours cleans up the loop device
    local rc=0
    ( cmd_files ) <<< "ERASE" || rc=$?
    [ "$rc" -eq 0 ] || die "selftest: files step exited with status $rc"
    [ -f "$STATE/files" ] || die "selftest: files step did not complete"
    info "selftest passed: format, copy and full verify work on 4096-byte sectors"
    rm -rf "$STATE" "$STATE.disk" "$STATE_SAVE.selftest-disk"
}

cmd_cleanup() {  # remove the udev rule and anything a crashed selftest/files left
    need_root
    set +e
    rm -f "$UDEV_RULE"; udevadm control --reload
    local l f
    for l in $(losetup -nO NAME,BACK-FILE | awk '$2 ~ /nano3g-selftest/ {print $1}'); do
        lsblk -nro MOUNTPOINTS "$l" | grep . | xargs -r -d '\n' umount
        losetup -d "$l" && info "detached $l"
    done
    rm -f /var/tmp/nano3g-selftest.*.img
    for f in /run/nano3g.*; do
        [ -d "$f" ] || continue
        mountpoint -q "$f" && umount "$f"
        rmdir "$f" && info "removed $f"
    done
    rm -rf "$WORK/state-selftest" "$WORK/state-selftest.disk" "$WORK/state.selftest-disk"
    info "cleanup done"
}

cmd_status() {
    for s in files test-boot nor; do
        if marked "$s"; then echo "  $s: done $(cat "$STATE/$s")"; else echo "  $s: -"; fi
    done
    [ -f "$STATE.disk" ] && echo "  recorded disk: $(cat "$STATE.disk")"
    true
}

case "${1:-}" in
    preflight)      cmd_preflight ;;
    run-bootloader) cmd_run_bootloader ;;
    find-disk)      cmd_find_disk ;;
    files)          shift; cmd_files "$@" ;;
    test-boot)      cmd_test_boot ;;
    nor)            cmd_nor ;;
    uninstall-nor)  cmd_uninstall_nor ;;
    erase)          cmd_erase ;;
    status)         cmd_status ;;
    selftest)       cmd_selftest ;;
    cleanup)        cmd_cleanup ;;
    *) sed -n "2,24p" "$0"; exit 2 ;;
esac
