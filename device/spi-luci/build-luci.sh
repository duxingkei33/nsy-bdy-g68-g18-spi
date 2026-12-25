#!/usr/bin/env bash
# =============================================================================
#  B 方案：SPI 应急系统（OpenWrt + LuCI）—— 组装 sys-luci.itb
#    kernel Image.gz + dtb 来自 iStoreOS 编译产物
#    rootfs = OpenWrt 24.10.1 官方 aarch64 包（luci-rootfs.py 拼装）+ device/spi-luci/files 覆盖
#
#  用法: build-luci.sh <iStoreOS源码目录> <输出目录>
#  产出: <输出目录>/sys-luci.itb, meta.txt
# =============================================================================
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
os=$(realpath -e "${1:?iStoreOS source dir}")
out=$(realpath -m "${2:?output dir}")
mkdir -p "$out"

say() { echo "[build-luci] $*"; }
die() { echo "[build-luci][FATAL] $*" >&2; exit 1; }

# ---------- 1) 内核产物（与 A 方案同一个内核）----------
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

# ---------- 2) 拼 rootfs ----------
python3 "$here/luci-rootfs.py" "$out/luci-rootfs" --cache "$out/ipk-cache" \
    --files "$here/files" --root-pass "${G68_ROOT_PASS:-g68rescue}"
ROOTFS="$out/luci-rootfs/rootfs"
[ -x "$ROOTFS/sbin/init" ] || die "rootfs 里没有 /sbin/init"
[ -x "$ROOTFS/usr/bin/ttyd" ] || die "rootfs 里没有 ttyd"
[ -f "$ROOTFS/www/cgi-bin/luci" ] || die "rootfs 里没有 LuCI cgi"

# 版本标记 + 口令提示（串口 banner / 登录提示都用它）
{
    echo "build=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
    echo "openwrt-release=${OPENWRT_RELEASE:-24.10.1}"
    echo "root-pass=${G68_ROOT_PASS:-g68rescue}"
} > "$ROOTFS/etc/g68-release"
printf '%s\n' "${G68_ROOT_PASS:-g68rescue}" > "$ROOTFS/etc/g68-pass"
chmod 600 "$ROOTFS/etc/g68-pass"

# ---------- 3) 打 cpio.gz ----------
( cd "$ROOTFS" && find . -print0 | sort -z | cpio --null -o -H newc --owner 0:0 2>/dev/null | gzip -9 ) \
    > "$out/initramfs.cpio.gz"
say "initramfs.cpio.gz: $(stat -c%s "$out/initramfs.cpio.gz") 字节"

# ---------- 4) FIT ----------
cat > "$out/sys-luci.its" <<ITS
/dts-v1/;

/ {
	description = "NSY G68-PLUS rescue system (OpenWrt + LuCI)";
	#address-cells = <1>;

	images {
		kernel-1 {
			description = "Linux 6.6 (iStoreOS) rk3568-nsy-g68-plus";
			data = /incbin(("$out/Image.gz"));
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
			data = /incbin(("$out/g68.dtb"));
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash-1 { algo = "sha256"; };
		};

		ramdisk-1 {
			description = "OpenWrt 24.10.1 LuCI rootfs";
			data = /incbin(("$out/initramfs.cpio.gz"));
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			compression = "gzip";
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
mkimage -f "$out/sys-luci.its" "$out/sys-luci.itb" > "$out/mkimage.log" 2>&1 || { cat "$out/mkimage.log"; die "mkimage 失败"; }

# ---------- 5) 守卫：必须装进 U-Boot 的 16MiB 读取窗口 ----------
SZ=$(stat -c%s "$out/sys-luci.itb")
LIMIT=$((0x1000000))
say "sys-luci.itb: $SZ 字节 ($(( SZ / 1024 )) KiB)，窗口 $LIMIT"
[ "$SZ" -le "$LIMIT" ] || die "sys-luci.itb ${SZ} 超过 U-Boot 读取窗口 ${LIMIT}"

cat > "$out/meta.txt" <<META
sys_itb_size=$SZ
sys_itb_sha256=$(sha256sum "$out/sys-luci.itb" | awk '{print $1}')
kernel_gz_size=$(stat -c%s "$out/Image.gz")
dtb_size=$(stat -c%s "$out/g68.dtb")
initramfs_size=$(stat -c%s "$out/initramfs.cpio.gz")
openwrt_release=${OPENWRT_RELEASE:-24.10.1}
root_pass=${G68_ROOT_PASS:-g68rescue}
spi_offset=0x200000
boot_read_len=0x1000000
META
cat "$out/meta.txt"
say OK
