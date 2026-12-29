# device/spi-common —— SPI 应急系统的公共件

`device/spi-luci`（OpenWrt + LuCI）构建 / 校验 / 安装都要用的东西，放这里一份，别复制两份：

| 文件 | 谁用 | 作用 |
|---|---|---|
| `installer.sh` | `build-luci.sh` 装进 rootfs 的 `/usr/local/bin/g68-installer.sh`；`g68-install` 加载它 | **安装核心 `install_core`**：GPT（256MiB /boot + 剩余 /）→ mke2fs → 从 SPI 的 FIT 按偏移取内核/dtb（sha256 校验）→ 拷 rootfs → fstab + extlinux.conf |
| `cpio-dev-nodes.py` | `build-luci.sh` 的 `pack_cpio()` | 用纯 Python 重写 newc cpio，把 `dev/console`(c5,1) / `dev/null`(c1,3) 写成**字符设备条目**（CI 上没有 root/fakeroot，mknod 只能留个空普通文件 → PID 1 的 stdout 全丢、`sh` 立刻 EOF、`Attempted to kill init!`，v0.4/v0.5 踩过） |
| `kernel-config-enable.py` | `spi-release.yml` 两个编译 job | 往 iStoreOS 的 `config-6.6` 里加/清内核选项（initramfs 必需项 + **`SWCONFIG`/`RTL8366_SMI`/`RTL8367B_PHY` 强制 `=y`** —— 最小系统没有 .ko，交换驱动必须内建，否则 5 个网口全不通） |
| `pack-full.sh` | `spi-release.yml` 的 `pack-luci` job | 把 U-Boot 的 `SPI.img` 与 `sys-luci.itb` 拼成整片 32MiB 的 `SPI-full-luci.img`（itb 落在 `0x200000`），带大小/偏移校验 |

历史：这几个文件原本在 `device/spi-system/`（A 方案 = Alpine 最小 initramfs）。
A 方案 2026-12-26 停止维护并删除（存档 tag `spi-fallback-v0.6`），公共件挪到这里。
