# G68-Plus SPI 应急系统 v{{VER}} —— 发布包（先看这个）

- 版本：**SPI 应急系统 v{{VER}}**，Release tag `spi-luci-v{{VER}}`
- 适用板子：NSY / BDY **G68-Plus / G18 Pro（RK3568）**，SPI NOR 32 MiB
- 本包 = 固件 + U-Boot 脚本 + 全部文档。Release 上**另外单独留了一个 `.img.gz`**（压缩整片镜像，方便只想下载压缩镜像的人）。

---

## 包内清单

```
g68-spi-luci-v{{VER}}/
├── 00-START-HERE.md            ← 本文件（索引 + 最短路径）
├── SHA256SUMS.txt              ← 包内所有文件 sha256（解压后 sha256sum -c SHA256SUMS.txt）
├── images/
│   ├── sys-luci-v{{VER}}-g68.itb                    只换应急系统用（写 SPI 0x200000 段）
│   └── SPI-full-luci-v{{VER}}-g68-32MiB.img         整片镜像（未压缩 32 MiB，SPI 直刷用）
├── uboot-scripts/
│   ├── boot.scr                U 盘根目录放它 → 上电进应急系统
│   ├── g68-emergency.cmd       上面 boot.scr 的源文件（mkimage 重打包用）
│   ├── g68-flash-spi.scr       改名成 boot.scr → 上电自动刷整片 SPI
│   └── g68-flash-spi.cmd       上面 .scr 的源文件
└── docs/
    ├── UBOOT-FLASH-SPI.md      在 U-Boot 里原生刷 SPI 全套（手动 / 只刷 itb / 自动版）
    ├── spi-luci-README.md      应急系统完整使用说明（上电 → 进后台 → 刷盘 → 分区/扩容）
    ├── CHANGELOG.md            逐版改动与踩过的坑
    ├── SPI-BOOT-NOTES.md       SPI 引导链笔记（SPL / FIT 分区布局）
    ├── TECHNICAL_NOTES.md      技术背景
    └── repo-README.md          仓库首页 README（文中相对路径指仓库内）
```

> 压缩版镜像 `SPI-full-luci-v{{VER}}-g68-32MiB.img.gz` 在 Release 上单独提供；
> 它和包内 `images/…32MiB.img` 是同一份内容（gzip）。**`.gz` 只能给应急系统页面「写镜像」或 `dd` 用，不能直刷 SPI。**

---

## 三条最短路径

### 1. 进应急系统（免编译，不用改 U-Boot）

U 盘（有分区表 + FAT/ext4）根目录放 `uboot-scripts/boot.scr` → 插上上电 → 直接进 SPI 应急系统。
拔掉 U 盘上电恢复正常启动。脚本失败会自动返回继续扫 eMMC/NVMe，不影响正常开机。

### 2. 修「分区 2 GiB 但正式系统 overlay 只有几 MB」

进应急系统 → 系统安装 → 选中磁盘 → 分区区顶部黄条 → 点 **「把 ext4 扩到分区大小」**
（后端只跑 `e2fsck -f -p` + `resize2fs`，**不动分区表、数据保留**）→ 重启进正式系统 `df /overlay` 即满。
命令行等价：`g68-install resizefs nvme0n1`。

### 3. 在 U-Boot 里原生刷 SPI（不用 PC、不用 RKDevTool）

串口 `UART2 1500000 8-N-1`，autoboot 那 2 秒内按回车进 `=>`：

```sh
usb start
fatload usb 0:1 0x10000000 SPI-full-luci-v{{VER}}-g68-32MiB.img   # 必须是未压缩 32 MiB
sf probe
sf update 0x10000000 0x0 0x2000000
sf read 0x12000000 0x0 0x2000000
cmp.b 0x10000000 0x12000000 0x2000000     # 必须 "Total of 33554432 bytes were the same"
reset
```

只换应急系统（只写 `0x200000` 段，SPL / U-Boot proper 不动）—— 长度换成新 itb 字节数的十六进制
（`printf '0x%x\n' "$(stat -c%s sys-luci-v{{VER}}-g68.itb)"`）：

```sh
fatload usb 0:1 0x10000000 sys-luci-v{{VER}}-g68.itb
sf probe
sf update 0x10000000 0x200000 <itb长度的十六进制>
sf read 0x12000000 0x200000 <itb长度的十六进制>
cmp.b 0x10000000 0x12000000 <itb长度的十六进制>
reset
```

自动版：U 盘根目录放 `g68-flash-spi.scr`（**改名成 `boot.scr`**）+ 未压缩整片镜像（**改名成 `g68-flash-spi.img`**，必须 33,554,432 字节）→ 上电自动 `sf update` + 回读 `cmp.b` → 串口看 `G68-FLASH: OK`，自己敲 `reset`。

---

## 必看的坑

- **`.img.gz` 不能直刷 SPI**（会把压缩数据写进去 → 变砖）。要用包内未压缩的 `images/…32MiB.img`。
- **`sf update` 不自带校验**，只做「扇区相同就跳过」→ 写完必须 `sf read` + `cmp.b` 逐字节核对。
- **两个 `boot.scr` 不能同放一个 U 盘**：`uboot-scripts/boot.scr` = 进应急系统；`g68-flash-spi.scr` 改名成 `boot.scr` = 自动刷 SPI。一次只能放一个。
- **插着刷机 U 盘每次上电都会刷一遍**（内容相同会全部跳过，很快），别和日常 U 盘混用。
- 擦写中途断电/拔盘 → 上电进 **MaskROM**，用 RKDevTool 救（SPI 里的系统不动是兜底）。
- 应急系统 LuCI 默认 `root` / **空口令**，记得到「管理权」设密码。

---

## 本版（v{{VER}}）改了什么

见 `docs/CHANGELOG.md` 最上面那一节（逐条改动 + 测试项数），Release 页面有摘要。
SPI 应急系统最近几版的修复脉络：`0.6.11` 修「分区全 0 MiB / 重新扫描 0 块磁盘」→ `0.6.12` 新建分区
加懒 inode 表 + 心跳日志 → `0.6.13` 进度条动画 + inode 下拉 → `0.6.14` overlay 只有几 MB 的检测与
一键 `resizefs` → `0.6.15` 检测扫**每个**分区、`resizefs` 可指定分区号 → `0.6.16` MBR 主分区槽位提示
（满了别再新建）+ 一键「把最后分区扩到最大」。

---

## 校验

解压后在本目录跑：

```sh
sha256sum -c SHA256SUMS.txt
```

Release 页面每个资产的 sha256 以 GitHub 记录的 digest 为准，本文件不重复列（避免换版时漏改）。

来源仓库：<https://github.com/duxingkei33/nsy-bdy-g68-g18-spi> · 打包脚本：`scripts/pack-release.sh`
