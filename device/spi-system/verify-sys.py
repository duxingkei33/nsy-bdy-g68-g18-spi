#!/usr/bin/env python3
"""校验 sys.itb：必须是 U-Boot `bootm` 能直接吃下的 FIT（kernel + fdt + ramdisk），
并且 ramdisk（initramfs）里带齐 v0.2 安装器要用的东西。

用法: verify-sys.py <sys.itb>
"""
import gzip
import hashlib
import struct
import subprocess
import sys
import zlib
from pathlib import Path

FIT_MAGIC = 0xD00DFEED
READ_WINDOW = 0x1000000  # U-Boot bootcmd: sf read 0x10000000 0x200000 0x1000000

# initramfs 里必须存在的东西（v0.2 网页/串口安装向导）
NEED_ENTRIES = [
    "init",
    "usr/local/bin/g68-installer.sh",
    "usr/local/bin/g68-installer",
    "etc/g68-fit.env",
    "usr/share/udhcpc/default.script",
    "usr/bin/ttyd",
    "usr/bin/dialog",
    "sbin/sfdisk",
    "sbin/mke2fs",
    "sbin/mkfs.ext4",
    "usr/sbin/dnsmasq",
]


def cpio_names(data: bytes):
    """解析 newc cpio，返回 [(name, mode, body)]（只对普通文件保留 body 引用偏移）。"""
    out = []
    p = 0
    n = len(data)
    while p + 110 <= n and data[p:p + 6] == b"070701":
        hdr = data[p:p + 110]

        def f(a, b):
            return int(hdr[a:b], 16)

        mode = f(14, 22)
        fsize = f(54, 62)
        nsize = f(94, 102)
        name = data[p + 110:p + 110 + nsize - 1].decode("utf-8", "replace")
        p += 110 + nsize
        p += (-p) % 4
        body = data[p:p + fsize]
        p += fsize
        p += (-p) % 4
        if name == "TRAILER!!!":
            break
        out.append((name.lstrip("./"), mode, body))
    return out


def dev_nodes(data: bytes):
    """{name: (mode, rdevmajor, rdevminor)}（全条目，用来判 /dev/console 是不是真的字符设备）。

    内核 console_on_rootfs() 会 open("/dev/console") 充当 PID 1 的 stdio。
    initramfs 里 /dev/console 若是**普通文件**（CI 上没有 root/fakeroot，mknod 失败后
    就是这么个空文件）→ 内核不报错、PID 1 的所有输出全进那个文件（串口日志一片空白）
    → 最后 `exec sh` 读空文件立刻 EOF → "Attempted to kill init!"。
    这是 sys-v0.4 上板的真实死因（v0.5 起由 cpio-dev-nodes.py 写字符设备条目）。
    """
    out = {}
    p = 0
    n = len(data)
    while p + 110 <= n and data[p:p + 6] == b"070701":
        hdr = data[p:p + 110]

        def f(a, b):
            return int(hdr[a:b], 16)

        mode, fsize = f(14, 22), f(54, 62)
        rmaj, rmin = f(78, 86), f(86, 94)
        nsize = f(94, 102)
        name = data[p + 110:p + 110 + nsize - 1].decode("utf-8", "replace").lstrip("./")
        p += 110 + nsize
        p += (-p) % 4
        p += fsize
        p += (-p) % 4
        if name == "TRAILER!!!":
            break
        out[name] = (mode, rmaj, rmin)
    return out


def find_initramfs(raw: bytes):
    """在 FIT 里找 ramdisk：从每个 gzip 头尝试解压，取能解出 cpio 的那一段。"""
    pos = 0
    while True:
        pos = raw.find(b"\x1f\x8b\x08", pos)
        if pos < 0:
            return None
        try:
            d = zlib.decompressobj(16 + zlib.MAX_WBITS)
            data = d.decompress(raw[pos:])
            if data[:6] == b"070701":
                return pos, data
        except zlib.error:
            pass
        pos += 1


def dtb_prop_u32(blob, node, prop):
    """从 dtb 里取一个 u32 属性值（只走结构块，不依赖 fdtget/dtc）。找不到返回 None。"""
    if len(blob) < 40 or blob[:4] != b"\xd0\x0d\xfe\xed":
        return None
    off_struct, off_strings = struct.unpack_from(">II", blob, 8)
    p = off_struct
    path = []
    while p + 4 <= len(blob):
        tag = struct.unpack_from(">I", blob, p)[0]
        p += 4
        if tag == 1:  # BEGIN_NODE
            end = blob.index(b"\0", p)
            path.append(blob[p:end].decode("utf-8", "replace"))
            p = (end + 4) & ~3
        elif tag == 2:  # END_NODE
            if not path:
                return None
            path.pop()
            if not path:
                return None
        elif tag == 3:  # PROP
            ln, nameoff = struct.unpack_from(">II", blob, p)
            p += 8
            data = blob[p:p + ln]
            p = (p + ln + 3) & ~3
            nend = blob.index(b"\0", off_strings + nameoff)
            name = blob[off_strings + nameoff:nend].decode("utf-8", "replace")
            if ln == 4 and name == prop and "/" + "/".join(x for x in path if x) == node:
                return struct.unpack(">I", data)[0]
        elif tag == 4:  # NOP
            continue
        elif tag == 9:  # END
            return None
        else:
            return None
    return None


def parse_env(text: str):
    env = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        env[k.strip()] = v.strip()
    return env


def main():
    if len(sys.argv) != 2:
        sys.exit("用法: verify-sys.py <sys.itb | initramfs.cpio.gz>")
    p = Path(sys.argv[1])
    if not p.is_file():
        sys.exit(f"REJECTED: 找不到 {p}")
    raw = p.read_bytes()
    if len(raw) < 64:
        sys.exit("REJECTED: 文件太小")
    # 也允许直接喂 initramfs.cpio.gz（本地没 mkimage 时先验 rootfs 内容）
    is_fit = struct.unpack(">I", raw[:4])[0] == FIT_MAGIC
    if not is_fit:
        if raw[:2] != b"\x1f\x8b":
            sys.exit("REJECTED: 开头既不是 FIT magic 也不是 gzip")
        raw = gzip.compress(gzip.decompress(raw), 1)  # 只为复用 find_initramfs 的扫描
    if len(raw) > READ_WINDOW:
        sys.exit(f"REJECTED: {len(raw)} 字节超过 U-Boot 读取窗口 {READ_WINDOW}" if is_fit else
                 "REJECTED: initramfs 太大")

    if is_fit:
        try:
            out = subprocess.run(["mkimage", "-l", str(p)], capture_output=True, text=True)
        except FileNotFoundError:
            print("[verify-sys] 提示: 本机没有 mkimage，跳过 FIT 分量清单检查（CI 里会查）")
            out = None
        if out is not None:
            if out.returncode != 0:
                sys.exit(f"REJECTED: mkimage -l 失败: {out.stderr.strip()}")
            txt = out.stdout
            need = {
                "kernel": "Kernel Image" in txt and "Architecture: AArch64" in txt,
                "fdt": "Flat Device Tree" in txt,
                "ramdisk": "RAMDisk Image" in txt,
                "config": ("Init Ramdisk:" in txt or "Ramdisk:" in txt) and "Kernel:" in txt,
            }
            missing = [k for k, ok in need.items() if not ok]
            if missing:
                print(txt)
                sys.exit("REJECTED: FIT 缺分量: " + ", ".join(missing))

    # ---- initramfs 内容 ----
    found = find_initramfs(raw)
    if not found:
        sys.exit("REJECTED: FIT 里找不到 gzip 压缩的 initramfs（cpio）")
    ram_pos, ram_data = found
    dnodes = dev_nodes(ram_data)
    for name, want_mode, maj, minr in (("dev/console", 0o020600, 5, 1),
                                       ("dev/null", 0o020666, 1, 3)):
        got = dnodes.get(name)
        if got is None:
            sys.exit(f"REJECTED: initramfs 里没有 /{name}（内核拿它当 PID 1 的 stdio）")
        if got[0] != want_mode:
            sys.exit(f"REJECTED: /{name} 不是字符设备 (mode={oct(got[0])}，期望 {oct(want_mode)})"
                     " —— 普通文件会让 /init 输出全丢、sh 立刻 EOF 退出")
        if (got[1], got[2]) != (maj, minr):
            sys.exit(f"REJECTED: /{name} 设备号 {got[1]}:{got[2]}，期望 {maj}:{minr}")
    entries = {n: (m, b) for n, m, b in cpio_names(ram_data)}
    miss = [n for n in NEED_ENTRIES if n not in entries]
    if miss:
        sys.exit("REJECTED: initramfs 缺条目: " + ", ".join(miss))

    # /init 里的关键行为锚点（网页端口 80 / 命令行 8081 + 直连时 dnsmasq 发地址）
    init_txt = entries["init"][1].decode("utf-8", "replace")
    for anchor in ("ttyd -p 80", "ttyd -p 8081", "dnsmasq --keep-in-foreground", "192.168.99.100,192.168.99.200"):
        if anchor not in init_txt:
            sys.exit(f"REJECTED: /init 里缺少锚点 {anchor!r}")

    # /init 与安装器要可执行
    for n in ("init", "usr/local/bin/g68-installer.sh"):
        if not entries[n][0] & 0o111:
            sys.exit(f"REJECTED: initramfs 里 {n} 没有可执行位 (mode={oct(entries[n][0])})")

    # 动态链接的 ELF：PT_INTERP 指向的加载器必须在 rootfs 里（否则内核 exec 静默 ENOENT）
    for n, (m, b) in entries.items():
        if b[:4] != b"\x7fELF" or b[4] != 2:
            continue
        try:
            phoff = struct.unpack_from("<Q", b, 0x20)[0]
            phentsize, phnum = struct.unpack_from("<HH", b, 0x36)
            for k in range(phnum):
                o = phoff + k * phentsize
                if struct.unpack_from("<I", b, o)[0] == 3:
                    poff, psz = struct.unpack_from("<QQ", b, o + 8)
                    it = b[poff:poff + psz].split(b"\0")[0].decode("utf-8", "replace").lstrip("./")
                    if it and it not in entries:
                        sys.exit(f"REJECTED: {n} 的动态加载器 /{it} 不在 rootfs 里（exec 会 ENOENT）")
        except struct.error:
            continue

    # ---- /etc/g68-fit.env 里的偏移必须真指向 FIT 里的内核/dtb ----
    if not is_fit:
        print(f"PASS: initramfs {len(ram_data)/1048576:.2f} MiB (未压缩), 条目 {len(entries)}, "
              f"设备节点/可执行位/加载器 齐全（仅 rootfs 内容检查，FIT 部分见 CI）")
        return
    env = parse_env(entries["etc/g68-fit.env"][1].decode("utf-8", "replace"))
    for k in ("KERNEL_POS", "KERNEL_SIZE", "KERNEL_SHA256", "FDT_POS", "FDT_SIZE", "FDT_SHA256", "FDT_NAME"):
        if k not in env or not env[k]:
            sys.exit(f"REJECTED: /etc/g68-fit.env 缺 {k}")
    kpos, ksize = int(env["KERNEL_POS"]), int(env["KERNEL_SIZE"])
    dpos, dsize = int(env["FDT_POS"]), int(env["FDT_SIZE"])
    kblob = raw[kpos:kpos + ksize]
    dblob = raw[dpos:dpos + dsize]
    if len(kblob) != ksize or len(dblob) != dsize:
        sys.exit("REJECTED: g68-fit.env 记录的偏移超出 FIT 长度")
    if hashlib.sha256(kblob).hexdigest() != env["KERNEL_SHA256"]:
        sys.exit("REJECTED: g68-fit.env 的 KERNEL_POS 指到的不是内核（sha256 不符）")
    if hashlib.sha256(dblob).hexdigest() != env["FDT_SHA256"]:
        sys.exit("REJECTED: g68-fit.env 的 FDT_POS 指到的不是 dtb（sha256 不符）")
    if struct.unpack(">I", dblob[:4])[0] != FIT_MAGIC:
        sys.exit("REJECTED: FDT 分量开头不是 dtb magic")
    # 交换芯片的默认 VLAN 挂在哪个 CPU 口：必须是 6（SGMII→gmac1/eth0 那条能用的），
    # 7 是 RGMII→gmac0/eth1，那路 stmmac DMA 起不来（eth1 打不开）→ 5 个网口全不通
    _cp = dtb_prop_u32(dblob, "/rtlgsw@0", "cpu_port")
    if _cp != 6:
        sys.exit(f"REJECTED: dtb 里 /rtlgsw@0 cpu_port = {_cp}（期望 6）"
                 " —— 默认 VLAN 会挂到 eth1 那条打不开的通路上")
    try:
        kper = gzip.decompress(kblob)
    except Exception as e:  # noqa: BLE001
        sys.exit(f"REJECTED: KERNEL_POS 处的数据不是合法 gzip: {e}")
    if kper[0x38:0x3C] != b"ARM\x64":
        sys.exit("REJECTED: 内核解压后没有 ARM64 Image magic")
    # 交换机驱动必须**内建**进内核 Image（不是 .ko）——最小系统里一个模块都没有。
    # 板子的 5 个物理网口全挂在 RTL8367S 后面，没有这个驱动时交换芯片停在出厂
    # 状态，CPU 口(eth0) 收不到任何包（v0.5 上板 RX=0 = 就是这个）。
    # 两条字符串都来自内建的 rtl8367b.c / rtl8366_smi.c：of_device_id 的
    # compatible 与 init_vlan 失败时的 dev_err。缺任一条 ⇒ 驱动是 =m 或没编。
    for anchor in (b"realtek,rtl8367s", b"VLAN initialization failed"):
        if anchor not in kper:
            sys.exit(f"REJECTED: 内核里找不到 RTL8367S 交换驱动锚点 {anchor!r}"
                     " —— 驱动没内建（CONFIG_SWCONFIG/RTL8366_SMI/RTL8367B_PHY 必须是 =y），"
                     "5 个网口全会不通")
    # 内核必须落在 U-Boot 的 16MiB 读取窗口里（装着它的 SPI 区域要能整段读到）
    if kpos + ksize > READ_WINDOW or dpos + dsize > READ_WINDOW:
        sys.exit("REJECTED: 内核/dtb 超出 SPI 读取窗口")

    print(f"PASS: sys.itb {len(raw)} 字节 ({len(raw)/1048576:.2f} MiB), "
          f"kernel+fdt+ramdisk 齐全且在读取窗口内")
    print(f"      initramfs {len(ram_data)/1048576:.2f} MiB (未压缩), 条目 "
          f"{len(entries)}, 安装器 {len(NEED_ENTRIES)}/{len(NEED_ENTRIES)} 项齐全")
    print(f"      FIT 内偏移: kernel@{kpos}+{ksize}  dtb@{dpos}+{dsize} "
          f"({env['FDT_NAME']}), 解压后 Image {len(kper)/1048576:.1f} MiB")


if __name__ == "__main__":
    main()
