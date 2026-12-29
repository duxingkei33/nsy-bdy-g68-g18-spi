#!/usr/bin/env python3
"""校验合并后的整机 32MiB SPI 镜像布局与引导锚点。

用法: verify-full.py <SPI-full.img> [sys_itb_size]
"""
import struct
import sys
from pathlib import Path

SIZE = 33554432          # 32 MiB
SPL_OFF = 0x8000
UBOOT_FIT_OFF = 0x60000
SYS_OFF = 0x200000
SYS_WINDOW = 0x1000000   # bootcmd 里 sf read 的长度
FIT_MAGIC = 0xD00DFEED


def main():
    if len(sys.argv) not in (2, 3):
        sys.exit("用法: verify-full.py <SPI-full.img> [sys_itb_size]")
    p = Path(sys.argv[1])
    raw = p.read_bytes()
    if len(raw) != SIZE:
        sys.exit(f"REJECTED: 大小 {len(raw)} != {SIZE}")
    if raw[SPL_OFF:SPL_OFF + 4] != b"RKNS":
        sys.exit("REJECTED: 0x8000 不是 RKNS（SPL 缺席）")
    if struct.unpack(">I", raw[UBOOT_FIT_OFF:UBOOT_FIT_OFF + 4])[0] != FIT_MAGIC:
        sys.exit("REJECTED: 0x60000 不是 FIT")
    if struct.unpack(">I", raw[SYS_OFF:SYS_OFF + 4])[0] != FIT_MAGIC:
        sys.exit("REJECTED: 0x200000 不是 FIT（系统 ITB 没写进去）")

    # U-Boot proper 里的引导锚点：SPI 兜底必须在（且扫描链不变量仍在）
    proper = raw[UBOOT_FIT_OFF:SYS_OFF]
    for needle in (b"SPI-FB SPI system fallback",
                   b"sf read 0x10000000 0x200000 0x1000000",
                   b"setenv boot_targets usb mmc0 nvme dhcp",
                   b"SPI-FB NVMe fnOS fallback"):
        if needle not in proper:
            sys.exit(f"REJECTED: U-Boot proper 缺锚点 {needle!r}")

    if len(sys.argv) == 3:
        sz = int(sys.argv[2], 0)
        if SYS_OFF + sz > SYS_OFF + SYS_WINDOW:
            sys.exit("REJECTED: 系统 ITB 超出读取窗口")
        # ITB 之后的区域（直到读窗口末尾）应为擦除态 0xFF
        tail = raw[SYS_OFF + sz:SYS_OFF + SYS_WINDOW]
        if tail and set(tail) != {0xFF}:
            sys.exit("REJECTED: 系统 ITB 之后存在非 0xFF 残留")

    print(f"PASS: 32MiB 布局 0x8000 RKNS / 0x60000 U-Boot FIT / 0x200000 系统 FIT；"
          f"SPI 兜底锚点在 proper 内")


if __name__ == "__main__":
    main()
