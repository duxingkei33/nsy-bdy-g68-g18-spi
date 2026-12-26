# CHANGELOG —— SPI 兜底最小系统（g68 / g18）

## v0.6（2026-12-26）上板能起来但 5 个网口全不通（`eth0` RX=0）

v0.5 上板日志（U-Boot `fatload usb 0:1 0x00c00800 sys-v0.5-g68-local.itb` + `bootm`）：
系统起来了、串口 shell 可用，但

```
[net] 检测到网口: eth0 eth1
rk_gmac-dwmac fe010000.ethernet eth0: configuring for fixed/sgmii link mode
rk_gmac-dwmac fe010000.ethernet eth0: Link is Up - 1Gbps/Full
rk_gmac-dwmac fe2a0000.ethernet: Failed to reset the dma      ← eth1 打不开（另一件事）
[net] DHCP 没拿到地址 → 静态兜底 eth0 = 192.168.99.99/24
eth0: RX packets 0 / TX packets 8   ← 一个包都没收到
```

**根因：交换芯片驱动是 `=m`（.ko），最小系统里一个模块都没有 → RTL8367S 从没被初始化**

板子的 5 个物理网口全在 RTL8367S 后面，内核只看到 RK3568 的两个 GMAC；
`device/kernel-config` 里 `CONFIG_SWCONFIG=m` / `CONFIG_RTL8366_SMI=m` /
`CONFIG_RTL8367B_PHY=m` 是给全量固件当 kmod 用的，`build-sys.sh` 组的 initramfs 里
不带任何 `.ko`（`kernel-build.log` 里就是 `CC [M] drivers/net/phy/rtl8367b.o`）。
交换芯片停在出厂状态，CPU 口（port6 SGMII）不会把 LAN 口的流量送过来。

顺带挖出两个**就算把驱动内建了也不通**的坑：

1. **`cpu_port` 属性根本没人读**：`rtl8367b_probe()` 里写死 `smi->cpu_port = UINT_MAX`，
   DT 里的 `cpu_port = <7>` 被无视。`rtl8366_init_vlan()` 于是拿 `1 << UINT_MAX` 当
   成员位图 → 每个端口各自一个只有自己的 VLAN → 物理口之间完全隔离、CPU 收不到任何包。
   最小系统里 `netifd`/`swconfig` 都不跑，没人去重配 VLAN，这个默认值会永久生效。
2. 默认 VLAN 的 CPU 口写的是 **7（RGMII → gmac0/eth1）**，而 eth1 在本内核里
   `Failed to reset the dma` 起不来；能用的只有 **6（SGMII → gmac1/eth0）**。

修法：

1. `kernel-config-enable.py`：把 `SWCONFIG` / `RTL8366_SMI` / `RTL8367B_PHY` 加进
   `ENABLE`，最小系统内核里三者强制 `=y`（全量固件走 build.yml，仍然是 kmod `=m`）
2. `device/kernel-files/.../rtl8367b.c`：`rtl8367b_probe()` 读 DT 的 `cpu_port`
   （原来硬写 `UINT_MAX`）
3. `device/kernel-files/.../rtl8366_smi.c`：`rtl8366_init_vlan()` 在 `cpu_port` 无效
   （`>= num_ports`）时退化成「整片交换机 VLAN 1、全口 untag」的傻瓜交换机，不再产生
   「每口一个独立 VLAN」的坏默认值
4. `device/kernel-dts/rk3568-nsy-g68-plus.dts`：`cpu_port = <7>` → `<6>`（挂 eth0 那条
   SGMII；全量固件由 board.d 自己配 VLAN，不受默认值影响）
5. `/init`：DHCP 前 `sleep 3`（交换芯片内部 PHY 要 2-3 秒自协商）+ `udhcpc -t 5`；
   开机日志加 `dmesg | grep rtl8367/switch0/using MDIO` 与 `eth1 ... dma` 两段诊断；
   dnsmasq 起不来时把 `/tmp/dnsmasq.log` 末尾 5 行打到串口（之前只提示"看日志"）
6. 守卫：`verify-sys.py` / `verify-luci.py` 解压内核 Image 后断言里面必须有
   `realtek,rtl8367s` 与 `VLAN initialization failed`（内建才在 Image 里，`=m` 只在 .ko）；
   CI 两个编译 job 在 `target/linux/compile` 后加一步 `grep -x CONFIG_xxx=y` 从内核
   `.config` 硬断言，失败立刻红并打印原因

## v0.5（2026-12-26）修上板 `Attempted to kill init! exitcode=0x00000000`

上板（U-Boot 里 `fatload usb 0:1 0x00c00800 sys-v0.4-g68.itb` + `bootm`）串口日志：

```
[ 2.388816] Run /init as init process
... （中间 ~12 秒：没有任何一行 /init 自己的输出！）
[ 14.862822] Kernel panic - not syncing: Attempted to kill init! exitcode=0x00000000
[ 14.863577] CPU: 3 PID: 1 Comm: sh
```

**根因：initramfs 里的 `/dev/console` 不是字符设备，是个空的普通文件**

- 内核 `console_on_rootfs()` 会 `open("/dev/console")` 当作 **PID 1 的 stdin/stdout/stderr**。
  打开的是一份普通文件时内核**不报错**（所以日志里没有 `Warning: unable to open an initial console.`），
  于是 `/init` 里几十行 `echo` 全写进那个空文件 → **串口上一条输出都看不到**
- 最后 `exec sh </dev/console` 的 stdin 是那个空文件 → 立刻 EOF → sh 退出 exit 0 →
  PID 1 退出 → `Attempted to kill init!`
- 为什么是普通文件（**CI 上 fakeroot 恰好是装了的**）：`build-sys.sh` 里
  `fakeroot sh -c "mknod -m 600 $rootfs/dev/console c 5 1"` 只是在 fakeroot 自己的数据库里
  把节点记成字符设备，**磁盘上留下一个 0 字节普通文件**；紧接着的 `cpio` 是在 fakeroot
  **之外**跑的，于是 cpio 里记的是 `mode=0100600` 的普通文件。v0.1→v0.4 每一版都是这样，
  也就是说 **A 方案也从来没在板子上真正起来过**（之前所有"通过"都是静态检查）

修法（三件一起做）：

1. **`device/spi-system/cpio-dev-nodes.py`**：纯 python 重写 newc cpio，把 `dev/console`
   (c 5 1, 0600) 与 `dev/null` (c 1 3, 0666) 写成**字符设备条目**（不需要 root/fakeroot/mknod）。
   两个 build 脚本的 `pack_cpio()` 都接上它；B 方案同样缺（OpenWrt rootfs 里根本没有 /dev/console）
2. **`/init` 加 `log()`**：`echo` 之外再写一份 `/dev/kmsg`（printk 通道，一定出现在 UART2 上）——
   以后再遇到 stdout 哑掉的情况，也能从串口看出死在哪一步
3. **`/init` 尾部不允许 PID 1 退出**：`exec sh` 改成子进程 `sh </dev/console`，
   sh 退了还有 `while :; do sleep 3600; done` 兜底；另加打印 `/dev/console` `/lib/ld-musl*` `/init` 的
   `ls -l` 三行，开机就知道权限/类型对不对
4. `sys.its` 的 ramdisk 去掉 `compression = "gzip"`（U-Boot 报 deprecated 警告；内核自己认 gzip 魔数）
5. `verify-sys.py` 加守卫：`/dev/console`、`/dev/null` 必须是字符设备且设备号正确，
   否则直接 REJECT（v0.4 产物回归：能精确报出 `mode=0o100600，期望 0o20600`）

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
