#!/bin/bash
# =============================================================================
#  g68-install images 扫描逻辑的回归测试（v0.6.3）
#
#  背景（真机 bug，v0.6.2）：网页点开「系统安装」直接卡死 —— 页面 load() 里 await
#  g68-install images，而 images 会 mount 每个分区 + 对整个 U 盘 find -maxdepth 3，
#  U 盘文件多时几十秒，rpcd 的 file.exec 默认 120 秒一到就把进程 kill 掉
#  → 页面空白两分钟、最后还"没扫到本地镜像"。
#
#  v0.6.3 的约束（这个测试就锁这几条）：
#    1. 默认只扫**挂载点根目录**（maxdepth 1），子目录里的镜像不列 → 快
#    2. --deep 才扫 3 层（老行为，显式按钮才用）
#    3. 有**时间预算**：find 被卡住也要在预算内返回 partial=true（不阻塞到 120s）
#    4. 结果写缓存，--cached 秒回；JSON 能被 json.loads 解析
#
#  用法: bash test-g68-scan.sh <g68-install 路径> <installer.sh 路径>
# =============================================================================
set -u
src="${1:?}"; ins="${2:?}"
T=/tmp/g68scantest
rm -rf "$T"; mkdir -p "$T"/{tmp,mnt/media0/sub,media,root,etc}

# 假 U 盘：根目录一个 gz、子目录里一个 img（只有 --deep 才该看到它）
gzip -c /dev/null > "$T/mnt/media0/openwrt-24.10.armv8.img.gz"
: > "$T/mnt/media0/sub/deep-one.img"
# /tmp 里一份（镜像直接拷在系统盘 /tmp 的老行为，要保留）
: > "$T/tmp/SPI-full-luci-v0.6.2.img.gz"

grep -v '^export PATH=' "$ins" > "$T/installer-test.sh"; chmod +x "$T/installer-test.sh"
grep -v '^export PATH=' "$src" > "$T/g68-install.src"
# 只改路径相关：/tmp（缓存/候选文件）、installer 库位置；根目录用 G68_IMAGE_ROOTS 注入，
# /proc/mounts 用 G68_PROC_MOUNTS 注入（避免 sed 在 /mnt 和 /tmp 上互相打架）
sed -e "s#/tmp/g68-#$T/tmp/g68-#g" \
    -e "s#/usr/local/bin/g68-installer.sh#$T/installer-test.sh#g" \
    "$T/g68-install.src" > "$T/g68-install"
chmod +x "$T/g68-install"
# 假 /proc/mounts（空）：测试机自己的挂载点别混进来
: > "$T/proc_mounts"
export G68_PROC_MOUNTS="$T/proc_mounts"
export G68_IMAGE_ROOTS="$T/mnt/media0 $T/tmp"

pass=0; fail=0
ck() { if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1)); else echo "  [FAIL] $1"; fail=$((fail+1)); fi; }
jget() { python3 -c "import json;d=json.load(open('$T/out.json'));print($1)" 2>/dev/null; }

echo "== 1) 默认扫描：只扫挂载点根目录（maxdepth 1）"
sh "$T/g68-install" images > "$T/out.json" 2>/dev/null
rc=$?
ck "命令成功 rc=0"                 "[ \"$rc\" = 0 ]"
ck "输出是合法 JSON"               "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "找到 2 个（U 盘根 gz + /tmp 的）" "[ \"\$(jget 'd[\"count\"]')\" = 2 ]"
ck "U 盘根目录 gz 在 items 里"      "jget 'any(i[\"path\"].endswith(\"openwrt-24.10.armv8.img.gz\") for i in d[\"items\"])' | grep -q True"
ck "子目录的 img 不在（depth=1）"   "jget 'any(i[\"path\"].endswith(\"deep-one.img\") for i in d[\"items\"])' | grep -q False"
ck "depth 字段=1"                  "[ \"\$(jget 'd[\"depth\"]')\" = 1 ]"
ck "partial=false"                 "[ \"\$(jget 'd[\"partial\"]')\" = False ]"
ck "items 带 size_bytes"           "jget 'all(i[\"size_bytes\"] >= 0 for i in d[\"items\"])' | grep -q True"

echo "== 2) --deep：3 层，能看到子目录里的镜像"
sh "$T/g68-install" images --deep > "$T/out.json" 2>/dev/null
ck "deep 扫到子目录的 img"          "jget 'any(i[\"path\"].endswith(\"deep-one.img\") for i in d[\"items\"])' | grep -q True"
ck "deep 后 count=3"               "[ \"\$(jget 'd[\"count\"]')\" = 3 ]"
ck "depth 字段=3"                  "[ \"\$(jget 'd[\"depth\"]')\" = 3 ]"

echo "== 3) --cached：直接吐上次结果（不重新扫）"
sh "$T/g68-install" images --cached > "$T/out2.json" 2>/dev/null
ck "--cached 有刚才的结果"          "grep -q 'deep-one.img' \"$T/out2.json\""

echo "== 4) 时间预算：find 被卡住也要在预算内返回 partial=true"
mkdir -p "$T/slowbin"
cat > "$T/slowbin/find" <<EOF
#!/bin/sh
# 模拟 U 盘卡住：先吐 1 条匹配（证明"已扫到的先返回"），然后卡 60 秒
echo "$T/mnt/media0/openwrt-24.10.armv8.img.gz"
sleep 60
EOF
chmod +x "$T/slowbin/find"
t0=$(date +%s)
PATH="$T/slowbin:$PATH" G68_SCAN_BUDGET=2 sh "$T/g68-install" images > "$T/out.json" 2>/dev/null
took=$(( $(date +%s) - t0 ))
ck "预算 2 秒内返回（实际 ${took}s）" "[ \"$took\" -le 6 ]"
ck "partial=true（被截断）"          "[ \"\$(jget 'd[\"partial\"]')\" = True ]"
ck "卡住前已扫到的仍在结果里"        "jget 'd[\"count\"]' | grep -qE '^[1-9]'"
ck "没等满 60 秒"                   "[ \"$took\" -lt 30 ]"

echo "== 5) 没有缓存时 --cached 返回空壳 JSON（页面不会解析失败）"
rm -f "$T/tmp/g68-images.json"
sh "$T/g68-install" images --cached > "$T/out.json" 2>/dev/null
ck "空缓存也是合法 JSON"            "python3 -c 'import json;json.load(open(\"$T/out.json\"))'"
ck "空缓存 count=0"                 "[ \"\$(jget 'd[\"count\"]')\" = 0 ]"

echo "== 6) --budget 参数（命令行给预算）"
t0=$(date +%s)
PATH="$T/slowbin:$PATH" sh "$T/g68-install" images --budget 1 > "$T/out.json" 2>/dev/null
took=$(( $(date +%s) - t0 ))
ck "--budget 1 生效（${took}s 返回）" "[ \"$took\" -le 5 ]"
ck "budget 字段=1"                  "[ \"\$(jget 'd[\"budget\"]')\" = 1 ]"

echo "======== 结果: PASS=$pass FAIL=$fail ========"
[ "$fail" = 0 ]
