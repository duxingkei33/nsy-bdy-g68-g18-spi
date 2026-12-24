#!/usr/bin/env python3
"""校验 sys.itb：必须是 U-Boot `bootm` 能直接吃下的 FIT（kernel + fdt + ramdisk）。

用法: verify-sys.py <sys.itb>
"""
import struct
import subprocess
import sys
from pathlib import Path

FIT_MAGIC = 0xD00DFEED
READ_WINDOW = 0x1000000  # U-Boot bootcmd: sf read 0x10000000 0x200000 0x1000000


def main():
    if len(sys.argv) != 2:
        sys.exit("用法: verify-sys.py <sys.itb>")
    p = Path(sys.argv[1])
    if not p.is_file():
        sys.exit(f"REJECTED: 找不到 {p}")
    raw = p.read_bytes()
    if len(raw) < 64:
        sys.exit("REJECTED: 文件太小")
    if struct.unpack(">I", raw[:4])[0] != FIT_MAGIC:
        sys.exit("REJECTED: 开头不是 FIT magic 0xd00dfeed")
    if len(raw) > READ_WINDOW:
        sys.exit(f"REJECTED: {len(raw)} 字节超过 U-Boot 读取窗口 {READ_WINDOW}")

    out = subprocess.run(["mkimage", "-l", str(p)], capture_output=True, text=True)
    if out.returncode != 0:
        sys.exit(f"REJECTED: mkimage -l 失败: {out.stderr.strip()}")
    txt = out.stdout
    need = {
        "kernel": "Kernel Image" in txt and "Architecture: AArch64" in txt,
        "fdt": "Flat Device Tree" in txt,
        "ramdisk": "RAMDisk Image" in txt,
        "config": ("Init Ramdisk:" in txt or "Ramdisk:" in txt) and "Kernel:" in txt,
    }
    missing = [k for k, ok in need.items() if not ok]
    if missing:
        print(txt)
        sys.exit("REJECTED: FIT 缺分量: " + ", ".join(missing))

    print(f"PASS: sys.itb {len(raw)} 字节 ({len(raw)/1048576:.2f} MiB), "
          f"kernel arm64 + fdt + ramdisk 齐全, 在 U-Boot 读取窗口内")


if __name__ == "__main__":
    main()
