#!/bin/sh
# =============================================================================
#  U-Boot 自检（方案 B）：按键链 + 引导链 + SPI 打包 + 固件守卫不退化
#
#  用法:
#    sh scripts/verify-uboot.sh --repo
#    sh scripts/verify-uboot.sh <iStoreOS源码根>            # 应用后
#    sh scripts/verify-uboot.sh <iStoreOS源码根> --built    # 产物级
#
#  设计边界（重要）：
#    当前固件仍是 U-Boot 2024.10 基线（OVERLAY_BASE=2024.10）。
#    device/uboot/spi/ 是方案 B 的目标态资产；其 defconfig 已开启 bootstd/bootflow。
#    repo 模式检查源码资产与固件守卫不退化；--built 产物级强判 bootstd/bootflow、
#    USB→eMMC→NVMe 启动顺序与长按进 MaskROM 字符串，不满足即阻断发布。
#
#  本脚本只新增断言，不替换/弱化 verify-maskrom.sh 等既有守卫。
# =============================================================================
set -eu
if [ "${1:-}" = "--repo" ]; then
	ROOT=""
	MODE="repo"
else
	ROOT="${1:?用法: verify-uboot.sh --repo | verify-uboot.sh <root> [--built]}"
	MODE="applied"
fi
[ "${2:-}" = "--built" ] && MODE="built"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEV="$HERE/device"
UB="${ROOT:+$ROOT/package/boot/uboot-rockchip}"
FAIL=0
ok()   { printf '  [OK]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL+1)); }
info() { printf '  [INFO] %s\n' "$*"; }
# 产物字符串检查：CI 用 binutils 的 strings；Windows Git Bash 无 strings 时用 grep -a 等价回退。
has_str() {
	if command -v strings >/dev/null 2>&1; then
		strings "$2" 2>/dev/null | grep -qF "$1"
	else
		grep -aqF "$1" "$2"
	fi
}
has_ci() {
	if command -v strings >/dev/null 2>&1; then
		strings "$2" 2>/dev/null | grep -qiE "$1"
	else
		grep -aqiE "$1" "$2"
	fi
}

echo "== [uboot] 1. 方案 B 设计资产（repo）=="
for f in device/uboot/spi/bootstd.env \
         device/uboot/spi/bootstd-symbols.txt \
         device/uboot/spi/pack-spi.sh \
         device/uboot/spi/SCHEME-B.md; do
	[ -s "$HERE/$f" ] && ok "$f" || bad "缺 $f"
done

ENVF="$DEV/uboot/spi/bootstd.env"
SYMF="$DEV/uboot/spi/bootstd-symbols.txt"
PACK="$DEV/uboot/spi/pack-spi.sh"
if [ -s "$ENVF" ]; then
	grep -q "setenv boot_targets 'usb mmc0 nvme dhcp'" "$ENVF" \
		&& grep -q 'boot_scan3' "$ENVF" \
		&& ok "env: bootcmd 固化 USB→eMMC→NVMe + 3 轮有限重扫（含兜底）" \
		|| bad "env bootcmd 未固化为 3 轮有限重扫写法"
	# 兜底链资产：3 轮全失败才触发，主链不变量逐字保留
	grep -q "fb_boot=" "$ENVF" && grep -q "try_bootscr_boot=" "$ENVF" \
		&& ok "env: NVMe 兜底链 fb_boot/try_bootscr_boot 在册" \
		|| bad "env 缺 NVMe 兜底链变量"
	grep -q "scan_try" "$ENVF" && grep -q "boot_scan3" "$ENVF" \
		&& grep -q 'sleep \$n' "$ENVF" && grep -q "pci enum" "$ENVF" \
		&& ok "env: 重扫链 scan_try/boot_scan3/sleep \$n/pci enum 在册" \
		|| bad "env 缺有限重扫链变量（scan_try/boot_scan3/sleep/pci enum）"
	grep -qx 'boot_targets=usb mmc0 nvme dhcp' "$ENVF" \
		&& ok "env: 启动顺序 usb → mmc0 → nvme → dhcp" \
		|| bad "env boot_targets 顺序不对"
	if grep -q '^kernelfile=' "$ENVF"; then
		bad "env 仍预置 kernelfile（方案 B：不预置，交给 ext4 symlink 跟随）"
	else
		ok "env: 不预置 kernelfile（方案 B，飞牛 boot.scr 回落 vmlinuz 符号链接由 U-Boot 跟随）"
	fi
	grep -qx 'fdtfile=rockchip/rk3568-nsy-g68-plus.dtb' "$ENVF" \
		&& ok "env: fdtfile 指向板级 DTB（与飞牛 /dtb/ 路径一致）" \
		|| bad "env fdtfile 不对"
	if grep -q 'rockusb' "$ENVF"; then
		bad "env 依赖 rockusb（本机 U-Boot 实测无此命令）"
	else
		ok "env 不依赖 rockusb"
	fi
fi

# --- 冷启 SPI 启动源钉死（SPI-FIT-first）守卫 -------------------------------
# 背景：真机冷启 SPL 打印 "Trying to boot from MMC1"——U-Boot 2024.10 的
# board_spl_was_booted_from() 读 BROM bootsource ID 报告 eMMC，使 dtsi 的
# "same-as-spl" 解析成 /mmc@fe310000，导致 SPL 从 eMMC 而非 SPI 加载 proper。
# 修复：dtsi 显式把 /spi@fe300000/flash@0 设为 spl-boot-order 首项，并同步
# build-candidate.sh 的 fdtget 断言。这里双向检查二者，防止回退到 MMC 优先。
echo "== [uboot] 1b. 冷启 SPI-FIT-first 启动源守卫 =="
DTSEM="$DEV/uboot/spi/v2/spi-v2.dtsi"
CANDSH="$DEV/uboot/spi/v2/build-candidate.sh"
if [ -s "$DTSEM" ]; then
	# 提取 u-boot,spl-boot-order 赋值行（含续行，取首个分号前的整句）
	ORDER_LINE=$(tr '\n' ' ' < "$DTSEM" | sed -n 's/.*u-boot,spl-boot-order[[:space:]]*=*\([^;]*\);.*/\1/p')
	case "$ORDER_LINE" in
		*'"same-as-spl"'*)
			bad "dtsi spl-boot-order 仍含 same-as-spl（真机会解析成 eMMC，冷启无法走 SPI FIT）" ;;
	esac
	printf '%s' "$ORDER_LINE" | grep -qF '/spi@fe300000/flash@0' \
		&& ok "dtsi: spl-boot-order 首项为显式 SPI flash 节点" \
		|| bad "dtsi: spl-boot-order 未显式指向 /spi@fe300000/flash@0"
	# 本仓库策略：仅 SPI、不回退。若出现 &sdhci/mmc@fe310000 则视为偏离已确认的决定。
	printf '%s' "$ORDER_LINE" | grep -qE 'sdhci|mmc@fe310000' \
		&& info "dtsi: 检测到 eMMC 回退项（若非有意请移除；当前决定为仅 SPI）" \
		|| ok "dtsi: 无 eMMC 回退项（仅 SPI，符合已确认决定）"
else
	bad "缺 $DTSEM"
fi
if [ -s "$CANDSH" ]; then
	grep -qF "= '/spi@fe300000/flash@0'" "$CANDSH" \
		&& ok "build-candidate.sh: fdtget 断言已同步为仅 SPI（不含 same-as-spl）" \
		|| bad "build-candidate.sh: fdtget 断言未同步（仍是旧 same-as-spl 值，会导致构建期失败）"
	grep -qF 'same-as-spl /spi@fe300000/flash@0' "$CANDSH" \
		&& bad "build-candidate.sh: 仍残留旧 same-as-spl 断言字符串"
else
	bad "缺 $CANDSH"
fi
# 2026-12-20 真机回归：DT 写了 SPI boot-order 但 proper 仍从 eMMC 加载。
# 根因是 flash@0 compatible 只有旧 spi-nor，U-Boot 2024.10 的 jedec_spi_nor
# DM 驱动只匹配 jedec,spi-nor，导致 spl_node_to_boot_device() 映射失败并回落
# BOOT_DEVICE_MMC1。三处资产必须同时保留 jedec,spi-nor 断言。
grep -qF 'jedec,spi-nor' "$DTSEM" \
	&& ok "dtsi: flash@0 含 jedec,spi-nor（SPL DM 可绑定）" \
	|| bad "dtsi: flash@0 缺 jedec,spi-nor（SPL 会回落 MMC1）"
if [ -s "$CANDSH" ]; then
	grep -qF "grep -qx 'jedec,spi-nor'" "$CANDSH" \
		&& ok "build-candidate.sh: 已断言 jedec,spi-nor" \
		|| bad "build-candidate.sh: 未断言 jedec,spi-nor"
fi
VPY="$HERE/device/uboot/spi/v2/verify-spi.py"
if [ -s "$VPY" ]; then
	grep -qF 'b"jedec,spi-nor" in compat' "$VPY" \
		&& ok "verify-spi.py: 已断言产物 SPL DTB 含 jedec,spi-nor" \
		|| bad "verify-spi.py: 未断言产物 SPL DTB 含 jedec,spi-nor"
	grep -qF 'sfc_hz in (24000000' "$VPY" \
		&& ok "verify-spi.py: 已断言产物 SFC 频率为显式 CRU 档位（24MHz 起）" \
		|| bad "verify-spi.py: 未断言产物 SFC 频率（<24MHz 会回落 MMC1）"
else
	bad "缺 $VPY"
fi
# 2026-12-20 round2 真机：compatible 已生效（TTL 出现 rockchip_sfc set_freq），
# 但 20MHz 低于 RK3568 sclk_sfc 的 24MHz 下限，clk_set_rate 返回 -ENOENT(-2)，
# SFC probe 失败仍回落 MMC1。25MHz 会被驱动向下取整成 24MHz、实际可运行，
# 但本仓统一显式写 24MHz，使 DT 声明值与实际时钟一致。
if grep -qE 'spi-max-frequency[[:space:]]*=[[:space:]]*<20000000>' "$DTSEM"; then
	bad "dtsi: spi-max-frequency=20000000 非法（RK3568 SFC 不可达，回落 MMC1）"
fi
grep -qE 'spi-max-frequency[[:space:]]*=[[:space:]]*<24000000>' "$DTSEM" \
	&& ok "dtsi: spi-max-frequency=24000000（xin24m, CRU 可达）" \
	|| bad "dtsi: 缺 spi-max-frequency=24000000"

# 2026-12-20 round3：24MHz 生效后仍回落 MMC1。SPL_SPI_FLASH_TINY 的
# spi_nor_read_id() 只匹配 spi_nor_ids[]；未开 SPI_FLASH_WINBOND 时该表为空，
# 板载 W25Q256JWEQ(W25Q256JW 系列, 0xef6019; U-Boot 表项 w25q256fw 只是模板名) 返回 -EMEDIUMTYPE（dev_dbg 静默），flash@0 probe
# 失败 -> spl_node_to_boot_device() 映射失败 -> 仍是 MMC1。必须同时守 defconfig
# 与构建脚本，确保品牌 ID 表编进来。
DEFCFG="$DEV/uboot/static/nsy-g68-plus-rk3568_defconfig"
if [ -s "$DEFCFG" ]; then
	grep -qx 'CONFIG_SPI_FLASH_WINBOND=y' "$DEFCFG" \
		&& ok "defconfig: CONFIG_SPI_FLASH_WINBOND=y（包含 W25Q256JWEQ 0xef6019 ID 表项）" \
		|| bad "defconfig: 缺 CONFIG_SPI_FLASH_WINBOND=y（spi_nor_ids 为空，SPL 回落 MMC1）"
else
	bad "缺 $DEFCFG"
fi
if [ -s "$CANDSH" ]; then
	grep -qF 'SPI_FLASH_WINBOND' "$CANDSH" \
		&& grep -qF "CONFIG_SPI_FLASH_WINBOND=y" "$CANDSH" \
		&& ok "build-candidate.sh: 强制要求 CONFIG_SPI_FLASH_WINBOND=y" \
		|| bad "build-candidate.sh: 未强制要求 SPI_FLASH_WINBOND"
else
	bad "缺 $CANDSH"
fi

# 2026-12-21 round4 真机：Trying to boot from SPI 已出现（前面修复全部生效），
# 但 spl_spi_load_image() 把 CONFIG_SF_DEFAULT_SPEED 传给 spi_flash_probe()，
# _spi_get_bus_and_cs() 用它覆盖 DT 的 24MHz。默认 1MHz 低于 sclk_sfc 24MHz
# 下限 -> clk_set_rate -2 -> "set_freq=1000000Hz fail" -> SPI probe failed ->
# 无回退 -> 所有介质都起不来。必须显式把 SF_DEFAULT_SPEED 固定为 24MHz。
if [ -s "$DEFCFG" ]; then
	grep -qx 'CONFIG_SF_DEFAULT_SPEED=24000000' "$DEFCFG" \
		&& ok "defconfig: CONFIG_SF_DEFAULT_SPEED=24000000（SPL SPI probe 频率）" \
		|| bad "defconfig: 缺 CONFIG_SF_DEFAULT_SPEED=24000000（默认 1MHz 会让 SPL SPI probe 失败）"
else
	bad "缺 $DEFCFG"
fi
if [ -s "$CANDSH" ]; then
	grep -qF 'SF_DEFAULT_SPEED 24000000' "$CANDSH" \
		&& grep -qF 'CONFIG_SF_DEFAULT_SPEED=24000000' "$CANDSH" \
		&& ok "build-candidate.sh: 强制要求 SF_DEFAULT_SPEED=24000000" \
		|| bad "build-candidate.sh: 未强制要求 SF_DEFAULT_SPEED=24000000"
else
	bad "缺 $CANDSH"
fi

if [ -s "$SYMF" ]; then
	for sym in CONFIG_BOOTSTD=y CONFIG_BOOTSTD_FULL=y CONFIG_BOOTSTD_DEFAULTS=y \
	           CONFIG_BOOTMETH_SCRIPT=y CONFIG_BOOTMETH_EXTLINUX=y \
	           CONFIG_CMD_BOOTFLOW=y CONFIG_CMD_BOOTFLOW_FULL=y CONFIG_USE_BOOTCOMMAND=y \
	           CONFIG_NVME_PCI=y CONFIG_PCIE_DW_ROCKCHIP=y CONFIG_CMD_USB=y \
	           CONFIG_ADC=y CONFIG_SPL_ADC=y CONFIG_SARADC_ROCKCHIP=y \
	           CONFIG_CMD_SLEEP=y CONFIG_ROCKCHIP_BOOT_MODE_REG=0xfdc20200; do
		grep -Fqx "$sym" "$SYMF" && ok "符号清单: $sym" || bad "符号清单缺 $sym"
	done
	# CONFIG_BOOTCOMMAND 整行含兜底链 setenv（内含单引号/分号），不放入 for 列表以免破坏
	# shell 引号；改为从 defconfig 读取权威行，确认 SYMF 与之一致且主链+兜底关键字齐全。
	DCF="$DEV/uboot/static/nsy-g68-plus-rk3568_defconfig"
	BC=$(grep '^CONFIG_BOOTCOMMAND=' "$DCF" 2>/dev/null || true)
	if [ -n "$BC" ] && printf '%s\n' "$BC" | grep -Fqx -f /dev/stdin "$SYMF" 2>/dev/null; then
		ok "符号清单: CONFIG_BOOTCOMMAND 与 defconfig 一致"
	elif [ -n "$BC" ] && grep -qF "$BC" "$SYMF"; then
		ok "符号清单: CONFIG_BOOTCOMMAND 与 defconfig 一致"
	else
		bad "符号清单: CONFIG_BOOTCOMMAND 与 defconfig 不一致或缺失"
	fi
	for kw in 'boot_targets usb mmc0 nvme dhcp' 'run boot_scan3' 'boot_scan3' \
	          'SPI-BOOT retry' 'sleep $n' 'pci enum' 'run fb_boot' \
	          'scan_try' 'try_bootscr_boot' 'SPI-FB'; do
		printf '%s\n' "$BC" | grep -qF "$kw" \
			&& ok "符号清单 bootcmd 含: $kw" \
			|| bad "符号清单 bootcmd 缺: $kw"
	done
	if printf '%s\n' "$BC" | grep -qF 'setenv kernelfile'; then
		bad "符号清单 bootcmd 仍 setenv kernelfile（方案 B 要求不预置）"
	else
		ok "符号清单 bootcmd 不预置 kernelfile（方案 B）"
	fi
fi
if [ -s "$PACK" ]; then
	grep -q 'count=32' "$PACK" && ok "打包: 32MiB 铺底" || bad "打包未铺满 32MiB"
	grep -Fq "tr '\\000' '\\377'" "$PACK" && ok "打包: 0xff 擦除态" || bad "打包未用 0xff 铺底"
	grep -q 'conv=notrunc' "$PACK" && ok "打包: binman 产物覆盖写入" || bad "打包缺 conv=notrunc"
	grep -q 'sha256sum' "$PACK" && ok "打包: 输出 sha256" || bad "打包缺 sha256sum"
	if grep -qE '/dev/(nvme|mmcblk|mtd)' "$PACK"; then
		bad "打包脚本出现真实块设备（误写风险）"
	else
		ok "打包脚本只写普通文件"
	fi
fi

echo "== [uboot] 2. 按键链反向守卫（拒绝主线两个静默失效坑）=="
BM="$DEV/uboot/overlay/arch/arm/mach-rockchip/boot_mode.c"
DEF="$DEV/uboot/static/nsy-g68-plus-rk3568_defconfig"
if [ -s "$BM" ]; then
	grep -Eq '^#define[[:space:]]+RK_DNL_ADC_CHAN[[:space:]]+0' "$BM" \
		&& ok "ADC 通道 0（本机实测按键通道）" \
		|| bad "overlay 未声明 ADC 通道 0"
	# 只看有效代码行：overlay 的注释里会解释"不要写空桩"，不能把注释当回归。
	BMCODE=$(grep -vE '^[[:space:]]*(\*|//)' "$BM" || true)
	if printf '%s\n' "$BMCODE" | grep -Eq 'adc_channel_single_shot\(dev->name,[[:space:]]*1,'; then
		bad "主线硬编码 ADC 通道 1 回归（按键会静默失效）"
	else
		ok "无 ADC 通道 1 硬编码"
	fi
	if printf '%s\n' "$BMCODE" | grep -Eq '#if[[:space:]]*\(CONFIG_ROCKCHIP_BOOT_MODE_REG[[:space:]]*==[[:space:]]*0\)'; then
		bad "BOOT_MODE_REG==0 空桩回归（整段按键逻辑会被编译掉）"
	else
		ok "无 BOOT_MODE_REG==0 空桩"
	fi
	grep -q '#define CONFIG_ROCKCHIP_BOOT_MODE_REG 0xfdc20200' "$BM" \
		&& ok "overlay 自带寄存器兜底 0xfdc20200" \
		|| bad "overlay 缺寄存器兜底"
	grep -q 'BOOT_BROM_DOWNLOAD\|0xEF08A53C' "$BM" \
		&& ok "写 BROM magic 的路径存在" \
		|| bad "缺 BROM magic 写入"
else
	bad "缺 boot_mode.c overlay"
fi
grep -qx 'CONFIG_ROCKCHIP_BOOT_MODE_REG=0xfdc20200' "$DEF" \
	&& ok "defconfig: BOOT_MODE_REG=0xfdc20200" \
	|| bad "defconfig 缺 BOOT_MODE_REG=0xfdc20200"
for sym in CONFIG_ADC=y CONFIG_SPL_ADC=y CONFIG_SARADC_ROCKCHIP=y; do
	grep -qx "$sym" "$DEF" && ok "defconfig: $sym" || bad "defconfig 缺 $sym"
done

echo "== [uboot] 3. 固件守卫不退化 / SPI 资产不进固件构建 =="
for f in scripts/verify-maskrom.sh scripts/verify-critical.sh scripts/verify-network.sh \
         scripts/verify-poweroff.sh scripts/check-lf.sh scripts/check-partition-table.py; do
	[ -s "$HERE/$f" ] && ok "守卫存在: $f" || bad "守卫缺失: $f"
done
WF="$HERE/.github/workflows/build.yml"
for pat in 'verify-critical.sh config' 'verify-critical.sh manifest' \
           'verify-network.sh source' 'verify-poweroff.sh' \
           'check-partition-table.py' 'verify-maskrom.sh istoreos --built' \
           'verify-uboot.sh'; do
	grep -Fq "$pat" "$WF" && ok "CI 挂载: $pat" || bad "CI 缺挂载: $pat"
done
SELF="$HERE/scripts/selftest.sh"
for pat in 'verify-maskrom.sh' 'check-lf.sh' 'verify-uboot.sh'; do
	grep -Fq "$pat" "$SELF" && ok "selftest 挂载: $pat" || bad "selftest 缺挂载: $pat"
done
CFG="$HERE/configs/g68-hybrid.config"
grep -qx 'CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y' "$CFG" \
	&& ok "固件目标未变: G68 设备已选中" || bad "固件目标被改动"
grep -qx 'CONFIG_PACKAGE_dnsmasq-full=y' "$CFG" \
	&& ok "固件网络守卫未变: dnsmasq-full" || bad "dnsmasq-full 丢失"
if grep -qx 'CONFIG_PACKAGE_dnsmasq=y' "$CFG"; then
	bad "dnsmasq 与 dnsmasq-full 同时选中"
else
	ok "dnsmasq 互斥关系未变"
fi
if grep -qx '2024.10' "$DEV/uboot/OVERLAY_BASE"; then
	ok "OVERLAY_BASE 仍锁 2024.10（未接 2026.04 升级）"
else
	bad "OVERLAY_BASE 被改动（需重新生成 overlay，属 P1/P2）"
fi
if grep -q 'device/uboot/spi' "$HERE/scripts/apply-device.sh"; then
	bad "SPI 资产被注入固件构建链（会与现有固件冲突）"
else
	ok "SPI 资产与固件构建链隔离"
fi

if [ "$MODE" != "repo" ]; then
	echo "== [uboot] 4. 应用结果（$MODE）=="
	if [ -d "$UB" ]; then
		if ls "$UB"/patches-* >/dev/null 2>&1; then
			bad "源码树出现 patches-*（overlay-only 被破坏）"
		else
			ok "源码树仍为 overlay-only"
		fi
		for f in arch/arm/mach-rockchip/boot_mode.c \
		         arch/arm/mach-rockchip/Makefile \
		         arch/arm/mach-rockchip/rk3568/rk3568.c \
		         arch/arm/dts/Makefile; do
			cmp -s "$DEV/uboot/overlay/$f" "$UB/src/$f" \
				&& ok "overlay 生效: $f" || bad "overlay 未生效/被改写: $f"
		done
		cmp -s "$DEF" "$UB/src/configs/nsy-g68-plus-rk3568_defconfig" \
			&& ok "defconfig 与库存一致" || bad "defconfig 与库存不一致"
	else
		bad "找不到源码树 U-Boot 包目录: $UB"
	fi
fi

if [ "$MODE" = "built" ]; then
	echo "== [uboot] 5. 产物级（built）=="
	BIN=$(find "$ROOT/build_dir" -name 'u-boot-rockchip.bin' -path '*nsy-g68-plus*' 2>/dev/null | head -1 || true)
	[ -n "$BIN" ] || BIN=$(find "$ROOT/staging_dir" -name '*nsy-g68-plus*u-boot-rockchip.bin' 2>/dev/null | head -1 || true)
	if [ -n "$BIN" ]; then
		ok "产物: $BIN ($(stat -c%s "$BIN" 2>/dev/null || echo '?') 字节)"
		has_str 'download key pressed' "$BIN" \
			&& ok "二进制含按键路径字符串" || bad "二进制缺按键路径字符串"
		has_str 'adc_channel_single_shot' "$BIN" \
			&& ok "二进制含 ADC 采样符号" || bad "二进制缺 ADC 采样符号"
		has_str 'usb mmc0 nvme' "$BIN" \
			&& ok "二进制含 USB→eMMC→NVMe 启动顺序" || bad "二进制缺 USB→eMMC→NVMe 启动顺序"
		if has_ci 'bootflow|bootstd' "$BIN"; then
			ok "产物含 bootstd/bootflow：按目标态清单强判"
			CFG2=$(find "$ROOT/build_dir" -path '*u-boot-*/.config' 2>/dev/null | grep -E 'nsy-g68' | head -1 || true)
			if [ -n "$CFG2" ]; then
				while IFS= read -r line; do
					case "$line" in ''|'#'*) continue ;; esac
					# CONFIG_BOOTCOMMAND 含兜底链长串（内联 setenv + 单引号），Kconfig
					# 生成 .config 时会规范化长字符串，精确整行匹配脆弱（2026-12-15 教训）；
					# 跳过精确匹配，改用下方锚点逐项校验，守卫强度不降。
					case "$line" in CONFIG_BOOTCOMMAND=*) continue ;; esac
					grep -qx "$line" "$CFG2" && ok ".config: $line" || bad ".config 缺 $line"
				done < "$SYMF"
				# bootcmd 锚点检查：从编译产物 .config 读权威行，逐项校验主链+兜底链。
				# 锚点只用纯文本短语（避开 ${var} 等可能被 Kconfig 改写的形式），
				# 与产物二进制 has_str 相互印证：扫描顺序/kernelfile/兜底链任一退化即失败。
				BC2=$(grep '^CONFIG_BOOTCOMMAND=' "$CFG2" 2>/dev/null | head -1 || true)
				if [ -n "$BC2" ]; then
				for kw in 'setenv boot_targets usb mmc0 nvme dhcp' \
				          'boot_scan3' 'scan_try' 'bootflow scan -lb' \
				          'SPI-BOOT retry' 'sleep $n' 'pci enum' \
				          'run fb_boot' 'try_bootscr_boot' 'try_rockchip_fw' \
				          'boot_one_dev' 'fb_boot' 'SPI-FB'; do
					if printf '%s\n' "$BC2" | grep -qF "$kw"; then
						ok ".config bootcmd 含: $kw"
					else
						bad ".config bootcmd 缺: $kw"
						echo "      实际 .config bootcmd(前240字符): $(printf '%s' "$BC2" | cut -c1-240)"
					fi
				done
				if printf '%s\n' "$BC2" | grep -qF 'setenv kernelfile'; then
					bad ".config bootcmd 仍 setenv kernelfile（方案 B 要求不预置）"
				else
					ok ".config bootcmd 不预置 kernelfile（方案 B）"
				fi
				else
					bad ".config 缺 CONFIG_BOOTCOMMAND 行"
				fi
				# 版本感知：CMD_BOOTFLOW 在 2024.10 是合法符号，2026.04 起才被移除。
				# 不得用 2026.04 的事实去判当前基线产物（2026-12-13 CI run#1 误报根因）。
				UBVER=$(grep -aoE 'U-Boot 20[0-9]{2}\.[0-9]{2}' "$BIN" 2>/dev/null | head -1 || true)
				if printf '%s' "$UBVER" | grep -Eq 'U-Boot 20(2[6-9]|[3-9][0-9])'; then
					if grep -qx 'CONFIG_CMD_BOOTFLOW=y' "$CFG2"; then
						bad "U-Boot ${UBVER#U-Boot }（2026.04+）不应再有 CONFIG_CMD_BOOTFLOW=y"
					else
						ok "${UBVER#U-Boot }: 无过时的 CONFIG_CMD_BOOTFLOW"
					fi
				elif grep -qx 'CONFIG_CMD_BOOTFLOW=y' "$CFG2"; then
					info "${UBVER:-U-Boot 2024.10 基线}: CONFIG_CMD_BOOTFLOW=y 为合法基线符号"
				else
					ok "${UBVER:-U-Boot 基线}: 未选 CMD_BOOTFLOW"
				fi
			else
				bad "找到 bootstd 产物但未找到 u-boot .config"
			fi
		echo "== [uboot] 5b. 双系统引导能力（OpenWrt/iStoreOS + 飞牛 fnOS PE）=="
		# 这些能力由 CMD_GPT / BOOT_DEFAULTS / 板级默认 select 产生，产物级字符串
		# 强判比 .config 清单更可靠；缺任一即说明该镜像不能同时引导两类系统。
		# 方案 B：不预置 kernelfile，故不再强判产物含 'kernelfile' 字符串（旧产物中它只来自
		# bootcmd 的 setenv，已移除）；飞牛 boot.scr 回落默认 vmlinuz，由 U-Boot ext4 驱动跟随
		# 符号链接解析。
		for s in 'load binary file from a filesystem' \
		         'part uuid' 'ext4load' 'fdt apply' 'nvme_bootdev'; do
			has_str "$s" "$BIN" \
				&& ok "双系统产物能力: $s" \
				|| bad "双系统产物能力缺失: $s"
		done
		# 有限重扫（2026-12-16）：3 轮上限、成功即停、第 3 轮失败才兜底。
		# 产物二进制层强判，确认新链真的进了 SPI.img。
		for s in 'boot_scan3' 'scan_try' 'SPI-BOOT retry' 'bootflow scan -lb' 'sleep $n' 'pci enum'; do
			has_str "$s" "$BIN" \
				&& ok "有限重扫产物能力: $s" \
				|| bad "有限重扫产物能力缺失: $s"
		done
		# NVMe 兜底链（2026-12-15 新增）：3 轮全失败才触发，主链顺序不变。
		# 只在产物二进制层强判字符串；不把 CONFIG_EXTRA_ENV_SETTINGS 列入 .config
		# 逐行清单，避免 kconfig 重写长字符串导致精确行匹配误报。
		for s in 'fb_boot' 'try_bootscr_boot' 'SPI-FB'; do
			has_str "$s" "$BIN" \
				&& ok "NVMe 兜底链产物能力: $s" \
				|| bad "NVMe 兜底链产物能力缺失: $s"
		done
	else
		bad "当前产物无 bootstd/bootflow：不满足 SPI 引导 NVMe/USB 的目标态"
	fi
	else
		bad "未找到 G68 的 u-boot-rockchip.bin"
	fi
fi

echo
[ "$FAIL" -gt 0 ] && { echo "U-Boot 自检失败：$FAIL 项"; exit 1; }
echo "U-Boot 自检通过 ✅（按键链 / 引导链 / SPI 资产 / 固件守卫不退化）"
