# G68 Plus 应急系统入口 —— U 盘 boot.scr（零编译，不改 U-Boot）
#
# 用法：
#   1) 把这个文件用 mkimage 打成 boot.scr：
#        mkimage -A arm64 -O linux -T script -C none -n g68rescue \
#                -d g68-emergency.cmd boot.scr
#   2) 把 boot.scr 放到 U 盘**根目录**（U 盘要有分区表 + FAT/ext4 分区，不是整盘裸格式化）
#   3) 插上这个 U 盘上电 → U-Boot 的 bootflow 先扫 usb，找到 boot.scr 就执行下面这串
#      → 直接进 SPI 0x200000 的应急系统（LuCI）
#   4) 拔掉 U 盘上电 → 恢复正常启动（usb → mmc0 → nvme → dhcp → SPI 兜底）
#
# 为什么这样可行：SPI 里的 bootcmd 第一件事就是 `bootflow scan -lbG usb`，
# 而 CONFIG_BOOTMETH_SCRIPT=y，bootflow 会在 U 盘根目录找 boot.scr / boot.scr.uimg 并 source 它。
# 失败了也会照常返回，继续扫 eMMC / NVMe —— 不影响正常启动。
# 为什么不用「空 txt 文件」：bootflow 只认 boot.scr/extlinux.conf/EFI 这些规范引导文件，
# 不认任意文件名；要认就得改 bootcmd → 重编 U-Boot。

echo G68-EMERGENCY: USB boot.scr → SPI 应急系统（0x200000）

# SPI 里的应急系统就是 SPI 0x60000 的 FIT？不是 —— 0x60000 是 U-Boot proper，
# 应急系统在 0x200000（见 device/spi-luci/README.md 的 SPI 布局）
if sf probe; then
    if sf read 0x10000000 0x200000 0x1000000; then
        bootm 0x10000000
    fi
fi

echo G68-EMERGENCY: 从 SPI 读应急系统失败，交回 bootflow 继续扫别的介质
