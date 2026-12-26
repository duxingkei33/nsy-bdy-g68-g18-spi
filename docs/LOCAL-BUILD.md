# 本地编译指南（Local Build）

在**自己电脑上**把 G68 SPI 那套东西从源码编一遍，产出与 GitHub Actions 完全相同的三个文件。
CI（`.github/workflows/spi-release.yml`）跑的就是同一串命令——本文每个命令都能在 workflow 里
找到对应步骤，所以本地结果和 CI 产物应当是**功能等价**的（差异只有编译时间戳/FIT 分量 hash）。

---

## 1. 这套系统在编什么（先看清楚，再动手）

**目标产物**（三个文件，`out/` 里）：

| 文件 | 内容 | 大小 | 干嘛用的 |
|---|---|---|---|
| `SPI.img` | 32 MiB SPI NOR 整片：`0x8000` SPL(含 DDR/时钟) + `0x60000` U-Boot proper FIT + 其余 `0xFF` | 33,554,432 | 只烧 U-Boot 那部分（不含应急系统） |
| `sys-luci.itb` | FIT：内核 `Image.gz` + 板级 dtb + OpenWrt 24.10.1 最小 rootfs（含 LuCI） | ≈12.6 MiB | 只换 SPI `0x200000` 处的应急系统 |
| `SPI-full-luci.img` | `SPI.img` + 把 `sys-luci.itb` 打到 `0x200000` | 33,554,432 | **整片烧录用这个**（RKDevTool 写 `0x0`） |

**启动链**：`SPL(SPI 0x8000)` → `U-Boot proper(SPI 0x60000)` → 按 `usb → mmc0 → nvme → dhcp`
轮询系统 → 都没有 → 飞牛 fnOS NVMe 兜底 → **SPI `0x200000` 的应急系统（OpenWrt+LuCI）兜底**。

**两个编译任务（对应 CI 两个 job）**：

1. **U-Boot 线**：iStoreOS 源码（OpenWrt 24.10 分支）+ 设备层 overlay → `package/boot/uboot-rockchip`
   编出 `u-boot-rockchip.bin` → `device/uboot/spi/v2/` 那套脚本重新打包成含 SPL 的 32 MiB `SPI.img`。
2. **应急系统线**：同一份源码树，用**最小 config** 只编内核 `Image` + dtb（不编任何包、不编 rootfs）→
   `device/spi-luci/build-luci.sh` 去 `downloads.openwrt.org` 拉官方 aarch64 ipk 拼 rootfs
   （含 `musl` 加载器 / `libgcc_s`）→ 打 FIT。

> 模板化的 iStoreOS 源码树**只有一份**（`istoreos/`），两条线共用；区别只在 `.config`：
> U-Boot 用 `configs/g68-hybrid.config`（全量设备配置），内核用"只选 nsy_g68-plus 设备"的最小 config。

---

## 2. 机器要求

| 项 | 最低 | 舒服 | 说明 |
|---|---|---|---|
| 系统 | Ubuntu 22.04 / Debian 11+（x86_64） | 同 | WSL2、Docker、实体机都行；**不要用 root 跑 OpenWrt 构建**（会报错，用普通用户 + sudo） |
| 磁盘 | 40 GB 可用 | 60 GB+ | 源码 ~2 GB + `build_dir`（工具链+内核）**30~40 GB**。`df -h` 先看一眼 |
| 内存 | 8 GB | 16 GB | 4 GB 会在内核链接阶段 OOM |
| CPU | 4 核（≈55 分钟） | 8~16 核（≈20~30 分钟） | 全靠 `make -j$(nproc)` |
| 网络 | 能上 github.com + downloads.openwrt.org | | 首次要拉源码、feeds、工具链包（几百 MB） |

**apt 依赖（一次性装好，CI 里就是这个清单）**：

```bash
sudo apt-get update
sudo apt-get install -y build-essential clang flex bison g++ gawk gcc-multilib g++-multilib \
  gettext git libelf-dev libncurses-dev libssl-dev python3 rsync swig unzip zlib1g-dev file \
  wget curl ca-certificates ccache time python3-pyelftools python3-setuptools python3-dev \
  libgnutls28-dev device-tree-compiler bc bzip2 patch perl cpio xsltproc fakeroot u-boot-tools
# 打包 SPL/SPI.img 那步还要交叉编译器：
sudo apt-get install -y gcc-aarch64-linux-gnu
```

---

## 3. 最快的方式：一键脚本

```bash
git clone https://github.com/duxingkei33/nsy-bdy-g68-g18-spi.git
cd nsy-bdy-g68-g18-spi
bash scripts/local-build.sh all        # 全流程，首次 ≈ 55~70 分钟
```

分阶段跑（想一段段看、或者改完东西只重编某一步）：

```bash
bash scripts/local-build.sh preflight   # 仓库自检（引用完整性 + 脚本语法，几秒）
bash scripts/local-build.sh fetch       # 克隆 iStoreOS 源码 + 应用设备层 + 自检
bash scripts/local-build.sh feeds       # feeds update / pin / install
bash scripts/local-build.sh uboot       # 编 U-Boot → out/SPI.img
bash scripts/local-build.sh kernel      # 编内核 Image + dtb（最小 config）
bash scripts/local-build.sh luci        # 拼 out/sys-luci.itb + verify-luci 校验
bash scripts/local-build.sh luci-from-itb prev/sys-luci.itb   # 只换 rootfs：内核/dtb 从旧 ITB 抽（几十秒）
bash scripts/local-build.sh pack        # 合并 out/SPI-full-luci.img + sha256sums
```

脚本里的命令与 `.github/workflows/spi-release.yml` 一一对应（下面第 4 节是逐条等价的手工版，
你想自己敲、或者哪步要改，就照那个来）。

产物在 `out/`：

```
out/SPI.img              out/sys-luci.itb
out/SPI-full-luci.img    out/sha256sums
```

---

## 3b. 只改 LuCI 页面 / `g68-install` → 用上一版 ITB 里的内核（几十秒，**不用 40 GB build_dir**）

`sys-luci.itb` 是 FIT，里面本来就装着 `Image.gz`（内核）+ `dtb` + `rootfs.cpio.gz`。
所以**只改 rootfs 侧的东西**（LuCI 页面、`g68-install`、`/etc/config/*`、`device/spi-luci/files/`）
时，内核和 dtb 直接从上一版 ITB 里抽出来，换掉 rootfs 再打一次 FIT 就行——**内核一个字节都不用编**：

```bash
# 从 Release 下上一版 ITB 当"内核/DTB 源"
curl -sLO https://github.com/duxingkei33/nsy-bdy-g68-g18-spi/releases/download/spi-luci-v0.6.1/sys-luci-v0.6.1-g68.itb

bash scripts/local-build.sh luci-from-itb sys-luci-v0.6.1-g68.itb
# 等价于：bash device/spi-luci/build-luci.sh --from-itb <旧 itb> spi-luci
#        python3 device/spi-luci/verify-luci.py spi-luci/sys-luci.itb
```

需要的东西只有：`u-boot-tools`（`mkimage`）、`device-tree-compiler`（`dtc`）、`cpio`、`python3`、
以及能上 `downloads.openwrt.org`（拉官方 aarch64 ipk，**有本地 cache 第二次是 57 秒**）。
**不需要** iStoreOS 源码树，不需要编工具链，不需要编内核。

抽取用的是 `device/spi-luci/fit-extract.py`（纯 Python 解析 FDT，不依赖 `dumpimage`）：

```bash
python3 device/spi-luci/fit-extract.py sys-luci-v0.6.1-g68.itb --list
# kernel-1  type=kernel   comp=gzip  size=6699179  sha256=a4da6dfd…
# fdt-1     type=flat_dt  comp=none  size=65720    sha256=a15f397e…
# ramdisk-1 type=ramdisk  comp=none  size=6213119  sha256=3bdc82d3…
python3 device/spi-luci/fit-extract.py sys-luci-v0.6.1-g68.itb --out /tmp/x   # 抽出来落盘
```

**验证过（2026-12-26，用 v0.6.1 的真产物）**：抽出来的 `Image.gz`（6,699,179 字节）与 `g68.dtb`
（65,720 字节）与 CI 产物 **sha256 完全一致**；重打的 FIT 里 kernel 偏移 248、长度 6,699,179、
dtb 偏移 6,699,680、长度 65,720 —— 与 CI 的 `meta.txt` 逐项相同；整包 **12,980,121 字节 vs CI
12,980,117 字节（差 4 字节）**；rootfs 里只有 `/etc/g68-release`（带 build commit）和
`/etc/shadow`（口令 salt）不同，其余 852 个条目内容完全一致；`verify-luci.py` PASS。

⚠ **U-Boot / SPL 不在 ITB 里**（在 `SPI.img` 的 `0x60000`）。要换 U-Boot 必须重编并重新
`pack-full.sh`；只是换 rootfs 时，`SPI.img`（32 MiB 基线）原地不动，`pack-full.sh` 一秒重新拼一次即可。

---

## 4. 手工版（等价于 CI，逐条对应）

```bash
# ---------- 0) 拿源码 ----------
cd ~/g68-build                     # 本仓库（nsy-bdy-g68-g18-spi）
C=$(sed -n 's/^commit=//p' upstream.lock | head -1)
[ -n "$C" ] || C=$(git ls-remote https://github.com/istoreos/istoreos.git refs/heads/istoreos-24.10 | awk '{print $1}')
echo "iStoreOS commit = $C"

rm -rf istoreos && git init -q istoreos
git -C istoreos fetch --depth 1 https://github.com/istoreos/istoreos.git "$C"
git -C istoreos checkout -q --detach FETCH_HEAD
git -C istoreos rev-parse HEAD > upstream.commit

sh scripts/apply-device.sh istoreos      # 设备层（overlay-only，包含 u-boot/内核 DTS/内核配置）
sh scripts/selftest.sh istoreos          # 设备层自检

# ---------- 1) feeds ----------
cd istoreos
./scripts/feeds update -a
sh ../scripts/feed-pin.sh . ../configs/feeds.lock
./scripts/feeds install -a
cd ..

# ---------- 2) U-Boot → SPI.img ----------
cd istoreos
cp ../configs/g68-hybrid.config .config
make defconfig
grep -q 'CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y' .config || echo "!! 没选中 G68 设备"
make -j"$(nproc)" tools/install
make -j"$(nproc)" toolchain/install
make -j"$(nproc)" package/boot/uboot-rockchip/compile V=s
cd ..

sh scripts/verify-maskrom.sh istoreos --built        # 产物级守卫：MaskROM 按键链
sh scripts/verify-uboot.sh  istoreos --built         # 产物级守卫：冷启链 / 按键链
bash device/uboot/spi/v2/test-bootcmd.sh
python3 device/uboot/spi/v2/test-config.py
bash device/uboot/spi/v2/build-from-ci.sh istoreos spi-v2-build
mkdir -p out && cp spi-v2-build/SPI-v2-CANDIDATE.img out/SPI.img

# ---------- 3) 内核 Image + dtb ----------
cd istoreos
printf '%s\n' 'CONFIG_TARGET_rockchip=y' 'CONFIG_TARGET_rockchip_armv8=y' \
              'CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y' > .config
make defconfig
cd ..
python3 device/spi-common/kernel-config-enable.py istoreos   # 强制 SWCONFIG/RTL8366_SMI/RTL8367B_PHY=y + INITRD/DEVTMPFS/VFAT/EXFAT
cd istoreos
make -j"$(nproc)" tools/install
make -j"$(nproc)" toolchain/install
make -j"$(nproc)" target/linux/compile V=s 2>&1 | tee ../kernel-build.log
cd ..
# 确认交换驱动是内建（=y）而不是模块：
grep -E '^CONFIG_(SWCONFIG|RTL8366_SMI|RTL8367B_PHY)=' build_dir/target-*/linux-rockchip_armv8/linux-*/.config

# ---------- 4) 应急系统 FIT ----------
bash device/spi-luci/build-luci.sh istoreos spi-luci
python3 device/spi-luci/verify-luci.py spi-luci/sys-luci.itb
cp spi-luci/sys-luci.itb out/sys-luci.itb

# ---------- 5) 合并整片 ----------
bash device/spi-common/pack-full.sh out/SPI.img out/sys-luci.itb out/SPI-full-luci.img
sha256sum out/SPI.img out/sys-luci.itb out/SPI-full-luci.img | tee out/sha256sums
```

> `kernel-build.log` 里的 `CC [M] drivers/net/phy/rtl8367b.o` 表示还是模块（**错**）；
> 必须是 `CC drivers/net/phy/rtl8367b.o`（无 `[M]`，内建）。`verify-luci.py` 也会在
> 内核 Image 里查 `realtek,rtl8367s` 锚点兜底。

---

## 5. 时间预期（4 核 8 GB 参考值，来自 CI 实测）

| 阶段 | 耗时 | 备注 |
|---|---|---|
| 拉源码 + `apply-device.sh` + feeds | **≈ 4 分钟** | 首次；之后本地已有就不用了 |
| `tools/install` + `toolchain/install` | **≈ 20 分钟** | **只在第一次**；本地保留 `build_dir` 就不会重跑 |
| `uboot-rockchip/compile` | ≈ 3~5 分钟 | 改 U-Boot C 代码/DTS 后重编就这个量级 |
| `target/linux/compile`（内核） | ≈ 30 分钟（首次）/ **2~5 分钟（增量）** | 改 DTS / 内核配置后增量很快 |
| `build-luci.sh` 拼 rootfs | **≈ 20~40 秒** | 拉 ipk + 打 FIT，跟内核编译无关 |
| `pack-full.sh` 合并 | 1 秒 | 校验 + sha256 |

**这就是本地比 CI 快的点**：CI 的 runner 是全新 VM，`build_dir` 不保留，于是每轮都要重编
工具链（~20 分钟）+ 全套内核；本地留着 `istoreos/build_dir`，改一行 DTS 重编只要几分钟。

**立刻加速的两招**（可选项，默认没开）：

```bash
# 1) 用 ccache 缓存编译结果（apt 清单里已经装了 ccache）
export CCACHE_DIR=$HOME/.ccache-g68
cd istoreos && make defconfig
sed -i 's/^# CONFIG_CCACHE is not set/CONFIG_CCACHE=y/' .config && make defconfig
# 2) 只编你改的那一块
make -j$(nproc) target/linux/compile       # 内核
make -j$(nproc) package/boot/uboot-rockchip/compile
```

⚠ 千万别 `make dirclean` / `make clean`（会把工具链和内核产物一起干掉，等于回到 55 分钟起点）。

---

## 6. 常见坑

1. **必须在仓库根目录执行**：`apply-device.sh` / `build-from-ci.sh` / `preflight.sh` 都用相对路径。
   `build-from-ci.sh` 还会 `git rev-parse --show-toplevel`——**repo 必须在 git 工作区里**。
2. **`build-from-ci.sh` 要求 `build_dir` 里恰好一个** `*nsy-g68-plus*/u-boot-rockchip.bin`：
   之前跑过别的设备或者有残留多份就直接报错，`rm -rf build_dir/target-*/linux-rockchip_armv8/u-boot-*`
   或 `make package/boot/uboot-rockchip/clean` 后再编。
3. **别用 root 跑构建**：OpenWrt 会检查 `id -u`，root 直接失败。用普通用户 + sudo（apt 那步）。
4. **`make defconfig` 之后要肉眼确认** `CONFIG_TARGET_rockchip_armv8_DEVICE_nsy_g68-plus=y`：
   改 `.config` 时打错一个字符，OpenWrt 会安静地退回默认设备，编出来的东西整台机器都不能用。
5. **磁盘不够的报错长得很怪**（`No space left on device` 出现在链接阶段）。开工前 `df -h`，
   至少留 40 GB。
6. **`sys-luci.itb` 必须 ≤ 16 MiB**（U-Boot 的 `sf read … 0x1000000` 读取窗口）。
   `build-luci.sh` 会断言；超了就得砍 rootfs 里的包或压内核。
7. **别用 `upstream.lock` 里空的 commit 直接 fetch**：`upstream.lock` 在部分分支上是空值
   （CI 成功后由 `main` 回写），空值时脚本会退回 `istoreos-24.10` 分支最新 commit——
   想完全复现某次 CI，就把那个 run 的 `istoreos-24.10@<sha>` 显式传给 `ISTOREOS_COMMIT` 环境变量。
8. **本地编出来的文件跟 CI 的 sha256 不会完全相同**（编译时间戳、FIT 分量 hash 不同）。
   要比对就比"功能锚点"：`verify-luci.py` / `verify-full.py` 的 PASS，以及文件尺寸范围
   （`SPI.img` / `SPI-full-luci.img` 都是 33,554,432 字节，`sys-luci.itb` 约 12.6 MiB）。

---

## 7. 编完怎么用

1. 先在板子上备份 SPI：`dd if=/dev/mtd0 of=/tmp/spi-backup.bin bs=1M`（或 RKDevTool 读回）。
2. `RKDevTool.exe` → Boot 框载入 `rk356x_spl_loader_v1.21.113.bin` 并下载（进 MaskROM 再 Loader）。
3. 切到 **SPINOR** 页 → 以地址 `0x0` 写 `out/SPI-full-luci.img`（整片 32 MiB）。
4. 首次冷启接 TTL（`UART2 1500000 8-N-1`）看启动链；无外部可引导盘时会落到应急系统
   （网页 `http://<板子IP>/` 账号 root / 密码为空，命令行 `:8081`）。
5. 只换应急系统时不用重烧整片：U-Boot 里
   `usb reset ; fatload usb 0:1 0x00c00800 sys-luci.itb ; bootm 0x00c00800`。

---

## 8. 校验清单（编完自己过一遍）

```bash
bash device/spi-common/preflight.sh                       # 仓库自检
python3 device/spi-luci/verify-luci.py out/sys-luci.itb    # /init 可执行 + musl 加载器 + 无悬空链接 + rtl8367s 内建 + cpu_port=6
bash device/spi-luci/test-g68-install.sh device/spi-luci/files/usr/sbin/g68-install device/spi-common/installer.sh
bash device/spi-luci/test-g68-image.sh   device/spi-luci/files/usr/sbin/g68-install device/spi-common/installer.sh
ls -l out/ ; sha256sum -c out/sha256sums 2>/dev/null | head
```

期望：`SPI.img` / `SPI-full-luci.img` 都是 **33,554,432** 字节，
`sys-luci.itb` 在 **12.0~13.0 MiB** 之间（≤ 16 MiB 窗口）。
