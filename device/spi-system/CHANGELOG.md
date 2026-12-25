# CHANGELOG —— SPI 兜底最小系统（g68 / g18）

## v0.4（2026-12-25）端口统一：命令行 81 → 8081（与 B 方案一一对应）

- A/B 变成同一张端口表：**80 = Web 后台**（A 的 ttyd 安装向导 / B 的 LuCI），
  **8081 = 命令行**（A `ttyd -p 8081`、B `etc/config/ttyd port '8081'`），串口不变
- 顺手把 B 方案历史端口 7681 也并到 8081 → 两套平替方案端口完全一致，端口表见 `device/PORTS.md`
- `verify-sys.py` 加锚点 `ttyd -p 8081`（CI 守卫，改端口退化会直接挂）
- 同步改：`/init` 打印的 URL、安装向导标题、`installer.sh` 提示、B 的 `banner`/`shell.js` iframe/`g68-fallback` 日志

## v0.3（2026-12-25）80 端口 + 全网点 DHCP 探测 + 直连自动发地址（dnsmasq）

按「插上网线就能点进去」的可用性要求改的：

- **网页端口改默认 80**：`ttyd -p 80` = 安装向导，`:81` = 命令行；7681/7682 取消
  （安装向导菜单/README 里的地址同步改掉）
- **所有网口都配**：不再只取 `/sys/class/net` 里第一个口。eth0（CPU口6 SGMII 固定千兆）
  与 eth1（CPU口7 RGMII）都 up，有载波（`carrier=1`）的口各自跑 `udhcpc`
  （3 次×3 秒）；交换芯片 RTL8367S 在本系统里无驱动，走默认 VLAN，所以 4 个 LAN 口
  与 WAN 口都通到 CPU 口，插哪个都能拿到路由器地址
- **直连笔记本自动拿 IP**：一个口都没拿到 DHCP 时，除静态 `192.168.99.99/24` 之外，
  额外用 **dnsmasq** 在该口起 DHCP 服务器（`192.168.99.100-200`，网关/DNS=192.168.99.99，
  `--dhcp-authoritative`）→ 网线直连电脑/手机 USB 网卡会自动分配地址，
  浏览器直接开 `http://192.168.99.99/`，不用手工改网卡 IP
- 新增 APK 依赖 `dnsmasq`（apk 169 KB / 装后 ~356 KB，仍在 16 MiB 窗口内）
- 启动日志打印每个拿到地址的网口的 `http://IP/` 与 `:81/`

### 评估结论：WiFi 做不了（已实测配置）

- 板级 DTS 里 SDIO WiFi 节点 `&sdmmc2` 是 `status = "disabled"`（无驱动引用、无芯片型号）
- iStoreOS `rockchip/armv8` 内核 config **没有 `CONFIG_CFG80211` / `CONFIG_MAC80211` /
  任何 WiFi 驱动**（只有 `CONFIG_NET_DSA=y` + `MT7530`）→ 内核层面就没有 nl80211
- Alpine minirootfs 里没有 `wpa_supplicant`(1.8 MB apk / 4.0 MB 装后) / `hostapd`(0.59 MB) /
  `iw`(0.11 MB)，加上 openssl/libnl/dbus 依赖 ≈ 6 MB，现在只剩 3.7 MB 窗口，塞不进
- 同理 **USB 网卡也不行**：内核 config 里没有 `CONFIG_USB_NET_*` / `USB_USBNET`
  → 只能走板载 RJ45

## v0.2.1（2026-12-25）安装向导全鼠标点选

按用户要求把「手输盘名确认」改成**点选**：

- 磁盘列表里直接带上扫描到的分区信息：`400.0 GiB · Samsung SSD 980 · 2 个分区: nvme0n1p1(256M,ext4) nvme0n1p2(400G,ext4)`
- 确认擦除改成两行菜单：`返回（不做任何改动）` / `❗ 确认擦除整个 /dev/xxx 并按下述方案写入`，
  **光标默认停在「返回」**，必须点到确认那行才会动盘（防手滑），全程不用打字
- 「写入现成镜像」的镜像来源也改成点选：先扫 `/mnt/*.img|*.img.gz|*.img.xz` 列表，
  只有扫不到时才要手输 http(s) 地址
- 说明文字/README 同步（不再提「手输盘名」）


## v0.2（2026-12-25）网页/串口安装向导（A 方案）

在 v0.1 的最小系统上加**能真正把系统装进 U 盘 / NVMe 的安装器**，浏览器里鼠标点几下就能装。

### 新增

- `device/spi-system/installer.sh` → initramfs 里的 `/usr/local/bin/g68-installer.sh`
  （dialog TUI，`--colors` + `--mouse`）。菜单：
  1. 安装应急系统到磁盘（选盘 → 手输盘名确认擦除 → GPT 256MiB boot + 剩余 root →
     mke2fs → 从 SPI FIT 取内核/dtb → 拷 rootfs → fstab + `extlinux/extlinux.conf` → sync）
  2. 写入现成 `.img`/`.img.gz` 到磁盘（HTTP 或本地文件，OpenWrt/iStoreOS 类）
  3. 块设备/分区/mtd 信息　4. 挂载分区浏览　5. shell　6. 重启/关机
  - `--detect` 调试开关、`G68_INSTALLER_LIB=1` 只加载函数（host 自测用）
- `device/spi-system/udhcpc-default.sh` → `/usr/share/udhcpc/default.script`
- `/init` 增加：网口 up + udhcpc（拿不到地址静态兜底 `192.168.99.99/24`）、
  `ttyd` 双端口（`:7681` 安装向导 / `:7682` 命令行）、串口 shell 保留
- `build-sys.sh`：用 `apk.static --root` 把 ttyd / dialog / e2fsprogs / sfdisk /
  dosfstools 直接装进 rootfs；`cpio --owner 0:0` 修正 v0.1 文件属主是 1001 的隐患；
  打完 FIT 用 python 定位内核/dtb 偏移 → 写 `/etc/g68-fit.env`（循环到不动点）
- `verify-sys.py`：加 initramfs 条目校验（安装器/工具/env 是否齐全 + 可执行位）+
  `g68-fit.env` 偏移必须真指到内核/dtb（sha256 + ARM64 magic 比对）
- 设备树 `&sfc/flash@0`：`compatible` 改 `jedec,spi-nor`（原来写的 `spi-nor` 内核
  驱动不会绑定）+ 只读 `fixed-partitions`：`uboot`(0x0,2MiB) / `g68sys`(0x200000,16MiB)
- `kernel-config-enable.py`：补 `CONFIG_USB_UAS=y`（NVMe-USB 硬盘盒不再掉到 BOT）

### 关键设计

内核 gz 6.68MB 塞不进 initramfs（会顶穿 U-Boot 的 16MiB 读取窗口），
所以安装器**从 SPI flash 里的 FIT 按 `/etc/g68-fit.env` 的偏移切内核**，
sha256 不符就拒绝写盘。装完**不动 SPI、不写 bootloader**：
U-Boot bootstd 扫 usb→mmc0→nvme 时会看到盘上的 `/extlinux/extlinux.conf` 自己起。

### 体积

`sys.itb` 10.69MB → **12.31MB**（11.74 MiB / 窗口 16 MiB，余 4.26 MiB）。
host 侧实测（fake kernel + 真 alpine 包）：install 阶段 apk 13 MiB / 32 包，
initramfs 未压缩 12.64 MiB / 623 条目。

### 已知限制（留给后续）

- 尚未上真机：`/proc/mtd` 是否出现 `g68sys`、ttyd 页面在浏览器里的实际观感、
  装完从盘引导，都要实机跑一遍
- B 方案（LuCI 后台）另开分支，安装逻辑与 A 共用

## v0.1（2026-12-25）初版存档

第一个**能启动**的版本：SPI NOR 里 U-Boot 兜底拉起一个最小 Linux（kernel + initramfs）。

### 产物

| 文件 | 大小 | sha256 |
|---|---|---|
| `SPI-full.img` | 33,554,432 B (32 MiB) | `f388ab91d9ee40ee791e509a1c99bd74d78370bf59a7d3c2e965af71448aa559` |
| `sys.itb` | 10,693,589 B | `b4183290ac00e92f35bf62cf66221a0178845de14d28c703e7af608affe6f100` |

构建：GitHub Actions run 51620035849（`uboot` / `system` / `pack` 三个 job 全绿）。

### 内容

- `0x008000` SPL（RKNS）
- `0x060000` U-Boot FIT（`bootcmd` 新增 `SPI-FB SPI system fallback` 分支，排在 usb→mmc0→nvme→dhcp 三轮 scan + 飞牛 fnOS 兜底**之后**）
- `0x200000` 系统 FIT：内核 6.6（gzip，6.4 MiB）+ `rk3568-nsy-g68-plus.dtb`（64 KiB）+ Alpine minirootfs initramfs（cpio.gz，3.76 MiB，内含自写 `/init` + busybox + apk）
- `0x1200000–0x2000000` 仍为 `0xFF` 空片

### 行为

有 NVMe / U 盘 / eMMC 系统时行为**完全不变**（SPI 系统不参与扫描）；
全部介质都扫不到时才进入 SPI 最小系统 shell（自动列块设备、把第一个可挂载分区挂到 `/mnt`）。

### 已知限制（留给 v0.2）

- initramfs 只是 shell，**没有安装器、没有网页后台**，不能把系统写进 NVMe/U 盘
- 内核 config 未裁剪（18 MiB raw Image，gz 后 6.4 MiB）
- 设备树 `flash@0` 无 `fixed-partitions`，Linux 侧只有裸 `mtd0`
- 无 A/B、无升级通道：改 SPI 内容只能 RKDevTool 整片重刷
- 未在真机验证（只有静态守卫：`verify-full.py` / `verify-sys.py` / `test-bootcmd.sh`）
