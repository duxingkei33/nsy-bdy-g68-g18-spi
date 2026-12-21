# SPI 引导方案 · 归档说明（推理过程与踩坑记录）

本文件收录 SPI 引导镜像从论证到落地过程中的**推理链条、踩过的坑、求证结论与实现细节**，供排查与复盘用。**README 只讲"怎么用"，不讲这些过程**；需要了解来龙去脉时看这里。

---

## 1. 一句话背景

目标只有一个：在四仓（iStoreOS / DSA / Fanchm / standalone）基础上，产出一个 **32 MiB 自建 SPI 引导镜像**，让这台 RK3568 机器（彼度云 G18 Pro / 农商云 G68 Plus）能：

- 从 **eMMC / NVMe / U 盘** 任一介质引导系统；
- **长按 Reset 进 MaskROM** 刷机不丢；
- 一版镜像同时引导**软路由固件（OpenWrt/iStoreOS）**与**飞牛 fnOS PE**。

---

## 2. 关键求证结论（已核实，避免再走弯路）

### 2.1 不必升级 U-Boot 大版本

- 主线 **U-Boot 2024.10 已完整支持 bootstd / bootflow**（`boot/bootstd-uclass.c`、`cmd/Kconfig` 核实）。
- `CONFIG_BOOTCOMMAND` 在 `BOOTSTD_DEFAULTS && CMD_BOOTFLOW_FULL` 时默认就是 `bootflow scan -lb`。
- `CONFIG_CMD_BOOTFLOW=y` 在 **2024.10 合法**，2026.04 主线起才移除。
- 因此**沿用 `OVERLAY_BASE=2024.10` 开启 bootstd 即可**，无需大版本升级。

### 2.2 长按 Reset 进 MaskROM 的实现要点（曾踩坑）

主线后续版本把 `boot_mode.c` 的 **ADC 通道硬编码为 1**，并留有 **`BOOT_MODE_REG==0` 空桩**，二者都会让按键"静默失效"（编译出来却检测不到按键）。本方案 overlay 整文件覆盖为：

- `RK_DNL_ADC_CHAN = 0`（本机实测按键挂在 ADC 通道 0）；
- `CONFIG_ROCKCHIP_BOOT_MODE_REG = 0xfdc20200`（PMU_GRF OS_REG0，本机 debugfs/regmap 实测）；
- 无 `#if (CONFIG_ROCKCHIP_BOOT_MODE_REG == 0)` 空桩；
- 写 BROM magic `0xEF08A53C` 后 `do_reset()` 进 MaskROM。

按键检测在 **SPL 阶段**、引导在 **U-Boot proper 阶段**，中间隔一次 BootROM 重启，二者互不抢占——这是"按键 + 多介质引导"能兼得的原理。

### 2.3 飞牛 fnOS PE 引导的唯一适配点（曾踩坑）

飞牛 PE 整盘镜像（GPT 分区，`BOOT`(ext4 325 MiB) + `rootfs`(3309 MiB)）的 BOOT 分区根目录有 `boot.scr`，依赖 `part uuid` / 通用 `load` / `fdt apply` / `booti` 等能力——这些都已在产物中具备。

**卡点修正（2026-12-16，方案 B）**：飞牛 BOOT 分区的 `vmlinuz` 是 **ext4 符号链接**（指向 `vmlinuz-6.18.18-trim`）。早期误以为 U-Boot 不解析符号链接，实际核查 U-Boot 2024.10 `fs/ext4/ext4_common.c`（`ext4fs_open` → `ext4fs_find_file1`）**会跟随 symlink**（递归上限 8 层，支持快/慢链接）。因此**不再预置 `kernelfile`**：让飞牛 `boot.scr` 回落默认 `kernelfile="vmlinuz"`，由 U-Boot 自动解引用到当前真实内核——飞牛升级换了内核名也无需改 `fnEnv.txt`。飞牛 `fnEnv.txt`（`env import -t`）仍可按需覆盖 `kernelfile`。本仓固件 `boot.scr` 不读 `kernelfile`，零影响。

### 2.4 启动顺序的最终口径（曾反复调整）

`boot_targets=usb mmc0 nvme dhcp`：

- **插 U 盘 = 跳板模式**（优先进 U 盘临时系统，用来 `dd` 写 NVMe，对应教程里的 U盘跳板刷机）；
- **拔 U 盘后 = eMMC 优先，无有效启动项再 NVMe**；
- 最后 DHCP。

> 早期曾按第三方镜像取证值用 `usb nvme mmc0 dhcp`，但那样在"插 U 盘 / 有 eMMC"的组合下顺序不对，已纠正为 `usb mmc0 nvme dhcp`。

---

## 3. 踩过的坑（按主题归档）

### 3.1 RKDevTool 刷写（最易变砖）

- **「存储」介质选择是第一红线**：刷 `SPI.img` 必须选 `SPINOR`、刷固件选 `EMMC`，选反直接变砖（SPI 镜像进 eMMC 前 32 MiB 覆盖 idbloader，或 4.7 GiB 固件灌爆 32 MiB SPI）。
- **loader 的两处**：`高级功能`页的 `Boot→下载`（载入 DDR 建 USB 通道，**不落盘**）+ `下载镜像`页表格的 `Loader` 行（真正写引导）。别把两者混为一谈。
- **表格 11 行只需勾 2 行**：`Loader` + `System`（地址都 0），其余 `Parameter/Uboot/trust/...` 是官方多分区 `update.img` 流用的，写整片镜像不必填。
- **「强制按地址写」= 绕过按分区定位、按地址栏偏移直写**，不是纠错开关；镜像/介质选错一样变砖。
- 读原厂 SPI 备份用「高级功能→切换存储到 SPINOR→导出镜像」，不是"顶部 Read"。

### 3.2 官方教程（《农商云&彼度云刷固件教程》）与本方案的差异

- 官方教程走 **A1 路线**（擦空 SPI + 固件进 eMMC），本方案走 **A2/B**（保留 SPI + 写自建引导）。
- 官方教程第 19 行"高级功能→下载 uboot"是**载入 DDR、不落盘**；真正写哪由"获取当前存储/切换存储/擦除所有"+"下载镜像执行"决定。
- 没拆 SPI 的机器按官方教程刷：先擦空 SPI、再写 EMMC。

### 3.3 其它

- **32 MiB = 33554432 字节**（不是 32768000），打包硬断言、尾部 0xff 铺底。
- **同一 `sysupgrade.img` 刷两块盘会 PARTUUID 重复**（MBR 磁盘签名被复制），需 `findmnt /` 验证、必要时改磁盘签名。
- **NVMe 不是 BootROM 启动介质**，必须 SPI U-Boot 在 U-Boot 阶段初始化 PCIe/NVMe 再 `bootflow` 扫。
- **`/tmp` 是内存盘**，4.7 GiB 镜像用流式 `cat | ssh dd` 直写，不要先 scp 落盘。
- 当前固件 `poweroff` 只停机不断电，需物理断电；带 916 补丁的才真关机。

---

## 4. 实现细节（代码层，README 不展开）

### 4.1 源码改动清单

| 文件 | 关键内容 |
| --- | --- |
| `device/uboot/static/nsy-g68-plus-rk3568_defconfig` | 启用 bootstd 全家桶；`CONFIG_BOOTCOMMAND` 内联：`boot_targets=usb mmc0 nvme dhcp`、`scan_try=bootflow scan -lb`、`boot_scan3`（最多 3 轮、成功即停、重试前 `sleep`/`pci enum`）、兜底 `fb_boot`/`try_bootscr_boot`/`try_rockchip_fw`；**不预置 `kernelfile`**（方案 B）；保留 NVMe/PCIe/USB/ADC 通道 0/寄存器 `0xfdc20200` |
| `device/uboot/overlay/arch/arm/mach-rockchip/boot_mode.c` | 整文件覆盖：通道 0 + 显式寄存器 + 无空桩 + BROM magic |
| `device/uboot/spi/bootstd.env` | 目标 env：`bootcmd` / `boot_targets` / `scan_try` / `boot_scan3` / `fb_boot` / `fdtfile`（不再有 `kernelfile` 预置） |
| `device/uboot/spi/bootstd-symbols.txt` | 目标符号清单 + 双系统能力注释（GPT/ext4/通用load/part uuid/booti/fdt/env import/test/NVMe bootdev） |
| `device/uboot/spi/pack-spi.sh` | 32 MiB 打包：0xff 铺底 + binman 产物覆盖 + 尺寸/哈希断言 |
| `.github/workflows/build.yml` | uboot-check 打包+校验+上传 SPI artifact；build 同源打包 + Release 发布 `SPI.img` |

### 4.2 守卫脚本

| 脚本 | 强判 |
| --- | --- |
| `verify-uboot.sh --repo` | 按键链、bootstd 符号、`usb mmc0 nvme` 顺序、SPI 打包约束、固件守卫不退化 |
| `verify-uboot.sh --built` | 产物级 bootstd/bootflow + 5b 段双系统能力串 |
| `verify-spi-image.sh` | 32 MiB、尾部 0xff、SPL 存在、bootflow、按键串、双系统能力串 |
| `verify-maskrom.sh` | 反向断言：拒绝「ADC 通道写死 1」「空桩」回归 |

### 4.3 SPI 资产与固件构建链隔离

`apply-device.sh` 只投递 `overlay/` 和 `static/`（dts/dtsi/defconfig），`device/uboot/spi/` 目录不进固件构建——SPI 引导改动不影响固件产物本身。

### 4.4 2026-12-20 真机回归：SPL 仍从 MMC1 取 proper 的第二个坑

即使 `/chosen/u-boot,spl-boot-order` 已显式写成 `/spi@fe300000/flash@0`，真机仍可能出现：

```text
U-Boot SPL 2024.10 (Dec 18 2026 - ...)
Trying to boot from MMC1
U-Boot 2024.10-OpenWrt-r0-45f8da6 (Oct 15 2026 ...)
```

根因在 U-Boot 2024.10 `spl-boot-order.c`：`board_boot_order()` 只有在
`uclass_get_device_by_of_offset(UCLASS_SPI_FLASH, node, ...)` 成功时才会把节点
映射成 `BOOT_DEVICE_SPI`。`jedec_spi_nor` DM 驱动只匹配 `jedec,spi-nor`，而
板级 DTS 长期只有旧 `spi-nor`；映射失败后 SPL 回落到 Rockchip 默认的
`BOOT_DEVICE_MMC1`。修复是让 SPL DTB 的 `flash@0` 同时具备
`jedec,spi-nor` 与 `spi-nor`，并在 `build-candidate.sh` / `verify-spi.py` /
`verify-uboot.sh` 三处强断言。

### 4.5 2026-12-20 round3：`Trying to boot from MMC1` 的真正最后一环（SPI NOR ID 表为空）

过程回顾（TTL 日志在 `G:\Mobaxterm Logs`）：

1. **22:02（fix1，20MHz + 双 compatible）**：SPL 已绑定 `jedec,spi-nor`，
   `spi_claim_bus()` 调 `rockchip_sfc_set_speed(20MHz)`，因 RK3568
   `sclk_sfc` 无分频、最低档 24MHz，`clk_set_rate()` 返回 `-ENOENT(-2)`：
   `set_freq=20000000Hz fail ... Cannot set speed (err=-2)` → 回落 MMC1。
2. **22:19 / 22:32（fix2，24MHz）**：错误消失，但仍 `Trying to boot from MMC1`、
   `SPI-BOOT scan` 未出现，且加载了 eMMC 上 Oct 15 旧 proper。
3. **不是 bootph-pre-ram 缺失**：`spl.dtb` 是 U-Boot 2024.10 经
   `fdtgrep` 两次过滤后的产物，第二次过滤会主动用 `-P bootph-pre-ram`
   等删除标记属性；因此 `spl.dtb` 中搜不到 `bootph-pre-ram` 是正常现象。
   `spi@fe300000`、`flash@0` 节点仍出现在 `spl.dtb`，说明过滤时已被选中。
4. **真正原因**：SPL 使用 `CONFIG_SPL_SPI_FLASH_TINY=y`，但
   `drivers/mtd/spi/spi-nor-ids.c` 里所有厂商条目都被
   `#ifdef CONFIG_SPI_FLASH_<VENDOR>` 包裹；候选 `.config` 中
   `CONFIG_SPI_FLASH_WINBOND` 等**一个都没开**，导致 SPL 里
   `spi_nor_ids[]` 只剩终止项 `{ }`。板载芯片为 Winbond W25Q256JWEQ
   （W25Q256JW 系列，JEDEC ID `0xef6019`；U-Boot 表项 `w25q256fw` 只是
   同 ID 的模板名，不是实物型号），`spi_nor_read_id()`
   读到 ID 后在空表中匹配失败，返回 `-EMEDIUMTYPE`（仅 `dev_dbg`，
   TTL 不可见）→ `spi_flash_std_probe()` 失败 →
   `uclass_get_device_by_of_offset(UCLASS_SPI_FLASH, node)` 失败 →
   `spl_node_to_boot_device()` 返回负值 →
   `board_boot_order()` 无有效项，回落 `spl_boot_device()` 硬编码的
   `BOOT_DEVICE_MMC1`。

**修复**：defconfig 与 `build-candidate.sh` 强制
`CONFIG_SPI_FLASH_WINBOND=y`，使 SPL 的 `spi_nor_ids[]` 包含 `0xef6019`；
`verify-uboot.sh` 同时守卫 defconfig 与构建脚本。仅改 `bootph-pre-ram`
或频率都无法解决这一环。

**为何 fix1/fix2 下 Armbian 还能启动**：SPL 回落加载 eMMC 上旧 proper
（Oct 15），由旧 proper 的 bootflow 引导 U 盘 Armbian，并非 SPL 从 SPI
成功读取 FIT。

### round4：`CONFIG_SF_DEFAULT_SPEED` 1MHz 覆盖 DT 的 24MHz（2026-12-21 真机）

刷入 v6 后 TTL 已出现 `Trying to boot from SPI`（前述修复生效），但随后：
`set_freq=1000000Hz fail ... Cannot set speed (err=-2)` / `SPI probe failed` /
`failed to boot from all boot devices`，USB/eMMC 全都不启动。

原因：`spl_spi_load_image()` 调 `spi_flash_probe(bus, cs, CONFIG_SF_DEFAULT_SPEED,
CONFIG_SF_DEFAULT_MODE)`；DM 路径里 `_spi_get_bus_and_cs()` 最后用这个 `speed`
调 `spi_set_speed_mode()` 覆盖 DT 的 `spi-max-frequency`。构建默认
`CONFIG_SF_DEFAULT_SPEED=1000000`（1MHz）低于 `sclk_sfc` 24MHz 下限，
`clk_set_rate` 返回 -2，SFC probe 失败。注意：旧的 20/24MHz 报错来自 eMMC 上的
旧 proper，这次的 1MHz 是 SPL 自己在 SPI 路径打印的，两者不同。

**修复**：defconfig 与 `build-candidate.sh` 显式设 `CONFIG_SF_DEFAULT_SPEED=24000000`，
`verify-uboot.sh` 守卫。判据：TTL 无 `set_freq` 报错，出现 `Trying to boot from SPI`
后进入 `SPI-BOOT scan ...`。

---

## 5. 真机验证状态（P3 Gate）

### 已通过（2026-12-21，补丁镜像 SHA256 `bb80943b...887a05`）
冷启 TTL 日志 `09:08` 会话完整连续，判据逐行命中，且 SPL 从 SPI FIT 加载 proper 不依赖 eMMC：

- `U-Boot SPL 2024.10` → `Trying to boot from SPI` → `## Checking hash(es) ... OK`（config/atf/u-boot/fdt 全 OK，**无 `set_freq` / `Cannot set speed` / `SPI probe failed`**）→ `BL31` → `U-Boot 2024.10` proper → `SPI-BOOT scan 1 usb` → 从 U 盘 extlinux 进 Armbian 6.18.48-ophub。
- 拔掉 U 盘后（同日志 `09:34` 会话）再次冷启，SPL 仍从 SPI 成功加载 proper → `SPI-BOOT scan 1 usb`（无设备跳过）→ `SPI-BOOT scan 1 mmc0` → 从 eMMC iStoreOS 6.6.144 进系统（`iStoreOS is ready!`）。证明 `usb→mmc0` 轮询顺序生效、SPI 冷启与引导介质无关。

### 源码与产物对齐（同日）
- 源码 HEAD / 远端 `main` = `ddd98d5`（`CONFIG_SF_DEFAULT_SPEED=24000000`、`CONFIG_SPI_FLASH_WINBOND=y`、DTS SPI-only + 24MHz + `bootph-pre-ram`，`verify-uboot.sh --repo` 全通过）。
- 源码重编译正式产物 Release `spi-2026.12.21-r1`（`6a62c4b3...eb952f4`）与真机验证补丁版逐字节比对：SPL 频率指令对（0x929d0/0x95d74 的 24MHz）完全一致，仅 112 字节差异全部是 U-Boot 编译时间戳与 RKNS/FIT 分量 hash。即"源码 == 真机验证版"功能等价已落实。

### 仍需真机验证
- 长按 Reset 进 MaskROM；NVMe 上飞牛 `bootflow` 命中 NVMe BOOT 分区并 `booti`；`poweroff` 真断电；擦除 eMMC 后复现同样成功日志（无 eMMC 场景）。
- 未过上述项前，NVMe/飞牛/MaskROM 一律只说"源码/产物级具备能力"，不宣称真机已支持；USB 与 eMMC 冷启经上述实测已确认。
