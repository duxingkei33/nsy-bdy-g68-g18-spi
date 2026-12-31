# CHANGELOG —— SPI 应急系统（OpenWrt + LuCI）

## 2026-12-31 · v0.6.16（B1）：MBR 主分区槽位（`mbr_slots_left`/`mbr_full`）+ 满了给「把最后分区扩到最大」一键路

**真机场景**：immortalwrt 整盘镜像自带 p1/p2/p3 + 用户新建的 p4（Docker，1024 MiB 没占满）→
MBR（dos）4 个主分区槽位用满，盘尾 ~235 GiB 建不了新分区；以前页面没有任何事先提示，点了才报
`FAIL: 这是 MBR（dos）分区表且已有 4 个主分区`。

**原则**：不硬编码 —— 表类型、已用槽位、最大可扩容量全部来自读出的分区表（dos → 4 个主分区；GPT 无此限制）。

**修法（后端 `g68-install`）**
1. `space` 新增 `mbr_slots_left`（dos：4 − 编号 1..4 的分区个数，下限 0；GPT：`-1` 表示不受限）与 `mbr_full`。
2. `partadd` 因 MBR 槽位被拒时，日志多给一条出路：`grow <盘> <盘尾能扩到的 MiB>`（数据保留）。

**修法（前端 `install.js`）**
- `handleGrowMax()` + `handleGrow(mbOverride)`：MBR 满了以后黄条里给按钮
  「把最后分区 /dev/xxx 扩到 N MiB（当前 → N MiB，数据保留）」，确认弹窗写明「盘尾未分配空间会全部用掉」。
- `mbr_full` 时黄条：「⚠ MBR 分区表 4 个主分区已满，剩下 X GiB 建不了新分区」+ 替代办法
  （`sfdisk -N <n>` → `e2fsck -f -p` → `resize2fs`）；同时不再显示「新建分区并格式化 ext4」。
  最后分区在用 / 非 ext / 内核表 stale → 照出黄条、不给按钮、写明原因。
- `mbr_slots_left === 1`（第 4 个分区）→ 提前警告：再建一个就不能再新建了。
- 头部多一行「MBR 主分区槽位已用 N/4」；GPT 盘不显示任何 MBR 提示。

**测试**
- `test-g68-grow.sh` 143 → **160** 项：dos 3 分区 → `mbr_slots_left=1/false`；建 p4 后 → `0/true`、
  `last_max_mb=8092`（按盘尾算）、`growable=true`；再建 p5 → exit 2 且日志给出算出来的 `grow nvme0n21 8092`；
  真跑 `grow <盘> 8092` → exit 0、p4 尺寸到位、e2fsck+resize2fs 都在 p4；扩完 `free_mb=0/growable=false`；
  GPT（4 个分区）→ `mbr_slots_left=-1 / mbr_full=false`。
- `test-install-js.js` 169 → **187** 项：满 → 黄条 + 头部 4/4 + 按钮文字带算出来的 241152 + 没有新建按钮；
  点按钮 → 弹窗 → 发 `grow nvme0n1 241152 --bg`；1 槽位 → 提前警告且仍能新建；GPT → 无任何 MBR 提示；
  满 + 分区在用 → 黄条无按钮并写明原因。
- `verify-luci.py`：+3 个 `g68-install` 锚点、+4 个 `install.js` 锚点。

## 2026-12-30 · v0.6.15：**扫每个分区**（不只最后分区）+ `resizefs` 可指定分区号

用户追问 v0.6.14 的「把 ext4 扩到分区大小（4 → 2048 MiB）」是不是硬编码。核查结论：
**没有硬编码任何设备名/分区号**（盘名来自页面选中的盘、分区号来自 `sfdisk` 读出来的表、
fs 大小来自 ext4 超级块），但**只扫「最后分区」**——如果短的是 `p1`/`p2`，页面完全看不到。
这属于同一类盲区，所以改成全分区扫描。

**修法（后端 `g68-install`）**
1. `space` 的 `parts[]` 里**每个分区**都读一次 ext4 超级块（原来只有最后一个分区读）：
   新增字段 `fs_mb`（文件系统实际 MiB）和 `fs_short`（比分区小 8 MiB 以上）。
2. 顶层新增 `fs_short_n`（异常分区个数）和 `fs_short_parts`（异常分区号数组，如 `[2]`）；
   原来的 `fs_short` / `last_fs_mb` 保留（还是指最后分区，向后兼容）。
3. `resizefs` 支持指定分区号：`resizefs <盘名> [分区号] [--bg]`（不写 = 最后一个分区，老用法不变）；
   按分区号在表里找 start/size，分区号不存在 → 明确 FAIL（「没有第 N 个分区」），
   不是数字 → CLI 直接报错 exit 2，两者都在动盘前拦住。

**修法（前端 `install.js`）**
- 顶部黄条按 `parts[].fs_short` 汇总，**列出所有异常分区**（一条一个 `/dev/xxx 的文件系统只有 X MiB，但分区有 Y MiB`），
  并提示「非最后分区的按钮在上面的分区列表里」。
- 分区列表里每个异常分区**自己那一行**：红字 `⚠ 文件系统只有 X MiB（分区 Y MiB）` +
  按钮 **「扩到分区大小（X → Y MiB）」**（在用 / stale 时不给按钮，写明原因）。
- 最后分区异常仍保留原来的大按钮；确认弹窗 / `resizefs` 调用**显式带分区号**；
  完成通知按实际扩的那个分区报（`lastResizeNum`）。

**测试**
- `test-g68-grow.sh` 128 → **143** 项：p2 装 4 MiB fs 而 p3 满 → `fs_short=false` 但
  `fs_short_n=1` / `fs_short_parts=[2]`、`parts[].fs_mb` 正确；`resizefs <盘> 2` 只打 p2、
  不动 p3 / 不调 sfdisk；扩完 `fs_short_n=0`；分区号 9 → exit 2「没有第 9 个分区」且不跑 e2fsck；
  分区号 `abc` → exit 2；不写分区号仍是最后分区 noop。
- `test-install-js.js` 157 → **169** 项：黄条列 p1；p1 那行有按钮、p2/p3 没有；弹窗针对 p1；
  确认后发 `resizefs nvme0n1 1 --bg`；p1+p3 都短时两条提示 + 大按钮在且 p3 行不重复。
- `verify-luci.py`：+5 个 `g68-install` 锚点、+2 个 `install.js` 锚点。

## 2026-12-30 · v0.6.14：分区 2 GiB 但 overlay 只有几 MB → 检测出来 + 一键扩文件系统（resizefs）

真机反馈：用应急系统装完系统（immortalwrt 整盘镜像），最后分区在应急系统里是 **2 GiB**，
但**重启进正式系统后 `df /overlay` 只有几 MB**；再回应急系统手动重新格式化（mkfs.ext4）一次、重启才正常。

**根因**：镜像里那个 `rootfs_data` 分区的**文件系统本身**就是按几 MB 建的（分区大小 ≠ 文件系统大小）。
OpenWrt 首启只在「没有 / 不认识的 rootfs_data」时才自己格式化；遇到一个「合法但很小」的 ext4 就直接挂上去当
overlay → `df /overlay` 只有几 MB。所以手动重新格式化一次就好了 —— 但更好的做法是 **resize2fs**
（数据保留，比重新格式化安全）。

**修法（后端 `g68-install`）**
1. 新增 `ext4_fs_mb <设备>`：直接读 ext4 超级块算文件系统大小
   （`s_blocks_count_lo` 偏移 1028、`s_log_block_size` 偏移 1048，用 busybox `hexdump -s -n -e`）。
   为什么不用 `dumpe2fs/tune2fs`：这个 rootfs 里**没有**（e2fsprogs 只装 e2fsck + mke2fs，resize2fs 是单独的包）。
2. `space` 新增两个字段：`last_fs_mb`（文件系统实际 MiB）和 `fs_short`（文件系统比分区小 8 MiB 以上 → true）。
3. 新命令 **`g68-install resizefs <盘名> [--bg]`**：把最后分区的 ext4 扩到整个分区 ——
   只跑 `e2fsck -f -p` + `resize2fs`（**不动分区表**），带心跳日志；分区在用就拒；已经是分区大小 → noop；
   不是 ext2/3/4（例如 squashfs）→ 明确 FAIL 并说明该走「新建分区」；扩完再读一次超级块核对大小。

**修法（前端 `install.js`）**
- `space` 报 `fs_short` 时，在分区管理区顶部弹**黄条**：
  「⚠ /dev/xxxp3 的文件系统只有 4 MiB，但分区有 2048 MiB … 进正式系统后 df /overlay 就只会有几 MB」+
  按钮 **「把 ext4 扩到分区大小（4 → 2048 MiB）」** → 确认弹窗（写明 e2fsck → resize2fs、
  不动分区表、数据保留）→ `resizefs <盘> --bg`；期间复用扩容的「进行中」横幅 + 禁用重启按钮。

**另外：怎么进应急系统（零编译）**
- 新增 `device/spi-luci/boot-usb/g68-emergency.cmd` + 打好的 **`boot.scr`**（放 U 盘根目录即可）：
  U-Boot 的 bootcmd 第一步就是 `bootflow scan -lbG usb`，而 `CONFIG_BOOTMETH_SCRIPT=y` →
  bootflow 会在 U 盘根目录找 `boot.scr` / `boot.scr.uimg` 并 `source` 它；脚本里
  `sf probe; sf read 0x10000000 0x200000 0x1000000; bootm` 直接进 SPI 应急系统。
  失败会照常返回继续扫 eMMC/NVMe —— 不影响正常启动。**不用改 bootcmd、不用重编 U-Boot**。
  重新打包：`mkimage -A arm64 -O linux -T script -C none -n g68rescue -d g68-emergency.cmd boot.scr`。

**测试**
- `test-g68-grow.sh` 115 → **128** 项：假 ext4 超级块（4 MiB / 4 KiB 块）→ `space` 报
  `last_fs_mb=4` + `fs_short=true`；`resizefs` 调 e2fsck+resize2fs 且**没调 sfdisk**；
  日志写「文件系统 4 → 2048 MiB」；扩完 `fs_short=false`；已满 → noop 不跑 e2fsck；
  squashfs → 退出码 2。
- `test-install-js.js` 148 → **157** 项：黄条文案、按钮、确认弹窗、`resizefs nvme0n1 --bg`、
  排队期间重启按钮被禁用；`fs_short=false` 时没有这个按钮。
- `verify-luci.py`：+5 个 g68-install 锚点、+4 个 install.js 锚点。

## 2026-12-30 · v0.6.13：进度条会动 + inode 下拉（选到就出说明）+ 醒目黄条 + 重启按钮固定在最下面

真机反馈（v0.6.12，50000 MiB / 卷标 docker / `-I 4096`）：
1. 点完「新建分区并格式化」**没有任何实时反馈**，「感觉死机了还是已经完成了不知道」；
   等了很久网页自己刷新才知道好了 → 要**进度条**、要**黄色醒目的流程提示**；
2. `inode_size（-I）` 只有一个数字框，不知道该填多少 → 要**可选 + 可编辑**，选到就出提示
   （Docker 推荐 4096，普通分区推荐 256）；
3. **「重启进入新系统」按钮不见了** → 重新安排到**页面底部**。

**修法（前端 `install.js`）**
1. **进度条会动**：注入 `@keyframes g68stripes`；后台在跑时给填充条加 `class="g68fill"`
   （45° 斜纹 + 0.9s 循环动画）—— 停在 66% 也不再是死画面。
   状态行解析心跳行（`beatInfo`）：`—— ⏳ 已跑 16 秒（该盘已写 12,288 MiB ≈ 12.0 GiB），还在跑，别断电`；
   并写明当前步骤链（`1/3 sfdisk 建分区 → 2/3 mke2fs 格式化 → 3/3 收尾` / grow 的 e2fsck→resize2fs）。
2. **inode_size 下拉 + 可编辑 + 提示**：`INODE_PRESETS` = 256（默认/普通数据盘推荐）、512、1024、
   2048、4096（Docker/overlay2 推荐）、128（⚠ 不推荐）+「自定义…（右边填 128~4096）」；
   右边数字框随时可手打，两边互相回填；`inodeNote()` 按所选值给说明，并**实时算 inode 数**：
   `按 241152 MiB 算：约 964,608 个 inode，inode 表约 3,768 MiB（分区的 1.6%，与 -I 无关）`。
   （后端 `-i = -I×64` 放大 inode 间隔，所以 inode 表恒为分区大小的 1/64；-I 的真实代价是**inode 个数**。）
3. **醒目黄条**：换成 LuCI 的 `alert-message warning`，写全
   「新建 → sfdisk --append（1 MiB 对齐）→ 回读校验 → mke2fs -t ext4 -I -L -F（立即格式化，新分区数据不可恢复）」+
   「Docker/overlay 推荐 -I 4096；普通数据盘用 256；MBR 分区表最多 4 个主分区，GPT 无此限制」+
   「lazy_itable_init=1 只写元数据+journal，几秒~几十秒；进度条斜纹在动 + 日志心跳 = 后台还活着」。
4. **重启按钮固定到页面底部**「第 3 步 · 收尾」：`syncRebootUi()` 统一管状态 ——
   忙（`running` / `growPending` / `partPending`）时按钮**在但禁用**并写原因；
   空闲即可点。**不再要求「上次 exit=0」才出现**（以前失败一次按钮就永远消失）。
   状态框里那个按钮删掉（不重复）。

**修法（后端 `g68-install`）**
1. `partadd` 在**动盘之前**校验 `--inode`：只接受 128/256/512/1024/2048/4096（2 的幂），
   非法值直接 FAIL（以前是先建好分区、mke2fs 才报错，留下一个没格式化的裸分区）。

**测试**
- `test-install-js.js` 117 → **148** 项：新增 32~35 组（inode 预设/下拉切换提示/手打值真的传给 partadd；
  黄条文案；进度条 `g68fill` + `@keyframes g68stripes` + 「已跑 16 秒」+ 步骤链；底部重启按钮一直在、
  失败过也能重启）。
- `test-g68-grow.sh` 110 → **115** 项：新增 `--inode 300` 被拒（没用 sfdisk --append / mke2fs）。
- `verify-luci.py`：+1 个 g68-install 锚点、+8 个 install.js 锚点。

## 2026-12-30 · v0.6.12：新建分区「点完就懵」—— 加心跳日志 + 默认填最大可建 + lazy_itable_init

真机反馈（v0.6.11，点「新建分区并格式化 ext4」50000 MiB，卷标 docker，-I 4096）：
页面只有一行「已开始新建分区：50000 MiB ext4（-I 4096，卷标 docker）」，之后日志一动不动 ——
不知道是死机了还是已经在跑/跑完了；另外「剩余空间新建分区」那块没告诉我最大能填多少。

**根因（为什么真的会跑很久）**：`mke2fs` 不加 `-E lazy_itable_init=1` 时会把**整张 inode 表写零**。
50 GiB + `-I 4096`（一个 inode 就 4 KiB）→ inode 表约 **13 GB**，NVMe 上也要好几分钟；
期间 mke2fs 只在阶段切换时才输出一行，页面 3 秒轮询到的 log_tail 完全不变 → 看着像死机。

**修法（后端 `g68-install` / `installer.sh`）**
1. `partadd` 的 `mke2fs` 加 **`-E lazy_itable_init=1,lazy_journal_init=1`**：只写元数据 + journal
   （几秒~几十秒），inode 表由内核首次挂载后惰性补齐。（`-I 4096` 保留，Docker 需要）
2. 新增 `disk_written_sectors <盘>`（`/sys/block/<盘>/stat` 第 7 列）+ `beat_run <盘> <说明> <命令...>`：
   耗时命令后台跑，**每 2 秒往日志写一行心跳**：
   `⏳ mke2fs 格式化 /dev/nvme0n1p4：已跑 12 秒（该盘已写 1.2 GiB）—— 仍在进行，别断电`。
   `partadd` 的 mke2fs、`grow` 的 `e2fsck -f -p` / `resize2fs` 都走它。
3. 日志前置说明写清：用了 lazy inode 表、这步大概多久、页面每 3 秒刷新、完成后会写 OK。
4. `status` 的 `log_tail` 25 → **40 行**（心跳 + mke2fs 输出会把关键行挤出窗口）。
5. 各 `PROGRESS` 文案带上耗时提示（如「2/3 mke2fs …（格式化 50000 MiB，日志每 2 秒刷新）」）。

**修法（前端 `install.js`）**
1. 「剩余空间新建分区」区新增一行：**`最大可建 <free_mb> MiB（x GiB）—— 默认已填上这个最大值，可以改小`**；
   大小输入框**默认值 = 最大值**（`placeholder` 也写「最大 N MiB」）；`handlePartAdd` 空值按最大值。
2. 新建/删除分区进行中：状态行写明「正在新建分区并格式化，请不要断电」+ **蓝色横幅**
   「⏳ 正在新建分区并格式化（sfdisk --append → mke2fs ext4）——请不要断电。… 下面的日志**每 3 秒自动刷新**，
   会看到「⏳ mke2fs：已跑 N 秒」心跳行。跑完这里会变成「上次执行：完成」并弹提示，**不需要你刷新页面**」。
3. 新增 `partPending`：新建/删除分区期间**不显示重启按钮**，直接调 `handleReboot` 也拒绝。

**测试**
- `test-g68-grow.sh` 104 → **110** 项：新增「mke2fs 带 `-E lazy_itable_init=1,lazy_journal_init=1`」
  「3 秒的 mke2fs 能等到退出码 0」「日志里有 ⏳ 心跳」「status 的 log_tail 能看到心跳」。
- `test-install-js.js` 106 → **117** 项：「最大可建 N MiB」「输入框默认最大值」「进行中横幅 + 不给重启 + handleReboot 被拒」。
- `verify-luci.py`：+3 个 g68-install 锚点（lazy_itable_init / beat_run / tail_log 40）、+3 个 install.js 锚点。

## 2026-12-30 · v0.6.11：修 v0.6.10 的两个真机 bug ——「所有分区 0 MiB」+「重新扫描 → 0 块磁盘」

真机反馈（v0.6.10）：
1. 首次进「系统安装」页，NVMe 的分区**全显示 0 MiB**（还挂着 stale 黄条、不给扩容/新建分区）；
2. 烧完镜像点「重新扫描磁盘」→ **「已重新扫描：0 块磁盘」**。

**根因（同一个）**：`parts_lines_disk` 解析 `sfdisk --dump` 的写法在 **sfdisk 2.40** 上必然失败。
真机 dump 是**右对齐带空格**的：

```
/dev/nvme0n1p1 : start=        65536, size=       32768, type=...
```

老代码 `sub(/.*start=/,"")` 之后第一个字符就是空格，紧接着 `sub(/[^0-9].*/,"")` 把整行吃成空串
→ `start=0 size=0`。用 awk 直接复现：`1:0:0 2:0:0 3:0:0`。后果连锁：

- `pt_sync` 永远判「内核表 ≠ 磁盘表」→ `space` 按磁盘表列分区 → **所有分区 0 MiB** + `stale=true` + `growable=false`；
- `list` 里每块盘都调 `pt_sync`（会重读分区表，且全程没有超时）→ 连 U 盘都走到「把表写回去」的兜底
  → 慢到打爆前端 8 秒超时 → 前端 `catch` 成 `[]` → **「0 块磁盘」**。

**修法（后端 `g68-install`）**
1. 解析：先吃掉 `start=`/`size=` 后的空格再取数字；整条 `sfdisk --dump` 套 3 秒超时（`tmo_run`）。
2. 新增 `pl_sane`：分区表行空 / 出现 0 尺寸 → 判不可用、退回 `sysfs`（宁可显旧表，绝不显 0 MiB）。
3. `list` 改**纯只读**：不重读分区表、不写盘；分区一律按**磁盘表**（sfdisk）列，附 `stale`（内核表落后）
   与 `node`（/dev 节点在不在）；`blkid` 每分区只调一次（以前调两次）。
4. `reread_pt <盘> [--write]`：默认只读（`blockdev --rereadpt` → `sfdisk --reapply`）；
   **「把盘上自己的表写回」的兜底必须显式 `--write`**（只有 dd 完的目标盘传）。
   以前 `list`/`reread all` 会给任意磁盘（含 U 盘）重写分区表 —— 名不副实的「重读」。
5. `reread all`：只给「内核表确实 ≠ 磁盘表」的盘做重读，每盘 5 秒超时；输出 `need/reread/stale` 计数。
6. `space`：`free_sectors` 与分区列表用**同一份**表算；`list/space` 的 `/sys/block` 改成 `$SYS/block`
   （`G68_SYSFS` 可注入）；盘名匹配放宽到 `nvme[0-9]n[0-9]*`（`nvme0n10` 这类两位命名空间以前会漏）。
7. `diag`：加「内核表 vs 磁盘表」对照 + `sfdisk --dump` 原样（各盘前 12 行）+ sfdisk/blockdev 版本。
8. rootfs 加装 **`blockdev`** 包（131 KiB，只依赖 libc/librt）→ 非破坏的首选重读手段。

**修法（前端 `install.js`）**
1. `list` 失败/超时/返回非 JSON **不再当成「0 块磁盘」**：磁盘区红框「读磁盘列表失败：<原因>」+ 指路
   `g68-install diag`；通知写「重新扫描失败…（不是没有盘，是列表没读出来）」。
2. 超时放宽：`reread all` 8s → **20s**、`list` 8s → **12s**。
3. 「重新扫描」通知照实说：重读了几块盘 / 一块都不用重读 / 还有几块没重读成功（`warning`）。
4. 磁盘卡片上直接标「⚠ 内核里的分区表还是旧的（上面列的是磁盘上真正的分区）」。

**测试**
- `test-g68-grow.sh` 83 → **104** 项：带空格 dump 解析、list 只读 + `stale` + `node`、
  `reread all` 只碰不一致的盘、reread 默认不写盘（`--reapply` 失败也不许 `--force`）、0 尺寸表退回 sysfs。
- `test-install-js.js` 96 → **106** 项：list 超时 / 非 JSON 两种失败都不显示「0 块磁盘」、超时数值、卡片 stale 文案。
- `verify-luci.py`：+`blockdev` 存在性、+4 个 g68-install 锚点、+2 个 install.js 锚点。
- `test-g68-install.sh`：假 sysfs 现在要 `G68_SYSFS`（`list` 也走 `$SYS` 了）。

## 2026-12-29 · v0.6.10：dd 完整盘镜像后让内核重读分区表（页面只看得到旧分区 → 没法扩容/新建分区）

真机反馈（v0.6.9，刷完 immortalwrt squashfs 整盘镜像之后）：

```
root@(none):~# fdisk /dev/nvme0n1
Device             Boot   Start      End  Sectors  Size Id Type
/dev/nvme0n1p1     *     65536     98303    32768   16M 83 Linux
/dev/nvme0n1p2         131072   2179071  2048000 1000M 83 Linux
/dev/nvme0n1p3        2228224   6422527  4194304    2G 83 Linux   ← 磁盘上已经是这三块

root@(none):~# lsblk
nvme0n1  238.5G 0 disk
├─nvme0n1p1 511M 0 part      ← 内核里还是写盘之前那一套（511M / 2.9G，p3 根本没有）
└─nvme0n1p2 2.9G 0 part
```

页面（`g68-install space`）取的是 **sysfs**，所以显示 `p1 511M / p2 2999M`、**没有 p3**；
`p3` 连 `/dev/nvme0n1p3` 节点都没有 → 扩容 / 新建 / 删除分区全都没法做（"没法烧"）。

- **根因**：`dd` 只改磁盘上的字节，内核里的分区表不会自己更新；rootfs 里既没有 `blockdev`
  也没有 `partx`，v0.6.9 的 `image` 流程写完盘**从来没让内核重读分区表**。
- **修法（后端 `g68-install`）**：
  1. 新增 `reread_pt <盘>`：按可用性依次试 `blockdev --rereadpt` → `sfdisk --reapply`
     （util-linux ≥ 2.38）→ `sfdisk --dump` 原样写回（sfdisk 写表会自己 `BLKRRPART`）。
  2. 新增 `parts_lines_disk <盘>`：用 `sfdisk --dump`（读磁盘）取分区表，`sector-size:` ≠ 512 时
     自动换算成 512B 扇区；解析不出来（空盘/桩）返回空 → 不做判定。
  3. 新增 `pt_sync <盘>`：比对「内核表（sysfs）」和「磁盘表（sfdisk --dump）」，不一致就先
     `reread_pt` 再比对（0.3s 后回读）；返回 1 = 内核里还是旧表。
  4. `image` 写完（`sync` 之后）必调 `reread_pt` + `pt_sync`，日志写明
     「已让内核重读分区表：…」或「重读没成功（盘上还有挂载/占用？）—— 点「重新扫描磁盘」再试」。
  5. `list` / `space` / `grow` / `partadd` / `partdel` 开头都先 `pt_sync`；
     **内核表还是旧的就直接拒绝**（在旧表上 `sfdisk -N/--append/--delete` 会改错位）。
  6. `space` JSON 增加 `"stale"` 字段；`stale=true` 时**按磁盘上的表**列出分区（p3 不再消失）、
     `growable=false`（旧表上不许动分区）。
  7. 新增 CLI `g68-install reread <盘|all>`（返回每个盘 `reread`/`stale` 的 JSON）。
- **修法（前端 `install.js`）**：
  1. 「重新扫描磁盘」改为 **先 `reread all` 再 `list`**（提示语写明已让内核重读分区表），
     并清掉旧的 `spaceMap`。
  2. `stale=true` 时页面顶部黄条：「⚠ 内核里的分区表还是旧的（下面列的是磁盘上真正的分区）
     —— dd 只改了磁盘，内核没重读分区表（/dev 里连 p3 都还没有）…点「重新扫描磁盘」；不行就重启」；
     此时不渲染「调整 … 大小」「新建分区并格式化 ext4」，删除按钮改成
     「内核表还是旧的，重读分区表后才能删」。
  3. `status` 轮询超时 **8 秒 → 15 秒**（写大盘 / gzip 解压时板子 CPU+IO 都满，8 秒会误报
     「进度查询失败」）；且**查询成功就自动清掉**那行提示（一次抖动不该让页面永远挂着报错）。
- **真机 0.6.9 上的临时解法**（不用重刷 SPI）：
  `sfdisk --dump /dev/nvme0n1 > /tmp/pt && sfdisk --force /dev/nvme0n1 < /tmp/pt`（表原样写回，
  触发内核重读；分区内容不动），然后 `lsblk` 应能看到 p3。
- **测试**：
  - `test-g68-grow.sh` 72 → **83** 项：新增「内核表旧/磁盘表新」场景（`stale=true`、parts 按磁盘表
    3 个、`growable=false`、grow 拒绝、先试过 `--reapply`）、一致时 `stale=false`、
    `reread <盘>` / `reread all` 的 JSON + 实际调了 `sfdisk --reapply`；
  - `test-install-js.js` 85 → **96** 项：stale 黄条 + 三个入口都被禁、`handleRefresh` 先
    `reread all` 再 `list`、`status` 超时 15000 + 成功后清 diag；
  - `verify-luci.py` 增锚点：`reread_pt / parts_lines_disk / pt_sync / "stale":%s`、
    `install.js` 的「内核里的分区表还是旧的」+ `'reread'`。

## 2026-12-29 · v0.6.9：取消「自动扩到最大」→ 指定大小调整 OVN + 网页新建/删除分区（默认格式化 ext4，支持 -I 4096）

真机反馈（v0.6.8 后续）：**强制把最后分区（OVN/rootfs_data）扩到最大有问题**，需求改为：
1. 不自动扩到最大 —— 让用户**指定空间大小**（OVN 主要给 WRT 插件安装用，够用就行）；
2. 剩余空间要显示出来，并能在网页上**手动新建/删除分区**；
3. 新建分区**默认立即格式化**；支持 `mke2fs -I`（inode_size），**Docker/overlay 推荐 4096**。

- **后端 `g68-install`**：
  - `grow <盘> <新大小MiB> [--bg]`：**必须显式给大小**（不带大小直接报错，不再自动扩到盘尾）；
    只扩不缩；超过 `last_max_mb` 拒绝；流程不变（`sfdisk -N` 显式 start/size → 回读 sysfs 校验 →
    `e2fsck -f -p` → `resize2fs`），大小相同则 noop。
  - `partadd <盘> <大小MiB> [--inode N] [--label NAME] [--bg]`：在盘尾未分配空间**新建分区并默认格式化 ext4**：
    `sfdisk --force --append`（起点按 1 MiB 对齐，MBR 主分区最多 4 个）→ 回读 sysfs 校验 →
    `mke2fs -t ext4 -I <inode> -L <label> -F`；`--inode` 默认 **4096**（Docker 推荐）。
    配套把 `-i`（inode_ratio）按 `inode×64` 放大（至少留 512 个 inode）—— CI 真跑抓到：
    `-I 4096` + 默认 inode 数在 256 MiB 分区上会报 `inode_size (4096) * inodes_count too big`。
  - `partdel <盘> <分区号> [--bg]`：`sfdisk --force --delete` 删除分区，空间回收为未分配；
    分区在用（挂载/swap）拒绝，不主动 umount；删完回读 sysfs 确认分区消失。
  - `space <盘>` JSON 增加 `last_max_mb`（最后分区最大可扩到多少 MiB）和每个分区的 `in_use`。
  - `spawn_bg` 记录的 `op` 覆盖 `grow/partadd/partdel`；日志加「新建/格式化/删除」明确提示。
- **前端 `install.js`**：
  - 写镜像成功后**不再自动 grow**：只重新探测空间并提示
    「还剩 X GiB 未分配 —— 可在下面指定 OVN 分区大小，或在剩余空间新建/删除分区（新建默认格式化 ext4，Docker 推荐 -I 4096）；系统不会自动扩容/重启」。
  - 页面显示：总容量 / 剩余未分配、分区表（每行 `/dev/xxx`、大小、文件系统、在用状态）；
    在用分区标「不能删」，未用分区有「删除」按钮（确认弹窗）。
  - OVN（最后分区）区块：显示当前大小 + 最大可扩 `last_max_mb`；输入框填新大小（MiB）→ 确认弹窗
    → `grow <盘> <mb> --bg`；只扩不缩、在用/非 ext 时不给按钮并写明原因。
  - 新建分区区块：大小（MiB）+ **inode_size（-I，默认 4096）** + 卷标 → 确认弹窗（写明会立即格式化、不可恢复）
    → `partadd <盘> <mb> --inode 4096 --label <label> --bg`；空间不足 / inode 越界直接拒绝。
  - 删除分区：确认弹窗 → `partdel <盘> <num> --bg`。
  - 保留 v0.6.8 的扩容保护：grow 进行中黄条「请勿重启、不要断电」+ 隐藏/拒绝重启按钮。
- **测试**：
  - `test-g68-grow.sh` 43 → **72** 项（grow 必须带大小/只扩不缩/超上限；partadd 1MiB 对齐 +
    mke2fs -I 4096 + 空间不足 + MBR 4 主分区；partdel 在用/不存在/成功删除）；
  - `test-install-js.js` 72 → **85** 项（写镜像后不自动 grow、分区表/剩余空间展示、指定大小 grow、
    新建 partadd 带 `--inode 4096 --label`、删除 partdel、在用不能删）；
  - `test-g68-grow-ci.sh` loop 真盘加：grow 指定 3000 MiB（不扩到盘尾）、partadd 256 MiB（`blkid` ext4 +
    `dumpe2fs` Inode size 4096）、partdel；GPT 盘同样走一遍指定大小 + partadd/partdel；
  - `verify-luci.py` 增锚点：rootfs 必须有 `/usr/sbin/mke2fs`；`g68-install` 要有
    `run_partadd/run_partdel/sfdisk --force --append/sfdisk --force --delete/mke2fs -t ext4 -I/--inode`；
    `install.js` 要有 `handlePartAdd/handlePartDel/inode_size/partadd/partdel`。

## 2026-12-29 · v0.6.8：扩容期间明确提示 + 绝不强行/误点重启（v0.6.7 真机 NVMe 实测反馈）

真机反馈（v0.6.7，NVMe 整盘刷机 + 自动扩容已经跑通）：
> 「测试可以从 NVMe 刷机，刷机后还是会自动扩容，并有对应的提示。但扩容需要时间，我还差一点就重启了。
> 这个你要做一些提示，不要强行重启。」

- **问题**：v0.6.7 写镜像成功后到自动扩容**开始**之间有一小段空窗（探 `space` 是异步的），
  这段时间页面已经满足「`running=false` + `exit=0`」→ 会先渲染出「重启进入新系统」按钮；
  扩容真正跑起来（e2fsck + resize2fs，243 GiB 盘约 3 分 18 秒）时虽然 `running=true` 按钮会消失，
  但页面上没有醒目的「别重启」警告，用户以为卡住就差点点了重启/断电。
- **修法（前端 `install.js` + 后端 `g68-install`）**：
  1. 后端 `spawn_bg` 把当前动作写进 `/tmp/g68-install.op`，`status` JSON 增加 `op` 字段
     （`image` / `install` / `grow`）—— 页面刷新后也能认出「刚才/现在在扩容」。
  2. 前端新增 `growPending` / `growDone`：写镜像成功后**先**挂起扩容标记再异步探空余，
     标记为 true 时**绝不**渲染「重启进入新系统」按钮；扩容成功后才放行。
  3. 扩容期间页面顶部显示黄色大字：
     「⏳ 正在扩容文件系统（e2fsck + resize2fs）——请勿重启、不要断电」，并说明
     完成后才会出现「重启进入新系统（扩容已完成）」按钮；进度行也追加「正在扩容，请勿重启」。
  4. `handleReboot` 加护栏：`running=true` / `growPending` / 上次 grow 失败时直接拒绝弹出重启确认窗
     （提示「后台任务还在跑（扩容中），现在不能重启」）；确认弹窗也写明「重启不会自动发生」。
  5. 扩容失败（退出码非 0）→ 明确提示「不会强行重启；重启后可重新点扩容」，不再让人猜。
  6. `grow` 日志首尾各加一句：开始提示「请勿重启、不要断电，盘越大越久」；成功提示
     「扩容完成，现在可以安全重启」。
- **测试**：`test-install-js.js` 66 → **72** 项（新增 #21 扩容中：黄条+无重启按钮+handleReboot 被拒；
  #22 扩容完成：出现「重启进入新系统（扩容已完成）」且黄条消失）；
  `verify-luci.py` 增守卫：`g68-install` 要有 `请勿重启` / `OPF`，`install.js` 要有
  `growPending` / `请勿重启` / `扩容已完成`。
- **v0.6.7 真机 NVMe 验证记录**（2026-12-29，用户实测）：
  - 从 NVMe 目标盘整盘刷写 → **成功**；写完后自动扩容 → **成功**；
  - 扩容用时 **3 分 18 秒**（243 GiB 盘：`e2fsck -f -p` + `resize2fs`），日志：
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
    回读校验通过：sysfs 里 nvme0n1p3 = 497889968 扇区（243110 MiB）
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
  - 结论：`grow` 在真机 NVMe（MBR 分区表、sfdisk 2.40）上从 2048 MiB → **243110 MiB**，
    回读校验 / e2fsck / resize2fs 全链路通过；**v0.6.7 的已知限制「真机 NVMe 待验一次」已关闭**。

## 2026-12-27 · v0.6.7：镜像写完**自动**把最后一个分区扩到最大（+ 四条真机级加固）

真机反馈（v0.6.6）：「用页面更新（整盘 dd 镜像）之后，还得手动把分区扩到最大」——
NVMe 上最后一个分区 `rootfs_data` 只有 2 GiB，盘尾还空着 235 GiB；而且 rescue 里
**`resize2fs` 根本没有**（`e2fsprogs` 包里只有 e2fsck 和建文件系统那两个），只能自己折腾。

**范围（用户定的）：只做「把最后一个分区扩到最大」，默认就扩。**
Docker 之类的单独分区不进这里 —— 用户需要的话进系统后在磁盘管理里自己划。

- **后端 `g68-install`**：
  - `space <盘>` → JSON（`table/total_mb/free_mb/free_sectors/last_num/last_part/last_fs/
    last_size_mb/last_in_use/growable/parts[]`）：全走 sysfs，**只读、几十毫秒**。
  - `grow <盘> [--bg]`：`sfdisk -N <最后分区>` 传 `size=+` → **回读校验** → `e2fsck -p` → `resize2fs`。
  - **四条加固（豆包评审指出的，别再改回去）**：
    1. **回读校验是唯一判据**：sfdisk 2.40 走整表 BLKRRPART，盘上有东西占着时内核拒绝重读
       但 sfdisk 照样返回 0；接着 resize2fs 看到旧尺寸会「already N blocks long」退出 0 →
       页面报「已扩到 235 GiB」而一个字节没多。现在只认 `/sys` 里的分区尺寸 == 期望值
       （`want = 整盘 - GPT保留 - 起始`），不等就 FAIL 并提示「重启后重跑 grow」。
    2. **分区在用就拒绝，不主动 umount**（别人的数据盘 / overlay upperdir 不该被我们卸）：
       挂着做 resize2fs 会走内核在线扩容路径（撞 reserved GDT / EINVAL，真机踩过），
       BLKRRPART 也必然失败。`/proc/mounts` + `/proc/swaps` 命中 → FAIL，文案写明原因。
    3. **幂等**：最后分区已经在盘尾（空余 < 2 MiB）→ noop 成功返回，重复点不重复动表。
    4. **GPT 盘尾保留按逻辑块大小算**：512B → 33 扇区，4K → 5（1 头 + 4 个表扇区），
       不再硬编码 33（`queue/logical_block_size`）。
  - 非 ext2/3/4（如 f2fs）/ 没有空余 → 明确 FAIL（退出码 2），**不动分区表**。
- **rootfs 补 `resize2fs`**：`luci-rootfs.py` 的 SEEDS 加 `"resize2fs"`（OpenWrt 单独一个包）。
- **页面 `install.js`**：
  - 开页面就把每块盘探一遍（没选盘也提示「/dev/nvme0n1 还有 235.5 GiB 未分配」）；
  - **写镜像成功后自动跑一次 `grow`**（用户要求「一旦搞了镜像之后就扩开」），
    弹提示「镜像写完，正在自动把 /dev/nvme0n1p3 扩到最大」；跑完报「分区扩容完成：… 现在 243200 MiB」；
  - 也可手动点「把 N GiB 全部并入 /dev/nvme0n1p3」（确认弹窗写明 sfdisk/e2fsck/resize2fs/别断电）；
  - 分区在用 / f2fs → 按钮不出现，写明原因（「正在使用：挂载在 /mnt/0 —— 先 unmount」）；
  - 「进度 / 日志」上方直接写**耗时提示**（写盘停在 100% 不动：600 MB ≈ 30s~2min、1.6 GB ≈ 2~5min，别断电）。
- **串口**：`/init` 抬头本身带 `v0.6.7 build xxxxxxx`（以前版本只在紧跟的 `g68-release` 那几行）；
  `banner` 补「插路由器 → 自动 DHCP（hostname g68rescue）／直连电脑无 DHCP → http://192.168.99.99/，5 个网口随便插」。
- **测试**：
  - `test-g68-grow.sh` 重写为 **43** 项（MBR/GPT、512B 与 4K 保留扇区、f2fs、被挂载 → 拒、
    幂等 noop、真扩走 sfdisk -N + 回读 + e2fsck + resize2fs、**「sfdisk 返回 0 但 sysfs 没变 → 必须 FAIL」**、
    e2fsck rc=4 → 不跑 resize2fs）；
  - `test-install-js.js` **66** 项（自动探测/单个「全部并入」入口/弹窗确认才发 `grow … --bg`/
    写镜像跑完**自动**扩/install 跑完不擅自扩/在用或 f2fs 时按钮不出现）；
  - 新增 CI job **`growtest`**（loop device 真跑）：`truncate 4G → losetup --partscan → sfdisk MBR →
    建 ext4 → 挂载时 grow 必须 rc=2 → umount 后 grow 真扩 → 回读 sysfs → dumpe2fs 对比 fs 字节 →
    再跑一次幂等`，之后另开一块 3 GiB GPT 盘再走一遍（断言 size = 整盘 − 33 − 起始）。
    Ubuntu runner 的 util-linux 与板子 sfdisk 2.40 同走整表 BLKRRPART。
    **这个真跑前后抓出三个真 bug（桩测试一个都测不出来）**：
    1. `part_bn`/`part_dev` 只认 `nvme*`/`mmcblk*`，`loop3` 被拼成 `loop32` → `blkid` 读不到 fs
       → `space` 永远 `growable=false`。已改成内核规则「盘名末尾是数字才加 p」。
    2. **named-fields 的 `size=+` 在 util-linux 2.37 直接报 `line 1: unsupported command`**
       → 改成写显式绝对值 `start=<原值>, size=<期望扇区数>`（和回读期望完全一致，可校验）。
    3. **`e2fsck -p` 对干净的 fs 是空操作，`resize2fs` 随后报 "Please run 'e2fsck -f' first" 失败**
       → 改成 `e2fsck -f -p`。
  - 新增独立 workflow **`growtest.yml`**（push 即跑，约 1 分钟）：正式发布那轮要 50 分钟，
    门禁挂在里面失败一次就白烧一轮构建，所以先在这个轻量 workflow 里把 grow 真跑跑绿。
  - 顺手修好早已失效的 `test-g68-install.sh`（还在按 v0.3 的裸数组断言 images）。
- **守卫**：`verify-luci.py` 增 `check_v067`：rootfs 必须有 `/usr/sbin/resize2fs`；
  `g68-install` 必须有 `space_json/run_grow/G68_SYSFS/size=+/dev_in_use/内核未重读分区表/gpt_rsv/e2fsck -p/resize2fs`；
  `install.js` 必须有 `spaceBox/detectSpace/handleGrow/'grow'`（拿 v0.6.6 的 ITB 实测被拦下）。
- **已知限制**：要求目标盘上的分区**全部未挂载**（脚本会检查并拒绝，不会替用户卸载）；
  sfdisk 2.40 没有单分区 BLKPG 通知，走整表重读。
  → **2026-12-29 真机 NVMe 已实测通过**（见 v0.6.8 条目里的完整日志：nvme0n1p3 2048 → 243110 MiB，3 分 18 秒）。

## 2026-12-27 · v0.6.6 文档：使用说明 + 烧录耗时提示（纯文档，镜像未重建）

用户反馈：「点烧录会有一段像卡在那里」，另外要一份从接网线到刷完的说明。
把这些写进 `device/spi-luci/README.md` + 根 `README.md` + Release 说明（v0.6.6）：

- **完整使用说明**：上电（串口抬头带版本）→ 5 个网口任意插（RTL8367S，用户逐口实测）→
  两条拿 IP 的路（路由器 DHCP，hostname `g68rescue`；直连电脑无 DHCP → 3~4 秒后自行配
  `192.168.99.99/24` + dnsmasq 池 `.100-.200`，浏览器开 `http://192.168.99.99/`）→
  `root` + 空口令登录 → 「系统安装」刷镜像 → 重启。
- **耗时表（写在文档里）**：`1/2 copy-image`（仅同盘源）10 秒~2 分钟、`1/1 write-image`（dd 真正写盘）
  600 MB ≈ 30 秒~2 分钟 / 1.6 GB ≈ 2~5 分钟、`sync` 5~30 秒；页面表现是「进度条一上来 100% 然后停住」，
  不是卡死，不要断电。
- 顺手纠正旧文案：`g68-fallback` 的兜底判定早就是 **3~4 秒**（旧文档还写 18 s）。
- **v0.6.7 待办**（`device/spi-luci/README.md` 待办区）已写上「字节级写入进度条」的评估结论：
  可行 —— 板子 busybox `dd` **没有** `status=progress`，改用采样 `/sys/block/<disk>/stat`
  第 7 列（sectors written）基线差值算已写字节，配 `/proc/<dd pid>/io` 的 `rchar` 交叉校验；
  `.img`/`.img.gz`（gz 尾 4 字节 ISIZE）分母已知，**http 来源拿不到分母** → 只显示已写 MiB+速度+时间。

## 2026-12-27 · v0.6.6：真机「后端 1 秒扫到 4 个镜像、页面却说没有」的根因 = **浏览器缓存了旧 install.js**

真机 `g68-install diag`（v0.6.4）打脸：后端 1 秒、`images` 返回 4 个 165~600MB 的镜像，
但页面下拉框还是「没扫到本地镜像」—— 说明**页面根本没跑我们改的新 JS**。

查下去是 LuCI 的静态资源缓存键永远不会变：

- `luci.js` 用它自己的 `?v=` 拼所有模块 URL：`view/g68/install.js?v=26.356.51056~b8921dd-0`
  （`0` 来自 `usr/share/ucode/luci/template/header.ut` 里的 `{{ pkgs_update_time }}`）。
- `pkgs_update_time` = `/usr/lib/opkg/status` 的 mtime；**我们拼的 rootfs 里压根没有这个文件**
  （也没有 apk 库）→ 恒为 0；cpio 里所有 mtime 又被归一化成 1 → URL 每版一字不差。
- uhttpd 发静态文件只带 Last-Modified（1970-01-01），浏览器按"很旧 → 永远新鲜"处理 →
  **一直用第一次打开的那份 install.js**。所以 v0.6.3 / v0.6.4 前端怎么改，板子上都看不到；
  v0.6.2 时代的旧 JS 拿新后端返回的对象（`{items:[…]}`）当数组解析 → 永远是"没扫到镜像"。

修法（三重保险）：

1. **覆盖 `luci-base` 的 `header.ut`**（`files/usr/share/ucode/luci/template/header.ut`），把
   `?v=` 拼上 `-v@VERSION@-@BUILD@` → 每发一版 URL 都变，浏览器必须重新下载；
   `build-luci.sh` 在打 rootfs 时替换占位符（和 banner 同一个循环）。
2. **页面自查旧缓存**：`install.js` 自带 `VIEW_BUILD`（同样被替换），加载后与
   `/etc/g68-release` 的 `build=` 比对，不一致就在诊断区红字 + 弹一条提示
   「页面 JS 是旧缓存，请 Ctrl+Shift+R」，以后再遇到同类问题一眼看出。
3. `g68-install diag` 增加两行：`resource_version=…` 和 `install.js: 字节数 + md5 前 8 位`。
4. 顺手兼容：`applyImages` 同时吃 `{items:[…]}` 和旧的裸数组形状。

测试/守卫：`test-install-js.js` 41 → **44** 项（旧 build → 提示硬刷新；一致时不误报）；
`verify-luci.py` 增守卫：`header.ut` 必须存在、占位符已替换、`luci.js?v=` 带 `-vX.Y`；
`install.js` 不许残留 `@VERSION@/@BUILD@`；`diag` 必须打印 `resource_version`。

## 2026-12-27 · v0.6.5：镜像地址栏 = 唯一入口（http 链接 或 本地全路径）+ 下拉框自动同步

需求（用户）：平时都是填 http:// 链接下 gz 固件来烧；现在也想**直接手打本地文件全路径**烧。
而且扫到的镜像点下拉框后，要**自动填进上面的地址栏**，点烧录就读地址栏那一格 —— 形成一个回路。

- 前端 `install.js`：
  - 「镜像 URL」→ **「镜像地址」** 一格搞定：`http://…` 链接 **或** `/mnt/0/xxx.img.gz` 本地全路径；
  - 下拉框 `change` → 自动把选中的路径写进「镜像地址」并 `probe` 一下；
    反过来地址栏手打的路径如果正好在扫到的列表里，下拉框也会跟着选中；
  - 只扫到 **1 个**镜像、地址栏还空着 → 自动填上（省一次点选）；
  - 地址栏失焦（`blur`）→ 调 `g68-install probe <路径>` 核对：`本地文件存在，1234 MiB` /
    `⚠ 板子上找不到这个文件` / `（http 链接）`；5 秒上限，超时只报"核对失败"，不阻塞页面；
  - 「把镜像写到选中磁盘…」**只读「镜像地址」这一格**（`imageSource()`，下拉框仅兜底），
    确认弹窗里会标出这格是 `http 链接` 还是 `本地文件`，不是两者之一就红字警告。
- 后端 `g68-install`：新增 `probe <路径>` → `{"path":…,"exists":true,"size_mb":N}`
  （只 `ls -ln` 拿大小，**不读文件内容**；1~2GB 镜像也秒回）。
- 测试：`test-install-js.js` 29 → **41** 项（下拉框→地址栏同步、手打全路径不选下拉框也能烧、
  probe 找不到的提示、http 链接不做本地 probe、probe 卡住不炸页面）；`test-g68-scan.sh` 29 → **33** 项
  （probe 存在/不存在/大小/JSON 合法）。
- `verify-luci.py` 增锚点：`srcInput` / `probePath` / `imageSource` / `probe_json`。

## 2026-12-27 · v0.6.4：抬头带版本号 + 「点开系统安装页还是转圈」的三个真 bug

真机反馈（v0.6.3 上板）：页面还是转圈 `Loading view…`；而且 U 盘镜像早就挂在 `/mnt/0` 了，理应秒开。

**拆 v0.6.3 的 ITB 逐条核出来的原因（都是硬错）：**

| # | 问题 | 后果 |
|---|---|---|
| 1 | rootfs 里**没有 `timeout` 命令**（busybox 1.36.1 没编；`bin/ sbin/ usr/bin/ usr/sbin/` 逐个查过） | `timeout 5 mount …` 在板上就是裸 `mount`，那个"5 秒超时"是空操作 → mount/blkid/find 卡在 D 状态 ⇒ `images` 永不返回 |
| 2 | 前端 `fs.exec` 无超时、rpcd `file.exec` 默认 120 秒 | 挂住的 XHR 占满浏览器每主机 6 条连接 → 连 CSS/JS/别的 rpcd 请求一起排队 ⇒ 整页卡在 `Loading view…` |
| 3 | 量大小用 `wc -c < 镜像文件`；每开一次页面都无条件重挂 `/dev/sd*`（还含 mmcblk/nvme） | 1~2GB 整份读一遍（U 盘几十秒）；镜像已挂在 `/mnt/0` 也照样重新挂一遍 |

**修法：**

- `device/spi-common/installer.sh`：新增 `tmo_run <秒> <输出文件> <命令…>`（busybox 没 `timeout`，
  只能自己实现）——到点只 kill **绝不 wait**（D 状态进程 kill 不掉，wait 会把主进程一起卡死），
  子进程 stdout/stderr 一律重定向到文件（别让孤儿进程攥着 rpcd 的 stdout 管道）；
  `blkid_type` 给 blkid 套 2s 超时（坏盘上 blkid 能卡住 `list` 本身）。
- `g68-install`：
  - `mount_ro` 走 `tmo_run`（真 5 秒超时）；`mount_media` **只挂 `sd*`**，不再碰 eMMC/NVMe；
  - `images` 改**两轮**：① 只扫**已经挂好**的根目录（`/mnt/0`、`/mnt/mediaN`、block-mount 挂的）
    → 0 挂载开销、秒回；② 一个都没扫到才挂 U 盘分区再扫（每分区 5s 超时，挂载失败/超时算 `partial`）；
  - 大小改用 `ls -ln`（不读文件内容）；新增 `--nomount`；
  - 新增 `g68-install diag` 一键自检（块设备/挂载点/各根目录条目数/`list`·`status` 耗时，全部带超时）；
  - 写盘前 umount 所有外接挂载（`/mnt/media*` + 用户自己挂的 `/mnt/0` 之类）。
- `install.js`：**每次** rpcd 调用都套前端超时 `execT`（`load` 8s / 扫描 20s / 进度 8s / 写盘 15s）；
  `pollStatus` 上一次没回来就跳过这一拍（`pollBusy`）；新增页面诊断区（扫了哪些根目录、找到几个、
  哪个命令超时）；标题显示 `v0.6.4 · build xxxxxxx`（读 `/etc/g68-release`，ACL 已加 read）。
- **抬头版本号**：`device/spi-luci/VERSION`（0.6.4）→ `build-luci.sh` 写 `/etc/g68-release` 的 `version=`
  并把 `files/etc/banner` 里的 `@VERSION@/@BUILD@` 替换成 `v0.6.4 / 短 sha`；
  串口 banner 第一行变成 `NSY G68-PLUS SPI rescue (OpenWrt + LuCI) v0.6.4  build b3faae1`。
- 测试：`test-g68-scan.sh` 20 → **29** 项（新增 tmo_run 语义 / mount 睡 60s 不拖死 images /
  已挂载目录有镜像时 0 次 mount）；`test-install-js.js` 20 → **29** 项（标题版本号 / rpcd 全卡住 8s 内
  降级渲染 / 轮询不叠加 / 诊断区）。
- 守卫：`verify-luci.py` 新增 `check_v064()` —— 再出现 `timeout N` 调用、`wc -c < 镜像`、
  banner 占位符没替换/没版本号、`g68-release` 没 `version=`、install.js 缺 `execT/pollBusy/diagBox`
  一律 REJECTED（**拿 v0.6.3 的 ITB 实测被拦下 12 条**）。

## 2026-12-27 · v0.6.3：修「点开系统安装页就卡死」—— 页面不再等扫盘

真机反馈：切到「系统安装」那一页就卡住，U 盘一直闪（在扫盘），等很久也扫不到 U 盘里的镜像。

**根因（两处叠在一起）**：

1. `install.js` 的 `load()` 里 `Promise.all([... fs.exec(EXEC, ['images']) ...])` —— 页面 `render()`
   要等这三个 exec **全部**返回才画出来；而 `images` 会 mount 每个分区 + 对整个 U 盘 `find -maxdepth 3`。
2. `fs.exec` 不带超时 → rpcd 的 `file.exec` 默认 **120 秒**（`RPC_EXEC_DEFAULT_TIMEOUT = 120*1000`）
   到点就把 `g68-install` SIGKILL，`fs.exec` 以 `TimeoutError` reject，被 `.catch(() => [])` 吞掉
   → 页面空白两分钟，最后下拉框显示「没扫到本地镜像」。**"等了很久也没扫到我的 U 盘"就是这个。**

另外 `handleRefresh` 只重扫磁盘不重扫镜像、也没有任何缓存/时间预算。

**修法（前端 + 后端一起改）**：

- **后端 `g68-install images`**
  - 默认**只扫挂载点根目录**（`-maxdepth 1`）：U 盘根目录里的 `*.img` / `*.gz` 秒回；
  - **时间预算 8 秒**（`G68_SCAN_BUDGET` / `--budget N`）：每个根目录的 `find` 都带截止时间，
    超时就 `kill` 掉并**返回已经扫到的部分**（`partial:true`），绝不再拖到 120 秒被 rpcd 杀；
  - `mount` 套 **5 秒超时**（`G68_MOUNT_TIMEOUT`）—— 脏分区/FAT 坏链能把 mount 卡在 D 状态；
  - `--deep` 才是老行为（3 层，慢）；`--cached` 直接吐上次结果（页面秒开用）；
  - 扫描根目录改为「`/proc/mounts` 里外接设备的挂载点 + `/mnt/mediaN` + `/mnt /media /root /tmp`」；
  - 结果写 `/tmp/g68-images.json` 缓存；输出 JSON 变成对象（带 `partial/took/depth/count/roots`）。
- **前端 `install.js`**
  - `load()` 只取「磁盘列表 + 进度」，**不再有 `images`** → 页面立刻渲染；
  - `render()` 之后后台先读 `--cached` 秒填下拉框，再异步扫一遍；扫完自己替换 `<option>`，
    旁边显示「找到 N 个（深度 1），耗时 Xs」，超时被截断会明确提示；
  - 新增 **「重新扫描镜像」/「深扫 3 层」** 两个按钮；「重新扫描磁盘」也顺带后台重扫镜像；
  - 扫描中再点会提示「上一次扫描还在跑」，不会并发叠请求。
- **守卫**：`verify-luci.py` 新增 `check_install_scan()`：`load()` 段里再出现 `'images'` 直接 REJECTED
  （拿 v0.6.2 的 ITB 实测会被拦下来）；后端必须带 `G68_SCAN_BUDGET / --deep / --cached / partial` 锚点。
- **回归测试**（新增两个）：
  - `test-g68-scan.sh` —— 20 项：只扫根目录 / `--deep` 3 层 / `--cached` / 预算内返回且 `partial:true` /
    卡住的 `find` 不会等满 60s / JSON 合法性；
  - `test-install-js.js`（node）—— 20 项：`load()` 只发 list+status、`images` 永远不返回时 `render()`
    仍同步返回 DOM、结果正确塞进下拉框、超时报错不炸页面、`--cached` 秒填、深扫按钮发 `--deep`。

## 2026-12-27 · 构建守卫：`build-luci.sh` 末尾自己跑一遍 `verify-luci.py`

起因：用户刷 v0.4（`spi-luci-v0.4`，两条消息里引用的那个 Release）上板，串口死在这里：

```
Failed to execute /init (error -13)      ← EACCES：cpio 里 /init 是 0644，没 +x
Run /sbin/init … Run /bin/sh …
Kernel panic - not syncing: No working init found
```

拆 `sys-luci-v0.4-g68.itb` 的 cpio 核实（实测数据）：

| 版本 | cpio 里 `init` | `etc/init.d/rcS` | `lib/ld-musl-aarch64.so.1` | `/dev/console` |
|---|---|---|---|---|
| v0.1 ~ **v0.4** | **100644（无 +x）** | 100644 | **缺** | 缺（普通文件都没有） |
| v0.6 / v0.6.1 / v0.6.2 | 100755 | 100755 | 100755 | 字符设备 20600 |

即 v0.4 的 rootfs **两个致命伤**同时在场：`/init` 没有可执行位 → 内核 `execve` 返回
`-EACCES(-13)`（就是日志里那行）；`/sbin/init`（procd，动态链接）因 rootfs 里没有
`/lib/ld-musl-aarch64.so.1` 返回 `-ENOENT`（内核这种不打印错误行，只打印 `Run /sbin/init`），
四条 init 候选全灭 → panic。A 方案 v0.4 是另一个死法（`/dev/console` 不是字符设备 →
`Attempted to kill init`），见 `device/spi-common/cpio-dev-nodes.py` 头注释。

v0.5 起这两处已在 `build-luci.sh` 里加断言、`verify-luci.py` 也会拦（校验脚本对 v0.4 那份
实际产物现在直接 REJECTED，报的就是 `/init 没有可执行位 → error -13`）。

本次补的是**最后一道防线**：以前 `verify-luci.py` 只在 CI 和 `scripts/local-build.sh` 里跑，
谁直接调 `build-luci.sh` 就不校验。现在 `build-luci.sh` 打完 ITB 自己跑一次，不通过就 `die`
（调试可 `G68_SKIP_VERIFY=1` 跳过）。产物字节不变，只是多一道闸。

## 2026-12-26 · v0.6.2：**root 口令默认为空**（+ 登录页写明"密码为空"）

微调，不改架构、不重编内核（用 `--from-itb` 基于 v0.6.1 的 ITB 重打）：

- `luci-rootfs.py`：`--root-pass` 默认值 `g68rescue` → **空**；空口令时 `/etc/shadow` 写成
  `root::19000:0:99999:7:::`（与 OpenWrt 出厂镜像一致，rpcd/ubus `session login` 接受空口令 → LuCI 能登录）。
  要口令仍可在构建期 `G68_ROOT_PASS=xxx`（`build-luci.sh` 会原样传下去）。
- `build-luci.sh`：`root-pass=` / `meta.txt root_pass=` 如实写（之前硬编码回退 `g68rescue`，
  空口令会被写回成旧口令 → 口径不一致）。新增变量 `RP=${G68_ROOT_PASS-}` 统一传参。
- **LuCI 登录页**写清提示（覆盖文件，已随 rootfs 打包）：
  - `files/usr/share/ucode/luci/template/themes/bootstrap/sysauth.ut`（当前主题 bootstrap）
  - `files/usr/share/ucode/luci/template/sysauth.ut`（非 bootstrap 兜底）
  文案：**首次登录：账号 root，密码为空 —— 密码栏留空，直接点下面的「Log in」即可。**
  注：bootstrap 的 `sysauth.js` 是把 `section > *` 直接搬进弹窗，所以提示必须放在 `<section>` 内
  （放在 `<section>` 外面会被 `section hidden` 藏掉）。
- 串口 banner / `:8081` 命令行页说明 / PORTS.md / README / 发布说明 里的 `root / g68rescue`
  统一改成"账号 root，密码为空"。
- `verify-luci.py` 新增守卫 `check_root_pass()`：
  `/etc/shadow` 的 root hash 空 ⇔ `/etc/g68-release` 的 `root-pass=` 空（不一致直接红）；
  两个 `sysauth.ut` 必须带「密码为空」提示（覆盖文件丢了会红）。PASS 输出里会打印
  `root 口令: 空（账号 root，密码栏留空直接登录）`。
- 注意：`dropbear`(SSH) 默认拒绝空口令登录；要 SSH 就先在 LuCI 里设口令或构建期给 `G68_ROOT_PASS`。

## 2026-12-26 · v0.6.1 增强：`build-luci.sh --from-itb`（只换 rootfs，内核/dtb 从上一版 ITB 抽）

对应 TODO 里的 P0（`docs/TODO-ci-reuse.md`）。只改 LuCI 页面 / `g68-install` / rootfs 配置时，
**不用编内核、不用 40 GB build_dir**，几十秒出一个新 `sys-luci.itb`：

```bash
bash device/spi-luci/build-luci.sh --from-itb <上一版 sys-luci.itb> <输出目录>
# 或
bash scripts/local-build.sh luci-from-itb <上一版 sys-luci.itb>
```

- 新增 `device/spi-luci/fit-extract.py`：**纯 Python 解析 FIT(FDT)**，抽出 `Image.gz` / `dtb` /
  `ramdisk`（支持内嵌 `data` 与外置 `data-position/data-size`），不依赖 `mkimage`/`dumpimage`
- `build-luci.sh`：`--from-itb` 模式下跳过内核构建目录查找，直接抽内核与 dtb，其余（rootfs 拼装、
  `/etc/g68-fit.env` 两遍收敛、16 MiB 窗口断言、meta.txt）完全不变
- 用 v0.6.1 真产物验证：抽出的 `Image.gz`(6,699,179) / `g68.dtb`(65,720) **sha256 与 CI 产物一致**；
  重打 FIT 的 kernel@248+6699179、dtb@6699680+65720 与 CI `meta.txt` 逐项相同；
  整包 12,980,121 B vs CI 12,980,117 B（差 4 字节，仅 `/etc/g68-release` build commit 与
  `/etc/shadow` salt）；rootfs 其余 852 条目内容完全一致；`verify-luci.py` PASS；二次构建 57 秒

## 2026-12-26：本地镜像写入分两种情况（省内存 / 防自杀）

`run_image()` 对"本地镜像文件"先看**源文件在哪块盘**（`df -P` + `/sys/class/block` 归一成整盘名）：

- **源盘 == 目标盘**（把装着镜像的 U 盘本身选成目标盘）→ 仍然**先整份 `cp` 到 `/tmp`**，
  再从副本 `dd`（否则边读边写自己，镜像必坏）。
- **源盘 ≠ 目标盘**（镜像在 U 盘 `sdb`，目标是 `sda`）→ **直接流式读**，不拷 `/tmp`。
  `/tmp` 是 tmpfs 只有内存一半，几百 MB 的 gz 根本放不下（原来会直接 FAIL）；
  而且从另一块盘读不存在边读边写自己的问题。
- 认不出源盘（`overlay` / `tmpfs` 这类）→ 保守走拷贝分支。

回归测试 `test-g68-image.sh` 扩到 **10 项全 PASS**：拷贝分支 5 项 + 源文件不被改动 +
流式分支 4 项（字节数、日志、没产生 /tmp 副本）。

## 2026-12-26 真机验证记录（用户实测，B 方案 v0.6）

| 步骤 | 结果 |
|---|---|
| `SPI-full-luci-v0.6-g68-32MiB.img.gz` 解压成 32 MiB `.img` → `RKDevTool.exe` **强制按地址**写 SPI NOR `0x0` | ✅ |
| 不插可引导盘冷启：U-Boot 自动循环扫描 `usb → mmc0 → nvme → dhcp`，全失败 → **落到 SPI `0x200000` 的应急系统** | ✅ |
| 起来后自动 DHCP 拿 IP；LuCI 后台（root / `g68rescue`）能登录 | ✅ |
| LuCI「系统安装」用 **http://** 载入 `.img.gz` 整盘写入 U 盘 `/dev/sda` → 重启能从该 U 盘启动 | ✅ |
| 「写入现成系统镜像」来源选 **U 盘本地文件**（`cp /tmp` → `dd`） | ⚠ 真机未走通，目前只有 http 路径确认可用（成因待查） |

待查方向：`/tmp` 是 tmpfs（≈内存一半），大 gz 可能 `cp` 就 ENOSPC；也可能是页面没扫到文件。
改进思路：**只有源文件所在块设备 == 目标盘时才拷 `/tmp`**，源盘是另一块盘时直接流式读，
既省内存又不存在边读边写自己的问题。

## v0.6 之后（2026-12-26，版本号不变）：修 pack job 失败（verify-full.py 搬家漏掉）+ 加前置自检

- **`pack-luci` job 失败根因**：`device/spi-system/` 删掉时，`verify-full.py` 没跟着搬到
  `device/spi-common/`，而 `pack-full.sh` 第 27 行还在调用 `python3 $here/verify-full.py`
  → 镜像其实已经拼好，卡在校验那步（python 打开不存在的文件，退出码 2），
  所以 artifact 里有 `SPI-full-luci.img` 但缺 `sha256sums`、Release 也没发。
  现已把 `verify-full.py` 放回 `device/spi-common/`（内容从 `4025e71` 取回，布局断言未改）。
  本地用该 run 的 artifact 复跑 `pack-full.sh` → PASS。
- **新增 `device/spi-common/preflight.sh` + workflow `preflight` job**（三个编译 job 都
  `needs: preflight`，几十秒）：workflow / 脚本里引用的 `device/**` 文件必须存在、`$here/`
  同目录引用必须存在、全部 `.sh`/`.py` 过语法自检。以后再漏文件不会白跑 55 分钟编译。
  已验证：去掉 `verify-full.py` 时 `preflight.sh` 立刻报 2 项 FAIL 并 rc=1。

## v0.6 之后（2026-12-26，版本号不变）：清理 A 方案 + 烧录页说明 + 本地镜像扫描修复

**真机结论**：v0.6（`sys-luci.itb` sha256 `2248201…bbbdf5`）→ LuCI「系统安装」→ 选
`/dev/sda`（15GiB U 盘）→ 写入现成镜像（http 拉 `immortalwrt-…-sysupgrade.img.gz`）→ 100% 成功。
**PCIe / NVMe 未测。**

这一批是**清理 + 文档 + 烧录器易用性**，不改架构、不改版本号：

1. **删掉 A 方案**：`device/spi-system/`（Alpine 最小 initramfs + ttyd + dialog）整体删除，
   存档 tag/Release `spi-fallback-v0.6`（产物 + 源码状态 `4025e71`）。
   公共件搬到 **`device/spi-common/`**：`installer.sh`（只留 `install_core` 库，dialog 向导全删）、
   `cpio-dev-nodes.py`、`kernel-config-enable.py`、`pack-full.sh`。
2. `spi-release.yml`：去掉 `system`/`pack` 两个 job 与 `with_luci` 输入（现在只有
   `uboot` → `luci` → `pack-luci` 三个 job）；Release 发布步骤从 `pack` 挪进 `pack-luci`。
3. **烧录页（LuCI）写明「U 盘里该放什么」**：`.img` / `.img.gz` / `.gz`、大小写都认、
   放根目录或 ≤3 层子目录、页面会把 U 盘分区只读挂到 `/mnt/media*` 再扫、只支持 `http://`。
4. **本地镜像一律先拷到 `/tmp` 再写盘**（用户 2026-12-26 指出的致命风险）：
   选中的文件很可能就在**目标盘**上（同一块 U 盘既当来源又当目标）→ 边读边 dd 写进去的是
   自己刚覆盖的数据，镜像必坏。现在 `run_image()` 对本地来源先 `cp` 到 `/tmp/g68-image.$$`
   （tmpfs，拷的是压缩包原件）、校验大小、卸掉 `/mnt/media*` 只读挂载，再从副本 `dd`（gz 边解压边写），
   写完删副本。`/tmp` 放不下会**先**提示（df 查可用空间，读不出时靠 cp 的 ENOSPC 兜），
   不会碰目标盘。流式写法这两条（wget|gzip|dd）原来只看 dd 的 rc，现在上游失败也会判 FAIL。
   新回归测试 `test-g68-image.sh`（6/6 PASS）。
5. **修「U 盘里的镜像扫不到」**（真机反馈）：
   - 老 `json_images()` 只 glob `/mnt/*.img /mnt/*.img.gz`（**大小写敏感**、只一层目录）→
     `IMG.GZ`、`sub/xxx.img` 都扫不到；rootfs 又没装 block-mount，插 U 盘 `/mnt` 本来就是空的。
   - 现在：`mount_media()` 先把 `/dev/sd*[0-9]`、`/dev/nvme*n*p*`、`/dev/mmcblk*p*` **只读**挂到
     `/mnt/mediaN`（挂不上就跳过），再 `find -iname '*.img' -o -iname '*.gz'`（≤3 层，最多 20 个）。
   - `run_image()` 的 `.gz` 判断改成 `*.[gG][zZ]` —— 之前 `IMG.GZ` 会被当**裸镜像**直接 dd 出去（写坏盘）。
   - `test-g68-install.sh` 桩测试 4/4 通过；另加了 `IMG.GZ` + `sub/UPPER.IMG` 两个用例确认都能扫到。
6. 文档：`README.md` 首页新增「SPI 应急系统（OpenWrt + LuCI）」章节（真机状态 / 产物 / 烧录步骤 /
   v0.6 网络根因），`device/PORTS.md`、`device/spi-luci/README.md`、`device/spi-common/README.md` 全部按
   "只剩一个方案"重写。

## v0.6（2026-12-26）网络：内核内建 RTL8367S 交换驱动（与 A 方案同批修）

B 方案与 A 共用同一个内核 Image，所以 netifd 跑起来也没用 —— 5 个物理网口全在
RTL8367S 后面，`CONFIG_RTL8367B_PHY` 是 `=m`（.ko）而 initramfs 里没有模块，
交换芯片从没被初始化过，`eth0` RX 恒为 0。

改动与 A 一致（A 的 CHANGELOG v0.6 里有完整根因）：
`kernel-config-enable.py` 强制 `SWCONFIG`/`RTL8366_SMI`/`RTL8367B_PHY =y`；
`rtl8367b.c` 读 DT 的 `cpu_port`；`rtl8366_smi.c` 无效 cpu_port 时退化成全口同 VLAN；
DTS `cpu_port = <6>`（SGMII→eth0）；`verify-luci.py` 加内核内建锚点断言
（`realtek,rtl8367s` / `VLAN initialization failed`）。

## v0.5（2026-12-26）修**上板 panic**：`No working init found`（/init 没可执行位 + 缺 musl 加载器）

上板（SPI 直启 sys-luci.itb）卡死，串口日志：

```
Run /init as init process
Failed to execute /init (error -13)
Run /sbin/init as init process
Run /etc/init / /bin/init / /bin/sh as init process
Kernel panic - not syncing: No working init found
```

两个独立的致命 bug（都能单独把系统停在 init）：

1. **`/init`（和 `/etc/init.d/rcS`）没有可执行位** → 内核 `exec` 返回 `-13 EACCES`
   - 根因：`luci-rootfs.py` 的 overlay 用 `shutil.copy2()` 原样搬 git 工作区的权限，
     而这两个文件在 git 里是 `100644`（A 方案是 `install -m 0755` 装进去的，所以 A 没这问题）
   - 修：git 里改成 `100755`；`luci-rootfs.py` 复制后对「etc/init.d/ 下 + 带 `#!` 的」
     统一 `chmod 0755`，并对 `/init` 兜底检查；`build-luci.sh` 加硬断言
2. **rootfs 里没有 musl 动态加载器 `/lib/ld-musl-aarch64.so.1`** → 所有二进制的 `exec`
   返回 `ENOENT`，而内核**对 ENOENT 不打日志**（所以日志里 `/sbin/init`、`/bin/sh`
   只出现 "Run … as init process" 没有报错，直接 panic）
   - 根因：OpenWrt 的 aarch64 包**全是动态链接**，但加载器是 toolchain 产物，
     不在任何 `.ipk` 里（`SKIP_DEPS` 里那句「libc 由内核提供」是错的——内核不提供 musl）
   - 修：`install_toolchain_libs()` 从官方 target rootfs（`armsr/armv8`，同 `libc 1.2.5-r4`，
     构建期比对两边 manifest 保证同一份 musl）里单取 `lib/ld-musl-aarch64.so.1` 装进 rootfs
3. 顺带：**缺 `/lib/libgcc_s.so.1`**（同样是 toolchain 产物，不在 .ipk 里；
   `busybox`/`libz`/`libcrypto` 等 91 个 ELF 的 `DT_NEEDED`）——修 2 之后它会紧接着把
   `/bin/sh` 卡死，一并从同一个 rootfs 包里取
4. **新增 `device/spi-luci/verify-luci.py`**（B 方案以前完全没有产物级守卫，A 有
   `verify-sys.py`）并接进 CI，查：`/init` 与 `etc/init.d/*` 可执行位、
   每个 ELF 的 `PT_INTERP` 存在且可执行、`DT_NEEDED` 共享库齐全、软链接不悬空
   （`/proc /sys /tmp /dev /run` 下的运行期目标放行）、端口锚点 80/8081、`g68-fit.env` 偏移
   - 拿 v0.4 的 `sys-luci.itb` 回归验证：能精确报出上面 1/2/3 三条（不会误报上游的
     0644 hotplug 脚本），修完重打 rootfs 后 PASS
5. `verify-sys.py`（A）也补了 `PT_INTERP` 检查；两个脚本在缺 `mkimage` 的本机上会跳过
   FIT 分量清单检查而不是直接抛异常（CI 里 mkimage 在，照常查）
6. **`/dev/console` 必须是字符设备**（v0.5 补修，见下）：B 的 OpenWrt rootfs 里根本没有
   `/dev/console`，内核 `console_on_rootfs()` 打不开它 → PID 1 的 stdio 是废的 →
   `/init` 的输出全看不到。两个 build 脚本的 `pack_cpio()` 现在都调
   `device/spi-system/cpio-dev-nodes.py` 写真正的字符设备条目；`verify-luci.py` 加断言

> 顺带修的 A 方案（sys-v0.4）上板日志是另一条死法：`Attempted to kill init! exitcode=0x00000000`
> —— A 的 `/dev/console` 在 cpio 里是**普通文件**（CI 上 `fakeroot mknod` 只改数据库、磁盘留空文件，
> 而 `cpio` 在 fakeroot 之外跑），内核把它当 PID 1 的 stdout → `/init` 输出全丢、`exec sh` 立刻 EOF。
> 同一个 `cpio-dev-nodes.py` 一起修掉了，详见 `device/spi-system/CHANGELOG.md` v0.5。

> 注意：B 方案从 v0.2 起就一直带着这两个 bug（v0.2/v0.3/v0.4 的 `sys-luci.itb` 里
> `/init` 都是 `0644`、都没有 musl 加载器），也就是说 B **此前从未真正在板子上起来过**，
> v0.4 的「已跑通」只是静态检查通过。

## v0.4（2026-12-25）端口统一：ttyd 7681 → 8081，与 A 方案一一对应

- 端口表跟 A 对齐：**80 = LuCI**（不变）、**8081 = ttyd 命令行**（原 7681 取消）；
  LuCI「命令行」页 iframe、`g68-fallback` 启动日志、`banner`、`/init` 注释、README 一并改
- 完整端口表见 `device/PORTS.md`（A/B 两套平替方案共用一张表）

## v0.3（2026-12-25）网络秒级兜底 + 装盘向导补全

- **网络：18s 盲等 → 主动探测**。netifd 自己的 `udhcpc` 是 `-t 0`（永不放弃），拿它当
  「有没有 DHCP 服务器」的判定只能干等；现在 `g68-fallback` 自己发探测
  （`udhcpc -n -q -t 1 -T 1 -s <只记租约的回调>`，有载波的网口并行、最多 3 轮 × 1s）：
  - 有人应答 → 等 netifd 配地址（正常 1s 内）；**netifd 慢了就直接用探测记下的租约
    自己 `ip addr add` + `ip route replace default`**
  - 无人应答（≈3s）→ 立刻第一个有载波的口配 `192.168.99.99/24` + 起 dnsmasq
  - **兜底后 2 分钟内每 5s 复探**：一旦发现外部服务器（serverid ≠ 192.168.99.99）→ 立刻
    关掉自带 dnsmasq、撤掉静态地址、改走 DHCP（不在公司/家里的正常网络里乱发 IP）
- **装盘向导补全**（LuCI 安装页）：
  - 新增「写入现成系统镜像」：`g68-install images` 扫 `/mnt /media /root /tmp` 的
    `*.img(.gz)` 出 JSON，页面给 URL 输入框 + 本地文件下拉 → 确认弹窗 → `image <src> <盘> --bg`
  - `status` 增加 `step` / `percent` 字段（`3/6 mount` → 50%），页面画百分比进度条
  - 完成后出现「重启进入新系统」按钮（带二次确认）
  - **修 bug**：无日志时 `percent` 输出空值 → `"percent":,` JSON 非法 → 页面解析直接失败
- **新增「命令行」菜单页**：`menu.d/luci-app-g68-shell.json` + `view/g68/shell.js`，
  把 ttyd(:7681) 内嵌成 iframe → **80 端口单一入口，鼠标点进去**，不用手打端口
  （ttyd 默认不启用 `--url-arg`，`?arg=` 注入不可用）
- **补 `wget`**：OpenWrt 的 busybox 没编 wget，`image <url>` 原来必失败。`luci-rootfs.py`
  SEEDS 加 `uclient-fetch`，并手工补 opkg 的 `Alternatives` 软链
  `/usr/bin/wget → /bin/uclient-fetch`（只有 http，没有 TLS 库）
- **新增桩测试**：`test-g68-fallback.sh`（5 场景 16 项：有服务器/直连无服务器/无载波/
  服务器迟到 8s/有服务器但 netifd 配不上）、`test-g68-install.sh`（list/images/status 的
  JSON 合法性 4 项），本地全绿
- 体积：initramfs 5.58 MiB gz → `sys-luci.itb` 12,322,733 B（窗口 16 MiB，余 4.5 MiB）
- **上板待确认**：shell 页 iframe 跨端口（80→7681）若被 ttyd 的 Origin 校验拦住，
  需在 `etc/config/ttyd` 里把 `check_origin` 关掉

## v0.2（2026-12-25）网络拉齐 A v0.3 + 装盘（CLI + LuCI 页面）

- **网络**：`etc/config/network` 加 `lan2`(eth1)，`99-g68-network` 把所有物理网口都写成 proto dhcp；
  `g68-fallback` 改成「18s 内任一网口拿到地址就打印 URL 结束；都没拿到 → 第一个有载波的口静态
  `192.168.99.99/24` + 起 **dnsmasq**（`--port=0 --dhcp-range=192.168.99.100-200`）给网线直连的电脑自动发 IP」
- **新增 APK**：`dnsmasq`（luci-rootfs.py 的 SEEDS 加 dnsmasq；二进制 334,841 B）
- **安装器**：`build-luci.sh` 把 A 方案的 `device/spi-system/installer.sh` 装成
  `/usr/local/bin/g68-installer.sh`，并把 `/etc/g68-fit.env`（FIT 里 kernel/dtb 的偏移+sha256）
  **两遍收敛**生成 —— 这样 B 也能 `install_kernel` 从 SPI 取内核/dtb
- **`installer.sh` 重构（A/B 共用）**：抽出 `install_core <盘> <boot_uuid> <root_uuid>`（无对话框，
  进度写 `PROGRESS n/6 xxx`，错误码 11/12/13/14/15/20/21/22），A 的 dialog 向导改成调它，
  自检脚本仍全过
- **`/usr/sbin/g68-install`**：非交互 CLI —— `list`（磁盘+分区 JSON）、`install <盘> [--bg]`、
  `image <url|路径> <盘> [--bg]`、`status`（running/progress/exit/log_tail JSON）、`log [n]`；
  `--bg` 用 setsid 脱离 rpcd 进程组，防止 ubus 会话结束后子进程被收走
- **LuCI 页面**（侧栏「系统安装」）：
  `menu.d/luci-app-g68-installer.json` + `rpcd/acl.d/luci-app-g68-installer.json` +
  `www/luci-static/resources/view/g68/install.js`
  —— 列磁盘（型号/容量/分区文件系统）→ 点选 → 点「安装到选中磁盘…」→ 弹窗确认（**默认项是
  「返回（不做任何改动）」**）→ 确认后后台跑 `g68-install install <盘> --bg` → 每 3s 轮询进度与日志
- 体积：initramfs 5.55 MiB gz → `sys-luci.itb` 12,295,701 B（窗口 16 MiB，余 4.4 MiB）

## v0.1（2026-12-25）首次跑通

- `luci-rootfs.py`（下官方 ipk 拼最小 rootfs）+ `build-luci.sh`（kernel.gz + dtb + rootfs → FIT）
- 87 个包 / 691 文件 / rootfs 5.38 MiB gz → `sys-luci.itb` 12,126,997 B
- LuCI（uhttpd 80 / root `g68rescue`）、ttyd(7681)、procd/netifd/rpcd/ubus 齐全
- 修 mkimage 的 `.its` 语法错：`/incbin((…))` → `/incbin/(…)`
