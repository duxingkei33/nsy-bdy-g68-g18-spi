# 农商云NSY G68-PLUS / 彼度云G18 Pro（RK3568, 8+256）· iStoreOS 杂交固件

[![构建状态](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/actions/workflows/build.yml/badge.svg)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/actions/workflows/build.yml)
[![最新 Release](https://img.shields.io/github/v/release/iiibeloved/iStoreOS-Hybrid-Full)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/latest)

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

---

## 下载与资产

最新版本见 <https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/latest>，版本号与哈希以 Release 页面为准。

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

### 首次刷写 / 进不去系统 → MaskROM（USB 刷机）

1. 装驱动，打开 RKDevTool。
2. 设备**断电**，双公头线连 OTG 口。
3. **按住 Reset 不松手 → 通电 → 显示「发现一个 MaskROM 设备」后松开**（长按无效可用拆机短接兜底）。
4. 「高级功能」→ Boot 选 `rk356x_spl_loader_v1.21.113.bin` → 点「下载」。
5. 「获取当前存储」→「切换存储」确认目标介质 →「擦除所有」到 100%。
6. 「下载镜像」→ 存储选 **EMMC** → 只勾两行（文件名务必对应，选错会变砖）：
   - `Loader` 行（地址 0）→ 选 **`rk356x_spl_loader_v1.21.113.bin`**（约 300 KB 的 loader，**不是 `SPI.img`**）
   - `System` 行（地址 0）→ 选解压后的固件 **`istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img`**（约 4.7 GiB，**不是 loader**）
   - 勾「强制按地址写」→ 执行到 100%
7. 断电、拔线、上电，等 1~3 分钟。

> **刷固件「存储」必须选 EMMC**，不是 SPINOR。

---

## SPI 引导镜像

`SPI.img` 是自建引导层，让机器能**从 SPI 出发按需启动 eMMC / NVMe / U 盘上的系统**，并保留长按 Reset 进 MaskROM。

> **SPI 刷写是可选项，不是必选项。** 真机**有 eMMC**、且固件就刷在 eMMC 上时，**不必刷 `SPI.img`**——固件自带 U-Boot，直接按上文「刷机方法」把固件刷进 eMMC，即可正常使用、也能长按 Reset 进 MaskROM。只有以下情况才需要刷 `SPI.img`：**机器无 eMMC**、**想把固件跑在 NVMe**、**要引导 NVMe 上的飞牛**、或**想统一由 SPI 引导层管理启动**。

### 它能干什么

- 引导 **U 盘 / eMMC / NVMe** 上的 iStoreOS 固件；
- 引导 **NVMe 上的飞牛 fnOS PE**（GPT + ext4 引导分区）；
- 一版镜像通吃软路由固件与飞牛，**不需要两版**。

### 启动顺序

`usb → mmc0(eMMC) → nvme → dhcp`：插 U 盘进 U 盘（跳板写 NVMe）；拔 U 盘后 eMMC 优先，无 eMMC 或无有效启动项再 NVMe。

### 刷写 SPI

| 步 | 操作 |
| --- | --- |
| 1 | **备份原厂 SPI**：「高级功能」→ 切换存储到 SPINOR → 导出镜像存 `spi-backup.img` |
| 2 | 进 MaskROM（长按 Reset 或短接 SPI 脚 1/4） |
| 3 | 「高级功能」→ Boot 选 **`rk356x_spl_loader_v1.21.113.bin`** → 下载（载入 DDR） |
| 4 | 「下载镜像」→ **存储选 SPINOR** → 只勾两行：`Loader` 行（地址 0，选 **`rk356x_spl_loader_v1.21.113.bin`**）+ `System` 行（地址 0，选 **`SPI.img`**）→ 勾「强制按地址写」→ 执行 |
| 5 | 断电重上电；固件仍须单独写到目标盘（eMMC / NVMe / U 盘） |

> 两种刷写里，`Loader` 行**始终填 `rk356x_spl_loader_v1.21.113.bin`**（约 300 KB 的 loader），只有 `System` 行换文件：刷固件选 `...-sysupgrade.img`、刷 SPI 选 `SPI.img`。**两行文件别搞反**——`SPI.img` 是 32 MiB 引导镜像，`...-sysupgrade.img` 是 ~4.7 GiB 固件，选错直接变砖。

### 能力边界

`SPI.img` 的 bootstd / 引导顺序 / 双系统能力在构建时由 `verify-spi-image.sh` 强判；但 **P3 真机验证未过**，目前仅源码/产物级具备能力，不宣称真机已验证 NVMe/飞牛启动。刷 SPI 与刷固件是两件独立操作。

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
| NVMe 上飞牛能引导吗 | `SPI.img` 已具备引导飞牛能力，`kernelfile` 预置适配 PE 1.1.31，其它版本在飞牛 `fnEnv.txt` 覆盖；尚未真机验证 |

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
git clone https://github.com/iiibeloved/iStoreOS-Hybrid-Full.git && cd iStoreOS-Hybrid-Full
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
