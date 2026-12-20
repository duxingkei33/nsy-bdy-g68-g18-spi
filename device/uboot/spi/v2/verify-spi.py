#!/usr/bin/env python3
"""Check the RK356x v2 layout and its actual embedded firmware hashes."""
import hashlib
import struct
import sys
from pathlib import Path

CAP = 32 << 20
IDB = 0x8000
FIT = 0x60000

def require(condition, message):
    if not condition:
        raise ValueError(message)

def u32(d, off):
    return struct.unpack_from(">I", d, off)[0]

def dt_nodes(blob, base, limit):
    require(base + 40 <= limit, "FIT header missing")
    magic, size, st, strings, _, _, _, _, strings_len, st_len = struct.unpack_from(
        ">10I", blob, base
    )
    require(magic == 0xD00DFEED and 40 <= size <= limit - base, "wrong FIT offset/header")
    require(st + st_len <= size and strings + strings_len <= size, "FIT table exceeds header")
    data = blob[base:base + size]
    p, path, nodes = st, [], {}
    while p + 4 <= st + st_len:
        token = u32(data, p)
        p += 4
        if token == 1:
            end = data.index(0, p, st + st_len)
            path.append(data[p:end].decode("ascii"))
            nodes["/".join(path)] = {}
            p = (end + 4) & ~3
        elif token == 2:
            path.pop()
        elif token == 3:
            length, off = struct.unpack_from(">II", data, p)
            key_end = data.index(0, strings + off, strings + strings_len)
            key = data[strings + off:key_end].decode("ascii")
            p += 8
            require(p + length <= st + st_len, "FIT property outside structure")
            nodes["/".join(path)][key] = data[p:p + length]
            p = (p + length + 3) & ~3
        elif token == 4:
            continue
        elif token == 9:
            require(not path, "incomplete FIT tree")
            return nodes, size
        else:
            raise ValueError("invalid FIT node")
    raise ValueError("missing FIT end token")

def spl_dtb(raw):
    """Find the SPL DTB embedded between the RKNS header and the FIT."""
    for off in range(IDB, FIT, 4):
        if raw[off:off + 4] != b"\xd0\x0d\xfe\xed":
            continue
        try:
            nodes, _ = dt_nodes(raw, off, FIT)
        except (ValueError, IndexError, KeyError, struct.error):
            continue
        if "/chosen" in nodes:
            return nodes
    raise ValueError("SPL DTB not found between 0x8000 and FIT")

def verified(raw):
    require(FIT + 40 <= len(raw) <= CAP, "invalid SPI payload size")
    require(raw[:IDB] == b"\xff" * IDB, "RK356x leading gap must be erased; reject eMMC layout")

    # SPL boot source: DT pinning is only honoured when the SPI flash node is
    # DM-bindable.  U-Boot 2024.10's jedec_spi_nor driver matches
    # "jedec,spi-nor"; a legacy-only "spi-nor" makes spl_node_to_boot_device()
    # fail and SPL falls back to BOOT_DEVICE_MMC1 (loads old proper from eMMC).
    spl = spl_dtb(raw)
    chosen = spl.get("/chosen", {})
    require(chosen.get("u-boot,spl-boot-order", b"").split(b"\0")[0] ==
            b"/spi@fe300000/flash@0", "SPL boot order is not SPI-only")
    require(spl.get("/spi@fe300000", {}).get("status", b"").split(b"\0")[0] ==
            b"okay", "SPL DTB sfc node must be okay")
    compat = spl.get("/spi@fe300000/flash@0", {}).get("compatible", b"").split(b"\0")
    require(b"jedec,spi-nor" in compat,
            "SPL DTB flash@0 missing jedec,spi-nor (DM bind -> BOOT_DEVICE_SPI)")
    require(b"spi-nor" in compat, "SPL DTB flash@0 missing legacy spi-nor")
    # RK3568 CRU sclk_sfc has NO divider; mux parents are 24/50/75/100/125/150
    # MHz. Requests below 24 MHz (e.g. 20 MHz) return -ENOENT and SFC probe
    # aborts, so SPL falls back to MMC1 (TTL: "set_freq=20000000Hz fail, err=-2").
    # 25 MHz is accepted but rounds down to 24 MHz; the DT pins 24 MHz explicitly.
    freq = spl.get("/spi@fe300000/flash@0", {}).get("spi-max-frequency", b"")
    require(len(freq) >= 4, "SPL DTB flash@0 missing spi-max-frequency")
    sfc_hz = u32(freq, 0)
    require(sfc_hz in (24000000, 50000000, 75000000, 100000000, 125000000, 150000000),
            "SPL DTB spi-max-frequency %d Hz must be an explicit RK3568 SFC rate >=24MHz (25MHz rounds to 24MHz; <24MHz fails)" % sfc_hz)

    h = raw[IDB:IDB + 2048]
    require(h[:4] == b"RKNS", "no RK356x RKNS header at 0x8000")
    meta, flag = struct.unpack_from("<II", h, 8)
    require((meta, flag & 0xF) == (0x20000 | 384, 1), "unexpected RKNS format")
    require(hashlib.sha256(h[:1536]).digest() == h[1536:1568], "RKNS header hash mismatch")
    start = IDB + 2048
    for entry in (0x78, 0x78 + 88):
        word = int.from_bytes(h[entry:entry + 4], "little")
        off, size = IDB + (word & 65535) * 512, (word >> 16) * 512
        require(size and start <= off and off + size <= FIT, "RKNS entry outside boot area")
        require(hashlib.sha256(raw[off:off + size]).digest() == h[entry + 24:entry + 56],
                "RKNS boot component hash mismatch")
        start = off + size
    nodes, hdr_size = dt_nodes(raw, FIT, len(raw))
    images = {n: v for n, v in nodes.items() if n.startswith("/images/") and n.count("/") == 2}
    require({"/images/u-boot", "/images/atf-1", "/images/fdt-1"} <= images.keys(),
            "expected U-Boot, TF-A and board DT in FIT")
    proper = None
    for n, v in images.items():
        require("data-size" in v and ("data-offset" in v or "data-position" in v),
                "expected external FIT data: " + n)
        length = u32(v["data-size"], 0)
        pos = FIT + (u32(v["data-position"], 0) if "data-position" in v else
                     ((hdr_size + 3) & ~3) + u32(v["data-offset"], 0))
        require(length and FIT + hdr_size <= pos and pos + length <= len(raw),
                "FIT data outside payload: " + n)
        data = raw[pos:pos + length]
        require(any(p.get("algo") == b"sha256\x00" and p.get("value") == hashlib.sha256(data).digest()
                    for path, p in nodes.items() if path.startswith(n + "/hash")),
                "FIT SHA-256 missing or wrong: " + n)
        if n == "/images/u-boot":
            proper = data
    require(proper is not None, "U-Boot not found")
    for needle in (b"bootcmd=setenv boot_targets usb mmc0 nvme dhcp;",
                   b"bootflow scan -lbG ${target};", b"SPI-BOOT scan",
                   b"SPI-FB NVMe fnOS fallback", b"download key pressed"):
        require(needle in proper, "missing expected U-Boot content: " + repr(needle))
    require(b"if run scan_try; then exit 0" not in proper, "old early-exit logic")

def main():
    if len(sys.argv) not in (2, 3):
        sys.exit("usage: verify-spi.py INPUT [CREATE_NEW_PADDED_CANDIDATE]")
    raw = Path(sys.argv[1]).read_bytes()
    try:
        verified(raw)
    except (ValueError, IndexError, KeyError, struct.error) as err:
        sys.exit(f"REJECTED: {err}")
    if len(sys.argv) == 3:
        with Path(sys.argv[2]).open("xb") as fd:
            fd.write(raw)
            fd.write(b"\xff" * (CAP - len(raw)))
    print("SPI-v2 static layout and boot component hashes verified; hardware untested")

if __name__ == "__main__":
    main()
