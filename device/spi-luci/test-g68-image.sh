#!/bin/bash
# =============================================================================
#  g68-install image 本地来源的回归测试：**必须先把源拷到 /tmp 再写盘**
#
#  背景（真机风险）：用户可能选中"装着镜像的那块 U 盘"当目标盘。如果直接从源读、
#  同时往同一块盘 dd，写进去的是刚被覆盖的数据 → 镜像必坏。所以 run_image 对本地
#  来源必须先 cp 到 /tmp（tmpfs），再从副本写。
#
#  用法: bash test-g68-image.sh <g68-install 路径> <installer.sh 路径>
# =============================================================================
set -u
src="${1:?}"; ins="${2:?}"
T=/tmp/g68imgtest
rm -rf "$T"; mkdir -p "$T"/{sys/block,dev,mnt/media0,tmp,etc,media,root}

# 假目标盘（-b 检查在 harness 里改成 -e）与假 U 盘上的 gz 镜像
: > "$T/dev/sda"
dd if=/dev/urandom of="$T/mnt/media0/openwrt-test.img" bs=1M count=2 2>/dev/null
gzip -c "$T/mnt/media0/openwrt-test.img" > "$T/mnt/media0/IMG.GZ"
rm -f "$T/mnt/media0/openwrt-test.img"
want=$(gzip -dc "$T/mnt/media0/IMG.GZ" | wc -c)

grep -v '^export PATH=' "$ins" > "$T/installer-test.sh"; chmod +x "$T/installer-test.sh"
grep -v '^export PATH=' "$src" > "$T/g68-install.src"

sed -e 's#\[ -b "/dev/#[ -e "/dev/#g' \
    -e "s#/tmp/#$T/tmp/#g" \
    -e "s#/sys/block#$T/sys/block#g" \
    -e "s#/dev/#$T/dev/#g" \
    -e "s#/mnt/#$T/mnt/#g" \
    -e "s#/mnt/media#$T/mnt/media#g" \
    -e "s#/media/#$T/media/#g" \
    -e "s#/root/#$T/root/#g" \
    -e "s#/etc/g68-fit.env#$T/etc/g68-fit.env#g" \
    -e "s#/usr/local/bin/g68-installer.sh#$T/installer-test.sh#g" \
    "$T/g68-install.src" > "$T/g68-install"
chmod +x "$T/g68-install"

pass=0; fail=0
ck() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; fail=$((fail+1)); fi; }

echo "== 1) 本地 gz 镜像（大写 IMG.GZ）→ /dev/sda"
PATH="$T:$PATH" sh "$T/g68-install" image "$T/mnt/media0/IMG.GZ" sda >/dev/null 2>&1
rc=$?
got=$(wc -c < "$T/dev/sda" 2>/dev/null || echo 0)
log=$(cat "$T/tmp/g68-install.log" 2>/dev/null || true)
ck "写盘成功 rc=0"            "[ \"$rc\" = 0 ]"
ck "写出的字节数=解压后镜像"  "[ \"$got\" = \"$want\" ]"
ck "日志里有'先拷到 /tmp'"     "printf '%s' \"\$log\" | grep -q '先拷到 /tmp'"
ck "日志里有'从 /tmp 的副本写盘'" "printf '%s' \"\$log\" | grep -q '从 /tmp 的副本写盘'"
ck "临时副本已清理"           "! ls $T/tmp/g68-image.* >/dev/null 2>&1"

echo "== 2) 源文件也是目标盘（模拟：源就放在 /dev/sda 里无意义，改为验证源不被改动）"
before=$(sha256sum "$T/mnt/media0/IMG.GZ" | awk '{print $1}')
PATH="$T:$PATH" sh "$T/g68-install" image "$T/mnt/media0/IMG.GZ" sda >/dev/null 2>&1
after=$(sha256sum "$T/mnt/media0/IMG.GZ" | awk '{print $1}')
ck "源镜像文件未被改动"        "[ \"$before\" = \"$after\" ]"

echo "======== 结果: PASS=$pass FAIL=$fail ========"
[ "$fail" = 0 ]
