#!/bin/bash
# =============================================================================
#  g68-fallback 本地桩测试（v0.3 秒级兜底）
#    用假的 /sys/class/net + 打桩的 ip/udhcpc/dnsmasq，验证 4 个场景的控制流和耗时
#    用法: bash test-g68-fallback.sh <g68-fallback 路径>
# =============================================================================
src="${1:?用法: test-g68-fallback.sh <g68-fallback>}"
BASE=/tmp/fbtest
pass=0; fail=0

setup() {
	rm -rf "$BASE"; mkdir -p "$BASE"/{sys/class/net,tmp,stub,etc,bin}
	# 场景脚本里的绝对路径换成假路径
	# 注意顺序：/tmp/ 必须先换（$BASE 自身就在 /tmp 下，反了会变成 /tmp/fbtest/tmp/fbtest/…）
	sed -e "s#/tmp/#$BASE/tmp/#g" \
	    -e "s#/sys/class/net/#$BASE/sys/class/net/#g" \
	    -e "s#/usr/sbin/dnsmasq#$BASE/stub/dnsmasq#g" \
	    -e "s#/proc/uptime#$BASE/uptime#g" \
	    -e "s#/etc/g68-pass#$BASE/etc/g68-pass#g" "$src" > "$BASE/fallback.sh"
	echo g68rescue > "$BASE/etc/g68-pass"
	echo "100.00 200.00" > "$BASE/uptime"
	chmod +x "$BASE/fallback.sh"

	# ---- stub: udhcpc ----
	cat > "$BASE/stub/udhcpc" <<'EOS'
#!/bin/bash
ST=$FB_BASE
sc=$(cat "$ST/scenario" 2>/dev/null)
echo "udhcpc $*" >> "$ST/udhcpc.log"
iface=eth0
while [ $# -gt 0 ]; do case "$1" in -i) iface="$2"; shift 2;; *) shift;; esac; done
lease="$iface 192.168.1.1 192.168.1.50 255.255.255.0 192.168.1.1"
case "$sc" in
  server)  # 有服务器，netifd 约 1 秒后把地址配上
           echo "$lease" >> "$ST/tmp/g68-dhcp-servers"
           ( sleep 1; echo 192.168.1.50 > "$ST/lease"; echo eth0 > "$ST/lease_if" ) &
           exit 0;;
  late)    # 前 8 秒不应答（模拟路由器/交换机慢），之后才应答
           if [ "$(date +%s)" -ge "$(cat "$ST/late_at")" ]; then
               echo "$lease" >> "$ST/tmp/g68-dhcp-servers"; exit 0
           fi; exit 1;;
  slownet) # 有服务器，但 netifd 一直配不上地址 → 走 apply_lease
           echo "$iface 192.168.1.1 192.168.1.77 255.255.255.0 192.168.1.1" >> "$ST/tmp/g68-dhcp-servers"; exit 0;;
  *)       exit 1;;
esac
EOS
	# ---- stub: dnsmasq ----
	cat > "$BASE/stub/dnsmasq" <<'EOS'
#!/bin/bash
ST=$FB_BASE
echo "dnsmasq $*" >> "$ST/dnsmasq.log"
pidf=""
while [ $# -gt 0 ]; do case "$1" in --pid-file=*) pidf="${1#*=}";; esac; shift; done
[ -n "$pidf" ] && echo $$ > "$pidf"
trap 'echo dnsmasq-killed >> "$ST/dnsmasq.log"; exit 0' TERM INT
sleep 120
EOS
	# ---- stub: ip ----
	cat > "$BASE/stub/ip" <<'EOS'
#!/bin/bash
ST=$FB_BASE
echo "ip $*" >> "$ST/ip.log"
case "$1 $2" in
  "addr show")
    if [ -f "$ST/lease" ] && [ "$(cat "$ST/lease_if" 2>/dev/null)" = "$3" ]; then
        echo "    inet $(cat "$ST/lease")/24 brd 192.168.1.255 scope global $3"
    fi
    if [ -f "$ST/static" ] && [ "$(cat "$ST/static_if" 2>/dev/null)" = "$3" ]; then
        echo "    inet 192.168.99.99/24 scope global $3"
    fi;;
  "addr add")
    if [ "$3" = "192.168.99.99/24" ]; then touch "$ST/static"; echo "$5" > "$ST/static_if"
    else echo "${3%%/*}" > "$ST/lease"; echo "$5" > "$ST/lease_if"; fi;;
  "addr del") rm -f "$ST/static";;
esac
exit 0
EOS
	chmod +x "$BASE"/stub/*
	cp -a "$BASE/stub"/* "$BASE/bin/"
}

# 运行一个场景，$1=场景名，$2=跑多少秒
run() {
	local sc="$1" secs="$2"
	setup
	echo "$sc" > "$BASE/scenario"
	echo $(( $(date +%s) + 8 )) > "$BASE/late_at"
	mkdir -p "$BASE/sys/class/net/eth0" "$BASE/sys/class/net/eth1" "$BASE/sys/class/net/lo"
	if [ "$3" = "nocarr" ]; then echo 0 > "$BASE/sys/class/net/eth0/carrier"; else echo 1 > "$BASE/sys/class/net/eth0/carrier"; fi
	echo 0 > "$BASE/sys/class/net/eth1/carrier"
	FB_BASE="$BASE" PATH="$BASE/bin:$PATH" sh -c ". $BASE/fallback.sh; boot" > "$BASE/out.log" 2>&1 &
	local t0=$(date +%s)
	sleep "$secs"
	local t1=$(date +%s)
	echo "--- 场景 $sc (跑了 ${secs}s, 墙钟 $((t1-t0))s) ---"
	sed 's/^/    /' "$BASE/out.log"
}

check() { # $1=描述 $2=条件命令
	if eval "$2"; then echo "  [PASS] $1"; pass=$((pass+1));
	else echo "  [FAIL] $1"; fail=$((fail+1)); fi
}

# ---------- 场景 A：网络里有 DHCP 服务器 ----------
run server 5
check "A 打印了 DHCP 模式" "grep -q 'DHCP 模式' $BASE/out.log"
check "A 打印了 URL" "grep -q 'http://192.168.1.50/' $BASE/out.log"
check "A 没起 dnsmasq" "[ ! -f $BASE/dnsmasq.log ]"

# ---------- 场景 B：没有 DHCP 服务器（直连笔记本） ----------
run noserver 9
check "B 起了静态 192.168.99.99" "grep -q 'ip addr add 192.168.99.99/24' $BASE/ip.log"
check "B 起了 dnsmasq" "grep -q 'dhcp-range=192.168.99.100,192.168.99.200' $BASE/dnsmasq.log"
check "B 打印静态 URL" "grep -q 'http://192.168.99.99/' $BASE/out.log"
check "B 没走 DHCP 模式" "! grep -q 'DHCP 模式' $BASE/out.log"

# ---------- 场景 C：两个网口都没载波 ----------
run noserver 9 nocarr
check "C 仍兜底到 eth0（无载波时取第一个网口）" "grep -q 'eth0 兜底静态' $BASE/out.log"
check "C 起了 dnsmasq" "grep -q dhcp-range $BASE/dnsmasq.log"

# ---------- 场景 D：兜底后才发现外部服务器 → 收摊 ----------
run late 26
check "D 先兜底" "grep -q '兜底静态' $BASE/out.log"
check "D 探测到外部服务器后关闭 dnsmasq" "grep -q '检测到外部 DHCP 服务器' $BASE/out.log"
check "D 撤掉静态地址" "grep -q 'ip addr del 192.168.99.99/24' $BASE/ip.log"
check "D 改用 DHCP 地址打印 URL" "grep -q 'http://192.168.1.50/' $BASE/out.log"

# ---------- 场景 E：有服务器但 netifd 没配上 → apply_lease ----------
run slownet 6
check "E 用探测租约自己配网卡" "grep -q '用探测拿到的租约直接配网卡' $BASE/out.log"
check "E 配上 192.168.1.77" "grep -q 'ip addr add 192.168.1.77/24' $BASE/ip.log"
check "E 加了默认路由" "grep -q 'route replace default via 192.168.1.1' $BASE/ip.log"

echo "======== 结果: PASS=$pass FAIL=$fail ========"
[ "$fail" = 0 ]
