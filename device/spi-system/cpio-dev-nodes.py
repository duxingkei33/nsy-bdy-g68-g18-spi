#!/usr/bin/env python3
"""给 initramfs 补上真正的设备节点：/dev/console (c 5 1, 0600) 和 /dev/null (c 1 3, 0666)。

为什么必须有（v0.5 上板 panic 的直接原因）：

  内核 `console_on_rootfs()` 会用 `/dev/console` 打开 PID 1 的 stdin/stdout/stderr。
  如果 initramfs 里的 `/dev/console` **不是字符设备**（比如 CI 上没有 fakeroot，
  `mknod` 失败后只剩一个空的普通文件，cpio 里 mode=0100600），内核一样能"打开成功"
  （不会打 `Warning: unable to open an initial console.`），于是：

    · /init 里所有 echo 全部写进那个普通文件 → **串口日志上一条 /init 的输出都没有**
    · 最后 `exec sh` 的 stdin 是那个空文件 → 立刻 EOF → sh 退出 exit 0
    · PID 1 退出 → `Kernel panic - not syncing: Attempted to kill init! exitcode=0x00000000`

  这就是 A 方案（sys-v0.4）上板的真实死法。B 的 rootfs 更彻底：连 dev/console 都没有。

这个脚本纯 python 重写 newc cpio（不需要 root / fakeroot / mknod），把这两个节点写成
**字符设备**条目（mode=S_IFCHR|perm，rdev=主/次设备号）。用法：

    cpio-dev-nodes.py <initramfs.cpio.gz>      # 就地替换（先写 .tmp 再改名）

其它条目按原顺序、原 mode/uid/gid/mtime 逐字节搬过去，只删掉/替换 dev/console、dev/null。
"""
import gzip
import os
import stat
import sys

DEV_NODES = [
    ("dev/console", 0o020600, 5, 1),   # S_IFCHR | 0600
    ("dev/null",    0o020666, 1, 3),
]
NEED_DIR = "dev"


def parse_newc(data: bytes):
    """→ [(name, mode, uid, gid, mtime, rdevmajor, rdevminor, body)]"""
    out = []
    p = 0
    n = len(data)
    while p + 110 <= n and data[p:p + 6] in (b"070701", b"070702"):
        h = data[p:p + 110]

        def f(a, b):
            return int(h[a:b], 16)

        mode, uid, gid = f(14, 22), f(22, 30), f(30, 38)
        mtime, fsize = f(38, 46), f(54, 62)
        rdevmajor, rdevminor = f(78, 86), f(86, 94)
        nsize = f(94, 102)
        name = data[p + 110:p + 110 + nsize - 1].decode("utf-8", "replace")
        p += 110 + nsize
        p += (-p) % 4
        body = data[p:p + fsize]
        p += fsize
        p += (-p) % 4
        if name == "TRAILER!!!":
            break
        out.append((name, mode, uid, gid, mtime, rdevmajor, rdevminor, body))
    return out


def emit(out: bytearray, ino: int, name: str, mode: int, uid: int, gid: int,
         mtime: int, rdevmajor: int, rdevminor: int, body: bytes):
    nb = name.encode() + b"\0"
    out += ("070701" + "%08X" % ino + "%08X" % mode + "%08X" % uid + "%08X" % gid +
            "%08X" % (2 if stat.S_ISDIR(mode) else 1) + "%08X" % mtime +
            "%08X" % len(body) + "%08X" % 0 + "%08X" % 0 +
            "%08X" % rdevmajor + "%08X" % rdevminor +
            "%08X" % len(nb) + "%08X" % 0).encode()
    out += nb
    out += b"\0" * ((-(110 + len(nb))) % 4)
    out += body
    out += b"\0" * ((-len(body)) % 4)


def main():
    if len(sys.argv) != 2:
        sys.exit("用法: cpio-dev-nodes.py <initramfs.cpio.gz>")
    path = sys.argv[1]
    raw = open(path, "rb").read()
    if raw[:2] != b"\x1f\x8b":
        sys.exit(f"REJECTED: {path} 不是 gzip")
    data = gzip.decompress(raw)
    ents = parse_newc(data)
    if not ents:
        sys.exit(f"REJECTED: {path} 解不出 newc cpio 条目")

    drop = {n for n, *_ in DEV_NODES}
    kept = [e for e in ents if e[0].lstrip("./") not in drop]
    names = {e[0].lstrip("./") for e in kept}

    out = bytearray()
    ino = 0
    if NEED_DIR not in names:
        ino += 1
        emit(out, ino, NEED_DIR, 0o040755, 0, 0, 0, 0, 0, b"")
    for (name, mode, uid, gid, mtime, rmaj, rmin, body) in kept:
        ino += 1
        emit(out, ino, name, mode, uid, gid, mtime, rmaj, rmin, body)
    for (name, mode, maj, minr) in DEV_NODES:
        ino += 1
        emit(out, ino, name, mode, 0, 0, 0, maj, minr, b"")
    emit(out, ino + 1, "TRAILER!!!", 0, 0, 0, 0, 0, 0, b"")

    # 自检：重新解析，确认设备节点真是字符设备、条目没丢
    chk = parse_newc(bytes(out))
    cmap = {n.lstrip("./"): m for n, m, *_ in chk}
    for (name, mode, maj, minr) in DEV_NODES:
        got = cmap.get(name)
        if got != mode:
            sys.exit(f"REJECTED: 自检失败 {name} mode={oct(got) if got else None}")
    if len(chk) != len(kept) + len(DEV_NODES) + (0 if NEED_DIR in names else 1):
        sys.exit("REJECTED: 自检失败，条目数不对")

    tmp = path + ".tmp"
    with open(tmp, "wb") as f:
        # mtime 固定 0，gzip 头里也不写时间 → 同样输入永远同样输出（FIT 偏移能收敛）
        f.write(gzip.compress(bytes(out), 9, mtime=0))
    os.replace(tmp, path)
    print(f"[cpio-dev-nodes] {path}: 条目 {len(chk)}，已写入字符设备 "
          + ", ".join(f"/{n}(c{maj},{minr},{oct(mode)})" for n, mode, maj, minr in DEV_NODES))


if __name__ == "__main__":
    main()
