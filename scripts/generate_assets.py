#!/usr/bin/env python3
"""Generate the patched Dutzo G40-IP120QL EDID and macOS scale-resolutions override plist."""

from pathlib import Path
import plistlib
import struct
import sys

ROOT = Path(__file__).resolve().parent.parent
BUILD_DIR = ROOT / "build"

# Factory 384-byte EDID captured from the Dutzo G40-IP120QL (Vendor 0x0e66, Product 0x0120).
FACTORY_EDID_HEX = (
    "00ffffffffffff000e6620010000000029220104b53c2178f824b5b0503bb324"
    "0d5054a54b00d1c08180714fa9c0b300b33c8140950036d80004f1705a80b058"
    "4a0055502100001a000000fd0c3078ffff95010a202020202020000000fc0047"
    "34302d4950313230514c0a2000000010000000000000000000000000000002f9"
    "020335f123090707830100004c1004030112131f3f61760011e200ffe305c000"
    "e60607018080216d1a00000201307800007321732170c200a0a0a05550302035"
    "0055502100001a695e00a0a0a029503020340055502100001a698b00a0a03829"
    "40582c350055502100001aebf970a0d0a029503020350055502100001a000000"
    "7012790300030150f2c50104ff139f002f001f006f082800020009005e100186"
    "ff139f002f001f006f08280002000900be200206ff139f002f001f006f082800"
    "0200090076540106ff139f002f001f006f082800020009000000000000000000"
    "0000000000000000000000000000000000000000000000000000000000001290"
)

VENDOR_ID = 0x0E66
PRODUCT_ID = 0x0120

# Physical dimensions of the 40" 21:9 panel (factory EDID mistakenly reports 60x33 cm / 597x336 mm)
PANEL_WIDTH_CM = 93
PANEL_HEIGHT_CM = 39
PANEL_WIDTH_MM = 929
PANEL_HEIGHT_MM = 392

# Extra 21:9 HiDPI logical resolutions to add beyond macOS's auto-generated ladder (up to 3360x1418).
# Each entry writes the 2x framebuffer size (w*2, h*2, flag=1) into scale-resolutions.
CUSTOM_HIDPI_RESOLUTIONS = [
    (3840, 1620),  # 7680x3240 internal (max Apple Silicon HiDPI width)
    (3440, 1440),  # 6880x2880 internal
    (3360, 1418),  # 6720x2836 internal
]

# Bogus 16:9 4K CEA-861 VICs that make macOS treat 3840x2160 as native and letterbox 21:9 modes.
REMOVED_CEA_VICS = {0, 97, 118}


def checksum_byte(data: bytes | bytearray) -> int:
    return (-sum(data)) & 0xFF


def patch_edid(orig: bytes) -> bytes:
    if len(orig) != 384:
        raise ValueError(f"Expected 384-byte 3-block EDID, got {len(orig)} bytes")

    b0 = bytearray(orig[0:128])
    b1 = bytearray(orig[128:256])
    b2 = bytearray(orig[256:384])

    # Block 0: fix physical aspect ratio and remove 3840x2160@60 16:9 DTD0.
    b0[21] = PANEL_WIDTH_CM
    b0[22] = PANEL_HEIGHT_CM
    b0[54:72] = bytes([0x00, 0x00, 0x00, 0x10] + [0x00] * 14)
    b0[127] = checksum_byte(b0[:127])

    # Block 1 (CEA-861): clear native_dtds, drop bogus 16:9 4K VICs, fix DTD physical mm.
    b1_new = bytearray(128)
    b1_new[0:4] = b1[0:4]
    b1_new[3] = b1[3] & 0xF0

    src_p = 4
    dst_p = 4
    while src_p < b1[2]:
        hdr = b1[src_p]
        tag = (hdr >> 5) & 0x07
        length = hdr & 0x1F
        payload = bytearray(b1[src_p + 1 : src_p + 1 + length])
        if tag == 2:
            payload = bytearray(v for v in payload if (v & 0x7F) not in REMOVED_CEA_VICS)
            hdr = (tag << 5) | len(payload)
        b1_new[dst_p] = hdr
        b1_new[dst_p + 1 : dst_p + 1 + len(payload)] = payload
        dst_p += 1 + len(payload)
        src_p += 1 + length

    b1_new[2] = dst_p
    in_dtd = b1[2]
    out_dtd = dst_p
    while in_dtd + 18 <= 127:
        dtd = bytearray(b1[in_dtd : in_dtd + 18])
        if dtd[0] == 0 and dtd[1] == 0:
            break
        dtd[12] = PANEL_WIDTH_MM & 0xFF
        dtd[13] = PANEL_HEIGHT_MM & 0xFF
        dtd[14] = ((PANEL_WIDTH_MM >> 8) << 4) | (PANEL_HEIGHT_MM >> 8)
        b1_new[out_dtd : out_dtd + 18] = dtd
        in_dtd += 18
        out_dtd += 18
    b1_new[127] = checksum_byte(b1_new[:127])

    # Block 2 (DisplayID 1.2): keep factory 5120x2160 timings verbatim, fix 100Hz aspect ratio
    # (16:9 -> 64:27), and promote 5120x2160@120Hz to preferred timing.
    t_100 = bytearray(b2[8:28])
    t_60 = bytearray(b2[28:48])
    t_120 = bytearray(b2[48:68])
    t_75 = bytearray(b2[68:88])

    t_120[3] = 0x86  # preferred=True, aspect=64:27
    t_100[3] = 0x06  # preferred=False, aspect=64:27
    t_75[3] = 0x06
    t_60[3] = 0x06
    b2[8:88] = t_120 + t_100 + t_75 + t_60

    did_checksum_idx = 5 + b2[2]
    if did_checksum_idx != 126:
        raise ValueError(f"Unexpected DisplayID section length: {b2[2]}")
    b2[126] = checksum_byte(b2[1:126])
    b2[127] = checksum_byte(b2[:127])

    patched = bytes(b0 + b1_new + b2)
    validate_edid(patched)
    return patched


def validate_edid(edid: bytes) -> None:
    if len(edid) != 384:
        raise AssertionError(f"EDID must be 384 bytes, got {len(edid)}")
    for idx in range(3):
        blk = edid[idx * 128 : (idx + 1) * 128]
        if sum(blk) % 256 != 0:
            raise AssertionError(f"Block {idx} checksum failed")
    if sum(edid[257:383]) % 256 != 0:
        raise AssertionError("DisplayID inner checksum failed")
    if edid[21] != PANEL_WIDTH_CM or edid[22] != PANEL_HEIGHT_CM:
        raise AssertionError("Physical dimensions not updated")


def build_override_plist() -> bytes:
    scale_entries = [struct.pack(">III", w * 2, h * 2, 1) for w, h in CUSTOM_HIDPI_RESOLUTIONS]
    plist = {
        "DisplayVendorID": VENDOR_ID,
        "DisplayProductID": PRODUCT_ID,
        "scale-resolutions": scale_entries,
    }
    return plistlib.dumps(plist, fmt=plistlib.FMT_XML)


def main() -> int:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    orig = bytes.fromhex(FACTORY_EDID_HEX)
    patched = patch_edid(orig)

    patched_path = BUILD_DIR / "patched_edid.bin"
    patched_path.write_bytes(patched)

    plist_path = BUILD_DIR / f"DisplayProductID-{PRODUCT_ID:x}"
    plist_path.write_bytes(build_override_plist())

    print(f"Generated {patched_path} ({len(patched)} bytes, checksums OK)")
    print(f"Generated {plist_path} ({len(CUSTOM_HIDPI_RESOLUTIONS)} HiDPI modes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
