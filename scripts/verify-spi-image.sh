#!/bin/sh
# SPI 引导镜像产物级校验（不接触块设备，只读普通文件）
# 用法: sh scripts/verify-spi-image.sh <spi-boot-*.img> [variant]
#
# 校验项：
#   1) 文件大小必须精确 32 MiB（33554432 字节）
#   2) 尾部为 0xff 擦除态（末 64 KiB 全 0xff）
#   3) 起始处非 0xff（SPL 存在，BootROM 有可读引导代码）
#   4) 报告 U-Boot 版本串
#   5) 报告 bootstd/bootflow 能力：当前 2024.10 基线若未启用，只 INFO 不强判；
#      一旦产物含 bootflow，则按方案 B 目标态强判 boot_targets 关键介质。
set -eu
IMG=${1:?用法: verify-spi-image.sh <spi-boot-*.img> [variant]}
VARIANT=${2:-hybrid-full}
SPI_SIZE=33554432

FAIL=0
ok()   { printf '  [OK]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL+1)); }
info() { printf '  [INFO] %s\n' "$*"; }

echo "== [spi] 镜像产物校验: $IMG (variant=$VARIANT) =="
[ -f "$IMG" ] || { bad "镜像文件不存在"; exit 1; }

SZ=$(wc -c < "$IMG" | tr -d '[:space:]')
[ "$SZ" = "$SPI_SIZE" ] && ok "大小精确 32 MiB ($SZ 字节)" \
	|| bad "大小错误: $SZ（应为 $SPI_SIZE）"

python3 - "$IMG" <<'PY' || bad "二进制结构检查异常"
import sys
p = sys.argv[1]
d = open(p, 'rb').read()
S = 1024 * 1024 * 32
if len(d) != S:
    print('  [FAIL] 二进制长度与 32 MiB 不符: %d' % len(d)); sys.exit(1)
tail = d[-65536:]
if all(b == 0xff for b in tail):
    print('  [OK]   尾部 64 KiB 为 0xff 擦除态')
else:
    print('  [FAIL] 尾部 64 KiB 不是 0xff（padding 被覆盖）'); sys.exit(1)
if d[0:4] == b'\xff\xff\xff\xff':
    print('  [FAIL] 起始 4 字节为 0xff，SPL 缺失'); sys.exit(1)
print('  [OK]   起始处非 0xff（SPL 存在）')
ver = b''
for tok in (b'U-Boot 20', b'U-Boot SPL 20'):
    i = d.find(tok)
    if i >= 0:
        ver = d[i:i+40].split(b'\x00')[0]
        break
print('  [INFO] 版本串: %s' % (ver.decode('ascii', 'replace') if ver else '未检出'))
for k in (b'bootflow', b'bootstd', b'boot_targets', b'usb nvme mmc0', b'download key pressed'):
    print('  [INFO] 字符串 %-24s %s' % (k.decode(), '存在' if k in d else '缺失'))
PY

# bootstd 能力判定（版本感知，与 verify-uboot.sh 一致）：
# 只有产物真的出现 bootflow/bootstd 才按目标态强判，避免 2024.10 基线误报阻断。
if grep -aqE 'bootflow|bootstd' "$IMG"; then
	ok "产物含 bootstd/bootflow：按方案 B 目标态强判"
	for s in 'bootflow' 'usb nvme mmc0' 'download key pressed'; do
		grep -aqF "$s" "$IMG" && ok "目标态字符串: $s" || bad "目标态字符串缺失: $s"
	done
else
	info "产物未含 bootstd/bootflow（当前 2024.10 基线）：仅能引导 eMMC，NVMe/USB 引导待 U-Boot 迁移后重打包"
fi

[ "$FAIL" -eq 0 ] || { echo "SPI 镜像校验失败: $FAIL 项" >&2; exit 1; }
echo "[OK] SPI 镜像产物校验通过"
