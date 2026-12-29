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

echo "=== 2) 挂载着 p2 → grow 必须 rc=2（脚本不主动 umount 别人的分区） ==="
mkdir -p "$T/mnt"; mount "${DEV}p2" "$T/mnt"
set +e; GI grow "$DISK"; rc=$?; set -e
umount "$T/mnt"
if [ "$rc" != 2 ]; then dump; echo "::error::挂载时 grow 应 rc=2，实际 rc=$rc"; exit 1; fi
grep -q '正在使用' /tmp/g68-install.log || { dump; echo "::error::日志里没有「正在使用」"; exit 1; }
echo "OK: 挂载时被拒（rc=2）"

echo "=== 3) 真扩：sfdisk -N → 回读 sysfs → e2fsck -p → resize2fs ==="
before=$(cat "/sys/class/block/${DISK}p2/size")
GI grow "$DISK" || { dump; echo "::error::grow 失败（rc=$?）"; exit 1; }
after=$(cat "/sys/class/block/${DISK}p2/size")
total=$(cat "/sys/class/block/${DISK}/size")
echo "p2: $before → $after 扇区（整盘 $total）"
if [ "$after" -le "$before" ]; then dump; echo "::error::p2 没变大"; exit 1; fi
if [ "$after" != "$(( total - P2START ))" ]; then
    dump
    echo "::error::p2 没扩到盘尾（MBR 期望 size = 整盘 - p2 起点 = $(( total - P2START ))，实际 $after）"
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

echo "=== 4) 幂等：再跑一次 → noop 成功、表不变 ==="
GI grow "$DISK" || { dump; echo "::error::幂等那次 grow 失败了"; exit 1; }
after2=$(cat "/sys/class/block/${DISK}p2/size")
if [ "$after2" != "$after" ]; then dump; echo "::error::重复跑把分区表改了"; exit 1; fi
grep -q '已经是最大' /tmp/g68-install.log || { dump; echo "::error::没写「已经是最大」"; exit 1; }
echo "OK: 幂等"

echo "=== 5) GPT 盘 3 GiB：扩到盘尾要扣 33 扇区保留（512B 逻辑块） ==="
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
set -- $(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["growable"], d["table"], d["parts"][-1]["start"])' "$T/gspace.json")
if [ "$1" != "True" ] || [ "$2" != "gpt" ]; then dump; echo "::error::GPT space 判错（growable=$1 table=$2）"; exit 1; fi
GSTART=$3
GI grow "$GDISK" || { dump; echo "::error::GPT grow 失败"; exit 1; }
GA=$(cat "/sys/class/block/${GDISK}p2/size")
GT=$(cat "/sys/class/block/${GDISK}/size")
echo "GPT p2: $GA 扇区（整盘 $GT，start $GSTART）"
if [ "$GA" != "$(( GT - 33 - GSTART ))" ]; then
    dump
    echo "::error::GPT 期望 $(( GT - 33 - GSTART ))，实际 $GA"
    exit 1
fi
echo "OK: GPT 扩到盘尾（已扣 33 扇区保留）"

echo "growtest PASS"
