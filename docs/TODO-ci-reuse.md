# TODO · CI 「基线产物复用」优化（自举/增量构建）

> 起因（2026-12-26，用户提的）：现在每轮 CI 都要 55~58 分钟，因为托管 runner 无状态，
> **工具链 + 内核 + U-Boot 每次从零编译**（实测：U-Boot job 37.8 分钟、内核 job 54.6 分钟，
> 其余步骤加起来不到 5 分钟）。
> 提议：把**上一版已经真机验证过的核心产物**固化成"基线 release"，新版本直接从那里引用，
> 只有真的改了对应源码才重编。**内核**也当成一个发布产物。
>
> 本文是**评估 + TODO 清单**，还没动手实现。

> **2026-12-26 决策（用户）**
> - **P0 已做** → `build-luci.sh --from-itb` + `fit-extract.py` + `local-build.sh luci-from-itb`（见 §5，已勾）。
> - **P1/P2 的「Cache / 编译缓存」（ccache、actions/cache）不做**。
> - 以后要做基线复用时，**基线就用上一版 Release 的 32 MiB `SPI-full-luci.img`**（整片那个），
>   **不要**再单独发 `SPI-uboot-only.img.gz` 这种小资产。
> - 有新功能再出 **v0.7**；本次只是 v0.6.1 的增强验证。

---

## 1. 现状：一轮 55 分钟是怎么花掉的（run 51757993595 实测）

| job | 主要耗时步骤 | 耗时 |
|---|---|---|
| U-Boot | `tools/install` + `toolchain/install` + `package/boot/uboot-rockchip/compile` | **37.8 分钟** |
| LuCI | `tools/install` + `toolchain/install` + `target/linux/compile` | **54.6 分钟** |
| merge/pack | 拼 `SPI-full-luci.img` + 校验 | < 1 分钟 |

两个编译 job 各自把 OpenWrt 交叉工具链从源码编一遍（重复劳动 ~20 分钟 × 2）。

## 2. 哪些东西真的每次都"必须"重编？

| 组件 | 现在从哪来 | 真的需要每轮重编吗 |
|---|---|---|
| **DDR init / BL31** | iStoreOS `staging_dir` 里的 Rockchip 预编译 blob（`rk3568_ddr_1560MHz_v1.21.bin`、`rk3568_bl31_v1.44.elf`） | ❌ 现成二进制，不编 |
| **SPL + U-Boot proper** | 源码编译（`device/uboot/overlay/` 改了 4 个上游文件 + 新增板级 dts/dtsi/defconfig） | ❌ 只有 `device/uboot/**` 或 u-boot 上游版本（`OVERLAY_BASE`）变了才需要 |
| **内核 `Image.gz` + dtb** | 源码编译（`device/kernel-dts/` + `device/kernel-config/` + `device/kernel-patches/` + configs） | ❌ 只有内核侧文件变了才需要 |
| **OpenWrt+LuCI rootfs** | **不用编译**：`luci-rootfs.py` 拉官方 aarch64 ipk 拼 | ❌ 从来不用编译，40 秒 |
| **FIT 打包 / 合并 / 校验** | 脚本 | ❌ 秒级 |

结论：**"每轮重编"是 CI 的历史包袱，不是技术必须。**

## 3. 提议评估：可行 ✅，而且不需要新发明

评估维度：

1. **技术可行性：高**。U-Boot 和内核产物都是"输入源码 + 配置 → 输出二进制"的确定性产物，
   加上现成的闸门脚本（`verify-uboot.sh` / `verify-maskrom.sh` / `verify-luci.py` /
   `verify-full.py`）就能判"这份基线还能不能用"。风险点只有一个：**基线产物与当前源码漂移**
   （源码改了但没重编）。对策见 §4 的"变更检测 + manifest"。
2. **收益：非常大**。改 LuCI 页面/`g68-install`：55 分钟 → **1~2 分钟**；
   改内核 DTS：55 分钟 → **10~15 分钟**（还要编工具链）或 **2~5 分钟**（本地，工具链还在）。
3. **风险：可控**。
   - 漂移：用 manifest 记录"这轮产物由哪个 base + 哪些源码 commit 组成"，发布说明里可追溯。
   - 守卫放松：所有 `verify-*.py/.sh` 闸门**原样保留**，对复用的基线也要跑一遍。
   - 缓存过期/被删：Release 资产是长期可用的（GitHub Actions artifact 30 天过期，**不能用 artifact 当基线**，
     必须放 Release）。
4. **成本：**主要是写 ~100 行 CI 逻辑（变更检测 + 下载 baseline + manifest），以及给
   `build-luci.sh` 加 `--from-itb`（约 40 行）。

## 4. 方案设计（三层递进，可分别落地）

### P0 —— `build-luci.sh --from-itb`（本地立刻可用，零 CI 改动）

`sys-luci.itb` 是 FIT，里面已经有：`Image.gz`（内核）、`dtb`、`rootfs.cpio.gz`。
所以**改 LuCI 页面 / `g68-install` / rootfs 配置时，内核和 dtb 直接从上一版 ITB 里抽**：

```bash
bash device/spi-luci/build-luci.sh --from-itb out/prev/sys-luci.itb istoreos spi-luci
# 落盘：mkimage -T flat_dt 拆分（u-boot-tools 已装）或直接解析 FIT 结构，
# 取出 Image.gz + dtb，再和新的 rootfs.cpio.gz 重新打 FIT
```

- 依赖：`u-boot-tools`（`mkimage` / `fdtget`），apt 清单里已有 → **本地 1 分钟出包，不需要 40 GB build_dir**
- 验收：产出的 `sys-luci.itb` 过 `verify-luci.py`（含 `/init` 可执行、musl 加载器、
  `rtl8367s` 内嵌、`cpu_port=6`、≤16 MiB 窗口），尺寸 ±几 KB 与上一版相当
- 现状实测（2026-12-26）：本机 `/tmp/v061/.../sys-luci.itb` 里确实能解出内核（18.16 MiB
  initramfs 条目 853，内核 `Image.gz` 约 6.4 MiB）

### P1 —— 内核当"基线产物"（CI 建议这一步先做）

新增一个**基线 release**（tag 形如 `g68-baseline-<日期>`），资产：

| 资产 | 内容 | 大小参考 |
|---|---|---|
| `kernel-<ver>-g68.tar.gz` | `Image.gz` + `rk3568-nsy-g68-plus.dtb` + `config`（内核 .config）+ `sha256sums` | ~6.5 MiB |
| `spi-uboot-<ver>-g68.img`（32 MiB 整片或 596 KB 的 uboot-only gz） | SPL + U-Boot proper，见 P2 | 33,554,432 / 596 KB |
| `manifest.json` | base tag + 上游 `istoreos commit` + `u-boot 版本` + 各组件 sha256 | — |

CI 侧改动（`.github/workflows/spi-release.yml`）：

1. 新 job `detect-changes`（秒级）：`git diff --name-only <上一个基线 tag>..HEAD` 判断
   → 输出 `need_uboot` / `need_kernel` 两个布尔（`device/uboot/**`、`configs/g68-hybrid.config`
   → uboot；`device/kernel-*`、`configs/*.config`、`u-boot` 无关 → kernel）。
   另外两个显式 override：inputs `uboot_base` / `kernel_base`（填 tag 就强制复用）。
2. `luci` job：`need_kernel=false` 时**跳过编译**，直接下载基线 release 的 `kernel-<ver>-g68.tar.gz`
   解到 `build_dir/target-*/linux-rockchip_armv8/`（`build-luci.sh` 本来就从这儿找 `Image`）。
3. `uboot` job：`need_uboot=false` 时**跳过编译**，直接下载基线 `SPI.img`（SPI.img 是纯 32 MiB 镜像，
   板子烧录不关心它是哪个 run 编的）。
4. 本轮产物记进 `manifest.json`，随 run 上传；`main` 上 publish 时把它一起放进 Release。

预期耗时：**改 rootfs → 2 分钟；改内核 → 12 分钟；改 U-Boot → 14 分钟**（都要算上
工具链首次编译的那 20 分钟；如果再加 P2 的 ccache 缓存能压到个位数分钟）。

### P2 —— 两个编译 job 共用工具链缓存 / ccache（等用户明确同意再做）

- `actions/cache` 缓存 `istoreos/build_dir/host*` 与 `staging_dir/hostpkg`、`$(build_dir)/toolchain-*`：
  两个 job 不需要再各编一遍工具链。
- 开启 `CONFIG_CCACHE=y` + `actions/cache` 缓存 `ccache` 目录（`~/.ccache`，上限 10 GB/仓库）。
- **注意**：用户 2026-12-26 明确说"先不加"。本轮不改。

### 关于"直接从 ITB 抽取" vs "存成 release 资产"

| | 从 ITB 抽 | 存成 release 资产 |
|---|---|---|
| 能拿到 | `Image.gz` + dtb + rootfs（**ITB 里没有 U-Boot**） | 任意 |
| 下载 | 1 个文件（12.6 MiB） | 多 1~2 个文件（kernel tar 6.5 MiB / SPI.img 33 MiB） |
| 解析 | 需要 `mkimage -T flat_dt`/`fdtget`（已有） | 直接解包 |
| 可校验 | 靠 itb 的 sha256 | 靠资产 sha256 + manifest |
| 适合 | **内核 + dtb**（零成本，P0 就干这个） | **U-Boot/SPL**（在 `SPI.img` 的 `0x60000`，不在 ITB 里） |

**结论（给用户的答复）**：
- **内核从 ITB 抽**（你说的这个思路是对的、也最快）→ P0 先做。
- **U-Boot 不在 ITB 里**，它在 `SPI.img` 的 `0x60000`（32 MiB 整片里）。要么整片复用上一版
  `SPI.img`，要么单独发一个 `SPI-uboot-only.img.gz`（≈596 KB，v0.4 那会儿发过）当基线。
- **建议 P1 就是"内核 = 基线 release 资产 + 从 ITB 抽两条路都支持"**，因为 CI 里拉一个
  `kernel-*.tar.gz` 比解析 FIT 更简单、更不容易出错；本地用 `--from-itb` 更省事。

## 5. TODO 清单（按优先级，做完就勾）

### P0（本地体验，先做，1 天内）
- [x] `device/spi-luci/build-luci.sh` 增加 `--from-itb <sys-luci.itb>`：从 FIT 抽 `Image.gz` + dtb，
      新 rootfs 重新打 FIT；`--from-itb` 时不再依赖 `build_dir`
- [x] `device/spi-luci/fit-extract.py`：纯 Python 解析 FDT 抽 FIT 分量（不依赖 mkimage/dumpimage）
- [x] `device/spi-luci/verify-luci.py` 保持原样即可（它校验的是最终 itb）
- [x] `scripts/local-build.sh` 增加 `luci-from-itb <prev.itb>` 子阶段
- [x] `docs/LOCAL-BUILD.md` 补一节 3b「只改 LuCI rootfs 时几十秒出包」
- [x] 本地验证：用 `spi-luci-v0.6.1` 真 itb 抽内核 → 重打 → `verify-luci.py` PASS；
      内核/dtb **sha256 与 CI 产物逐字节一致**，kernel/dtb 偏移与 `meta.txt` 一致，
      整包 12,980,121 vs CI 12,980,117（差 4 字节，仅 `/etc/g68-release` 的 build commit 与
      `/etc/shadow` 的 salt 不同）；第二次（ipk 有 cache）耗时 **57 秒**

### P1（CI 基线复用，主要收益）
- [ ] 新增 `manifest.json` 生成/读取脚本 `scripts/baseline-manifest.py`（base tag、istoreos commit、
      uboot 版本/OVERLAY_BASE、kernel config sha256、各产物 sha256）
- [ ] `spi-release.yml` 增加 `detect-changes` job（`git diff --name-only <base tag>..HEAD`）→
      `need_uboot` / `need_kernel` 布尔；`workflow_dispatch` 增加 `uboot_base` / `kernel_base` 输入
- [ ] `luci` job：`need_kernel=false` → 下载基线 `kernel-*.tar.gz`，解到
      `build_dir/target-*/linux-rockchip_armv8/`，跳过 `target/linux/compile`
- [ ] `uboot` job：`need_uboot=false` → 下载基线 `SPI.img`，跳过 `uboot-rockchip/compile`
      （守卫 `verify-maskrom` / `verify-uboot --built` 仍对下载来的产物跑）
- [ ] 发布基线 release（tag `g68-baseline-<日期>`）：`kernel-*.tar.gz` + `SPI.img`
      （可选 `SPI-uboot-only.img.gz`）+ `manifest.json` + `sha256sums`
- [ ] Release notes 里写明「本版内核/U-Boot 来自基线 <tag>，rootfs/脚本为新构建」，避免"源码==产物"歧义
- [ ] 验收：连续两次 run —— 第一次（无基线）全量；第二次只改 rootfs → 应在 2~5 分钟内成功且
      `verify-full.py` / `verify-luci.py` 全 PASS

### P2（提速，用户说过先不加，等确认）
- [ ] `actions/cache` 缓存 `tools/` + `toolchain/` + `staging_dir/host*`，两个 job 共用
- [ ] `CONFIG_CCACHE=y` + `actions/cache` 缓存 ccache（上限注意 10 GB/仓库）
- [ ] 评估用预编译工具链（musl-cross / 官方 toolchain tarball）替代"从源码编工具链"

## 6. 不做的事（避免踩坑）

- ❌ 用 Actions **artifact** 当基线（30 天过期）→ 必须放 **Release**。
- ❌ 复用基线后跳过守卫脚本（`verify-maskrom.sh` / `verify-uboot.sh` / `verify-luci.py`）→ 不行，闸门必须保留。
- ❌ 让"是否重编"完全自动且无 override → 必须留 `uboot_base` / `kernel_base` 手动强制复用开关。

---

*记录时间：2026-12-26；对应版本：`spi-luci-v0.6.1`（CI run 51951943644, commit `e06b6fa`）*
