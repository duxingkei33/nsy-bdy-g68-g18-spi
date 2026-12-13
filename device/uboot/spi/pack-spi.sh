#!/bin/sh
# 方案 B · SPI 镜像打包模板（32 MiB，尾部 0xff）
# 用法: sh device/uboot/spi/pack-spi.sh <binman-u-boot-rockchip.bin> <out.img>
#
# 只写普通文件，不接触任何真实块设备节点；
# 写盘由刷机流程单独完成，避免打包脚本误写设备。
set -eu
IN=${1:?用法: pack-spi.sh <binman产物> <输出img>}
OUT=${2:?用法: pack-spi.sh <binman产物> <输出img>}
[ -s "$IN" ] || { echo "binman 产物不存在或为空: $IN" >&2; exit 1; }

# 先用 0xff 铺满整片 32MiB（SPI NOR 擦除态），再把 binman 产物按原始偏移覆盖写入。
dd if=/dev/zero bs=1M count=32 2>/dev/null | tr '\000' '\377' > "$OUT"
dd if="$IN" of="$OUT" bs=4096 conv=notrunc status=none
sha256sum "$OUT"
