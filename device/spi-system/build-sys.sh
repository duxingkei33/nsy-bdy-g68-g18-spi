#!/usr/bin/env bash
# =============================================================================
#  组装 SPI 兜底最小系统：iStoreOS 编出的 Kernel Image + dtb + Alpine minirootfs
#  → FIT 镜像 sys.itb（.itb 与 .fit 同格式，mkimage 原生支持）
#
#  用法: build-sys.sh <iStoreOS源码目录> <输出目录>
#  产出: <输出目录>/sys.itb, Image.gz, g68.dtb, initramfs.cpio.gz, sys.its, meta.txt
# =============================================================================
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
os=$(realpath -e "${1:?iStoreOS source dir}")
out=$(realpath -m "${2:?output dir}")

say() { echo "[build-sys] $*"; }
die() { echo "[build-sys][FATAL] $*" >&2; exit 1; }

mkdir -p "$out"

# ---------- 1) 找内核产物 ----------
KDIR=$(ls -d "$os"/build_dir/target-*/linux-rockchip_armv8 2>/dev/null | head -1 || true)
[ -n "$KDIR" ] || die "找不到 linux-rockchip_armv8 构建目录（内核还没编？）"

# OpenWrt 的 target/linux/compile（KERNELNAME="Image dtbs"）把产物留在内核树里：
#   <KDIR>/linux-6.6.*/arch/arm64/boot/Image
#   <KDIR>/linux-6.6.*/arch/arm64/boot/dts/rockchip/rk3568-nsy-g68-plus.dtb
# 顶层 $(KDIR)/Image 只有执行 target/linux/install 后才会出现，这里两种都兼容。
IMAGE=""
for c in "$KDIR/Image" "$KDIR"/linux-*/arch/arm64/boot/Image; do
    [ -s "$c" ] && { IMAGE="$c"; break; }
done
DTB=""
for c in "$KDIR/image-rk3568-nsy-g68-plus.dtb" \
         "$KDIR"/linux-*/arch/arm64/boot/dts/rockchip/rk3568-nsy-g68-plus.dtb; do
    [ -s "$c" ] && { DTB="$c"; break; }
done
if [ -z "$IMAGE" ] || [ -z "$DTB" ]; then
    echo "[build-sys] 候选列表:" >&2
    find "$KDIR" -maxdepth 4 \( -name Image -o -name 'Image.gz' -o -name 'image-*.dtb' \
         -o -name 'rk3568-nsy-g68-plus.dtb' \) 2>/dev/null | head -20 >&2
    die "缺少内核产物 (IMAGE=${IMAGE:-空} DTB=${DTB:-空})"
fi
say "kernel: $IMAGE ($(stat -c%s "$IMAGE") 字节)"
say "dtb   : $DTB ($(stat -c%s "$DTB") 字节)"

# ---------- 2) kernel gzip ----------
gzip -9 -c "$IMAGE" > "$out/Image.gz"
cp -f "$DTB" "$out/g68.dtb"
say "Image.gz: $(stat -c%s "$out/Image.gz") 字节"

# ---------- 3) Alpine minirootfs（aarch64）----------
ALPINE_VER="${ALPINE_VER:-3.20}"
ALPINE_FILE="${ALPINE_FILE:-alpine-minirootfs-3.20.3-aarch64.tar.gz}"
BASE_URL="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/releases/aarch64"

tarball="$out/$ALPINE_FILE"
if [ ! -s "$tarball" ]; then
    say "下载 $ALPINE_FILE"
    if ! curl -fsSL --retry 3 --retry-delay 5 -o "$tarball" "$BASE_URL/$ALPINE_FILE"; then
        # 固定文件名 404 时，从目录索引里解析同版本任意 minirootfs
        say "固定版本下载失败，改从目录索引解析"
        ALT=$(curl -fsSL "$BASE_URL/" | grep -oE 'alpine-minirootfs-[0-9.]+-aarch64\.tar\.gz' | sort -u | tail -1 || true)
        [ -n "$ALT" ] || die "无法解析 alpine minirootfs 文件名"
        curl -fsSL --retry 3 --retry-delay 5 -o "$tarball" "$BASE_URL/$ALT" || die "下载 $ALT 失败"
    fi
fi
tar -tzf "$tarball" >/dev/null || die "下载的 minirootfs 不是合法 tar.gz"
say "minirootfs: $(stat -c%s "$tarball") 字节"

rootfs="$out/rootfs"
rm -rf "$rootfs"
mkdir -p "$rootfs"
tar -xzf "$tarball" -C "$rootfs"

# ---------- 4) 投递 /init 与瘦身 ----------
install -m 0755 "$here/init" "$rootfs/init"
mkdir -p "$rootfs/proc" "$rootfs/sys" "$rootfs/dev" "$rootfs/tmp" "$rootfs/mnt" "$rootfs/root"
printf '%s\n' "G68-PLUS minimal initramfs / SPI fallback" > "$rootfs/etc/motd"

# 去掉用不到的东西（保持 shell 可用：保留 busybox + apk 元数据）
rm -rf "$rootfs/usr/share/man" "$rootfs/usr/share/doc" "$rootfs/var/cache/apk" 2>/dev/null || true

# /dev/console 节点（devtmpfs 挂载前的兜底）；无 fakeroot 就用 tar + --owner=0 收尾
if [ -e "$rootfs/dev/console" ] || true; then :; fi
if command -v fakeroot >/dev/null 2>&1; then
    fakeroot sh -c "mkdir -p '$rootfs/dev' && mknod -m 600 '$rootfs/dev/console' c 5 1 2>/dev/null || true; mknod -m 666 '$rootfs/dev/null' c 1 3 2>/dev/null || true"
else
    say "警告: 无 fakeroot，/dev/console 由内核 DEVTMPFS_MOUNT 提供"
fi

# ---------- 5) 打 cpio.gz ----------
( cd "$rootfs" && find . -print0 | sort -z | cpio --null -o -H newc 2>/dev/null | gzip -9 ) > "$out/initramfs.cpio.gz"
say "initramfs.cpio.gz: $(stat -c%s "$out/initramfs.cpio.gz") 字节"

# ---------- 6) 生成 sys.its ----------
cat > "$out/sys.its" <<ITS
/dts-v1/;

/ {
	description = "NSY G68-PLUS minimal initramfs system (SPI fallback)";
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
			hash-1 {
				algo = "sha256";
			};
		};

		fdt-1 {
			description = "rk3568-nsy-g68-plus";
			data = /incbin/("$out/g68.dtb");
			type = "flat_dt";
			arch = "arm64";
			compression = "none";
			hash-1 {
				algo = "sha256";
			};
		};

		ramdisk-1 {
			description = "Alpine minirootfs + /init";
			data = /incbin/("$out/initramfs.cpio.gz");
			type = "ramdisk";
			arch = "arm64";
			os = "linux";
			compression = "gzip";
			hash-1 {
				algo = "sha256";
			};
		};
	};

	configurations {
		default = "config-1";
		config-1 {
			description = "G68 minimal initramfs";
			kernel = "kernel-1";
			fdt = "fdt-1";
			ramdisk = "ramdisk-1";
			bootargs = "console=ttyS2,1500000 earlycon=uart8250,mmio32,0xfe660000";
		};
	};
};
ITS

command -v mkimage >/dev/null || die "缺少 mkimage（apt install u-boot-tools）"
mkimage -f "$out/sys.its" "$out/sys.itb" > "$out/mkimage.log" 2>&1 || { cat "$out/mkimage.log"; die "mkimage 失败"; }
say "sys.itb: $(stat -c%s "$out/sys.itb") 字节"

# ---------- 7) 守卫：大小必须装进 U-Boot 的 0x200000..0x1200000 读取窗口 ----------
SZ=$(stat -c%s "$out/sys.itb")
LIMIT=$((0x1000000))
[ "$SZ" -le "$LIMIT" ] || die "sys.itb ${SZ} 字节超过 U-Boot 读取窗口 ${LIMIT} 字节（0x1000000）"

cat > "$out/meta.txt" <<META
sys_itb_size=$SZ
sys_itb_sha256=$(sha256sum "$out/sys.itb" | awk '{print $1}')
kernel_image_size=$(stat -c%s "$IMAGE")
kernel_gz_size=$(stat -c%s "$out/Image.gz")
initramfs_size=$(stat -c%s "$out/initramfs.cpio.gz")
dtb_size=$(stat -c%s "$out/g68.dtb")
spi_offset=0x200000
boot_read_len=0x1000000
boot_load_addr=0x10000000
META
cat "$out/meta.txt"
say "OK"
