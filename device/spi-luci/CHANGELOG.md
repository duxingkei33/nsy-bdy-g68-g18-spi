# CHANGELOG —— SPI 应急系统 B 方案（OpenWrt + LuCI）

## v0.2（2026-12-25）网络拉齐 A v0.3 + 装盘（CLI + LuCI 页面）

- **网络**：`etc/config/network` 加 `lan2`(eth1)，`99-g68-network` 把所有物理网口都写成 proto dhcp；
  `g68-fallback` 改成「18s 内任一网口拿到地址就打印 URL 结束；都没拿到 → 第一个有载波的口静态
  `192.168.99.99/24` + 起 **dnsmasq**（`--port=0 --dhcp-range=192.168.99.100-200`）给网线直连的电脑自动发 IP」
- **新增 APK**：`dnsmasq`（luci-rootfs.py 的 SEEDS 加 dnsmasq；二进制 334,841 B）
- **安装器**：`build-luci.sh` 把 A 方案的 `device/spi-system/installer.sh` 装成
  `/usr/local/bin/g68-installer.sh`，并把 `/etc/g68-fit.env`（FIT 里 kernel/dtb 的偏移+sha256）
  **两遍收敛**生成 —— 这样 B 也能 `install_kernel` 从 SPI 取内核/dtb
- **`installer.sh` 重构（A/B 共用）**：抽出 `install_core <盘> <boot_uuid> <root_uuid>`（无对话框，
  进度写 `PROGRESS n/6 xxx`，错误码 11/12/13/14/15/20/21/22），A 的 dialog 向导改成调它，
  自检脚本仍全过
- **`/usr/sbin/g68-install`**：非交互 CLI —— `list`（磁盘+分区 JSON）、`install <盘> [--bg]`、
  `image <url|路径> <盘> [--bg]`、`status`（running/progress/exit/log_tail JSON）、`log [n]`；
  `--bg` 用 setsid 脱离 rpcd 进程组，防止 ubus 会话结束后子进程被收走
- **LuCI 页面**（侧栏「系统安装」）：
  `menu.d/luci-app-g68-installer.json` + `rpcd/acl.d/luci-app-g68-installer.json` +
  `www/luci-static/resources/view/g68/install.js`
  —— 列磁盘（型号/容量/分区文件系统）→ 点选 → 点「安装到选中磁盘…」→ 弹窗确认（**默认项是
  「返回（不做任何改动）」**）→ 确认后后台跑 `g68-install install <盘> --bg` → 每 3s 轮询进度与日志
- 体积：initramfs 5.55 MiB gz → `sys-luci.itb` 12,295,701 B（窗口 16 MiB，余 4.4 MiB）

## v0.1（2026-12-25）首次跑通

- `luci-rootfs.py`（下官方 ipk 拼最小 rootfs）+ `build-luci.sh`（kernel.gz + dtb + rootfs → FIT）
- 87 个包 / 691 文件 / rootfs 5.38 MiB gz → `sys-luci.itb` 12,126,997 B
- LuCI（uhttpd 80 / root `g68rescue`）、ttyd(7681)、procd/netifd/rpcd/ubus 齐全
- 修 mkimage 的 `.its` 语法错：`/incbin((…))` → `/incbin/(…)`
