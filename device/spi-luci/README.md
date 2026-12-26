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
| 「写入现成系统镜像」→ **U 盘本地文件**（页面下拉里选，先拷 `/tmp` 再写盘） | ⚠ **本次未走通/未验证**（真机只确认 http 路径可用；本地文件路径待查，见下方「待办」） |
| 「安装本应急系统到磁盘」（GPT + ext4 + extlinux） | ⚠ 逻辑与脚本测试通过，**未真机点过** |
| NVMe / PCIe 目标盘 | ❌ 未测 |

### 2026-12-26 真机验证记录（用户实测）
1. 取 Release 里的 `SPI-full-luci-v0.6-g68-32MiB.img.gz` → 解压得 32 MiB `.img`；
2. `RKDevTool.exe` **强制按地址**写 `0x0`（整片 32 MiB）→ 成功；
3. 不插任何可引导盘冷启：U-Boot 自动循环扫描各启动目标，全失败后**落到 SPI 里的应急系统** → 正常；
4. 板子自动 DHCP 拿到 IP，浏览器进 LuCI → 正常；
5. 页面「写入现成系统镜像」用 **http://** 载入 gz 固件写到 U 盘 → 写完能启动 → 正常；
   说明"仅 http 路径确认可用"，U 盘本地文件（拷 /tmp 再写）路径本次未验证。

### 待办（下一步要查的）
- U 盘本地镜像路径（本地文件 → `cp /tmp` → `dd`）在真机上的表现：是 `/tmp`（tmpfs，内存一半）
  放不下大 gz、还是页面没列出来、还是别的报错。改进方向：**只有源文件所在盘 == 目标盘时才拷到
  `/tmp`**，源盘是另一块盘时直接流式读（省内存，也不存在边读边写自己的问题）。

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
| `etc/init.d/g68-fallback` | 所有网口都试 DHCP，18s 一个都没拿到 → 第一个有载波的口配静态 `192.168.99.99/24` + 起 dnsmasq 只做 DHCP（`192.168.99.100-200`）→ 网线直连的电脑自动拿 IP |
| `usr/sbin/g68-install` | 非交互安装 CLI：`list` / `images` / `install <盘> [--bg]` / `image <url\|路径> <盘> [--bg]` / `status` / `log` |
| `usr/share/luci/menu.d/*.json`、`rpcd/acl.d/*.json` | 侧栏一级菜单「系统安装」「命令行」+ rpcd 权限（`g68-install` exec、日志 read、`reboot`） |
| `www/luci-static/resources/view/g68/install.js` | LuCI 页面：扫盘 → 点选 → 确认擦除（默认光标在「返回」）→ 后台跑 `g68-install … --bg` → 每 3 秒轮询进度/日志 |
| `www/luci-static/resources/view/g68/shell.js` | LuCI 页面：iframe 指向 `:8081` |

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
