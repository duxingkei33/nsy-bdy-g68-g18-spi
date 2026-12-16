#!/bin/sh
# SPI 引导镜像产物级校验（不接触块设备，只读普通文件）
# 用法: sh scripts/verify-spi-image.sh <SPI.img> [variant]
#
# 校验项：
#   1) 文件大小必须精确 32 MiB（33554432 字节）
#   2) 尾部为 0xff 擦除态（末 64 KiB 全 0xff）
#   3) 起始处非 0xff（SPL 存在，BootROM 有可读引导代码）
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
for k in (b'bootflow', b'bootstd', b'boot_targets', b'usb mmc0 nvme', b'download key pressed',
          b'boot_scan3', b'SPI-BOOT retry', b'part uuid', b'ext4load', b'nvme_bootdev'):
    print('  [INFO] 字符串 %-24s %s' % (k.decode(), '存在' if k in d else '缺失'))
PY

# bootstd 能力判定：本轮 SPI 镜像就是要重建为方案 B 目标态，缺 bootflow 直接失败。
if grep -aqE 'bootflow|bootstd' "$IMG"; then
	ok "产物含 bootstd/bootflow：按方案 B 目标态强判"
	for s in 'bootflow' 'usb mmc0 nvme' 'download key pressed'; do
		grep -aqF "$s" "$IMG" && ok "目标态字符串: $s" || bad "目标态字符串缺失: $s"
	done
	# 双系统能力：缺任一即不能同时引导软路由固件与飞牛 PE，阻断发布。
	# 方案 B：不预置 kernelfile（由 ext4 symlink 跟随解析 vmlinuz）；不再强判 kernelfile 字符串
	# （旧产物中它只来自 bootcmd 的 setenv，现已移除），也不再强判具体内核版本串。
	for s in 'load binary file from a filesystem' \
	         'part uuid' 'ext4load' 'fdt apply' 'nvme_bootdev'; do
		grep -aqF "$s" "$IMG" && ok "双系统能力: $s" || bad "双系统能力缺失: $s"
	done
	# 有限重扫：3 轮上限、成功即停、第 3 轮失败才兜底。
	for s in 'boot_scan3' 'scan_try' 'SPI-BOOT retry' 'bootflow scan -lb' 'sleep $n' 'pci enum'; do
		grep -aqF "$s" "$IMG" && ok "有限重扫: $s" || bad "有限重扫缺失: $s"
	done
	# NVMe 兜底链：3 轮全失败才触发，主链扫描/启动顺序、MaskROM 全部不变。
	for s in 'fb_boot' 'try_bootscr_boot' 'SPI-FB'; do
		grep -aqF "$s" "$IMG" && ok "NVMe 兜底链: $s" || bad "NVMe 兜底链缺失: $s"
	done
else
	bad "产物未含 bootstd/bootflow：不满足 SPI 引导 NVMe/USB 的目标态"
fi

[ "$FAIL" -eq 0 ] || { echo "SPI 镜像校验失败: $FAIL 项" >&2; exit 1; }
echo "[OK] SPI 镜像产物校验通过"
