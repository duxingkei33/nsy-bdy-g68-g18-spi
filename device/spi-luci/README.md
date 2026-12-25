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

- v0.1：rootfs 19 MiB 未压缩 / 5.42 MiB gz → `sys-luci.itb` **12,126,997 B**（11.57 MiB）
- v0.2（加 dnsmasq + 安装器 + LuCI 页面）：initramfs 5.55 MiB gz → `sys-luci.itb` **12,295,701 B**（11.73 MiB，窗口 16 MiB，余 4.4 MiB）
- 内含 `/sbin/init`(procd)、`/usr/sbin/uhttpd`、`/usr/bin/ttyd`、`/www/cgi-bin/luci`、`/usr/sbin/dnsmasq`、`/usr/sbin/g68-install`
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
| `etc/init.d/g68-fallback` | v0.2 起：**所有网口都试 DHCP**（lan=eth0 / lan2=eth1），18s 一个都没拿到 → 第一个有载波的口配静态 `192.168.99.99/24` + **起 dnsmasq 只做 DHCP**（`192.168.99.100-200`）→ 网线直连的电脑自动拿 IP，浏览器开 `http://192.168.99.99/` |
| `etc/uci-defaults/99-g68-network` | 首次启动把所有物理网口都写成 proto dhcp 的接口（lan / lan2 …） |
| `usr/sbin/g68-install` | 非交互安装 CLI：`list`（磁盘 JSON）/ `install <盘> [--bg]` / `image <url\|路径> <盘> [--bg]` / `status`（进度 JSON）/ `log` |
| `usr/share/luci/menu.d/luci-app-g68-installer.json` | LuCI 侧栏加一级菜单「**系统安装**」 |
| `usr/share/rpcd/acl.d/luci-app-g68-installer.json` | 给该页面 rpcd 权限：`g68-install` exec、日志 read、`reboot` exec |
| `www/luci-static/resources/view/g68/install.js` | **LuCI 页面**：列出扫描到的磁盘+分区 → 点选 → 「安装到选中磁盘…」弹确认（默认在「返回（不做任何改动）」）→ 后台跑 `g68-install install <盘> --bg` → 每 3 秒轮询进度/日志 |

## 安装逻辑复用 A 方案

安装（GPT 256MiB /boot + 剩余 /、mke2fs、从 SPI FIT 按偏移取内核+dtb 并校验 sha256、写 fstab + extlinux.conf）
**只有一份代码**：`device/spi-system/installer.sh` 里的 `install_core <盘> <boot_uuid> <root_uuid>`。
- A 方案：dialog 向导（`install_wizard`）调它，出错弹窗
- B 方案：`g68-install` CLI 调它，进度写 `PROGRESS n/6 xxx` 到 `/tmp/g68-install.log`，状态写 `/tmp/g68-install.state`
- `build-luci.sh` 会把 `/etc/g68-fit.env`（内核/dtb 在 FIT 里的偏移+sha256）两遍收敛生成 —— 和 A 一样的做法

装完不动 SPI、不写 bootloader：U-Boot bootstd 扫 usb → mmc0 → nvme 时读盘上的 `/boot/extlinux/extlinux.conf`。

## CI

`spi-release.yml` 新增：`with_luci` 输入（默认 false）、`luci` job、`pack-luci` job；
`with_luci=true` 时产出 `sys-luci.itb` 与整机 `SPI-full-luci.img`（U-Boot 与 A 方案共用）。
