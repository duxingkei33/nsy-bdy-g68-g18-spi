#!/bin/bash
# =============================================================================
#  test-g68-grow-ci.sh —— v0.6.7 grow 的「真盘」回归（CI 用，需要 root + loop device）
#
#  桩测试覆盖不到的三件事：
#    1) sfdisk -N 写分区表 + 内核重读分区表（真 BLKRRPART）
#    2) 分区被挂载时 sfdisk 返回 0 但内核不重读 → 必须靠回读 sysfs 判 FAIL
#    3) e2fsck -p + resize2fs 真的把文件系统撑大
#
#  Ubuntu runner 的 util-linux 与板子上 sfdisk 2.40 同走整表 BLKRRPART。
#  跑法：sudo bash device/spi-luci/test-g68-grow-ci.sh
# =============================================================================
set -euo pipefail
set -x

T=$(mktemp -d)
DEVS=""
cleanup() {
    rc=$?
    if [ -n "$DEVS" ]; then for d in $DEVS; do umount "$T/mnt" 2>/dev/null || true; losetup -d "$d" 2>/dev/null || true; done; fi
    rm -rf "$T"
    exit $rc
}
trap cleanup EXIT

dump() {
    echo "::group::g68-install.log（失败现场）"
    cat /tmp/g68-install.log 2>/dev/null || echo "(没有日志文件)"
    echo "state=$(cat /tmp/g68-install.state 2>/dev/null)"
    echo "::endgroup::"
}

echo "=== 环境 ==="
sfdisk --version || true
resize2fs 2>&1 | head -3 || true
uname -r

install -D -m 755 device/spi-common/installer.sh /usr/local/bin/g68-installer.sh
install -D -m 755 device/spi-luci/files/usr/sbin/g68-install /usr/local/bin/g68-install
GI() { sh /usr/local/bin/g68-install "$@"; }

# ---------------------------------------------------------------- MBR 盘 4 GiB
truncate -s 4G "$T/disk.img"
DEV=$(losetup --find --show --partscan "$T/disk.img"); DEVS="$DEV"
echo "loop device: $DEV"
printf 'label: dos\n,100M,L\n,500M,L\n' | sfdisk --force "$DEV" >/dev/null
partprobe "$DEV" || true
sleep 2
ls -l "${DEV}"* || true
mkfs.ext4 -q -F -L rootfs_data "${DEV}p2"
DISK=$(basename "$DEV")
echo "DISK=$DISK parts:"; cat "/sys/class/block/$DISK/${DISK}p1/size" "/sys/class/block/$DISK/${DISK}p2/size"

echo "=== 1) space ==="
GI space "$DISK" > "$T/space.json" || { dump; exit 1; }
cat "$T/space.json"
python3 - "$T/space.json" <<'PY' || { dump; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
assert d["status"] == "ok", d
assert d["table"] == "dos", d
assert d["last_part"].endswith("p2"), d
assert d["growable"] is True, d
assert d["free_mb"] > 3000, d
print("OK space: free_mb=%s last=%s fs=%s" % (d["free_mb"], d["last_part"], d["last_fs"]))
PY
P2START=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["parts"][-1]["start"])' "$T/space.json")
echo "p2 start = $P2START 扇区"

echo "=== 1b) grow 不带大小 → 必须 rc=2（v0.6.9 不再自动扩到最大） ==="
set +e; GI grow "$DISK"; rc=$?; set -e
if [ "$rc" != 2 ]; then dump; echo "::error::grow 不带大小应 rc=2，实际 rc=$rc"; exit 1; fi
echo "OK: 不带大小被拒（rc=2）"

echo "=== 2) 挂载着 p2 → grow 必须 rc=2（脚本不主动 umount 别人的分区） ==="
mkdir -p "$T/mnt"; mount "${DEV}p2" "$T/mnt"
set +e; GI grow "$DISK" 2000; rc=$?; set -e
umount "$T/mnt"
if [ "$rc" != 2 ]; then dump; echo "::error::挂载时 grow 应 rc=2，实际 rc=$rc"; exit 1; fi
grep -q '正在使用' /tmp/g68-install.log || { dump; echo "::error::日志里没有「正在使用」"; exit 1; }
echo "OK: 挂载时被拒（rc=2）"

echo "=== 3) 真扩到指定 3000 MiB（不是盘尾）：sfdisk -N → 回读 sysfs → e2fsck -f -p → resize2fs ==="
before=$(cat "/sys/class/block/${DISK}p2/size")
GI grow "$DISK" 3000 || { dump; echo "::error::grow 指定大小失败（rc=$?）"; exit 1; }
after=$(cat "/sys/class/block/${DISK}p2/size")
total=$(cat "/sys/class/block/${DISK}/size")
echo "p2: $before → $after 扇区（整盘 $total，指定 3000 MiB = $((3000*2048)) 扇区）"
if [ "$after" != "$(( 3000 * 2048 ))" ]; then
    dump
    echo "::error::p2 应该正好 3000 MiB（$((3000*2048)) 扇区），实际 $after"
    exit 1
fi
if [ "$after" -ge "$(( total - P2START ))" ]; then
    dump
    echo "::error::p2 不应扩到盘尾（v0.6.9 是指定大小）"
    exit 1
fi
FSINFO=$(dumpe2fs -h "${DEV}p2" 2>/dev/null | awk -F': *' '/^Block count/{c=$2} /^Block size/{b=$2} END{print c*b}')
PARTBYTES=$(( after * 512 ))
echo "fs_bytes=$FSINFO part_bytes=$PARTBYTES"
if [ "$FSINFO" -le "$PARTBYTES" ] && [ "$FSINFO" -ge "$(( PARTBYTES * 95 / 100 ))" ]; then
    echo "OK: 文件系统跟着分区一起变大了（resize2fs 真生效）"
else
    dump
    echo "::error::文件系统大小和分区不匹配（$FSINFO vs $PARTBYTES）"
    exit 1
fi

echo "=== 4) 幂等：同样大小再跑一次 → noop 成功、表不变 ==="
GI grow "$DISK" 3000 || { dump; echo "::error::幂等那次 grow 失败了"; exit 1; }
after2=$(cat "/sys/class/block/${DISK}p2/size")
if [ "$after2" != "$after" ]; then dump; echo "::error::重复跑把分区表改了"; exit 1; fi
grep -q '无需改动' /tmp/g68-install.log || { dump; echo "::error::没写「无需改动」"; exit 1; }
echo "OK: 幂等"

echo "=== 4b) partadd：剩余空间新建分区 + 默认格式化 ext4（-I 4096） ==="
GI partadd "$DISK" 256 --inode 4096 --label docker || { dump; echo "::error::partadd 失败"; exit 1; }
P3SIZE=$(cat "/sys/class/block/${DISK}p3/size" 2>/dev/null || echo 0)
if [ "$P3SIZE" != "$(( 256 * 2048 ))" ]; then dump; echo "::error::新分区 p3 大小不对：$P3SIZE"; exit 1; fi
blkid "${DEV}p3" | grep -q 'TYPE="ext4"' || { dump; echo "::error::新分区不是 ext4"; exit 1; }
dumpe2fs -h "${DEV}p3" 2>/dev/null | grep -q 'Inode size:.*4096' || { dump; echo "::error::mke2fs -I 4096 没生效"; exit 1; }
# -I 4096 必须配 -i（inode_ratio）放大，否则小分区上 mke2fs 会报 inode table 太大（CI 真跑踩过）
grep -q 'mke2fs -t ext4 -I 4096' /tmp/g68-install.log || { dump; echo "::error::日志里没有 mke2fs -I 4096"; exit 1; }
echo "OK: partadd 新建 + 格式化 ext4 (-I 4096)"

echo "=== 4c) partdel：删掉刚建的分区 → 空间回收 ==="
GI partdel "$DISK" 3 || { dump; echo "::error::partdel 失败"; exit 1; }
if [ -d "/sys/class/block/${DISK}/${DISK}p3" ]; then dump; echo "::error::p3 还在"; exit 1; fi
echo "OK: partdel"

echo "=== 5) GPT 盘 3 GiB：指定 1500 MiB（扣 33 扇区保留不影响上限）+ partadd/partdel ==="
losetup -d "$DEV"; DEVS=""
truncate -s 3G "$T/gpt.img"
GD=$(losetup --find --show --partscan "$T/gpt.img"); DEVS="$GD"
printf 'label: gpt\n,100M,L\n,500M,L\n' | sfdisk --force "$GD" >/dev/null
partprobe "$GD" || true
sleep 2
mkfs.ext4 -q -F "${GD}p2"
GDISK=$(basename "$GD")
GI space "$GDISK" > "$T/gspace.json" || { dump; exit 1; }
cat "$T/gspace.json"
set -- $(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["growable"], d["table"], d["parts"][-1]["start"], d["last_max_mb"])' "$T/gspace.json")
if [ "$1" != "True" ] || [ "$2" != "gpt" ]; then dump; echo "::error::GPT space 判错（growable=$1 table=$2）"; exit 1; fi
GSTART=$3; GMAX=$4
GI grow "$GDISK" 1500 || { dump; echo "::error::GPT grow 失败"; exit 1; }
GA=$(cat "/sys/class/block/${GDISK}p2/size")
if [ "$GA" != "$(( 1500 * 2048 ))" ]; then
    dump
    echo "::error::GPT 期望 $(( 1500 * 2048 ))，实际 $GA"
    exit 1
fi
echo "OK: GPT 扩到指定 1500 MiB（start=$GSTART max=$GMAX MiB）"
GI partadd "$GDISK" 256 --inode 4096 --label gptdata || { dump; echo "::error::GPT partadd 失败"; exit 1; }
[ "$(cat "/sys/class/block/${GDISK}p3/size")" = "$(( 256 * 2048 ))" ] || { dump; echo "::error::GPT p3 大小不对"; exit 1; }
blkid "${GD}p3" | grep -q 'TYPE="ext4"' || { dump; echo "::error::GPT 新分区不是 ext4"; exit 1; }
GI partdel "$GDISK" 3 || { dump; echo "::error::GPT partdel 失败"; exit 1; }
[ ! -d "/sys/class/block/${GDISK}/${GDISK}p3" ] || { dump; echo "::error::GPT p3 还在"; exit 1; }
echo "OK: GPT partadd/partdel"

echo "growtest PASS"
