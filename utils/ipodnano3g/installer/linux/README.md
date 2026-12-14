# Installing on Linux

A command-line port of the Windows installer (`../nano3g_installer.py`). It
does the same five stages in the same order — expose the NAND, format,
copy, flush, then write NOR last — but each stage is a separate command, so
you can stop between them and see what happened.

The install steps have been run on real hardware (an 8 GB Hynix unit, Arch
Linux, Arch's `arm-none-eabi-gcc` 16.2). The going-back steps
(`uninstall-nor`, `erase`) call the same `mks5lboot` and eraser image as the
Windows app but have not been run from Linux yet. Nothing here is
Arch-specific.

> ⚠️ Installing reformats the iPod and removes Apple's software, exactly as
> the Windows app does. See [Going back to Apple's OS](../../../../port-docs/GOING_BACK_TO_APPLE.md).

## What you need

- An ARM toolchain: your distribution's `arm-none-eabi-gcc`, or Rockbox's
  own from `tools/rockboxdev.sh`
- `perl`, `zip`, `make`, and libusb-1.0 development files (for `mks5lboot`)
- `dosfstools` (`mkfs.fat`), `util-linux` (`wipefs`, `lsblk`, `blockdev`,
  `losetup`), and `sg3_utils` (`sg_sync`)
- Python 3, for the optional chip check

## 1. Build the payload

```sh
utils/ipodnano3g/installer/linux/build-payload.sh
```

This builds the v2 bootloader, the eraser and check images, the main
firmware and `mks5lboot`, and stages everything in `build-nano3g-linux/payload`
with a `SHA256SUMS` the installer verifies before every step. It refuses to
finish if the bootloader or `rockbox.ipod` was not built with the v2 FTL.

It configures the builds through a short symlink,
`$XDG_RUNTIME_DIR/nano3g-rb`, pointing at the tree. Rockbox's dependency
step passes every source path to the shell as a single argument, and from a
deep checkout that goes over Linux's 128 KiB limit
(`/bin/sh: Argument list too long`).

## 2. Check your chip (optional, read-only)

```sh
sudo utils/ipodnano3g/installer/linux/nano3g-check.py run
```

It sends the NAND check image to the iPod in DFU mode (RAM only), reads the
report back, and prints the verdict. Nothing is written to the iPod.

## 3. Install

Run each step from the repository root. Keep the HOLD switch **off** the
whole time. For DFU mode, keep the iPod plugged in and hold MENU+SELECT
until the screen stays black; each step tells you when.

```sh
I=utils/ipodnano3g/installer/linux/nano3g-install.sh
$I preflight              # tools, payload checksums; no iPod needed
sudo $I selftest          # optional: format/copy/verify on a loop device
sudo $I run-bootloader    # DFU: bootloader into RAM, exposes the NAND as a disk
sudo $I files             # FORMAT, copy .rockbox, flush, verify  <- point of no return
sudo $I test-boot         # DFU: boots Rockbox from RAM off the NAND; NOR untouched
sudo $I nor               # DFU: writes the Rockbox bootloader to NOR
```

`files` and `nor` ask you to type a confirmation word. `files` refuses any
disk other than the one `run-bootloader` found and recorded, and `nor`
refuses to run until `test-boot` has proved that Rockbox starts from what
is on the NAND. `$I status` shows which steps are done, and `files --dry-run`
prints what it would do.

Logs of every step are kept in `build-nano3g-linux/logs`.

### Automounters

While the iPod is exposed as a disk, a desktop automounter (udisks,
udiskie) could mount it in the middle of formatting. `run-bootloader` and
`files` add a udev rule in `/run` that tells udisks to ignore it, and check
that it took effect. It is gone after a reboot; `sudo $I cleanup` removes it
sooner.

### Why `sg_sync`

The Rockbox disk reports no write cache, so Linux never sends it SCSI
SYNCHRONIZE CACHE, and that command is what makes the FTL commit to NAND.
The installer sends it explicitly after formatting and after copying.

## Going back to Apple

```sh
sudo $I uninstall-nor     # DFU: puts Apple's bootloader back in NOR
sudo $I erase             # DFU: blanks the NAND
```

Then restore with iTunes on Windows or macOS, as described in
[Going back to Apple's OS](../../../../port-docs/GOING_BACK_TO_APPLE.md).
