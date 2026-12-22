#!/usr/bin/env python3
"""Verify generated EDID bytes, override plist, and compiled binary."""

from pathlib import Path
import plistlib
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / "build"
EDID_PATH = BUILD / "patched_edid.bin"
PLIST_PATH = BUILD / "DisplayProductID-120"
BIN_PATH = BUILD / "g40-edid"


def check_edid() -> None:
    data = EDID_PATH.read_bytes()
    assert len(data) == 384, f"Expected 384 bytes, got {len(data)}"
    assert data[8:12] == bytes([0x0E, 0x66, 0x20, 0x01]), "Vendor/Product header mismatch"
    assert data[21] == 93 and data[22] == 39, f"Unexpected physical size: {data[21]}x{data[22]}cm"
    assert data[54:58] == bytes([0x00, 0x00, 0x00, 0x10]), "Block 0 DTD0 should be dummy descriptor"

    for i in range(3):
        blk = data[i * 128 : (i + 1) * 128]
        assert sum(blk) % 256 == 0, f"EDID Block {i} checksum failed"
    assert sum(data[257:383]) % 256 == 0, "DisplayID inner checksum failed"

    # Verify Block 1 CEA Video Data Block no longer includes VIC 97 / 118 / 0
    b1 = data[128:256]
    assert (b1[3] & 0x0F) == 0, "Block 1 native_dtds should be 0"
    p = 4
    while p < b1[2]:
        tag = (b1[p] >> 5) & 0x07
        length = b1[p] & 0x1F
        if tag == 2:
            vics = {v & 0x7F for v in b1[p + 1 : p + 1 + length]}
            assert not (vics & {0, 97, 118}), f"Unexpected 16:9 4K VICs still present: {vics}"
        p += 1 + length

    # Verify Block 2 DisplayID first timing is 5120x2160 @120Hz preferred, aspect 64:27
    b2 = data[256:384]
    t0 = b2[8:28]
    pclk = ((t0[0] | (t0[1] << 8) | (t0[2] << 16)) + 1) * 10000
    h_act = (t0[4] | (t0[5] << 8)) + 1
    h_blk = (t0[6] | (t0[7] << 8)) + 1
    v_act = (t0[12] | (t0[13] << 8)) + 1
    v_blk = (t0[14] | (t0[15] << 8)) + 1
    hz = round(pclk / ((h_act + h_blk) * (v_act + v_blk)))
    assert (h_act, v_act, hz) == (5120, 2160, 120), f"Unexpected primary DisplayID timing: {h_act}x{v_act}@{hz}"
    assert t0[3] == 0x86, f"Expected flags 0x86 (preferred + 64:27), got 0x{t0[3]:02x}"
    print("EDID checks: OK")


def check_plist() -> None:
    subprocess.run(["plutil", "-lint", str(PLIST_PATH)], check=True, stdout=subprocess.DEVNULL)
    plist = plistlib.loads(PLIST_PATH.read_bytes())
    assert plist["DisplayVendorID"] == 0x0E66
    assert plist["DisplayProductID"] == 0x0120
    decoded = [struct.unpack(">III", raw) for raw in plist["scale-resolutions"]]
    assert (7680, 3240, 1) in decoded, "Missing 3840x1620 HiDPI (7680x3240)"
    print(f"Override plist checks: OK ({len(decoded)} entries)")


def check_binary() -> None:
    assert BIN_PATH.is_file(), f"Missing compiled binary at {BIN_PATH}"
    help_res = subprocess.run([str(BIN_PATH), "--help"], check=True, text=True, capture_output=True)
    assert "brightness" in help_res.stdout, "Expected 'brightness' subcommand in --help output"
    res = subprocess.run([str(BIN_PATH), "status", str(EDID_PATH)], check=True, text=True, capture_output=True)
    print("Binary status check: OK")
    for line in res.stdout.strip().splitlines():
        print(f"  {line}")


def main() -> int:
    check_edid()
    check_plist()
    check_binary()
    return 0


if __name__ == "__main__":
    sys.exit(main())
