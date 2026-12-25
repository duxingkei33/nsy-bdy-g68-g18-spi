#!/bin/sh
# =============================================================================
#  NSY G68-PLUS (RK3568) —— SPI 应急系统 · 磁盘安装向导
#
#  跑在 SPI 里的 Alpine 最小系统（initramfs）中，也可以装好后在磁盘系统里再跑：
#     · 网页：  http://<板子IP>/      ttyd + dialog --mouse，浏览器里可鼠标点选（80 端口，不用带后缀）
#     · 串口：  g68-installer.sh        TTL UART2 1500000 8-N-1
#
#  流程照 Armbian installer（detect → plan → confirm → install）：
#     点选磁盘 → 点选「确认擦除」(默认光标在返回) → GPT(boot 256MiB + root 剩余) → mke2fs
#     → 从 SPI flash 里的 FIT 取内核/dtb（sha256 校验）→ 拷当前 rootfs
#     → 写 /etc/fstab + /boot/extlinux/extlinux.conf → sync → 重启
#  装完**不动 SPI、不写 bootloader**：U-Boot bootstd 扫 usb→mmc0→nvme 时自己引导。
#
#  ⚠ 安装会整盘擦除目标盘。所有危险动作都要点一次「确认擦除」才会执行，默认项是取消。
# =============================================================================
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export TERM="${TERM:-xterm-256color}"

FITENV=/etc/g68-fit.env     # build-sys.sh 生成：FIT 里 kernel/dtb 的字节偏移
TGT=/mnt/g68-target         # 目标 root 分区挂载点
BOOTPARTSZ=256MiB
LOG=/tmp/g68-installer.log

DLG="dialog --colors --no-shadow --mouse --ok-label 确定 --cancel-label 返回"

log() { echo "$(date '+%H:%M:%S' 2>/dev/null) $*" >> "$LOG"; }

info()    { $DLG --title "$1" --msgbox "$2" 20 76; }
confirm() { $DLG --title "$1" --yesno "$2" 16 76; }
input()   { $DLG --title "$1" --inputbox "$2" 14 76 "$3"; }
busy()    { $DLG --title "安装中" --infobox "$1" 8 68; }

# 点击式确认：菜单里两项「返回」/「确认擦除」，光标默认停在「返回」，
# 必须用鼠标（或方向键+回车）点到确认那行才会真动盘 —— 不用手输盘名。
confirm_wipe_click() {   # side effect: <盘名> <说明文本>
    _pick="$1"; _note="$2"
    _ch=$( $DLG --title "确认擦除 · /dev/$_pick" --menu "$_note" 0 0 0 \
        "cancel" "返回（不做任何改动）" \
        "wipe"   "❗ 确认擦除整个 /dev/$_pick 并按下述方案写入" ) || return 1
    [ "$_ch" = "wipe" ]
}

# ---------------------------------------------------------------------------
#  块设备枚举（只认 sd* / nvme*n* / mmcblk*，与 Armbian detect 口径一致）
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
        pfst=$(blkid "/dev/$pn" 2>/dev/null | sed -n 's/.*TYPE="\([^"]*\)".*/\1/p')
        parts="$parts ${pn}(${pgb},${pfst:-未知})"
    done
    if [ "$np" = 0 ]; then tbl="空盘/无分区表"; else tbl="$np 个分区:$parts"; fi
    echo "${gib} GiB · ${model} · ${tbl}"
}

disks_pairs() {
    for d in /sys/block/*; do
        n=${d##*/}
        case "$n" in
            sd*|nvme[0-9]n[0-9]|mmcblk[0-9]) ;;
            *) continue ;;
        esac
        echo "$n"
        echo "$(disk_desc "$n")"
    done
}

# dialog 的 --menu 需要「标签 描述」成对出现。磁盘型号里带空格，不能用
# $(disks_pairs) 展开（会被拆词），这里用 set -- 逐项引号入参。
menu_disks() {      # menu_disks <标题> <提示语>  →  stdout 输出被选中的盘名
    t="$1"; p="$2"
    set --
    for d in /sys/block/*; do
        n=${d##*/}
        case "$n" in
            sd*|nvme[0-9]n[0-9]|mmcblk[0-9]) ;;
            *) continue ;;
        esac
        set -- "$@" "$n" "$(disk_desc "$n")"
    done
    [ $# -gt 0 ] || return 1
    $DLG --title "$t" --menu "$p" 0 0 0 "$@"
}

menu_parts() {      # menu_parts <标题> <提示语>  →  stdout 输出被选中的分区名
    t="$1"; p="$2"
    set --
    for b in /sys/block/*/*; do
        n=${b##*/}
        case "$n" in
            sd*[0-9]|nvme*n[0-9]p[0-9]*) ;;
            mmcblk[0-9]p[0-9]*) ;;
            *) continue ;;
        esac
        fst=$(blkid "/dev/$n" 2>/dev/null | sed 's/.*TYPE="\([^"]*\)".*/\1/')
        set -- "$@" "$n" "/dev/$n  ${fst:-未知文件系统}"
    done
    [ $# -gt 0 ] || return 1
    $DLG --title "$t" --menu "$p" 0 0 0 "$@"
}

part_dev() {    # part_dev <盘名> <分区号> → /dev/xxx
    case "$1" in
        nvme*|mmcblk*) echo "/dev/${1}p$2" ;;
        *)             echo "/dev/${1}$2" ;;
    esac
}

wait_block() {  # 等 emmc/nvme 分区节点出现，最多 ~12s
    i=0
    while [ ! -b "$1" ] && [ "$i" -lt 24 ]; do
        [ "$i" = 4 ] && mdev -s 2>/dev/null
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
        2) echo "找不到 SPI flash 的 mtd 分区（/proc/mtd 里应有 g68sys）。\n内核 dts 的 sfc 没起来 → 这份 initramfs 不该出现这种情况，请把 /proc/mtd 内容发回来。" ;;
        3) echo "读取 SPI flash 失败（$MTD_DEV 读不出 $FITENV 里记录的长度）。" ;;
        4) echo "从 flash 取到的内核/dtb 与构建时的 sha256 不一致 —— 拒绝写入，避免装了坏内核。" ;;
        5) echo "内核 gunzip 解压失败。" ;;
        *) echo "未知错误 $1" ;;
    esac
}

# ---------------------------------------------------------------------------
#  步骤执行器：命令输出全部进日志，失败弹日志尾部
# ---------------------------------------------------------------------------
step() {    # step <标题> <命令...>
    t="$1"; shift
    echo "=== [$t] $*" >> "$LOG"
    if ! "$@" >> "$LOG" 2>&1; then
        $DLG --title "失败 · $t" --msgbox "命令失败: $t\n\n日志尾部:\n$(tail -n 12 "$LOG" 2>/dev/null)" 24 78
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
#  核心安装流程（无对话框；安装向导和 g68-install CLI 共用）
#    install_core <盘名> <boot_uuid> <root_uuid>
#    返回 0 成功；非 0：11 sfdisk / 12 分区节点 / 13 mkfs / 14 挂载
#                  15 拷 rootfs / 20 写内核(install_kernel 的码) / 21-22 校验产物
#    失败细节都写进 $LOG，进度写 "PROGRESS n/6 xxx" 供 CLI/LuCI 轮询
# ---------------------------------------------------------------------------
progress() { echo "PROGRESS $1" >> "$LOG"; }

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
        echo "# G68 应急系统 · 由安装向导生成"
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

# ---------------------------------------------------------------------------
#  主功能：把应急系统装到目标盘
# ---------------------------------------------------------------------------
install_wizard() {
    for t in sfdisk mke2fs sha256sum gzip dd awk; do
        if ! command -v "$t" >/dev/null 2>&1; then
            info "缺少工具" "当前系统里没有 $t，无法安装。\n请确认刷的是带安装器的 SPI 镜像（v0.2+）。"
            return 1
        fi
    done

    # ---- detect ----
    pick=$( menu_disks "第 1 步 · 选择目标磁盘" "要装到哪块盘？（整盘会被擦除）" ) || return 0
    [ -n "$pick" ] || return 0
    dev="/dev/$pick"

    # ---- confirm（纯鼠标点击，不用手输盘名）----
    if ! confirm_wipe_click "$pick" "\
⚠ \\Z1以下操作会整盘擦除 /dev/$pick\\Z0，数据不可恢复。

    目标盘:  /dev/$pick
    扫描到:  $(disk_desc "$pick")

分区方案（GPT）:
    p1  256 MiB   ext4   /boot   extlinux.conf + Image + dtb
    p2  剩余全部  ext4   /      应急系统 rootfs

（默认光标停在「返回」，点上面那行才会真擦）"; then
        info "已取消" "未做任何改动。"
        return 0
    fi

    busy_msg="正在分区 + 格式化 /dev/$pick ..."
    busy "$busy_msg"

    p1=$(part_dev "$pick" 1)
    p2=$(part_dev "$pick" 2)
    root_uuid=$(newuuid)
    boot_uuid=$(newuuid)
    log "install target=$dev p1=$p1 p2=$p2 root_uuid=$root_uuid boot_uuid=$boot_uuid"

    # ---- plan + partition + mkfs + 拷 rootfs + 内核/dtb + fstab + extlinux ----
    #      全在 install_core 里（和 g68-install CLI 共用同一套逻辑）
    install_core "$pick" "$boot_uuid" "$root_uuid"
    _rc=$?
    if [ "$_rc" != 0 ]; then
        umount "$TGT/boot" >>"$LOG" 2>&1 || true
        umount "$TGT" >>"$LOG" 2>&1 || true
        _why=""
        [ "$_rc" = 20 ] && _why="\n\n$(kernel_err_text "$_rc")"
        $DLG --title "失败（码 $_rc）" --msgbox "安装失败$_why\n\n日志尾部:\n$(tail -n 14 "$LOG" 2>/dev/null)" 24 80
        return 1
    fi

    img_sz="${IMG_SZ:-0}"
    $DLG --title "安装完成" --msgbox "\
\Z2安装成功\Z0  ——  /dev/$pick 现在可以从 U-Boot 直接引导了。

    /dev/$pick
      p1  ext4  PARTUUID=$boot_uuid    /boot
      p2  ext4  PARTUUID=$root_uuid    /
    /boot/boot/Image            $(( img_sz / 1024 )) KiB
    /boot/boot/$FDT_NAME
    /boot/extlinux/extlinux.conf

下一步：重启（或断电再上电）。U-Boot 按 usb → mmc0 → nvme 的顺序扫描，
会从这块盘上的 extlinux.conf 起内核，root 挂 p2，跑 /init（网页向导 + 串口 shell）。
SPI 里的这套系统不动，留作兜底。" 22 78

    if confirm "重启？" "现在重启进入刚装好的系统？"; then
        sync
        reboot -f
    fi
    return 0
}

# ---------------------------------------------------------------------------
#  写现成系统镜像（OpenWrt / iStoreOS / fnOS 的 .img 或 .img.gz）
# ---------------------------------------------------------------------------
image_wizard() {
    pick=$( menu_disks "写入现成系统镜像 · 选择目标磁盘" "整盘会被镜像覆盖（包含镜像自带的分区表）" ) || return 0
    [ -n "$pick" ] || return 0
    # 镜像来源：能扫描到本地镜像就点选（/mnt 下），否则再手输 URL
    set --
    for f in /mnt/*.img /mnt/*.img.gz /mnt/*.img.xz /mnt/*.gz; do
        [ -f "$f" ] || continue
        set -- "$@" "$f" "$(du -h "$f" 2>/dev/null | cut -f1)  $f"
    done
    if [ $# -gt 0 ]; then
        set -- "$@" "url" "手动输入 http(s):// 地址"
        src=$( $DLG --title "镜像来源" --menu "点选一个本地镜像（/mnt 里扫到的），或选手动输入" 0 0 0 "$@" ) || return 0
        if [ "$src" = "url" ]; then
            src=$( $DLG --title "镜像地址" --inputbox "输入 .img / .img.gz 的 http(s) 地址:" 10 78 "http://" ) || return 0
        fi
    else
        src=$( $DLG --title "镜像来源" --inputbox \
"输入 .img / .img.gz 的地址，两种都行：

    http(s)://.../iStoreOS-rk3568-xxx.img.gz
    /mnt/xxx.img             （先在第 4 项里把放镜像的分区挂到 /mnt）

注意：只适用于**自带 U-Boot extlinux 引导**的 Rockchip 镜像；
      写完若 U-Boot 扫不到 extlinux.conf，就得用厂商的烧写流程。" 18 78 \
            "http://" ) || return 0
    fi
    [ -n "$src" ] || return 0

    if ! confirm_wipe_click "$pick" "\
⚠ \\Z1/dev/$pick 会被镜像整盘覆盖\\Z0。

来源:  $src
扫描到: $(disk_desc "$pick")

（默认光标停在「返回」，点下面那行才会开始写盘）"; then
        info "已取消" "未做任何改动。"; return 0
    fi

    dev="/dev/$pick"
    busy "正在写入 /dev/$pick（可能需要几分钟）..."
    case "$src" in
        http://*|https://*)
            case "$src" in
                *.gz) wget -q -O - "$src" 2>>"$LOG" | gzip -dc | dd of="$dev" bs=1M >>"$LOG" 2>&1 ;;
                *)    wget -q -O - "$src" 2>>"$LOG" | dd of="$dev" bs=1M >>"$LOG" 2>&1 ;;
            esac
            rc=$?
            ;;
        *)
            [ -f "$src" ] || { info "失败" "找不到本地文件 $src"; return 1; }
            case "$src" in
                *.gz) gzip -dc "$src" | dd of="$dev" bs=1M >>"$LOG" 2>&1; rc=$? ;;
                *)    dd if="$src" of="$dev" bs=1M >>"$LOG" 2>&1; rc=$? ;;
            esac
            ;;
    esac
    sync
    if [ "$rc" != 0 ]; then
        $DLG --title "失败" --msgbox "写入失败（rc=$rc）：\n\n$(tail -n 12 "$LOG")" 24 78
        return 1
    fi
    if confirm "写入完成" "镜像已写入 /dev/$pick。\n\n是否立即重启试引导？"; then sync; reboot -f; fi
    return 0
}

# ---------------------------------------------------------------------------
#  其它菜单项
# ---------------------------------------------------------------------------
dev_info() {
    txt=$( {
        echo "== /proc/partitions =="
        cat /proc/partitions 2>/dev/null
        echo
        echo "== blkid =="
        blkid 2>/dev/null || true
        echo
        echo "== /proc/mtd =="
        cat /proc/mtd 2>/dev/null || echo "(没有 mtd；内核 SPI NOR 驱动没起来)"
        echo
        echo "== 网口 / IP =="
        ip addr 2>/dev/null | grep -E '^[0-9]+:|inet ' || true
        echo
        echo "== FIT 分量位置 ($FITENV) =="
        cat "$FITENV" 2>/dev/null || echo "(缺失)"
    } )
    $DLG --title "磁盘 / 分区 / mtd 信息" --msgbox "$txt" 0 78
}

mount_wizard() {
    pick=$( menu_parts "挂载分区到 /mnt" "选一个分区（读写挂载，方便放镜像/看文件）" ) || {
        info "没有分区" "当前没有任何可挂载的分区块设备。"
        return 0
    }
    [ -n "$pick" ] || return 0
    umount /mnt >>"$LOG" 2>&1 || true
    if mount "/dev/$pick" /mnt >>"$LOG" 2>&1; then
        info "已挂载" "/dev/$pick → /mnt\n\n$(ls /mnt 2>/dev/null | head -15)"
        sh -i
        umount /mnt >>"$LOG" 2>&1 || true
    else
        $DLG --title "挂载失败" --msgbox "挂载 /dev/$pick 失败：\n\n$(tail -n 10 "$LOG")" 22 76
    fi
}

power_wizard() {
    ch=$( $DLG --title "重启 / 关机" --menu "选一个" 0 0 0 \
        "reboot"   "同步后立刻重启" \
        "poweroff" "同步后关机（可安全拔电）" ) || return 0
    case "$ch" in
        reboot)   sync; reboot -f ;;
        poweroff) sync; poweroff -f ;;
    esac
}

main_menu() {
    while :; do
        ch=$( $DLG --title "G68 应急系统 · 安装向导" --menu \
"NSY G68-PLUS (RK3568) — SPI 兜底系统里的磁盘安装器
网页: http://<本机IP>/  (80)  ·  命令行: :8081  ·  串口: TTY UART2

选一项（Esc 退出向导，串口会回到 shell）：" 0 0 0 \
            "1" "安装应急系统到磁盘（U 盘 / NVMe / eMMC）" \
            "2" "写入现成系统镜像 (.img) 到磁盘（OpenWrt/iStoreOS 类）" \
            "3" "查看块设备 / 分区 / mtd 信息" \
            "4" "挂载分区到 /mnt 并浏览" \
            "5" "打开命令行 shell" \
            "6" "重启 / 关机" ) || return 0
        case "$ch" in
            1) install_wizard ;;
            2) image_wizard ;;
            3) dev_info ;;
            4) mount_wizard ;;
            5) sh -i ;;
            6) power_wizard ;;
            *) sleep 0.2 ;;
        esac
    done
}

if [ "${1:-}" = "--detect" ]; then
    # 供自动化/自检：打印检测结果后退出（不需要 TTY）
    echo "disks:"; disks_pairs
    echo "mtd:"; resolve_mtd && echo "$MTD_DEV base=$MTD_BASE" || echo "none"
    echo "fitenv:"; cat "$FITENV" 2>/dev/null || echo none
    exit 0
fi

if [ "${1:-}" = "--lib" ] || [ "${G68_INSTALLER_LIB:-0}" = "1" ]; then
    # 只加载函数不跑界面（自检用；用环境变量，因为 POSIX 的 `.` 不一定能传参）
    return 0 2>/dev/null || exit 0
fi

main_menu
