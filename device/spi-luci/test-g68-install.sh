#!/bin/bash
# =============================================================================
#  g68-install 本地桩测试（list / images / status 的 JSON 是否合法）
#    用假 /sys/block + 假挂载点，把绝对路径 sed 成临时目录后真跑脚本
#    用法: bash test-g68-install.sh <g68-install 路径> <installer.sh 路径>
# =============================================================================
set -u
src="${1:?}"; ins="${2:?}"
T=/tmp/g68itest
rm -rf "$T"; mkdir -p "$T"/{sys/block,nvme0n1,nvme0n1/nvme0n1p1,nvme0n1/nvme0n1p2,dev,mnt,media,root,tmp,etc}

# --- 假磁盘：一块 NVMe（带 2 个分区，型号里有引号和反斜杠，考 JSON 转义）---
mkdir -p "$T/nvme0n1/device"
echo 1000215216 > "$T/nvme0n1/size"
printf 'SAMSUNG MZALQ512 "test\\x"\n' > "$T/nvme0n1/device/model"
echo 524288 > "$T/nvme0n1/nvme0n1p1/size"
echo 999686928 > "$T/nvme0n1/nvme0n1p2/size"
ln -sf "$T/nvme0n1" "$T/sys/block/nvme0n1"
: > "$T/dev/nvme0n1"
: > "$T/dev/null"; : > "$T/dev/console"   # sed 把 /dev/null 也换进了假目录，得建个空文件   # 假块设备（[ -b ] 检查在 harness 里已改成 [ -e ]）

# --- 假本地镜像文件 ---
dd if=/dev/zero of="$T/mnt/openwrt-24.10-rockchip-armv8.img.gz" bs=1M count=12 2>/dev/null
dd if=/dev/zero of="$T/mnt/istoreos.img" bs=1M count=3 2>/dev/null

# installer.sh 里 `export PATH=...` 会把桩目录踢出 PATH，测试用法去掉这一行
grep -v '^export PATH=' "$ins" > "$T/installer-test.sh"
chmod +x "$T/installer-test.sh"

# g68-install 自己也有 export PATH=...，同样去掉
grep -v '^export PATH=' "$src" > "$T/g68-install.src"

# --- 把绝对路径换到临时目录（/tmp 先换，否则会把 $T 里的 /tmp 再换一次）---
sed -e 's#\[ -b "/dev/#[ -e "/dev/#g' \
    -e "s#/tmp/#$T/tmp/#g" \
    -e "s#/sys/block#$T/sys/block#g" \
    -e "s#/dev/#$T/dev/#g" \
    -e "s#/mnt/#$T/mnt/#g" \
    -e "s#/media/#$T/media/#g" \
    -e "s#/root/#$T/root/#g" \
    -e "s#/etc/g68-fit.env#$T/etc/g68-fit.env#g" \
    -e "s#/usr/local/bin/g68-installer.sh#$T/installer-test.sh#g" \
    "$T/g68-install.src" > "$T/g68-install"
chmod +x "$T/g68-install"

# v0.6.11：list 里的分区也要走 sysfs 抽象（parts_lines 用 $G68_SYSFS）→ 得告诉脚本假 sysfs 在哪
export G68_SYSFS="$T/sys"

# blkid 打桩：给分区返回 fstype
cat > "$T/blkid" <<'EOS'
#!/bin/bash
case "$1" in
  *nvme0n1p1) echo "/dev/nvme0n1p1: UUID=\"AA\" TYPE=\"ext4\"";;
  *nvme0n1p2) echo "/dev/nvme0n1p2: UUID=\"BB\" TYPE=\"ext4\"";;
esac
EOS
chmod +x "$T/blkid"

pass=0; fail=0
ck() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; fail=$((fail+1)); fi; }

echo "== 1) list =="
out=$(PATH="$T:$PATH" sh "$T/g68-install" list)
echo "$out"
echo "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert isinstance(d,list) and len(d)==1, d
x=d[0]
assert x['dev']=='nvme0n1' and x['size_gib']>0
assert 'SAMSUNG' in x['model']
assert len(x['parts'])==2 and x['parts'][0]['fstype']=='ext4'
print('  [PASS] list JSON 合法，型号转义正确，2 个分区，fstype 取到')
" && pass=$((pass+1)) || { echo "  [FAIL] list JSON"; fail=$((fail+1)); }

echo "== 2) images =="
# v0.6.3 起 images 返回的是对象（{status,count,items:[…]}），且根目录可以 G68_IMAGE_ROOTS 注入；
# 这个用例早先写的是 v0.3 时代的裸数组 + 真 /mnt（已失效）。
out=$(G68_IMAGE_ROOTS="$T/mnt" PATH="$T:$PATH" sh "$T/g68-install" images)
echo "$out"
echo "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert d['status']=='ok' and d['count']==2, d
assert d['partial'] is False, d
names=sorted(x['path'].rsplit('/',1)[1] for x in d['items'])
assert names==['istoreos.img','openwrt-24.10-rockchip-armv8.img.gz'], names
assert all(x['size_mb']>=3 for x in d['items'])
print('  [PASS] images JSON 合法，扫到 2 个镜像带大小')
" && pass=$((pass+1)) || { echo "  [FAIL] images JSON"; fail=$((fail+1)); }

echo "== 3) status（无日志 / 有进度）=="
out=$(PATH="$T:$PATH" sh "$T/g68-install" status)
echo "$out"
echo "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert d['running'] is False and d['percent']==0 and d['exit']=='-', d
print('  [PASS] status 空闲态 JSON 合法')
" && pass=$((pass+1)) || { echo "  [FAIL] status 空闲"; fail=$((fail+1)); }

echo "PROGRESS 3/6 mount" > "$T/tmp/g68-install.log"
out=$(PATH="$T:$PATH" sh "$T/g68-install" status)
echo "$out"
echo "$out" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert d['percent']==50 and d['step']=='3/6' and 'mount' in d['progress'], d
print('  [PASS] status 进度 3/6 → percent=50')
" && pass=$((pass+1)) || { echo "  [FAIL] status 进度"; fail=$((fail+1)); }

echo "======== 结果: PASS=$pass FAIL=$fail ========"
