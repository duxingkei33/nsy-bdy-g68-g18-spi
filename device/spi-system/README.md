# device/spi-system —— SPI 兜底最小系统（kernel + initramfs → sys.itb）

## 是什么

在 U-Boot 的 SPI 镜像（`0x8000` SPL / `0x60000` U-Boot FIT）之后，于 SPI Flash 的
`0x200000` 放一个**最小可运行 Linux**（FIT 镜像，后缀 `.itb`，与 `.fit` 同格式）。
它只在 U-Boot 把所有启动介质都扫不到系统时才被引导，作为兜底 / 救援 / 后续安装器的底座。

## 启动顺序（用户确认 A 方案：SPI 只做兜底）

```
SPL(SPI 0x8000) → U-Boot proper(SPI 0x60000)
  → bootflow 扫描 usb → mmc0 → nvme → dhcp（3 轮）
  → 飞牛 fnOS NVMe 兜底（boot.scr / vmlinuz / fnEnv.txt）
  → SPI 内的最小系统（0x200000）      ← 只有前面全部失败才触发
  → 都没有才 5s 重试
```

实现位置：`device/uboot/spi/v2/bootcmd.txt`（`SPI-FB SPI system fallback` 分支）。
`device/uboot/spi/v2/test-bootcmd.sh` 的 `spi` 用例锁死「SPI 兜底必须排在 12 次扫描之后」。

## 镜像构成

| 分量 | 来源 | 说明 |
|---|---|---|
| kernel | iStoreOS `target/linux/compile` 的 `Image`（gzip） | rk3568 6.6，`CONFIG_BLK_DEV_INITRD` 等在 CI 里打开 |
| fdt | 同目录 `image-rk3568-nsy-g68-plus.dtb` | 设备层 `device/kernel-dts` 的板级 DTS |
| ramdisk | Alpine minirootfs（aarch64）+ `init` + 安装向导 + ttyd/dialog/sfdisk/e2fsprogs | ~5.3MB gz；无任何内核模块 |

内核里 USB_STORAGE / USB_XHCI / USB_DWC3 / EXT4 / BLK_DEV_NVME / STMMAC / MMC_DW_ROCKCHIP
本来就是 `=y`（内建），所以**不带任何 .ko** 也能挂 U 盘、读 NVMe。
VFAT/EXFAT/DEVTMPFS/INITRD/USB_UAS 由 `kernel-config-enable.py` 在 CI 里补成 `=y`。

## v0.2 网页/串口安装向导（A 方案）

系统起来后会起两个网页终端（ttyd），浏览器连上就能点：

| 地址 | 内容 |
|---|---|
| `http://<板子IP>/` | **安装向导**（`g68-installer.sh`，dialog `--mouse`，鼠标可点）——80 默认端口，不用带后缀 |
| `http://<板子IP>:8081/` | 命令行（`/bin/sh -l`） |
| 串口 TTY UART2 1500000 | 也是 shell，`g68-installer` 可手动起 |

网络（v0.6 起）：内核**内建**了交换芯片驱动（`CONFIG_SWCONFIG` / `CONFIG_RTL8366_SMI` /
`CONFIG_RTL8367B_PHY` 全部 `=y`，不是 `=m` —— 最小系统里没有任何 .ko），5 个物理网口
（0-3 LAN / 4 WAN，全挂在 RTL8367S 后面）由驱动按 DT 的 `cpu_port = <6>` 归到 SGMII 那路
→ `eth0`。所以「网线插任意 LAN 口 + 各自 `udhcpc` 试 DHCP；插家里路由器 LAN 口就拿到
路由器地址」才是真的成立（v0.5 及以前驱动没内建，交换芯片停在出厂状态，`eth0` RX 恒为 0，
只有静态 192.168.99.99 兜底能连上网页）。

`eth1`（CPU 口 7 / RGMII → gmac0）在本内核里 `stmmac: Failed to reset the dma`，
打不开；它不在最小系统的通路里，默认 VLAN 也不用它。

一个口都没拿到地址时（例如网线**直连**笔记本）：静态兜底 `192.168.99.99/24` +
**dnsmasq DHCP 服务器**（`192.168.99.100-200`，网关/DNS 都给 192.168.99.99）——
笔记本插上网线自动拿 IP，浏览器直接开 `http://192.168.99.99/`，不用手工改电脑网卡。

⚠️ **没有 WiFi**：这块板的 SDIO WiFi 模块在 DTS 里是 `disabled`，内核配置里
**连 `CONFIG_CFG80211` 都没有**（target config 只有 switch/USB/storage 类），
而且 Alpine minirootfs 里没有 `wpa_supplicant/hostapd/iw`（装齐约 6 MB，超出 16 MiB 窗口）。
所以手机连 AP 传固件 / WiFi 桥接外网都做不到，只能用网线。

安装向导（照 Armbian installer 的 detect → plan → confirm → install）：

1. 列出 `/sys/block` 里的 NVMe / U 盘 / eMMC（型号+容量+现有分区数）
2. 选盘（列出扫描到的磁盘 + 每个分区的大小/文件系统）→ **点选「确认擦除」**（默认光标停在「返回」，防手滑）
3. GPT：p1 `256MiB` boot + p2 剩余 root，分区 UUID 随机生成（免得两块盘撞 PARTUUID）
4. `mke2fs` 两个分区 → 挂 `/mnt/g68-target`
5. 内核与 dtb **从 SPI flash 的 FIT 里按偏移切出来**（`/etc/g68-fit.env` 记录偏移+
   sha256，安装前逐个校验；见下）
6. 把当前 RAM 里的 rootfs `cp -a` 到 p2 → 写 `/etc/fstab`（PARTUUID）
7. 写 `/boot/extlinux/extlinux.conf`：`KERNEL /boot/Image`、`FDT /boot/...dtb`、
   `APPEND root=PARTUUID=... rootwait rw console=ttyS2,1500000n8 init=/init`
8. sync → 提示重启。**不动 SPI、不写 bootloader**：U-Boot bootstd 扫 usb→mmc0→nvme
   时自己发现 extlinux.conf 并引导。

菜单里还有：写入现成 `.img`（OpenWrt/iStoreOS 类，HTTP 或本地文件 → `dd`）、
磁盘/分区/mtd 信息、挂载分区浏览、命令行、重启/关机。

### 为什么内核要从 SPI 里取（而不是塞进 initramfs）

`Image.gz` 6.68MB，塞进 initramfs 会让 `sys.itb` 超过 U-Boot 的 16MiB 读取窗口。
所以 `build-sys.sh` 在打完 FIT 后用 python 在 FIT 里定位内核 gz / dtb 的真实字节
偏移，写进 `/etc/g68-fit.env`（`KERNEL_POS/KERNEL_SIZE/KERNEL_SHA256/...`）。
写 env 会改变 initramfs 体积 → 偏移又变，所以 build 里是**循环到不动点**（一般 2 轮）。
安装时安装器从 `/dev/mtdX`（设备树里 `label = "g68sys"`，`0x200000` +16MiB）按偏移
切出内核，sha256 比对通过才写盘，避免装了坏内核。

> 设备树改动：`&sfc/flash@0` 的 compatible 从 `spi-nor` 改成 `jedec,spi-nor`
> （否则内核的 spi-nor 驱动不会绑定），并加了只读 `fixed-partitions`（`uboot` + `g68sys`）。

## 尺寸预算（整片 32MiB）

```
0x000000–0x008000  空（0xFF）
0x008000–0x03C000  SPL
0x03C000–0x060000  空
0x060000–0x16E000  U-Boot FIT
0x16E000–0x200000  空
0x200000–0x1200000 系统 ITB（U-Boot 用 sf read 一次性读 0x1000000 = 16MiB 窗口）
0x1200000–0x2000000 空
```

U-Boot 侧用**固定长度**读取（`sf read 0x10000000 0x200000 0x1000000`），
所以两个编译 job 互不依赖、可并行；`build-sys.sh` 与 `verify-sys.py` 守卫 `sys.itb ≤ 16MiB`。

## 触发方式

仓库 Actions → `g68-spi-standalone` → Run workflow：

- `publish=false`：只出 artifact（`SPI-standalone-<n>` / `SPI-system-<n>` / `SPI-full-<n>`）
- `publish=true`：额外把 `SPI-full.img` + `sys.itb` 发 Release

## 产物

- `SPI-full.img`：32MiB，整机烧录用（RKDevTool SPINOR，地址 0x0）
- `sys.itb`：单独的系统 FIT（可另做升级/测试）

## 已验证（host 侧，无硬件）

- `bash device/spi-system/build-sys.sh <fake-os> /tmp/sysout`：本地跑通，`sys.itb` 12.31MB
  （11.74 MiB，窗口 16MiB，余 4.26 MiB），FIT 偏移第 2 轮收敛
- `python3 device/spi-system/verify-sys.py`：FIT 分量 + initramfs 条目 +
  `g68-fit.env` 偏移指向的内核/dtb sha256 全部校验
- `/opt/data/g68-spi-build/selftest-installer.sh`：语法 / uuid / 分区名换算 /
  切内核逐字节比对 / 坏偏移必须拒绝 / mtd 缺失错误码 / 退路切片 / extlinux 渲染 全通过
- `sfdisk` 的 GPT 分区脚本在 512MiB 镜像文件上实测：`name=boot|root` +
  指定 `uuid=` 生成的分区 PARTUUID 与预期一致（安装器靠它写 `root=PARTUUID=`）

## 待办（v2 后续）

- **实机验证**：TTL 串口看 `g68sys` 的 mtd 是否出现、`http://板子IP/` 能否在浏览器点
- 装到盘后**从盘启动**的实机验证（U-Boot bootstd 扫 extlinux.conf）
- B 方案（LuCI 后台）分支：rootfs 换最小 OpenWrt + luci-app-diskman 式页面
- 内核 config 裁剪（去掉无关驱动）进一步压体积
- SPI 内的系统做 A/B 升级（另一块 16MiB 区已空着）
