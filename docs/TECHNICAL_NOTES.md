# istoreos-hybrid-g68 · 技术档案（踩坑与实现路径可追溯记录）

> 本文件汇总从 README 剥离的**踩坑记录、功能实现路径、构建守卫与不变量**，供查询与复盘学习。
> 面向普通用户的刷机与使用说明见 [README.md](../README.md)；README 只讲「怎么用」，本文讲「怎么做到、为什么这么做」。
>
> 说明：以下内容按当时排查结论与构建实践记录，含历史事故与修复链；固件行为以当前 Release 与 README 为准。

---

## 一、复位键：依赖链、行为层修复与电源灯反馈（排查记录）

> 这一节记录系统运行时复位键恢复出厂的完整链路、2026-11-29 静默盲区修复经过，以及改用电源灯闪烁反馈的选型过程。

#### 复位键依赖链与守卫（进阶；只想知道怎么用可跳过）

系统运行时按复位键，与刷机时长按进 MaskROM，是**两套互不依赖的链路**：后者只由 U-Boot 在上电瞬间采样 SARADC，**完全不经过内核**；前者要穿过下面四层，任何一层缺失都表现为「按键毫无反应」。

| 层 | 组件 | 作用 | 由哪道守卫锁定 |
|---|---|---|---|
| ① U-Boot（上电瞬间） | `CONFIG_SARADC_ROCKCHIP=y` → `setup_boot_mode()` 写下载标志 `0xEF08A53C` / `BOOT_MODE_REG=0xfdc20200` | 长按上电进 MaskROM，供 RKDevTool 识别 | `verify-maskrom.sh` **源码 / 应用后源码树 / 编译产物三层断言** + `maskrom-guard` workflow |
| ② 内核 ADC 驱动 | `kmod-iio-rockchip-saradc`（连带 `kmod-iio-core`） | 提供 DTS `<&saradc 0>` 所需的 io-channel；缺它 `adc-keys` 永远 `deferred probe`、`/dev/input` 为空 | `selftest.sh` 断言 config 必选 `=y`；`verify-critical.sh` 的 `RESET_KEY` 对 defconfig 后的 `.config` 与最终 `packages.manifest` **各断言一次** |
| ③ 输入设备与键码 | 24.10 内核 builtin `CONFIG_KEYBOARD_ADC`（`adc-keys`）+ DTS `recovery-key`：`linux,code = <KEY_RESTART>`、`press-threshold-microvolt = <1750>`、`keyup = <1800000>` | 把 ADC 采样转成 `button-hotplug` 能识别的按键事件 | `selftest.sh` **正向**（必须 `KEY_RESTART`）+ **反向**（禁止 `KEY_F12` 残留）守卫；`hw-audit.sh` 交叉核对 DTS ↔ 内核配置 |
| ④ 用户态 | `kmod-button-hotplug` + `kmod-input-core` + `kmod-input-evdev` + `base-files` 的 `/etc/rc.button/reset` | `SEEN < 5` 重启、`SEEN ≥ 5` 或 procd 5s timeout 标志触发恢复出厂 | `selftest.sh` 行为层断言（脚本存在 / 投递一致 / 无 `<1s` 分支 / `return 5` / 电源灯双频 + 零裸 GPIO）+ `verify-critical.sh` 全链 `RESET_KEY` 双阶段断言；恢复出厂只清 `/overlay`；恢复出厂只清 `/overlay`，不动固件本身 |

> **SARADC 驱动前提（重要）**：② 内核打包 `kmod-iio-rockchip-saradc` 与 ③ DTS 映射 `KEY_RESTART` 必须同时成立。**早期固件（2026-11-28 之前）两项都不满足**——既缺驱动，键码又是 `KEY_F12`（不在 `button-hotplug` 映射表内），系统运行时按复位键完全无反应，**且无法在线补救**（官方 kmods 源没有 vermagic 精确匹配的 `rockchip_saradc.ko`，内核也未开 `CONFIG_DEVMEM` / `/dev/mem`）；本版本已补齐。若仍在用旧固件又需恢复出厂，请 SSH / TTYD 执行 `firstboot -y && reboot`，或在 LuCI「系统 → 备份/升级 → 执行恢复出厂」操作。
>
> **为什么必须守到最终产物（manifest）**：2026-11-28 的 Release 曾出现「`configs/*.config` 里 `CONFIG_PACKAGE_kmod-iio-rockchip-saradc=y` 确实存在、编译也显示成功，但 `packages.manifest` 里没有这个驱动」——刷入后复位键依旧失效。只查 config 会漏掉「配置写了、包没进镜像」这类静默退化。因此 `verify-critical.sh` 做**双阶段 fail-fast**：`make defconfig` 后查真实 `.config`，收集产物时再查 `packages.manifest`，任一阶段缺 `kmod-iio-rockchip-saradc` 即阻断构建 / 禁止发布。网络生命线、蜂窝能力整体移除、SMSC 以太网 PHY 保留也都由同一套双阶段断言锁定（详见第十节「技术实现」）。

#### 复位键行为层修复（2026-11-29 真机复验）

> **为什么改用户态脚本**：刷入 11.28-r1 后反馈「按复位键不起作用」。SSH 逐层取证显示内核链路**完全正常**——`CONFIG_KEYBOARD_ADC=y`、`CONFIG_ROCKCHIP_SARADC=m`、`kmod-iio-rockchip-saradc` 已加载，`/dev/input/event0` 上报 `EV_KEY / KEY_RESTART(408)` 的完整按下与释放，`button-hotplug → procd → /etc/rc.button/reset` 分发也在工作（短按确实重启、长按确实恢复出厂）。真正的断点在 `base-files` 默认脚本：只在 `SEEN < 1` 重启、`SEEN ≥ 5` 恢复出厂，**1~4 秒既不动作也不反馈**，用户因此误判按键失效。
>
> 本版本投递 G68 定制 `/etc/rc.button/reset`：任何 `<5s` 的按压都执行重启（盲区归零）；`pressed` 时 `return 5` 让 procd 在 5 秒后以 `ACTION=timeout` 回调，落下长按标志并触发 failsafe LED 提示，`released` 时「标志存在 **或** `SEEN ≥ 5`」即恢复出厂（长按判定不再依赖 `SEEN` 精度）；每次动作都写 `logger -t g68-reset`，可用 `logread | grep g68-reset` 复核。恢复出厂命令按基座自适应（iStoreOS 用 `firstboot -y`，OpenWrt 系用 `jffs2reset -y`）。
>
> **守卫**：`selftest.sh` 断言定制脚本存在、与 `files/` 投递逐字节一致、含 `return 5` / `g68_reboot` / `g68_factory_reset`、且**禁止** `<1s` 专属分支；`verify-critical.sh` 的 `RESET_KEY` 扩为 `kmod-iio-rockchip-saradc` + `kmod-button-hotplug` + `kmod-input-core`（fcm 另含 `kmod-input-adc-keys`），在 defconfig 后的 `.config` 与最终 `packages.manifest` **双阶段 fail-fast**；hybrid/DSA 另校验上游 `config-6.6` 的 `CONFIG_KEYBOARD_ADC=y` / `CONFIG_INPUT_EVDEV=y` / `CONFIG_IIO=y`，防跟随上游时静默退化。standalone 无这套脚本，改由 `docs/baseline.sha256` 冻结新文件指纹。

#### 电源灯频率反馈（2026-11-29）

> **为什么用电源灯**：外壳标 `SYS` 的下方灯在四仓 DTS、三份公开 DTS、飞牛 `fn-g18.dtb`、魔改镜像内 DTB、原机 WayOS SPI 备份里**都没有设备树节点**；SoC GPIO 候选 `gpio0 21 / 23 / 18 / 16` 逐脚受控实测（含 `pwmchip1` 两种极性）均不能点亮，判定它不在 RK3568 的 GPIO 上。为避免继续写运行时 GPIO 造成设备失联，本版本放弃第二颗灯，改用**已声明且内核已实证可控**的 `led-power`（上灯 / 电源灯）。
>
> | 按压阶段 | 电源灯表现 | 松开后动作 |
> | --- | --- | --- |
> | 平时 | **常亮**（`default-on`） | — |
> | 按下（未到 5 秒） | **慢闪** 200ms 亮 / 800ms 灭 | 普通重启，**保留全部配置** |
> | 按住满 5 秒（`ACTION=timeout`） | **快闪** 80ms 亮 / 80ms 灭 | **恢复出厂设置** |
>
> 实现只用 `/sys/class/leds/led-power` 的 `timer` trigger（真机 `/proc/config.gz` 实证 `CONFIG_LEDS_TRIGGER_TIMER=y`），**不写 `/sys/class/gpio`、不改 pinmux、不改 DTS、不触碰第二颗灯**。所有 LED 写操作都静默容错，LED 反馈是附加层，绝不会阻断 `reboot` / `firstboot`。同时不再调用 `/etc/diag.sh` 的 `set_state failsafe`，避免它争抢同一颗灯把两档频率覆盖掉。动作前保留 1 秒闪烁，保证短按也能看清一次完整慢闪。
>
> **守卫**：hybrid 系 `selftest.sh` 锁定 `g68_led_mode`、两档 `delay_on/off` 数值、`default-on` 恢复、`led-power` 路径，并**禁止**脚本出现裸 GPIO 写入、diag.sh 的 failsafe 状态函数或引用未声明的 `led-sys`；standalone 无该脚本，由 `docs/baseline.sha256` 冻结脚本指纹。

> **说明**
> - 恢复出厂只清除用户配置（`/overlay`），**不会抹掉固件本身，也不会退回旧版本**；完成后需重新走初始化设置。
> - 旧版固件因 DTS 把该键映射为 `KEY_F12`，系统运行时按复位键**没有任何反应**；新版本已修复，并在 `scripts/selftest.sh` 加了正向 + 反向守卫（必须为 `KEY_RESTART`、禁止 `KEY_F12` 残留），防止上游更新把它改回去；`verify-critical.sh` 另对 `kmod-iio-rockchip-saradc` 做 config / manifest 双阶段断言，防止「配置写了、产物漏包」导致驱动实际没进镜像。
> - **MaskROM 与恢复出厂互不冲突**：前者是上电瞬间 U-Boot 的行为，后者是 Linux 系统运行时的行为；因此刷机流程（第五节）保持不变。
> - 判断依据见 G68 定制 `/etc/rc.button/reset`：`SEEN < 5` 重启、`SEEN ≥ 5`（或 5s timeout 标志）恢复出厂；每次动作都会写日志，复核命令 `logread | grep g68-reset`。
> - **旧版固件刷入后不要反复按 2~4 秒**：那正是默认脚本的静默盲区；本版本已消除，若仍在用旧固件请按住满 5 秒再松开，或直接 SSH 执行 `firstboot -y && reboot`。

> 本节是新旧版本差异最容易被忽略的地方，请按序号操作。

1. **耐心等待首次启动（约 1~3 分钟）。** 首次开机会创建 `rootfs_data` 文件系统并执行初始化脚本，期间网口灯可能闪烁、页面暂时打不开，属正常现象；**不要在此阶段断电或反复重启**。
2. **进入初始化向导。** 浏览器访问默认网关（通常 **`http://192.168.100.1`**，或在电脑命令行执行 `ipconfig` / `route -n` 查看默认网关）→ 按 iStoreOS 向导完成设置，并**第一时间修改 root 密码**。
3. **先确认 LAN，再接 WAN。**
   - 电脑接任意 LAN 口，应能自动获取 `192.168.100.x` 地址并打开管理页——**能打开管理页，说明交换机驱动、用户态 `swconfig`（应用 VLAN）与 LAN/DHCP 都已正常工作**（旧版“只能当交换机、拿不到 IP”的问题即出在此环节，新固件已修复；若新版仍拿不到 IP，按[第九节 FAQ](#九常见问题) 的 `swconfig` 排查项核对 `packages.manifest`）。
   - 再把上级路由 / 光猫的网线接到 **WAN 口**，WAN 默认 DHCP 获取地址；如需 PPPoE，在网络 / 向导中改为拨号并填入账号密码。
4. **核对网口物理对应。** 逐一插拔网线，确认哪个口是 WAN、哪些是 LAN，并在网络接口页观察连接状态；LAN 口之间应能互相通信，WAN 口不应出现在 br-lan 网桥中。
5. **验证外网与软件源。** 在“系统 → TTYD / SSH”执行 `ping -c3 223.5.5.5 && opkg update`，全通即表示网络与软件源正常。
6. **验证 MaskROM 能力（可选）。** 下次需要刷机时，用第五节的长按 Reset 流程验证一次即可；平时不必反复进 MaskROM。
7. **完成配置后备份。** 系统 → 备份/升级 → 生成配置备份并妥善保存，便于日后恢复。
8. **SMB 服务默认已配好，开箱即用。** 固件内置 `samba4-server` 与 `ksmbd-server` 两套 SMB 服务端，二者都监听 TCP **445** 端口，同时自启会争用端口。已通过首次启动脚本默认**启用 samba4、禁用 ksmbd 自启**，无需手动干预即可使用 SMB 共享。若确需改用 ksmbd：在「系统 → 启动项」中禁用 `samba4`、启用 `ksmbd` 并重启即可，SMB 文件共享功能本身不受影响。
9. **菜单说明**：首页（QuickStart）固定为左侧第一项，网络向导（NetworkGuide）紧随其后；独立的“设置向导”（`luci-app-netwizard`）与多余的“管理面板”（Dashboard）已移除，不影响网络向导配网功能；服务菜单中 `wol` 显示为“网络唤醒”、`wolplus` 显示为“网络唤醒++”，便于区分。**蜂窝能力已整体移除**：`configs/g68-hybrid.config` 显式关闭全部 32 个蜂窝 / 短信 / 拨号包（`luci-app-sms-tool`、`luci-app-modem`、`modemmanager`、`luci-proto-*`、`libqmi`/`libmbim`、`uqmi`/`umbim`、`wwan`、`quectel-CM-5G` 等），固件不含任何 4G/5G/短信功能；`menu.d` 覆盖 + 首次启动脚本注释 controller 作为纵深兜底，防止上游意外带回时 Modem 菜单露出。**注意**：`kmod-phy-smsc` / `kmod-usb-net-smsc95xx` 是 SMSC 以太网 PHY 驱动（名字含 sms 但与蜂窝无关），予以保留并由守卫反向锁定。服务菜单中两个“网络共享”已区分：`samba4` 显示为“网络共享++”，`ksmbd` 保持“网络共享”。
10. **常见误区**：
   - 只接了 LAN 口、没接 WAN → 能进管理页但上不了外网，属正常，接好 WAN 即可。
   - 上级路由 LAN 口与本机 LAN 同为 `192.168.100.x` → 地址冲突，先在向导里把本机 LAN 改到其它网段。
   - 网口按 SGMII 1000 Mb/s fixed-link 工作（真机实测）→ 规格如此，不是故障。

---

## 二、技术实现（进阶）

<!-- 2026-11-29 电源灯双频反馈 --> 复位键的**可视反馈**同样受守卫：hybrid 系 `selftest.sh` 锁定 `led-power` 的慢闪 200/800ms（重启）与快闪 80/80ms（恢复出厂）、`default-on` 恢复路径，并禁止裸 GPIO 写入与 diag.sh 的 failsafe 状态函数争抢；standalone 由 `docs/baseline.sha256` 冻结脚本指纹。该实现零 GPIO 操作、零 DTS 改动，跟随上游时只允许「重建并复验」，不得退回无声按压。

<!-- 2026-11-29 复位键行为层守卫 --> 系统运行时复位键除了「驱动链齐备」，**行为层**同样受守卫：`selftest.sh` 锁定定制 `/etc/rc.button/reset`（消除 1~4s 静默盲区、5s timeout 双触发长按判定、每次动作写 `g68-reset` 日志），`verify-critical.sh` 的 `RESET_KEY` 覆盖 `kmod-iio-rockchip-saradc` / `kmod-button-hotplug` / `kmod-input-core` 全链并做 config + manifest 双阶段断言；standalone 由 `docs/baseline.sha256` 冻结脚本指纹。跟随上游是「重建并复验」，不是守卫退化。

#### 关机（poweroff）真正断电修复（2026-12-12，hybrid-full）

**问题**：同硬件下群友飞牛固件能 `poweroff` 断电，本系列 OpenWrt 执行后只停机、风扇/电源不断。

**取证（全程只读，未执行关机/刷机）**：

| 证据 | 结果 | 含义 |
| --- | --- | --- |
| 真机 `/proc/kallsyms` | 有 `rk808_power_off`、`rk8xx_shutdown`、`devm_register_sys_off_handler`、`register_sys_off_handler` | 内核**已编译** poweroff 代码，缺 CONFIG 不是根因 |
| 运行期 DT `/i2c@fdd40000/pmic@20/` | 存在 `rockchip,system-power-controller` | DTS 前提满足 |
| 真机 `dmesg` | `rk8xx-i2c 0-0020: Failed to set masks in 0xf9: -6` → `error -ENXIO: Failed to add irq_chip` | PMIC INT 中断注册失败 |
| 飞牛固件 DTB（`/leds`↔PMIC 交叉核对） | PMIC 节点同样是 `rockchip,rk809`、中断 `GPIO0_A3`、`pmic-reset-func=0`、`not-save-power-en=1` | 硬件描述一致，差异不在 DTS |
| Linux 6.6 `drivers/mfd/rk8xx-core.c` | `devm_regmap_add_irq_chip()` 失败即 `return dev_err_probe(...)`；poweroff handler 注册在其**之后** | 根因：probe 提前返回，poweroff handler 从未注册 |

**根因链**：本机 RK809 的 INT 脚未按 DTS 接到 GPIO0_A3 → `regmap_add_irq_chip` 写掩码寄存器 `0xf9`（RK817_INT_STS_MSK_REG0）返回 `-ENXIO` → `rk8xx_probe()` 致命返回 → 后面的 `devm_register_sys_off_handler(SYS_OFF_MODE_POWER_OFF_PREPARE, ..., rk808_power_off)` 被跳过 → 内核无 poweroff handler → `poweroff` 只停机不断电。飞牛固件用厂商 BSP 内核，对 IRQ 失败的处理不同（不掐断 probe），所以同样硬件能关机。

**修复（`device/kernel-patches/916-rk8xx-keep-poweroff-on-irq-chip-failure.patch`）**：把 `if (ret) return dev_err_probe(...)` 改为 `dev_warn(...)` + `rk808->irq_data = NULL`，让 probe 继续走到 poweroff handler 注册。依据：`regmap_irq_get_domain(NULL)` 源码明确返回 NULL 安全，`devm_mfd_add_devices(..., NULL)` 仍注册 regulator/clkout/rtc 等基础 MFD 子设备，只是 IRQ 驱动的 pwrkey / RTC alarm 无中断（本机本来就没有该中断，零退化）。**关机本身只需经 I2C 写 RK817_SYS_CFG(3) 的 DEV_OFF 位，不依赖 PMIC 中断**。对中断正常的板子：不触发失败→无警告→行为完全不变。

**防退化**：`verify-poweroff.sh` 三层守卫（DTS 锚点 / 补丁降级语义 / 对 6.6 源码 `git apply --check`）+ `hw-audit.sh` H10 + `selftest.sh` 关键补丁 916；接入 `build.yml`。内核升级导致 `rk8xx-core.c` 上下文变化、补丁无法干净应用时主动失败，提示重新适配，绝不静默产出「关不了机」的固件。

**验证**：`916` 补丁对上游 v6.6 `rk8xx-core.c` `git apply --check` 通过，应用后确认 `irq_data=NULL` 降级分支正确；三层守卫本地实测全 `[OK]`。真机刷入后的断电效果仍需用户刷入 `hybrid-full` 构建产物实测（本次未刷机、未改真机）。

### 10.1 为什么叫“杂交”（Hybrid）

不在 iStoreOS 里维护长期分叉的内核 / 设备树；设备层以**整文件 overlay** 交付，上游升级时冲突面最小。

### 10.2 关键机制

- **长按 Reset → MaskROM**：SPL 阶段读 SARADC 通道 0；按住 Reset 上电即写 BROM 下载标志并复位，RKDevTool 直接识别 MaskROM 设备。u-boot 以 overlay-only 覆盖 `src/`，并由三层断言（`download key pressed` / `adc_channel_single_shot` / `BOOT_MODE_REG=0xfdc20200`）守护。
- **官方基准去重**：每轮构建以官方 defconfig / manifest 为唯一基准，同名 / 同文件 / PROVIDES 冲突项自动注释并回写，保证上游更新后重建可预期。
- **Feed 防漂移（fail-fast）**：滚动 feed 锁到已验证提交（`configs/feeds.lock`），同名包的生效来源统一声明（`configs/feed-precedence.txt`，如 `sing-box` 固定取 `small`）；构建时用 `feed-pin.sh` 固定提交、`feed-sources.sh` 删除其他 feed 的同名链接并重装校验，`dep-guard.sh` 在 `make defconfig` 后遍历所有选中包的版本化依赖做秒级校验。上游 packages 的旧版 `sing-box` 抢占链接、HomeProxy 要求 `>=1.15.0_alpha10` 导致“编译 3 小时后才失败”的问题因此被提前拦截。
- **只交付 squashfs**：`configs/g68-hybrid.config` 显式关闭 `CONFIG_TARGET_ROOTFS_EXT4FS`、保留 `CONFIG_TARGET_ROOTFS_SQUASHFS=y`，并在 `make defconfig` 后二次压回校验；收集产物时拒绝任何 `*-ext4*.img.gz`。ext4 不压缩（未压缩 rootfs 树约 691 MiB，塞不进 500 MiB 分区），squashfs 压缩后约 100 MiB，故只发布 squashfs 镜像。
- **Go 工具链放宽**：`ddns-go` / `xray` / `sing-box` 等 small feed 的 Go 包要求 Go >= 1.25（早期失败日志：`go: go.mod requires go >= 1.25.0 (running go 1.23.12)`）。`build.yml` 把 `feeds/packages/lang/golang/` 内的 `GOTOOLCHAIN=local` 统一替换为 `auto`，让各包自动获取匹配工具链，并保留「并行编译失败 → `-j1 V=s` 单线程重试」兜底，规避多包并发下载工具链的竞态。
- **文本文件行尾固定为 LF（自检强制）**：`scripts/*.sh`、`configs/*.config`、`.github/workflows/*.yml` 与 `device/files/` 下的脚本必须全部以 LF 存储；`selftest.sh` 第 0.5 节在编译前逐文件扫描 CR 字符并阻断构建。历史上两类事故均由 CRLF 引起：`configs/g68-hybrid.config` 被写成 CRLF 时，行尾 `\r` 让 `grep -qx "CONFIG_PACKAGE_xxx=y"` 全项误报、`make defconfig` 静默丢符号；`scripts/dep-guard.sh` 被写成 CRLF 时，dash 把 `set -u\r` 解析为 `Illegal option`，build 作业在进入编译前直接退出。注意：通过 Git Data API 直接创建 blob 会绕过 git 客户端的行尾规范化，提交前务必核对远程 blob 的真实行尾。
- **中文条件投递**：`g68-i18n` 仅在检测到对应应用已安装时覆盖界面文件。
- **CI 硬件审核**：`hw-audit` 交叉核对 DTS ↔ 内核配置 ↔ 包集（RTL8367S / XPCS / adc-keys / 存储 / WiFi 豁免），缺关键项阻断构建。
- **复位键驱动链双阶段守卫（fail-fast）**：`scripts/verify-critical.sh` 的 `RESET_KEY` 把 `kmod-iio-rockchip-saradc` 与网络生命线、蜂窝移除、SMSC 保留放在同一套断言里，在 `make defconfig` 之后查真实 `.config`、收集产物时再查最终 `packages.manifest`；两个阶段任一缺包即阻断构建 / 禁止发布。`selftest.sh` 另有 DTS 正向（`KEY_RESTART`）+ 反向（禁止 `KEY_F12`）+ config 必选三道静态断言，`hw-audit.sh` 交叉核对 `adc-keys` / `&saradc` 锚点。起因是 2026-11-28 的一次「config 有 `=y`、产物却漏驱动」事故：仅守 config 不足以保证刷入后复位键可用。
- **核心网络包 + 蜂窝移除双阶段守卫**：`scripts/verify-critical.sh` 在 `build` 作业里跑两次——`make defconfig` 之后查真实 `.config`，收集产物时再查最终 `packages.manifest`。两个阶段都做两类断言：① 网络生命线（swconfig 四件套 + dnsmasq-full）必须齐全，缺一秒级失败 / 禁止发布；② 32 个蜂窝包必须全部未选中 / 未进产物，任一被上游 feed 漂移或去重重新带入即失败，同时反向锁定 SMSC 以太网 PHY 驱动不被误禁。`selftest.sh` §14 复用同一守卫在 config 输入阶段先查一次（清单只维护一份，避免漂移），并断言调用点与脚本本身存在，防止守卫被误摘。
- **网络链路应用后守卫（补丁生效验证）**：`scripts/verify-network.sh` 解决"包齐全但网络死"的盲区。上游每次增量提交都可能改动 `dwmac-rk.c` / rk3568 dts 的上下文，使内核补丁 hunk 静默 FAILED——历史事故 `c6d9bc6` 即 915 补丁 hunk 失败后编译仍"成功"、刷入后 LAN 拿不到 IP。`verify-network.sh source` 在编译后检查打过补丁的内核源码确实含 910（SGMII 支持）、913（fixed-link 强制速率）、915（`pipe_grf` 成员 + `PIPE_GRF_XPCS_SGMII_MAC_SEL` 编程 + `pipegrf` phandle 读取）与 RTL8367S 驱动 overlay；`verify-network.sh dts` 在 prepare 与产物两阶段检查板级 DTS 的 `sgmii-mac-sel`/`pipegrf`/`phy-mode=sgmii`/RTL8367S switch/xpcs 节点。任一锚点缺失即禁止发布。`selftest.sh` 断言脚本存在且 build.yml 挂载点齐全，防被误摘。
- **蜂窝能力整体移除 + Modem 菜单纵深兜底**：主动防线在编译期——`configs/g68-hybrid.config` 用 `# CONFIG_PACKAGE_x is not set` 显式关闭 32 个蜂窝包，由 `verify-critical.sh` 两阶段守卫锁定（见上）。菜单层是纵深兜底：顶级 Modem（带“短信”子项）原是 `luci-app-sms-tool` controller 的 `entry({"admin","modem"}, ...)`，状态页 Cellular Network 原是 `luci-proto-modemmanager` 的 `admin/status/modemmanager`；`zz-hide-modem.json` 用 `menu.d` 后加载覆盖 + `depends.fs` 恒假隐藏这两个节点（`zz-` 排序在 `luci-` 之后）。但 LuCI `build_pagetree` 按 glob 顺序在 menu.d 之后处理 controller/*.lua，且每个文件都会重算 `node.satisfied`，sms.lua 的顶级 entry 无 depends 会把覆盖重算为 true；因此首次启动脚本 `91-g68-hide-modem-entry` 幂等地把该 entry 注释为 Lua 注释，两者配合才真正隐藏（真机 indexcache 实测 `satisfied=false`）。正常固件里这些 controller 随蜂窝包一起不存在，兜底只在上游意外带回时生效。**反向依赖坑（2026-11-23）**：上游 `comgt-ncm` 的 `DEPENDS:=+wwan`、`kmod-usb-serial-option/ipw/qualcomm` 的 `AddDepends(...,+kmod-usb-serial-wwan)`、`luci-proto-ncm` 的 `LUCI_DEPENDS:=+comgt-ncm`、`quectel-timesync` 的 `DEPENDS:=+kmod-usb-serial-option` 会在 `make defconfig` 时把已禁用的末端蜂窝包强制 select 回 `=y`。因此这 10 个源包也必须显式关闭并纳入清单（对全部 feed 的 Makefile 做过反向依赖全量扫描）；仅禁用末端包会导致守卫在 defconfig 阶段 fail-fast（r2 之后的构建曾两次因此中止）。
- **Samba4 标签区分**：`zz-samba4-label.json` 把 `admin/services/samba4` 的 title 覆盖为“网络共享++”，与 `ksmbd` 的“网络共享”区分（两个 SMB 服务都装、共用 445，默认启用 samba4）。

### 10.3 构建流水线

```text
iStoreOS 官方源 (istoreos-24.10)
   │ clone
   ▼
apply-device.sh ──► 设备层注入（DTS / u-boot overlay / 内核补丁 / 分区 / i18n）
   ▼
selftest.sh ──► 静态自检（0.5 行尾守卫 / overlay / defconfig / 补丁 / DTS / 镜像定义）
   ▼
hw-audit.sh ──► 硬件级审核（DTS ↔ kernel-config ↔ 包集 ↔ u-boot defconfig）
   ▼
package-guard ──► 以官方清单为基准去重（同名 / 同文件 / PROVIDES）
   ▼
uboot-check ──► feed-pin 固定提交 → 只编译 u-boot + 三层产物断言
   ▼
build ──► feed-pin 锁定滚动 feed → feed-sources 固定同名包来源
          → defconfig → 关闭 ext4 / 保留 squashfs → dep-guard 依赖版本守卫
          → verify-critical(config) 网络包 + 复位键驱动 + 蜂窝移除守卫（缺包/带回蜂窝秒级失败）
          → 全量编译 → 仅收集 squashfs 镜像 → 分区表校验
          → verify-critical(manifest) 产物包 + 复位键驱动 + 蜂窝移除守卫（缺包/带回蜂窝禁止发布）
          → artifact → Release → 回写 state 锁
```

| 作业 | 职责 |
| --- | --- |
| `check-upstream` | 对比上游 commit 与 `state` 锁，决定是否构建 |
| `prepare` | 应用设备层、静态自检、硬件审核、官方基准去重 |
| `uboot-check` | `feed-pin` 固定提交后独立编译 u-boot，验证 MaskROM 链路 |
| `build` | 固定 feed 提交与同名包来源、defconfig 归一化（关闭 ext4）、依赖版本守卫、核心网络包 / **复位键驱动** / 蜂窝移除三合一双阶段守卫、全量编译、**网络链路补丁生效守卫（source+dts）**、仅接受 squashfs 镜像并校验、发布 Release、回写 `upstream.lock` |

触发方式：`push`（配置变更）、`workflow_dispatch`（手动）、`schedule`（每周检查）、`upstream-watch`（上游变化自动触发）。

### 10.4 仓库结构

```text
device/
  kernel-dts/            G68 内核设备树（SGMII/XPCS、RTL8367S、adc-keys、eMMC）
  kernel-config          内核配置片段（SWCONFIG / RTL8366_SMI / RTL8367B_PHY）
  kernel-files/          内核驱动覆盖（支持 RTL8367S 的 rtl8367b 等，仅内核 6.6）
  board.d/               板级网络映射 02_network_g68（不改上游 02_network）
  kernel-patches/        910/911/913/914/915 内核补丁（915=SGMII MAC select 修复 LAN 拿不到 IP）
  uboot/                 u-boot overlay（boot_mode、defconfig、板级 dts、版本守卫）
  i18n-overlay/          中文覆盖（条件投递）
  files/                 落盘配置与 LuCI 菜单覆盖（zz-hide-modem.json + 91-g68-hide-modem-entry 隐藏 Modem，zz-samba4-label.json 区分网络共享）
  hw-exemptions.txt      硬件豁免清单（如 WiFi）
scripts/                 apply / selftest / hw-audit / verify-maskrom / verify-critical / package-guard 等
  feed-pin.sh            按 feeds.lock 固定滚动 feed 提交（防 main 漂移）
  feed-sources.sh        按 feed-precedence.txt 固定同名包的生效来源
  dep-guard.sh           defconfig 后全包依赖版本一致性守卫（fail-fast）
  verify-critical.sh     网络生命线 + RESET_KEY(saradc) + 蜂窝移除 + SMSC 反向锁定 双阶段守卫（defconfig 后 + 最终 manifest）
  verify-network.sh      网络链路应用后守卫（编译后补丁 hunk 生效 + 板级 DTS 锚点）
configs/
  g68-hybrid.config      完整包配置（含目标 / 设备 / 分区，显式关闭 ext4 rootfs）
  feeds.lock            滚动 feed 的已验证提交
  feed-precedence.txt   同名包生效来源优先级
.github/workflows/       build / maskrom-guard / package-guard / upstream-watch
```

### 10.5 不变量（任何改动都不得破坏）

1. 长按 Reset → MaskROM 链路可用（三层守卫通过）；
2. 包集以 iStoreOS 官方为基准去重；
3. 滚动 feed 锁到已验证提交、同名包来源固定、依赖版本守卫通过（防静默漂移）；
4. 仅交付 squashfs 镜像，ext4 rootfs 始终关闭；
5. 中文条件投递，不产生孤儿菜单；
6. 全量包集（非裁剪版），WiFi 除外；
7. 上游只认 iStoreOS，设备层以 overlay 交付。
8. **文本文件行尾 = LF**：`configs/*.config`、`scripts/*.sh`、workflow 与 `device/files/` 下脚本必须全部以 LF 存储，由 `selftest.sh` 第 0.5 节逐文件扫描 CR 并阻断构建（CRLF 会让 `grep -qx` 自检、`make defconfig` 与 `/bin/sh` 的 `set` 指令失效）；
9. **核心网络包双阶段守卫通过**：defconfig 展开后的 `.config` 与最终 `packages.manifest` 都必须含 swconfig 四件套 + dnsmasq-full；
10. **蜂窝能力保持整体移除 + Modem 菜单隐藏**：config 中 32 个蜂窝包必须全部为 `is not set`（`verify-critical.sh` 两阶段守卫拦截重新引入），SMSC 以太网 PHY 驱动必须保留；`zz-hide-modem.json`（含 `admin/modem` 顶级节点）与 `91-g68-hide-modem-entry` 作为兜底必须投递且内容不被破坏；`zz-samba4-label.json` 保证 Samba4 标签为“网络共享++”。
11. **内核补丁必须真实生效**：编译后打过补丁的 `dwmac-rk.c` 必须含 910/913/915 的应用后代码，板级 DTS 必须含 `pipegrf`/`sgmii-mac-sel`。包齐全 ≠ 网络可用（历史事故：补丁 hunk 静默失败导致刷入后 LAN 全瘫）。
12. **系统运行时复位键恢复出厂链路完整且不退化**：DTS 必须 `KEY_RESTART`（禁 `KEY_F12`）、config 必须 `CONFIG_PACKAGE_kmod-iio-rockchip-saradc=y`、**最终 `packages.manifest` 必须真的含该驱动**；`selftest.sh` 静态三断言 + `verify-critical.sh` config/manifest 双阶段断言任一失配即 fail-fast。上游更新不得摘除守卫挂载点（跟随的是功能更新，不是守卫退化）。
13. **关机（poweroff）真正断电链路完整且不退化**：DTS 的 `&i2c0/rk809` 必须保留 `rockchip,system-power-controller`；`device/kernel-patches/916-*.patch` 必须存在且保持「IRQ chip 初始化失败时降级为 dev_warn 并继续 probe」的语义（不得删除 poweroff handler 注册）；`verify-poweroff.sh` 三层守卫（DTS 锚点 / 补丁语义 / 对 6.6 源码可应用性）+ `hw-audit.sh` H10 任一失败即阻断构建。上游升级内核后若 `rk8xx-core.c` 改动导致 916 无法干净应用，`verify-poweroff.sh` 的 `git apply --check` 会主动失败，提示重新适配——绝不产出「`poweroff` 只停机不断电」的固件。

### 10.6 上游更新不变量如何被守住

`upstream-watch` 每小时比对 iStoreOS `istoreos-24.10` 分支 commit，发现更新即自动触发全量重建。上游改动**不会静默覆盖**本机的网络与 MaskROM 能力，靠的是下面几层守卫；任一层失败即阻断构建、不放行带病 Release：

| 不变量 | 投递方式（为何不被覆盖） | 守卫（何时拦截） |
| --- | --- | --- |
| **网络映射**（4 LAN + 1 WAN，port 6u→eth0 / 7u→eth1） | 独立 `board.d/02_network_g68`，按字母序排在上游 `02_network` **之后**加载；不改上游文件 | `selftest` §7 逐字节比对 + 语法 / 双上联断言；上游改 `02_network` 不影响本文件 |
| **RTL8367S 驱动** | `device/kernel-files/generic/` 整文件 overlay 覆盖上游 `rtl8367b.c` 等 | `selftest` §6 逐字节比对 + `realtek,rtl8367s` 关键字；内核版本非 6.6 时 `apply-device.sh` 直接失败 |
| **VLAN 落地**（用户态 `swconfig`） | config 明确选中 + package-guard `--allow swconfig` 豁免去重 | `selftest` §6 查 config 输入；`verify-critical.sh` 在 defconfig 后与 manifest 各查一次真实包集 |
| **SGMII MAC select**（915 补丁，修 LAN 拿不到 IP） | `device/kernel-patches/915-*.patch` 随每次构建投递 | `selftest` §2 补丁投递齐备 + §1 DTS 锚点；`verify-network.sh source` 编译后确认 `dwmac-rk.c` 真含 `pipe_grf` + `PIPE_GRF_XPCS_SGMII_MAC_SEL` + `pipegrf` 读取（hunk 静默失败即刻阻断，历史事故 c6d9bc6 不再重演）；`dts` 模式确认 `sgmii-mac-sel`/`pipegrf` phandle |
| **长按 Reset → MaskROM** | u-boot overlay-only（4 文件整文件覆盖 + 版本锁 `OVERLAY_BASE`），不用 patch | `verify-maskrom.sh` 三层断言：repo 内容 / 应用后源码树 / 编译产物二进制字符串 + `.config` 寄存器 |
| **系统运行时 Reset 恢复出厂** | DTS `recovery-key` → `KEY_RESTART`（整文件 overlay）+ config 显式选 `kmod-iio-rockchip-saradc`；`adc-keys` 由 24.10 内核 builtin | `selftest.sh` 正向（`KEY_RESTART`）/ 反向（禁 `KEY_F12`）/ config 必选三断言 + `hw-audit.sh` 锚点核对；`verify-critical.sh` 在 defconfig 后的 `.config` 与最终 `packages.manifest` 各断言一次 `RESET_KEY`，缺驱动即阻断构建 / 禁止发布（2026-11-28 漏包事故不再重演） |；另由 `selftest.sh` 行为层守卫锁定定制 `rc.button/reset`，防 1~4s 静默盲区回退；另由 `selftest.sh` 锁定电源灯双频反馈与零裸 GPIO 写入
| **DNS 唯一性**（dnsmasq-full 替代 dnsmasq） | config 显式二选一 | `selftest` §10 + defconfig 检查 + `verify-critical.sh` 三处确认互斥 |
| **蜂窝能力整体移除**（用户决策，不含 4G/5G/短信） | config 显式关闭 32 个蜂窝包（`is not set`） | `selftest` §14 + `verify-critical.sh` 在 defconfig 后与 manifest 各查一次：任一蜂窝包重新出现即失败，同时反向锁定 SMSC 以太网 PHY 驱动不被误禁 |
| **关机真正断电**（RK809 PMIC poweroff） | DTS `&i2c0/rk809` 保留 `rockchip,system-power-controller`；`device/kernel-patches/916-*.patch` 把 `rk8xx_probe()` 里 `devm_regmap_add_irq_chip` 的致命返回降级为 `dev_warn`，让后面的 poweroff handler 注册得以执行 | `verify-poweroff.sh` 三层守卫（DTS 锚点 + 补丁降级语义 + 对源码树 `git apply --check`）+ `hw-audit.sh` H10 + `selftest` 关键补丁 916；内核升级导致 `rk8xx-core.c` 上下文变化时主动失败，提示重新适配补丁 |

> 换言之：上游更新只会带来"重新构建并复验"，任何会让 LAN/WAN、长按进 MaskROM 或系统运行时复位键恢复出厂失效、或把蜂窝能力带回的变化都会在中途 fail-fast，而不是产出一个刷入后拿不到 IP 或带多余蜂窝应用的固件。若上游升级 u-boot 或内核大版本，`apply-device.sh` 的版本守卫会主动报错停下，提示基于新版本重新移植 overlay——绝不带病构建。

---

## 十一、本地构建

```sh
git clone --depth 1 -b istoreos-24.10 https://github.com/istoreos/istoreos.git
sh scripts/apply-device.sh istoreos          # 注入设备层
sh scripts/selftest.sh istoreos              # 静态自检
sh scripts/hw-audit.sh                       # 硬件审核
cd istoreos
./scripts/feeds update -a
sh ../scripts/feed-pin.sh . ../configs/feeds.lock            # 固定滚动 feed
./scripts/feeds install -a
sh ../scripts/feed-sources.sh . ../configs/feed-precedence.txt # 固定同名包来源
# 配置文件与所有 scripts/*.sh 必须为 LF 行尾：CRLF 会让 grep -qx 自检、make defconfig 与 /bin/sh 失效
cp ../configs/g68-hybrid.config .config
make defconfig
# defconfig 会把 EXT4FS 拉回 y，必须二次压回（自动构建已内置此步）
sed -i -E 's/^CONFIG_TARGET_ROOTFS_EXT4FS=y$/# CONFIG_TARGET_ROOTFS_EXT4FS is not set/' .config
sh ../scripts/dep-guard.sh . ../configs/feed-precedence.txt  # 依赖版本守卫
sh ../scripts/verify-critical.sh config .config              # 核心网络包守卫（defconfig 后）
make -j"$(nproc)"
# 编译后确认内核补丁真实生效（hunk 静默失败会让编译仍成功但 LAN 全瘫）
KDIR=$(ls -d build_dir/target-*/linux-rockchip_armv8/linux-6.6.* | head -1)
sh ../scripts/verify-network.sh source "$KDIR"               # 补丁 hunk 应用后守卫
sh ../scripts/verify-network.sh dts device/kernel-dts/rk3568-nsy-g68-plus.dts
```

产物：`istoreos/bin/targets/rockchip/armv8/*nsy_g68-plus*sysupgrade.img.gz`

---

---

> 本文为历史排查与实现记录的可追溯归档。若实现细节与 README / 当前代码不一致，以仓库代码与 Release 产物为准。
