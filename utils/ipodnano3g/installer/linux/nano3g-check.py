#!/usr/bin/env python3
"""Linux front-end for the Nano 3G NAND check (read-only).

Sends the check image to an iPod Nano 3G in DFU mode (RAM only, nothing is
written to the iPod), waits for it to appear as a USB disk, and prints the
chip report plus whether that chip is validated for Rockbox write support.

Usage:
  ./nano3g-check.py scan              look for an iPod in DFU mode
  ./nano3g-check.py run [--image F]   send image, wait, print the report
  ./nano3g-check.py report [/dev/sdX] only read the report (image already running)

Needs: utils/mks5lboot built (make -C utils/mks5lboot), and permission for
USB (DFU) and for reading the disk (root, or setfacl).
"""
import argparse
import os
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", "..", ".."))
NC = os.path.join(ROOT, "utils/ipodnano3g/nandcheck")
MKS5L = os.path.join(ROOT, "utils/mks5lboot/mks5lboot")
sys.path.insert(0, NC)
import nandcheck  # noqa: E402  (reuses its disk finder and report parser)

# The last READ ID byte is the maker (see nandcheck/README.md)
MAKERS = {0xAD: "Hynix", 0xEC: "Micronas", 0x98: "Toshiba", 0x89: "Intel",
          0x2C: "Micron"}


def mks5l(*args):
    if not os.access(MKS5L, os.X_OK):
        sys.exit("build it first: make -C %s" % os.path.dirname(MKS5L))
    return subprocess.run([MKS5L, *args])


def show_report(path):
    disk = nandcheck.Disk(path)
    text, rep = nandcheck.parse_report(disk.read(0, 1))
    disk.close()
    print(text.rstrip())
    ident = rep.get("ids", "").split()[:1]
    raw = rep.get("rawid", "").split()
    if len(raw) >= 4:  # newer (v2) report: first 4 READ ID bytes, little endian
        ident = ["".join(reversed(raw[:4])).upper()]
    banks = int(rep.get("banks", "0") or 0)
    if "recognized" in rep:
        print("\nrecognized (in the build's validated table): %s"
              % ("yes" if rep["recognized"] == "1" else "no"))
    print("\n--- verdict ---")
    if not ident:
        print("no chip id in the report")
        return
    cid = int(ident[0], 16)
    print("chip %08X x%d (%s)" % (cid, banks, MAKERS.get(cid & 0xFF, "unknown maker")))
    # The image decides support from the same source the installed firmware
    # is built from, so its verdict is the one that counts.
    print("verdict:", rep.get("verdict", "?"))
    print("If it is not validated, see utils/ipodnano3g/nandcheck/README.md "
          "for how to help validate it.")


def cmd_scan(_):
    sys.exit(mks5l("--dfuscan").returncode)


def cmd_run(a):
    image = a.image or os.path.join(NC, "nano3g-check.dfu")
    if not os.path.exists(image):
        sys.exit("no image at " + image)
    print("Put the iPod in DFU mode (plugged in, hold MENU+SELECT until the "
          "screen is black).")
    input("Press Enter when it is in DFU mode... ")
    if mks5l("--dfusend", image).returncode:
        sys.exit("sending failed (USB permission? try with sudo)")
    print("sent; waiting for the iPod to show up as a disk (up to 60 s)...")
    end = time.time() + 60
    path = None
    while time.time() < end:
        try:
            path = nandcheck.find_disk()
            break
        except SystemExit as e:
            if "no permission" in str(e):
                sys.exit(str(e))
            time.sleep(2)
    if not path:
        sys.exit("disk did not appear; read the iPod screen and run `dmesg | tail`")
    show_report(path)
    print("\nNothing was written. Unplug and hold MENU+SELECT to restart the iPod.")


def cmd_report(a):
    show_report(a.disk or nandcheck.find_disk())


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawTextHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("scan").set_defaults(fn=cmd_scan)
    r = sub.add_parser("run")
    r.add_argument("--image")
    r.set_defaults(fn=cmd_run)
    p = sub.add_parser("report")
    p.add_argument("disk", nargs="?")
    p.set_defaults(fn=cmd_report)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
