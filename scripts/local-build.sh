#!/usr/bin/env bash
# =============================================================================
#  本地一键复现 CI（spi-release.yml）的构建流程
#
#  用法:
#    bash scripts/local-build.sh all            # 全流程（≈ 55~70 分钟，首次）
#    bash scripts/local-build.sh fetch          # 0) 克隆 iStoreOS 源码 + 应用设备层 + 自检
#    bash scripts/local-build.sh feeds          # 1) feeds update / pin / install
#    bash scripts/local-build.sh uboot          # 2) 编译 U-Boot → SPI.img（32MiB 含 SPL）
#    bash scripts/local-build.sh kernel         # 3) 编译内核 Image + dtb（最小 config）
#    bash scripts/local-build.sh luci           # 4) 拼 sys-luci.itb + 校验
#    bash scripts/local-build.sh luci-from-itb <上一版 sys-luci.itb>   # 4') 只换 rootfs：内核/dtb 从旧 ITB 抽，几十秒
#    bash scripts/local-build.sh pack           # 5) 合并 SPI-full-luci.img + 校验
#    bash scripts/local-build.sh preflight      # 0') 仓库自检（引用/语法）
#
#  产物: out/SPI.img  out/sys-luci.itb  out/SPI-full-luci.img  out/sha256sums
#
#  说明: 每条命令都抄自 .github/workflows/spi-release.yml，顺序与 CI 一致；
#        uboot 与 kernel 两步会**来回切换 istoreos/.config**，工具链已在
#        build_dir 里可复用，所以第二步起不再重编工具链（这是本地比 CI 快的原因之一）。
# =============================================================================
set -euo pipefail

STAGE="${1:-all}"
HERE=$(cd "$(dirname "$0")/.." && pwd)     # 本仓库根目录
cd "$HERE"

ISTOREOS_URL=${ISTOREOS_URL:-https://github.com/istoreos/istoreos.git}
ISTOREOS_BRANCH=${ISTOREOS_BRANCH:-istoreos-24.10}
OS="$HERE/istoreos"
OUT="$HERE/out"

say()  { printf '\n\033[1;36m[local-build] %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31m[local-build][FATAL] %s\033[0m\n' "$*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "缺少命令 $1（先跑文档里的 apt 安装清单）"; }

stage_preflight() {
	say "0) 仓库前置自检"
	bash device/spi-common/preflight.sh
}

stage_fetch() {
	say "1) 克隆 iStoreOS 源码 @ $( [ -n "${ISTOREOS_COMMIT:-}" ] && echo "$ISTOREOS_COMMIT" || echo "upstream.lock / 分支最新" )"
	if [ -d "$OS/.git" ] && [ -z "${FORCE_REFETCH:-}" ]; then
		echo "已存在 $OS（要重新拉取设 FORCE_REFETCH=1）"
	else
		C="${ISTOREOS_COMMIT:-}"
		if [ -z "$C" ] && [ -f upstream.lock ]; then
			C=$(sed -n 's/^commit=//p' upstream.lock | head -1)
		fi
		[ -n "$C" ] || C=$(git ls-remote "$ISTOREOS_URL" "refs/heads/$ISTOREOS_BRANCH" | awk '{print $1}')
		[ "${#C}" = 40 ] || die "无法确定 iStoreOS commit"
		echo "上游 commit: $C"
		rm -rf "$OS"
		git init -q "$OS"
		git -C "$OS" fetch --depth 1 "$ISTOREOS_URL" "$C"
		git -C "$OS" checkout -q --detach FETCH_HEAD
		git -C "$OS" rev-parse HEAD > upstream.commit
	fi
	say "应用设备层（overlay-only）+ 自检"
	sh scripts/apply-device.sh "$OS"
	sh scripts/selftest.sh "$OS"
}

stage_feeds() {
	say "2) feeds update / 固定版本 / install"
	[ -d "$OS" ] || die "先跑 fetch"
	cd "$OS"
	./scripts/feeds update -a >/dev/null
	sh "$HERE/scripts/feed-pin.sh" . "$HERE/configs/feeds.lock"
	./scripts/feeds install -a >/dev/null
	cd "$HERE"
	echo "feeds 完成"
}

stage_uboot() {
	say "3) 编译 U-Boot（tools/install → toolchain/install → uboot-rockchip/compile）"
	[ -d "$OS" ] || die "先跑 fetch"
	cd "$OS"
	cp "$HERE/configs/g68-hybrid.config" .config
	make defconfig
	grep -q "CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y" .config \
		|| die "defconfig 没选中 G68 设备"
	make -j"$(nproc)" tools/install        2>&1 | tail -5
	make -j"$(nproc)" toolchain/install    2>&1 | tail -10
	make -j"$(nproc)" package/boot/uboot-rockchip/compile V=s 2>&1 | tail -40
	cd "$HERE"

	say "3b) 核心守卫（MaskROM + 冷启链/按键链）+ 打包 SPI.img"
	sh scripts/verify-maskrom.sh "$OS" --built
	sh scripts/verify-uboot.sh "$OS" --built 2>&1 | tee uboot-selftest.log
	bash device/uboot/spi/v2/test-bootcmd.sh
	python3 device/uboot/spi/v2/test-config.py
	rm -rf spi-v2-build
	bash device/uboot/spi/v2/build-from-ci.sh "$OS" spi-v2-build
	mkdir -p "$OUT"
	cp spi-v2-build/SPI-v2-CANDIDATE.img "$OUT/SPI.img"
	ls -l "$OUT/SPI.img"
}

stage_kernel() {
	say "4) 编译内核 Image + dtb（最小 config，只选目标设备）"
	[ -d "$OS" ] || die "先跑 fetch"
	cd "$OS"
	printf '%s\n' \
		'CONFIG_TARGET_rockchip=y' \
		'CONFIG_TARGET_rockchip_armv8=y' \
		'CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y' > .config
	make defconfig
	cd "$HERE"
	python3 device/spi-common/kernel-config-enable.py "$OS"
	cd "$OS"
	make -j"$(nproc)" tools/install     2>&1 | tail -3
	make -j"$(nproc)" toolchain/install 2>&1 | tail -5
	make -j"$(nproc)" target/linux/compile V=s 2>&1 | tee "$HERE/kernel-build.log" | tail -40
	cd "$HERE"

	say "4b) 确认 RTL8367S 交换驱动内建（=y）"
	CFG=$(ls "$OS"/build_dir/target-*/linux-rockchip_armv8/linux-*/.config 2>/dev/null | head -1 || true)
	[ -n "$CFG" ] || die "找不到内核 .config"
	grep -E '^CONFIG_(SWCONFIG|RTL8366_SMI|RTL8367B_PHY)=' "$CFG" || true
	for s in SWCONFIG RTL8366_SMI RTL8367B_PHY; do
		grep -qx "CONFIG_$s=y" "$CFG" || die "CONFIG_$s 不是 =y（交换驱动没内建，5 个网口会全不通）"
	done
}

stage_luci() {
	say "5) 拼 OpenWrt+LuCI rootfs → sys-luci.itb"
	[ -d "$OS" ] || die "先跑 fetch"
	need_cmd mkimage
	mkdir -p "$OUT"
	bash device/spi-luci/build-luci.sh "$OS" spi-luci
	cat spi-luci/meta.txt
	python3 device/spi-luci/verify-luci.py spi-luci/sys-luci.itb
	cp spi-luci/sys-luci.itb "$OUT/sys-luci.itb"
	ls -l "$OUT/sys-luci.itb"
}

# 只换 rootfs：内核 Image.gz + dtb 从上一版 sys-luci.itb 里抽（不需要 iStoreOS 源码树，
# 也不用编内核）。改 LuCI 页面 / g68-install / rootfs 配置时最快，几十秒出包。
stage_luci_from_itb() {
	local prev=${1:?用法: local-build.sh luci-from-itb <上一版 sys-luci.itb>}
	prev=$(realpath -e "$prev")
	say "4') 用 $(basename "$prev") 里的内核/dtb 重拼 sys-luci.itb（不编内核）"
	command -v mkimage >/dev/null || die "缺 mkimage（apt install u-boot-tools）"
	mkdir -p "$OUT"
	bash device/spi-luci/build-luci.sh --from-itb "$prev" spi-luci
	cat spi-luci/meta.txt
	python3 device/spi-luci/verify-luci.py spi-luci/sys-luci.itb
	cp spi-luci/sys-luci.itb "$OUT/sys-luci.itb"
	ls -l "$OUT/sys-luci.itb"
}

stage_pack() {
	say "6) 合并 SPI-full-luci.img（U-Boot + 应急系统，32MiB）"
	[ -s "$OUT/SPI.img" ] || die "缺 out/SPI.img（先跑 uboot）"
	[ -s "$OUT/sys-luci.itb" ] || die "缺 out/sys-luci.itb（先跑 luci）"
	bash device/spi-common/pack-full.sh "$OUT/SPI.img" "$OUT/sys-luci.itb" "$OUT/SPI-full-luci.img"
	{
		echo "# SPI-full-luci.img = U-Boot(0x8000/0x60000) + OpenWrt+LuCI ITB(0x200000)"
		echo "repo_commit=$(git rev-parse HEAD 2>/dev/null || echo unknown)"
		echo "istoreos_commit=$(cat upstream.commit 2>/dev/null || echo unknown)"
		sha256sum "$OUT/SPI.img" "$OUT/sys-luci.itb" "$OUT/SPI-full-luci.img"
	} > "$OUT/sha256sums"
	cat "$OUT/sha256sums"
	ls -lh "$OUT"/*.img "$OUT"/*.itb
}

case "$STAGE" in
	preflight) stage_preflight ;;
	fetch)     stage_fetch ;;
	feeds)     stage_feeds ;;
	uboot)     need_cmd gcc; stage_uboot ;;
	kernel)    need_cmd gcc; stage_kernel ;;
	luci)      stage_luci ;;
	luci-from-itb) shift || true; stage_luci_from_itb "${1:-}" ;;
	pack)      stage_pack ;;
	all)       stage_preflight; stage_fetch; stage_feeds; stage_uboot; stage_kernel; stage_luci; stage_pack ;;
	-h|--help|help) sed -n '2,26p' "$0"; exit 0 ;;
	*) die "未知阶段 $STAGE（见 --help）" ;;
esac
say "完成: $STAGE"
