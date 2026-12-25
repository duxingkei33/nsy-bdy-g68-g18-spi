# CHANGELOG —— SPI 应急系统 B 方案（OpenWrt + LuCI）

## v0.4（2026-12-25）端口统一：ttyd 7681 → 8081，与 A 方案一一对应

- 端口表跟 A 对齐：**80 = LuCI**（不变）、**8081 = ttyd 命令行**（原 7681 取消）；
  LuCI「命令行」页 iframe、`g68-fallback` 启动日志、`banner`、`/init` 注释、README 一并改
- 完整端口表见 `device/PORTS.md`（A/B 两套平替方案共用一张表）

## v0.3（2026-12-25）网络秒级兜底 + 装盘向导补全

- **网络：18s 盲等 → 主动探测**。netifd 自己的 `udhcpc` 是 `-t 0`（永不放弃），拿它当
  「有没有 DHCP 服务器」的判定只能干等；现在 `g68-fallback` 自己发探测
  （`udhcpc -n -q -t 1 -T 1 -s <只记租约的回调>`，有载波的网口并行、最多 3 轮 × 1s）：
  - 有人应答 → 等 netifd 配地址（正常 1s 内）；**netifd 慢了就直接用探测记下的租约
    自己 `ip addr add` + `ip route replace default`**
  - 无人应答（≈3s）→ 立刻第一个有载波的口配 `192.168.99.99/24` + 起 dnsmasq
  - **兜底后 2 分钟内每 5s 复探**：一旦发现外部服务器（serverid ≠ 192.168.99.99）→ 立刻
    关掉自带 dnsmasq、撤掉静态地址、改走 DHCP（不在公司/家里的正常网络里乱发 IP）
- **装盘向导补全**（LuCI 安装页）：
  - 新增「写入现成系统镜像」：`g68-install images` 扫 `/mnt /media /root /tmp` 的
    `*.img(.gz)` 出 JSON，页面给 URL 输入框 + 本地文件下拉 → 确认弹窗 → `image <src> <盘> --bg`
  - `status` 增加 `step` / `percent` 字段（`3/6 mount` → 50%），页面画百分比进度条
  - 完成后出现「重启进入新系统」按钮（带二次确认）
  - **修 bug**：无日志时 `percent` 输出空值 → `"percent":,` JSON 非法 → 页面解析直接失败
- **新增「命令行」菜单页**：`menu.d/luci-app-g68-shell.json` + `view/g68/shell.js`，
  把 ttyd(:7681) 内嵌成 iframe → **80 端口单一入口，鼠标点进去**，不用手打端口
  （ttyd 默认不启用 `--url-arg`，`?arg=` 注入不可用）
- **补 `wget`**：OpenWrt 的 busybox 没编 wget，`image <url>` 原来必失败。`luci-rootfs.py`
  SEEDS 加 `uclient-fetch`，并手工补 opkg 的 `Alternatives` 软链
  `/usr/bin/wget → /bin/uclient-fetch`（只有 http，没有 TLS 库）
- **新增桩测试**：`test-g68-fallback.sh`（5 场景 16 项：有服务器/直连无服务器/无载波/
  服务器迟到 8s/有服务器但 netifd 配不上）、`test-g68-install.sh`（list/images/status 的
  JSON 合法性 4 项），本地全绿
- 体积：initramfs 5.58 MiB gz → `sys-luci.itb` 12,322,733 B（窗口 16 MiB，余 4.5 MiB）
- **上板待确认**：shell 页 iframe 跨端口（80→7681）若被 ttyd 的 Origin 校验拦住，
  需在 `etc/config/ttyd` 里把 `check_origin` 关掉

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
