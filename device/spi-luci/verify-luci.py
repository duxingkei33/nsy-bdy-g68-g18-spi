#!/usr/bin/env python3
"""校验 sys-luci.itb（SPI 应急系统：OpenWrt + LuCI）：FIT 结构 + rootfs 真的能起 init。

用法: verify-luci.py <sys-luci.itb | initramfs.cpio.gz>

三条**执行级**守卫（v0.4 在板子上 panic 就是因为缺这几条）：

  1. /init、/etc/init.d/rcS 等必须有可执行位
     —— 内核 exec 看的是 cpio 里的 mode，缺 +x 就是
        "Failed to execute /init (error -13)" → "No working init found"
  2. 每个 ELF 的 PT_INTERP 必须在 rootfs 里真的存在
     —— OpenWrt 的包全是动态链接（/lib/ld-musl-aarch64.so.1），
        加载器不在任何 .ipk 里，缺它内核 exec 返回 ENOENT 且**不打日志**
  3. 软链接不能悬空（/bin/sh → busybox、/usr/bin/wget → /bin/uclient-fetch …）
"""
import gzip
import hashlib
import re
import struct
import subprocess
import sys
import zlib
from pathlib import Path

FIT_MAGIC = 0xD00DFEED
READ_WINDOW = 0x1000000  # U-Boot bootcmd: sf read 0x10000000 0x200000 0x1000000

NEED_ENTRIES = [
    "init",
    "sbin/init",
    "sbin/procd",
    "bin/busybox",
    "bin/sh",
    "lib/ld-musl-aarch64.so.1",
    "usr/bin/ttyd",
    "etc/init.d/rcS",
    "etc/init.d/g68-fallback",
    "usr/sbin/g68-install",
    "usr/local/bin/g68-installer.sh",
    "etc/g68-fit.env",
    "etc/config/uhttpd",
    "etc/config/ttyd",
    "www/cgi-bin/luci",
]

# 必须可执行（内核/procd 直接 exec 它们）
MUST_EXEC = [
    "init",
    "sbin/init",
    "usr/bin/ttyd",
    "etc/init.d/rcS",
    "etc/init.d/g68-fallback",
    "usr/sbin/g68-install",
    "usr/local/bin/g68-installer.sh",
]

# /init 行为锚点（内核 → /init → 移交 procd）
INIT_ANCHORS = ["exec /sbin/init", "mount -t devtmpfs"]

# 端口锚点（PORTS.md：80=LuCI / 8081=命令行）
CONFIG_ANCHORS = {
    "etc/config/uhttpd": ["0.0.0.0:80", "[::]:80"],
    "etc/config/ttyd": ["8081"],
}


def cpio_entries(data: bytes):
    """解析 newc cpio → [(name, mode, body)]。"""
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


def cpio_dev_nodes(data: bytes):
    """扫 newc cpio，返回 {name: (mode, rdevmajor, rdevminor)}（全条目）。"""
    out = {}
    p = 0
    n = len(data)
    while p + 110 <= n and data[p:p + 6] == b"070701":
        h = data[p:p + 110]

        def f(a, b):
            return int(h[a:b], 16)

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


def check_dev_nodes(data: bytes):
    """内核 console_on_rootfs() 会 open("/dev/console") 当 PID 1 的 stdio。

    它不是字符设备（比如被 mknod 失败留下个空普通文件）时内核**不报错**，
    PID 1 的所有输出都进那个空文件 → 串口日志看不到 /init 任何一行，
    最后 `exec sh` 读空文件立刻 EOF → "Attempted to kill init!"。
    """
    devs = cpio_dev_nodes(data)
    problems = []
    for name, want_mode, maj, minr in (("dev/console", 0o020600, 5, 1),
                                       ("dev/null", 0o020666, 1, 3)):
        got = devs.get(name)
        if got is None:
            problems.append(f"initramfs 里没有 /{name}（内核打开它当 PID 1 的 stdio → 打不开就全哑）")
            continue
        mode, rmaj, rmin = got
        if mode != want_mode:
            problems.append(f"/{name} 不是字符设备: mode={oct(mode)}（期望 {oct(want_mode)}；"
                            f"普通文件会让 /init 输出全丢、sh 立刻 EOF）")
        elif (rmaj, rmin) != (maj, minr):
            problems.append(f"/{name} 设备号错: {rmaj}:{rmin}（期望 {maj}:{minr}）")
    return problems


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


def elf_interp(body: bytes):
    """返回 ELF 的 PT_INTERP 路径（没有/不是 ELF 返回 None）。"""
    if body[:4] != b"\x7fELF" or body[4] != 2:
        return None
    try:
        phoff = struct.unpack_from("<Q", body, 0x20)[0]
        phentsize, phnum = struct.unpack_from("<HH", body, 0x36)
        if phoff + phentsize * phnum > len(body):
            return None
        for k in range(phnum):
            o = phoff + k * phentsize
            if struct.unpack_from("<I", body, o)[0] == 3:  # PT_INTERP
                poff, psz = struct.unpack_from("<QQ", body, o + 8)
                s = body[poff:poff + psz].split(b"\0")[0]
                return s.decode("utf-8", "replace") if s else None
    except struct.error:
        return None
    return None


def elf_needed(body: bytes):
    """返回 ELF 的 DT_NEEDED 列表（解析不了就返回 []）。"""
    try:
        phoff = struct.unpack_from("<Q", body, 0x20)[0]
        phentsize, phnum = struct.unpack_from("<HH", body, 0x36)
        loads, dyn = [], None
        for k in range(phnum):
            o = phoff + k * phentsize
            ptype = struct.unpack_from("<I", body, o)[0]
            if ptype == 2:  # PT_DYNAMIC
                doff, dsize = struct.unpack_from("<QQ", body, o + 8)
                dyn = (doff, dsize)
            elif ptype == 1:  # PT_LOAD
                poff, pvaddr = struct.unpack_from("<QQ", body, o + 8)
                pfilesz = struct.unpack_from("<Q", body, o + 32)[0]
                loads.append((pvaddr, pfilesz, poff))
        if not dyn:
            return []
        off, size = dyn
        needs, strtab = [], None
        p = off
        while p < off + size:
            tag, val = struct.unpack_from("<qQ", body, p)
            if tag == 0:
                break
            if tag == 1:
                needs.append(val)
            elif tag == 5:
                strtab = val
            p += 16
        if strtab is None:
            return []

        def v2o(v):
            for pv, sz, po in loads:
                if pv <= v < pv + sz:
                    return po + (v - pv)
            return None

        so = v2o(strtab)
        if so is None:
            return []
        out = []
        for n in needs:
            e = body.find(b"\0", so + n)
            out.append(body[so + n:e].decode("utf-8", "replace"))
        return out
    except struct.error:
        return []


def check_dt_needed(entries):
    """所有 ELF 的 DT_NEEDED 共享库必须在 rootfs 的 /lib 或 /usr/lib 里找得到。"""
    have = set()
    for n, (m, _b) in entries.items():
        if (m & 0o170000) in (0o100000, 0o120000) and (
                n.startswith("lib/") or n.startswith("usr/lib/")):
            have.add(n.rsplit("/", 1)[-1])
    missing = {}
    for n, (_m, b) in entries.items():
        if b[:4] != b"\x7fELF" or b[4] != 2:
            continue
        for so in elf_needed(b):
            if so not in have:
                missing.setdefault(so, []).append(n)
    return {k: v for k, v in missing.items()}, len(have)


def resolve_link(entries, name, depth=0):
    """沿软链接解析到最终路径，返回 (path, ok)。"""
    if depth > 8 or name not in entries:
        return name, False
    mode, body = entries[name]
    if (mode & 0o170000) != 0o120000:  # 不是软链接
        return name, True
    target = body.decode("utf-8", "replace").strip("\0")
    if target.startswith("/"):
        nxt = target.lstrip("./")
    else:
        base = name.rsplit("/", 1)[0] if "/" in name else ""
        nxt = (base + "/" + target) if base else target
    # 规范化 ./../
    parts = []
    for seg in nxt.split("/"):
        if seg in ("", "."):
            continue
        if seg == "..":
            if parts:
                parts.pop()
            continue
        parts.append(seg)
    return resolve_link(entries, "/".join(parts), depth + 1)


def check_entries(entries, label):
    problems = []
    notes = []

    miss = [n for n in NEED_ENTRIES if n not in entries]
    if miss:
        problems.append("缺关键条目: " + ", ".join(miss))

    # 1) 可执行位
    for n in MUST_EXEC:
        if n in entries and not (entries[n][0] & 0o111):
            problems.append(f"/{n} 没有可执行位（mode={oct(entries[n][0])}）→ 内核会 Failed to execute (error -13)")
    bad_shebang = []
    for n, (m, b) in entries.items():
        # etc/init.d 下的脚本被 rcS / procd 直接 exec（不是 sh 读进来），必须有 +x。
        # 其他上游包里的 0644 shebang 文件（hotplug.d、uci-defaults）由脚本用 sh/点号加载，
        # 不需要 +x，别当问题报。
        if n.startswith("etc/init.d/") and (m & 0o170000) == 0o100000 and not (m & 0o111):
            bad_shebang.append(n)
    if bad_shebang:
        problems.append("etc/init.d 脚本缺可执行位: " + ", ".join(sorted(bad_shebang)[:8]))

    # 2) ELF 动态加载器（PT_INTERP）必须存在且可执行
    n_elf = 0
    missing_interp = {}
    for n, (m, b) in entries.items():
        it = elf_interp(b)
        if not it:
            continue
        n_elf += 1
        key = it.lstrip("./")
        if key not in entries:
            missing_interp.setdefault(it, []).append(n)
        else:
            final, ok = resolve_link(entries, key)
            if not ok:
                missing_interp.setdefault(it + " (悬空)", []).append(n)
            elif not (entries[final][0] & 0o111):
                missing_interp.setdefault(it + " (无 +x)", []).append(n)
    if missing_interp:
        detail = "; ".join(f"{k} ← {len(v)} 个程序（如 {v[0]}）" for k, v in list(missing_interp.items())[:4])
        problems.append("ELF 的 PT_INTERP 不可用（exec 会静默 ENOENT）: " + detail)
    notes.append(f"ELF 动态程序 {n_elf} 个")

    # 2b) DT_NEEDED 共享库（缺 libgcc_s.so.1 这类会让 .so 加载失败、程序跑不起来）
    miss_so, n_so = check_dt_needed(entries)
    if miss_so:
        detail = "; ".join(f"{k} ← {len(v)} 个（如 {v[0]}）" for k, v in list(miss_so.items())[:4])
        problems.append("缺 DT_NEEDED 共享库: " + detail)
    notes.append(f"共享库 {n_so} 个")

    # 3) 软链接悬空（/proc /sys /tmp /dev /run 下的目标是运行时才有的，不算悬空）
    dangling = []
    RUNTIME = ("proc/", "sys/", "tmp/", "dev/", "run/", "var/")
    for n, (m, b) in entries.items():
        if (m & 0o170000) != 0o120000:
            continue
        final, ok = resolve_link(entries, n)
        if not ok and not final.lstrip("./").startswith(RUNTIME):
            dangling.append(f"{n} → {b.decode('utf-8', 'replace').strip(chr(0))}")
    if dangling:
        problems.append("悬空软链接: " + ", ".join(sorted(dangling)[:8]))
    notes.append(f"软链接 {sum(1 for m, _ in entries.values() if (m & 0o170000) == 0o120000)} 条")

    # 4) /init 行为锚点
    init_txt = entries.get("init", (0, b""))[1].decode("utf-8", "replace")
    for a in INIT_ANCHORS:
        if a not in init_txt:
            problems.append(f"/init 里缺锚点 {a!r}")

    # 5) 端口配置锚点
    for cfg, anchors in CONFIG_ANCHORS.items():
        txt = entries.get(cfg, (0, b""))[1].decode("utf-8", "replace")
        for a in anchors:
            if a not in txt:
                problems.append(f"/{cfg} 里缺端口锚点 {a!r}")

    return problems, notes


INSTALL_JS = "www/luci-static/resources/view/g68/install.js"


def check_install_scan(entries):
    """v0.6.3 守卫：安装页**不许**再把 images 塞回 load()（真机卡死 2 分钟那个 bug）。

    锁三条：
      1. load() 段落里不出现 'images'（fs.exec(EXEC, ['images']) 会 mount U 盘 + 扫盘，
         慢到 rpcd file.exec 的 120 秒默认超时，整页空白两分钟）
      2. 前端要有后台扫描 + 深扫入口（scanImages / '--cached' / '--deep'）
      3. 后端 images 要有时间预算与 partial（G68_SCAN_BUDGET / partial）
    """
    problems = []
    js = entries.get(INSTALL_JS, (0, b""))[1].decode("utf-8", "replace")
    if not js:
        return ["rootfs 里没有安装页 " + INSTALL_JS]

    seg = ""
    i = js.find("load: function")
    j = js.find("render: function")
    if i < 0 or j < 0 or j < i:
        problems.append("install.js 里找不到 load:/render: 结构（改动太大？同步检查 verify 锚点）")
    else:
        seg = js[i:j]
        if "'images'" in seg or '"images"' in seg:
            problems.append(
                "install.js 的 load() 里又出现 'images' —— 点开页面会被扫盘卡死（rpcd 120s 超时，页面空白两分钟）")
    for anchor in ("scanImages", "'--cached'", "'--deep'"):
        if anchor not in js:
            problems.append(f"install.js 缺锚点 {anchor!r}（后台扫描 / 缓存 / 深扫入口）")

    sh = entries.get("usr/sbin/g68-install", (0, b""))[1].decode("utf-8", "replace")
    for anchor in ("G68_SCAN_BUDGET", "--deep", "--cached", "partial"):
        if anchor not in sh:
            problems.append(f"g68-install images 缺锚点 {anchor!r}（时间预算 / 深扫 / 缓存 / 部分结果）")
    return problems


def check_install_scan_note(entries):
    js = entries.get(INSTALL_JS, (0, b""))[1].decode("utf-8", "replace")
    return "页面不阻塞(images 在 render 之后后台扫)" if "scanImages" in js else ""


def check_v064(entries):
    """v0.6.4 守卫（真机 bug：v0.6.3 点开页面还是转圈）：

      1. **不许再调用 timeout 命令** —— 板子的 busybox 里没有 timeout，`timeout 5 mount …`
         在板子上就是裸 mount；mount/blkid/find 卡进 D 状态后 images 永不返回，页面一直
         "Loading view…"。必须用 installer.sh 里自带的 tmo_run（到点只 kill，不 wait）。
      2. 不许再用 `wc -c < 镜像文件` 量大小 —— 那是把 GB 级镜像整份读一遍（U 盘上几十秒）。
      3. 串口 banner 必须带版本号 + build（模板占位符要已被替换），/etc/g68-release 要有 version=。
      4. 前端每个 rpcd 调用都要有超时（execT）、进度轮询不许叠加（pollBusy）。
    """
    problems = []
    sh = entries.get("usr/sbin/g68-install", (0, b""))[1].decode("utf-8", "replace")
    lib = entries.get("usr/local/bin/g68-installer.sh", (0, b""))[1].decode("utf-8", "replace")
    js = entries.get(INSTALL_JS, (0, b""))[1].decode("utf-8", "replace")
    if not sh or not lib or not js:
        return ["rootfs 里缺 g68-install / g68-installer.sh / install.js"]

    for name, txt in (("g68-install", sh), ("g68-installer.sh", lib)):
        for i, line in enumerate(txt.splitlines(), 1):
            body = line.split("#", 1)[0]
            if re.search(r"(^|[^a-zA-Z_])timeout[ \t]+[0-9\"$]", body):
                problems.append(
                    f"/{name}:{i} 用了 timeout 命令 —— 板子 busybox 没有 timeout，超时是空操作；"
                    f"改用 tmo_run（会挂死页面）")
    if "tmo_run()" not in lib:
        problems.append("/usr/local/bin/g68-installer.sh 里没有 tmo_run（自带超时实现）")
    if "tmo_run" not in sh:
        problems.append("/usr/sbin/g68-install 没有用 tmo_run 套超时（mount/blkid/find 会挂死）")
    if re.search(r"wc -c <\s*\"\$f\"", sh):
        problems.append("g68-install 还在用 `wc -c < 镜像文件` 量大小（整份读盘，U 盘上几十秒）")
    if "--nomount" not in sh:
        problems.append("g68-install images 缺 --nomount（测试/自检用）")
    if "probe_json" not in sh:
        problems.append("g68-install 缺 probe 命令（页面地址栏失焦核对本地文件用）")
    if "diag_text" not in sh and "diag)" not in sh:
        problems.append("g68-install 缺 diag 自检命令")

    for anchor, why in (("execT", "前端没有给 rpcd 调用套超时（rpcd 卡住 → 一直 Loading view…）"),
                        ("pollBusy", "前端进度轮询会叠加（挂住的请求占满浏览器 6 条连接）"),
                        ("diagBox", "页面没有诊断区（哪一步超时看不出来）"),
                        ("srcInput", "「镜像地址」输入框没了（v0.6.5：http 链接或本地全路径都在这一格）"),
                        ("probePath", "地址栏失焦没有核对本地文件（是否存在/多大）"),
                        ("imageSource", "写盘没走「镜像地址」输入框这一个来源")):
        if anchor not in js:
            problems.append(f"install.js 缺锚点 {anchor!r}：{why}")

    banner = entries.get("etc/banner", (0, b""))[1].decode("utf-8", "replace")
    if not banner:
        problems.append("rootfs 里没有 /etc/banner")
    else:
        if "@VERSION@" in banner or "@BUILD@" in banner:
            problems.append("/etc/banner 里 @VERSION@/@BUILD@ 没被替换（build-luci.sh 没跑替换？）")
        if not re.search(r"rescue.*v\d+\.\d+", banner):
            problems.append("/etc/banner 抬头没有版本号（v0.6.4 起要带 vX.Y.Z）")
        if "build " not in banner:
            problems.append("/etc/banner 抬头没有 build 短 sha")
    rel = entries.get("etc/g68-release", (0, b""))[1].decode("utf-8", "replace")
    if not re.search(r"^version=\S+", rel, re.M):
        problems.append("/etc/g68-release 缺 version=（banner/网页标题都读它）")

    # v0.6.6：页面 JS 的缓存键（luci.js?v=…）必须带版本+build。
    # 不带的话 URL 每版都一样（上游只拼 pkgs_update_time，我们 rootfs 里没有 opkg status → 0），
    # 浏览器会一直用第一次打开的旧 install.js —— v0.6.3/v0.6.4 前端怎么改都不生效就是它。
    hdr = entries.get("usr/share/ucode/luci/template/header.ut", (0, b""))[1].decode("utf-8", "replace")
    if not hdr:
        problems.append("rootfs 里缺 /usr/share/ucode/luci/template/header.ut（页面 JS 缓存键靠它）")
    else:
        if "@VERSION@" in hdr or "@BUILD@" in hdr:
            problems.append("header.ut 里 @VERSION@/@BUILD@ 没被替换 → luci.js?v= 每版相同 → 浏览器缓存旧 install.js")
        if not re.search(r"luci\.js\?v=[^\"]*-v\d+\.\d+", hdr):
            problems.append("header.ut 的 luci.js?v= 没带版本号（浏览器会一直用旧 install.js，前端改了看不到）")
    if "@VERSION@" in js or "@BUILD@" in js:
        problems.append("install.js 里 @VERSION@/@BUILD@ 没被替换（页面自查旧缓存就失效了）")
    if "resource_version" not in sh:
        problems.append("g68-install diag 里没打印 resource_version（排查缓存问题要它）")
    return problems


def check_v067(entries):
    """v0.6.7 守卫：烧完镜像自动提示「盘尾还有 N GiB 未分配」+ 一键扩容 / 新建 Docker 分区。

    真机（v0.6.6）：页面把 immortalwrt 的 sysupgrade 镜像 dd 到 NVMe 后，最后分区 rootfs_data
    只有 2 GiB，盘尾 235 GiB 空着；rescue 里**连 resize2fs 都没有**（只有 e2fsprogs 的 e2fsck/mkfs），
    用户只能自己 e2fsck + mkfs 折腾。锁四件事：

      1. rootfs 里必须有 /usr/sbin/resize2fs（来自单独的 resize2fs 包）
      2. g68-install 有 space / grow 两条命令 + sysfs 取数（不读盘）
      3. grow 只用 sfdisk -N（显式 start/size）+ e2fsck -f -p + resize2fs；必须有回读校验 / 在用就拒 / GPT 保留扇区按块大小算
         （v0.6.7 只做「扩最后一个分区」；Docker 之类的新分区让用户进系统后自己划）
      4. install.js 有入口（detectSpace / renderSpace / handleGrow / 'grow' / spaceBox）
    """
    problems = []
    sh = entries.get("usr/sbin/g68-install", (0, b""))[1].decode("utf-8", "replace")
    js = entries.get(INSTALL_JS, (0, b""))[1].decode("utf-8", "replace")
    if not sh or not js:
        return ["rootfs 里缺 g68-install / install.js"]

    if "usr/sbin/resize2fs" not in entries:
        problems.append("rootfs 里没有 /usr/sbin/resize2fs —— luci-rootfs.py 的 SEEDS 要加 \"resize2fs\"")
    # v0.6.11：blockdev --rereadpt 是"只读重读分区表"的首选手段（不写盘）
    if "usr/sbin/blockdev" not in entries:
        problems.append("rootfs 里没有 /usr/sbin/blockdev —— luci-rootfs.py 的 SEEDS 要加 \"blockdev\"（只读重读分区表）")
    if "usr/sbin/mke2fs" not in entries:
        problems.append("rootfs 里没有 /usr/sbin/mke2fs —— 新建分区默认格式化 ext4 要用它（e2fsprogs 包）")
    for anchor, why in (
        ("space_json", "g68-install 缺 space 命令（页面靠它检测未分配空间）"),
        ("run_grow", "g68-install 缺 grow 命令（扩到最大 / 新建 Docker 分区）"),
        ("G68_SYSFS", "g68-install 的 space/grow 要从 sysfs 取分区表（G68_SYSFS 前缀给测试用）"),
        ("start=%s, size=%s", "grow 没用 sfdisk -N 写显式 start/size（size=+ 在 util-linux 2.37 会 unsupported command）"),
        ("dev_in_use", "grow 没有「分区在用就拒绝」的检查（挂载着 resize2fs 会撞 EINVAL，且 BLKRRPART 必失败）"),
        ("内核未重读分区表", "grow 缺少回读校验（sfdisk 2.40 整表重读失败也返回 0 → 假成功）"),
        ("gpt_rsv", "GPT 盘尾保留扇区没按逻辑块大小算（硬编码 33 在 4K 盘上会错）"),
        ("e2fsck -f -p", "grow 扩分区前没有 e2fsck -f -p（-p 对干净 fs 是空操作，resize2fs 会拒绝）"),
        ("resize2fs", "grow 没有调 resize2fs（分区变大但文件系统没跟上）"),
        ("请勿重启", "grow 日志缺「请勿重启、不要断电」提示（扩容要跑几分钟）"),
        ("OPF", "g68-install 没记录当前动作（/tmp/g68-install.op）→ 页面刷新后认不出扩容在进行"),
        ("run_partadd", "g68-install 缺 partadd（新建分区 + 默认格式化）"),
        ("run_partdel", "g68-install 缺 partdel（删除分区）"),
        ("sfdisk --force --append", "partadd 没有用 sfdisk --append 新建分区"),
        ("sfdisk --force --delete", "partdel 没有用 sfdisk --force --delete 删除分区"),
        ("mke2fs -t ext4 -I", "partadd 没有用 mke2fs -t ext4 -I（Docker 推荐 -I 4096）格式化"),
        ("--inode", "partadd 不支持 --inode（mke2fs -I inode_size）"),
        ("reread_pt", "g68-install 缺 reread_pt（dd 完整盘镜像后没让内核重读分区表 → 页面只有旧分区）"),
        ("parts_lines_disk", "g68-install 没读磁盘上的分区表（sfdisk --dump）→ 内核表旧的时候没法纠偏"),
        ("pt_sync", "g68-install 没有「内核表 vs 磁盘表」校验（旧表上动分区会改错）"),
        ('"stale":%s', "space 没有输出 stale 字段（页面没法提示内核表还是旧的）"),
        # v0.6.11：sfdisk --dump 右对齐带空格 → 解析错就全成 0（真机「所有分区 0 MiB」）
        ('sub(/^ +/, "", a)', "parts_lines_disk 没吃掉 start= 后面的空格（sfdisk 2.40 是右对齐的 → 全解析成 0）"),
        ("pl_sane", "没有「0 尺寸分区表」闸门（解析出错会退化成所有分区 0 MiB）"),
        ("--write", "reread 没把「写盘兜底」收进 --write（以前 list/reread all 会给 U 盘也重写分区表）"),
        ('"need":%s', "reread all 没报 need/reread/stale 计数（页面没法照实说重读了几块）"),
        # v0.6.12：大分区格式化不能把整张 inode 表写零（50GiB+ -I 4096 = 13GB，真机像死机），
        # 并且要有心跳日志（页面每 3 秒轮询 log_tail）
        ("lazy_itable_init=1", "partadd 的 mke2fs 没加 -E lazy_itable_init=1（50GiB 分区会把 inode 表写零，好几分钟）"),
        ("beat_run", "耗时命令（mke2fs/e2fsck/resize2fs）没有心跳日志（真机：点完看着像死机）"),
        ("tail_log 40", "status 的 log_tail 还是 25 行（心跳 + mke2fs 输出容易把关键行挤出窗口）"),
        # v0.6.13：-I 只能是 2 的幂，非法值必须在动盘之前就拒绝
        ("只接受 128/256/512/1024/2048/4096", "partadd 没校验 --inode 是否 2 的幂（非法值会先建好分区再格式化失败，留下裸分区）"),
        # v0.6.14：读 ext4 超级块算文件系统大小 + 一键 resizefs（修「分区 2G 但 overlay 只有几 MB」）
        ("ext4_fs_mb", "没有读 ext4 超级块算「文件系统实际多大」（判断 rootfs_data/overlay 是不是只有几 MB）"),
        ("run_resizefs", "没有 resizefs 命令（只扩文件系统 e2fsck+resize2fs，不动分区表）"),
        ('"last_fs_mb":%s', "space 没报 last_fs_mb（页面判断不了文件系统比分区小）"),
        ('"fs_short":%s', "space 没报 fs_short（页面没法提示 overlay 只有几 MB）"),
        ("ext2|ext3|ext4) ;;", "resizefs 没校验最后分区是不是 ext 文件系统"),
        # v0.6.15：**扫描每个分区**（以前只看最后分区），resizefs 支持指定分区号
        ('"fs_short_n":%s', "space 没报 fs_short_n / fs_short_parts（页面发现不了 p1/p2 短）"),
        ('"fs_short_parts":[%s]', "space 没报 fs_short_parts（哪几个分区短）"),
        ('fs_mb\\":', "每个分区没带 fs_mb（页面只能标最后分区）"),
        ("resizefs <盘名> [分区号]", "resizefs 用法没写可选分区号"),
        ("没有第 $_lnum 个分区", "resizefs 指定不存在的分区号没报错"),
        # v0.6.16（B1）：MBR 主分区槽位（全从分区表算）+ 满了给出「并进最后分区」的路
        ('"mbr_slots_left":%s', "space 没报 mbr_slots_left（页面判断不了 MBR 还剩几个主分区槽位）"),
        ('"mbr_full":%s', "space 没报 mbr_full（MBR 4 主分区已满时页面没法提示/给扩到最大的入口）"),
        ("并进最后分区", "partadd 遇到 MBR 4 个主分区已满时没给出「并进最后分区」的 grow 命令"),
    ):
        if anchor not in sh:
            problems.append(f"g68-install 缺锚点 {anchor!r}：{why}")
    for anchor, why in (
        ("spaceBox", "安装页没有「未分配空间」那一块"),
        ("detectSpace", "页面没有自动检测未分配空间（space）"),
        ("handleGrow", "页面没有调整最后分区大小的入口（grow 指定大小）"),
        ("'grow'", "页面没有调用 g68-install grow"),
        ("growPending", "页面没有「扩容排队/进行中」标记（扩容期间会误显示重启按钮）"),
        ("请勿重启", "扩容进行中没有醒目的「请勿重启、不要断电」提示"),
        ("扩容已完成", "扩容完成后重启按钮没写明「扩容已完成」"),
        ("handlePartAdd", "页面没有「新建分区并格式化 ext4」入口"),
        ("handlePartDel", "页面没有「删除分区」入口"),
        ("inode_size", "新建分区表单缺 inode_size(-I) 输入（Docker 推荐 4096）"),
        ("partadd", "页面没有调用 g68-install partadd"),
        ("partdel", "页面没有调用 g68-install partdel"),
        ("内核里的分区表还是旧的", "页面内核表 stale 时没有提示条（真机 0.6.9：p3 直接看不见）"),
        ("'reread'", "页面「重新扫描磁盘」没调 g68-install reread（重读分区表）"),
        # v0.6.11：list 失败不能再说「0 块磁盘」
        ("读磁盘列表失败", "页面把 list 失败当成「0 块磁盘」显示了（真机踩过）"),
        ("重新扫描失败", "重新扫描失败时没有照实报错"),
        # v0.6.12：新建分区区要写清最大可建 + 默认填最大值；进行中要有横幅
        ("最大可建", "新建分区区没写「最大可建多少 MiB」（真机反馈：填多少没概念）"),
        ("正在新建分区并格式化", "新建分区进行中没有横幅提示（真机：点完就愣住，不知死机还是跑完）"),
        ("partPending", "新建/删除分区没有「进行中」标记（进行中会误显示重启按钮）"),
        # v0.6.13：inode 预设+提示、醒目黄条、进度条动画+心跳秒数、重启按钮挪到页面底部
        ("INODE_PRESETS", "inode_size(-I) 没有下拉预设（真机反馈：只给一个数字框不知道该填多少）"),
        ("inodeNote", "选了 inode_size 没有对应说明（Docker 推荐 4096 / 普通数据盘 256 / inode 数估算）"),
        ("alert-message warning", "新建分区那一栏的提示不够醒目（真机反馈看不清）"),
        ("g68stripes", "进度条没有「还在动」的斜纹动画（真机：卡在 66% 看不出是死机还是跑完）"),
        ("g68fill", "进度条填充块没挂动画 class"),
        ("beatInfo", "页面没把心跳行解析成「已跑 N 秒」（日志里写了却看不懂）"),
        ("syncRebootUi", "重启按钮没有统一的「忙→灰掉」同步逻辑"),
        ("第 3 步 · 收尾", "重启按钮没挪到页面底部（真机：按钮没了找不到）"),
        # v0.6.14：最后分区 ext4 比分区小 → 黄条 + 一键扩文件系统
        ("handleResizeFs", "页面没有「把 ext4 扩到分区大小」的入口"),
        ("把 ext4 扩到分区大小", "页面没提示「文件系统只有几 MB 但分区 2 GiB」并可一键扩"),
        ("fs_short", "页面没判断 fs_short（rootfs_data/overlay 只有几 MB）"),
        ("'resizefs'", "页面没调 g68-install resizefs"),
        # v0.6.15：每个分区都扫，按钮在自己的分区行里
        ("扩到分区大小（", "分区行里没有「扩到分区大小（X → Y MiB）」按钮（非最后分区扩不了）"),
        ("非最后分区的按钮在上面的分区列表里", "黄条没说明非最后分区的按钮在分区列表那行"),
        # v0.6.16（B1）：MBR 主分区槽位提示 + 一键把最后分区扩到最大
        ("handleGrowMax", "MBR 满了以后没有「把最后分区扩到最大」的入口（一键 grow）"),
        ("MBR 分区表 4 个主分区已满", "MBR 4 主分区已满时没有黄条提示（剩余空间建不了新分区）"),
        ("把最后分区", "黄条里的按钮没写明「把最后分区 /dev/xxx 扩到 N MiB」"),
        ("还剩 1 个主分区槽位", "MBR 还剩 1 个槽位（第 4 个分区）时没有提前警告"),
    ):
        if anchor not in js:
            problems.append(f"install.js 缺锚点 {anchor!r}：{why}")
    return problems


def check_root_pass(entries):
    """root 口令一致性 + 登录页「密码为空」提示锚点（v0.6.2 起默认空口令）。

    /etc/shadow 里 root 的 hash 为空 ⇔ /etc/g68-release 的 root-pass= 为空。
    两者不一致说明构建期口径乱了（实测过：口令是空但文档写 g68rescue 会把人挡在门外）。
    """
    problems, note = [], ""
    sh = entries.get("etc/shadow", (0, b""))[1].decode("utf-8", "replace")
    rootline = next((l for l in sh.splitlines() if l.startswith("root:")), None)
    if rootline is None:
        return ["/etc/shadow 里没有 root 行"], ""
    h = rootline.split(":")[1] if rootline.count(":") >= 1 else None
    rel = entries.get("etc/g68-release", (0, b""))[1].decode("utf-8", "replace")
    m = re.search(r"^root-pass=(.*)$", rel, re.M)
    rel_pass = m.group(1).strip() if m else None
    if h == "":
        note = "root 口令: 空（账号 root，密码栏留空直接登录）"
        if rel_pass:
            problems.append(f"/etc/shadow 里 root 是空口令，但 /etc/g68-release 写着 root-pass={rel_pass!r}")
    else:
        note = "root 口令: 已设置（非空）"
        if rel_pass == "":
            problems.append("/etc/shadow 里 root 有口令 hash，但 /etc/g68-release 写着 root-pass 为空")
    # 登录页必须有「密码为空」提示（bootstrap 主题 + 默认模板；覆盖文件掉了就会红）
    for t in ("usr/share/ucode/luci/template/themes/bootstrap/sysauth.ut",
              "usr/share/ucode/luci/template/sysauth.ut"):
        txt = entries.get(t, (0, b""))[1].decode("utf-8", "replace")
        if not txt:
            problems.append(f"rootfs 里缺 /{t}（LuCI 登录页模板）")
        elif "密码为空" not in txt:
            problems.append(f"/{t} 里缺「密码为空」登录提示（device/spi-luci/files 的覆盖文件丢了？）")
    return problems, note

def main():
    if len(sys.argv) != 2:
        sys.exit("用法: verify-luci.py <sys-luci.itb | initramfs.cpio.gz>")
    p = Path(sys.argv[1])
    if not p.is_file():
        sys.exit(f"REJECTED: 找不到 {p}")
    raw = p.read_bytes()
    if len(raw) < 64:
        sys.exit("REJECTED: 文件太小")

    is_fit = struct.unpack(">I", raw[:4])[0] == FIT_MAGIC
    if not is_fit and raw[:2] != b"\x1f\x8b":
        sys.exit("REJECTED: 既不是 FIT 镜像也不是 gzip 的 initramfs")

    if is_fit:
        if len(raw) > READ_WINDOW:
            sys.exit(f"REJECTED: {len(raw)} 字节超过 U-Boot 读取窗口 {READ_WINDOW}")
        mk = None
        try:
            mk = subprocess.run(["mkimage", "-l", str(p)], capture_output=True, text=True)
        except FileNotFoundError:
            mk = None
        if mk is not None and mk.returncode == 0:
            txt = mk.stdout
            need = {
                "kernel": "Kernel Image" in txt and "Architecture: AArch64" in txt,
                "fdt": "Flat Device Tree" in txt,
                "ramdisk": "RAMDisk Image" in txt,
            }
            missing = [k for k, ok in need.items() if not ok]
            if missing:
                print(txt)
                sys.exit("REJECTED: FIT 缺分量: " + ", ".join(missing))
        else:
            print("[verify-luci] 提示: 无 mkimage，跳过 FIT 分量清单检查（CI 里会查）")

    found = find_initramfs(raw)
    if not found:
        sys.exit("REJECTED: 找不到 gzip 压缩的 initramfs（cpio）")
    ram_pos, ram_data = found
    ents = cpio_entries(ram_data)
    entries = {n: (m, b) for n, m, b in ents}
    if len(entries) != len(ents):
        print("[verify-luci] 提示: cpio 里有同名重复条目")

    problems, notes = check_entries(entries, str(p))
    _rp, _rp_note = check_root_pass(entries)
    problems = check_dev_nodes(ram_data) + problems + _rp + check_install_scan(entries) \
        + check_v064(entries) + check_v067(entries)
    if _rp_note:
        notes.append(_rp_note)
    _scan_note = check_install_scan_note(entries)
    if _scan_note:
        notes.append(_scan_note)
    if problems:
        print("REJECTED: sys-luci.itb 起不来：")
        for x in problems:
            print("  - " + x)
        sys.exit(1)

    # FIT 模式下再校验 /etc/g68-fit.env 的偏移真指向内核/dtb
    if is_fit:
        env = parse_env(entries["etc/g68-fit.env"][1].decode("utf-8", "replace"))
        for k in ("KERNEL_POS", "KERNEL_SIZE", "KERNEL_SHA256", "FDT_POS", "FDT_SIZE", "FDT_SHA256"):
            if not env.get(k):
                sys.exit(f"REJECTED: /etc/g68-fit.env 缺 {k}")
        kpos, ksize = int(env["KERNEL_POS"]), int(env["KERNEL_SIZE"])
        dpos, dsize = int(env["FDT_POS"]), int(env["FDT_SIZE"])
        kblob, dblob = raw[kpos:kpos + ksize], raw[dpos:dpos + dsize]
        if len(kblob) != ksize or len(dblob) != dsize:
            sys.exit("REJECTED: g68-fit.env 记录的偏移超出 FIT 长度")
        if hashlib.sha256(kblob).hexdigest() != env["KERNEL_SHA256"]:
            sys.exit("REJECTED: g68-fit.env 的 KERNEL_POS 指到的不是内核（sha256 不符）")
        if hashlib.sha256(dblob).hexdigest() != env["FDT_SHA256"]:
            sys.exit("REJECTED: g68-fit.env 的 FDT_POS 指到的不是 dtb（sha256 不符）")
        if struct.unpack(">I", dblob[:4])[0] != FIT_MAGIC:
            sys.exit("REJECTED: FDT 分量开头不是 dtb magic")
        # 交换芯片默认 VLAN 的 CPU 口必须是 6（SGMII→gmac1/eth0 能通的那条），
        # 7 是 RGMII→gmac0/eth1（stmmac DMA 起不来）→ 5 个网口全不通
        _cp = dtb_prop_u32(dblob, "/rtlgsw@0", "cpu_port")
        if _cp != 6:
            sys.exit(f"REJECTED: dtb 里 /rtlgsw@0 cpu_port = {_cp}（期望 6）")
        if kpos + ksize > READ_WINDOW or dpos + dsize > READ_WINDOW:
            sys.exit("REJECTED: 内核/dtb 超出 SPI 读取窗口")
        # 交换机驱动必须内建（=y）进内核 Image —— 最小救援系统里没有任何 .ko，
        # 5 个物理网口全在 RTL8367S 后面，驱动缺失 ⇒ CPU 口收不到包（v0.5 RX=0）。
        try:
            kper = gzip.decompress(kblob)
        except Exception as e:  # noqa: BLE001
            sys.exit(f"REJECTED: KERNEL_POS 处的数据不是合法 gzip: {e}")
        for anchor in (b"realtek,rtl8367s", b"VLAN initialization failed"):
            if anchor not in kper:
                sys.exit(f"REJECTED: 内核里找不到 RTL8367S 交换驱动锚点 {anchor!r}"
                         " —— CONFIG_SWCONFIG/RTL8366_SMI/RTL8367B_PHY 必须 =y，5 个网口会全不通")

    print(f"PASS: {p.name} {len(raw)} 字节 ({len(raw)/1048576:.2f} MiB)")
    print(f"      initramfs {len(ram_data)/1048576:.2f} MiB (未压缩), 条目 {len(entries)}")
    print(f"      /init 可执行 + musl 加载器就位 + 无悬空链接；{'; '.join(notes)}")


if __name__ == "__main__":
    main()
