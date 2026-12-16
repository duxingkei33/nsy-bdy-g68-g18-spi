# 农商云NSY G68-PLUS / 彼度云G18 Pro（RK3568, 8+256）· iStoreOS 杂交固件

[![构建状态](https://github.com/iiibeloved/iStoreOS-Hybrid-Full-G68/actions/workflows/build.yml/badge.svg)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full-G68/actions/workflows/build.yml)
[![最新 Release](https://img.shields.io/github/v/release/iiibeloved/iStoreOS-Hybrid-Full-G68)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full-G68/releases/latest)

> 完整 iStoreOS 固件：官方应用生态全保留，支持**长按 Reset 进 MaskROM** 刷机；网络为真机验证的 **RTL8367S / swconfig（4 LAN + 1 WAN）** 方案。另随 Release 发布（**可选**）**SPI 引导镜像 `SPI.img`**，可引导 eMMC / NVMe / U 盘上的 iStoreOS 与飞牛 fnOS。

---

## 目录

- [适用范围](#适用范围)
- [固件特点](#固件特点)
- [下载与资产](#下载与资产)
- [刷机前注意事项](#刷机前注意事项)
- [刷机方法](#刷机方法)
- [SPI 引导镜像](#spi-引导镜像)
- [刷机后注意事项](#刷机后注意事项)
- [常见问题](#常见问题)
- [本地编译](#本地编译)
- [进阶文档](#进阶文档)

---

## 适用范围

| 项 | 说明 |
| --- | --- |
| 硬件 | 农商云 **NSY G68-PLUS**、彼度云 **G18 Pro**（RK3568，8 GB DDR + 256 GB eMMC）等带 USB 口的板子 |
| 系统基座 | [iStoreOS 24.10 官方](https://github.com/istoreos/istoreos)（内核 6.6） |
| 网口 | RTL8367S + `swconfig`，**4 LAN + 1 WAN**，全千兆 |
| 管理地址 | 默认 `192.168.100.1`（root，首次向导改密码） |

> 需要 **DSA 网络栈**（`lan1`~`lan4` / `wan` 独立网口）用姊妹仓库 [istoreos-hybrid-g68-dsa](https://github.com/iiibeloved/istoreos-hybrid-g68-dsa)。

---

## 固件特点

- **复位键按时间分流 + 电源灯反馈**：短按/中按 → 电源灯慢闪 → 普通重启（保留配置）；按住满 5 秒 → 快闪 → 恢复出厂。
- **真正关机断电（`poweroff`）**：修复 RK809 PMIC 探测失败导致关机只停机不断电的问题，执行 `poweroff` 后真正切断电源。
- **长按 Reset 进 MaskROM**：上电时按住 Reset 即被 RKDevTool 识别，无需拆机。
- **5 口全千兆**：4 LAN + 1 WAN，DHCP 开箱即用。
- **完整 iStoreOS 生态**：商店、初始化向导、Docker、SMB（samba4/ksmbd）、WebDAV、NFS、网盘与下载工具等全部内置。
- **中文界面齐全**，服务菜单可一键按序整理（`menusort`）。
- **核心功能自动守卫**：网络生命线、复位键链路、关机能力在构建时逐项校验，上游更新不会静默退化。
- **可选 SPI 引导镜像 `SPI.img`**（随 Release 同源发布）：USB → eMMC → NVMe 按序引导，**3 轮有限重扫**抗 NVMe 枚举慢，失败走 NVMe 兜底链；一版引导软路由固件与飞牛 fnOS（飞牛改内核无需改配置）；**长按 Reset 进 MaskROM 不变**。

---

## 下载与资产

最新版本见 <https://github.com/iiibeloved/iStoreOS-Hybrid-Full-G68/releases/latest>，版本号与哈希以 Release 页面为准。

### 固件资产

| 资产 | 说明 |
| --- | --- |
| `istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img.gz` | 固件镜像（约 100 MiB，刷机前需解压成 `.img`） |
| `SPI.img` | **SPI 引导镜像**（32 MiB，**可选**，仅无 eMMC / 跑 NVMe / 引导飞牛时需要，见下文） |
| `sha256sums` | 上述镜像的 SHA-256 |
| `packages.manifest` | 完整包清单（含依赖展开，权威清单） |

### 国内加速

`https://` 后拼接：`gh-proxy.com/`、`ghfast.top/`、`ghproxy.net/` 任一前缀 + 原始 GitHub 下载链接。

---

## 刷机前注意事项

1. **准备工具**：双公头 USB 数据线、`RKDevTool`（v3.18+）、驱动 `Rockchip_DriverAssitant_v5.12`、解压后的 `.img` 固件。
2. **核对文件**：`sha256sum -c sha256sums` 校验后再刷。
3. **备份配置**：旧系统能进时，先在 LuCI「系统 → 备份/升级」导出配置。
4. **接对口**：用靠近网口的 **USB OTG 口**连电脑。
5. **保证供电**：刷写与首次启动期间**不要断电**。
6. **管理地址默认 `192.168.100.1`**：冲突时在向导里改网段。

---

## 刷机方法

### 系统还能进 → 在线升级

```
LuCI → 系统 → 备份/升级 → 上传 .img.gz → 勾选「保留配置」（清空则不勾）→ 执行
```

### 首次刷写 / 进不去系统 → MaskROM（官方教程同款，不碰 SPI.img）

> 这是厂商官方教程同款的「固件刷 eMMC」路线，**全程不涉及 `SPI.img`**（有 eMMC 不必刷 SPI）。固件自带 U-Boot，刷完即可用、也能长按 Reset 进 MaskROM。

1. 装驱动，打开 RKDevTool。
2. 设备**断电**，双公头线连 OTG 口。
3. **按住 Reset 不松手 → 通电 → 显示「发现一个 MaskROM 设备」后松开**（长按无效可用拆机短接兜底；没进可在「高级功能」点「进入 maskrom」）。
4. 「高级功能」→ Boot 选 `rk356x_spl_loader_v1.21.113.bin` → 点「下载」。
5. 「高级功能」→「获取当前存储」→ 若显示 **SPI**（机器没拆 SPI 时）先「擦除所有」清空 SPI；再点 **EMMC** →「切换存储」→「擦除所有」清空 EMMC，进度到 100%。
6. 「下载镜像」→ 存储选 **EMMC** → 只勾两行（文件名务必对应，选错会变砖）：
   - `Loader` 行（地址 0）→ 选 **`rk356x_spl_loader_v1.21.113.bin`**（约 300 KB 的 loader，**不是 `SPI.img`**）
   - `System` 行（地址 0）→ 选解压后的固件 **`istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img`**（约 4.7 GiB，**不是 loader**）
   - 勾「强制按地址写」→ 执行到 100%
7. 断电、拔线、上电，等 1~3 分钟。

> 💀 **「存储」与「文件」是强制对应关系，绝不能搞错**：
> - 「存储」选 **EMMC** → `System` 行只能选 iStoreOS 固件 `istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img`；
> - 「存储」选 **SPINOR** → `System` 行只能选 `SPI.img`。
>
> 即 **EMMC ⇔ 固件、SPINOR ⇔ SPI.img，一对一锁定**。混搭会写错媒质，直接变砖。

---

## SPI 引导镜像

`SPI.img` 是自建引导层，让机器能**从 SPI 出发按需启动 eMMC / NVMe / U 盘上的系统**，并保留长按 Reset 进 MaskROM。

> **SPI 刷写是可选项，不是必选项。** 真机**有 eMMC**、且固件就刷在 eMMC 上时，**不必刷 `SPI.img`**——固件自带 U-Boot，直接按上文「刷机方法」把固件刷进 eMMC，即可正常使用、也能长按 Reset 进 MaskROM。只有以下情况才需要刷 `SPI.img`：**机器无 eMMC**、**想把固件跑在 NVMe**、**要引导 NVMe 上的飞牛**、或**想统一由 SPI 引导层管理启动**。

### 它能干什么

- 引导 **U 盘 / eMMC / NVMe** 上的 iStoreOS 固件；
- 引导 **NVMe 上的飞牛 fnOS PE**（GPT + ext4 引导分区），飞牛升级换内核也**无需改配置**（详见下方「飞牛兼容（方案 B）」）；
- 一版镜像通吃软路由固件与飞牛，**不需要两版**；
- **长按 Reset 进 MaskROM** 与三介质引导并存，互不干扰。

### 启动顺序

`usb → mmc0(eMMC) → nvme → dhcp`：插 U 盘进 U 盘（跳板写 NVMe）；拔 U 盘后 eMMC 优先，无 eMMC 或无有效启动项再 NVMe。

### 有限重扫（防 NVMe 枚举慢于首次扫描）

U-Boot 的 `bootflow scan` 只扫一轮；若 PCIe / NVMe 枚举慢于首次扫描（冷启动、慢速盘常见），会当轮判定"无 NVMe 启动项"而漏掉。为此 SPI 引导链内置**最多 3 轮有限重扫**，成功即停，不会无限循环：

| 轮次 | 行为 |
| --- | --- |
| 第 1 轮 | 立即按 `usb → mmc0 → nvme → dhcp` 扫描 |
| 失败 | `sleep 1` → `pci enum`（触发 PCIe 重新枚举）→ 第 2 轮 |
| 第 2 轮失败 | `sleep 2` → `pci enum` → 第 3 轮 |
| 第 3 轮仍失败 | 进入 **NVMe 兜底链（SPI-FB）**：遍历 NVMe 各分区 `/`、`/boot/` 找 `boot.scr` 并 source；兼容 Rockchip 官方 `kernel@5/rootfs@8` 分区布局 |

- 每轮顺序不变，仍是 `usb → mmc0 → nvme → dhcp`；任何一轮成功启动即停，不影响 USB / eMMC 正常启动速度。
- 串口日志会打印 `SPI-BOOT retry N` / `SPI-FB fallback` 标记，便于确认走到了哪一轮。

### 飞牛兼容（方案 B：不预置 kernelfile，符号链接自动跟随）

飞牛 BOOT 分区的 `vmlinuz` 是 **ext4 符号链接**，指向当前真实内核（如 `vmlinuz-6.18.18-trim`）。**本版不再预置 `kernelfile`**：飞牛 `boot.scr` 回落默认 `vmlinuz`，U-Boot 2024.10 的 ext4 驱动本身会跟随符号链接（递归上限 8 层）解析到真实内核。

- **飞牛升级换内核名后无需任何改动**，也无需改 `fnEnv.txt`；
- 个别情况仍可用飞牛 BOOT 分区的 `fnEnv.txt` 覆盖 `kernelfile`（优先级更高）；
- 本仓 iStoreOS 固件的 `boot.scr` 不读 `kernelfile`，对软路由固件零影响；
- 该版 SPI 与固件同源构建，产物同时支持软路由固件（`bootm`）与飞牛（`booti`）。

### 刷写 SPI（详细步骤）

> 刷写 `SPI.img` 与刷固件是**两次独立操作**、目标介质和文件都不同。动手前先确认：确实需要 SPI（见上面的「可选」说明），并已做好备份。**若 NVMe 上的固件（iStoreOS / 飞牛）已离线刷好，现在只需单独刷 SPI 引导层——NVMe 固件不用动，直接照下面步骤刷完 SPI 上电即可引导。**

**① 备份原厂 SPI（务必先做，回退的唯一软件保险）**

```
进 MaskROM → RKDevTool「高级功能」→「切换存储」选 SPINOR →「导出镜像」存为 spi-backup-YYYYMMDD.img（纯英文路径）
系统还能进时，另可：dd if=/dev/mtd0 of=/tmp/spi-backup.img 再 scp 回 PC，双保险
```

**② 进 MaskROM**（二选一）

- 长按 Reset：断电 → 按住 Reset → 通电 → 显示「发现一个 MaskROM 设备」后松开；
- 长按失效时：拆机短接 SPI 芯片脚 1（CS#）与脚 4（GND）→ 通电进 MaskROM。

**③ 下载 loader 建通道**

```
「高级功能」→ Boot 选 rk356x_spl_loader_v1.21.113.bin → 点「下载」（载入 DDR，不落盘）
```

**④ 下载镜像写 SPI**

```
「下载镜像」页（逐项核对，最容易刷错）：
- 只勾两行的复选框：Loader 行 + System 行（其余 9 行不勾、留空）
- Loader 行：地址 0x00000000、存储 SPINOR、文件 rk356x_spl_loader_v1.21.113.bin
- System 行：地址 0x00000000、存储 SPINOR、文件 SPI.img（32 MiB 引导镜像）
- 左下「强制按地址写」必须勾
- 两个「地址」都填 0x00000000（整片从 SPI 起始写，这是对的）
  不是 0xCCCCCCCC——那个值只在"不勾强制按地址写、走分区表自动定位"时用
```

**⑤ 断电重上电，验证**

```
断电、拔线（短接的话松镊子）、重新上电
→ eMMC / NVMe / U 盘上有固件：SPI 引导，正常进系统
→ 无任何固件：停在 U-Boot 命令行 => 属正常（SPI 里只有引导层）
→ 固件仍须另外刷到目标盘，见各自场景
```

> **⛔ 点「执行」前三查**：①「存储」= SPINOR；② System 行文件 = `SPI.img`（不是固件/loader）、Loader 行文件 = loader；③ 只勾 Loader+System 两行且「强制按地址写」已勾。

### 刷写 SPI 注意事项

1. **「存储」与「文件」强制对应、一对一锁定**：`EMMC ⇔ iStoreOS 固件`、`SPINOR ⇔ SPI.img`。刷 `SPI.img` 时「存储」必须选 SPINOR，一旦选成 EMMC，32 MiB 引导镜像会写进 eMMC 前 32 MiB（覆盖 idbloader/u-boot），**eMMC 变砖**；反之把固件写进 SPINOR 会灌爆 32 MiB SPI 并弄丢长按进 MaskROM。
2. **两行文件别搞反**：`Loader` 行永远是 `rk356x_spl_loader_v1.21.113.bin`（约 300 KB）；`System` 行才填 `SPI.img`（32 MiB）。把 SPI.img 填进 Loader 或反之都会写错。
3. **先备份再刷**：刷坏失联时，靠原厂 `spi-backup.img` 恢复（进 MaskROM 同法写回，存储选 SPINOR）。
4. **刷 SPI 只换引导层，不是刷固件**：刷完 SPI 后，固件仍要单独写到目标盘，两件事别漏。
5. **「强制按地址写」+ 地址 0**：不勾会写不进或偏移错位导致 BootROM 找不到 SPL；但它不是纠错开关，镜像/介质选错一样变砖。
6. **纯英文短路径**：文件名/路径用英文（如 `G:\flash\SPI.img`），中文或过长路径会报误导性错误。
7. **回退**：能进系统时 `mtd write /tmp/spi-backup.img /dev/mtd0`；失联时短接 SPI 进 MaskROM 写回备份。

### 能力边界

`SPI.img` 的 bootstd / 引导顺序 / 有限重扫 / NVMe 兜底 / 双系统能力在构建时由 `verify-uboot.sh --built` 与 `verify-spi-image.sh` 强判（失败即阻断发布）；但 **P3 真机验证未过**，目前仅源码/产物级具备能力，不宣称真机已验证 NVMe/飞牛启动。刷 SPI 与刷固件是两件独立操作。

> **常见误区**：SPI 里只有引导层，不含系统。刷完 SPI 后若各盘都无固件，停在 U-Boot 命令行属正常现象，把固件刷到 eMMC / NVMe / U 盘即可引导。

---

## 刷机后注意事项

### 复位键用法（同一按键两阶段，勿混）

| 场景 | 操作 | 结果 |
| --- | --- | --- |
| 上电瞬间 | 断电 → 按住 Reset → 通电 → 识别到设备松手 | 进 MaskROM |
| 运行中短按/中按 | 点按或按住 1~4 秒 | 电源灯慢闪 → 普通重启，保留配置 |
| 运行中长按 ≥5 秒 | 按住不松手 | 快闪 → 恢复出厂，清空配置后重启 |

> 恢复出厂只清 `/overlay` 配置，不抹固件、不降版本。

### 首次启动清单

1. 等 **1~3 分钟**首启（创建 rootfs_data + 初始化），期间勿断电。
2. 浏览器访问 `http://192.168.100.1`（或查默认网关）→ 完成向导 → **改 root 密码**。
3. 先确认 LAN（应获 `192.168.100.x`），再接 WAN（默认 DHCP，可改 PPPoE）。
4. 核对网口：哪个是 WAN、哪些是 LAN。
5. `ping -c3 223.5.5.5 && opkg update` 验证外网与软件源。
6. 配置完成后在「备份/升级」做一份备份。

---

## 常见问题

| 现象 | 处理 |
| --- | --- |
| 只能当交换机、拿不到 IP、无 WAN | 核对 manifest 是否含 `kmod-switch-rtl8367b`/`kmod-switch-rtl8366-smi`/`kmod-swconfig` + `swconfig`；本固件已含全部 |
| 能进管理页但上不了外网 | 检查 WAN 是否接上级路由/光猫、WAN 是否 DHCP |
| 管理页打不开 | 查默认网关；确认同网段；首启等 1~3 分钟 |
| RKDevTool 找不到设备 | 查驱动、USB 线（须数据线）、OTG 口、长按时序或短接兜底 |
| 刷机失败/校验失败 | 重新擦除所有 → 勾「强制按地址写」→ 核对 sha256 |
| 刷了第三方 SPI 进不了 MaskROM | 拆机短接 SPI 脚 1/4 进 MaskROM，写回原厂备份 |
| 能否把固件写 NVMe / 拆 eMMC 用 NVMe | 可走 SPI 方案（刷 `SPI.img` + 固件写 NVMe），但尚未真机验收，见上节 |
| NVMe 上飞牛能引导吗 | `SPI.img` 已具备引导飞牛能力；方案 B 不预置 `kernelfile`，由 U-Boot ext4 驱动跟随 `vmlinuz` 符号链接到当前内核，升级换版本无需改 `fnEnv.txt`（仍可用其覆盖）；尚未真机验证 |
| NVMe 冷启动偶尔进不去、重启才行 | 新版 SPI 已内置最多 3 轮有限重扫（失败 sleep 1/2 秒 + `pci enum` 后重扫），第 3 轮仍失败才进 NVMe 兜底；串口可见 `SPI-BOOT retry N` / `SPI-FB fallback` |
| 飞牛升级内核后要不要改 SPI / fnEnv | 不用。方案 B 下 `vmlinuz` 符号链接由 U-Boot ext4 驱动自动跟随；仍可用 `fnEnv.txt` 覆盖 `kernelfile` 强制指定 |

---

## 本地编译

发布由 CI 完成，日常刷机无需编译。自行复现（Ubuntu 22.04，≥60 GB 磁盘）在仓库根目录：

```sh
# 依赖
sudo apt-get install -y build-essential clang flex bison g++ gawk gcc-multilib g++-multilib \
  gettext git libelf-dev libncurses-dev libssl-dev python3 rsync swig unzip zlib1g-dev file wget \
  curl ca-certificates ccache time python3-pyelftools python3-setuptools python3-dev \
  libgnutls28-dev device-tree-compiler bc bzip2 patch perl cpio xsltproc

# 克隆
git clone https://github.com/iiibeloved/iStoreOS-Hybrid-Full-G68.git && cd iStoreOS-Hybrid-Full-G68
git clone --depth 1 -b istoreos-24.10 https://github.com/istoreos/istoreos.git
sh scripts/apply-device.sh istoreos
sh scripts/selftest.sh istoreos
sh scripts/hw-audit.sh

# feeds + 锁定
cd istoreos
./scripts/feeds update -a
sh ../scripts/feed-pin.sh . ../configs/feeds.lock
./scripts/feeds install -a
sh ../scripts/feed-sources.sh . ../configs/feed-precedence.txt

# 配置 + 编译
cp ../configs/g68-hybrid.config .config && make defconfig
sed -i -E 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y$/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' .config
sh ../scripts/dep-guard.sh . ../configs/feed-precedence.txt
sh ../scripts/verify-critical.sh config .config
make -j"$(nproc)"
```

产物：`istoreos/bin/targets/rockchip/armv8/*nsy_g68-plus*squashfs-sysupgrade.img.gz`。任一步守卫报错都不要刷机。

---

## 进阶文档

- [docs/TECHNICAL_NOTES.md](docs/TECHNICAL_NOTES.md) —— 复位键/电源灯/关机补丁的依赖链与实现。
- [docs/SPI-BOOT-NOTES.md](docs/SPI-BOOT-NOTES.md) —— SPI 引导方案的**推理过程、求证结论与踩坑记录**（含 RKDevTool 逐字段、飞牛适配、官方教程差异等）。
- [device/uboot/spi/SCHEME-B.md](device/uboot/spi/SCHEME-B.md) —— SPI 引导目标形态、约束、刷写回退与 P3 Gate。

---

## 致谢

[iStoreOS](https://github.com/istoreos/istoreos)（系统基座）· [immortalwrt](https://github.com/immortalwrt/immortalwrt)（设备层参考）· 所有上游包维护者。

> 本项目仅做设备层移植与 CI 编排，固件内容遵循各上游组件许可证。
