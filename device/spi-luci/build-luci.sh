#!/usr/bin/env bash
# =============================================================================
#  SPI 应急系统（OpenWrt + LuCI）—— 组装 sys-luci.itb
#    kernel Image.gz + dtb 来自 iStoreOS 编译产物
#    rootfs = OpenWrt 24.10.1 官方 aarch64 包（luci-rootfs.py 拼装）+ device/spi-luci/files 覆盖
#
#  用法: build-luci.sh <iStoreOS源码目录> <输出目录>
#        build-luci.sh --from-itb <上一版 sys-luci.itb> <输出目录>
#  产出: <输出目录>/sys-luci.itb, meta.txt
#
#  --from-itb: 内核 Image.gz 与 dtb **直接从上一版 FIT 里抽**（fit-extract.py，纯 Python），
#              不再需要 iStoreOS 源码树 / build_dir / 编译内核。只改 rootfs（LuCI 页面、
#              g68-install、配置）时用它：几十秒出包。**U-Boot/SPL 不在 ITB 里**（在 SPI.img
#              的 0x60000），要换 U-Boot 还是得重编并重新 pack-full。
# =============================================================================
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

# root 口令：默认**为空**（v0.6.2 起；LuCI 账号 root、密码留空即可登录）。
# 要设口令：G68_ROOT_PASS=xxx bash build-luci.sh ...
RP=${G68_ROOT_PASS-}

MODE=build
if [ "${1:-}" = "--from-itb" ]; then
    MODE=from-itb
    PREV=$(realpath -e "${2:?上一版 sys-luci.itb}")
    out=$(realpath -m "${3:?output dir}")
else
    os=$(realpath -e "${1:?iStoreOS source dir}")
    out=$(realpath -m "${2:?output dir}")
fi
mkdir -p "$out"

say() { echo "[build-luci] $*"; }
die() { echo "[build-luci][FATAL] $*" >&2; exit 1; }

# ---------- 1) 内核产物 ----------
if [ "$MODE" = from-itb ]; then
    say "内核/dtb 来源: 从 FIT 抽取 $(basename "$PREV")（不编译内核）"
    python3 "$here/fit-extract.py" "$PREV" --out "$out" --kernel Image.gz --fdt g68.dtb
    IMAGE=""; DTB=""
    say "kernel.gz $(stat -c%s "$out/Image.gz")；dtb $(stat -c%s "$out/g68.dtb")"
else
KDIR=$(ls -d "$os"/build_dir/target-*/linux-rockchip_armv8 2>/dev/null | head -1 || true)
[ -n "$KDIR" ] || die "找不到 linux-rockchip_armv8 构建目录"
IMAGE=""
for c in "$KDIR/Image" "$KDIR"/linux-*/arch/arm64/boot/Image; do
    [ -s "$c" ] && { IMAGE="$c"; break; }
done
DTB=""
for c in "$KDIR/image-rk3568-nsy-g68-plus.dtb" \
         "$KDIR"/linux-*/arch/arm64/boot/dts/rockchip/rk3568-nsy-g68-plus.dtb; do
    [ -s "$c" ] && { DTB="$c"; break; }
done
[ -n "$IMAGE" ] && [ -n "$DTB" ] || die "缺内核产物 IMAGE=${IMAGE:-空} DTB=${DTB:-空}"
gzip -9 -c "$IMAGE" > "$out/Image.gz"
cp -f "$DTB" "$out/g68.dtb"
say "kernel: $(stat -c%s "$IMAGE") → gz $(stat -c%s "$out/Image.gz")；dtb $(stat -c%s "$out/g68.dtb")"
fi

# ---------- 2) 拼 rootfs ----------
python3 "$here/luci-rootfs.py" "$out/luci-rootfs" --cache "$out/ipk-cache" \
    --files "$here/files" --root-pass "$RP"
ROOTFS="$out/luci-rootfs/rootfs"
[ -x "$ROOTFS/sbin/init" ] || die "rootfs 里没有 /sbin/init"
[ -x "$ROOTFS/usr/bin/ttyd" ] || die "rootfs 里没有 ttyd"
[ -f "$ROOTFS/www/cgi-bin/luci" ] || die "rootfs 里没有 LuCI cgi"
# 内核 exec 用的是 cpio 里的权限位：没有 +x 就是 "Failed to execute /init (error -13)"
[ -x "$ROOTFS/init" ] || die "rootfs 里 /init 没有可执行位（内核会 -13 直接 panic）"
[ -x "$ROOTFS/etc/init.d/rcS" ] || die "rootfs 里 /etc/init.d/rcS 没有可执行位（inittab 起不来）"
# OpenWrt 的二进制全是动态链接的，PT_INTERP=/lib/ld-musl-aarch64.so.1；它不在任何 .ipk 里
[ -f "$ROOTFS/lib/ld-musl-aarch64.so.1" ] || die "rootfs 里缺 musl 动态加载器 /lib/ld-musl-aarch64.so.1（exec 会静默 ENOENT）"

# ---------- 2b) 安装器：device/spi-common/installer.sh + g68-install CLI ----------
mkdir -p "$ROOTFS/usr/local/bin" "$ROOTFS/usr/sbin" "$ROOTFS/mnt/g68-target"
install -m 0755 "$here/../spi-common/installer.sh" "$ROOTFS/usr/local/bin/g68-installer.sh"
ln -sf /usr/local/bin/g68-installer.sh "$ROOTFS/usr/local/bin/g68-installer"
[ -f "$ROOTFS/usr/sbin/g68-install" ] || die "rootfs 里缺 /usr/sbin/g68-install"
chmod 755 "$ROOTFS/usr/sbin/g68-install"
[ -x "$ROOTFS/usr/sbin/dnsmasq" ] || die "rootfs 里缺 dnsmasq（luci-rootfs.py 的 SEEDS 要含 dnsmasq）"

# 版本标记 + 口令提示（串口 banner / 登录提示都用它）
#   G68_VERSION：源码里的 device/spi-luci/VERSION（发版前改这个数字），环境变量可覆盖；
#   两边都没有就退回 git tag（spi-luci-v0.6.3 → 0.6.3）。build = 短 sha。
G68_VER=${G68_VERSION:-$(tr -d ' \t\r\n' < "$here/VERSION" 2>/dev/null || true)}
if [ -z "${G68_VER:-}" ]; then
    G68_VER=$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^spi-luci-//; s/^spi-//; s/^v//' || true)
fi
[ -n "${G68_VER:-}" ] || G68_VER=unknown
G68_BUILD=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
{
    echo "version=$G68_VER"
    echo "build=$G68_BUILD"
    echo "openwrt-release=${OPENWRT_RELEASE:-24.10.1}"
    echo "root-pass=$RP"
} > "$ROOTFS/etc/g68-release"

# 串口 banner + header.ut + install.js 都要把 @VERSION@ / @BUILD@ 换成真值：
#   install.js —— 页面自己带着 build，和 /etc/g68-release 一比就能发现"浏览器缓存了旧 JS"
#   banner —— 抬头显示版本号；
#   header.ut —— luci.js?v=… 这个缓存参数带上版本+build，**每发一版 URL 就变**，
#     否则浏览器会一直用第一次打开的旧 install.js（上游的 v 值只有 pkgs_update_time，
#     我们 rootfs 里没有 /usr/lib/opkg/status → 恒为 0 → URL 永不变化）。
for _tpl in "$ROOTFS/etc/banner" \
            "$ROOTFS/usr/share/ucode/luci/template/header.ut" \
            "$ROOTFS/www/luci-static/resources/view/g68/install.js"; do
    [ -f "$_tpl" ] || continue
    sed -e "s/@VERSION@/$G68_VER/g" -e "s/@BUILD@/$G68_BUILD/g" \
        "$_tpl" > "$_tpl.tmp" && mv "$_tpl.tmp" "$_tpl"
done
[ -f "$ROOTFS/etc/banner" ] && chmod 644 "$ROOTFS/etc/banner"
say "版本: v$G68_VER  build $G68_BUILD"
printf '%s\n' "$RP" > "$ROOTFS/etc/g68-pass"
chmod 600 "$ROOTFS/etc/g68-pass"

# ---------- 3) FIT 构建 + /etc/g68-fit.env 两遍收敛 ----------
#  安装器要从 SPI flash 里的这份 FIT 按偏移切出内核/dtb 写到目标盘；偏移只有打完
#  包才知道，而写回 env 又改变 FIT 大小 → 循环到不动点（一般 2~3 轮）。
write_fit_env() {
	cat > "$ROOTFS/etc/g68-fit.env" <<ENV
# 由 device/spi-luci/build-luci.sh 生成，勿手改。
# SPI flash 0x200000 处的 sys-luci.itb(FIT) 内部，各分量的字节偏移与校验值。
FIT_FLASH_OFFSET=0x200000
KERNEL_POS=$1
KERNEL_SIZE=$2
KERNEL_SHA256=$3
FDT_POS=$4
FDT_SIZE=$5
FDT_SHA256=$6
FDT_NAME=rk3568-nsy-g68-plus.dtb
ENV
}

pack_cpio() {
	( cd "$ROOTFS" && find . -print0 | sort -z | cpio --null -o -H newc --owner 0:0 2>/dev/null | gzip -9 ) \
		> "$out/initramfs.cpio.gz"
	# OpenWrt 的 rootfs 里根本没有 /dev/console；内核 console_on_rootfs() 打不开它，
	# PID 1 的 stdin/stdout 就是废的（日志里看不到 /init 任何输出）→ 必须显式写字符设备条目
	python3 "$here/../spi-common/cpio-dev-nodes.py" "$out/initramfs.cpio.gz"
}

cat > "$out/sys-luci.its" <<ITS
/dts-v1/;

/ {
	description = "NSY G68-PLUS rescue system (OpenWrt + LuCI)";
	#address-cells = <1>;

	images {
		kernel-1 {
			description = "Linux 6.6 (iStoreOS) rk3568-nsy-g68-plus";
			data = /incbin/("$out/Image.gz");
			type = "kernel";
			arch = "arm64";
			os = "linux";
			compression = "gzip";
			load = <0x03200000>;
			entry = <0x03200000>;
			hash-1 { algo = "sha256"; };
		};

		fdt-1 {
			description = "rk3568-nsy-g68-plus";
			data = /incbin/("$out/g68.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash-1 { algo = "sha256"; };
		};

		ramdisk-1 {
			description = "OpenWrt 24.10.1 LuCI rootfs";
			data = /incbin/("$out/initramfs.cpio.gz");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			// 不写 compression：U-Boot 会警告 deprecated，内核 initramfs 自己认 gzip 魔数
			hash-1 { algo = "sha256"; };
		};
	};

	configurations {
		default = "config-1";
		config-1 {
			description = "G68 LuCI rescue system";
			kernel = "kernel-1";
			fdt = "fdt-1";
			ramdisk = "ramdisk-1";
			bootargs = "console=ttyS2,1500000 earlycon=uart8250,mmio32,0xfe660000";
		};
	};
};
ITS

command -v mkimage >/dev/null || die "缺 mkimage"

build_fit() {
	pack_cpio
	mkimage -f "$out/sys-luci.its" "$out/sys-luci.itb" > "$out/mkimage.log" 2>&1 || { cat "$out/mkimage.log"; die "mkimage 失败"; }
	python3 - "$out/sys-luci.itb" "$out/Image.gz" "$out/g68.dtb" <<'PY' > "$out/fitpos.txt"
import sys
itb = open(sys.argv[1], "rb").read()
kern = open(sys.argv[2], "rb").read()
dtb = open(sys.argv[3], "rb").read()
kp, dp = itb.find(kern), itb.find(dtb)
assert kp >= 0 and dp >= 0, "FIT 里定位不到内核或 dtb"
print(kp, len(kern), dp, len(dtb))
PY
	read -r _kp _ks _dp _ds < "$out/fitpos.txt"
}

KP=0; KS=0; KSHA=""; DP=0; DS=0; DSHA=""
FIT_OK=0
for round in 1 2 3 4 5 6; do
	write_fit_env "$KP" "$KS" "$KSHA" "$DP" "$DS" "$DSHA"
	build_fit
	[ -n "${_kp:-}" ] && [ -n "${_dp:-}" ] || die "解析 FIT 偏移失败"
	if [ "$_kp" = "$KP" ] && [ "$_ks" = "$KS" ] && [ "$_dp" = "$DP" ] && [ "$_ds" = "$DS" ]; then
		say "FIT 偏移收敛（第 $round 轮）: kernel@$_kp+$_ks  dtb@$_dp+$_ds"
		FIT_OK=1
		break
	fi
	KP="$_kp"; KS="$_ks"; KSHA=$(sha256sum "$out/Image.gz" | awk '{print $1}')
	DP="$_dp"; DS="$_ds"; DSHA=$(sha256sum "$out/g68.dtb" | awk '{print $1}')
done
[ "$FIT_OK" = 1 ] || die "FIT 偏移 6 轮未收敛（initramfs 大小来回抖），检查 /etc/g68-fit.env"
say "initramfs.cpio.gz: $(stat -c%s "$out/initramfs.cpio.gz") 字节"

command -v mkimage >/dev/null || die "缺 mkimage"
mkimage -f "$out/sys-luci.its" "$out/sys-luci.itb" > "$out/mkimage.log" 2>&1 || { cat "$out/mkimage.log"; die "mkimage 失败"; }

# ---------- 5) 守卫：必须装进 U-Boot 的 16MiB 读取窗口 ----------
SZ=$(stat -c%s "$out/sys-luci.itb")
LIMIT=$((0x1000000))
say "sys-luci.itb: $SZ 字节 ($(( SZ / 1024 )) KiB)，窗口 $LIMIT"
[ "$SZ" -le "$LIMIT" ] || die "sys-luci.itb ${SZ} 超过 U-Boot 读取窗口 ${LIMIT}"

# ---------- 6) 产物自检：验**最终 ITB 里的 cpio**（不是目录） ----------
# 目录里有 -x 不等于打包后还有 -x：内核 exec 看的是 cpio 头里的 mode 位。
# v0.1～v0.4 就是漏了这一步 → cpio 里 /init=0644、rootfs 里没有 musl 加载器
# → 上板 "Failed to execute /init (error -13)"（EACCES）→ /sbin/init 又因缺
# PT_INTERP 返回 ENOENT（内核不打日志）→ No working init found → 直接 panic。
# 这里把校验搬进构建脚本本身，谁跑 build-luci.sh 都拦得住（CI 另有一道同样的）。
if [ "${G68_SKIP_VERIFY:-0}" = 1 ]; then
	say "跳过 verify-luci.py（G68_SKIP_VERIFY=1，仅调试用）"
else
	python3 "$here/verify-luci.py" "$out/sys-luci.itb" || die "verify-luci.py 不通过：这个 sys-luci.itb 刷上去会起不来，别发布"
fi

cat > "$out/meta.txt" <<META
sys_itb_size=$SZ
sys_itb_sha256=$(sha256sum "$out/sys-luci.itb" | awk '{print $1}')
kernel_gz_size=$(stat -c%s "$out/Image.gz")
dtb_size=$(stat -c%s "$out/g68.dtb")
initramfs_size=$(stat -c%s "$out/initramfs.cpio.gz")
openwrt_release=${OPENWRT_RELEASE:-24.10.1}
root_pass=$RP
fit_kernel_pos=$KP
fit_kernel_size=$KS
fit_dtb_pos=$DP
fit_dtb_size=$DS
installed_tools=ttyd uhttpd luci procd sfdisk e2fsprogs dnsmasq blockdev resize2fs
spi_offset=0x200000
boot_read_len=0x1000000
META
cat "$out/meta.txt"
say OK
