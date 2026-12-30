#!/bin/sh
# =============================================================================
#  NSY G68-PLUS (RK3568) —— SPI 应急系统 · 磁盘安装核心（**库**，无界面）
#
#  谁在用：
#     · /usr/sbin/g68-install（LuCI「系统安装」页 + 串口 CLI）source 它拿 install_core
#     · 装好的系统里 /usr/local/bin/g68-installer.sh 也只是这份库的副本
#
#  install_core <盘名> <boot_uuid> <root_uuid>
#      GPT（p1 256MiB /boot + p2 剩余 /）→ mke2fs → 从 SPI flash 的 FIT 里按偏移
#      取内核/dtb（sha256 校验）→ 拷当前 rootfs → 写 fstab + extlinux.conf → sync
#      返回 0 成功；非 0：11 sfdisk / 12 分区节点 / 13 mkfs / 14 挂载 / 15 拷 rootfs
#                        20 写内核(install_kernel 的码) / 21-22 校验产物
#      进度写 "PROGRESS n/6 xxx" 到 $LOG，供 LuCI 每 3 秒轮询。
#
#  装完**不动 SPI、不写 bootloader**：U-Boot bootstd 扫 usb→mmc0→nvme 时读盘上的
#  /boot/extlinux/extlinux.conf 自己引导。
#
#  ⚠ 整盘擦除。调用方必须先让用户明确确认（LuCI 页面那一下「确认擦除…」）。
# =============================================================================
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export TERM="${TERM:-xterm-256color}"

FITENV=/etc/g68-fit.env     # build-luci.sh 生成：FIT 里 kernel/dtb 的字节偏移
TGT=/mnt/g68-target         # 目标 root 分区挂载点
BOOTPARTSZ=256MiB
LOG=/tmp/g68-installer.log

log() { echo "$(date '+%H:%M:%S' 2>/dev/null) $*" >> "$LOG"; }

# ---------------------------------------------------------------------------
#  带超时的子命令（busybox 里**没有 timeout 命令**，别用 timeout）
#
#  为什么非得自己实现：rootfs 里实测 `command -v timeout` 是空的 —— v0.6.3 写的
#  `timeout 5 mount …` 在板上就是裸 `mount …`。U 盘/坏盘上 mount 或 blkid 卡进 D 状态
#  时脚本再也走不下去（rpcd file.exec 只能等 120 秒再 SIGKILL），网页那边看到的就是
#  「一直转圈 / Loading view…」。
#
#  三条规矩（都是踩过的坑，别改）：
#    · 子进程 stdout/stderr **一律重定向到文件或 /dev/null** —— 不能让卡住的孤儿进程
#      攥着 rpcd 的 stdout 管道，那样脚本就算退出了 rpcd 也读不到 EOF，一样卡死；
#    · 到点只 kill，**绝不 wait**（D 状态的进程 kill 不掉，wait 会把主进程一起卡死）；
#    · 返回 0 = 正常结束且退出码 0；1 = 超时或失败（输出文件里是已经拿到的部分结果）。
# ---------------------------------------------------------------------------
tmo_run() {   # tmo_run <超时秒> <输出文件> <命令...>
    _tt="$1"; _to="$2"; shift 2
    "$@" </dev/null >"$_to" 2>/dev/null &
    _tp=$!
    _ts=$(date +%s 2>/dev/null || echo 0)
    while kill -0 "$_tp" 2>/dev/null; do
        if [ $(( $(date +%s 2>/dev/null || echo 0) - _ts )) -ge "$_tt" ]; then
            kill "$_tp" 2>/dev/null
            sleep 0.2 2>/dev/null || true
            kill -9 "$_tp" 2>/dev/null
            return 1
        fi
        sleep 0.2 2>/dev/null || sleep 1
    done
    wait "$_tp" 2>/dev/null
    _trc=$?
    [ "$_trc" = 0 ] || return 1
    return 0
}

# blkid 也要设超时：坏盘/半挂的 U 盘上 blkid 读块设备会卡住，`list` 跟着卡 → 页面转圈
blkid_type() {   # blkid_type <设备> → 文件系统类型（超时/读不出返回空）
    _bo=/tmp/g68-blkid.$$
    if tmo_run "${G68_BLKID_TIMEOUT:-2}" "$_bo" blkid "$1"; then
        sed -n 's/.*TYPE="\([^"]*\)".*/\1/p' "$_bo" 2>/dev/null | head -1
    fi
    rm -f "$_bo"
}

# ---------------------------------------------------------------------------
#  块设备枚举（只认 sd* / nvme*n* / mmcblk*）
# ---------------------------------------------------------------------------
disk_desc() {
    n="$1"
    sz=$(cat "/sys/block/$n/size" 2>/dev/null || echo 0)
    gib=$(awk -v s="$sz" 'BEGIN { printf "%.1f", s / 2097152 }')
    model=$(tr -s ' \n' '  ' < "/sys/block/$n/device/model" 2>/dev/null)
    [ -n "$model" ] || model="未知型号"
    np=0
    parts=""
    for p in /sys/block/"$n"/"$n"p* /sys/block/"$n"/"$n"[0-9]*; do
        [ -d "$p" ] || continue
        np=$((np + 1))
        pn=${p##*/}
        psz=$(cat "$p/size" 2>/dev/null || echo 0)
        pgb=$(awk -v s="$psz" 'BEGIN { if (s/2048 >= 1024) printf "%.0fG", s/2097152; else printf "%.0fM", s/2048 }')
        pfst=$(blkid_type "/dev/$pn")
        parts="$parts ${pn}(${pgb},${pfst:-未知})"
    done
    if [ "$np" = 0 ]; then tbl="空盘/无分区表"; else tbl="$np 个分区:$parts"; fi
    echo "${gib} GiB · ${model} · ${tbl}"
}

part_dev() {    # part_dev <盘名> <分区号> → 内核的命名规则：盘名末尾是数字才加 p
    case "$1" in
        *[0-9]) echo "/dev/${1}p$2" ;;
        *)      echo "/dev/${1}$2" ;;
    esac
}

wait_block() {  # 等分区节点出现（devtmpfs 自己会建，最多等 ~12s）
    i=0
    while [ ! -b "$1" ] && [ "$i" -lt 24 ]; do
        sleep 0.5
        i=$((i + 1))
    done
    [ -b "$1" ]
}

newuuid() {     # 随机 GPT 分区 UUID（大写，与 sfdisk 存进 GPT 的大小写一致，root=PARTUUID= 直接对得上）
    dd if=/dev/urandom bs=16 count=1 2>/dev/null | od -An -tx1 | tr -d ' \n' |
        awk '{ printf "%s-%s-4%s-8%s-%s", substr($0,1,8), substr($0,9,4), substr($0,14,3), substr($0,18,3), substr($0,21,12) }' |
        tr 'a-f' 'A-F'
}

# ---------------------------------------------------------------------------
#  SPI flash 访问：dts 里 sfc 的 fixed-partitions 有 label=g68sys（0x200000, 16MiB）
# ---------------------------------------------------------------------------
resolve_mtd() {
    MTD_DEV=""
    MTD_BASE=0
    for f in /sys/class/mtd/mtd*/name; do
        [ -r "$f" ] || continue
        if [ "$(cat "$f" 2>/dev/null)" = "g68sys" ]; then
            MTD_DEV="/dev/$(basename "$(dirname "$f")")"
            MTD_BASE=0
            return 0
        fi
    done
    # 退路：没有分区表但 /dev/mtd0 是整片 32MiB 时，FIT 在 0x200000
    if [ -b /dev/mtd0 ]; then
        sz=$(cat /sys/class/mtd/mtd0/size 2>/dev/null || echo 0)
        if [ "$sz" = "33554432" ]; then
            MTD_DEV=/dev/mtd0
            MTD_BASE=$((0x200000))
            return 0
        fi
    fi
    return 1
}

flash_read() {  # flash_read <偏移> <长度> <输出文件>
    if dd if="$MTD_DEV" of="$3" bs=64k iflag=skip_bytes,count_bytes skip="$1" count="$2" 2>/dev/null; then
        [ "$(wc -c < "$3" | tr -d ' ')" = "$2" ] && return 0
    fi
    # 退路：整段读出再切（16MiB SPI NOR 约几秒）
    dd if="$MTD_DEV" of=/tmp/g68-fit.bin bs=64k 2>/dev/null || return 1
    tail -c "+$(( $1 + 1 ))" /tmp/g68-fit.bin | head -c "$2" > "$3"
    [ "$(wc -c < "$3" | tr -d ' ')" = "$2" ]
}

# ---------------------------------------------------------------------------
#  把内核 Image + dtb 从 SPI 的 FIT 里取出来写到目标盘 /boot
#    返回值: 0 成功 / 2 找不到 mtd / 3 读 flash 失败 / 4 校验不符 / 5 解压失败
# ---------------------------------------------------------------------------
install_kernel() {   # $1 = 目标盘 boot 分区挂载点
    bd="$1/boot"
    mkdir -p "$bd"
    [ -f "$FITENV" ] || { log "缺 $FITENV"; return 3; }
    # shellcheck disable=SC1090
    . "$FITENV"
    resolve_mtd || { log "找不到 SPI flash 的 mtd 分区(g68sys)"; return 2; }
    log "mtd=$MTD_DEV base=$MTD_BASE kernel@$KERNEL_POS+$KERNEL_SIZE dtb@$FDT_POS+$FDT_SIZE"

    flash_read "$((MTD_BASE + KERNEL_POS))" "$KERNEL_SIZE" /tmp/g68-kernel.gz || return 3
    got=$(sha256sum /tmp/g68-kernel.gz | awk '{print $1}')
    [ "$got" = "$KERNEL_SHA256" ] || { log "kernel sha256 不符: $got != $KERNEL_SHA256"; return 4; }
    gzip -dc /tmp/g68-kernel.gz > "$bd/Image" || return 5
    rm -f /tmp/g68-kernel.gz

    flash_read "$((MTD_BASE + FDT_POS))" "$FDT_SIZE" "$bd/$FDT_NAME" || return 3
    got=$(sha256sum "$bd/$FDT_NAME" | awk '{print $1}')
    [ "$got" = "$FDT_SHA256" ] || { log "dtb sha256 不符: $got != $FDT_SHA256"; return 4; }
    return 0
}

kernel_err_text() {
    case "$1" in
        2) echo "找不到 SPI flash 的 mtd 分区（/proc/mtd 里应有 g68sys）。" ;;
        3) echo "读取 SPI flash 失败（$MTD_DEV 读不出 $FITENV 里记录的长度）。" ;;
        4) echo "从 flash 取到的内核/dtb 与构建时的 sha256 不一致 —— 拒绝写入，避免装了坏内核。" ;;
        5) echo "内核 gunzip 解压失败。" ;;
        *) echo "未知错误 $1" ;;
    esac
}

# ---------------------------------------------------------------------------
#  核心安装流程
# ---------------------------------------------------------------------------
progress() { echo "PROGRESS $1" >> "$LOG"; }

# ---------------------------------------------------------------------------
#  v0.6.12：耗时命令的「心跳」——真机反馈：点「新建分区并格式化」后页面只有一行
#  「已开始新建分区：50000 MiB …」，之后日志不动，用户以为卡死/不知道完成没有。
#  mke2fs 格式化 50 GiB（-I 4096 的 inode 表很大）真要跑几十秒到几分钟，
#  e2fsck/resize2fs 同样久 —— 所以边跑边把「已跑几秒、该盘写了多少」写进日志，
#  网页每 3 秒轮询 log_tail 就能看到实时进展。
# ---------------------------------------------------------------------------
disk_written_sectors() {   # disk_written_sectors <盘名> → 该盘累计写入扇区（512B）
    awk '{print $7}' "${G68_SYSFS:-/sys}/block/$1/stat" 2>/dev/null || echo 0
}

beat_run() {   # beat_run <盘名> <说明> <命令...> —— 每 2 秒写一行心跳；rc = 命令的退出码
    _bdisk="${1:-}"; _bdesc="${2:-命令}"; shift 2
    "$@" >>"$LOG" 2>&1 &
    _bp=$!
    _b0=$(date +%s 2>/dev/null || echo 0)
    _bw0=$(disk_written_sectors "$_bdisk")
    while kill -0 "$_bp" 2>/dev/null; do
        sleep 2
        kill -0 "$_bp" 2>/dev/null || break
        _bnow=$(date +%s 2>/dev/null || echo 0)
        _bel=$(( _bnow - _b0 ))
        _bw=$(disk_written_sectors "$_bdisk")
        case "$_bw" in ''|*[!0-9]*) _bw=0 ;; esac
        case "$_bw0" in ''|*[!0-9]*) _bw0=0 ;; esac
        log "⏳ ${_bdesc}：已跑 ${_bel} 秒（该盘已写 $(( (_bw - _bw0) / 2048 )) MiB）—— 仍在进行，别断电"
    done
    wait "$_bp" 2>/dev/null
}

install_core() {
    _pick="$1"; _buuid="$2"; _ruuid="$3"
    _dev="/dev/$_pick"
    _p1=$(part_dev "$_pick" 1); _p2=$(part_dev "$_pick" 2)
    log "install_core target=$_dev p1=$_p1 p2=$_p2 boot_uuid=$_buuid root_uuid=$_ruuid"

    progress "1/6 partition"
    printf 'label: gpt\nsize=%s, type=linux, name=boot, uuid=%s\nsize=+, type=linux, name=root, uuid=%s\n' \
        "$BOOTPARTSZ" "$_buuid" "$_ruuid" > /tmp/g68-sfdisk.plan
    if ! sfdisk --wipe always --wipe-partitions always "$_dev" < /tmp/g68-sfdisk.plan >>"$LOG" 2>&1; then
        log "sfdisk 失败"; return 11
    fi
    wait_block "$_p1" || { log "分区 $_p1 没出现"; return 12; }
    wait_block "$_p2" || { log "分区 $_p2 没出现"; return 12; }

    progress "2/6 mkfs"
    mke2fs -F -q -L boot "$_p1" >>"$LOG" 2>&1 || { log "mke2fs $_p1 失败"; return 13; }
    mke2fs -F -q -L g68root "$_p2" >>"$LOG" 2>&1 || { log "mke2fs $_p2 失败"; return 13; }

    progress "3/6 mount"
    mkdir -p "$TGT"
    mount -t ext4 "$_p2" "$TGT" >>"$LOG" 2>&1 || { log "挂 $_p2 失败"; return 14; }
    mkdir -p "$TGT/boot"
    mount -t ext4 "$_p1" "$TGT/boot" >>"$LOG" 2>&1 || { log "挂 $_p1 失败"; return 14; }

    progress "4/6 copy-rootfs"
    for d in bin sbin usr lib etc root var home opt srv media init; do
        [ -e "/$d" ] || continue
        cp -a "/$d" "$TGT/" >>"$LOG" 2>&1 || { log "拷 /$d 失败"; return 15; }
    done
    mkdir -p "$TGT/proc" "$TGT/sys" "$TGT/dev" "$TGT/tmp" "$TGT/mnt" "$TGT/run"

    progress "5/6 kernel"
    install_kernel "$TGT/boot"; _krc=$?
    [ "$_krc" = 0 ] || { log "install_kernel 失败 rc=$_krc"; return 20; }

    progress "6/6 bootloader-config"
    {
        echo "PARTUUID=$_ruuid  /       ext4  defaults,noatime  0 1"
        echo "PARTUUID=$_buuid  /boot   ext4  defaults,noatime  0 2"
    } > "$TGT/etc/fstab"

    mkdir -p "$TGT/boot/extlinux"
    {
        echo "# G68 应急系统 · 由安装器生成"
        echo "DEFAULT g68"
        echo "TIMEOUT 30"
        echo "PROMPT 0"
        echo
        echo "LABEL g68"
        echo "    KERNEL /boot/Image"
        echo "    FDT /boot/${FDT_NAME:-rk3568-nsy-g68-plus.dtb}"
        echo "    APPEND root=PARTUUID=$_ruuid rootwait rw console=ttyS2,1500000n8 init=/init"
    } > "$TGT/boot/extlinux/extlinux.conf"

    [ -s "$TGT/boot/boot/Image" ] || { log "目标盘上没有写出 Image"; return 21; }
    [ -s "$TGT/boot/extlinux/extlinux.conf" ] || { log "目标盘上没有写出 extlinux.conf"; return 22; }
    IMG_SZ=$(wc -c < "$TGT/boot/boot/Image" 2>/dev/null || echo 0)

    sync
    umount "$TGT/boot" >>"$LOG" 2>&1 || true
    umount "$TGT" >>"$LOG" 2>&1 || true
    progress "done"
    return 0
}

# 只加载函数不跑任何界面（g68-install 就是这么用的）
if [ "${1:-}" = "--lib" ] || [ "${G68_INSTALLER_LIB:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi
