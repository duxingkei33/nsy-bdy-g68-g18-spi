#!/usr/bin/env bash
# =============================================================================
#  合并：把 sys.itb 写到 U-Boot SPI.img 的 0x200000 偏移，得到整机 32MiB 镜像
#  布局: 0x0-0x8000 空 / 0x8000 SPL / 0x60000 U-Boot FIT / 0x200000 系统 ITB / 其余 0xFF
#
#  用法: pack-full.sh <SPI.img> <sys.itb> <输出 img>
# =============================================================================
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
ub=${1:?SPI.img}
itb=${2:?sys.itb}
out=${3:?output img}

die() { echo "[pack-full][FATAL] $*" >&2; exit 1; }
[ -s "$ub" ] || die "缺少 $ub"
[ -s "$itb" ] || die "缺少 $itb"
[ "$(stat -c%s "$ub")" -eq 33554432 ] || die "SPI.img 不是 32MiB: $(stat -c%s "$ub")"

SZ=$(stat -c%s "$itb")
[ "$SZ" -le $((0x1000000)) ] || die "sys.itb ${SZ} 超过 0x1000000 读取窗口"

cp -f "$ub" "$out"
# 0x200000 = 4096 * 512
dd if="$itb" of="$out" bs=4096 seek=512 conv=notrunc status=none
[ "$(stat -c%s "$out")" -eq 33554432 ] || die "合并后大小异常"

python3 "$here/verify-full.py" "$out" "$SZ"
echo "[pack-full] OK: $out"
sha256sum "$out"
