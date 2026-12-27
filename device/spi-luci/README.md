# device/spi-luci —— SPI 应急系统（OpenWrt + LuCI）

SPI flash `0x200000` 处的**兜底救援系统**：冷启时 U-Boot 扫不到任何可引导的盘
（usb → mmc0 → nvme → dhcp 全失败）才会落到它。**不动 U-Boot、不动 SPI 分区表**，
就是一个 FIT（kernel `Image.gz` + dtb + rootfs cpio.gz）。

用的是 **OpenWrt 24.10.1 官方 aarch64 ipk 拼出来的最小 rootfs**（不编 OpenWrt），所以自带：

- **LuCI** `http://<板子IP>/`（账号 **root**，**密码为空** → 密码栏留空直接登录；要设口令：构建期 `G68_ROOT_PASS=xxx`）
- 侧栏 **「系统安装」**：把本应急系统装到 U 盘 / NVMe / eMMC，或把现成 `.img/.img.gz` 整盘写入
- 侧栏 **「命令行」** + `:8081` 的 ttyd（`/bin/login`）
- uci / ubus / procd / netifd / uhttpd 全在

## 真机状态（2026-12-26）

| 项 | 状态 |
|---|---|
| RKDevTool 强制按地址把 `SPI-full-luci-v0.6-g68-32MiB.img`（解压后 32 MiB）写到 SPI NOR `0x0` | ✅ **真机验证** |
| 冷启自动循环扫描 usb → mmc0 → nvme → dhcp；**一个外部盘都没找到 → 从 SPI `0x200000` 的应急系统启动** | ✅ **真机验证** |
| 起来后 LuCI 后台能登录（`root` / 口令为空 → 直接登录）、DHCP 自动拿 IP | ✅ **真机验证**（v0.6 当时是 `g68rescue`；v0.6.2 起改空口令） |
| 「写入现成系统镜像」→ **http 拉 `.img.gz`** 整盘写 U 盘 `/dev/sda` → 重启从该 U 盘启动 | ✅ **真机验证（100%，新系统能正常起来）** |
| 「写入现成系统镜像」→ **U 盘本地文件**（页面下拉里选，先拷 `/tmp` 再写盘） | ⚠ 真机只确认 http 路径可用；**v0.6.3 修了「点开页面就卡死/扫不到 U 盘」**（原因见下），本地文件写盘本身仍待真机复测 |
| 「安装本应急系统到磁盘」（GPT + ext4 + extlinux） | ⚠ 逻辑与脚本测试通过，**未真机点过** |
| NVMe / PCIe 目标盘 | ❌ 未测 |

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

**v0.6.7 候选（`2026-12-27` 评估）**

- [ ] **写盘实时刻度进度条（已评估：可行，工作量小）**
  - 板子 busybox `dd` **没有 `status=progress`**（rootfs 里 `strings busybox | grep progress` = 0 命中），
    所以不能靠 dd 自己报 —— 改成**采样**：写盘前记一次 `/sys/block/<disk>/stat` 第 7 列
    （sectors written）基线，后台每 1 秒再读一次，`Δsectors×512` = 已落盘字节；同时可读
    `/proc/<dd pid>/io` 的 `rchar`（dd 从 `gzip -dc` 管道读到的**解压后**字节）做交叉校验。
  - 分母：`.img` = 文件大小；`.img.gz` = gz 尾 4 字节 ISIZE（解压后大小）；
    **http 来源拿不到分母**（没法先探）→ 只显示「已写 X MiB / 速度 / 已用时间」，条做 indeterminate。
  - 输出格式扩一行：`PROGRESS 1/1 write-image 62% 412/660MiB 23MB/s eta 11s`，
    `status_json` 多给 `bytes_done/bytes_total/speed/eta`；前端现有的进度条 + 3 秒轮询直接吃。
  - 顺带修：现在 `1/1 write-image` 的 step 就是 `1/1` → `progress_pct` 算出来 **100%**，
    所以条一上来就满格不动（用户最困惑的就是这个）。改成写盘阶段用字节算百分比。
- [ ] 页面顶部加一条**耗时提示**（「真正写盘会停在 100% 不动，正常 1~5 分钟，别断电」），
  串口 banner 也补一行 `无 DHCP 时直连电脑 → http://192.168.99.99/`。
- [ ] 串口第一段抬头（`/init` 打的 `NSY G68-PLUS SPI rescue system  (OpenWrt + LuCI, B)`）本身也拼上
  `v0.6.x build xxxxxxx` —— 现在版本是在紧跟的 `g68-release` 那几行里（`version=0.6.6`）；banner 早就带了。
- [ ] 用真机复测「U 盘本地镜像 → 写盘」（v0.6.5 已支持地址栏填本地全路径，写盘逻辑未变，
  但**本地文件路径仍未真机跑通一次**）。
- [ ] （可选，**默认不改**）`CONFIG_BOOTDELAY` 2 → 5，把串口打断窗口从 2 秒拉长到 5 秒。
  代价：每次冷启多等 3 秒。**没有 `saveenv`**（构建无 env 存储区），只能重编 U-Boot。
  打断用法见 [`device/uboot/spi/v2/README.md`](../uboot/spi/v2/README.md) 的「串口打断 U-Boot」。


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
| `usr/sbin/g68-install` | 非交互安装 CLI：`list` / `images [--deep] [--cached] [--budget N]`（默认只扫挂载点根目录 + 8s 预算，超时返回已扫到的）/ `install <盘> [--bg]` / `image <url\|路径> <盘> [--bg]` / `status` / `log` |
| `usr/share/luci/menu.d/*.json`、`rpcd/acl.d/*.json` | 侧栏一级菜单「系统安装」「命令行」+ rpcd 权限（`g68-install` exec、日志 read、`reboot`） |
| `www/luci-static/resources/view/g68/install.js` | LuCI 页面：扫盘 → 点选 → 确认擦除（默认光标在「返回」）→ 后台跑 `g68-install … --bg` → 每 3 秒轮询进度/日志；**本地镜像在页面渲染之后后台扫**（`--cached` 秒填 + 异步重扫，不带阻塞） |
| `www/luci-static/resources/view/g68/shell.js` | LuCI 页面：iframe 指向 `:8081` |

## 完整使用说明（上电 → 进后台 → 刷固件）

### 1. 上电

SPI 里的应急系统是**兜底**：冷启时 U-Boot 按 `usb → mmc0 → nvme → dhcp` 找可引导系统，
**一个都找不到**才会落进它（这时串口会打印）：

```
NSY G68-PLUS SPI rescue (OpenWrt + LuCI) v0.6.6  build 5666024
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
4. 等下面「进度 / 日志」跑完 → 出现「重启进入新系统」按钮，点它。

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
  （板子的 busybox `dd` 没有 `status=progress`）。**真进度条排在 v0.6.7**（见下「待办」）。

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
