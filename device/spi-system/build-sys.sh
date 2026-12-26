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

# ---------- 3b) 追加安装器所需用户态工具 ----------
#  内核里已经有 NVMe/PCIe/USB/UAS/SD/EXT4 这些驱动（内建 =y，不需要 .ko），
#  但「分区 / 格式化 / 网页终端 / 鼠标菜单」这些用户态工具得自己塞进来：
#      sfdisk      util-linux 的分区工具（GPT 建表 + 指定 PARTUUID）
#      e2fsprogs   mke2fs/mkfs.ext4（格式化 root/boot 分区）
#      dosfstools  mkfs.vfat（可选，做 FAT 引导分区/给 U 盘用）
#      dialog      whiptail 系 TUI 菜单，--mouse 下 ttyd 浏览器里能鼠标点
#      ttyd        网页终端（xterm.js），把安装向导/命令行暴露成 http
#      dnsmasq     网线直连笔记本时给它发 DHCP（192.168.99.100-200），免手工设 IP
#  直接 apk 装进 rootfs（不需要 chroot，用 apk-tools-static 的 x86_64 版本）。
ADD_PKGS="${ADD_PKGS:-ttyd dialog e2fsprogs sfdisk dosfstools dnsmasq}"
APK_TOOLS_API="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_VER}/main/x86_64"

install_user_tools() {
    command -v curl >/dev/null || die "缺少 curl（下载 apk-tools-static 用）"
    local dir="$out/apk-tools" pkg f
    mkdir -p "$dir"
    f=$(curl -fsSL "$APK_TOOLS_API/" | grep -oE 'apk-tools-static-[0-9][0-9.]*-r[0-9]+\.apk' | sort -u | tail -1 || true)
    [ -n "$f" ] || die "解析不到 apk-tools-static 包名"
    pkg="$dir/$f"
    [ -s "$pkg" ] || curl -fsSL --retry 3 -o "$pkg" "$APK_TOOLS_API/$f" || die "下载 $f 失败"
    rm -rf "$dir/x"; mkdir -p "$dir/x"
    tar -xzf "$pkg" -C "$dir/x" sbin/apk.static 2>/dev/null || die "解不出 apk.static"
    chmod +x "$dir/x/sbin/apk.static"

    mkdir -p "$rootfs/etc/apk/keys"
    printf 'https://dl-cdn.alpinelinux.org/alpine/v%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/v%s/community\n' \
        "$ALPINE_VER" "$ALPINE_VER" > "$rootfs/etc/apk/repositories"

    say "apk add (aarch64 → rootfs): $ADD_PKGS"
    # --allow-untrusted：只用官方 CDN + HTTPS，省掉 alpine-keys 的签名链；--no-scripts 不跑包脚本
    "$dir/x/sbin/apk.static" --root "$rootfs" --arch aarch64 \
        --repositories-file "$rootfs/etc/apk/repositories" \
        --initdb --no-scripts --no-cache --allow-untrusted add $ADD_PKGS >>"$out/apk.log" 2>&1 || {
            tail -30 "$out/apk.log"; die "apk add 失败"; }

    # 用户在装到盘的系统里还能继续 apk add（联网后），所以保留 /lib/apk/db
    for b in usr/bin/ttyd usr/bin/dialog usr/sbin/dnsmasq sbin/sfdisk sbin/mke2fs; do
        [ -x "$rootfs/$b" ] || die "apk 装完缺少 $b（见 $out/apk.log）"
    done
    say "用户态工具就位: ttyd/dialog/sfdisk/e2fsprogs/dosfstools/dnsmasq"
}
install_user_tools

# ---------- 4) 投递 /init + 安装向导 + udhcpc 脚本，并瘦身 ----------
install -m 0755 "$here/init" "$rootfs/init"
mkdir -p "$rootfs/usr/local/bin" "$rootfs/usr/share/udhcpc" \
         "$rootfs/proc" "$rootfs/sys" "$rootfs/dev" "$rootfs/tmp" "$rootfs/mnt" "$rootfs/root" "$rootfs/run"
install -m 0755 "$here/installer.sh" "$rootfs/usr/local/bin/g68-installer.sh"
ln -sf /usr/local/bin/g68-installer.sh "$rootfs/usr/local/bin/g68-installer"
install -m 0755 "$here/udhcpc-default.sh" "$rootfs/usr/share/udhcpc/default.script"
printf '%s\n' "G68-PLUS minimal initramfs / SPI fallback (installer v0.2)" > "$rootfs/etc/motd"
printf '%s\n' '127.0.0.1 localhost g68' > "$rootfs/etc/hosts"

# 去掉用不到的东西（保持 shell 可用：保留 busybox + apk 元数据）
rm -rf "$rootfs/usr/share/man" "$rootfs/usr/share/doc" "$rootfs/usr/share/locale" \
       "$rootfs/var/cache/apk" "$rootfs/lib/apk/db/installed.old" 2>/dev/null || true

# /dev/console 与 /dev/null：**不要**指望打包机上能 mknod（CI 没有 root/fakeroot，
# 这里过去只打了个警告，结果 cpio 里 /dev/console 变成空的普通文件 → 内核把它当 PID1 的
# stdout，/init 的所有输出都看不见，最后 `exec sh` 立刻 EOF 退出 → v0.4 上板
# "Attempted to kill init! exitcode=0x00000000"）。改由 pack_cpio 里的
# cpio-dev-nodes.py 直接把这两个条目写成字符设备（纯 python，不需要 root）。
mkdir -p "$rootfs/dev"

# ---------- 5) 打 cpio.gz + 生成 sys.its ----------
#  注意 --owner 0:0：initramfs 里的文件必须是 root:root，否则在 CI/本机以普通用户
#  打包时会带成 1001:1001（v0.1 就有这个隐患，内核虽能跑但权限语义不对）。
pack_cpio() {
    ( cd "$rootfs" && find . -print0 | sort -z | cpio --null -o -H newc --owner 0:0 2>/dev/null | gzip -9 ) \
        > "$out/initramfs.cpio.gz"
    # /dev/console(c 5 1) 与 /dev/null(c 1 3) 必须是**字符设备**条目：
    # 不是的话内核会把一个空普通文件当 PID 1 的 stdout（详见 cpio-dev-nodes.py 头注释）
    python3 "$here/cpio-dev-nodes.py" "$out/initramfs.cpio.gz"
}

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
			// 不写 compression：U-Boot 会警告 deprecated，内核 initramfs 自己认 gzip 魔数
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

# ---------- 6) FIT ←→ /etc/g68-fit.env 两遍收敛 ----------
#  安装器要把「内核 + dtb」写到目标盘的 /boot，可内核 gz 有 6.4MiB，塞进 initramfs
#  就超 U-Boot 的 16MiB 读取窗口；所以安装器改为**从 SPI flash 里的这份 FIT 里
#  按偏移切出来**。偏移（data 在 FIT 里的字节位置）只有 mkimage 打完包才知道，
#  而把偏移写回 /etc/g68-fit.env 又会改变 FIT 大小 → 循环到不动点为止（一般 2 轮）。
write_fit_env() {
    cat > "$rootfs/etc/g68-fit.env" <<ENV
# 由 device/spi-system/build-sys.sh 生成，勿手改。
# SPI flash 0x200000 处的 sys.itb(FIT) 内部，各分量的字节偏移与校验值。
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

build_fit() {
    pack_cpio
    mkimage -f "$out/sys.its" "$out/sys.itb" > "$out/mkimage.log" 2>&1 || { cat "$out/mkimage.log"; die "mkimage 失败"; }
    python3 - "$out/sys.itb" "$out/Image.gz" "$out/g68.dtb" <<'PY' > "$out/fitpos.txt"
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
say "sys.itb: $(stat -c%s "$out/sys.itb") 字节"

# ---------- 7) 守卫：大小必须装进 U-Boot 的 0x200000..0x1200000 读取窗口 ----------
SZ=$(stat -c%s "$out/sys.itb")
LIMIT=$((0x1000000))
[ "$SZ" -le "$LIMIT" ] || die "sys.itb ${SZ} 字节超过 U-Boot 读取窗口 ${LIMIT} 字节（0x1000000）"

# 落一份安装器可直接吃的 env（meta.txt 里也带上，方便人排查）
cat > "$out/g68-fit.env" <<ENV
FIT_FLASH_OFFSET=0x200000
KERNEL_POS=$KP
KERNEL_SIZE=$KS
KERNEL_SHA256=$KSHA
FDT_POS=$DP
FDT_SIZE=$DS
FDT_SHA256=$DSHA
FDT_NAME=rk3568-nsy-g68-plus.dtb
ENV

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
fit_kernel_pos=$KP
fit_kernel_size=$KS
fit_dtb_pos=$DP
fit_dtb_size=$DS
installed_tools=$ADD_PKGS
META
cat "$out/meta.txt"
say "OK"
