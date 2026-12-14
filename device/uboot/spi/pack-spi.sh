#!/bin/sh
# 方案 B · SPI 引导镜像打包（32 MiB，尾部 0xff 填充，binman 产物覆盖偏移 0）
# 用法: sh device/uboot/spi/pack-spi.sh <binman-u-boot-rockchip.bin> <out.img> [variant]
#
# 输入必须是 U-Boot binman 产物 u-boot-rockchip.bin（SPL/TPL/u-boot.itb 已按
# Rockchip SPI NOR 布局合并）。本脚本只写普通文件，绝不接触任何块设备节点。
set -eu
IN=${1:?用法: pack-spi.sh <binman-u-boot-rockchip.bin> <输出img> [variant]}
OUT=${2:?用法: pack-spi.sh <binman-u-boot-rockchip.bin> <输出img> [variant]}
VARIANT=${3:-hybrid-full}

[ -s "$IN" ] || { echo "binman 产物不存在或为空: $IN" >&2; exit 1; }

SPI_SIZE=33554432                 # 32 MiB = 32 * 1024 * 1024 字节
IN_SIZE=$(wc -c < "$IN" | tr -d '[:space:]')
[ "$IN_SIZE" -le "$SPI_SIZE" ] || {
	echo "binman 产物超过 32 MiB ($IN_SIZE > $SPI_SIZE)，拒绝打包" >&2
	exit 1
}

# 先以 0xff 铺满整片 SPI NOR（擦除态），再把 binman 产物按原始偏移覆盖写入。
# 注意：conv=notrunc 不可去掉，否则会把后面的 0xff 截断、镜像不足 32 MiB。
dd if=/dev/zero bs=1M count=32 2>/dev/null | tr '\000' '\377' > "$OUT"
dd if="$IN" of="$OUT" bs=4096 conv=notrunc status=none

OUT_SIZE=$(wc -c < "$OUT" | tr -d '[:space:]')
[ "$OUT_SIZE" = "$SPI_SIZE" ] || {
	echo "打包结果大小错误: $OUT_SIZE（应为 $SPI_SIZE）" >&2
	exit 1
}

echo "variant=$VARIANT in=$IN_SIZE output=$OUT_SIZE"
sha256sum "$OUT"
