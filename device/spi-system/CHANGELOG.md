# CHANGELOG —— SPI 兜底最小系统（g68 / g18）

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
