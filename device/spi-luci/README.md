# device/spi-luci —— SPI 应急系统（OpenWrt + LuCI）

SPI flash `0x200000` 处的**兜底救援系统**：冷启时 U-Boot 扫不到任何可引导的盘
（usb → mmc0 → nvme → dhcp 全失败）才会落到它。**不动 U-Boot、不动 SPI 分区表**，
就是一个 FIT（kernel `Image.gz` + dtb + rootfs cpio.gz）。

用的是 **OpenWrt 24.10.1 官方 aarch64 ipk 拼出来的最小 rootfs**（不编 OpenWrt），所以自带：

- **LuCI** `http://<板子IP>/`（账号 **root**，**密码为空** → 密码栏留空直接登录；要设口令：构建期 `G68_ROOT_PASS=xxx`）
- 侧栏 **「系统安装」**：把本应急系统装到 U 盘 / NVMe / eMMC，或把现成 `.img/.img.gz` 整盘写入
- 侧栏 **「命令行」** + `:8081` 的 ttyd（`/bin/login`）
- uci / ubus / procd / netifd / uhttpd 全在

## 真机状态（2026-12-29）

| 项 | 状态 |
|---|---|
| RKDevTool 强制按地址把 `SPI-full-luci-v0.6-g68-32MiB.img`（解压后 32 MiB）写到 SPI NOR `0x0` | ✅ **真机验证** |
| 冷启自动循环扫描 usb → mmc0 → nvme → dhcp；**一个外部盘都没找到 → 从 SPI `0x200000` 的应急系统启动** | ✅ **真机验证** |
| 起来后 LuCI 后台能登录（`root` / 口令为空 → 直接登录）、DHCP 自动拿 IP | ✅ **真机验证**（v0.6 当时是 `g68rescue`；v0.6.2 起改空口令） |
| 「写入现成系统镜像」→ **http 拉 `.img.gz`** 整盘写 U 盘 `/dev/sda` → 重启从该 U 盘启动 | ✅ **真机验证（100%，新系统能正常起来）** |
| 「写入现成系统镜像」→ **NVMe 目标盘** `/dev/nvme0n1`（整盘刷写） | ✅ **真机验证（v0.6.7，2026-12-29）** |
| 镜像写完 → **自动**把最后一个分区扩到最大（MBR + ext4，`sfdisk -N` → 回读 sysfs → `e2fsck -f -p` → `resize2fs`） | ✅ **真机验证（v0.6.7，2026-12-29：nvme0n1p3 2048 → 243110 MiB，用时 3 分 18 秒）** |
| 「写入现成系统镜像」→ **U 盘本地文件**（页面下拉里选，先拷 `/tmp` 再写盘） | ⚠ 真机只确认 http 路径可用；v0.6.3 修了「点开页面就卡死/扫不到 U 盘」，本地文件写盘本身仍待真机复测 |
| 镜像写完 → **自动**把最后一个分区扩到最大（v0.6.7） | ⚠ **v0.6.9 已取消此行为**（真机反馈强制扩最大有问题）→ 改为指定大小调整 |
| **指定 OVN 大小 + 网页新建/删除分区 + 新建默认格式化 ext4（-I 4096）**（v0.6.9） | ✅ 真机 0.6.9 已点；但撞到「内核分区表还是旧的」→ p3 看不见，**v0.6.10 修** |
| **dd 完镜像让内核重读分区表**（`reread_pt` / `pt_sync` / `g68-install reread`，v0.6.10） | ⚠ 真机 0.6.10 反馈两个 bug（分区全 0 MiB / 重新扫描 0 块磁盘）→ **v0.6.11 修** |
| **v0.6.11：sfdisk dump 空格解析 + `list` 只读 + 非破坏重读（`blockdev --rereadpt`）+ 失败照实报** | ✅ 104 项 CLI + 106 项 JS 通过，待真机复测 |
| **v0.6.12：新建分区实时心跳 + 默认填最大可建 + `-E lazy_itable_init=1`（大分区格式化不再像死机）** | ✅ 110 项 CLI + 117 项 JS 通过，待真机复测 |
| **v0.6.13：进度条斜纹动画 + 心跳秒数 + inode 下拉（选到出说明）+ 醒目黄条 + 重启按钮固定页面底部** | ✅ 115 项 CLI + 148 项 JS 通过，待真机复测 |
| **v0.6.14：分区 2 GiB 但 overlay 只有几 MB → 黄条提示 + 一键 `resizefs`（e2fsck+resize2fs，不动分区表）** | ✅ 128 项 CLI + 157 项 JS 通过，待真机复测 |
| **v0.6.15：`fs_short` 检测扩到**每个**分区 + `resizefs <盘> [分区号]`（非最后分区也能一键扩）** | ✅ 143 项 CLI + 169 项 JS 通过，待真机复测 |
| **v0.6.16（B1）：MBR 主分区槽位提示（`mbr_slots_left`/`mbr_full`）+ 满了给「把最后分区扩到最大」一键按钮** | ✅ 160 项 CLI + 187 项 JS 通过，待真机复测 |

### 2026-12-31 v0.6.16（B1）：MBR 4 个主分区已满 → 页面说清「剩下 237 GiB 建不了新分区」+ 一键把最后分区扩到最大

**真机场景**：immortalwrt 整盘镜像自带 p1/p2/p3（3 个主分区），在应急系统页面又新建了 p4（Docker，**没占满**）→
MBR（dos）的 4 个主分区槽位已满，盘尾还有 ~235 GiB。这不是 bug 是 MBR 规则，但以前**页面事先一点提示都没有**，
点「新建分区」才弹 `FAIL: 这是 MBR（dos）分区表且已有 4 个主分区`，那 235 GiB 就废了。

**原则（用户明确要求）**：**不许硬编码** —— 表类型、已用主分区数、剩余槽位、能扩到多大，全部从读出来的分区表算
（`space` 读 `sfdisk --dump` 的 `label:` + 编号 1..4 的分区个数；`last_max_mb` 按盘尾未分配算），不写死盘名/分区号/容量。

- 后端 `space` 新增：`mbr_slots_left`（dos 表 = 4 − 已用主分区数，GPT = `-1` 表示不受限）、`mbr_full`（dos 且槽位用满）。
- `partadd` 被 MBR 槽位拦住时，日志多给一条出路：`grow <盘> <盘尾能扩到的 MiB>`（数据保留）。
- 页面（全动态判断）：
  - **槽位用满** → 分区区顶部黄条「⚠ MBR 分区表 4 个主分区已满，剩下 X GiB 建不了新分区」+ 按钮
    **「把最后分区 /dev/nvme0n1p4 扩到 N MiB（数据保留）」**（复用现成 `grow`：`sfdisk -N` → `e2fsck -f -p` → `resize2fs`）；
    满了以后不再显示「新建分区并格式化 ext4」（避免点了必然失败）。最后分区在用/non-ext/stale 时照出黄条但不给按钮并写明原因。
  - **还剩 1 个槽位（第 4 个）** → 提前警告「再新建一个之后就不能再建了，要么一次建到最大，要么留着了扩最后分区」。
  - 头部多一行「MBR 主分区槽位已用 N/4」；GPT 盘完全不显示这些（GPT 没 4 分区限制）。
- **B2（扩展分区 + 逻辑分区）未做**：4 个主分区已满的 MBR 盘仍只能走「扩进最后分区」；
  要做「p5/p6 两个独立分区」得删掉 p4 用它的槽位建扩展分区，那条路需要 sfdisk 真盘验证（CI loop）。

### 2026-12-30 v0.6.15：`fs_short` 检测从「最后分区」扩到**每个**分区

v0.6.14 的黄条**没有硬编码**设备名/分区号（盘名=页面选的盘、分区号=`sfdisk` 读出来的表、
fs 大小=ext4 超级块），但只扫**最后分区** → 短的是 `p1`/`p2` 就完全看不到，属于盲区。

- `space` 的 `parts[]` 每项新增 `fs_mb` / `fs_short`；顶层新增 `fs_short_n` / `fs_short_parts`（如 `[2]`）。
- `resizefs <盘名> [分区号] [--bg]`：不写分区号仍是最后分区（老用法不变）；分区号不存在/非数字都在动盘前拦住。
- 页面：黄条列出**所有**异常分区；非最后分区的「扩到分区大小（X → Y MiB）」按钮在分区列表**自己那一行**；
  最后分区仍用原来那个大按钮；调用显式带分区号。

### 2026-12-30 v0.6.14：分区 2 GiB、进正式系统 overlay 却只有几 MB

真机：用应急系统装完 immortalwrt 整盘镜像，最后分区在应急系统里是 2 GiB，**进正式系统 `df /overlay` 只有几 MB**；
回应急系统手动 `mkfs.ext4` 一次、重启才正常。

**根因**：镜像里 `rootfs_data` 的**文件系统本身**只有几 MB（分区大小 ≠ 文件系统大小）。
OpenWrt 首启只在「没有 / 不认识的 rootfs_data」时才自己格式化，遇到「合法但很小」的 ext4 就直接挂成 overlay。

- 后端新增 `ext4_fs_mb`（读 ext4 超级块：偏移 1028 块数 / 1048 块大小，busybox `hexdump`；rootfs 里没有 dumpe2fs）；
  `space` 多报 `last_fs_mb` 与 `fs_short`（文件系统比分区小 8 MiB 以上）。
- 新命令 `g68-install resizefs <盘>`：`e2fsck -f -p` → `resize2fs`，**只动文件系统、不动分区表、数据保留**；
  在用就拒、已满 noop、非 ext（squashfs）明确拒绝并提示走「新建分区」。
- 页面：`fs_short` 时黄条 + 按钮「把 ext4 扩到分区大小（4 → 2048 MiB）」。

### 进应急系统的最省事办法（零编译）：U 盘根目录放 `boot.scr`

`device/spi-luci/boot-usb/` 里给了 `g68-emergency.cmd` 和打好的 `boot.scr`（Release 资产里也有）。
**插上这个 U 盘再上电**，U-Boot 的 bootcmd 第一步 `bootflow scan -lbG usb` 就会找到它并 `source`，
直接进 SPI 应急系统；拔掉 U 盘照常启动。原理：`CONFIG_BOOTMETH_SCRIPT=y`，bootflow 认 U 盘根目录的
`boot.scr` / `boot.scr.uimg`（**不认空 txt**，要认就得改 bootcmd → 重编 U-Boot）。U 盘要有分区表 + FAT/ext4。

```sh
mkimage -A arm64 -O linux -T script -C none -n g68rescue -d g68-emergency.cmd boot.scr
```

### U-Boot 里原生刷 SPI（不用 RKDevTool / 不用 MaskROM）

这个 U-Boot 产物里 `sf read/write/erase/update`、`fatload`/`ext4load`、`cmp.b`、`usb start` **都在**
（`mtd` 命令没有，所以用 `sf`）。串口打断 autoboot 后在 `=>` 里：

```sh
usb start
fatload usb 0:1 0x10000000 SPI-full-luci-v0.6.15-g68-32MiB.img   # 必须是未压缩的 32 MiB img（汇总包 images/ 里）
sf probe
sf update 0x10000000 0x0 0x2000000                              # 擦+写（相同扇区会跳过）
sf read 0x12000000 0x0 0x2000000
cmp.b 0x10000000 0x12000000 0x2000000                           # 必须 "Total of 33554432 bytes were the same"
reset
```

只换应急系统就写 `0x200000` 那一段：`fatload … sys-luci-…-g68.itb` → `sf update 0x10000000 0x200000 0xc774dd`。
自动版：U 盘放 `g68-flash-spi.img`（整片 img）+ 把 `g68-flash-spi.scr` 改名成 `boot.scr` → 插上上电即刷。
完整说明（含 `sf update` 不自带校验、`.img.gz` 不能直接刷、断电走 MaskROM 等）见
[`docs/UBOOT-FLASH-SPI.md`](../../../docs/UBOOT-FLASH-SPI.md)。

### 2026-12-30 v0.6.13：点完新建分区没反馈 + inode 不知道填多少 + 重启按钮不见了

真机现场（v0.6.12，50000 MiB / 卷标 docker / `-I 4096`）：点完「新建分区并格式化」
页面没有任何实时变化，「感觉死机了还是已经完成了不知道」；等很久网页自己刷新才发现好了。
另外 `inode_size（-I）` 只有一个数字框、不知道该填多少；「重启进入新系统」按钮也不见了。

- **进度条会动**：后台在跑时填充条加 `class="g68fill"`（45° 斜纹 + 0.9s 循环动画，
  `@keyframes g68stripes` 由页面注入）；状态行解析心跳 → `⏳ 已跑 16 秒（该盘已写 12,288 MiB ≈ 12.0 GiB）`，
  并写明步骤链 `1/3 sfdisk 建分区 → 2/3 mke2fs 格式化 → 3/3 收尾`。
- **inode_size 可选 + 可编辑 + 提示**：下拉 `256（默认/普通数据盘推荐）/512/1024/2048/4096（Docker/overlay2 推荐）/
  128（⚠ 不推荐）/自定义…`，右边数字框照样能手打、两边互相回填；提示里还实时算
  `约 N 个 inode，inode 表约 M MiB（分区的 1.6%）`（后端 `-i = -I×64`，所以 inode 表恒为分区的 1/64，
  `-I` 的真实代价是 inode 个数：4096 只有 256 的 1/16）。
- **醒目黄条**：那一栏换成 LuCI `alert-message warning`，写全流程、默认值、`-I` 推荐值、
  「立即格式化，新分区数据不可恢复」、MBR 最多 4 个主分区（GPT 无此限制）。
- **重启按钮固定到页面底部**「第 3 步 · 收尾」：忙时按钮在但禁用并写原因，空闲即可点；
  **不再要求「上次 exit=0」才出现**（以前失败一次按钮就永远消失了）。
- 后端 `partadd` 在动盘前校验 `-I` 必须是 128~4096 的 2 的幂（否则先建分区再格式化失败 = 裸分区）。

### 2026-12-30 v0.6.12：点「新建分区并格式化」后看着像死机（50 GiB / 卷标 docker）

真机现场（v0.6.11）：点完只有一行「已开始新建分区：50000 MiB ext4（-I 4096，卷标 docker）」，
日志一动不动 → 不知道是死机、在跑、还是跑完了；另外那块表单没写「最大能填多少」。

- **为什么真会很久**：`mke2fs` 不加 `-E lazy_itable_init=1` 会把**整张 inode 表写零** ——
  50 GiB + `-I 4096` = 约 **13 GB** 写入，NVMe 也得好几分钟；期间 mke2fs 几乎不输出。
- **修法**：mke2fs 加 `-E lazy_itable_init=1,lazy_journal_init=1`（只写元数据 + journal，几秒~几十秒）；
  新增 `beat_run`：mke2fs / e2fsck / resize2fs 跑的时候**每 2 秒**往日志写一行
  `⏳ … 已跑 N 秒（该盘已写 X MiB）—— 仍在进行，别断电`；`status` 的 log_tail 25 → 40 行；
  前端「剩余空间新建分区」写明 **最大可建 N MiB**，大小输入框**默认填最大值**；
  新建/删除分区期间显示蓝色横幅「⏳ 正在新建分区并格式化…日志每 3 秒自动刷新…不需要你刷新页面」，
  并且**不显示重启按钮 / 拒绝重启**。

### 2026-12-30 v0.6.11：`所有分区 0 MiB` + `重新扫描 → 0 块磁盘`（都是 v0.6.10 引的）

真机现场：进页面 NVMe 分区全是 `0 MiB`（带 stale 黄条、不能扩容）；烧完镜像点「重新扫描磁盘」
→「已重新扫描：**0 块磁盘**」。

**根因**：`parts_lines_disk` 的 awk 在 sfdisk 2.40 的**右对齐**输出上必然失败 ——
`/dev/nvme0n1p1 : start=        65536, size=       32768, …`，`sub(/.*start=/,"")` 之后
第一个字符是空格，`sub(/[^0-9].*/,"")` 把整行吃空 → 所有分区 `start=0 size=0`。
所以 `pt_sync` 永远「不一致」→ ① `space` 按磁盘表列 → 全 0 MiB + `stale`；
② `list` 里每块盘都被重读（无超时、含 U 盘写表兜底）→ 打爆前端 8 秒超时 → `catch` 成 `[]`
→ 页面说「0 块磁盘」。

**修法**：解析先吃空格；`pl_sane` 拦 0 尺寸表（退 sysfs，绝不显 0 MiB）；`list` 纯只读并把
`stale`/`node` 交给页面；`reread_pt` 默认只读（`blockdev --rereadpt`，rootfs 新增 `blockdev` 包）
→`sfdisk --reapply`，写盘兜底必须 `--write`；`reread all` 只碰不一致的盘、每盘 5 秒超时并报
`need/reread/stale`；前端 `list` 失败不再说「0 块磁盘」，超时 8→12 秒（`reread all` 8→20 秒）；
`diag` 直接打印「内核表 vs 磁盘表」和 `sfdisk --dump` 原文。

### 2026-12-29 v0.6.10：dd 完整盘镜像后让内核重读分区表（页面只看得到旧分区）

真机反馈（v0.6.9，刷完 immortalwrt squashfs 整盘镜像）：

```
# 磁盘上的新表（fdisk 读盘）
/dev/nvme0n1p1 * 65536    98303   32768   16M   83 Linux
/dev/nvme0n1p2   131072 2179071 2048000 1000M   83 Linux
/dev/nvme0n1p3  2228224 6422527 4194304  2G    83 Linux

# 内核里的旧表（lsblk 读 sysfs）—— 页面显示的也是这个
nvme0n1  238.5G
├─nvme0n1p1 511M
└─nvme0n1p2 2.9G          ← p3 连 /dev/nvme0n1p3 都没有
```

- **根因**：`dd` 只改磁盘字节，内核分区表不会自己更新；rootfs 里没有 `blockdev`/`partx`，
  v0.6.9 的 `image` 流程写完盘没让内核重读 → `space`/`list` 都读到旧表，p3 不存在，
  扩容 / 新建 / 删除分区全都没法做。
- **修法**：`reread_pt`（`blockdev --rereadpt` → `sfdisk --reapply` → `sfdisk --dump` 原样写回）、
  `parts_lines_disk`（`sfdisk --dump` 读磁盘，按 `sector-size:` 换算 512B 扇区）、
  `pt_sync`（比对内核表 vs 磁盘表，不一致就重读再比）；
  `image` 写完必调；`list/space/grow/partadd/partdel` 开头都 `pt_sync`，**旧表直接拒绝**；
  `space` 增加 `stale` 字段（`stale=true` → 按磁盘表列出分区、`growable=false`）；
  新增 `g68-install reread <盘|all>`。
- **前端**：「重新扫描磁盘」= `reread all` → `list`；`stale` 时黄条「⚠ 内核里的分区表还是旧的」
  并隐藏调整/新建/删除入口；`status` 轮询超时 8→15 秒，成功即清掉「进度查询失败」提示。
- **0.6.9 现场临时解法**：`sfdisk --dump /dev/nvme0n1 > /tmp/pt && sfdisk --force /dev/nvme0n1 < /tmp/pt`
  （表原样写回触发内核重读，分区内容不动）。

### 2026-12-29 v0.6.9：取消「自动扩到最大」→ 指定 OVN 大小 + 网页新建/删除分区（默认格式化 ext4，支持 -I 4096）

- 真机反馈：**强行把最后分区（OVN/rootfs_data）扩到最大有问题**。改为：
  - 写镜像完**不再自动 grow**，只显示剩余未分配空间 + 分区表；
  - 用户**指定 OVN 大小**：`g68-install grow <盘> <MiB>`（必须给大小；只扩不缩；超 `last_max_mb` 拒绝）；
  - 网页**新建分区**：`g68-install partadd <盘> <MiB> [--inode N] [--label L]` — `sfdisk --append`（1MiB 对齐）
    → 回读 sysfs → `mke2fs -t ext4 -I <inode> -i <ratio> -L <label> -F`（**默认立即格式化 ext4**）；
    `-I` 默认 **4096**（Docker/overlay 推荐，可改 128~4096）；
  - 网页**删除分区**：`g68-install partdel <盘> <num>` — 在用（挂载/swap）拒绝；空间回收为未分配；
  - `space` JSON 增加 `last_max_mb` 和每个分区 `in_use`；在用分区在页面标「不能删」；
  - 保留 v0.6.8 保护：grow 进行中提示「请勿重启、不要断电」+ 隐藏/拒绝重启按钮。
- 测试：`test-g68-grow.sh` 72 项、`test-install-js.js` 85 项、`test-g68-grow-ci.sh`（loop 真盘含 GPT）
  覆盖指定大小 grow / partadd(-I 4096) / partdel；`verify-luci.py` 增 mke2fs 与 partadd/partdel 锚点。

### 2026-12-29 v0.6.8：扩容期间醒目提示 + 绝不强行/误点重启

- 真机（v0.6.7）反馈：NVMe 刷机 + 自动扩容都跑通了，**但扩容要 3 分多钟（243 GiB）**，
  页面当时没有醒目提示，差点没等完就点了重启。
- `install.js`：写镜像完成后**先**挂 `growPending` 再异步探空余（堵住那几百毫秒的「重启按钮空窗」）；
  扩容期间顶部黄条大字「⏳ 正在扩容文件系统（e2fsck + resize2fs）——请勿重启、不要断电」，
  进度行也追加「正在扩容，请勿重启」；**扩容期间绝不渲染重启按钮**，成功后才出现
  「重启进入新系统（扩容已完成）」。
- `handleReboot` 加护栏：后台在跑 / `growPending` / 上次扩容失败时直接拒绝（「后台任务还在跑（扩容中），现在不能重启」）；
  确认弹窗写明「重启不会自动发生，只有点确认重启才会」。
- `g68-install`：`spawn_bg` 把动作写 `/tmp/g68-install.op`，`status` JSON 多一个 `op` 字段
  （页面刷新后也能认出扩容在跑）；`grow` 日志首尾加「请勿重启、不要断电」和「扩容完成，现在可以安全重启」。
- 测试：`test-install-js.js` 66 → **72** 项；`verify-luci.py` 增 `growPending` / `请勿重启` / `扩容已完成` / `OPF` 守卫。

### 2026-12-27 v0.6.7：镜像写完**自动**把最后一个分区扩到最大（只扩最后分区）

- 真机（v0.6.6）：页面整盘 dd 完镜像后，最后分区（rootfs_data）只有 2 GiB，盘尾 235 GiB 空着；
  而且 rescue 里**没有 `resize2fs`**（`e2fsprogs` 包里只有 e2fsck 和建文件系统那两个）→ 只能自己折腾。
- 后端新增 `g68-install space <盘>`（只读 sysfs，报空余/最后分区/是否可扩/是否在用）与
  `g68-install grow <盘> [--bg]`：`sfdisk -N <最后分区>` 传 `size=+` → **回读 sysfs 校验** →
  `e2fsck -p` → `resize2fs`。
- 四条加固：① 判据只有「sysfs 里分区尺寸 == 期望值」（sfdisk 整表重读失败也返回 0 → 假成功）；
  ② 分区在用（挂载/swap）就拒绝、**不主动 umount** 别人的分区；③ 已在盘尾 → 幂等 noop；
  ④ GPT 盘尾保留按逻辑块大小算（512B→33 / 4K→5）。
- 页面：开页面就把每块盘探一遍；**写镜像成功后自动扩一次**（用户要求「搞了镜像就扩开」）；
  也可手动点「把 N GiB 全部并入 /dev/xpN」；在用 / f2fs → 按钮不出现并写明原因；
  「进度 / 日志」上方写了写盘耗时提示。
- **只扩最后一个分区**：Docker 之类的新分区不进这里，用户需要就进系统后在磁盘管理里自己划。
- rootfs：`luci-rootfs.py` 的 SEEDS 加 `resize2fs`（OpenWrt 单独的包）。
- **CI 里 loop 设备真跑**（job `growtest`，4 GiB MBR + 3 GiB GPT）：真 `sfdisk -N` 写表 → 回读
  `/sys/class/block/*/size` → `e2fsck` → `resize2fs` → `dumpe2fs` 比对；挂载着跑必须 rc=2。
  第一把就抓出一个真 bug：`part_bn`/`part_dev` 只认 `nvme*`/`mmcblk*`，`loop3` 被拼成 `loop32`
  → `blkid` 读不到 fs → `space` 永远 `growable=false`。已改成内核规则「盘名末尾是数字才加 p」。
- 测试：`test-g68-grow.sh` **43** 项 + `test-install-js.js` **66** 项 + 新增 CI job **`growtest`**
  （loop device 上真跑 sfdisk -N / 回读 / e2fsck / resize2fs，含「挂载时被拒」）；`verify-luci.py` 增 `check_v067`。

### 2026-12-27 v0.6.6：页面「没扫到镜像」的真凶 = 浏览器缓存了旧 install.js

- 真机 `diag` 证明后端 1 秒返回 4 个镜像，页面却仍显示"没扫到" → 页面跑的是**旧 JS**。
- 原因：`luci.js?v=` 的缓存键里只有 `{{ pkgs_update_time }}`（= `/usr/lib/opkg/status` mtime），
  我们的 rootfs 里没这个文件 → 恒为 `0`，cpio mtime 又是 1970 → **每版 URL 一模一样**，
  浏览器永远用第一次打开的那份 JS。
- 修：覆盖 `header.ut` 把 `-v@VERSION@-@BUILD@` 拼进 `?v=`（每版都会变）；
  `install.js` 自带 `VIEW_BUILD`，和 `/etc/g68-release` 的 `build=` 比对，不一致就红字提示
  「旧缓存，请 Ctrl+Shift+R」；`diag` 打印 `resource_version` + install.js 的 md5；
  `applyImages` 兼容旧后端的裸数组形状。

### 2026-12-27 v0.6.5：镜像地址栏（http 或本地全路径）+ 下拉框自动同步

- 「镜像 URL」改成 **「镜像地址」**：一格同时吃 `http://` 链接和本地全路径（`/mnt/0/xxx.img.gz`）。
- 下拉框选了镜像 → 自动填进地址栏；地址栏手打且正好在列表里 → 下拉框也跟着选中；
  只扫到 1 个、地址栏空着 → 直接填上。
- 地址栏失焦 → `g68-install probe <路径>` 核对（存在/多大、找不到会红字提示、http 链接只标注类型）。
- 「把镜像写到选中磁盘…」只读地址栏这一格；确认弹窗标出它是 `http 链接` 还是 `本地文件`。
- 测试 `test-install-js.js` **41** 项 + `test-g68-scan.sh` **33** 项全过。

### 2026-12-27 v0.6.4：抬头带版本 + 页面还是转圈（三个真 bug，已修）

真机反馈：切到「系统安装」还是转圈 `Loading view…`，而且 U 盘明明已经挂在 `/mnt/0` 里、gz 镜像就在那。

拆 v0.6.3 的 ITB 逐条核出来的三个原因（都是硬错，不是"扫得慢"）：

1. **`timeout` 命令在板子上不存在** —— rootfs 里 `bin/ sbin/ usr/bin/ usr/sbin/` 没有 `timeout`
   （busybox 1.36.1 没编它）。v0.6.3 写的 `timeout 5 mount …` 在板上就是裸 `mount`，
   那个"5 秒超时"是空操作；mount/blkid/find 卡进 D 状态 ⇒ `images` 永不返回 ⇒ 一直转圈。
2. **挂住的 rpcd 调用没人收** —— rpcd `file.exec` 默认等 120 秒，前端 `fs.exec` 无超时；
   挂住的 XHR 会占满浏览器每主机 6 条连接，之后连 CSS/JS/别的 rpcd 请求都排队 → 整页卡在
   `Loading view…`。
3. **量大小用 `wc -c < 镜像文件`** —— 那是把 1~2GB 整份读一遍，U 盘上几十秒；而且每开一次页面
   都无条件遍历 `/dev/sd*` 重新 mount（即使镜像已经挂在 `/mnt/0`），还会把 eMMC/NVMe 也挂上。

修法：
- `installer.sh` 里自带 `tmo_run`（到点只 kill **不 wait**；子进程 stdout 一律重定向到文件，
  免得卡住的孤儿进程攥着 rpcd 的 stdout 管道）→ mount 超时才是真的超时；`blkid` 也套 2s 超时；
- `images` 改成**两轮**：先扫**已经挂好**的根目录（`/mnt/0`、`/mnt/mediaN`）——0 挂载开销、秒回；
  一个都没扫到才只读挂 U 盘分区（只挂 `sd*`，不动 eMMC/NVMe），每个分区 5s 超时，超时算 `partial`；
  大小改用 `ls -ln`；新增 `--nomount` 与 `g68-install diag` 一键自检；
- 前端：**每次** rpcd 调用都套超时（`load` 8s / 扫描 20s / 进度 8s），进度轮询上一次没回来就跳过这一拍，
  页面上有诊断区（扫了哪些根目录、找到几个、哪个命令超时），标题带 `v0.6.4 · build xxxxxxx`；
- 串口 banner 抬头加版本号 + build（`device/spi-luci/VERSION` → `/etc/g68-release` 的 `version=`）；
- 回归测试 `test-g68-scan.sh` **29** 项（含"mount 睡 60s 也不拖死 images""已挂载目录有镜像时 0 次 mount"）
  + `test-install-js.js` **29** 项（含"rpcd 全卡住 8 秒内降级渲染""轮询不叠加"）全过；
  `verify-luci.py` 新增守卫：再出现 `timeout N` 调用、`wc -c < 镜像`、banner 缺版本、缺 `execT/pollBusy/diagBox`
  一律 REJECTED（拿 v0.6.3 的 ITB 实测被拦下来）。

### 2026-12-27 v0.6.3：页面卡死 = 扫盘阻塞 + rpcd 120 秒超时（已修）

- 现象：切到「系统安装」页就卡住，U 盘一直闪，等很久也列不出镜像。
- 原因：页面 `load()` 里 `await g68-install images`，而 `images` 会 mount 每个分区 +
  对整个 U 盘 `find -maxdepth 3`；`fs.exec` 不带超时，rpcd `file.exec` 默认 **120 秒**就把进程杀了
  → 页面空白两分钟、下拉框显示「没扫到本地镜像」。
- 现在：`load()` 不再碰 `images`（只取磁盘 + 进度，页面立刻出）；镜像扫描在后台做，
  **只扫挂载点根目录**（`-maxdepth 1`）+ **8 秒预算**，超时返回已扫到的（`partial:true`）；
  `mount` 也套 5 秒超时；结果有缓存，页面秒开先显示上次的；新增「重新扫描镜像」「深扫 3 层」按钮。
  回归测试 `test-g68-scan.sh`(20) + `test-install-js.js`(20) 全过，`verify-luci.py` 会拦回退。
  ⚠ 注意：这里说的"mount 套 5 秒超时"在 v0.6.3 是**假的**（板子没有 `timeout` 命令），v0.6.4 才真生效。

### 2026-12-26 真机验证记录（用户实测）
1. 取 Release 里的 `SPI-full-luci-v0.6-g68-32MiB.img.gz` → 解压得 32 MiB `.img`；
2. `RKDevTool.exe` **强制按地址**写 `0x0`（整片 32 MiB）→ 成功；
3. 不插任何可引导盘冷启：U-Boot 自动循环扫描各启动目标，全失败后**落到 SPI 里的应急系统** → 正常；
4. 板子自动 DHCP 拿到 IP，浏览器进 LuCI → 正常；
5. 页面「写入现成系统镜像」用 **http://** 载入 gz 固件写到 U 盘 → 写完能启动 → 正常；
   说明"仅 http 路径确认可用"，U 盘本地文件（拷 /tmp 再写）路径本次未验证。

### 待办（下一步要查的）

- [ ] 用真机复测「U 盘本地镜像 → 写盘」（v0.6.5 已支持地址栏填本地全路径，写盘逻辑未变，
  但**本地文件路径仍未真机跑通一次**）。
- [x] ~~真机 NVMe 实测~~ —— 2026-12-29 验证通过：NVMe 整盘刷写完自动扩容，
  `nvme0n1p3` 2048 MiB → **243110 MiB**（MBR、sfdisk 2.40、`e2fsck -f -p` + `resize2fs` 共 3 分 18 秒），
  完整日志见 [CHANGELOG.md](CHANGELOG.md) v0.6.8 条目。
- [ ] （可选，**默认不改**）`CONFIG_BOOTDELAY` 2 → 5，把串口打断窗口从 2 秒拉长到 5 秒。
  代价：每次冷启多等 3 秒。**没有 `saveenv`**（构建无 env 存储区），只能重编 U-Boot。
  打断用法见 [`device/uboot/spi/v2/README.md`](../uboot/spi/v2/README.md) 的「串口打断 U-Boot」。
- [ ] （可选）写盘字节级真进度条：板子 busybox `dd` 没有 `status=progress`，得采样
  `/sys/block/<盘>/stat` 第 7 列（sectors written）+ `/proc/<dd pid>/io` 的 `rchar`；
  本地镜像分母已知（`.gz` 尾 4 字节 ISIZE），http 来源拿不到分母只能显示已写 MiB + 速度。

## 怎么拼出来的

`luci-rootfs.py`：
1. 拉 `downloads.openwrt.org/releases/24.10.1` 的 4 个 Packages 索引
   （`targets/rockchip/armv8` + `packages/aarch64_cortex-a53/{base,luci,packages}`）
2. 从 seed 列表（base-files/busybox/procd/uci/rpcd/ubus/netifd/uhttpd + luci-base/luci-mod-*/luci-app-ttyd/ttyd +
   e2fsprogs/sfdisk/blkid/lsblk/fdisk + dnsmasq + uclient-fetch）递归解析 Depends
   （支持 `Provides:` 虚拟包名），忽略 kmod/libc 这类由内建内核提供的依赖
3. 解包进 rootfs，覆盖 `files/` 下的配置，设 root 口令，建 `/etc/rc.d/S*` 启动链接
4. 从官方 `armsr/armv8` rootfs 里取 musl 动态加载器 `/lib/ld-musl-aarch64.so.1` 与 `libgcc_s.so.1`
   （这俩不在任何 ipk 里，缺了所有动态程序 exec 都是 ENOENT）
5. `build-luci.sh` 打 `cpio.gz` + FIT；内核 `Image.gz` 与 dtb 来自 iStoreOS 编译产物

`verify-luci.py`（CI 守卫）检查：可执行位、`PT_INTERP` 加载器在 rootfs 内、`DT_NEEDED` 无悬空、
`dev/console` 是字符设备、端口锚点、`/etc/g68-fit.env` 偏移真指向内核/dtb、
**内核 Image 里含 `realtek,rtl8367s`（交换驱动内建，=y 不是 =m）**、dtb `/rtlgsw@0 cpu_port == 6`。

## `files/` 覆盖（相对上游 OpenWrt 的差异）

| 文件 | 作用 |
|---|---|
| `init` | initramfs 的 /init：挂 proc/sys/dev/tmpfs，然后 `exec /sbin/init`(procd) |
| `etc/init.d/rcS` | 官方包集合里没有 `/etc/init.d/rcS`，按同样语义自己实现（跑 `/etc/rc.d/S*`） |
| `etc/config/network` + `etc/uci-defaults/99-g68-network` | 自适应网口名写 `lan`，proto dhcp |
| `etc/config/uhttpd` | 只开 HTTP 80（没有 px5g，不做 https），显式给 `ubus_prefix /ubus` |
| `etc/config/ttyd` | `@lan` + 8081 + `/bin/login` |
| `etc/init.d/g68-fallback` | 所有网口都试 DHCP；**3~4 秒**探测无应答 → 第一个有载波的口配静态 `192.168.99.99/24` + 起 dnsmasq 只做 DHCP（`192.168.99.100-200`）→ 网线直连的电脑自动拿 IP；之后 2 分钟内每 5 秒复探，发现外部 DHCP 服务器就撤掉兜底 |
| `usr/sbin/g68-install` | 非交互安装 CLI：`list` / `images [--deep] [--cached] [--budget N]`（默认只扫挂载点根目录 + 8s 预算，超时返回已扫到的）/ `install <盘> [--bg]` / `image <url\|路径> <盘> [--bg]` / **`space <盘>`**（盘尾未分配空间，只读 sysfs）/ **`grow <盘> [--bg]`**（把最后一个分区扩到盘尾）/ `status` / `probe <路径>` / `diag` / `log` |
| `usr/share/luci/menu.d/*.json`、`rpcd/acl.d/*.json` | 侧栏一级菜单「系统安装」「命令行」+ rpcd 权限（`g68-install` exec、日志 read、`reboot`） |
| `www/luci-static/resources/view/g68/install.js` | LuCI 页面：扫盘 → 点选 → 确认擦除（默认光标在「返回」）→ 后台跑 `g68-install … --bg` → 每 3 秒轮询进度/日志；**本地镜像在页面渲染之后后台扫**（`--cached` 秒填 + 异步重扫，不带阻塞） |
| `www/luci-static/resources/view/g68/shell.js` | LuCI 页面：iframe 指向 `:8081` |

## 完整使用说明（上电 → 进后台 → 刷固件）

### 1. 上电

SPI 里的应急系统是**兜底**：冷启时 U-Boot 按 `usb → mmc0 → nvme → dhcp` 找可引导系统，
**一个都找不到**才会落进它（这时串口会打印）：

```
NSY G68-PLUS SPI rescue (OpenWrt + LuCI) v0.6.10  build xxxxxxx
   LuCI : http://<IP>/        (账号 root，密码为空 —— 密码栏留空直接登录)
   ttyd : http://<IP>:8081/
   UART2: 1500000 8-N-1
```

### 2. 接网线 —— 5 个网口任意一个都行

板载 RTL8367S 交换芯片（4 LAN + 1 WAN），**5 个口都插得**，插哪个都会自动获取 IP
（用户 2026-12-27 逐口实测）。`eth0`(SGMII) / `eth1`(RGMII) 两个 CPU 口都写成 `proto dhcp`。

### 3. 拿 IP：分两种情况

| 场景 | 板子怎么做 | 你怎么进后台 |
|---|---|---|
| 网线插**路由器 / 有 DHCP 的交换机** | 自动 DHCP（hostname **`g68rescue`**），约 1~3 秒拿到 | 看串口日志 `[g68] eth0: http://192.168.x.x/`；或在路由器设备列表里找 `g68rescue`；**地址是路由器分的，不固定** |
| 网线**直连电脑**（没有 DHCP 服务器） | 上电探测 3~4 秒没人应答 → 自己配 **`192.168.99.99/24`** + 起 dnsmasq 给电脑发地址（池 `192.168.99.100-200`，网关/DNS 都指 .99） | 电脑网卡设成自动获取 IP，等 5~10 秒，浏览器开 **`http://192.168.99.99/`** |

> 兜底后 2 分钟内每 5 秒复探一次：一旦发现**外部** DHCP 服务器（路由器其实在，只是刚起来慢了），
> 立刻关掉自己的 dnsmasq、撤掉静态地址、改用 DHCP —— 不会在正常网络里乱发地址。
> 所以 192.168.99.99 是「**没路由器时**」的固定入口；接了路由器时用路由器分的那个 IP。

### 4. 登录

浏览器开 `http://<IP>/` → 账号 **`root`**，**密码栏留空直接进**
（构建期 `G68_ROOT_PASS=xxx` 可设口令）。命令行备用入口：`http://<IP>:8081/`（ttyd）或串口 `UART2 1500000 8-N-1`。

### 5. 侧栏「系统安装」→ 刷固件

1. 第 1 步选目标盘（`/dev/sda` = 你的 U 盘）；
2. 「镜像地址」填 `http://<你的电脑IP>/xxx.img.gz`，**或**从下拉框选 U 盘里扫到的本地镜像（会自动填进地址栏）；
3. 点「把镜像写到选中磁盘…」→ 弹窗点「确认整盘写入」；
4. 等下面「进度 / 日志」跑完 → 页面会出现「重启进入新系统」按钮（**不会自动重启**，只有你点了确认才会）；
5. **v0.6.9：不再自动扩到最大** —— 页面显示剩余未分配空间 + 分区表 + 每分区在用状态：
   - **指定 OVN（最后分区）大小**：填新大小（MiB，最大 `last_max_mb`）→「调整 /dev/… 大小」→ 确认
     （`sfdisk -N` → `e2fsck -f -p` → `resize2fs`；只扩不缩、数据保留；在用/非 ext 不给按钮）；
   - **新建分区**：填大小（MiB）+ `inode_size（-I）`（默认 **4096**，Docker/overlay 推荐）+ 卷标 →
     「新建分区并格式化 ext4」→ 确认 → `sfdisk --append` → 回读校验 → `mke2fs -t ext4 -I 4096 -L … -F`
     （**默认立即格式化，新分区数据不可恢复**；MBR 最多 4 主分区）；
   - **删除分区**：分区行「删除」→ 确认 → `sfdisk --force --delete`；在用分区标「不能删」；
   - 命令行等价：`g68-install space nvme0n1` / `g68-install grow nvme0n1 20480` /
     `g68-install partadd nvme0n1 10240 --inode 4096 --label docker` / `g68-install partdel nvme0n1 4`。
   - ⚠ 扩容/分区操作期间页面会黄条提示「⏳ 正在扩容 … 请勿重启、不要断电」并隐藏重启按钮；系统**不会自动重启**。

### ⚠ 烧录时有一段会像卡住 —— 这是正常的

| 阶段 | 大概耗时 | 页面表现 |
|---|---|---|
| `1/2 copy-image`（只有「镜像就在目标盘上」时才走这条，先整份拷进内存 `/tmp`） | 165 MB ≈ 10~30 秒；1.6 GB ≈ 1~2 分钟 | 进度条 50% 不动 |
| **`1/1 write-image` 真正写盘（dd）** | 解压后 ~600 MB ≈ **30 秒~2 分钟**（U 盘写速 15~30 MB/s）；1.6 GB 镜像 ≈ **2~5 分钟**；烂 U 盘/大镜像可能到 10 分钟 | 进度条**一上来就是 100% 然后停住**，日志区也不动 |
| `sync` 收尾 | 5~30 秒 | 同上 |

- 页面上会一直显示「正在执行: …（100%）」而**不报错**，这就是在写 —— **不要断电、不要拔盘**，
  跑完会变成「上次执行：完成」+ 绿条 + 「重启进入新系统」按钮。
- 想确认它真在干活（不是真卡死）：串口/ttyd 里跑 `g68-install status`，或
  `ps | grep dd` 看 dd 在不在、`g68-install log 20` 看日志。
- 为什么进度条不涨：`dd` 只在**结束时**才打印「N bytes copied」；v0.6.6 及之前没有字节级进度
  （板子的 busybox `dd` 没有 `status=progress`）。v0.6.7 起页面顶部就有这段提示文案；
  **字节级真进度条仍在待办里**（见下）。

## 烧录器（「写入现成系统镜像」）怎么用

1. **在线**：填 `http://<你的电脑IP>/<镜像>.img.gz`（板子只有 http，没有 TLS 库）
2. **U 盘**：把 `.img` / `.img.gz` / `.gz` 放 U 盘根目录或子目录（≤3 层）→ 页面下拉里会出现
   - 扫描**大小写不敏感**（`IMG.GZ`、`UPPER.IMG` 都认），`*.gz` 一律按"整盘镜像的 gz"边解压边写
   - 页面会先把 `/dev/sd*[0-9]`、`/dev/nvme*n*p*`、`/dev/mmcblk*p*` **只读**挂到 `/mnt/media*`
     再扫（rootfs 没装 block-mount，默认插 U 盘 `/mnt` 是空的）；挂不上的文件系统（如 NTFS）安静跳过
3. 选目标盘 → 点「把镜像写到选中磁盘…」→ 确认擦除

⚠ 装/写都是**整盘擦除**。写现成镜像不做分区/格式化/引导配置，镜像本身必须自带引导
（Rockchip 官方/immortalwrt/iStoreOS 的 sysupgrade ext4 镜像都行）。

## 安装逻辑只有一份

`device/spi-common/installer.sh` 里的 `install_core <盘> <boot_uuid> <root_uuid>`：
GPT（p1 256MiB /boot + p2 剩余 /）→ mke2fs → 从 SPI flash 的 FIT 按偏移取内核 + dtb（sha256 校验）
→ 拷当前 rootfs → 写 fstab + extlinux.conf → sync。`g68-install` 加载它并输出 `PROGRESS n/6 xxx`
给网页轮询。装完不动 SPI、不写 bootloader：U-Boot bootstd 扫盘时读 `/boot/extlinux/extlinux.conf`。

## CI / 产物

`spi-release.yml`：`luci` job（~50 分钟，编译内核 + 拼 rootfs + FIT）→ `pack-luci` job
（合并 `SPI-full-luci.img` = U-Boot + sys-luci.itb，32 MiB；main 上 `publish=true` 时打 Release）。

- 产物：`sys-luci.itb`（只换系统）/ `SPI-full-luci.img`（整片 32 MiB）
- 内核 `Image.gz` ~6.4 MiB、`sys-luci.itb` ~12.6 MiB，U-Boot 读取窗口 16 MiB（余 ~3.4 MiB）
