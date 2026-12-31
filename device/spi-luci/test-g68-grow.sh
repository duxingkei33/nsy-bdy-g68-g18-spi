#!/bin/bash
# =============================================================================
#  test-g68-grow.sh —— v0.6.7「未分配空间检测 + 把最后一个分区扩到最大」的回归测试
#
#  真机背景：页面把 immortalwrt 的 sysupgrade 整盘镜像 dd 到 NVMe 之后，
#  镜像自带的最后一个分区（rootfs_data）只有 2 GiB，盘尾还空着 235 GiB；
#  rescue 里连 resize2fs 都没有（e2fsprogs 包里没有它，是单独的包）。
#
#  v0.6.7 只做「扩最后一个分区」。设计要点（豆包评审后定的，别再改回去）：
#    1. `space <盘>` 纯读 sysfs 报空余（JSON；GPT 盘尾保留按逻辑块大小算：512B→33、4K→5）
#    2. growable 还要求「分区没被挂载/占用」
#    3. `grow` 判据只有一条：**回读 /sys 里的分区尺寸 == 期望值**（sfdisk 2.40 整表 BLKRRPART
#       失败时仍返回 0，不回读就会出现「报成功但一个字节没多」）
#    4. 目标分区在用 → 拒绝（不主动 umount 别人的分区）
#    5. 幂等：已经在盘尾 → noop 成功，不碰分区表
#    6. 非 ext2/3/4 / 没空余 → 明确 FAIL（退出码 2）且不动分区表
#
#  用法: bash test-g68-grow.sh <g68-install 路径> <installer.sh 路径>
# =============================================================================
set -u
src="${1:?}"; ins="${2:?}"
T=/tmp/g68growtest
rm -rf "$T"; mkdir -p "$T"/{sys/block,dev,bin,tmp,etc}

# ---- 被测脚本：/dev/ → $T/dev/，[ -b ] → [ -e ]（不碰真盘），sysfs 用 G68_SYSFS 注入 ----
grep -v '^export PATH=' "$ins" \
  | sed -e "s#/dev/#$T/dev/#g" -e "s#\[ ! -b \"#[ ! -e \"#g" -e "s#\[ -b \"#[ -e \"#g" > "$T/installer-test.sh"
chmod +x "$T/installer-test.sh"
grep -v '^export PATH=' "$src" > "$T/src0"
sed -e "s#/tmp/g68-#$T/tmp/g68-#g" \
    -e "s#/usr/local/bin/g68-installer.sh#$T/installer-test.sh#g" \
    -e "s#/dev/#$T/dev/#g" \
    -e "s#\[ ! -b \"#[ ! -e \"#g" \
    -e "s#\[ -b \"#[ -e \"#g" \
    "$T/src0" > "$T/g68-install"
chmod +x "$T/g68-install"
: > "$T/dev/null"
: > "$T/proc_mounts"
export G68_PROC_MOUNTS="$T/proc_mounts"
export G68_SYSFS="$T/sys"
export SHIMLOG="$T/shim.log"

# ---- 桩：sfdisk / blkid / e2fsck / resize2fs ----
cat > "$T/bin/sfdisk" <<'EOS'
#!/bin/sh
echo "sfdisk $*" >> "$SHIMLOG"
case "$*" in
  *--reapply*)
      exit ${FAKE_REAPPLY_RC:-0}
      ;;
  *--dump*)
      printf 'label: %s\n' "${FAKE_TABLE:-dos}"
      [ -n "${FAKE_DUMP_PARTS:-}" ] && printf '%s\n' "$FAKE_DUMP_PARTS"
      ;;
  *-N*)
      num=$(printf '%s' "$*" | sed -n 's/.*-N \([0-9][0-9]*\).*/\1/p')
      diskm="${FAKE_DISK:-}"
      p="$G68_SYSFS/block/$diskm/${diskm}p$num"
      [ -d "$p" ] || { echo "sfdisk: no such partition p$num" >&2; exit 1; }
      line=""; IFS= read -r line || true
      case "$line" in *size=+) echo "sfdisk: size=+ 不被接受（2.37 会报 unsupported command）" >&2; exit 1;; esac
      st0=$(cat "$p/start")
      want=$(printf '%s' "$line" | sed -n 's/.*size=\([0-9][0-9]*\).*/\1/p')
      [ -n "$want" ] || { echo "sfdisk: 输入里没解析到 size=：[$line]" >&2; exit 1; }
      [ "$want" -gt "$(cat "$p/size")" ] || { echo "sfdisk: 只能扩不能缩" >&2; exit 1; }
      [ "${FAKE_NOUPDATE:-0}" = 1 ] && { echo "sfdisk: (模拟) 未重读分区表" >&2; exit 0; }
      tot=$(cat "$G68_SYSFS/block/$diskm/size")
      rsv=0
      [ "${FAKE_TABLE:-dos}" = gpt ] && rsv=${FAKE_RSV:-33}
      max=$(( tot - rsv - st0 ))
      [ "$want" -le "$max" ] || { echo "sfdisk: 传的 size=$want 超过最大 $max" >&2; exit 1; }
      echo "$want" > "$p/size"
      echo "sfdisk: grew p$num to $want sectors" >&2
      ;;
  *--append*)
      diskm="${FAKE_DISK:-}"
      line=""; IFS= read -r line || true
      start=$(printf '%s' "$line" | sed -n 's/.*start=\([0-9][0-9]*\).*/\1/p')
      want=$(printf '%s' "$line" | sed -n 's/.*size=\([0-9][0-9]*\).*/\1/p')
      typ=$(printf '%s' "$line" | sed -n 's/.*type=\([^, ]*\).*/\1/p')
      [ -n "$start" ] && [ -n "$want" ] && [ -n "$typ" ] || { echo "sfdisk: append 行解析失败：[$line]" >&2; exit 1; }
      num=1
      for d in "$G68_SYSFS/block/$diskm/${diskm}"p*; do
        [ -d "$d" ] || continue
        n=${d##*p}
        case "$n" in ''|*[!0-9]*) continue ;; esac
        [ "$n" -ge "$num" ] && num=$((n + 1))
      done
      p="$G68_SYSFS/block/$diskm/${diskm}p$num"
      mkdir -p "$p"
      echo "$start" > "$p/start"
      echo "$want" > "$p/size"
      : > "${G68_SYSFS%/sys}/dev/${diskm}p$num"
      echo "sfdisk: appended p$num start=$start size=$want type=$typ" >&2
      ;;
  *--delete*)
      diskm="${FAKE_DISK:-}"
      num=$(printf '%s' "$*" | sed -n 's/.*--delete [^ ]* \([0-9][0-9]*\).*/\1/p')
      p="$G68_SYSFS/block/$diskm/${diskm}p$num"
      [ -d "$p" ] || { echo "sfdisk: no such partition p$num" >&2; exit 1; }
      rm -rf "$p"
      rm -f "${G68_SYSFS%/sys}/dev/${diskm}p$num"
      echo "sfdisk: deleted p$num" >&2
      ;;
esac
exit 0
EOS
cat > "$T/bin/blkid" <<'EOS'
#!/bin/sh
case "$1" in
  *p4) echo "$1: LABEL=\"docker\" TYPE=\"${FAKE_FS:-ext4}\"" ;;
  *p3) echo "$1: LABEL=\"rootfs_data\" TYPE=\"${FAKE_FS:-ext4}\"" ;;
  *p2) echo "$1: LABEL=\"/opt/docker\" TYPE=\"ext4\"" ;;
  *p1) echo "$1: TYPE=\"vfat\"" ;;
  *) case "$1" in
       *3) echo "$1: LABEL=\"rootfs_data\" TYPE=\"${FAKE_FS:-ext4}\"" ;;
       *2) echo "$1: TYPE=\"ext4\"" ;;
       *1) echo "$1: TYPE=\"vfat\"" ;;
     esac ;;
esac
exit 0
EOS
for n in e2fsck resize2fs; do
  cat > "$T/bin/$n" <<EOS
#!/bin/sh
echo "$n \$*" >> "\$SHIMLOG"
exit \${FAKE_FSRC:-0}
EOS
done
cat > "$T/bin/mke2fs" <<'EOS'
#!/bin/sh
echo "mke2fs $*" >> "$SHIMLOG"
sleep ${FAKE_MKE2FS_SLEEP:-0}     # v0.6.12：>2 秒就够触发一次心跳（测 beat_run）
exit ${FAKE_MKE2FS_RC:-0}
EOS
# v0.6.14：hexdump 桩 —— 板子上是 busybox hexdump（支持 -s/-n/-e），这里用 py 模拟
#   `-s N -n 4 -e '1/4 "%u"'`（ext4 超级块读块数/块大小就靠它）
cat > "$T/bin/hexdump" <<'EOS'
#!/usr/bin/env python3
import sys, struct
a = sys.argv[1:]; skip = 0; n = 4; path = None; i = 0
while i < len(a):
    if a[i] == '-s': skip = int(a[i+1]); i += 2; continue
    if a[i] == '-n': n = int(a[i+1]); i += 2; continue
    if a[i] == '-e': i += 2; continue
    if a[i] == '-v': i += 1; continue
    path = a[i]; i += 1
try:
    with open(path, 'rb') as f:
        f.seek(skip); b = f.read(n)
except OSError:
    sys.exit(1)
if len(b) < 4: sys.exit(1)
sys.stdout.write('%u\n' % struct.unpack('<I', b[:4])[0])
EOS
# resize2fs 桩：FAKE_FS_GROW=1 时把假超级块改成「文件系统 = 整个分区大小」（测扩完的校验）
cat > "$T/bin/resize2fs" <<'EOS'
#!/bin/sh
echo "resize2fs $*" >> "$SHIMLOG"
if [ "${FAKE_FS_GROW:-0}" = 1 ] && [ -f "$1" ]; then
python3 - "$1" "$G68_SYSFS" <<'PYEOS'
import sys, struct, os
dev, sysfs = sys.argv[1], sys.argv[2]
base = os.path.basename(dev); disk = base
while disk and disk[-1].isdigit(): disk = disk[:-1]
if disk.endswith('p'): disk = disk[:-1]
try: sec = int(open(os.path.join(sysfs, 'block', disk, base, 'size')).read().strip())
except OSError: sec = 0
with open(dev, 'r+b') as f:
    f.seek(1028); f.write(struct.pack('<I', sec * 512 // 4096))
PYEOS
fi
exit ${FAKE_FSRC:-0}
EOS
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"

pass=0; fail=0
ck() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; fail=$((fail+1)); fi; }
jget() { python3 -c "import json,sys;d=json.load(open('$T/out.json'));print($1)" 2>/dev/null; }

# 造假盘：10 GiB（MBR），p1 16M / p2 64M / p3 2GiB，盘尾约 7.9 GiB 空着
#   1 GiB = 2097152 扇区
mkdisk() {   # mkdisk <盘名> <总扇区> <p3占多少扇区>
  d=$1; tot=$2; p3=$3
  rm -rf "$T/sys/block/$d" "$T/dev/$d"*
  mkdir -p "$T/sys/block/$d/${d}p1" "$T/sys/block/$d/${d}p2" "$T/sys/block/$d/${d}p3"
  echo "$tot" > "$T/sys/block/$d/size"
  echo 2048   > "$T/sys/block/$d/${d}p1/start"; echo 32768  > "$T/sys/block/$d/${d}p1/size"
  echo 65536  > "$T/sys/block/$d/${d}p2/start"; echo 131072 > "$T/sys/block/$d/${d}p2/size"
  echo 204800 > "$T/sys/block/$d/${d}p3/start"; echo "$p3"  > "$T/sys/block/$d/${d}p3/size"
  mkdir -p "$T/sys/block/$d/queue"; echo 512 > "$T/sys/block/$d/queue/logical_block_size"
  : > "$T/dev/$d"; : > "$T/dev/${d}p1"; : > "$T/dev/${d}p2"; : > "$T/dev/${d}p3"
}
TOTAL=20971520          # 10 GiB
P3=4194304              # 2 GiB
FREE=$(( TOTAL - 204800 - P3 ))     # 16572416
mkdisk nvme0n1 "$TOTAL" "$P3"
FAKE_DISK=nvme0n1
export FAKE_DISK FAKE_TABLE=dos

echo "== 1) space：读 sysfs 报空余（MBR，512B 逻辑块）"
sh "$T/g68-install" space nvme0n1 > "$T/out.json" 2>/dev/null
ck "输出是合法 JSON"                "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "status=ok / table=dos"          "[ \"\$(jget 'd[\"status\"]')\" = ok ] && [ \"\$(jget 'd[\"table\"]')\" = dos ]"
ck "last_num=3 / last_part=nvme0n1p3" "[ \"\$(jget 'd[\"last_num\"]')\" = 3 ] && [ \"\$(jget 'd[\"last_part\"]')\" = nvme0n1p3 ]"
ck "last_fs=ext4 / last_size_mb=2048" "[ \"\$(jget 'd[\"last_fs\"]')\" = ext4 ] && [ \"\$(jget 'd[\"last_size_mb\"]')\" = 2048 ]"
ck "free_sectors=$FREE"             "[ \"\$(jget 'd[\"free_sectors\"]')\" = $FREE ]"
ck "growable=true / last_in_use 为空" "[ \"\$(jget 'd[\"growable\"]')\" = True ] && [ \"\$(jget 'd[\"last_in_use\"]')\" = '' ]"
ck "parts 里三个分区"               "[ \"\$(jget 'len(d[\"parts\"])')\" = 3 ]"

echo "== 2) space：GPT 盘尾保留按 512B(33) / 4K(5) 算"
FAKE_TABLE=gpt sh "$T/g68-install" space nvme0n1 > "$T/out.json" 2>/dev/null
ck "GPT + 512B → 少 33"             "[ \"\$(jget 'd[\"free_sectors\"]')\" = $(( FREE - 33 )) ]"
echo 4096 > "$T/sys/block/nvme0n1/queue/logical_block_size"
FAKE_TABLE=gpt sh "$T/g68-install" space nvme0n1 > "$T/out.json" 2>/dev/null
ck "GPT + 4K 逻辑块 → 少 5（不是硬编码 33）" "[ \"\$(jget 'd[\"free_sectors\"]')\" = $(( FREE - 5 )) ]"
echo 512 > "$T/sys/block/nvme0n1/queue/logical_block_size"

echo "== 3) 最后一个分区不是 ext2/3/4 → growable=false，grow FAIL（不碰表）"
FAKE_FS=f2fs sh "$T/g68-install" space nvme0n1 > "$T/out.json" 2>/dev/null
ck "growable=false（f2fs）"          "[ \"\$(jget 'd[\"growable\"]')\" = False ]"
: > "$SHIMLOG"
FAKE_FS=f2fs sh "$T/g68-install" grow nvme0n1 4096 >/dev/null 2>&1
ck "f2fs：退出码 2"                 "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "f2fs：日志写「只支持 ext2/3/4」" "grep -q '只支持 ext2/3/4' \"$T/tmp/g68-install.log\""
ck "f2fs：没动分区表"               "! grep -q -- '-N ' \"$SHIMLOG\""
export FAKE_FS=ext4

echo "== 3b) v0.6.9：grow 必须显式给大小（不能再自动扩到最大）"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
sh "$T/g68-install" grow nvme0n1 >/dev/null 2>&1; rc=$?
ck "不带大小 → 退出码 2"            "[ $rc = 2 ]"
ck "不带大小 → 没动分区表"          "! grep -q -- '-N ' \"$SHIMLOG\""

echo "== 4) 分区在用（挂在 /mnt/0）→ growable=false + grow 拒绝（不主动 umount）"
mkdisk nvme0n2 "$TOTAL" "$P3"
printf '%s/nvme0n2p3 /mnt/0 ext4 rw 0 0\n' "$T/dev" > "$T/proc_mounts"
FAKE_DISK=nvme0n2 sh "$T/g68-install" space nvme0n2 > "$T/out.json" 2>/dev/null
ck "growable=false（在用）"         "[ \"\$(jget 'd[\"growable\"]')\" = False ]"
ck "last_in_use 写着挂载点"         "jget 'd[\"last_in_use\"]' | grep -q '/mnt/0'"
: > "$SHIMLOG"
FAKE_DISK=nvme0n2 sh "$T/g68-install" grow nvme0n2 4096 >/dev/null 2>&1
ck "退出码 2"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写明「正在使用」"           "grep -q '正在使用' \"$T/tmp/g68-install.log\""
ck "没调 sfdisk -N（没动表）"       "! grep -q -- '-N ' \"$SHIMLOG\""
: > "$T/proc_mounts"

echo "== 5) 指定大小 == 当前大小 → 幂等 noop：成功返回、不动表"
mkdisk nvme0n3 524288 319488     # p3 正好到盘尾（156 MiB）
FAKE_DISK=nvme0n3 sh "$T/g68-install" space nvme0n3 > "$T/out.json" 2>/dev/null
ck "free_sectors=0 → growable=false" "[ \"\$(jget 'd[\"free_sectors\"]')\" = 0 ] && [ \"\$(jget 'd[\"growable\"]')\" = False ]"
ck "last_max_mb=156（盘尾已满）"    "[ \"\$(jget 'd[\"last_max_mb\"]')\" = 156 ]"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_DISK=nvme0n3 sh "$T/g68-install" grow nvme0n3 156 >/dev/null 2>&1
ck "noop 退出码 0"                  "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "日志写「无需改动」"             "grep -q '无需改动' \"$T/tmp/g68-install.log\""
ck "幂等：没调 sfdisk -N"           "! grep -q -- '-N ' \"$SHIMLOG\""

echo "== 6) grow 到指定 6144 MiB（不是盘尾）：sfdisk -N 显式 start/size → 回读 → e2fsck -f -p → resize2fs"
mkdisk nvme0n4 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_DISK=nvme0n4 sh "$T/g68-install" grow nvme0n4 6144 >/dev/null 2>&1
ck "退出码 0"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "sfdisk --force -N 3 被调用"     "grep -q 'sfdisk --force -N 3' \"$SHIMLOG\""
ck "回读校验：p3 正好是 6144 MiB（$(( 6144 * 2048 )) 扇区）" \
   "[ \"\$(cat \"$T/sys/block/nvme0n4/nvme0n4p3/size\")\" = $(( 6144 * 2048 )) ]"
ck "日志有「回读校验通过」"         "grep -q '回读校验通过' \"$T/tmp/g68-install.log\""
ck "e2fsck -f -p 在 p3 上跑过"      "grep -q 'e2fsck -f -p .*nvme0n4p3' \"$SHIMLOG\""
ck "resize2fs 在 p3 上跑过"         "grep -q 'resize2fs .*nvme0n4p3' \"$SHIMLOG\""
ck "日志有 OK"                      "grep -q 'OK: .*nvme0n4' \"$T/tmp/g68-install.log\""
ck "progress 写到 3/3 done"         "grep -q 'PROGRESS 3/3 done' \"$T/tmp/g68-install.log\""

echo "== 6b) 只能扩不能缩 / 超过最大可扩 → FAIL，不动表"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n4 sh "$T/g68-install" grow nvme0n4 2048 >/dev/null 2>&1
ck "缩小到 2048 → 退出码 2"         "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「只能扩大不能缩小」"     "grep -q '只能扩大不能缩小' \"$T/tmp/g68-install.log\""
ck "缩小：没调 sfdisk"              "! grep -q -- '-N ' \"$SHIMLOG\""
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n4 sh "$T/g68-install" grow nvme0n4 20000 >/dev/null 2>&1
ck "超过最大可扩 → 退出码 2"        "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「超过最大可扩」"         "grep -q '超过最大可扩' \"$T/tmp/g68-install.log\""
ck "超限：没调 sfdisk"              "! grep -q -- '-N ' \"$SHIMLOG\""

echo "== 7) 内核没重读分区表（sfdisk 返回 0 但 sysfs 没变）→ 必须 FAIL，不能假成功"
mkdisk nvme0n5 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_NOUPDATE=1 FAKE_DISK=nvme0n5 sh "$T/g68-install" grow nvme0n5 6144 >/dev/null 2>&1
ck "退出码 2（不许报成功）"         "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「内核未重读分区表」"     "grep -q '内核未重读分区表' \"$T/tmp/g68-install.log\""
ck "日志给出 got/want"              "grep -q 'want=' \"$T/tmp/g68-install.log\""
ck "没跑 e2fsck / resize2fs"        "! grep -q 'resize2fs' \"$SHIMLOG\""

echo "== 8) e2fsck 报错（rc=4）→ FAIL，不跑 resize2fs"
mkdisk nvme0n6 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FSRC=4 FAKE_DISK=nvme0n6 sh "$T/g68-install" grow nvme0n6 6144 >/dev/null 2>&1
ck "退出码 2"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写 e2fsck 报错"             "grep -q 'e2fsck .* 报错' \"$T/tmp/g68-install.log\""
ck "没跑 resize2fs"                 "! grep -q 'resize2fs' \"$SHIMLOG\""

echo "== 9) 不存在的盘：space 给合法 JSON 的 error"
sh "$T/g68-install" space nosuchdisk > "$T/out.json" 2>/dev/null
ck "合法 JSON"                      "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "status=error"                   "[ \"\$(jget 'd[\"status\"]')\" = error ]"

echo "== 10) 分区名拼法：内核的规则是盘名末尾为数字才加 p（loop3p2 / sdap？→ sdb2）"
#  真机/CI 撞过的坑：以前只认 nvme*/mmcblk*，loop3 被拼成 loop32 → blkid 读不到 fs → 永远不可扩
mkdisk loop3 "$TOTAL" "$P3"
FAKE_DISK=loop3 sh "$T/g68-install" space loop3 > "$T/out.json" 2>/dev/null
ck "loop3：last_part=loop3p3（不是 loop33）" "[ \"\$(jget 'd[\"last_part\"]')\" = loop3p3 ]"
ck "loop3：last_fs=ext4（blkid 读得到 → growable）" "[ \"\$(jget 'd[\"growable\"]')\" = True ]"
# sdb（末尾不是数字）→ 不加 p
rm -rf "$T/sys/block/sdb"; mkdir -p "$T/sys/block/sdb/sdb1" "$T/sys/block/sdb/sdb2" "$T/sys/block/sdb/queue"
echo "$TOTAL" > "$T/sys/block/sdb/size"; echo 512 > "$T/sys/block/sdb/queue/logical_block_size"
echo 2048 > "$T/sys/block/sdb/sdb1/start"; echo 32768 > "$T/sys/block/sdb/sdb1/size"
echo 34816 > "$T/sys/block/sdb/sdb2/start"; echo 1024000 > "$T/sys/block/sdb/sdb2/size"
: > "$T/dev/sdb"; : > "$T/dev/sdb1"; : > "$T/dev/sdb2"
FAKE_DISK=sdb sh "$T/g68-install" space sdb > "$T/out.json" 2>/dev/null
ck "sdb：last_part=sdb2（不加 p）" "[ \"\$(jget 'd[\"last_part\"]')\" = sdb2 ]"
ck "sdb：growable=True"            "[ \"\$(jget 'd[\"growable\"]')\" = True ]"

echo "== 11) v0.6.9 partadd：新建分区并默认格式化 ext4（-I 4096，Docker 推荐）"
mkdisk nvme0n7 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_DISK=nvme0n7 sh "$T/g68-install" partadd nvme0n7 1024 --inode 4096 --label docker >/dev/null 2>&1
EXP_START=$(( (204800 + P3 + 2047) / 2048 * 2048 ))
ck "退出码 0"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "sfdisk --force --append 被调用" "grep -q 'sfdisk --force --append' \"$SHIMLOG\""
ck "新分区 nvme0n7p4 存在且正好 1024 MiB" \
   "[ \"\$(cat \"$T/sys/block/nvme0n7/nvme0n7p4/size\")\" = $(( 1024 * 2048 )) ]"
ck "新分区 start 按 1 MiB 对齐（$EXP_START）" \
   "[ \"\$(cat \"$T/sys/block/nvme0n7/nvme0n7p4/start\")\" = $EXP_START ]"
ck "mke2fs -t ext4 -I 4096 … -L docker -F 跑在 p4 上" \
   "grep -q 'mke2fs -t ext4 -I 4096 -i [0-9]* -L docker -F .*nvme0n7p4' \"$SHIMLOG\""
ck "日志有「已新建并格式化」"       "grep -q '已新建并格式化' \"$T/tmp/g68-install.log\""

echo "== 11b) partadd 空间不足 / MBR 第 5 个分区 → 拒绝"
mkdisk nvme0n10 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n10 sh "$T/g68-install" partadd nvme0n10 10000 >/dev/null 2>&1
ck "空间不足 → 退出码 2"            "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「空间不足」"             "grep -q '空间不足' \"$T/tmp/g68-install.log\""
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n7 sh "$T/g68-install" partadd nvme0n7 100 >/dev/null 2>&1
ck "MBR 已有 4 主分区 → 退出码 2"   "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「4 个主分区」"           "grep -q '4 个主分区' \"$T/tmp/g68-install.log\""
ck "被拒绝时没调 sfdisk --append"   "! grep -q -- '--append' \"$SHIMLOG\""

echo "== 12) partdel：删除分区 → sysfs 里消失、空间回收"
mkdisk nvme0n8 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_DISK=nvme0n8 sh "$T/g68-install" partdel nvme0n8 3 >/dev/null 2>&1
ck "退出码 0"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "sfdisk --force --delete 3 被调用" "grep -q 'sfdisk --force --delete .*nvme0n8 3' \"$SHIMLOG\""
ck "sysfs 里 nvme0n8p3 已消失"      "[ ! -d \"$T/sys/block/nvme0n8/nvme0n8p3\" ]"
ck "日志有「已删除」"               "grep -q '已删除' \"$T/tmp/g68-install.log\""

echo "== 13) partdel 在用/不存在 → 拒绝，不动表"
mkdisk nvme0n9 "$TOTAL" "$P3"
printf '%s/nvme0n9p3 /mnt/0 ext4 rw 0 0\n' "$T/dev" > "$T/proc_mounts"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n9 sh "$T/g68-install" partdel nvme0n9 3 >/dev/null 2>&1
ck "在用 → 退出码 2"                "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「正在使用」"             "grep -q '正在使用' \"$T/tmp/g68-install.log\""
ck "没调 sfdisk --delete"           "! grep -q -- '--delete' \"$SHIMLOG\""
: > "$T/proc_mounts"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n9 sh "$T/g68-install" partdel nvme0n9 9 >/dev/null 2>&1
ck "不存在的分区 → 退出码 2"        "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「不存在」"               "grep -q '不存在' \"$T/tmp/g68-install.log\""

echo "== 14) v0.6.10：内核分区表还是旧的（dd 完镜像没重读）→ 用磁盘表展示 + stale + 禁止动表"
#  真机现场：fdisk 看到 p1 16M / p2 1000M / p3 2G，但 `lsblk`（sysfs）里只有 p1 511M / p2 2999M、
#  p3 根本没有 → 页面也看不到 p3，扩容/新建分区全都没法做。dd 只改磁盘，内核没重读分区表。
mkdisk nvme0n12 "$TOTAL" "$P3"
rm -rf "$T/sys/block/nvme0n12/nvme0n12p3"; rm -f "$T/dev/nvme0n12p3"   # 内核里只有 p1/p2（旧表）
export FAKE_DUMP_PARTS="/dev/nvme0n12p1 : start= 2048, size= 32768, type=83
/dev/nvme0n12p2 : start= 65536, size= 131072, type=83
/dev/nvme0n12p3 : start= 204800, size= 4194304, type=83"
: > "$SHIMLOG"
FAKE_DISK=nvme0n12 sh "$T/g68-install" space nvme0n12 > "$T/out.json" 2>/dev/null
ck "stale=true（内核表 ≠ 磁盘表）" "[ \"\$(jget 'd[\"stale\"]')\" = True ]"
ck "parts 按磁盘表列 3 个（p3 不再消失）" "[ \"\$(jget 'len(d[\"parts\"])')\" = 3 ]"
ck "last_part=nvme0n12p3"           "[ \"\$(jget 'd[\"last_part\"]')\" = nvme0n12p3 ]"
ck "growable=false（旧表上不许动分区）" "[ \"\$(jget 'd[\"growable\"]')\" = False ]"
ck "先试了让内核重读（sfdisk --reapply）" "grep -q -- '--reapply' \"$SHIMLOG\""
FAKE_DISK=nvme0n12 sh "$T/g68-install" grow nvme0n12 4096 >/dev/null 2>&1
ck "stale 时 grow 也拒绝（退出码 2）"  "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
unset FAKE_DUMP_PARTS
# 内核表和磁盘表一致时 stale=false（别把正常盘也标 stale）
FAKE_DISK=nvme0n1 sh "$T/g68-install" space nvme0n1 > "$T/out.json" 2>/dev/null
ck "一致时 stale=false"             "[ \"\$(jget 'd[\"stale\"]')\" = False ]"

echo "== 15) v0.6.10 reread：CLI 会去重读分区表（「重新扫描磁盘」也调它）"
: > "$SHIMLOG"
FAKE_DISK=nvme0n1 sh "$T/g68-install" reread nvme0n1 > "$T/out.json" 2>/dev/null
ck "合法 JSON"                      "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "reread 调了 sfdisk --reapply"   "grep -q -- '--reapply' \"$SHIMLOG\""
ck "disk=nvme0n1 / reread=true"     "[ \"\$(jget 'd[\"disk\"]')\" = nvme0n1 ] && [ \"\$(jget 'd[\"reread\"]')\" = True ]"
: > "$SHIMLOG"
sh "$T/g68-install" reread all > "$T/out.json" 2>/dev/null
ck "reread all 也是合法 JSON（带 disks 数组）" "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"status\"]==\"ok\"'"

echo "== 16) v0.6.11：sfdisk 2.40 的 dump 是**右对齐带空格**的 → 必须解析出真数字（以前全 0）"
#  真机 sfdisk 2.40：`/dev/nvme0n1p1 : start=        65536, size=       32768, type=...`
#  老解析 sub(/.*start=/,"") 之后先撞到等号后的空格，sub(/[^0-9].*/,"") 把整行吃空 → a=0/b=0。
#  真机后果：① pt_sync 永远「内核表 ≠ 磁盘表」→ 每次 list/reread 每块盘都重读（+可能写盘）
#            ② space 按磁盘表列分区 → 页面「所有分区 0 MiB」+ stale 黄条 + 不给扩容/新建分区。
mkdisk nvme0n14 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n14 FAKE_TABLE=gpt
export FAKE_DUMP_PARTS="/dev/nvme0n14p1 : start=        2048, size=       32768, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/nvme0n14p2 : start=       65536, size=      131072, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
/dev/nvme0n14p3 : start=      204800, size=     4194304, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4"
: > "$SHIMLOG"
sh "$T/g68-install" space nvme0n14 > "$T/out.json" 2>/dev/null
ck "带空格也解析对 → stale=false（不再永远 stale）" "[ \"\$(jget 'd[\"stale\"]')\" = False ]"
ck "p1 16M / p2 64M / p3 2048M（不是 0 MiB）" \
   "[ \"\$(jget 'd[\"parts\"][0][\"size_mb\"]')\" = 16 ] && [ \"\$(jget 'd[\"parts\"][1][\"size_mb\"]')\" = 64 ] && [ \"\$(jget 'd[\"parts\"][2][\"size_mb\"]')\" = 2048 ]"
ck "last_size_mb=2048 / growable=true" \
   "[ \"\$(jget 'd[\"last_size_mb\"]')\" = 2048 ] && [ \"\$(jget 'd[\"growable\"]')\" = True ]"
ck "free_sectors=$(( TOTAL - 204800 - P3 - 33 ))（GPT 512B 保留 33）" \
   "[ \"\$(jget 'd[\"free_sectors\"]')\" = $(( TOTAL - 204800 - P3 - 33 )) ]"
ck "表一致 → 一次重读都没做（没 --reapply）" "! grep -q -- '--reapply' \"\$SHIMLOG\""

echo "== 17) v0.6.11：list 只读（不再顺带重读分区表），并把 stale 标出来"
#  以前 list 里直接 pt_sync：每块盘（连 U 盘）都会被重读，慢到打爆前端 8 秒超时 → 页面「0 块磁盘」。
mkdisk nvme0n15 "$TOTAL" "$P3"
rm -rf "$T/sys/block/nvme0n15/nvme0n15p3"; rm -f "$T/dev/nvme0n15p3"   # 内核里只有 p1/p2（旧表）
export FAKE_DISK=nvme0n15
export FAKE_DUMP_PARTS="/dev/nvme0n15p1 : start=        2048, size=       32768, type=83
/dev/nvme0n15p2 : start=       65536, size=      131072, type=83
/dev/nvme0n15p3 : start=      204800, size=     4194304, type=83"
: > "$SHIMLOG"
sh "$T/g68-install" list > "$T/out.json" 2>/dev/null
ck "list 是合法 JSON"                       "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "nvme0n15 标 stale=true"                 "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d if e[\"dev\"]==\"nvme0n15\"][0];assert x[\"stale\"] is True,x'"
ck "list 里按磁盘表列 3 个分区、p3=2G"        "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d if e[\"dev\"]==\"nvme0n15\"][0];assert len(x[\"parts\"])==3 and x[\"parts\"][2][\"size\"]==\"2G\",x'"
ck "list 没调 --reapply（只读，不重读）"      "! grep -q -- '--reapply' \"\$SHIMLOG\""
ck "list 没调 sfdisk --force（绝不写盘）"     "! grep -q -- '--force' \"\$SHIMLOG\""
ck "分区节点还没进内核 → node=false"          "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d if e[\"dev\"]==\"nvme0n15\"][0];assert x[\"parts\"][2][\"node\"] is False,x'"

echo "== 18) v0.6.11：reread all 只重读不一致的盘（一致的盘碰都不碰）"
: > "$SHIMLOG"
sh "$T/g68-install" reread all > "$T/out.json" 2>/dev/null
ck "JSON 合法 + 带 need/reread/stale 计数" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert all(k in d for k in (\"need\",\"reread\",\"stale\")),d'"
ck "有盘不一致 → need>=1"                   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"need\"]>=1,d'"
ck "不一致的盘试了重读（--reapply 被调）"     "grep -q -- '--reapply' \"\$SHIMLOG\""
ck "一致的盘 reread=false（nvme0n1 没被碰）" "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d[\"disks\"] if e[\"disk\"]==\"nvme0n1\"][0];assert x[\"reread\"] is False,x'"
ck "raapply 成功但 sysfs 没变 → 如实报 stale" "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"stale\"]>=1,d'"

echo "== 19) v0.6.11：reread 默认绝不写盘（--reapply 失败也不许走到 sfdisk --force）"
: > "$SHIMLOG"
FAKE_REAPPLY_RC=1 FAKE_DISK=nvme0n15 sh "$T/g68-install" reread nvme0n15 > "$T/out.json" 2>/dev/null
ck "重读失败 → reread=false（不谎报成功）"   "[ \"\$(jget 'd[\"reread\"]')\" = False ]"
ck "没有走写盘兜底（没 sfdisk --force）"      "! grep -q -- '--force' \"\$SHIMLOG\""
ck "stale=true（如实说内核表还是旧的）"       "[ \"\$(jget 'd[\"stale\"]')\" = True ]"

echo "== 20) v0.6.11：磁盘表里出现 0 尺寸分区 → 认为不可用，退回 sysfs（绝不显示 0 MiB）"
mkdisk nvme0n16 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n16
export FAKE_DUMP_PARTS="/dev/nvme0n16p1 : start=        2048, size=           0, type=83"
sh "$T/g68-install" list > "$T/out.json" 2>/dev/null
ck "退回 sysfs：仍是 3 个分区、尺寸正常" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d if e[\"dev\"]==\"nvme0n16\"][0];assert len(x[\"parts\"])==3 and x[\"parts\"][0][\"size\"]==\"16M\",x'"
ck "0 尺寸表被判不可用 → 不标 stale"          "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));x=[e for e in d if e[\"dev\"]==\"nvme0n16\"][0];assert x[\"stale\"] is False,x'"
unset FAKE_DUMP_PARTS
export FAKE_DISK=nvme0n1 FAKE_TABLE=dos

echo "== 21) v0.6.12：mke2fs 加 -E lazy_itable_init=1 + 跑的时候每 2 秒写一行心跳（不再像死机）"
#  真机：点「新建分区并格式化」50000 MiB，页面只有一行「已开始新建分区…」之后就不动了。
#  ① 不加 lazy_itable_init 的话 mke2fs 要把整张 inode 表写零（50 GiB + -I 4096 = 13 GB！）→ 好几分钟；
#  ② 期间日志一个字都不变 → 用户以为死机。现在：加 lazy（只写元数据/journal，几秒~几十秒）
#     + beat_run 每 2 秒写「⏳ 已跑 N 秒」心跳，页面每 3 秒轮询就能看到在动。
mkdisk nvme0n17 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n17 FAKE_TABLE=dos
unset FAKE_DUMP_PARTS
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_MKE2FS_SLEEP=3 sh "$T/g68-install" partadd nvme0n17 4096 --inode 4096 --label docker >/dev/null 2>&1
ck "退出码 0（3 秒的 mke2fs 也等到了）" "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "mke2fs 带 -E lazy_itable_init=1,lazy_journal_init=1" \
   "grep -q -- '-E lazy_itable_init=1,lazy_journal_init=1' \"$SHIMLOG\""
ck "日志里有心跳行（⏳ + 已跑 N 秒）" \
   "grep -q '⏳ mke2fs' \"$T/tmp/g68-install.log\" && grep -q '已跑 [0-9]* 秒' \"$T/tmp/g68-install.log\""
ck "日志写明「lazy inode 表 → 几秒~几十秒」" "grep -q 'lazy_itable_init=1 让 inode 表' \"$T/tmp/g68-install.log\""
ck "日志最后是 OK: 已新建并格式化" "grep -q '^..:..:.. OK: 已新建并格式化' \"$T/tmp/g68-install.log\""
ck "status 的 log_tail 能看到心跳（页面每 3 秒就靠它刷新）" \
   "sh \"$T/g68-install\" status | python3 -c 'import json,sys;d=json.load(sys.stdin);assert \"⏳\" in d[\"log_tail\"] and \"OK: 已新建并格式化\" in d[\"log_tail\"], d[\"log_tail\"][-200:]'"
unset FAKE_MKE2FS_SLEEP

echo "== 22) v0.6.13：--inode 不是 2 的幂 → 动盘之前就拒绝（不留没格式化的裸分区）"
mkdisk nvme0n18 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n18 FAKE_TABLE=dos
unset FAKE_DUMP_PARTS
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n18 sh "$T/g68-install" partadd nvme0n18 1024 --inode 300 >/dev/null 2>&1
ck "退出码 2"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「不合法」+「2 的幂」"    "grep -q '不合法' \"$T/tmp/g68-install.log\" && grep -q '2 的幂' \"$T/tmp/g68-install.log\""
ck "日志给了可选值 128/256/512/1024/2048/4096" \
   "grep -q '128/256/512/1024/2048/4096' \"$T/tmp/g68-install.log\""
ck "拒绝时没调 sfdisk --append"     "! grep -q -- '--append' \"$SHIMLOG\""
ck "也没调 mke2fs"                  "! grep -q 'mke2fs' \"$SHIMLOG\""


echo "== 23) v0.6.14：最后分区 ext4 只有 4 MiB（分区 2048 MiB）→ space 报 fs_short；resizefs 一键扩到分区大小"
#  真机：写完 immortalwrt 镜像，分区 2 GiB，但里面那个 ext4 只有几 MB → 进正式系统 df /overlay 只有几 MB，
#  手动格式化一次才好。这里读出超级块（ext4_fs_mb），报 fs_short，并给 resizefs 一键 e2fsck+resize2fs。
mkdisk nvme0n19 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n19 FAKE_TABLE=dos
unset FAKE_DUMP_PARTS
python3 - "$T/dev/nvme0n19p3" <<'PYEOS'
import sys, struct
# 假 ext4 超级块：4 MiB / 4 KiB 块 → s_blocks_count_lo=1024，s_log_block_size=2
with open(sys.argv[1], 'wb') as f:
    f.write(b'\0' * 2048)
    f.seek(1028); f.write(struct.pack('<I', 1024))
    f.seek(1048); f.write(struct.pack('<I', 2))
PYEOS
sh "$T/g68-install" space nvme0n19 > "$T/out.json" 2>/dev/null
ck "space 报 last_fs_mb=4"        "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"last_fs_mb\"]==4,d[\"last_fs_mb\"]'"
ck "space 报 fs_short=true"       "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"fs_short\"] is True,d'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FS_GROW=1 sh "$T/g68-install" resizefs nvme0n19 >/dev/null 2>&1
ck "resizefs 退出码 0"            "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "调了 e2fsck -f -p p3"         "grep -q 'e2fsck -f -p .*nvme0n19p3' \"$SHIMLOG\""
ck "调了 resize2fs p3"            "grep -q 'resize2fs .*nvme0n19p3' \"$SHIMLOG\""
ck "没动分区表（没调 sfdisk）"     "! grep -q sfdisk \"$SHIMLOG\""
ck "日志写「文件系统 4 → 2048 MiB」" "grep -q '文件系统 4 → 2048 MiB' \"$T/tmp/g68-install.log\""
ck "日志写 OK + 重启看 df /overlay" "grep -q 'df /overlay' \"$T/tmp/g68-install.log\""
sh "$T/g68-install" space nvme0n19 > "$T/out.json" 2>/dev/null
ck "扩完 space 报 fs_short=false"  "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"fs_short\"] is False and d[\"last_fs_mb\"]==2048,d'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FS_GROW=0 sh "$T/g68-install" resizefs nvme0n19 >/dev/null 2>&1
ck "已经是分区大小 → 退出码 0 且不跑 e2fsck" "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ] && ! grep -q e2fsck \"$SHIMLOG\""
ck "日志写「无需改动」"            "grep -q '无需改动' \"$T/tmp/g68-install.log\""
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FS=squashfs sh "$T/g68-install" resizefs nvme0n19 >/dev/null 2>&1
ck "非 ext（squashfs）→ 退出码 2"  "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志说明 squashfs 要走新建分区" "grep -q 'squashfs' \"$T/tmp/g68-install.log\""
unset FAKE_FS

echo "== 24) v0.6.15：**扫描每个分区**（短的是 p2、不是最后分区）→ 照样报 fs_short_n/fs_short_parts；resizefs 可指定分区号"
#  v0.6.14 只看最后一个分区：如果「文件系统比分区小」的是 p1/p2 就完全看不到。
#  这里 p2（64 MiB）装 4 MiB 的 ext4，p3（2 GiB）是满的 → 应该报 p2 异常、last 不异常。
mkdisk nvme0n20 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n20 FAKE_TABLE=dos
unset FAKE_DUMP_PARTS
python3 - "$T/dev/nvme0n20p2" "$T/dev/nvme0n20p3" <<'PYEOS'
import sys, struct
def mk(p, mb):
    with open(p, 'wb') as f:
        f.write(b'\0' * 2048)
        f.seek(1028); f.write(struct.pack('<I', mb * 1024 // 4))   # 4 KiB 块
        f.seek(1048); f.write(struct.pack('<I', 2))
mk(sys.argv[1], 4)        # p2: 文件系统只有 4 MiB（分区 64 MiB）
mk(sys.argv[2], 2048)     # p3: 撑满（分区 2048 MiB）
PYEOS
sh "$T/g68-install" space nvme0n20 > "$T/out.json" 2>/dev/null
ck "最后一个分区（p3）不短 → fs_short=false" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"fs_short\"] is False,d'"
ck "但整体报 fs_short_n=1 / fs_short_parts=[2]" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"fs_short_n\"]==1 and d[\"fs_short_parts\"]==[2],d'"
ck "parts 里每个分区都带 fs_mb（p2=4, p3=2048）" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));p=d[\"parts\"];assert p[1][\"fs_mb\"]==4 and p[2][\"fs_mb\"]==2048,[x[\"fs_mb\"] for x in p]'"
ck "parts 的 fs_short 只有 p2 为 true" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));p=d[\"parts\"];assert [x[\"fs_short\"] for x in p]==[False,True,False],[x[\"fs_short\"] for x in p]'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FS_GROW=1 sh "$T/g68-install" resizefs nvme0n20 2 >/dev/null 2>&1
ck "resizefs 带分区号 2 → 退出码 0"   "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "e2fsck 打在 p2 上（不是 p3）"     "grep -q 'e2fsck -f -p .*nvme0n20p2' \"$SHIMLOG\" && ! grep -q 'nvme0n20p3' \"$SHIMLOG\""
ck "resize2fs 打在 p2 上"             "grep -q 'resize2fs .*nvme0n20p2' \"$SHIMLOG\""
ck "日志写「文件系统 4 → 64 MiB」"     "grep -q '文件系统 4 → 64 MiB' \"$T/tmp/g68-install.log\""
ck "没动分区表（没调 sfdisk）"         "! grep -q sfdisk \"$SHIMLOG\""
sh "$T/g68-install" space nvme0n20 > "$T/out.json" 2>/dev/null
ck "扩完 fs_short_n=0 / fs_short_parts=[]" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"fs_short_n\"]==0 and d[\"fs_short_parts\"]==[],d'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
sh "$T/g68-install" resizefs nvme0n20 9 >/dev/null 2>&1
ck "分区号不存在（9）→ 退出码 2"      "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志说「没有第 9 个分区」"         "grep -q '没有第 9 个分区' \"$T/tmp/g68-install.log\""
ck "分区号不存在时不跑 e2fsck"         "! grep -q e2fsck \"$SHIMLOG\""
out=$(sh "$T/g68-install" resizefs nvme0n20 abc 2>/dev/null); rc=$?
ck "分区号不是数字 → 直接报错 exit 2"  "[ \"$rc\" = 2 ] && echo \"\$out\" | grep -q '分区号必须是数字'"
# 不写分区号时仍是「最后分区」老行为（p3）
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FS_GROW=0 sh "$T/g68-install" resizefs nvme0n20 >/dev/null 2>&1
ck "不写分区号 → 还是扩最后分区 p3（已满→noop）" \
   "grep -q 'nvme0n20p3' \"$T/tmp/g68-install.log\" && grep -q '无需改动' \"$T/tmp/g68-install.log\""

echo "== 25) v0.6.16（B1）：MBR 主分区槽位（mbr_slots_left / mbr_full）—— 全从分区表算，满了给「并进最后分区」的路"
#  真机场景：immortalwrt 镜像自带 p1/p2/p3 + 用户新建的 p4（Docker，没占满）→ MBR 4/4 满，
#  盘尾 237 GiB 建不了新分区。B1：space 报槽位，页面黄条 + 一键把最后分区扩到最大（grow + resize2fs）。
mkdisk nvme0n21 "$TOTAL" "$P3"
export FAKE_DISK=nvme0n21 FAKE_TABLE=dos
unset FAKE_DUMP_PARTS
sh "$T/g68-install" space nvme0n21 > "$T/out.json" 2>/dev/null
ck "dos + 3 个主分区 → mbr_slots_left=1" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"mbr_slots_left\"]==1,d'"
ck "dos + 3 个主分区 → mbr_full=false" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"mbr_full\"] is False,d'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
sh "$T/g68-install" partadd nvme0n21 1024 --inode 4096 --label docker >/dev/null 2>&1
ck "建第 4 个（最后一个槽位）→ 退出码 0" "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
sh "$T/g68-install" space nvme0n21 > "$T/out.json" 2>/dev/null
ck "4/4 满 → mbr_slots_left=0 / mbr_full=true" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"mbr_slots_left\"]==0 and d[\"mbr_full\"] is True,d'"
ck "last_num=4 / last_part=nvme0n21p4" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"last_num\"]==4 and d[\"last_part\"]==\"nvme0n21p4\",d'"
ck "last_max_mb=8092（按盘尾算，不是写死的容量）" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"last_max_mb\"]==8092,d[\"last_max_mb\"]'"
ck "growable=true（满了也还能把最后分区扩到最大）" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"growable\"] is True,d'"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
sh "$T/g68-install" partadd nvme0n21 100 >/dev/null 2>&1
ck "再建第 5 个 → 退出码 2"               "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「4 个主分区」"                 "grep -q '4 个主分区' \"$T/tmp/g68-install.log\""
ck "日志给出「并进最后分区」的 grow 命令（大小是算出来的 8092）" \
   "grep -q 'grow nvme0n21 8092' \"$T/tmp/g68-install.log\""
ck "被拒绝时没调 sfdisk --append"         "! grep -q -- '--append' \"$SHIMLOG\""
# 页面那个「扩到最大」按钮 = grow <盘> <last_max_mb>：真跑一遍必须成功、尺寸到位、空间用尽
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
sh "$T/g68-install" grow nvme0n21 8092 >/dev/null 2>&1
ck "grow 到 last_max_mb → 退出码 0"       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "p4 尺寸 = 8092 MiB（$(( 8092 * 2048 )) 扇区）" \
   "[ \"\$(cat \"$T/sys/block/nvme0n21/nvme0n21p4/size\")\" = $(( 8092 * 2048 )) ]"
ck "e2fsck + resize2fs 都在 p4 上跑过"    "grep -q 'e2fsck -f -p .*nvme0n21p4' \"$SHIMLOG\" && grep -q 'resize2fs .*nvme0n21p4' \"$SHIMLOG\""
sh "$T/g68-install" space nvme0n21 > "$T/out.json" 2>/dev/null
ck "扩到最大后 free_mb=0 / growable=false / 槽位仍是 0" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"free_mb\"]==0 and d[\"growable\"] is False and d[\"mbr_slots_left\"]==0,d'"
# GPT 盘没有「4 个主分区」这个限制 → slots_left=-1 / mbr_full=false（页面不该对 GPT 报 MBR 满）
FAKE_TABLE=gpt sh "$T/g68-install" space nvme0n21 > "$T/out.json" 2>/dev/null
ck "GPT（4 个分区）→ mbr_slots_left=-1 / mbr_full=false" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"mbr_slots_left\"]==-1 and d[\"mbr_full\"] is False,d'"
ck "GPT 带 4 个分区时 last_num 照样是 4" \
   "python3 -c 'import json;d=json.load(open(\"$T/out.json\"));assert d[\"last_num\"]==4,d'"
export FAKE_TABLE=dos

echo "======== 结果: PASS=$pass FAIL=$fail ========"
[ "$fail" = 0 ]
