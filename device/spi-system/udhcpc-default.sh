#!/bin/sh
# =============================================================================
#  最小 udhcpc 回调脚本（Alpine 的 busybox udhcpc -s 用）
#  只做三件事：配 IP、配默认路由、写 /etc/resolv.conf
# =============================================================================
: "${interface:=eth0}"

case "$1" in
    deconfig)
        ip addr flush dev "$interface" 2>/dev/null || true
        ip link set "$interface" up 2>/dev/null || true
        ;;
    bound|renew)
        # $mask 可能是点分十进制或前缀长度，统一折算成前缀
        case "$mask" in
            *.*) prefix=$(echo "$mask" | awk -F. '{ n = 0; for (i = 1; i <= 4; i++) { v = $i + 0; while (v > 0) { n += v % 2; v = int(v / 2) } } print n }') ;;
            *)   prefix="${mask:-24}" ;;
        esac
        ip addr flush dev "$interface" 2>/dev/null || true
        ip link set "$interface" up 2>/dev/null || true
        ip addr add "$ip/$prefix" dev "$interface" 2>/dev/null || true
        if [ -n "$router" ]; then
            for r in $router; do
                ip route add default via "$r" 2>/dev/null || true
            done
        fi
        if [ -n "$dns" ]; then
            : > /etc/resolv.conf
            for d in $dns; do
                echo "nameserver $d" >> /etc/resolv.conf
            done
        fi
        ;;
esac
exit 0
