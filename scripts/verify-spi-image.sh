#!/bin/sh
# SPI 引导镜像产物级校验（不接触块设备，只读普通文件）
# 用法: sh scripts/verify-spi-image.sh <SPI.img> [variant]
#
# 校验项：
#   1) 文件大小必须精确 32 MiB（33554432 字节）
#   2) 尾部为 0xff 擦除态（末 64 KiB 全 0xff）
#   3) 前 32 KiB 为 0xff 擦除态，0x8000 处存在 RKNS SPL 头（RK356x SPI 布局）
#   4) 报告 U-Boot 版本串
#   5) 强制 bootstd/bootflow 能力：本轮目标镜像必须含 bootflow；
#      同时强判 USB→eMMC→NVMe 的 boot_targets 顺序与长按进 MaskROM 字符串。
#   6) 强制双系统引导能力：OpenWrt/iStoreOS（MBR + boot.scr + kernel.img + bootm）
#      与飞牛 fnOS PE（GPT + ext4 BOOT 分区 + boot.scr + vmlinuz-* + booti）共用
#      同一 bootstd 链；方案 B 不预置 kernelfile，由 U-Boot ext4 驱动跟随 vmlinuz 符号链接。
set -eu
IMG=${1:?用法: verify-spi-image.sh <SPI.img> [variant]}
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
# RK356x SPI 布局：前 32 KiB 必须是擦除态，SPL/RKNS 从 0x8000 开始。
if d[:0x8000] == b'\xff' * 0x8000:
    print('  [OK]   前 32 KiB 为擦除态（RK356x SPI 布局）')
else:
    print('  [FAIL] 前 32 KiB 非 0xff（不是 SPI NOR 布局）'); sys.exit(1)
if d[0x8000:0x8004] == b'RKNS':
    print('  [OK]   0x8000 处存在 RKNS SPL 头')
else:
    print('  [FAIL] 0x8000 处无 RKNS SPL 头'); sys.exit(1)
ver = b''
for tok in (b'U-Boot 20', b'U-Boot SPL 20'):
    i = d.find(tok)
    if i >= 0:
        ver = d[i:i+40].split(b'\x00')[0]
        break
print('  [INFO] 版本串: %s' % (ver.decode('ascii', 'replace') if ver else '未检出'))
for k in (b'bootflow', b'bootstd', b'boot_targets', b'usb mmc0 nvme', b'download key pressed',
          b'jedec,spi-nor', b'SPI-BOOT scan', b'bootflow scan -lbG',
          b'SPI-FB NVMe fnOS fallback', b'part uuid', b'ext4load', b'nvme_bootdev'):
    print('  [INFO] 字符串 %-28s %s' % (k.decode(), '存在' if k in d else '缺失'))
PY

# bootstd 能力判定：目标态是 v2 bootcmd（按 target 逐个 bootflow scan -lbG）。
if grep -aqE 'bootflow|bootstd' "$IMG"; then
	ok "产物含 bootstd/bootflow：按 v2 目标态强判"
	for s in 'bootflow' 'usb mmc0 nvme' 'download key pressed' 'jedec,spi-nor'; do
		grep -aqF "$s" "$IMG" && ok "目标态字符串: $s" || bad "目标态字符串缺失: $s"
	done
	# 双系统能力：缺任一即不能同时引导软路由固件与飞牛 PE，阻断发布。
	for s in 'load binary file from a filesystem' \
	         'part uuid' 'ext4load' 'fdt apply' 'nvme_bootdev'; do
		grep -aqF "$s" "$IMG" && ok "双系统能力: $s" || bad "双系统能力缺失: $s"
	done
	# v2 bootcmd：显式 target 循环 + SPI 日志锚点 + NVMe 兜底 source boot.scr。
	for s in 'SPI-BOOT scan' 'bootflow scan -lbG' 'pci enum' 'nvme scan' \
	         'SPI-FB NVMe fnOS fallback' 'test -e nvme 0:${p} ${d}vmlinuz' \
	         'source ${scriptaddr}'; do
		grep -aqF "$s" "$IMG" && ok "v2 bootcmd 锚点: $s" || bad "v2 bootcmd 锚点缺失: $s"
	done
else
	bad "产物未含 bootstd/bootflow：不满足 SPI 引导 NVMe/USB 的目标态"
fi

[ "$FAIL" -eq 0 ] || { echo "SPI 镜像校验失败: $FAIL 项" >&2; exit 1; }
echo "[OK] SPI 镜像产物校验通过"
