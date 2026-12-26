#!/usr/bin/env python3
"""从 sys-luci.itb（FIT）里抽出各分量，纯 Python 解析 FDT，不依赖 mkimage/dumpimage。

用法:
  fit-extract.py <itb> --list
  fit-extract.py <itb> --out DIR [--kernel Image.gz] [--fdt g68.dtb] [--ramdisk initramfs.cpio.gz]

FIT 是 flattened device tree：/images/<name> 节点下有
  - data（内嵌，mkimage 默认）或 data-position/data-offset + data-size（外置 -E）
  - type / arch / compression / description
所以只要会读结构块就能把 kernel/fdt/ramdisk 原样取出来。
"""
import argparse
import os
import struct
import sys

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE, FDT_END_NODE, FDT_PROP, FDT_NOP, FDT_END = 1, 2, 3, 4, 9


class FDT:
    """最小 FDT 读取器：只走结构块（不支持 NOP 以外的花活，够用）。"""

    def __init__(self, blob: bytes):
        if len(blob) < 40:
            sys.exit("不是 FDT：太短")
        magic, totalsize, off_struct, off_strings, off_rsv, ver, last_ver, boot_cpu, size_str, size_struct = \
            struct.unpack(">10I", blob[:40])
        if magic != FDT_MAGIC:
            sys.exit(f"不是 FDT：magic=0x{magic:08x}")
        self.blob = blob
        self.size_struct = size_struct
        self.p = off_struct
        self.end = off_struct + size_struct
        self.strings = off_strings

    def _name(self, off: int) -> str:
        e = self.blob.index(b"\0", off)
        return self.blob[off:e].decode("utf-8", "replace")

    def _str(self, off: int) -> str:
        e = self.blob.index(b"\0", self.strings + off)
        return self.blob[self.strings + off:e].decode("utf-8", "replace")

    def _align(self):
        self.p = (self.p + 3) & ~3

    def nodes(self):
        """yield (path, {prop: bytes})；props 用栈维护，避免子节点覆盖父节点。"""
        path = []
        stack = []
        while self.p < self.end:
            tok = struct.unpack(">I", self.blob[self.p:self.p + 4])[0]
            self.p += 4
            if tok == FDT_BEGIN_NODE:
                name = self._name(self.p)
                self.p += (len(name.encode()) + 1 + 3) & ~3
                path.append(name or "/")
                stack.append({})
            elif tok == FDT_END_NODE:
                props = stack.pop() if stack else {}
                yield "/" + "/".join(x for x in path if x != "/"), props
                if path:
                    path.pop()
            elif tok == FDT_PROP:
                plen, nameoff = struct.unpack(">2I", self.blob[self.p:self.p + 8])
                self.p += 8
                val = self.blob[self.p:self.p + plen]
                self.p += (plen + 3) & ~3
                if stack:
                    stack[-1][self._str(nameoff)] = val
            elif tok == FDT_NOP:
                continue
            elif tok == FDT_END:
                break
            else:
                sys.exit(f"FDT 结构块异常 token={tok} @0x{self.p:x}")


def components(itb: bytes):
    """返回 {images/<name>: {prop: value}}，data 已取成 bytes。"""
    fdt = FDT(itb)
    found = {}
    for path, props in fdt.nodes():
        if not path.startswith("/images/"):
            continue
        name = path.split("/")[2]
        if path.count("/") != 2:
            continue                      # 只看 /images/<name> 这一层（hash-1 之类子节点跳过）
        d = {"props": props}
        if "data" in props:
            d["data"] = props["data"]
        elif "data-position" in props and "data-size" in props:
            pos = struct.unpack(">I", props["data-position"])[0]
            size = struct.unpack(">I", props["data-size"])[0]
            d["data"] = itb[pos:pos + size]
        else:
            d["data"] = b""
        for k in ("type", "compression", "description", "arch", "os"):
            if k in props:
                d[k] = props[k].rstrip(b"\0").decode("utf-8", "replace")
        if d["data"]:
            found[name] = d
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("itb")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--out")
    ap.add_argument("--kernel", default="Image.gz")
    ap.add_argument("--fdt", default="g68.dtb")
    ap.add_argument("--ramdisk", default="initramfs.cpio.gz")
    a = ap.parse_args()

    itb = open(a.itb, "rb").read()
    comps = components(itb)
    if not comps:
        sys.exit("REJECTED: FIT 里没找到任何 /images/* 分量")

    if a.list or not a.out:
        for n, c in comps.items():
            print(f"{n:12s} type={c.get('type','?'):8s} comp={c.get('compression','none'):6s} "
                  f"size={len(c['data']):>10} sha256={__import__('hashlib').sha256(c['data']).hexdigest()[:16]}")
        return

    os.makedirs(a.out, exist_ok=True)
    want = {"kernel": a.kernel, "flat_dt": a.fdt, "ramdisk": a.ramdisk}
    got = {}
    for n, c in comps.items():
        t = c.get("type")
        if t in want:
            dst = os.path.join(a.out, want[t])
            with open(dst, "wb") as f:
                f.write(c["data"])
            got[t] = (dst, len(c["data"]))
    for t in want:
        if t not in got:
            sys.exit(f"REJECTED: FIT 里缺 type={t} 的分量")
    for t, (dst, sz) in got.items():
        print(f"[fit-extract] {t:8s} → {dst} ({sz} 字节)")
    # 基本体检
    k = open(got["kernel"][0], "rb").read(2)
    if k != b"\x1f\x8b":
        sys.exit("REJECTED: 抽出来的 kernel 不是 gzip（magic 不符）")
    d = open(got["flat_dt"][0], "rb").read(4)
    if struct.unpack(">I", d)[0] != FDT_MAGIC:
        sys.exit("REJECTED: 抽出来的 fdt 不是 dtb（magic 不符）")
    print("[fit-extract] OK")


if __name__ == "__main__":
    main()
