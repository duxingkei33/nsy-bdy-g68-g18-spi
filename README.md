# NSY / BDY G68-Plus · G18 Pro (RK3568) SPI 引导仓库

> [!NOTE]
> 本仓库由 [`iStoreOS-G68-Full`](https://github.com/iiibeloved/iStoreOS-G68-Full) 的 `fix/g68-spi-v2` 分支独立而来，专门维护 **SPI 引导镜像 `SPI.img`**。相对 v2 候选，本仓库的**关键升级**是：**冷启时 SPL 直接从 SPI FIT (`0x60000`) 加载 U-Boot proper，不再经 eMMC (`Trying to boot from MMC1`)**。这让 **无 eMMC 的 SPI + NVMe 机器**也能自行开机并引导 NVMe 上的系统（含飞牛 fnOS）。原 eMMC 杂交固件的构建与发布流程仍保留，作为固件产物附带产出。

> [!WARNING]
> 本仓库的 `SPI.img` 为 **SPI-FIT-first** 新构建，冷启链路已改为从 SPI 本身加载 U-Boot proper（详见 [冷启启动源](#冷启启动源spi-fit-first)）。**刷写 SPI 前务必先用 `dd if=/dev/mtd0` 备份现有 SPI，并保留可用的 eMMC 系统或 MaskROM 恢复手段**：本构建按已确认决定采用「仅 SPI、不回退」，若 SPI FIT 损坏，冷启不会自动落到 eMMC，需用长按 Reset 进 MaskROM 经 RKDevTool 重刷。首次上电前请接好 TTL 串口（`UART2 1500000 8-N-1`）以便判读启动链。

[![构建状态](https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/actions/workflows/build.yml/badge.svg)](https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/actions/workflows/build.yml)
[![SPI 独立构建](https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/actions/workflows/spi-release.yml/badge.svg)](https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/actions/workflows/spi-release.yml)
[![最新 Release](https://img.shields.io/github/v/release/iiibeloved/nsy-bdy-g68-g18-spi)](https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/releases/latest)

> 完整 iStoreOS 固件：官方应用生态全保留，Reset → Maskrom 的支持取决于引导版本；网络为真机验证的 **RTL8367S / swconfig（4 LAN + 1 WAN）** 方案。另发布 **SPI 引导镜像 `SPI.img`**，可引导 eMMC / NVMe / U 盘上的 iStoreOS 与飞牛 fnOS。`SPI.img` 现由**独立工作流单独构建与发布**（标签 `spi-*`），**无需再与 hybrid / full 全量固件同时构建**；详见 [SPI 引导镜像](#spi-引导镜像)。

---

## 目录

- [适用范围](#适用范围)
- [固件特点](#固件特点)
- [下载与资产](#下载与资产)
- [刷机前注意事项](#刷机前注意事项)
- [刷机方法](#刷机方法)
- [冷启启动源（SPI-FIT-first）](#冷启启动源spi-fit-first)
- [SPI 引导镜像](#spi-引导镜像)
  - [独立构建与发布（推荐）](#独立构建与发布推荐)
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
- **按键恢复说明**：Full 12.16-r1 已报告冷启动 Reset 无法进入 Maskrom；详见本文警告。
- **5 口全千兆**：4 LAN + 1 WAN，DHCP 开箱即用。
- **完整 iStoreOS 生态**：商店、初始化向导、Docker、SMB（samba4/ksmbd）、WebDAV、NFS、网盘与下载工具等全部内置。
- **中文界面齐全**，服务菜单可一键按序整理（`menusort`）。
- **核心功能自动守卫**：网络生命线、复位键链路、关机能力在构建时逐项校验，上游更新不会静默退化。

---

## 下载与资产

最新版本见 <https://github.com/iiibeloved/nsy-bdy-g68-g18-spi/releases/latest>，版本号与哈希以 Release 页面为准。

### 固件资产

| 资产 | 说明 |
| --- | --- |
| `istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img.gz` | 固件镜像（约 100 MiB，刷机前需解压成 `.img`） |
| `SPI.img` | **SPI 引导镜像**（32 MiB，仅无 eMMC / 跑 NVMe / 引导飞牛时需要）。权威版本来自独立的 `spi-*` Release；全量固件 Release 附带的同名文件仅为兼容历史下载习惯（见下文） |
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

### 首次刷写 / 系统无法启动

Full 的已知实机状态：只写 eMMC 可以启动，但按住 Reset 进 Maskrom 可能失败；不能把 eMMC 镜像当成救援引导的保证。首次写盘前请先备份 SPI 和 eMMC，确认板号及独立恢复路径。用 RKDevTool 时先确认**上传临时 Loader 之前**已经被识别为 Maskrom；若不识别，不要继续写入。写系统时明确目标是 **EMMC**，不默认清空原 SPI。WSON-8、1.8 V SPI 不按 SOIC-8 的图短接。

## 冷启启动源（SPI-FIT-first）

这是本仓库相对 `iStoreOS-G68-Full` 的**核心升级**，只影响「SPL 从哪里取 U-Boot proper」这一层，不改 bootcmd 轮询、不改 eMMC/NVMe 上的系统内容。

**背景（为什么要改）**：U-Boot 2024.10 的 Rockchip `spl_boot_device()` 对非 ChromeBook 目标硬编码返回 `BOOT_DEVICE_MMC1`；而 `board_boot_order()` 解析 dtsi 的 `u-boot,spl-boot-order` 时，首项 `same-as-spl` 会调用 `board_spl_was_booted_from()` 读 BootROM 的 bootsource ID 寄存器。真机上该寄存器报告 eMMC，于是 `same-as-spl` 解析成 `/mmc@fe310000`，导致 SPL 打印 `Trying to boot from MMC1`——即便 SPL 本身来自 SPI。结果就是：有 eMMC 的机器冷启仍加载 eMMC 上的旧 U-Boot proper，而**无 eMMC 的机器会在 SPL 层找不到启动设备**。

**改法**：把 `device/uboot/spi/v2/spi-v2.dtsi` 的 spl-boot-order 首项从 `same-as-spl` 改为显式 SPI flash 节点：

```dts
u-boot,spl-boot-order = "/spi@fe300000/flash@0";
```

`spl_node_to_boot_device()` 会把该节点 probe 成 `UCLASS_SPI_FLASH` 并映射为 `BOOT_DEVICE_SPI`，于是 SPL 的 `boot_from_devices()` 直接从 SPI `0x60000` 的 FIT 加载 v2 U-Boot proper。`build-candidate.sh` 的 `fdtget` 断言与 `scripts/verify-uboot.sh` 的守卫已同步，防止回退到 MMC 优先。

**三个必须同时满足的条件（2026-12-20 真机逐轮定位）**：
1. `flash@0` 含 `bootph-pre-ram` 且 `compatible` 含 `jedec,spi-nor`（否则 SPL DM 不绑定/不匹配，节点映射失败）；
2. `spi-max-frequency` 至少 24MHz（`sclk_sfc` 无分频，20MHz 会让 `clk_set_rate` 返回 `-ENOENT`，SFC 探针失败）；
3. 配置 `CONFIG_SPI_FLASH_WINBOND=y`，否则 SPL 的 `spi_nor_ids[]` 为空，板载 W25Q256JWEQ（W25Q256JW 系列，JEDEC `0xef6019`；U-Boot 表项 `w25q256fw` 只是同 ID 的模板名，并非实物型号）读 ID 后匹配失败返回 `-EMEDIUMTYPE`（静默），`flash@0` probe 失败，同样回落 MMC1。

> 注：`spl.dtb` 是 `fdtgrep` 过滤后的产物，`bootph-pre-ram` 标记会被主动剥离，不能用“spl.dtb 里搜不到该属性”判断缺失；应看 `bootph-pre-ram` 是否写进板级 dtsi/u-boot.dtsi 及编译日志中的 fdtgrep 结果。

**行为与取舍**：

| 场景 | 结果 |
| --- | --- |
| 有 eMMC 的机器（本仓库开发机） | 冷启 proper 从 eMMC Oct15 旧版 → 变为 SPI FIT 内的 Dec17 v2；bootcmd 三轮轮询、长按进 MaskROM、飞牛 fallback 逻辑全部生效 |
| 无 eMMC 的 SPI + NVMe 机器（群友机器） | SPL 不再依赖 eMMC，直接从 SPI FIT 起 proper，bootcmd 扫到 NVMe 上的系统/飞牛 → 可开机（内核与 rootfs 仍来自 NVMe） |
| SPI FIT 损坏 / 刷写中断 | **不回退 eMMC**（已确认决定）；SPL 停住，靠长按 Reset 进 MaskROM 经 RKDevTool 重刷 |

> 若希望恢复 eMMC 兜底：把上面 dtsi 一行改为 `u-boot,spl-boot-order = "/spi@fe300000/flash@0", &sdhci;` 并同步 `build-candidate.sh` 的 `fdtget` 断言即可。SPL 框架原生支持失败回退，无需额外代码。

**验证边界**：以上为源码与构建守卫层面的改造；**真机冷启日志（应显示 `Trying to boot from SPI` 且 U-Boot 横幅变为 Dec17 v2）仍需刷入后由 TTL 确认**。在未取得该日志前，不宣称真机已通过。

## SPI 引导镜像

旧版 `SPI.img` 不要刷。新的 [SPI v2 构建、功能与硬件验收](device/uboot/spi/v2/README.md) 目标为独立 SPI 自举、按键进入 Maskrom、USB → eMMC → NVMe → DHCP 循环，以及 NVMe 飞牛脚本兜底；以同板号真机记录为准。

### 独立构建与发布（推荐）

`SPI.img` 已拆出**专属工作流** [`.github/workflows/spi-release.yml`](.github/workflows/spi-release.yml)（workflow 名 `g68-spi-standalone`），**单独构建、单独发布 Release**，不再依赖 hybrid / full 全量固件构建：

- **只编译 U-Boot + 打包 SPI FIT**（SPL@`0x8000` / FIT@`0x60000`），不跑 rootfs/内核全量编译——所以构建快、与固件发布解耦。
- 完整执行产物级守卫：长按 Reset → MaskROM 符号链、按键链/引导链不退化、DTS 节点与 `spl-boot-order=仅 SPI` 断言、冷启链自检。
- 手动触发：Actions → **g68-spi-standalone** → **Run workflow**
  - `publish`（默认 `true`）：构建成功后发布独立 Release，标签 `spi-YYYY.MM.DD`（同日多次自动追加 `-r1/-r2`），附 `SPI.img` + `sha256sums` + 完整验证记录。
  - `publish=false`：只构建并上传 Actions 产物（`SPI-standalone-<run>`），不发 Release。
  - `upstream_commit`：可固定 iStoreOS 上游 40 位 commit；留空则取 `upstream.lock`（state→main），再退回分支最新。
- 推送改动到 `device/uboot/spi/**` 等 SPI 相关路径时，会自动构建存档（**不发布** Release）。
- 全量固件 Release 里附带的 `SPI.img` 仅为兼容历史下载习惯，可能与独立 Release 版本不同；**以 `spi-*` Release 为准**。

> 边界：冷启从 SPI FIT 加载 proper 目前为源码/构建守卫层确认，真机 TTL 日志（应打印 `Trying to boot from SPI`）仍需刷入后验证。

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
| RKDevTool 找不到设备 | 查驱动、USB 线（须数据线）、OTG 口、长按时序或短接（4/6 首选、1/4 亦可）兜底 |
| 刷机失败/校验失败 | 停止写入，核对目标存储、镜像 SHA-256、备份与恢复路径 |
| 刷了第三方 SPI 进不了 MaskROM | 拆机短接 SPI 脚 4/6（GND-CLK，首选）或脚 1/4（CS#-GND）进 MaskROM，写回原厂备份 |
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
git clone https://github.com/iiibeloved/nsy-bdy-g68-g18-spi.git && cd nsy-bdy-g68-g18-spi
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
