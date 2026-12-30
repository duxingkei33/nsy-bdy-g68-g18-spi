# U-Boot 原生刷 SPI Flash（不用 RKDevTool）

> 结论：**可以**。这个 U-Boot 产物里 `sf` 的 `read / write / erase / update` 全都在（还有 `fatload`
> `ext4load` `cmp` `usb start`），所以整片 `.img` 可以完全在 U-Boot 里刷进 SPI NOR，
> 不需要 PC、不需要 MaskROM、不需要 RKDevTool。下面命令都在**本仓产物的字符串里核实过**（见文末"已核实"）。

## 前置

- 要刷的是 **未压缩的整片 32 MiB `.img`**：`SPI-full-luci-v0.6.14-g68-32MiB.img`
  （`.img.gz` **不能**直接 `sf update`，会写进压缩数据 → 变砖。先 `gzip -dc` 解出 `.img`）。
- U 盘：有分区表 + FAT32/ext4，把 `SPI-full-luci-…-32MiB.img` 放根目录。
- 串口 `UART2 1500000 8-N-1`，上电后在 `Hit any key to stop autoboot` 那 2 秒里按回车 → 进 `=>`。
  （或者用 `boot.scr` 自动进脚本，见下节。）

## 方案 A：手动敲命令（最稳，推荐先试这个）

```sh
# 1) U 盘里的整片镜像读进内存（32 MiB → 0x10000000..0x12000000）
usb start
fatload usb 0:1 0x10000000 SPI-full-luci-v0.6.14-g68-32MiB.img
#    U 盘是 ext4 分区就换：ext4load usb 0:1 0x10000000 SPI-full-luci-v0.6.14-g68-32MiB.img

# 2) 擦 + 写（跳过内容相同的扇区；不会碰 0x2000000 以上的 0xFF 区）
sf probe
sf update 0x10000000 0x0 0x2000000

# 3) 回读逐字节核对（sf update **不**自带校验，只做"相同就跳过"）
sf read 0x12000000 0x0 0x2000000
cmp.b 0x10000000 0x12000000 0x2000000
#    必须打印 "Total of 33554432 bytes were the same"

# 4) 重启（当前 U-Boot 在 RAM 里跑，写 SPI 不影响它继续跑）
reset
```

不想用 `sf update` 的话，等价的手工三步（`sf write` **要求先擦**）：

```sh
sf probe
sf erase 0x0 0x2000000
sf write 0x10000000 0x0 0x2000000
sf read 0x12000000 0x0 0x2000000
cmp.b 0x10000000 0x12000000 0x2000000
```

## 只换应急系统（只写 `0x200000` 那一段，更快）

`.itb` 也可以这么刷 —— 只写 FIT 那 12.5 MiB，SPL/U-Boot proper 不动：

```sh
usb start
fatload usb 0:1 0x10000000 sys-luci-v0.6.14-g68.itb
sf probe
sf update 0x10000000 0x200000 0xc774dd          # 0xc774dd = 13071581 字节（这一版 itb 的大小）
sf read 0x12000000 0x200000 0xc774dd
cmp.b 0x10000000 0x12000000 0xc774dd
reset
```

> `sf update` 的 `len` 用**十六进制**（`0xc774dd`）或十进制都行；
> 换版本时把长度换成新 itb 的 `stat -c%s` 值（`printf '0x%x\n' <字节数>`）。顺带说：`sf update` 会按 4 KiB
> 扇区整扇区擦写，所以结尾会带上几个字节的 `0xFF` 填充 —— 那段本来就是填充区，不影响。

## 方案 B：自动刷（U 盘放一个 `boot.scr`，上电即刷）

仓库/Release 里给了 `g68-flash-spi.cmd`（源）和打好的 **`g68-flash-spi.scr`**：

```sh
cp g68-flash-spi.scr /mnt/usb/boot.scr          # 名字必须是 boot.scr（bootflow 只认这个名）
cp SPI-full-luci-v0.6.14-g68-32MiB.img /mnt/usb/g68-flash-spi.img   # 名字必须是这个
```

插上这个 U 盘上电 → bootflow 找到 `boot.scr` → 自动 `fatload` → `sf probe` → `sf update` →
回读 `cmp.b` 校验 → 打印 `G68-FLASH: OK`（串口能看到进度百分比）。脚本自己不会 `reset`，
结果看完自己敲 `reset`。

⚠ 注意：**插着这个 U 盘每次上电都会刷一遍**（内容相同的话 `sf update` 会全部跳过，很快；
但别把这根"刷机 U 盘"和平时用的 U 盘混在一起）。

## 已核实（本仓产物字符串，`SPI-full-luci-v0.6.14-g68-32MiB.img`）

| 命令 | 证据 |
|---|---|
| `sf probe/read/write/erase/update/protect` | U-Boot 帮助文本：`sf update addr offset\|partition len - erase and write 'len' bytes from memory` |
| `fatload` / `ext4load` / `load` | 命令名都在产物里；bootcmd 里就在用 `load nvme 0:${p} … boot.scr` |
| `cmp.b` | 帮助文本 `memory compare` / `[.b, .w, .l, .q] addr1 addr2 count` |
| `usb start` | 有（提示语 `USB is stopped. Please issue 'usb start' first.`） |
| `mtd` 命令 | **没有**（产物里只有 `sf` 帮助里提到 mtd 分区）→ 用 `sf`，别写 `mtd write` |
| env 地址 | `scriptaddr=0x00c00000`、`kernel_addr_r=0x02000000`、`fdt_addr_r=0x12000000`；`0x10000000` 是 bootcmd 读 FIT 用的地址，刷完就 `reset`，占用无副作用 |

## 风险与回退

- 断电/拔盘发生在 `sf erase`/`sf write` 过程中 → SPL（`0x8000`）或 U-Boot（`0x60000`）半写 →
  上电进 **MaskROM**（断电按住 Reset 上电），用 RKDevTool 重刷；或在 U-Boot 里重来一次。
- 别把 `.img.gz` 直接刷；也别往 `0x200000` 之前写小于 32 MiB 的镜像（`sf update` 只动你给的范围，
  所以刷 itb 时**必须**是 `offset 0x200000`）。
- 校验那步（`cmp.b`）请务必看一眼：它不通过就说明写坏了，立刻重刷，不要 `reset` 去试。
