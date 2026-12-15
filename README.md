# 农商云NSY G68-PLUS和彼度云G18 Pro（RK3568,8+256） · iStoreOS 杂交固件（swconfig 版）

[![构建状态](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/actions/workflows/build.yml/badge.svg)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/actions/workflows/build.yml)
[![最新 Release](https://img.shields.io/github/v/release/iiibeloved/iStoreOS-Hybrid-Full)](https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/latest)

> 一句话简介：本仓库（`iiibeloved/iStoreOS-Hybrid-Full`，原 `hybrid-full`）给 **农商云NSY G68-PLUS和彼度云G18 Pro（RK3568,8+256）** 用的完整 iStoreOS 固件，保留官方全部应用生态，支持**长按 Reset 直接进 MaskROM** 刷机；网络采用久经真机验证的 **RTL8367S / swconfig（4 个 LAN + 1 个 WAN）** 方案。

第一次接触本固件？按顺序看这四节即可完成刷机：**[固件特点](#二固件特点) → [刷机前注意事项](#四刷机前注意事项) → [刷机方法](#五刷机方法) → [刷机后注意事项](#六刷机后注意事项)**。想了解实现细节与排错过程，见文末[进阶文档](#十一进阶与可追溯文档)。

---

## 目录

- [一、这是什么](#一这是什么)
- [二、固件特点](#二固件特点)
- [三、包含内容](#三包含内容)
- [四、刷机前注意事项](#四刷机前注意事项)
- [五、刷机方法](#五刷机方法)
- [六、刷机后注意事项](#六刷机后注意事项)
- [七、下载与校验](#七下载与校验)
- [八、已知限制](#八已知限制)
- [九、常见问题](#九常见问题)
- [十、本地编译](#十本地编译)
- [十一、进阶与可追溯文档](#十一进阶与可追溯文档)
- [致谢](#致谢)

---

## 一、这是什么

本固件面向 **农商云NSY G68-PLUS和彼度云G18 Pro（RK3568,8+256） 软路由 / NAS 小板**，把经过真机验证的系统、设备适配与网络方案组合在一起：

| 组成 | 来源 | 带来的好处 |
| --- | --- | --- |
| **系统基座** | [iStoreOS 24.10 官方](https://github.com/istoreos/istoreos)（`istoreos-24.10`） | 内核 6.6、官方软件源、完整应用生态，随上游持续更新 |
| **设备适配层** | NSY G68 真机验证的 DTS / u-boot / 分区 / 按键配置 | 长按 Reset 进 MaskROM、5 口千兆、eMMC 分区布局 |
| **网络方案** | RTL8367S + `swconfig` 驱动 | 4 LAN + 1 WAN，DHCP 与 LAN/WAN 开箱即用 |

它**不是裁剪版**：iStoreOS 商店、Docker、文件共享、下载工具等一应俱全。

> 需要 **DSA 网络栈**（`lan1`~`lan4` / `wan` 独立网口）而不是 swconfig 的用户，请使用姊妹仓库 [istoreos-hybrid-g68-dsa](https://github.com/iiibeloved/istoreos-hybrid-g68-dsa)。

---

## 二、固件特点

> **✨ 本版主打特性 · 复位键按多久，电源灯就告诉你结果**：系统运行时按下 Reset，电源灯**慢闪**（200ms 亮 / 800ms 灭）→ 松开后**普通重启、保留全部配置**；按住满 5 秒切为**快闪**（80ms 亮 / 80ms 灭）→ 松开后**恢复出厂设置**。任何按压时长都有可视反馈，日常不用猜。

- **复位键按时间分流 + 电源灯双频反馈**：短按 / 中按 → 慢闪 → 普通重启（保留配置）；按住满 5 秒 → 快闪 → 恢复出厂。反馈只驱动已声明的电源灯，不写裸 GPIO、不改设备树。
- **支持真正关机断电（`poweroff`）**：修复了 RK809 PMIC 中断探测失败会连带掐断 poweroff handler 注册的问题（`916` 内核补丁）——本机 PMIC INT 未接线导致 `rk8xx_probe` 在 `add_irq_chip` 处提前返回，关机命令只停机不断电。补丁把该失败降级为警告，让关机处理器正常注册，执行 `poweroff` 后真正切断电源（与群友飞牛固件同硬件的关机能力一致）。
- **刷机省心：长按 Reset 就能进 MaskROM**：上电时按住 Reset 即可被 RKDevTool 识别，无需拆机短接测试点；刷写方式为 USB 双公头 + RKDevTool + 强制按地址写。
- **5 口全千兆，开箱就能上网**：RTL8367S 由 `swconfig` 正确初始化为 **4 个 LAN 口 + 1 个 WAN 口**；LAN DHCP 服务端、WAN DHCP 客户端默认可用。
- **完整 iStoreOS 生态**：商店、初始化向导、Docker、SMB 共享（`samba4` / `ksmbd`）、WebDAV、NFS、文件管理 / 传输、定时控制、上网行为管理等应用全部内置。
- **稳定可升级、持续跟随上游**：每次构建以 iStoreOS 官方包清单为基准去重，滚动 feed 锁定到已验证提交，编译前做依赖版本校验，避免上游静默漂移导致构建失败。
- **中文界面到位，不留孤儿菜单**：仅当对应应用确实安装时才覆盖其中文界面，不会出现空菜单项；DDNS-Go、Lucky 等较新 Go 应用已随固件提供。
- **服务菜单一键排序**：内置 `luci-app-menusort`（与 standalone 版一致），在「服务」菜单按「英文名 A-Z → 中文名拼音」整理，执行后页面自动刷新；命令 `menusort` / `menusort --list` 亦可手动调用。 menusort 与 AdGuard Home 均在每次构建时拉取各自仓库最新版，不写死版本（以 Release 页面 / `packages.manifest` 为准）。
- **核心功能有自动守卫**：网络生命线、蜂窝能力移除、长按进 MaskROM 与复位键按时分流在构建过程被逐项校验，跟随上游更新不会让这些能力退化（见[进阶文档](#十一进阶与可追溯文档)）。

---

## 三、包含内容

### 3.1 主要软件

| 类别 | 代表组件 |
| --- | --- |
| 商店 / 向导 | `luci-app-store`（iStore 商城）、`luci-app-quickstart`（首页与网络向导） |
| 容器 | `dockerd`、`containerd`、`runc`、`luci-app-dockerman` |
| 文件共享 | `samba4-server` + `luci-app-samba4`、`ksmbd-server` + `luci-app-ksmbd`（SMB）、`unishare`、`webdav2`、`nfs-kernel-server` |
| 网盘 / 下载 | `lucky` + `luci-app-lucky`、`luci-app-fileassistant`、`luci-app-filemanager`、`luci-app-filebrowser`、`luci-app-filetransfer` |
| 网络 / DNS | `dnsmasq-full`（DNS + DHCP）、`firewall4`、`netifd`、`luci-app-openclash` / `luci-app-passwall` / `luci-app-homeproxy` |
| 系统 / 管控 | `luci-app-diskman` + `smartmontools`（磁盘健康）、`luci-app-timecontrol`、`luci-app-control-webrestriction`、`luci-app-control-weburl`、`luci-app-wolplus`、`luci-app-argon-config` |
| 其他 | `luci-app-ddns-go`、内网穿透等 iStoreOS 生态应用 |

> 完整且权威的清单是每次 Release 附件中的 **`packages.manifest`**（含依赖展开）。本表只列代表组件，数量与版本以该 manifest 为准。

### 3.2 网口与网络

| 逻辑接口 | 硬件端口 | 角色 |
| --- | --- | --- |
| `lan`（br-lan） | RTL8367S port 0~3 | 4 个 LAN 口，同一网桥，硬件二层转发，DHCP 服务端 |
| `wan` | RTL8367S port 4 | 1 个 WAN 口，DHCP 客户端（可改 PPPoE） |
| CPU 上联 | port 6u → `eth0`、port 7u → `eth1` | 交换芯片与 SoC 的两条上联 |

- 物理网口编号与逻辑口（LAN/WAN）的对应以刷机后实测为准（见[刷机后注意事项](#六刷机后注意事项)）。
- 网口按 SGMII 1000 Mb/s fixed-link 工作（真机实测）。

### 3.3 分区布局

| 分区 | 大小 | 用途 |
| --- | --- | --- |
| `uboot` | 16 MiB | u-boot / SPL |
| `kernel` | 16 MiB | 内核 + DTB（FIT 镜像） |
| `rootfs` | 500 MiB | 只读 squashfs 系统 |
| `rootfs_data` | 4096 MiB | 可写 overlay（配置、iStore / opkg、Docker 数据） |

> 升级镜像约 **100 MiB**（squashfs 压缩后）；`rootfs_data` 文件系统在首次启动时自动创建。

### 3.4 U-Boot 自检与 SPI 方案 B 资产

本仓 U-Boot 仍为 **2024.10 基线**（`device/uboot/OVERLAY_BASE` 锁定），但已在该基线启用 **bootstd/bootflow**，不需要升级到 2026.04；长按 Reset 进 MaskROM 的 overlay 投递方式不变。目标启动顺序：

```text
boot_targets=usb mmc0 nvme dhcp
```

含义：**插着固件 U盘时优先进 U盘临时系统**（第 16 章 U盘跳板刷 NVMe 的主动开关）；**拔掉 U盘后** eMMC 有有效固件就启动 eMMC，无 eMMC 或无有效启动项再扫 NVMe，最后 DHCP。

**一版镜像引导两类系统**：bootstd 的 `bootmeth_script` 按 `/`、`/boot/` 前缀找根目录 `boot.scr`，两类系统都命中同一条链。

| 系统 | 分区表 | 引导分区 | boot.scr 关键动作 |
| --- | --- | --- | --- |
| OpenWrt / iStoreOS（本仓固件） | MBR | 第 1 分区（16 MiB，含 `boot.scr` + `kernel.img`） | `load ${devtype} ${devnum}:1 ${kernel_addr_r} kernel.img` → `bootm`；`root=PARTUUID=`（MBR 磁盘签名） |
| 飞牛 fnOS PE（如 `fnos_Mainland-PE_arm_1.1.31_nsy-g68-plus_1353.img`） | **GPT** | `BOOT`（ext4，325 MiB，LBA 65536 起） | `part uuid` 取 bootuuid/rootuuid → `load` 内核/dtb → `fdt apply` → `booti`；`root=PARTUUID=`（GPT 分区 GUID） |

兼容要点：`CONFIG_CMD_GPT=y` 会 select `EFI_PARTITION` + `PARTITION_UUIDS`，`cmd/fs.c` 的通用 `load`、`CONFIG_FS_EXT4`、`part uuid`、`fdt apply`、`env import -t`、`test -e`、`booti` 均已在产物中实证；`nvme_bootdev` 使 bootstd 能枚举 NVMe。**飞牛 BOOT 分区的 `vmlinuz` 是 ext4 符号链接，U-Boot 不解析 symlink**，故默认 env 预置 `kernelfile=vmlinuz-6.18.18-trim`（对应 PE 1.1.31 的真实内核名）；飞牛 `boot.scr` 会 `env import -t` 加载 `fnEnv.txt`，其它版本在该文件写 `kernelfile=<新内核名>` 即可覆盖。本仓固件的 `boot.scr` 不读 `kernelfile`，不受影响。

- `scripts/verify-uboot.sh`：`--repo` / 应用后 / `--built` 三模式，检查按键链（ADC 通道 0、`0xfdc20200`、无主线空桩）、bootstd/bootflow 目标符号、`usb mmc0 nvme` 顺序、SPI 打包约束，以及**固件守卫不退化**（`verify-critical` / `verify-network` / `verify-poweroff` / `check-partition-table.py` 的 CI 挂载点仍在）。`--built` 缺任一目标能力即失败。
- `scripts/verify-maskrom.sh`：新增两条**反向断言**，拒绝主线 2026.04 的「ADC 通道写死 1」与「`BOOT_MODE_REG==0` 空桩」回归；原有断言一条未删。
- `scripts/verify-spi-image.sh`：产物级强判 32 MiB、尾部 0xff、SPL 存在、`bootflow`、`usb mmc0 nvme` 与 `download key pressed`；不再对缺 bootstd 的镜像只报 INFO。
- `device/uboot/spi/`：`bootstd.env`、`bootstd-symbols.txt`、`pack-spi.sh`、`SCHEME-B.md` 是方案 B 资产；`bootstd-symbols.txt` 明确 `CONFIG_CMD_BOOTFLOW=y` 在 2024.10 合法、2026.04 起才移除。**P3 真机验证通过前，只能说源码/产物级具备能力，不宣称真机已支持 NVMe/USB 启动。**

> 真正把 U-Boot 升到 2026.04 属于 P1/P2，会触发 `OVERLAY_BASE` 版本守卫——那是预期行为，必须重新生成 overlay 并复验，不要绕过。

---

## 四、刷机前注意事项

1. **准备工具**：双公头 USB 数据线、`RKDevTool_Release_v3.18`、驱动 `Rockchip_DriverAssitant_v5.12`，以及**解压成 `.img` 的固件**（刷机工具不认 `.img.gz`）。
2. **核对文件**：下载后用 `sha256sum -c sha256sums` 校验镜像，不一致请重新下载。
3. **备份配置**：旧系统还能进入时，先在 LuCI「系统 → 备份/升级」导出配置备份。
4. **接对 USB 口**：用靠近网口一侧的 **USB OTG 口**连接电脑。
5. **保证供电**：刷写与首次启动期间**不要断电**，eMMC 写入中断最难恢复。
6. **理清网口角色**：本固件是 **4 LAN + 1 WAN**；刷机后需按实测确认哪个口是 WAN，再把上级路由 / 光猫接到 WAN 口（见第六节）。
7. **管理地址预期**：默认网关为 **`192.168.100.1`**（iStoreOS 基座默认，已真机验证；若与局域网冲突，以电脑实际获取到的默认网关为准，首次向导中可修改）。

---

## 五、刷机方法

系统能否进入，选择对应方式：

### 5.1 系统还能进 → 在线升级

```
LuCI → 系统 → 备份/升级 → 上传 .img.gz → 勾选「保留配置」（如需清空则不勾）→ 执行
```

### 5.2 首次刷写 / 进不去系统 → MaskROM（USB 刷机）

1. 电脑安装驱动 `Rockchip_DriverAssitant_v5.12`，打开 `RKDevTool_Release_v3.18`。
2. 设备**断电**，双公头 USB 线连接电脑与设备 OTG 口。
3. **按住 Reset 键不松开 → 接通电源 → 待 RKDevTool 提示“发现一个 MaskROM 设备”后松开 Reset。**
   - 若长按无效，可用拆机短接测试点的传统方式兜底（loader 相同）。
4. 「高级功能」→ 加载 `rk356x_spl_loader_v1.21.113.bin`。
5. 「获取当前存储」→「**擦除所有**」，进度到 100% 才算成功（若“秒擦除”，需检查 eMMC）。
6. 「下载镜像」→ 选择**解压后的 `.img`** → **勾选「强制按地址写」** → 点击「执行」，等到 100% 成功。
7. 完成后断开 USB、重新上电，接好网线。

> **“强制按地址写”必须勾选**，否则可能写入不完整或校验失败。

---

## 六、刷机后注意事项

### 复位键的正确用法

同一个物理按键在两个阶段的作用完全不同，请勿混淆：

| 场景 | 操作 | 结果 |
| --- | --- | --- |
| **刷机进 MaskROM** | **断电 → 按住 Reset 不松开 → 通电**，待 RKDevTool 识别到设备后再松开 | 进入 MaskROM，用 USB 刷机（见[第五节](#五刷机方法)） |
| **系统运行时 · 短按 / 中按** | 点按，或按住 1~4 秒后松开 | 电源灯**慢闪** → **普通重启，保留全部配置** |
| **系统运行时 · 按住到约 5 秒** | 按住不松手 | 电源灯由**慢闪切快闪**，提示“可松手恢复出厂”，并非进入救援模式 |
| **系统运行时 · 长按 ≥ 5 秒** | 看到闪烁提示后、或按住满 5 秒再松开 | **恢复出厂设置**：清空配置并自动重启，首次启动需再等 1~3 分钟 |

> **恢复出厂只清除用户配置**（`/overlay`），不会抹掉固件本身，也不会退回旧版本；完成后需重新走初始化设置。
> **MaskROM 与恢复出厂互不冲突**：前者是上电瞬间 U-Boot 的行为，后者是 Linux 系统运行时的行为，刷机流程保持不变。

### 刷机后操作清单

1. **耐心等待首次启动（约 1~3 分钟）。** 首次开机会创建 `rootfs_data` 并执行初始化脚本，期间网口灯闪烁、页面暂时打不开属正常现象；**不要断电或反复重启**。
2. **进入初始化向导。** 浏览器访问默认网关（通常 **`http://192.168.100.1`**，或执行 `ipconfig` / `route -n` 查看默认网关）→ 按 iStoreOS 向导完成设置，并**第一时间修改 root 密码**。
3. **先确认 LAN，再接 WAN。** 电脑接任意 LAN 口，应能自动获取 `192.168.100.x` 并打开管理页；再把上级路由 / 光猫接到 **WAN 口**（默认 DHCP，可改 PPPoE）。
4. **核对网口物理对应。** 逐一插拔网线，确认哪个口是 WAN、哪些是 LAN；LAN 口之间应能互通，WAN 口不应出现在 br-lan 网桥中。
5. **验证外网与软件源。** 在「系统 → TTYD / SSH」执行 `ping -c3 223.5.5.5 && opkg update`，全通即正常。
6. **完成配置后备份。** 系统 → 备份/升级 → 生成配置备份并妥善保存。
7. **SMB 服务开箱即用。** 固件默认启用 `samba4`、关闭 `ksmbd` 自启（二者都监听 445，同时自启会争用端口）。如需改用 ksmbd：在「系统 → 启动项」禁用 `samba4`、启用 `ksmbd` 并重启。
8. **菜单说明。** 首页（QuickStart）固定为左侧第一项，网络向导（NetworkGuide）紧随其后；独立“设置向导”与多余“管理面板”已移除，不影响配网功能。`wol` 显示“网络唤醒”、`wolplus` 显示“网络唤醒++”，`samba4` 显示“网络共享++”、`ksmbd` 显示“网络共享”，便于区分。
9. **蜂窝能力已整体移除**：固件不含任何 4G/5G/短信功能。注意 SMSC 以太网 PHY 驱动（`kmod-phy-smsc` 等）名字含 sms 但与蜂窝无关，予以保留。

### 常见误区

- 只接了 LAN 口、没接 WAN → 能进管理页但上不了外网，属正常，接好 WAN 即可。
- 上级路由 LAN 口与本机 LAN 同为 `192.168.100.x` → 地址冲突，先在向导里把本机 LAN 改到其它网段。
- 网口按 SGMII 1000 Mb/s fixed-link 工作（真机实测）→ 规格如此，不是故障。

---

## 七、下载与校验

- **最新 Release**：<https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/latest>
- 版本号、镜像与校验值**以 Release 页面为准**（本仓库持续更新，本文不写死版本号与哈希，避免过期）。

| 资产 | 说明 |
| --- | --- |
| `istoreos-rockchip-armv8-nsy_g68-plus-squashfs-sysupgrade.img.gz` | 固件镜像（约 100 MiB，刷机前需解压） |
| `spi-boot-hybrid-full.img` | **SPI 引导镜像**（文件名沿用历史 variant，仓库名改为 `iStoreOS-Hybrid-Full` 后不变；32 MiB = 33554432 字节，尾部 0xff；与固件同源构建，一起发布）。刷法：RKDevTool 第 1 行选 loader `rk356x_spl_loader_v1.21.113.bin`（地址 0x00000000），第 2 行选本文件（地址 0x00000000），**勾「强制按地址写」**后执行。刷 SPI 只换引导层，固件仍按目标介质单独写入 |
| `sha256sums` | 固件与 SPI 镜像的校验值 |
| `packages.manifest` | 本次构建完整包清单（含依赖展开，以 Release 附件为准） |

> **SPI 镜像的能力边界（务必先读）**：构建时 `scripts/verify-spi-image.sh` 强判尺寸/padding/SPL、`bootflow`、`usb mmc0 nvme` 顺序、`download key pressed`，以及双系统能力串（`kernelfile` / `vmlinuz-6.18.18-trim` / `part uuid` / `ext4load` / `fdt apply` / `nvme_bootdev` / 通用 `load` 帮助串），详见构建日志 `spi-image-check.log`。当前 U-Boot 基线为 2024.10，已启用 bootstd/bootflow；顺序为 **U盘优先；拔 U盘后 eMMC→NVMe**；同一版镜像按[3.4 节](#34-u-boot-自检与-spi-方案-b-资产)同时兼容软路由固件与飞牛 PE。但 **P3 真机 Gate 未过**，只能说源码/产物级具备能力，不宣称真机已验证支持 NVMe/USB 启动或飞牛引导。刷机前先备份原厂 32MB SPI（`spi-backup-YYYYMMDD.img`，纯英文文件名）。

**国内加速**（把 `<tag>` 和 `<file>` 替换为实际版本号与文件名，`https://` 后拼接以下前缀）：

- `https://gh-proxy.com/https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/download/<tag>/<file>`
- `https://ghfast.top/https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/download/<tag>/<file>`
- `https://ghproxy.net/https://github.com/iiibeloved/iStoreOS-Hybrid-Full/releases/download/<tag>/<file>`

---

## 八、已知限制

- **不使用 WiFi**：G68 的 MT7916 未启用（WiFi 栈整体不选），需要无线请另行方案。
- **DNS/DHCP 用 `dnsmasq-full`**：与 `dnsmasq` 互斥，二者只能选其一。
- **SSL 栈为 mbedtls**：不选 `luci-ssl-openssl`（会与基座 `libustream-mbedtls` 冲突）。
- **网口 1000 Mb/s**：SGMII 1000 Mb/s fixed-link 工作（真机实测）。
- **需真机验收**：LAN/WAN、eMMC/USB、长按 Reset、中文界面与商城建议实机逐项确认。
- **NVMe 启动尚未真机验证**：本仓仍以 **eMMC** 为交付目标。方案 B 已在源码启用 2024.10 bootstd/bootflow，顺序为 `usb mmc0 nvme dhcp`，并生成/发布 SPI 镜像；但**未刷机验证、不宣称真机支持 NVMe/USB 启动**；细节见[3.4 节](#34-u-boot-自检与-spi-方案-b-资产)。

---

## 九、常见问题

| 现象 | 处理 |
| --- | --- |
| 刷机后只能当交换机、拿不到 IP、无 WAN | 核对 Release 的 `packages.manifest` 是否含三个内核驱动 `kmod-switch-rtl8367b` / `kmod-switch-rtl8366-smi` / `kmod-swconfig` 及用户态 `swconfig`；本固件已包含全部修复，缺任一需重刷带修复的新版（排查细节见[进阶文档](#十一进阶与可追溯文档)） |
| 能进管理页但上不了外网 | 检查 WAN 口是否接了上级路由 / 光猫；WAN 是否为 DHCP；上级 LAN 是否与本机能正常连通 |
| 管理页打不开 | 用 `ipconfig` 查电脑默认网关再访问；或确认处于同网段；首次启动请等 1~3 分钟 |
| RKDevTool 找不到 MaskROM 设备 | 检查驱动、USB 线（须为数据线）与 OTG 口；长按 Reset 时序或改用短接触点法 |
| 刷机中途报错 / 校验失败 | 重新“擦除所有”后勾选“强制按地址写”再刷；核对 sha256 |
| 商城 / quickstart 无中文 | 确认对应应用已安装后重启（中文为条件投递） |
| 服务菜单里找不到 Modem / Cellular Network | 这是刻意移除的：固件不含任何 4G/5G/短信能力，如需蜂窝请另刷带蜂窝的版本 |
| 服务里两个“网络共享”分别是什么 | “网络共享++”是 samba4，“网络共享”是 ksmbd；默认启用 samba4、关闭 ksmbd 自启，二者共用 445 端口不可同时自启 |
| 上游 iStoreOS 更新后会不会把 LAN / 长按进 MaskROM 改坏 | 不会静默改坏：上游变更会自动触发重建，关键网络包与复位键链路在构建时逐项校验，任一漂移即阻断构建，不会发布带病固件 |
| 能不能把固件写进 NVMe / 拆掉 eMMC 用 NVMe | 可以走 SPI 方案，但尚未真机验收：RK3568 BootROM 不认 NVMe，必须先刷本仓 `spi-boot-hybrid-full.img`，由 SPI U-Boot 在 U-Boot 阶段扫 NVMe；固件用 U盘跳板 `dd` 或 PC 离线整盘写入。插 U盘时为跳板模式，拔 U盘后 eMMC 优先、无 eMMC 再 NVMe，见[3.4 节](#34-u-boot-自检与-spi-方案-b-资产) |
| 刷了第三方 U盘版 SPI 后进不了 MaskROM 怎么办 | 该 SPI 通常撤回了长按 Reset 进 MaskROM，需拆机短接 SPI 测试点进 MaskROM 回退（先备份原机 32MB SPI）；本仓自建 SPI 镜像的源码与产物守卫已强判按键链，但仍须 P3 真机验证 |
| 飞牛 fnOS PE 整盘镜像写到 NVMe 后，本仓 SPI 能引导吗 | 取证显示 PE 是 GPT（BOOT ext4 325 MiB + rootfs），BOOT 根目录有 `boot.scr`，走 `part uuid` → `load` → `fdt apply` → `booti`，本仓产物已具备全部命令与 GPT/ext4 支持；唯一坑是 `vmlinuz` 为符号链接，故预置 `kernelfile=vmlinuz-6.18.18-trim`（PE 1.1.31），其它版本在飞牛 `fnEnv.txt` 覆盖。**尚未真机验证**，见[3.4 节](#34-u-boot-自检与-spi-方案-b-资产) |

---

## 十、本地编译

> 想自己编译或复现 Release 时按本节执行；日常刷机无需编译。以下命令在 **Ubuntu 22.04** 上验证，全程在本仓库根目录操作，磁盘建议留 **60 GB 以上**。每一步都对应自动构建里的同名守卫，顺序不要调换。

**① 安装编译依赖**（干净系统必做，缺工具会在 `make` 阶段报奇怪错误）：

```sh
sudo apt-get update
sudo apt-get install -y build-essential clang flex bison g++ gawk gcc-multilib g++-multilib gettext git libelf-dev libncurses-dev libssl-dev python3 rsync swig unzip zlib1g-dev file wget curl ca-certificates ccache time python3-pyelftools python3-setuptools python3-dev libgnutls28-dev device-tree-compiler bc bzip2 patch perl cpio xsltproc
```

**② 克隆本仓库**（含设备层脚本与配置），再克隆上游源码到本仓库目录内：

```sh
git clone https://github.com/iiibeloved/iStoreOS-Hybrid-Full.git
cd iStoreOS-Hybrid-Full
git clone --depth 1 -b istoreos-24.10 https://github.com/istoreos/istoreos.git
sh scripts/apply-device.sh istoreos          # 注入设备层（含小包源 feeds.conf、分区表、复位键脚本）
sh scripts/selftest.sh istoreos              # 静态自检：配置/补丁/脚本行尾/U-Boot 方案 B 自检
sh scripts/hw-audit.sh                       # 硬件级审核：DTS ↔ 驱动/配置交叉核对
sh scripts/verify-uboot.sh --repo            # 只查本仓：按键链/引导链资产/固件守卫不退化（无需源码树）
sh scripts/verify-uboot.sh istoreos          # 查应用结果：overlay 是否完整投递且未被改写
```

**③ 更新 feeds 并锁定版本**（`../scripts`、`../configs` 指本仓库根目录）：

```sh
cd istoreos
./scripts/feeds update -a
sh ../scripts/feed-pin.sh . ../configs/feeds.lock            # 固定滚动 feed 到已验证提交
./scripts/feeds install -a
# 按名补装官方 feeds 未收纳、但本固件需要的包（缺任一会被跳过，不会中断）
for p in quickstart luci-app-quickstart luci-app-ddns-go ddns-go \
         luci-app-openclash luci-app-passwall luci-app-homeproxy \
         sing-box xray-core geoview smartdns haproxy shadowsocks-rust \
         shadowsocksr-libev simple-obfs v2ray-plugin chinadns-ng dns2socks microsocks tcping; do
  ./scripts/feeds install "$p" >/dev/null 2>&1 || echo "跳过 $p"
done
sh ../scripts/feed-sources.sh . ../configs/feed-precedence.txt # 固定同名包生效来源
# Go 工具链放宽：small feed 的 sing-box/xray/ddns-go 要求 go>=1.25，local 模式会编译失败
for f in $(grep -rl 'GOTOOLCHAIN=local' feeds/packages/lang/golang/ 2>/dev/null); do
  sed -i 's/GOTOOLCHAIN=local/GOTOOLCHAIN=auto/g' "$f"
done
```

**④ 写入配置并做编译前守卫**：

```sh
cp ../configs/g68-hybrid.config .config
make defconfig
# defconfig 会把 EXT4FS 拉回 y，必须二次压回，否则镜像阶段 make_ext4fs 容量不足
sed -i -E 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y$/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' .config
sh ../scripts/dep-guard.sh . ../configs/feed-precedence.txt  # 依赖版本守卫
sh ../scripts/verify-critical.sh config .config              # 核心网络包/复位键守卫（defconfig 后）
```

**⑤ 编译**（并行失败时自动给出单线程重试命令）：

```sh
make -j"$(nproc)" || make -j1 V=s    # 并行失败则用单线程打印详细日志定位
```

**⑥ 编译后校验**（确认补丁真实生效、分区表正确、包齐全）：

```sh
KDIR=$(ls -d build_dir/target-*/linux-rockchip_armv8/linux-6.6.* | head -1)
sh ../scripts/verify-network.sh source "$KDIR"               # 补丁 hunk 应用后守卫（防"编译成功但 LAN 死"）
sh ../scripts/verify-network.sh dts device/kernel-dts/rk3568-nsy-g68-plus.dts
python3 ../scripts/check-partition-table.py bin/targets/rockchip/armv8/*nsy_g68-plus*squashfs-sysupgrade.img.gz 4096
cat bin/targets/rockchip/armv8/*.manifest > ../packages.manifest
sh ../scripts/verify-critical.sh manifest ../packages.manifest # 最终产物包级守卫
```

产物（相对本仓库根目录）：`istoreos/bin/targets/rockchip/armv8/*nsy_g68-plus*squashfs-sysupgrade.img.gz`

> 任一步守卫报错都不要刷机：按提示回到对应配置文件修正后重编；详细的失败原因与修复过程见[进阶文档](#十一进阶与可追溯文档)。

---

## 十一、进阶与可追溯文档

本 README 只讲**怎么用**。以下踩坑记录、实现路径与构建机制已整理到独立档案，供查询与学习：

- [docs/TECHNICAL_NOTES.md](docs/TECHNICAL_NOTES.md) —— 复位键依赖链与静默盲区修复、电源灯选型过程、关键机制、构建流水线、仓库结构、不变量清单、上游更新如何守住。本地编译命令见[十、本地编译](#十本地编译)。
- [device/uboot/spi/SCHEME-B.md](device/uboot/spi/SCHEME-B.md) —— 方案 B 的 SPI 引导目标形态、关键约束（通道 0 / 空桩 / bootstd 符号）、与固件构建链的隔离关系、刷写回退与 P3 真机 Gate。资产在 `device/uboot/spi/`（`bootstd.env`、`bootstd-symbols.txt`、`pack-spi.sh`）；当前目标顺序 `usb mmc0 nvme dhcp`，**源码/产物级已具备，未真机验证**。

---

## 致谢

- [iStoreOS](https://github.com/istoreos/istoreos) —— 系统基座与软件生态
- [immortalwrt](https://github.com/immortalwrt/immortalwrt) —— 设备层参考与真机验证经验
- 所有上游包维护者

> 本项目仅做设备层移植与 CI 编排，固件内容遵循各上游组件许可证。
