# 方案 B · SPI 引导目标形态（自检基线）

状态：设计基线 + 自检资产；**P3 真机验证未做，不对外宣称支持**。

## 目标

SPI NOR 负责两件事，且互不干扰：

1. 长按 Reset → SPL 采 ADC 通道 0 → 写 BROM magic `0xEF08A53C` 到 `0xfdc20200` → 复位进 MaskROM；
2. U-Boot proper 执行 `bootflow scan -lb`，按 `usb → nvme → mmc0 → dhcp` 找 `/boot.scr`。

固件继续用现有四仓 `sysupgrade.img`，放 U盘 / NVMe / eMMC 均可，零改动。

## 关键约束

- `boot_mode.c` **整文件覆盖**（主线 2026.04 把 ADC 通道写死为 1，并留有 `BOOT_MODE_REG==0` 空桩，打补丁易静默回退）。
- `CONFIG_ROCKCHIP_BOOT_MODE_REG=0xfdc20200` 必须显式存在（defconfig + overlay `#ifndef` 双保险）。
- 引导链符号见 `bootstd-symbols.txt`；**没有** `CONFIG_CMD_BOOTFLOW`，正确的是 `CONFIG_CMD_BOOTFLOW_FULL`。
- `boot.scr` 使用设备无关变量 `${devtype}/${devnum}/${uuid}`，不硬编码 `mmc 0`。
- 本机 U-Boot 无 `rockusb`，NVMe 落盘须走 U盘跳板（见总方案第 16 章）。

## 与固件构建的关系

本目录所有文件**不进入** eMMC 固件构建链：`apply-device.sh` 只投递 `device/uboot/overlay/` 与 `device/uboot/static/`，`OVERLAY_BASE` 仍锁 2024.10。
P1/P2 真正升级 U-Boot 版本前，不得修改 `OVERLAY_BASE` 或 `nsy-g68-plus-rk3568_defconfig`，否则触发版本守卫是预期行为。

## 刷写与回退

1. 备份原机 32 MiB SPI（`dd if=/dev/mtd0 of=spi-backup.bin`）与 NVMe 上的 `/mnt/nvme0n1-1/Configs`。
2. MaskROM → RKDevTool 强写地址 `0x00000000`，目标选 **SPI NOR**（不是 NVMe）。
3. 打包：`sh device/uboot/spi/pack-spi.sh <binman产物> spi-boot.img`。
4. 回退：MaskROM 下 `mtd write spi-backup.bin /dev/mtd0`；不动 eMMC 镜像。

## P3 真机 Gate（未做）

- 长按 Reset 是否真进 MaskROM；
- 拔 U盘后是否按 `nvme → mmc0` 正确启动；
- 三种介质启动后 `poweroff` 是否真正断电；
- 保留 eMMC 时 SPI 是否确实优先、eMMC 刷机是否不受影响。
