# NSY G68 Plus · SPI 引导源码（SPI-FIT-first）

> 本文件是 v2 候选的原始技术说明。**本仓库相对它的关键升级**：冷启 SPL 已改为直接从 SPI FIT (`0x60000`) 加载 U-Boot proper（把 `spi-v2.dtsi` 的 `same-as-spl` 换成显式 `/spi@fe300000/flash@0`），因此无 eMMC 的 SPI+NVMe 机器也能开机。改动细节、取舍与守卫见 [仓库根 README 的「冷启启动源」章节](../../README.md#冷启启动源spi-fit-first) 和 [CHANGELOG](CHANGELOG.md) 的 v3 条目。下面的行为/构建/准入说明仍然适用。

**状态：源码与测试包，最终产物以本仓库 Release 的 `SPI.img` 为准。** 目标是用单独的 SPI 构建修复 Full 12.16-r1；正常的 eMMC 固件与其启动段不被此脚本改动。未对任何路由器自动写盘。只有交叉编译、结构检查及同板真机验收全部通过后，才能把候选改名为正式版 `SPI.img`。

## 对应的行为

1. **断电后按住 Reset 再上电 → Maskrom。** 保留原 SARADC0、0–30 判定和 Rockchip 下载标志；在 SPI 专用 SPL 中保留 ADC、参考电压等必要节点、显式启用板级初始化。正常 U-Boot 仍保留原按键路径。有此代码不等于按键可在引导区损坏时工作：硬件强制救援仍须单独验证。
2. **每轮逐个介质扫描：USB → eMMC (`mmc0`) → NVMe → DHCP。** 每个目标独立调用 bootflow，跳过可能抢先运行的全局 bootmeth。能启动时不再返回脚本；如果扫描或启动尝试返回，无论状态码是 0 还是非 0，都继续下一个目标。DHCP 网络引导需要可信的 DHCP/TFTP 服务器和 U-Boot 启动脚本，默认找 `boot.scr.uimg`，可用 `boot_script_dhcp` 指定其他文件名。它不是从任何网络自动安装系统。
3. **连续轮询而非卡死在一次失败。** 每 3 轮后尝试飞牛兜底；第一、二轮后分别等 1、2 秒并重新枚举 PCIe/NVMe。兜底返回后等 5 秒、重新探测 USB，再开始下一组轮询。开机时仍可在 U-Boot 的倒计时窗口打断进入串口控制台。在控制台可设置 `spi_once` 只跑一组，或设置 `spi_skip_dhcp` 在不可信网络下禁止 DHCP 启动；目前不要求持久化修改。
4. **飞牛 NVMe 兜底。** 正常 NVMe 路径由 bootflow 优先尝试；兜底再检查 NVMe 0 的前 16 个分区，兼容根目录和 `/boot/`。以现有飞牛 BOOT 中的 `vmlinuz` 或 `fnEnv.txt` 识别候选，只在成功载入同目录 `boot.scr` 后执行，向脚本传递选中的设备和分区。用飞牛自己的 ARM64 启动脚本，不把内核文件名锁到某一版本，不假设未读取的内存中有 initrd/DTB。没有这些启动文件的安装、其他 NVMe 控制器，以及尚未测试的飞牛版本不自动声称兼容。当前安全候选不保留旧版未经验证的裸分区地址分支；iStoreOS/OpenWrt、飞牛脚本、extlinux 仍使用各自的文件式启动方法。

成功的定义是系统真正接管并能从预期的根盘运行。若内核已经接管、随后挂起或根分区损坏，U-Boot 无法在同一次开机中收回控制权；如需这类自动切换，应另做有持久状态的 bootcount/watchdog，不由这个轮询脚本假装实现。

## 串口打断 U-Boot（调试 / 强行指定启动介质）

**可以打断。** 产物里核实过（`SPI-full-luci-v0.6.6-g68-32MiB.img`）：

| 证据 | 值 |
|---|---|
| autoboot 倒计时提示 | `Hit any key to stop autoboot: %2d`（`CONFIG_AUTOBOOT` 已开） |
| 默认 `bootdelay` | `2`（`CONFIG_BOOTDELAY` Kconfig 默认，二进制里就是 `bootdelay=2`） |
| 交互命令行 | hush 在（`Unknown command '%s' - try 'help'`），`printenv/setenv/env exists/bootflow/sf/nvme/mmc/usb` 全在 |
| `saveenv` | **没有**（0 命中）—— 这个构建没有 env 存储区，SPI 布局是 `0x8000` SPL / `0x60000` FIT / `0x200000` 应急系统 |

### 怎么打断

串口接 **UART2 1500000 8-N-1**，冷启后看到：

```
U-Boot 2024.10 ...
Hit any key to stop autoboot:  2
```

**在这 2 秒里按任意键**（回车/空格都行）→ 停在 `=>` 提示符，此时 bootcmd 还没跑。

2 秒很短，实用做法：

- 串口工具（SecureCRT / MobaXterm / minicom）里让键盘**连发回车**（宏/自动发送），
  看到 `U-Boot 2024.10` 抬头就开始连点；
- Linux 侧最省事：`while :; do printf '\r'; sleep 0.1; done > /dev/ttyUSB0`，跑起来再上电；
- **上电前按的键会丢**（console 还没初始化），别提前按住不放。

### 进去以后能干什么

| 目的 | 命令 |
|---|---|
| 看固化的启动链 / 变量 | `printenv bootcmd`、`printenv`、`printenv bootdelay` |
| 手动跑默认链（= 恢复自动启动） | `boot`（等价 `run bootcmd`） |
| **只扫一个介质** | `bootflow scan -lbG nvme` / `... usb` / `... mmc0` |
| 看扫到的 bootflow | `bootflow scan -l` → `bootflow list` / `bootflow info -l` |
| 不扫网络启动 | `setenv spi_skip_dhcp 1` 然后 `boot` |
| 只跑一轮、不进入 5 秒重试循环 | `setenv spi_once 1` 然后 `boot` |
| **只启 SPI 里的应急系统（OpenWrt + LuCI）** | `sf probe; sf read 0x10000000 0x200000 0x1000000; bootm 0x10000000` |
| 看盘 / 枚举 | `mmc list`、`pci enum; nvme scan`、`usb start; usb tree` |
| 重新开机 | `reset` |

⚠ `setenv` 只在**本次**有效：没有 `saveenv`（见上表），`reset` 后全部回默认。想永久改 `bootdelay`
必须改 `CONFIG_BOOTDELAY` 重编 U-Boot。

### 更省事的替代（不想抢那 2 秒）

0. **U 盘根目录放一个 `boot.scr`（v0.6.14 起，零编译、不改 U-Boot）** —— 最省事：
   ```sh
   printf 'if sf probe; then if sf read 0x10000000 0x200000 0x1000000; then bootm 0x10000000; fi; fi\n' > g68-emergency.cmd
   mkimage -A arm64 -O linux -T script -C none -n g68rescue -d g68-emergency.cmd boot.scr
   ```
   把 `boot.scr` 丢到 **U 盘根目录**（U 盘要有分区表 + FAT/ext4），**插着上电**就会进 SPI 应急系统；
   拔掉照常启动。原理：bootcmd 第一步就是 `bootflow scan -lbG usb`，而 `CONFIG_BOOTMETH_SCRIPT=y`，
   bootflow 会在 U 盘根目录找 `boot.scr` / `boot.scr.uimg` 并 `source` 它（**不认任意文件名的空 txt** ——
   要认那个必须改 bootcmd → 重编 U-Boot）。脚本失败会照常返回，继续扫 eMMC/NVMe。
   仓库里已放好现成的：`device/spi-luci/boot-usb/boot.scr`（Release 资产里也有）。
1. **拔盘**：bootcmd 是 `while true` 轮询 `usb → mmc0 → nvme → dhcp`（×3 轮）→ 飞牛 NVMe 兜底 → SPI 应急系统，
   把不想要的引导盘拔掉/清掉，它自动落到下一个 —— 不用打断（最省事）。
2. **把窗口改长**：`CONFIG_BOOTDELAY=5` 重编（代价：每次冷启多等 3 秒）。已列入 v0.6.7 待办（可选，默认不改）。
3. **在 U-Boot 里原生刷 SPI**（不用 RKDevTool）：`usb start` → `fatload usb 0:1 0x10000000 <32MiB img>` →
   `sf probe` → `sf update 0x10000000 0x0 0x2000000` → `sf read 0x12000000 0x0 0x2000000` +
   `cmp.b 0x10000000 0x12000000 0x2000000` → `reset`（产物里 `sf update/erase/write/read`、`fatload`、
   `ext4load`、`cmp.b` 都在；`mtd` 命令没有）。顺手也给了自动版 `g68-flash-spi.scr`。详见
   `docs/UBOOT-FLASH-SPI.md`。
4. **完全起不来**：断电按住 Reset 上电 → MaskROM（或短接 SPI 脚 4/6）走 RKDevTool —— 这是刷机救援，不是打断。

## 构建

需要 Linux 的 AArch64 交叉编译器、U-Boot 主机编译依赖、设备树工具（含 `fdtget`）、Python 3。使用已审计 Full 提交 `a4f388b7a798ced5331b13d9c2d98bd265d2f2c4` 的干净检出、完整且未编译的 U-Boot 2024.10 源码（优先用现有发行构建的同一 iStoreOS 包准备输入，保留其补丁），以及**当前板型已验证**、有版本和哈希的 RK3568 DDR/TPL 与 AArch64 BL31 ELF。不要拿其他板子的 DDR blob 猜测，也不要用 Windows RKDevTool 临时 Loader 代替 DDR/TPL 或 BL31。

```sh
bash test-bootcmd.sh
bash build-candidate.sh /path/to/Full /path/to/clean-u-boot /path/to/rk3568-ddr.bin /path/to/bl31.elf /path/to/new-build-output
```

脚本只在新的输出路径复制和构建源码。取 RK356x 专用 `u-boot-rockchip-spi.bin`，检查 RKNS 在 `0x8000`、U-Boot FIT 在 `0x60000`、SPL 设备树、RKNS/FIT 内部哈希；错误的 eMMC 布局被拒绝，不得退回原来的补齐改名法。输出文件名是 `SPI-v2-CANDIDATE.img`，另输出构建日志、最终配置、SPL DTB 和校验和。把输入源码的完整版本、上游包的变更、DDR/BL31 版本及哈希一起归档，不能只记录版本号系列。

## 真机准入

- 用户报告实机 SPI 为 Winbond **W25Q256JWEQ，WSON-8**：按 W25Q256JW 系列校核 **1.8 V、256 Mbit（32 MiB）**，不是 3.3 V 的 W25Q256JV，也不是 SOIC-8 可直接夹接的封装。先从运行系统读 JEDEC ID；Linux v6.6 表把 `ef6019` 列为 W25Q256JW，而 U-Boot v2024.10 表可能把同一 ID 显示成 W25Q256FW。不要把显示名称直接当成硬件型号判错（`w25q256fw` 只是 U-Boot 表项模板名，实物丝印是 W25Q256JWEQ）；以芯片丝印、JEDEC、容量和实测读取为准。验收独立 SPI 引导时记录底层芯片识别和 SPI 读取；备份/烧录工具要验证全 **32 MiB** 的读回与哈希，尤其注意 **16 MiB 地址边界以上**，防止 3 字节地址回卷。不要把 3.3 V 普通夹具或仅降供电、不转换信号电平的编程器直接接到这颗芯片。
- 先保留可启动 eMMC 和当前 SPI 的完整备份，在 PC 端核验备份哈希，验证**独立**的恢复路径；当前机器的 USB Maskrom 不可见，不能作为第一个无可回退的刷写目标。
- 用有恢复路径的同板号样机，隔离 eMMC 引导，串口确认 SPI 加载 SPL 后又从 SPI 的 FIT 启动。分别验证按住上电和正常不按；Maskrom 必须由 PC 在**未加载临时 Loader**时识别。
- 三盘分别放不同标记和不同磁盘签名的系统：从 USB 起、去掉 USB 后从 eMMC、eMMC 无效后从 NVMe、再在可信网络上验证 DHCP。检查实际 root 设备，不只看内核读取来源。
- 故意让首轮扫不到介质，检查后续轮次可用；检查飞牛 BOOT 正常、飞牛更换内核后软链接正常、NVMe 枚举偏慢、所有盘均无可启动项时持续轮询。在有 eMMC 和无 eMMC 两种情况下都记录冷启动日志。
- Linux “关机变重启”与此 SPI 修订分开验收，不以 SPI 更换作为已修复的证据。
