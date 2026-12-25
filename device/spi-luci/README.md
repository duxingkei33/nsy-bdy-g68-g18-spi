# device/spi-luci —— SPI 应急系统 B 方案（OpenWrt + LuCI）

和 A 方案（`device/spi-system`，Alpine + ttyd + dialog）同一套 U-Boot / 同一套内核，
只把 **rootfs 换成 OpenWrt 24.10.1 官方 aarch64 包拼出来的最小系统**，因此自带：

- **LuCI**（`http://<板子IP>/`，root / `g68rescue`，可在 `G68_ROOT_PASS` 改）
- **ttyd** 浏览器终端（`http://<板子IP>:7681/`）
- uci / ubus / procd / netifd / uhttpd 全在 → 后面加「安装到磁盘」的 LuCI 页面（B2）不用自己写后端框架

## 怎么拼出来的（不用编 OpenWrt，直接下官方 ipk）

`luci-rootfs.py`：
1. 拉 `downloads.openwrt.org/releases/24.10.1` 的 4 个 Packages 索引
   （`targets/rockchip/armv8` + `packages/aarch64_cortex-a53/{base,luci,packages}`）
2. 从 seed 列表（base-files/busybox/procd/uci/rpcd/ubus/netifd/uhttpd + luci-base/luci-mod-*/luci-app-ttyd/ttyd +
   e2fsprogs/sfdisk/blkid/lsblk/fdisk）递归解析 Depends（支持 Provides: 虚拟包名），
   忽略 kmod/libc 这类由我们内建内核提供的依赖 → 87 个包 ≈ 5.4 MiB ipk
3. 解包进 rootfs，覆盖 `files/` 下的配置，设 root 口令，建 `/etc/rc.d/S*` 启动链接
4. `build-luci.sh` 再打 `cpio.gz` + FIT（kernel 与 A 方案完全相同的一份）

## 本机实测（2026-12-25）

- rootfs 未压缩 19 MiB → `tar.gz` 5.42 MiB
- 估算 `sys-luci.itb` ≈ 6.68(kernel gz) + 0.066(dtb) + 5.42(ramdisk) ≈ **12.2 MiB**（U-Boot `sf read` 窗口 16 MiB）
- 内含 `/sbin/init`(procd)、`/usr/bin/ucode`、`/usr/bin/ttyd`、`/www/cgi-bin/luci`、`/etc/rc.common`

## 与 A 方案的差异（`files/` 覆盖）

| 文件 | 作用 |
|---|---|
| `init` | initramfs 的 /init：只挂 proc/sys/dev/tmpfs，然后 `exec /sbin/init`(procd) |
| `etc/config/network` + `etc/uci-defaults/99-g68-network` | 自适应网口名写 `lan`，proto dhcp |
| `etc/config/uhttpd` | 只开 HTTP 80（没有 px5g，不做 https），显式给 `ubus_prefix /ubus` 给 LuCI 用 |
| `etc/init.d/rcS` | OpenWrt 官方包集合里没有 `/etc/init.d/rcS`，按同样语义自己实现（跑 `/etc/rc.d/S*`） |
| `etc/init.d/g68-fallback` | 18s 没拿到 DHCP 就给网口加静态 `192.168.99.99/24`，并把 LuCI 地址打到串口 |
| `etc/config/ttyd` | `@lan` + 7681 + `/bin/login` |

## CI

`spi-release.yml` 新增：`with_luci` 输入（默认 false）、`luci` job、`pack-luci` job；
`with_luci=true` 时产出 `sys-luci.itb` 与整机 `SPI-full-luci.img`（U-Boot 与 A 方案共用）。
