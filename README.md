# NSY / BDY G68-Plus · G18 Pro (RK3568) SPI 引导仓库

> [!NOTE]
> 本仓库维护 **SPI 应急系统（OpenWrt + LuCI，Release 标签 `spi-luci-v*`）与 SPI 引导镜像**（独立构建、独立发布）。核心能力：**冷启时 SPL 直接从 SPI NOR 的 FIT (`0x60000`) 加载 U-Boot proper，不再经 eMMC（`Trying to boot from MMC1`）**。这让**无 eMMC 的 SPI + NVMe 机器**也能自行开机，并按 `usb → mmc0 → nvme → dhcp` 轮询引导 U 盘 / eMMC / NVMe 上的系统（含飞牛 fnOS）。**该能力已于 2026-12-21 在本板真机 TTL 验证通过**（见 [真机验证状态](#真机验证状态)）。

> [!IMPORTANT]
> **当前版本：SPI 应急系统 v0.6.16（2026-12-31）** —— v0.6.7 真机已验：写 `SPI-full-luci-…-32MiB.img`（解压后 32 MiB）到 SPI NOR `0x0` → 成功；冷启扫不到外部可引导盘 → 落到 SPI 应急系统 → 成功；LuCI 登录（`root` / 空口令）；**NVMe 整盘刷写 + 扩容真机通过**。
> **v0.6.9 起不再自动把最后分区扩到最大**：写镜像完只显示剩余空间，由你**指定 OVN（rootfs_data）大小**，并可在网页**手动新建/删除分区**（新建默认立即格式化 ext4，支持 `mke2fs -I`，Docker/overlay 推荐 `-I 4096`）；扩容/分区操作期间提示「请勿重启、不要断电」，系统不会自动重启。
> **v0.6.10 修「dd 完镜像页面只有旧分区」**：真机 0.6.9 刷完 immortalwrt 镜像后 `fdisk` 看到 p1 16M/p2 1000M/**p3 2G**，页面却只有 p1 511M/p2 2999M（内核里的分区表还是写盘前那一套）→ 现在写完盘**必让内核重读分区表**，「重新扫描磁盘」也先 `reread all`；内核表仍是旧的就黄条提示并禁止动分区（详见 CHANGELOG v0.6.10）。
> **v0.6.11 修 v0.6.10 的两个 bug**：① 页面分区**全显示 0 MiB**（`parts_lines_disk` 解析 sfdisk 2.40 右对齐输出时把 `start=`/`size=` 后面的空格当成终止符，全解析成 0）；② 烧完镜像点「重新扫描磁盘」→**「0 块磁盘」**（同一个解析 bug 让每块盘都被判「内核表不一致」，`list` 里逐盘重读、无超时 → 打爆前端 8 秒超时 → 前端 `catch` 成空数组）。现在：解析去掉空格再取数字、0 尺寸表一律判不可用并退回 sysfs；`list` **纯只读**；重读默认**不写盘**（rootfs 新增 `blockdev` 包，`blockdev --rereadpt`）；`list` 失败会照实说「读磁盘列表失败」而不是「0 块磁盘」；`diag` 直接打印内核表 vs 磁盘表（详见 CHANGELOG v0.6.11）。
> **v0.6.12 修「点新建分区后看着像死机」**：`mke2fs` 加 `-E lazy_itable_init=1,lazy_journal_init=1`（不加会把整张 inode 表写零：50 GiB + `-I 4096` ≈ 13 GB，要好几分钟）；耗时命令每 2 秒写一行 `⏳ … 已跑 N 秒` 心跳，页面每 3 秒轮询刷新；新建分区区写明「最大可建 N MiB」并**默认填最大值**；分区操作期间显示横幅且不给重启。
> **v0.6.13 修「点新建分区后没反馈 / 重启按钮不见了」**：进度条加斜纹动画（`@keyframes g68stripes`）并在状态行解析心跳 `⏳ 已跑 N 秒（该盘已写 X MiB）` + 步骤链；`inode_size(-I)` 改成**下拉预设（256/512/1024/2048/4096/128 + 自定义）＋右边可手打**，选到就出说明并实时算 inode 数（Docker→4096、普通数据盘→256）；那一栏换成醒目黄条（流程/默认值/风险/MBR 4 主分区限制）；**重启按钮固定到页面底部「第 3 步 · 收尾」**，忙时在但禁用、空闲即可点（不再要求上次 exit=0）；后端 `partadd` 在动盘前校验 `-I` 必须是 2 的幂。
> **v0.6.16（B1）修「MBR 4 个主分区已满，页面事先不提示、盘尾 235 GiB 白扔」**：`space` 新增 `mbr_slots_left`（dos：4 − 已用主分区数，GPT = `-1` 不受限）和 `mbr_full`；页面在**分区区顶部**黄条写明「⚠ MBR 分区表 4 个主分区已满，剩下 X GiB 建不了新分区」+ 按钮**「把最后分区 /dev/xxx 扩到 N MiB（数据保留）」**（复用 `grow`：`sfdisk -N` → `e2fsck -f -p` → `resize2fs`），满了以后不再显示必然失败的「新建分区」入口；**还剩 1 个槽位（第 4 个分区）就提前警告**。全部判断来自读出来的分区表，不写死盘名/分区号/容量。
> **v0.6.15 把「文件系统比分区小」的检测从最后分区扩到**每个**分区**：`space` 的 `parts[]` 每项新增 `fs_mb` / `fs_short`，顶层新增 `fs_short_n` / `fs_short_parts`；`resizefs` 支持指定分区号（`resizefs <盘名> [分区号]`，不写仍是最后分区）；页面黄条列出**所有**异常分区，非最后分区的「扩到分区大小（X → Y MiB）」按钮就在分区列表自己那一行。（v0.6.14 没硬编码设备/分区号，但只扫最后分区 → 短的是 p1/p2 时看不见，等于盲区）
> **v0.6.14 修「分区 2 GiB 但正式系统 overlay 只有几 MB」**：新增 `ext4_fs_mb`（读 ext4 超级块算文件系统实际大小，rootfs 里没有 dumpe2fs → 用 busybox `hexdump`）；`space` 多报 `last_fs_mb` / `fs_short`；新命令 `resizefs`（`e2fsck -f -p` + `resize2fs`，**只动文件系统不动分区表**）；页面在 `fs_short` 时弹黄条 + 一键「把 ext4 扩到分区大小」。
> **进应急系统免编译入口**：U 盘根目录放 Release 里的 `boot.scr`（`bootflow` 认它）→ 上电即进 SPI 应急系统；拔盘恢复正常启动。详见 [`device/spi-luci/README.md`](device/spi-luci/README.md)。
> **U-Boot 里原生刷 SPI（不用 RKDevTool）**：产物里 `sf read/write/erase/update`、`fatload`/`ext4load`、`cmp.b`、`usb start` 都有（`mtd` 命令没有）→ 串口里 `fatload usb 0:1 0x10000000 <32MiB img>` → `sf update 0x10000000 0x0 0x2000000` → `sf read` + `cmp.b` 回读核对 → `reset`。也能只刷 `0x200000` 的 itb；还给了自动版 `g68-flash-spi.scr`（改名 `boot.scr` + U 盘放 `g68-flash-spi.img`，插上上电即刷）。完整命令/风险/回退见 [`docs/UBOOT-FLASH-SPI.md`](docs/UBOOT-FLASH-SPI.md)。
> 使用说明见 [`device/spi-luci/README.md`](device/spi-luci/README.md#完整使用说明上电--进后台--刷固件)。
> **下载**：Release 里 `g68-spi-luci-v<版本>-full.zip` 是**汇总包**（`images/` 固件 + `uboot-scripts/` 引导脚本 + `docs/` 全部文档 + `SHA256SUMS.txt` + `00-START-HERE.md`），解压即用；散包只留一个 `SPI-full-luci-…-32MiB.img.gz`（只想拿压缩镜像的人用）。复现汇总包：`scripts/pack-release.sh <版本> <out目录> <输出目录>`。
> 产物与 sha256 以 Releases 页为准：`spi-luci-v0.6.16`（[releases](https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/releases/latest)）。
> 旧版 v0.6.7 真机 NVMe 扩容日志见[下方](#nvme-真机刷机--自动扩容日志v067-实测参考)。
>
> 入口 → [SPI 应急系统（OpenWrt + LuCI）](#spi-应急系统openwrt--luci)。

> [!WARNING]
> 刷写 SPI 前务必先 `dd if=/dev/mtd0` 备份现有 SPI，并保留可启动的 eMMC 系统或 MaskROM 恢复手段。SPI 引导链按"仅 SPI、不回退"构建：SPL 冷启只从 SPI FIT 取 proper；若 SPI FIT 损坏，SPL 不会自动落到 eMMC，需长按 Reset 进 MaskROM 经 RKDevTool 重刷。首次上电前接好 TTL 串口（`UART2 1500000 8-N-1`）以便判读启动链。注意：SPL 层的"仅 SPI"与 proper 层 bootcmd 的"多介质轮询"是两件事——前者决定 proper 从哪加载，后者决定系统从哪个介质启动。

[![SPI 独立构建](https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/actions/workflows/spi-release.yml/badge.svg)](https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/actions/workflows/spi-release.yml)
[![最新 Release](https://img.shields.io/github/v/release/duxingkei33/nsy-bdy-g68-g18-spi)](https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/releases/latest)

---

## 目录

- [SPI 应急系统（OpenWrt + LuCI）](#spi-应急系统openwrt--luci)
- [真机验证状态](#真机验证状态)
- [适用范围](#适用范围)
- [SPI 引导镜像（主线）](#spi-引导镜像主线)
  - [下载与版本](#下载与版本)
  - [冷启启动源（SPI-FIT-first）](#冷启启动源spi-fit-first)
  - [引导与轮询行为](#引导与轮询行为)
- [刷写与恢复](#刷写与恢复)
- [独立构建与发布](#独立构建与发布)
- [本地编译 SPI.img](#本地编译-spiimg)
- [完整固件（兼容说明）](#完整固件兼容说明)
- [常见问题](#常见问题)
- [进阶文档](#进阶文档)

---

## SPI 应急系统（OpenWrt + LuCI）

SPI flash `0x200000` 处的**兜底救援系统**：冷启时 U-Boot 按 `usb → mmc0 → nvme → dhcp`
全都找不到可引导系统，才落到它。**不动 U-Boot、不动 SPI 分区表**——就是一个 FIT
（内核 `Image.gz` + dtb + OpenWrt 24.10.1 官方 ipk 拼的最小 rootfs），起来是完整 LuCI。

**当前版本 v0.6.16（2026-12-31）**（下表 ✅ 项均为 v0.6 起真机验过；v0.6.4~v0.6.16 的修复见 CHANGELOG）

| 场景 | 结果 |
| --- | --- |
| **RKDevTool 强制按地址**写 `SPI-full-luci-v0.6.7-g68-32MiB.img.gz`（解压后 32 MiB）到 SPI NOR `0x0` | ✅ **真机通过**（v0.6.8 同流程待点） |
| 冷启自动循环扫描 `usb → mmc0 → nvme → dhcp`；全失败 → **落到 SPI `0x200000` 的应急系统** | ✅ **真机通过** |
| 起来后 LuCI 后台能登录（账号 `root`，**密码为空**）、DHCP **自动拿到 IP** | ✅ **真机通过** |
| 5 个物理网口（RTL8367S 交换芯片）→ 任意插一个都能自动拿 IP | ✅ **真机通过**（2026-12-27 逐口实测） |
| LuCI「系统安装」→ **写入现成镜像**：http 拉 `.img.gz` 写 U 盘 `/dev/sda` | ✅ **真机通过（15 GiB U 盘，100%）** |
| 写完重启 → **从该 U 盘启动进去** | ✅ **真机通过** |
| **NVMe 整盘刷写**（`/dev/nvme0n1`） | ✅ **真机通过（2026-12-29）** |
| **指定 OVN（rootfs_data）分区大小**（`grow <盘> <MiB>`，不再自动扩到最大） | ✅ 真机 0.6.9 已点（指定大小/grow 流程本身没报错）；0.6.9 遇到的「分区表旧」问题在 v0.6.10 修好 |
| **网页新建/删除分区**（`partadd` 默认格式化 ext4 + `-I 4096`；`partdel` 回收空间） | ⚠ 真机 0.6.9 点不动 —— 卡在内核分区表还是旧的（v0.6.10 修），修好待真机复测 |
| **dd 完镜像 → 让内核重读分区表**（`reread_pt` / `pt_sync` / `g68-install reread`，v0.6.10） | ⚠ 真机 0.6.10 反馈「分区全 0 MiB」+「重新扫描 0 块磁盘」→ **v0.6.11 修** |
| **v0.6.11：sfdisk dump 空格解析 + `list` 只读 + 非破坏重读（`blockdev --rereadpt`）+ 失败照实报** | ✅ 104 项 CLI + 106 项 JS 回归通过，待真机复测 |
| **v0.6.12：新建分区实时心跳 + 默认填最大可建 + `-E lazy_itable_init=1`（50 GiB 格式化不再像死机）** | ✅ 110 项 CLI + 117 项 JS 通过，待真机复测 |
| **v0.6.13：进度条斜纹动画 + 心跳秒数 + inode 下拉（选到出说明）+ 醒目黄条 + 重启按钮固定页面底部** | ✅ 115 项 CLI + 148 项 JS 通过，待真机复测 |
| **v0.6.14：分区 2 GiB 但 overlay 只有几 MB → 黄条提示 + 一键 `resizefs`（e2fsck+resize2fs，不动分区表）** | ✅ 128 项 CLI + 157 项 JS 通过，待真机复测 |
| **v0.6.15：`fs_short` 检测从最后分区扩到**每个**分区 + `resizefs` 可指定分区号（非最后分区也能一键扩）** | ✅ 143 项 CLI + 169 项 JS 通过，待真机复测 |
| **v0.6.16（B1）：MBR 主分区槽位提示（`mbr_slots_left`/`mbr_full`，还剩 1 槽位就警告）+ 满了给「把最后分区扩到最大」一键按钮** | ✅ 160 项 CLI + 187 项 JS 通过，待真机复测 |
| 扩容/分区操作期间提示「请勿重启、不要断电」+ 不显示/拒绝重启（v0.6.8） | ✅ **真机已验 v0.6.7 日志**，v0.6.8+ 待真机点一次 |
| 「写入现成镜像」的来源选 **U 盘里的本地文件**（`/mnt/media0/xxx.img.gz`） | ⚠ 后端已扫到；写盘本身待真机复测 |
| 「安装本应急系统到磁盘」（GPT + ext4 + extlinux） | ⚠ 脚本测试通过，真机未点过 |

> [!CAUTION] 刷完直接掉 MaskROM？多半是 `.gz` 没解压就写进去了
> `SPI-full-luci-v0.6.16-g68-32MiB.img.gz` **必须先解压**（RKDevTool「强制按地址写」不会解压 `.gz`）：
> 直接把 gz 写进 SPI，`0x8000` 处就没有 `RKNS` SPL → BootROM 找不到引导 → 掉 MaskROM，
> 看起来就像「U-Boot 没打进去 / 根本没启动」。写之前先自检：
> ```sh
> gzip -dc SPI-full-luci-v0.6.16-g68-32MiB.img.gz | wc -c          # 必须 33554432
> gzip -dc SPI-full-luci-v0.6.16-g68-32MiB.img.gz | xxd -s 0x8000 -l 4   # 必须 524b4e53 = "RKNS"
> ```
> 汇总包 `g68-spi-luci-v0.6.16-full.zip` 里的 `images/SPI-full-luci-v0.6.16-g68-32MiB.img` 就是**未压缩**那份（32 MiB，直接写 `0x0`）。

**产物**（Release [`spi-luci-v0.6.16`](https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/releases/tag/spi-luci-v0.6.16)）

| 文件 | 用途 |
| --- | --- |
| `g68-spi-luci-v0.6.16-full.zip` | **汇总包**（固件 + U-Boot 脚本 + 全部文档 + `SHA256SUMS.txt` + `00-START-HERE.md`），解压即用 |
| `SPI-full-luci-v0.6.16-g68-32MiB.img.gz` | 整片 32 MiB（U-Boot + 应急系统），**先解压**再写 SPINOR `0x0` |

> 包内的 `images/sys-luci-v0.6.16-g68.itb` 用于只换应急系统：`usb reset ; fatload usb 0:1 0x00c00800 sys-luci-v0.6.16-g68.itb ; bootm 0x00c00800`；
> `images/SPI-full-luci-v0.6.16-g68-32MiB.img` 是**未压缩**整片（RKDevTool 强制按地址写 `0x0` / `sf update` 直接用这个）。

**起来之后（上电 → 进后台 → 刷固件，完整版见 [`device/spi-luci/README.md`](device/spi-luci/README.md)）**

1. **接网线**：板载 RTL8367S（4 LAN + 1 WAN），**5 个网口任意一个都插**，插哪个都自动获取 IP（用户逐口实测）。
2. **拿地址**：
   - 插**路由器/交换机** → 自动 DHCP（hostname **`g68rescue`**，1~3 秒）；IP 看串口 `[g68] eth0: http://192.168.x.x/`，或在路由器设备列表里找 `g68rescue`（**地址不固定**）；
   - 网线**直连电脑**（没有 DHCP 服务器）→ 3~4 秒探测无应答后板子自己配 **`192.168.99.99/24`** + 起 dnsmasq 给电脑发地址（池 `192.168.99.100-200`）→ 电脑自动拿 IP，浏览器开 **`http://192.168.99.99/`**。
3. **登录**：账号 `root`，**密码栏留空**直接进（命令行备用口 `:8081`，串口 `UART2 1500000 8-N-1`）。
4. **刷固件**：侧栏「系统安装」→ 选目标盘 → 填镜像地址（`http://…` 或下拉选本地镜像）→ 「把镜像写到选中磁盘…」→ 确认 →
   等进度跑完（真正写盘那一段会停在 100% 不动，正常 1~5 分钟，**别断电**）→
   **v0.6.9：写完不再自动扩到最大** → 页面显示剩余未分配空间与分区表 →
   - **指定 OVN 大小**：在「OVN / 最后分区」区块填新大小（MiB，最大 `last_max_mb`）→「调整 … 大小」→ 确认
   （`sfdisk -N` → `e2fsck -f -p` → `resize2fs`，只扩不缩，数据保留，别断电/别重启）。
   剩余空间可继续用**新建分区**（大小 + `inode_size -I` 默认 **4096**（Docker/overlay 推荐）+ 卷标）→
   **立即格式化 ext4**；也可以点分区行「删除」回收空间（在用分区不给删）。
   系统**不会自动扩容、不会自动重启**；操作完成后才出现「重启进入新系统」按钮。
   要 Docker 专用分区就 `-I 4096` 新建一个；要留空间以后自己划就只把 OVN 调到够用大小。
5. 端口表 + 改端口要动哪些文件：[`device/PORTS.md`](device/PORTS.md)

> [!IMPORTANT] 烧录时有一段会像卡住
> 真正写盘（`dd`）阶段进度条**一上来就 100% 然后停住不动**、日志也不动，这是正常的：
> 解压后 ~600 MB 的镜像约 **30 秒~2 分钟**（U 盘 15~30 MB/s），1.6 GB 的 **2~5 分钟**，
> 烂 U 盘/大镜像可能到 10 分钟；之后 `sync` 再 5~30 秒。**不要断电、不要拔盘**，
> 跑完会变成「上次执行：完成」+ 「重启进入新系统」按钮。想确认还活着：串口跑
> `g68-install status` / `ps | grep dd` / `g68-install log 20`。
> 字节级真进度条仍待办（板子 busybox `dd` 没有 `status=progress`，得靠采样 `/sys/block/*/stat`）。
> v0.6.9 起写完后**不自动扩容/不自动重启**；扩容/新建分区期间页面会提示「请勿重启、不要断电」并隐藏重启按钮。

**分区管理 CLI（v0.6.9）**

```sh
g68-install space nvme0n1                        # 只读：容量/剩余/分区表/last_max_mb/每分区 in_use
g68-install grow  nvme0n1 20480                  # 把最后分区（OVN）扩到 20480 MiB（必须给大小；只扩不缩）
g68-install partadd nvme0n1 10240 --inode 4096 --label docker   # 剩余空间新建并默认 mkfs.ext4（-I 4096）
g68-install partdel nvme0n1 4                    # 删除未挂载分区（空间回收为未分配）
g68-install reread nvme0n1                       # 让内核重读分区表（dd 完镜像后必做；页面「重新扫描磁盘」会先调它）
# 以上加 --bg 则后台跑、用 g68-install status / log 看进度
```

> [!TIP] fdisk 看到 p3、页面却只有 p1/p2？—— 内核分区表还是旧的（v0.6.10 已修）
> `dd` 整盘镜像**只改磁盘**，内核里的分区表不会自己更新（rootfs 里没有 `blockdev`/`partx`）：
> 真机 0.6.9 现场 `fdisk` = p1 16M / p2 1000M / **p3 2G**，`lsblk`（sysfs）还是写盘前的
> p1 511M / p2 2.9G、`/dev/nvme0n1p3` 连节点都没有 → 扩容/新建分区全都没法做。
> v0.6.10 起：写完盘自动 `reread_pt`；页面「重新扫描磁盘」= `reread all` → `list`；
> v0.6.11 起：分区**一律按磁盘上的表显示**（sfdisk --dump，空格解析已修），内核表落后就在磁盘卡片与分区区标 stale；「重新扫描」只重读**确实不一致**的盘、默认不写盘，失败会照实报（不再出现「0 块磁盘」）；命令行跑 `g68-install diag` 可看到「内核表 vs 磁盘表」对照。
> 内核表仍是旧的分区页会黄条提示并禁止动分区（`space` JSON 带 `stale`）。
> 在老版本（0.6.9）上临时解法：`sfdisk --dump /dev/nvme0n1 > /tmp/pt && sfdisk --force /dev/nvme0n1 < /tmp/pt`
> （表原样写回、触发内核重读，分区内容不动），之后 `lsblk` 就能看到 p3。

> 分区表改动要求目标盘没有分区在用（脚本会检查并拒绝对在用分区操作，不会替你 umount）；
> `mke2fs -I 4096` 是 inode_size，Docker/overlay 场景推荐；新建/调整后**不会自动重启**。

### NVMe 真机刷机 + 自动扩容日志（v0.6.7 实测参考）

2026-12-29 真机：从 `/dev/nvme0n1` 整盘刷写 → 写完后自动扩容 → 成功（3 分 18 秒，`nvme0n1p3` 2048 → 243110 MiB）：

```text
/dev/nvme0n1p3: New situation:
Disklabel type: dos
Disk identifier: 0x5452574f
Device           Boot   Start       End    Sectors   Size Id Type
/dev/nvme0n1p1 *       65536     98303      32768    16M 83 Linux
/dev/nvme0n1p2        131072   2179071    2048000  1000M 83 Linux
/dev/nvme0n1p3       2228224 500118191  497889968 237.4G 83 Linux
The partition table has been altered.
Calling ioctl() to re-read partition table.
Syncing disks.
00:03:18 回读校验通过：sysfs 里 nvme0n1p3 = 497889968 扇区（243110 MiB）
PROGRESS 2/3 e2fsck -f -p /dev/nvme0n1p3
rootfs_data: Padding at end of inode bitmap is not set. FIXED.
rootfs_data: 11/256 files (0.0% non-contiguous), 30/1024 blocks
PROGRESS 3/3 resize2fs /dev/nvme0n1p3
resize2fs 1.47.0 (5-Feb-2023)
Resizing the filesystem on /dev/nvme0n1p3 to 62236246 (4k) blocks.
The filesystem on /dev/nvme0n1p3 is now 62236246 (4k) blocks long.
PROGRESS 3/3 done
00:03:18 OK: /dev/nvme0n1 已扩到最大（nvme0n1p3 2048 → 243110 MiB）
```

**经验**：243 GiB 盘这一步要 **3 分多钟**（e2fsck + resize2fs），页面进度条只在 1/3、2/3、3/3 跳变 ——
v0.6.8 起这段时间会显示黄色警告条并隐藏重启按钮，**别急着断电或重启**，等「扩容已完成」按钮出现。

> 之前的 **A 方案**（Alpine 最小 initramfs）已停止维护并删除，存档 tag/Release `spi-fallback-v0.6`。

**LuCI「系统安装」里写现成镜像（实操路径，已验证）**

1. 侧栏「系统安装」→ 第 1 步选目标盘（`/dev/sda` = U 盘）
2. 第 2 步「或者 · 写入现成系统镜像」填 **镜像 URL**（只有 `http://`，板子没有 TLS 库），
   例如 `http://<你的电脑IP>/immortalwrt-rockchip-armv8-nsy_g68-plus-ext4-sysupgrade.img.gz`
   ——**这是目前真机确认可用的路径**（写入 U 盘 + 重启能起来都验过了）
3. 点「把镜像写到选中磁盘…」→ 弹窗点「确认擦除…」→ 进度条 `1/1 write-image … (100%)`
4. 也可以先把镜像放进 U 盘，用下拉里的**本地文件**：文件放 U 盘根目录或子目录（≤3 层），
   扩展名 `.img` / `.img.gz` / `.gz`（**大小写不敏感**，`IMG.GZ` 这类大写名也认）；
   页面会把 U 盘分区**只读**挂到 `/mnt/media*` 再扫（改完文件点「刷新」重新扫）。
   本地文件的写法分两种：**源文件所在的盘 == 目标盘** → 先整份拷到 `/tmp`（内存）再从副本写，
  这样把装着镜像的那块 U 盘本身选成目标盘也不会边读边写把自己写坏（`/tmp` 放不下会先报错、
  不碰目标盘）；**源文件在另一块盘** → 直接流式读着写，不占内存
   ⚠ **本地文件这条路真机还没走通**（2026-12-26 实测只验证了上面的 `http://` 路径），
   已知 `/tmp` 只有内存一半大小（大 gz 放不下 → 走"源盘≠目标盘"的流式分支或改用 http）—— 待查。

> 写现成镜像是**整盘 dd**，不做分区/格式化/引导配置：镜像本身必须自带引导
> （Rockchip 官方 / immortalwrt / iStoreOS 的 `*-ext4-sysupgrade.img.gz` 都行）。

**v0.6 修了什么：5 个网口全不通（`eth0` RX packets = 0）**

板子 5 个物理口全在 RTL8367S 后面，内核只看到 RK3568 两个 GMAC。而
`CONFIG_SWCONFIG / RTL8366_SMI / RTL8367B_PHY` 原本是 `=m`（.ko），最小 initramfs 里
没有任何模块 → **交换芯片从没被初始化**。另外 `rtl8367b_probe()` 把 `cpu_port` 写死成
`UINT_MAX`（DT 里的 `cpu_port` 根本没人读）→ 每个端口各自一个只有自己的 VLAN。
修法：三个符号强制 `=y`（内核日志里 `CC drivers/net/phy/rtl8367b.o`，不再是 `CC [M]`）、
驱动读 DT 的 `cpu_port`、无效时退化成"整片交换机 VLAN1 全口 untag"、DT 改
`cpu_port = <6>`（SGMII→gmac1/eth0）。`eth1`（RGMII→gmac0）的 `Failed to reset the dma`
未处理，本方案不依赖它。

> 旧的 **A 方案**（Alpine 最小 initramfs + ttyd + dialog）已停止维护并从仓库删除，
> 代码与产物存档在 tag/Release `spi-fallback-v0.6`。

---

## 真机验证状态

**2026-12-21 实机 TTL 验证通过**，镜像 SHA-256 `bb80943bd5e0d08f5708244a61c6ffa995831def2f4921a44c3b904410887a05`（热修复版；等价的源码重建版见上方 Latest Release `6a62c4b3...`）。

| 场景 | 结果 |
| --- | --- |
| 插 U 盘冷启 | `U-Boot SPL` → `Trying to boot from SPI` → hash 全 OK（**无 `set_freq` / `SPI probe failed`**）→ `BL31` → `U-Boot 2024.10` proper → `SPI-BOOT scan 1 usb` → 从 U 盘 extlinux 进 Armbian 6.18.48 |
| 拔 U 盘冷启 | SPL 仍从 SPI 成功加载 proper → `SPI-BOOT scan 1 usb`（无设备跳过）→ `SPI-BOOT scan 1 mmc0` → 从 eMMC iStoreOS 6.6.144 进系统（`iStoreOS is ready!`）|

**证明**：① SPL 从 SPI FIT 加载 proper，不依赖 eMMC；② `usb → mmc0` 轮询顺序生效；③ 24MHz SFC 修复生效（旧版会在此报 `set_freq=1000000Hz fail` 并全介质启动失败）。

**源码 / 产物对齐**：仓库 `main` HEAD 与本仓库远端一致；SPI 引导链自 2026-12-21 真机验证后未再改
（24MHz SFC 修复、Winbond ID 表、bootcmd 锚点见下方），`spi-luci-v*` Release 产物由同一 `main` 构建产出。

> 尚未真机验证（不要宣称已支持）：长按 Reset 进 MaskROM、NVMe 上飞牛 `bootflow` 命中并 `booti`、`poweroff` 真断电、**擦除 eMMC 后**的纯 SPI+NVMe 冷启。这些仍属源码/产物级具备能力。

---

## 适用范围

| 项 | 说明 |
| --- | --- |
| 硬件 | 农商云 **NSY G68-PLUS**、彼度云 **G18 Pro**（RK3568）等带 SPI NOR + USB 的板子 |
| SPI 芯片 | Winbond **W25Q256JWEQ**（W25Q256JW 系列，WSON-8，1.8 V，256 Mbit / 32 MiB，JEDEC `0xef6019`）。U-Boot 表项 `w25q256fw` 只是同 ID 的模板名，不是实物型号 |
| 系统基座 | U-Boot 2024.10（iStoreOS 24.10 上游）+ 设备层 SPI 补丁；可引导 eMMC / NVMe / U 盘上的 iStoreOS、Armbian、飞牛 fnOS |
| 管理地址 | eMMC 上的 iStoreOS 默认 `192.168.100.1`（首启改密码；SSH 端口以机内 dropbear 配置为准，常见 1222） |

> 需要 DSA 网络栈（`lan1`~`lan4` / `wan` 独立网口）的姊妹仓库见 `istoreos-hybrid-g68-dsa`（不属于本仓库，未随本次同步）。

---

## SPI 引导镜像（主线）

### 下载与版本

- **权威版本**：<https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/releases/latest> → `spi-luci-v*` 标签 Release
  （`SPI-full-luci-v*-g68-32MiB.img.gz` 整片 32 MiB / `sys-luci-v*-g68.itb` 只换应急系统）+ `sha256sums`。
- 刷前校验：`sha256sum -c sha256sums`。整片 32 MiB 从地址 `0x0` 写入 RKDevTool 的 **System** 行。
- 版本：`spi-luci-v0.6.8`（当前，2026-12-29）；历史 `spi-luci-v0.6.1 ~ v0.6.7`。
- 全量固件 `g68-hybrid-*` Release 附带的同名 `SPI.img`：仅为兼容历史下载习惯，可能落后，**不要优先使用**。

### 冷启启动源（SPI-FIT-first）

这是本仓库相对 `iStoreOS-G68-Full` 的核心改造，只改"SPL 从哪里取 U-Boot proper"这一层，不改 bootcmd 轮询、不改各介质上的系统内容。

**背景**：U-Boot 2024.10 的 Rockchip `spl_boot_device()` 对非 ChromeBook 目标硬编码返回 `BOOT_DEVICE_MMC1`；`board_boot_order()` 解析 dtsi 的 `u-boot,spl-boot-order` 时，首项 `same-as-spl` 会读 BootROM bootsource ID，真机上它报告 eMMC，于是解析成 `/mmc@fe310000`，SPL 打印 `Trying to boot from MMC1`——即便 SPL 本身来自 SPI。结果是：有 eMMC 的机器冷启加载 eMMC 上的旧 proper，无 eMMC 的机器在 SPL 层找不到启动设备。

**改法**：`device/uboot/spi/v2/spi-v2.dtsi` 的 spl-boot-order 首项改为显式 SPI 节点：

```dts
u-boot,spl-boot-order = "/spi@fe300000/flash@0";
```

`spl_node_to_boot_device()` 把该节点 probe 成 `UCLASS_SPI_FLASH` 映射为 `BOOT_DEVICE_SPI`，SPL 的 `boot_from_devices()` 直接从 SPI `0x60000` 的 FIT 加载 U-Boot proper。

**三个必须同时满足的条件**（真机逐轮定位，2026-12-20）：

1. `flash@0` 含 `bootph-pre-ram` 且 `compatible` 含 `jedec,spi-nor`（否则 SPL DM 不绑定 / 不匹配，节点映射失败回落 MMC1）。
2. `spi-max-frequency` ≥ 24MHz：RK3568 CRU 的 `sclk_sfc` 无分频，可达速率 24/50/75/100/125/150 MHz；请求 <24MHz（如 20MHz）会让 `clk_set_rate` 返回 `-ENOENT`，SFC 探针失败回落 MMC1；25MHz 请求会被 round down 到 24MHz。本构建显式固定 **24MHz**。
3. `CONFIG_SPI_FLASH_WINBOND=y`：否则 SPL（`CONFIG_SPL_SPI_FLASH_TINY`）的 `spi_nor_ids[]` 为空，板载 W25Q256JWEQ 读 ID 后匹配失败返回 `-EMEDIUMTYPE`（静默），`flash@0` probe 失败同样回落 MMC1。

**第四点（round4，2026-12-21）**：`spl_spi_load_image()` 把 `CONFIG_SF_DEFAULT_SPEED` 传给 `spi_flash_probe()`，`_spi_get_bus_and_cs()` 用该值覆盖 DT 的 24MHz；U-Boot 默认 **1MHz** 低于 SFC 24MHz 下限 → `clk_set_rate` `-ENOENT` → `set_freq=1000000Hz fail` → 全介质启动失败。修复：defconfig 与 `build-candidate.sh` 显式固定 `CONFIG_SF_DEFAULT_SPEED=24000000`，并由 `verify-uboot.sh` 守卫。

> 注：`spl.dtb` 是 `fdtgrep` 过滤后的产物，`bootph-pre-ram` 会被主动剥离，不能用"spl.dtb 里搜不到该属性"判断缺失；应看板级 dtsi / u-boot.dtsi 及 fdtgrep 结果。

### 引导与轮询行为

proper 的 bootcmd（`device/uboot/spi/v2/bootcmd.txt`）按 `usb → mmc0 → nvme → dhcp` 顺序逐介质调用 bootflow：

- 能启动即不再返回；尝试返回后（无论状态码）继续下一个目标。
- 每 3 轮尝试飞牛 NVMe 兜底；第 1、2 轮后分别等 1、2 秒并重新枚举 PCIe/NVMe。
- 兜底返回后等 5 秒、重探 USB，进入下一组轮询。串口可见 `SPI-BOOT scan N <介质>`、
  `SPI-FB NVMe fnOS fallback`、`SPI-FB SPI system fallback`（落进 SPI 应急系统）、`SPI-BOOT no bootable system, retry in 5s`。
- 飞牛 NVMe 兜底扫描 NVMe 0 前 16 分区，跟随 `vmlinuz` 符号链接（不锁内核版本），成功载入同目录 `boot.scr` 后执行；不假设未读取内存中有 initrd/DTB。
- 开机倒计时窗口可打断进 U-Boot 控制台（见下）；控制台可设 `spi_once` 只跑一组、`spi_skip_dhcp` 禁止 DHCP 启动。

> DHCP 网络引导需要可信的 DHCP/TFTP 服务器与 U-Boot 启动脚本（默认 `boot.scr.uimg`，可用 `boot_script_dhcp` 指定），不是自动装系统。

### 串口打断 U-Boot（调试 / 强行指定启动介质）

**能打断。** 产物里核过（v0.6.8 的 `SPI-full-luci-…-32MiB.img`）：`Hit any key to stop autoboot: %2d` 在、
默认 `bootdelay=2`、hush 交互命令行在（`printenv/setenv/bootflow/sf/nvme/mmc/usb` 全在）；
**`saveenv` 没有**（这个构建没有 env 存储区，SPI 布局 `0x8000` SPL / `0x60000` FIT / `0x200000` 应急系统）。

做法：串口 **UART2 1500000 8-N-1**，上电看到 `U-Boot 2024.10` → `Hit any key to stop autoboot:  2`，
**这 2 秒里按任意键**（回车/空格）→ 停在 `=>`，bootcmd 还没跑。
2 秒很短：让串口工具连发回车，或 Linux 下 `while :; do printf '\r'; sleep 0.1; done > /dev/ttyUSB0` 跑起来再上电
（上电前按的键会丢）。

| 目的 | 命令 |
|---|---|
| 看固化的启动链 / 变量 | `printenv bootcmd`、`printenv bootdelay` |
| 恢复自动启动 | `boot` |
| **只扫一个介质** | `bootflow scan -lbG nvme` / `... usb` / `... mmc0` |
| 不扫网络 / 只跑一轮 | `setenv spi_skip_dhcp 1` / `setenv spi_once 1`，再 `boot` |
| **只启 SPI 里的应急系统（LuCI）** | `sf probe; sf read 0x10000000 0x200000 0x1000000; bootm 0x10000000` |
| 看盘 | `mmc list`、`pci enum; nvme scan`、`usb start; usb tree` |
| 重开 | `reset` |

`setenv` 只在本次有效（无 `saveenv`）。**更省事的替代**：bootcmd 是 `while true` 轮询
`usb → mmc0 → nvme → dhcp`（×3 轮）→ 飞牛 NVMe 兜底 → SPI 应急系统，**把不想启动的盘拔掉**就会自动落到下一个；
想拉长打断窗口得改 `CONFIG_BOOTDELAY` 重编（代价：每次冷启多等）；完全起不来就走 MaskROM。
细节与命令表全文 → [`device/uboot/spi/v2/README.md`](device/uboot/spi/v2/README.md#串口打断-u-boot调试--强行指定启动介质)。

---

## 刷写与恢复

### 刷写前

1. 工具：双公头 USB 数据线、`RKDevTool`（v3.18+）、`Rockchip_DriverAssitant_v5.12`。
2. **备份**：`dd if=/dev/mtd0` 备份现有 SPI（WSON-8、1.8V，勿用 3.3V 夹具）；保留可启动 eMMC 系统或 MaskROM 恢复手段。
3. 校验 `sha256sum -c sha256sums`；用靠近网口的 **USB OTG 口**；刷写与首启期间勿断电。

### 写入 SPI

RKDevTool 识别到 Maskrom 后，把 `SPI.img`（32 MiB）从地址 `0x0` 写入 **System** 行。首次冷启接 TTL 判读：期望 `Trying to boot from SPI` → hash OK（无 `set_freq`）→ `Trying to boot from SPI` 之后进入 proper → `SPI-BOOT scan ...`。若仍报 `set_freq=1000000Hz fail`，说明刷的不是 r1 / 真机等价版，请核对 SHA。

### 动态掩码故障恢复

若按 Reset 无法进 Maskrom：拆机短接 SPI 脚 **4/6（GND-CLK，首选）** 或 **1/4（CS#-GND）** 强进 Maskrom，写回原厂 SPI 备份。WSON-8 封装不可按 SOIC-8 图夹接。

---

## 独立构建与发布

`.github/workflows/spi-release.yml`（workflow 名 `g68-spi-standalone`）单独构建、单独发布 Release，**不依赖** hybrid / full 全量固件：
- `preflight`（引用/语法自检）→ `growtest`（loop device 真跑 `sfdisk -N`/回读/sysfs/e2fsck/resize2fs）
  → `uboot`（U-Boot + SPI.img） / `luci`（内核 Image + 官方 ipk rootfs + sys-luci.itb）
  → `pack-luci`（合并 32 MiB `SPI-full-luci.img`；满足条件时发 Release）。
- **发布标签按 `device/spi-luci/VERSION` 生成**：`spi-luci-v<version>`（同日重跑自动 `-r1/-r2`），
  附 `SPI-full-luci.img` / `sys-luci.itb` / `sha256sums`。
- 完整执行产物级守卫：MaskROM 符号链、按键链/引导链不退化、DTS 节点与 `spl-boot-order=仅 SPI` 断言、
  `SF_DEFAULT_SPEED=24000000`、`SPI_FLASH_WINBOND=y`、冷启链自检、`verify-luci.py` 锚点守卫。
- **手动触发**：Actions → `g68-spi-standalone` → Run workflow
  - `publish`（默认 `true`）：成功后发布上面的 `spi-luci-v<version>` Release。
  - `publish=false`：只构建上传 Actions 产物，不发 Release。
  - `upstream_commit`：可固定 iStoreOS 上游 40 位 commit；留空取 `upstream.lock`。
- 推送 SPI 相关路径 (`device/uboot/spi/**`、`device/spi-luci/**`、`device/spi-common/**`) 会自动构建存档，
  **不发布** Release；正式发布用 `workflow_dispatch` + `publish=true`。
- 轻量门禁 `growtest.yml`（push 即跑，约 1 分钟）单独验证 `grow` 真盘路径，避免 50 分钟构建白跑。

---

## 本地编译 SPI.img

发布由 CI 完成，日常刷机无需编译。

> **完整本地编译指南（含 U-Boot + 内核 + 应急系统 + 合并整片）**：
> [`docs/LOCAL-BUILD.md`](docs/LOCAL-BUILD.md) —— 一键脚本 `bash scripts/local-build.sh all`，
> 或按阶段 `preflight / fetch / feeds / uboot / kernel / luci / pack` 单独跑，
> 命令与 CI 的 `spi-release.yml` 一一对应。
> **只改 LuCI 页面 / `g68-install` / rootfs 配置**（不用编内核、不用 40 GB build_dir）：
> `bash scripts/local-build.sh luci-from-itb <上一版 sys-luci.itb>` —— 内核与 dtb 直接从上一版
> ITB 里抽（`fit-extract.py`），几十秒出包，见文档 §3b。下面这段是最早的"只编 SPI.img"简版。

只编 `SPI.img`（Ubuntu 22.04，≥60 GB 磁盘）：

```sh
# 1. 依赖
sudo apt-get install -y build-essential clang flex bison g++ gawk gcc-multilib g++-multilib \
  gettext git libelf-dev libncurses-dev libssl-dev python3 rsync swig unzip zlib1g-dev file wget \
  curl ca-certificates ccache time python3-pyelftools python3-setuptools python3-dev \
  libgnutls28-dev device-tree-compiler bc bzip2 patch perl cpio xsltproc \
  gcc-aarch64-linux-gnu

# 2. 克隆并应用设备层
git clone https://github.com/duxingkei33/nsy-bdy-g68-g18-spi.git && cd nsy-bdy-g68-g18-spi
git clone --depth 1 -b istoreos-24.10 https://github.com/istoreos/istoreos.git
sh scripts/apply-device.sh istoreos
sh scripts/selftest.sh istoreos

# 3. feeds 与 U-Boot 工具链 / 交叉编译器（等价 CI 的"只编译 U-Boot"步骤）
cd istoreos
./scripts/feeds update -a && sh ../scripts/feed-pin.sh . ../configs/feeds.lock
./scripts/feeds install -a
cp ../configs/g68-hybrid.config .config && make defconfig
make -j"$(nproc)" tools/install && make -j"$(nproc)" toolchain/install
make -j"$(nproc)" package/boot/uboot-rockchip/compile V=s
cd ..

# 4. 守卫 + 构建 SPI.img
sh scripts/verify-maskrom.sh istoreos --built
sh scripts/verify-uboot.sh istoreos --built
bash device/uboot/spi/v2/test-bootcmd.sh
python3 device/uboot/spi/v2/test-config.py
bash device/uboot/spi/v2/build-from-ci.sh istoreos spi-v2-build
cp spi-v2-build/SPI-v2-CANDIDATE.img SPI.img
sha256sum SPI.img
```

产物：`SPI.img`（32 MiB，从 `0x0` 写 System 行）。`build-candidate.sh` 需要已审计 Full 提交的干净检出、完整未编译的 U-Boot 2024.10 源码、以及**当前板型已验证**的 RK3568 DDR/TPL 与 AArch64 BL31 ELF（不要用其他板子的 blob 或 RKDevTool 临时 Loader 代替）。脚本会在新的输出路径复制构建，并断言 24MHz、Winbond ID 表、`jedec,spi-nor`、SPI-only boot-order 等；任一步守卫报错都不要刷机。

> 守卫自检（不写盘、不联网）：`bash scripts/verify-uboot.sh --repo`、`bash scripts/verify-spi-image.sh <SPI.img>`。

---

## 完整固件（兼容说明）

本仓库由 `iStoreOS-G68-Full` 的 SPI 开发线独立而来，仍保留完整 iStoreOS 固件的构建与发布流程（`g68-hybrid-*` Release），作为固件产物附带的兼容渠道，**不是本仓库主线**。完整固件特点：官方应用生态全保留、RTL8367S / swconfig（4 LAN + 1 WAN，真机验证）、复位键按时长分流（短按重启 / 长按 5s 恢复出厂）、`poweroff` 真断电、核心守卫。Reset → Maskrom 的支持取决于引导版本，Full 12.16-r1 曾报告冷启 Reset 无法进 Maskrom，不能把 eMMC 镜像当成救援引导的保证。

刷写完整固件（在线升级）：`LuCI → 系统 → 备份/升级 → 上传 .img.gz（先解压成 .img）→ 勾选「保留配置」→ 执行`。首次写盘 / 无法启动时用 RKDevTool 写入 **EMMC**，先确认上传 Loader 前已识别为 Maskrom，不识别就不要继续。

---

## 常见问题

| 现象 | 处理 |
| --- | --- |
| 刷 SPI 后报 `set_freq=1000000Hz fail` / `SPI probe failed` | 刷的不是 r1 / 真机等价版（仍是旧 1MHz SPL）；核对 SHA 为 `6a62c4b3...` 或 `bb80943b...`，重刷 |
| 冷启打印 `Trying to boot from MMC1` | SPL 未从 SPI FIT 加载 proper（dtsi/守卫被改退）；检查 spl-boot-order 是否仍为 `/spi@fe300000/flash@0` |
| U 盘/ eMMC 都不启动 | 看 TTL 是否有 `SPI-BOOT scan`；无则说明 SPL 未成功加载 proper；先备份 SPI，再重刷 r1 |
| RKDevTool 找不到设备 | 查驱动、USB 数据线、OTG 口、长按时序；或短接 SPI 4/6（首选）/ 1/4 强进 Maskrom |
| 刷第三方 SPI 后进不了 Maskrom | 拆机短接 SPI 脚 4/6（GND-CLK）或 1/4（CS#-GND），写回原厂备份 |
| 能否把固件写 NVMe / 拆 eMMC 用 NVMe | 可走 SPI 方案（刷 `SPI.img` + 固件写 NVMe），SPI 冷启已验证不依赖 eMMC；纯 NVMe 场景仍需真机验收 |
| NVMe 上飞牛能引导吗 | 镜像已具备飞牛 bootflow + 兜底能力，不锁内核版本（跟随 `vmlinuz` 符号链接）；尚未真机验证 |
| NVMe 冷启偶尔进不去 | 内置最多 3 轮有限重扫（失败 sleep 1/2s + `pci enum` + `nvme scan`），第 3 轮仍失败进飞牛兜底；串口见 `SPI-BOOT scan N nvme` / `SPI-FB NVMe fnOS fallback` |
| 飞牛升级内核后要改 SPI 吗 | 不用；方案 B 下 `vmlinuz` 符号链接由 U-Boot ext4 驱动自动跟随，仍可用 `fnEnv.txt` 覆盖 `kernelfile` |
| 想强行让板子从某个介质 / 从 SPI 应急系统启动 | 串口在 `Hit any key to stop autoboot:  2` 这 2 秒里按任意键打断 → `bootflow scan -lbG nvme`（或 `usb` / `mmc0`）；只启 SPI 应急系统：`sf probe; sf read 0x10000000 0x200000 0x1000000; bootm 0x10000000`。详见[串口打断 U-Boot](#串口打断-u-boot调试--强行指定启动介质) |
| 2 秒窗口抢不到 | 串口工具连发回车，或 Linux 下 `while :; do printf '\r'; sleep 0.1; done > /dev/ttyUSB0` 运行后上电；或直接拔掉不想启动的盘。`bootdelay` 想改长得重编 U-Boot（没有 `saveenv`，`setenv` 不持久） |

---

## 进阶文档

- [docs/TODO-ci-reuse.md](docs/TODO-ci-reuse.md) —— **TODO / 优化评估**：CI「基线产物复用」（U-Boot / 内核不再每轮重编，改 rootfs 1 分钟出包）的可行性与分阶段清单。
- [docs/LOCAL-BUILD.md](docs/LOCAL-BUILD.md) —— **本地编译指南**：这套系统在编什么、机器要求、一键脚本 `scripts/local-build.sh`、逐步命令（= CI）、时间预期、常见坑。
- [docs/SPI-BOOT-NOTES.md](docs/SPI-BOOT-NOTES.md) —— SPI 冷启方案推理、求证、踩坑记录与真机验证状态。
- [device/uboot/spi/v2/README.md](device/uboot/spi/v2/README.md) —— v2 候选的技术说明、行为定义与硬件验收要点。
- [device/uboot/spi/SCHEME-B.md](device/uboot/spi/SCHEME-B.md) —— SPI 引导目标形态、约束与回退方案。
- [docs/TECHNICAL_NOTES.md](docs/TECHNICAL_NOTES.md) —— 复位键 / 电源灯 / 关机补丁的依赖链与实现。

---

## 致谢

[iStoreOS](https://github.com/istoreos/istoreos)（系统基座）· [immortalwrt](https://github.com/immortalwrt/immortalwrt)（设备层参考）· 所有上游包维护者。

> 本项目仅做设备层移植与 CI 编排，固件内容遵循各上游组件许可证。
