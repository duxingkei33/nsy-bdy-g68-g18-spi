#!/usr/bin/env bash
# 打「汇总发布包」= 固件 + U-Boot 脚本 + 全部文档，一个 zip 放 Release。
#
# 用法（在仓库根目录，CI 已经产出 out/ 的情况下）：
#   scripts/pack-release.sh 0.6.14 /path/to/out /path/to/output
#
# 需要的输入文件（缺一个就报错退出）：
#   <out>/sys-luci-v<VER>-g68.itb
#   <out>/SPI-full-luci-v<VER>-g68-32MiB.img          # 未压缩整片（32 MiB）
#   <out>/g68-emergency.cmd  <out>/boot.scr
#   <out>/g68-flash-spi.cmd  <out>/g68-flash-spi.scr
#
# 产出：
#   <output>/g68-spi-luci-v<VER>-full.zip
#   {版本}-{时间} 可在 Release 里只看 sha256 校验
#
# ⚠ 压缩版 .img.gz 不进这个 zip（Release 上单独留一份，给别人只想要压缩镜像的场景）。
set -euo pipefail

VER=${1:?用法: pack-release.sh <版本号> <out目录> <输出目录>}
OUT=${2:?缺少 out 目录}
DEST=${3:-.}
mkdir -p "$DEST"
REPO=$(cd "$(dirname "$0")/.." && pwd)

NAME="g68-spi-luci-v${VER}"
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
P="$STAGE/$NAME"
mkdir -p "$P/images" "$P/uboot-scripts" "$P/docs"

need() { [ -f "$1" ] || { echo "缺少文件: $1" >&2; exit 1; }; }

# flash-spi 脚本可能只在 device/spi-luci/boot-usb/ 里（CI 的 out/ 不一定带）
if [ ! -f "$OUT/g68-flash-spi.scr" ] || [ ! -f "$OUT/g68-flash-spi.cmd" ]; then
  for f in g68-flash-spi.scr g68-flash-spi.cmd; do
    [ -f "$OUT/$f" ] || cp "$REPO/device/spi-luci/boot-usb/$f" "$OUT/$f"
  done
fi

need "$OUT/sys-luci-v${VER}-g68.itb"
need "$OUT/SPI-full-luci-v${VER}-g68-32MiB.img"
need "$OUT/boot.scr"
need "$OUT/g68-emergency.cmd"
need "$OUT/g68-flash-spi.scr"
need "$OUT/g68-flash-spi.cmd"

# 整片镜像必须是 32 MiB，否则 sf update 0x2000000 会短写
SZ=$(stat -c%s "$OUT/SPI-full-luci-v${VER}-g68-32MiB.img")
[ "$SZ" = "33554432" ] || { echo "整片镜像大小应为 33554432，实际 $SZ" >&2; exit 1; }

cp "$OUT/sys-luci-v${VER}-g68.itb" "$P/images/"
cp "$OUT/SPI-full-luci-v${VER}-g68-32MiB.img" "$P/images/"
cp "$OUT/boot.scr" "$OUT/g68-emergency.cmd" "$OUT/g68-flash-spi.scr" "$OUT/g68-flash-spi.cmd" "$P/uboot-scripts/"
cp "$REPO/docs/UBOOT-FLASH-SPI.md" "$REPO/docs/SPI-BOOT-NOTES.md" "$REPO/docs/TECHNICAL_NOTES.md" "$P/docs/"
cp "$REPO/device/spi-luci/README.md" "$P/docs/spi-luci-README.md"
cp "$REPO/device/spi-luci/CHANGELOG.md" "$P/docs/CHANGELOG.md"
cp "$REPO/README.md" "$P/docs/repo-README.md"
cp "$REPO/docs/RELEASE-START-HERE.md" "$P/00-START-HERE.md"

# 用版本号替换 START-HERE 里的占位符
sed -i "s/{{VER}}/$VER/g" "$P/00-START-HERE.md"

( cd "$P" && find . -type f ! -name SHA256SUMS.txt -printf '%P\n' | sort \
    | while read -r f; do printf '%s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$f"; done \
    > SHA256SUMS.txt )

python3 - "$STAGE" "$NAME" "$DEST/$NAME-full.zip" <<'PY'
import os, sys, zipfile
stage, name, outp = sys.argv[1], sys.argv[2], sys.argv[3]
root = os.path.join(stage, name)
files = []
for dp, _, fns in os.walk(root):
    for fn in fns:
        files.append(os.path.join(dp, fn))
files.sort()
with zipfile.ZipFile(outp, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for f in files:
        z.write(f, os.path.join(name, os.path.relpath(f, root)))
print("zip:", outp, os.path.getsize(outp), "bytes")
PY
