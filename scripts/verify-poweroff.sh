#!/bin/sh
# =============================================================================
#  关机（poweroff）链路守卫 —— RK809 PMIC
#
#  背景（2026-12-12 真机 + 飞牛固件取证）：
#    群友飞牛固件能关机、同硬件 OpenWrt 不能。根因不是内核 CONFIG 或 DTS
#    引脚，而是 rk8xx-core.c 的 rk8xx_probe() 在 devm_regmap_add_irq_chip()
#    失败时直接 return（-ENXIO，本机 PMIC INT 未接 GPIO0_A3），把后面的
#    devm_register_sys_off_handler(POWER_OFF) 一起跳过 → 内核无 poweroff
#    handler → `poweroff` 只停机不断电。
#    修复：916 补丁把该致命 return 降级为 dev_warn + irq_data=NULL，让
#    probe 走完、poweroff handler 正常注册。regmap_irq_get_domain(NULL)
#    返回 NULL 安全，regulator/rtc 等 MFD 子设备仍能注册。
#
#  本脚本锁定三层不变量，任一层缺失即阻断（fail-fast）：
#    1. DTS: rk809 节点含 rockchip,system-power-controller
#    2. 补丁: 916 存在、内容是「降级 warn」而非「删除/注释掉 poweroff」
#    3. 源码树（可选）: 916 能干净应用于 target 内核 rk8xx-core.c
#
#  用法：
#    verify-poweroff.sh                 # 静态不变量检查（无需源码树）
#    HW_ROOT=<istoreos源码目录> verify-poweroff.sh   # 额外验证补丁可应用
# =============================================================================
set -eu
HERE="$(cd "$(dirname "$0")/.." && pwd)"
DEV="$HERE/device"
DTS="$DEV/kernel-dts/rk3568-nsy-g68-plus.dts"
PATCH=$(ls "$DEV"/kernel-patches/916-*.patch 2>/dev/null | head -1 || true)

FAIL=0
ok()   { printf '  [OK]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=$((FAIL+1)); }

echo "== [poweroff] RK809 关机链路守卫 =="

# 1) DTS 前提
if grep -q 'rockchip,system-power-controller' "$DTS" 2>/dev/null; then
	ok "DTS 声明 rockchip,system-power-controller（probe 才会注册 poweroff handler）"
else
	bad "DTS 缺 rockchip,system-power-controller → 内核不注册 PMIC poweroff handler"
fi

# 2) 补丁存在 + 内容正确（降级而非删除）
if [ -z "$PATCH" ] || [ ! -f "$PATCH" ]; then
	bad "缺 916-*.patch（rk8xx IRQ 失败降级补丁）"
else
	ok "关机补丁存在: $(basename "$PATCH")"
	grep -q 'continuing without PMIC interrupts' "$PATCH" \
		&& ok "补丁含 IRQ 失败降级逻辑（dev_warn + 继续 probe）" \
		|| bad "补丁缺降级逻辑"
	grep -q 'devm_register_sys_off_handler\|poweroff' "$PATCH" \
		&& ok "补丁说明/逻辑关联 poweroff handler 注册" \
		|| bad "补丁未触及 poweroff 语义"
	# 反向守卫：补丁不得删除 system-power-controller 判断或 poweoff handler 调用
	if grep -qE '^-\s*(if.*system-power-controller|.*devm_register_sys_off_handler)' "$PATCH"; then
		bad "补丁删除了 system-power-controller / poweroff handler 注册（会彻底关不掉机）"
	else
		ok "补丁未删除 poweroff handler 注册路径"
	fi
fi

# 3) 源码树可应用性（可选，prepare 阶段有源码时执行）
ROOT="${HW_ROOT:-}"
if [ -n "$ROOT" ] && [ -d "$ROOT" ]; then
	SRC=$(find "$ROOT" -path '*/drivers/mfd/rk8xx-core.c' 2>/dev/null | head -1)
	if [ -n "$SRC" ] && [ -n "$PATCH" ]; then
		TMP=$(mktemp -d)
		mkdir -p "$TMP/drivers/mfd"
		cp "$SRC" "$TMP/drivers/mfd/rk8xx-core.c"
		if (cd "$TMP" && git apply --check "$PATCH" >/dev/null 2>&1); then
			ok "916 补丁可干净应用于源码树 $(basename "$SRC")"
		else
			bad "916 补丁无法应用于当前内核源码（上游可能改了 rk8xx-core.c，需重新适配）"
		fi
		rm -rf "$TMP" 2>/dev/null || true
	else
		printf '  [SKIP] 源码树中未找到 drivers/mfd/rk8xx-core.c，跳过可应用性验证\n'
	fi
else
	printf '  [SKIP] 未提供 HW_ROOT，跳过源码级可应用性验证（设 HW_ROOT=<源码目录> 启用）\n'
fi

echo
if [ "$FAIL" -gt 0 ]; then
	echo "::error::关机链路守卫未通过：$FAIL 项失败（poweroff 将不可用）"
	exit 1
fi
echo "关机链路守卫通过 ✅（poweroff handler 可注册）"
