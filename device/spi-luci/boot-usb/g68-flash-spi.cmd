# G68 Plus —— 在 U-Boot 里自动把整片 32 MiB img 刷进 SPI NOR（零 PC、不用 RKDevTool）
#
# 用法（看 docs/UBOOT-FLASH-SPI.md「方案 B」）：
#   1) 把本文件打成 boot.scr（名字必须是 boot.scr，bootflow 只认这个名）：
#        mkimage -A arm64 -O linux -T script -C none -n g68flash -d g68-flash-spi.cmd boot.scr
#      （Release 里已给打好的 g68-flash-spi.scr，直接改名成 boot.scr 用）
#   2) U 盘根目录放一个**未压缩**的整片镜像，文件名必须叫 g68-flash-spi.img
#        gzip -dc SPI-full-luci-v0.6.14-g68-32MiB.img.gz > g68-flash-spi.img   # 必须 33554432 字节
#   3) 插上这个 U 盘上电 → bootflow 找到 boot.scr → 自动刷 + 回读校验 → 串口看 G68-FLASH: OK
#   4) 看完结果自己敲 reset（脚本不会自动重启，免得你没看到结果）
#
# ⚠ 插着这根 U 盘每次上电都会刷一遍（内容相同的话 sf update 会全部跳过）。
# ⚠ 镜像必须是未压缩的 .img；.gz 直接刷会写进压缩数据 → 砖。

echo G68-FLASH: 用 U 盘 g68-flash-spi.img 刷 SPI NOR（32 MiB，整片）
usb start
if fatload usb 0:1 0x10000000 g68-flash-spi.img; then
    echo G68-FLASH: fatload OK（FAT 分区）
else
    if ext4load usb 0:1 0x10000000 g68-flash-spi.img; then
        echo G68-FLASH: ext4load OK（ext4 分区）
    else
        echo G68-FLASH: 读不到 g68-flash-spi.img（要在 U 盘根目录，且是未压缩的 32 MiB img）
        exit 1
    fi
fi

sf probe
if sf update 0x10000000 0x0 0x2000000; then
    echo G68-FLASH: 写入完成，开始回读校验
else
    echo G68-FLASH: sf update 失败！别断电，重来一次或走 MaskROM
    exit 1
fi

sf read 0x12000000 0x0 0x2000000
if cmp.b 0x10000000 0x12000000 0x2000000; then
    echo G68-FLASH: OK 已刷入 SPI 并回读校验通过 —— 敲 reset 重启生效
else
    echo G68-FLASH: 校验失败（写坏了）！不要 reset 去试，重刷一次；不行就走 MaskROM
fi
