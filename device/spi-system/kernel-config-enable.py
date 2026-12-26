#!/usr/bin/env python3
"""在 iStoreOS 的内核 config-6.6 里打开 initramfs 启动所需选项（幂等）。

背景：
  - iStoreOS 的 target/linux/rockchip/armv8/config-6.6 里写死了
    `# CONFIG_BLK_DEV_INITRD is not set`（它本身不用 initramfs），必须打开；
  - generic/config-6.6 里 `# CONFIG_DEVTMPFS is not set`（OpenWrt 用 mdev 的静态
    /dev），initramfs 需要 devtmpfs 才有 /dev/console；
  - VFAT/EXFAT/NLS 在 iStoreOS 配置里没有显式 =y，默认会编成模块（=m），
    而最小系统里不带任何模块 → 必须强制 =y 才能挂 U 盘。

用法: kernel-config-enable.py <istoreos 源码根目录>
"""
import re
import sys
from pathlib import Path

ENABLE = [
    "BLK_DEV_INITRD",
    "RD_GZIP",
    "RD_LZ4",
    "DEVTMPFS",
    "DEVTMPFS_MOUNT",
    "FAT_FS",
    "MSDOS_FS",
    "VFAT_FS",
    "FAT_DEFAULT_UTF8",
    "EXFAT_FS",
    "NLS_CODEPAGE_437",
    "NLS_UTF8",
    # 板载 RTL8367S 交换芯片的驱动 —— 必须**内建 =y**，不能是 =m：
    # 最小系统里没有任何 .ko，5 个物理网口全挂在交换芯片后面，没有驱动时
    # 交换芯片停在出厂状态，CPU 口(eth0) 一个包也收不到（v0.5 上板 RX=0 就是这个）。
    # 符号定义见 iStoreOS target/linux/generic/hack-6.6/700-swconfig_switch_drivers.patch：
    #   SWCONFIG(框架) / RTL8366_SMI(MDIO 访问) / RTL8367B_PHY(芯片驱动，select SWCONFIG)
    "SWCONFIG",
    "RTL8366_SMI",
    "RTL8367B_PHY",
    # NVMe-USB 硬盘盒 / UAS 读卡器：不开就只能回落 BOT，装系统慢一大截
    "USB_UAS",
    # SPI NOR 的 mtd 分区（安装器从 SPI 的 FIT 里取内核）已由 iStoreOS 的
    # target/linux/rockchip/armv8/config-6.6 打开（MTD/MTD_BLOCK/MTD_OF_PARTS/
    # MTD_SPI_NOR/SPI_ROCKCHIP_SFC 都是 =y），这里不重复声明，免得引入未知符号。
]
# 字符串型符号：kconfig 里没有默认值，不开这一行会在 syncconfig 阶段弹 (NEW) 提示导致构建失败
STRING_ENABLE = {
    "EXFAT_DEFAULT_IOCHARSET": "utf8",
}
# 这些 RD_* 在 BLK_DEV_INITRD 打开后会变成可见符号，显式关掉以免 oldconfig 交互卡住
DISABLE = ["RD_BZIP2", "RD_LZMA", "RD_XZ", "RD_LZO", "RD_ZSTD"]


def main():
    if len(sys.argv) != 2:
        sys.exit("用法: kernel-config-enable.py <istoreos 源码根目录>")
    root = Path(sys.argv[1])
    generic = root / "target/linux/generic/config-6.6"
    target = root / "target/linux/rockchip/armv8/config-6.6"
    for p in (generic, target):
        if not p.is_file():
            sys.exit(f"找不到内核配置文件: {p}")

    symbols = set(ENABLE) | set(DISABLE) | set(STRING_ENABLE)
    strip_re = re.compile(r"^(?:# )?(CONFIG_[A-Za-z0-9_]+)(?: is not set|=[ym]|=\".*\")?\s*$")

    # 1) 两个文件里都清掉同名符号的既有定义（=y/=m/# is not set），避免合并冲突
    for p in (generic, target):
        out = []
        removed = []
        for line in p.read_text(encoding="utf-8").splitlines():
            m = strip_re.match(line)
            if m and m.group(1).startswith("CONFIG_"):
                sym = m.group(1)[len("CONFIG_"):]
                if sym in symbols:
                    removed.append(line)
                    continue
            out.append(line)
        p.write_text("\n".join(out) + "\n", encoding="utf-8")
        if removed:
            print(f"[kernel-config] {p.name}: 移除 {len(removed)} 条旧定义")

    # 2) 在 target 级 config-6.6 末尾追加显式值（subtarget 配置覆盖 generic）
    lines = ["", "# --- SPI 兜底最小系统（initramfs）所需内核选项 (device/spi-system) ---"]
    for sym in ENABLE:
        lines.append(f"CONFIG_{sym}=y")
    for sym, val in STRING_ENABLE.items():
        lines.append(f'CONFIG_{sym}="{val}"')
    for sym in DISABLE:
        lines.append(f"# CONFIG_{sym} is not set")
    with target.open("a", encoding="utf-8") as fd:
        fd.write("\n".join(lines) + "\n")
    print(f"[kernel-config] 已追加: {', '.join(ENABLE)}")
    print(f"[kernel-config] 已追加字符串: {STRING_ENABLE}")
    print(f"[kernel-config] 已关闭: {', '.join(DISABLE)}")


if __name__ == "__main__":
    main()
