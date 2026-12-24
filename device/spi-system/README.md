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
| ramdisk | Alpine minirootfs（aarch64）+ `init` | busybox + apk，~4MB；无任何内核模块 |

内核里 USB_STORAGE / USB_XHCI / USB_DWC3 / EXT2-4 / BLK_DEV_NVME / STMMAC / MMC_DW_ROCKCHIP
本来就是 `=y`（内建），所以**不带任何 .ko** 也能挂 U 盘、读 NVMe。
VFAT/EXFAT/DEVTMPFS/INITRD 由 `kernel-config-enable.py` 在 CI 里补成 `=y`。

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

## 待办（v2）

- initramfs 里加安装器（nvme-cli / 网络 / dd）与网页后台
- 内核 config 裁剪（去掉无关驱动）进一步压体积
- 设备树加 `fixed-partitions`，SPI 内的系统实现 A/B 升级
