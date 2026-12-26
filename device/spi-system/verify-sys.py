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
        sys.exit("用法: verify-sys.py <sys.itb>")
    p = Path(sys.argv[1])
    if not p.is_file():
        sys.exit(f"REJECTED: 找不到 {p}")
    raw = p.read_bytes()
    if len(raw) < 64:
        sys.exit("REJECTED: 文件太小")
    if struct.unpack(">I", raw[:4])[0] != FIT_MAGIC:
        sys.exit("REJECTED: 开头不是 FIT magic 0xd00dfeed")
    if len(raw) > READ_WINDOW:
        sys.exit(f"REJECTED: {len(raw)} 字节超过 U-Boot 读取窗口 {READ_WINDOW}")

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
    try:
        kper = gzip.decompress(kblob)
    except Exception as e:  # noqa: BLE001
        sys.exit(f"REJECTED: KERNEL_POS 处的数据不是合法 gzip: {e}")
    if kper[0x38:0x3C] != b"ARM\x64":
        sys.exit("REJECTED: 内核解压后没有 ARM64 Image magic")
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
