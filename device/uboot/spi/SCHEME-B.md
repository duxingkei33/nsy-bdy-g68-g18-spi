# 方案 B · SPI 引导目标形态（自检基线）

状态：自检资产 + **已在 2024.10 基线启用 bootstd 的源码目标态**；新 SPI 镜像正在 CI 构建，产物能力与 **P3 真机验证未做，不对外宣称支持**。

## 目标

SPI NOR 负责两件事，且互不干扰：

1. 长按 Reset → SPL 采 ADC 通道 0 → 写 BROM magic `0xEF08A53C` 到 `0xfdc20200` → 复位进 MaskROM；
2. U-Boot proper 执行 `bootflow scan -lb`，按 `usb → mmc0 → nvme → dhcp` 找 `/boot.scr`。插着写好固件的 U盘时优先进 U盘临时系统（第 16 章 U盘跳板刷 NVMe 的开关）；拔掉 U盘后 eMMC 优先，无 eMMC 或无有效启动项再扫 NVMe。扫描失败时最多重扫 3 轮（第 1 轮失败等 1 秒、第 2 轮失败等 2 秒，每次重试前 `pci enum`，成功即停）；第 3 轮仍失败才进 NVMe 兜底（`fb_boot`）。

固件继续用现有四仓 `sysupgrade.img`，放 U盘 / NVMe / eMMC 均可，零改动。

## 关键约束

- `boot_mode.c` **整文件覆盖**（主线 2026.04 把 ADC 通道写死为 1，并留有 `BOOT_MODE_REG==0` 空桩，打补丁易静默回退）。
- `CONFIG_ROCKCHIP_BOOT_MODE_REG=0xfdc20200` 必须显式存在（defconfig + overlay `#ifndef` 双保险）。
- 引导链符号见 `bootstd-symbols.txt`；U-Boot **2024.10** 中 `CONFIG_CMD_BOOTFLOW` 与 `CONFIG_CMD_BOOTFLOW_FULL` 都是合法符号且均已启用（`CMD_BOOTFLOW` 到 2026.04 主线才移除）。
- `boot.scr` 使用设备无关变量 `${devtype}/${devnum}/${uuid}`，不硬编码 `mmc 0`。
- 本机 U-Boot 无 `rockusb`，NVMe 落盘须走 U盘跳板（见总方案第 16 章）。

## 与固件构建的关系

本目录所有文件**不进入** eMMC 固件构建链：`apply-device.sh` 只投递 `device/uboot/overlay/` 与 `device/uboot/static/`，`OVERLAY_BASE` 仍锁 2024.10。
`OVERLAY_BASE` 仍锁 **2024.10**，不得改动（改动会触发版本守卫，属预期行为）。`nsy-g68-plus-rk3568_defconfig` 已在该基线内启用 bootstd/bootflow 并固化 `usb mmc0 nvme dhcp` 顺序，由 `apply-device.sh` 投递到 `package/boot/uboot-rockchip/src/configs/` 真实参与编译——这是**不改 U-Boot 版本**的合法 defconfig 改动，不会触发版本守卫。

## 刷写与回退

1. 备份原机 32 MiB SPI（`dd if=/dev/mtd0 of=spi-backup.bin`）与 NVMe 上的 `/mnt/nvme0n1-1/Configs`。
2. MaskROM → RKDevTool 强写地址 `0x00000000`，目标选 **SPI NOR**（不是 NVMe）。
3. 打包：`sh device/uboot/spi/pack-spi.sh <binman产物> SPI.img`。
4. 回退：MaskROM 下 `mtd write spi-backup.bin /dev/mtd0`；不动 eMMC 镜像。

## P3 真机 Gate（未做）

- 长按 Reset 是否真进 MaskROM；
- 拔 U盘后是否按 `mmc0 → nvme` 正确启动（有 eMMC 且固件有效优先 eMMC，无 eMMC 或无有效启动项再 NVMe）；插 U盘时是否优先入 U盘临时系统；
- 三种介质启动后 `poweroff` 是否真正断电；
- 保留 eMMC 时 SPI 是否确实优先、eMMC 刷机是否不受影响。
