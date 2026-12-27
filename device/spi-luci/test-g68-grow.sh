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
  *--dump*)
      printf 'label: %s\n' "${FAKE_TABLE:-dos}"
      ;;
  *-N*)
      # 模拟 size=+：扩到盘尾（GPT 还要留 33 扇区）
      num=$(printf '%s' "$*" | sed -n 's/.*-N \([0-9][0-9]*\).*/\1/p')
      diskm="${FAKE_DISK:-}"
      p="$G68_SYSFS/block/$diskm/${diskm}p$num"
      [ -d "$p" ] || { echo "sfdisk: no such partition p$num" >&2; exit 1; }
      # 读 stdin：必须是显式 start=/size=（不准再用 size=+，util-linux 2.37 不认）
      line=""; IFS= read -r line || true
      case "$line" in *size=+) echo "sfdisk: size=+ 不被接受（2.37 会报 unsupported command）" >&2; exit 1;; esac
      want=$(printf '%s' "$line" | sed -n 's/.*size=\([0-9][0-9]*\).*/\1/p')
      [ -n "$want" ] || { echo "sfdisk: 输入里没解析到 size=：[$line]" >&2; exit 1; }
      # FAKE_NOUPDATE=1：模拟「分区表写了但内核没重读」（sfdisk 照样返回 0）
      [ "${FAKE_NOUPDATE:-0}" = 1 ] && { echo "sfdisk: (模拟) 未重读分区表" >&2; exit 0; }
      st=$(cat "$p/start")
      tot=$(cat "$G68_SYSFS/block/$diskm/size")
      rsv=0
      [ "${FAKE_TABLE:-dos}" = gpt ] && rsv=${FAKE_RSV:-33}
      exp=$(( tot - rsv - st ))
      [ "$want" = "$exp" ] || { echo "sfdisk: 传的 size=$want 与预期 $exp 不符" >&2; exit 1; }
      echo "$want" > "$p/size"
      echo "sfdisk: grew p$num to $want sectors" >&2
      ;;
esac
exit 0
EOS
cat > "$T/bin/blkid" <<'EOS'
#!/bin/sh
case "$1" in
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
FAKE_FS=f2fs sh "$T/g68-install" grow nvme0n1 >/dev/null 2>&1
ck "f2fs：退出码 2"                 "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "f2fs：日志写「只支持 ext2/3/4」" "grep -q '只支持 ext2/3/4' \"$T/tmp/g68-install.log\""
ck "f2fs：没动分区表"               "! grep -q -- '-N ' \"$SHIMLOG\""
export FAKE_FS=ext4

echo "== 4) 分区在用（挂在 /mnt/0）→ growable=false + grow 拒绝（不主动 umount）"
mkdisk nvme0n2 "$TOTAL" "$P3"
printf '%s/nvme0n2p3 /mnt/0 ext4 rw 0 0\n' "$T/dev" > "$T/proc_mounts"
FAKE_DISK=nvme0n2 sh "$T/g68-install" space nvme0n2 > "$T/out.json" 2>/dev/null
ck "growable=false（在用）"         "[ \"\$(jget 'd[\"growable\"]')\" = False ]"
ck "last_in_use 写着挂载点"         "jget 'd[\"last_in_use\"]' | grep -q '/mnt/0'"
: > "$SHIMLOG"
FAKE_DISK=nvme0n2 sh "$T/g68-install" grow nvme0n2 >/dev/null 2>&1
ck "退出码 2"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写明「正在使用」"           "grep -q '正在使用' \"$T/tmp/g68-install.log\""
ck "没调 sfdisk -N（没动表）"       "! grep -q -- '-N ' \"$SHIMLOG\""
: > "$T/proc_mounts"

echo "== 5) 已在盘尾（没空余）→ 幂等 noop：成功返回、不动表"
mkdisk nvme0n3 524288 319488     # p3 正好到盘尾
FAKE_DISK=nvme0n3 sh "$T/g68-install" space nvme0n3 > "$T/out.json" 2>/dev/null
ck "free_sectors=0 → growable=false" "[ \"\$(jget 'd[\"free_sectors\"]')\" = 0 ] && [ \"\$(jget 'd[\"growable\"]')\" = False ]"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_DISK=nvme0n3 sh "$T/g68-install" grow nvme0n3 >/dev/null 2>&1
ck "noop 退出码 0"                  "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "日志写「已经是最大」"           "grep -q '已经是最大' \"$T/tmp/g68-install.log\""
ck "幂等：没调 sfdisk -N"           "! grep -q -- '-N ' \"$SHIMLOG\""

echo "== 6) grow：sfdisk -N 3 传显式 start/size → 回读 sysfs 校验 → e2fsck -f -p → resize2fs"
mkdisk nvme0n4 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_DISK=nvme0n4 sh "$T/g68-install" grow nvme0n4 >/dev/null 2>&1
ck "退出码 0"                       "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 0 ]"
ck "sfdisk --force -N 3 被调用"     "grep -q 'sfdisk --force -N 3' \"$SHIMLOG\""
ck "回读校验：p3 扩到盘尾（$(( TOTAL - 204800 )) 扇区）" \
   "[ \"\$(cat \"$T/sys/block/nvme0n4/nvme0n4p3/size\")\" = $(( TOTAL - 204800 )) ]"
ck "日志有「回读校验通过」"         "grep -q '回读校验通过' \"$T/tmp/g68-install.log\""
ck "e2fsck -f -p 在 p3 上跑过（不带 -f 时 resize2fs 会拒绝干活）" "grep -q 'e2fsck -f -p .*nvme0n4p3' \"$SHIMLOG\""
ck "resize2fs 在 p3 上跑过"         "grep -q 'resize2fs .*nvme0n4p3' \"$SHIMLOG\""
ck "日志有 OK"                      "grep -q 'OK: .*nvme0n4' \"$T/tmp/g68-install.log\""
ck "progress 写到 3/3 done"         "grep -q 'PROGRESS 3/3 done' \"$T/tmp/g68-install.log\""

echo "== 7) 内核没重读分区表（sfdisk 返回 0 但 sysfs 没变）→ 必须 FAIL，不能假成功"
mkdisk nvme0n5 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"; echo 0 > "$T/tmp/g68-install.state"
FAKE_NOUPDATE=1 FAKE_DISK=nvme0n5 sh "$T/g68-install" grow nvme0n5 >/dev/null 2>&1
ck "退出码 2（不许报成功）"         "[ \"\$(tail -1 \"$T/tmp/g68-install.state\")\" = 2 ]"
ck "日志写「内核未重读分区表」"     "grep -q '内核未重读分区表' \"$T/tmp/g68-install.log\""
ck "日志给出 got/want"              "grep -q 'want=' \"$T/tmp/g68-install.log\""
ck "没跑 e2fsck / resize2fs"        "! grep -q 'resize2fs' \"$SHIMLOG\""

echo "== 8) e2fsck 报错（rc=4）→ FAIL，不跑 resize2fs"
mkdisk nvme0n6 "$TOTAL" "$P3"
: > "$SHIMLOG"; : > "$T/tmp/g68-install.log"
FAKE_FSRC=4 FAKE_DISK=nvme0n6 sh "$T/g68-install" grow nvme0n6 >/dev/null 2>&1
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

echo "======== 结果: PASS=$pass FAIL=$fail ========"
[ "$fail" = 0 ]
