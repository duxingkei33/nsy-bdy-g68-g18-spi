#!/usr/bin/env python3
"""用 OpenWrt 24.10.1 官方 aarch64 包拼一个最小 rootfs（含 LuCI + ttyd），供 SPI 应急系统（OpenWrt + LuCI）用。

- 只下载官方 downloads.openwrt.org 的 .ipk（rockchip/armv8 目标 + aarch64_cortex-a53 三个 feed）
- 自动按 Depends 解析依赖（忽略 kmod / libc 这类由我们内建内核提供的虚拟依赖）
- 覆盖 device/spi-luci/files 下的配置（网络、uhttpd、rcS、eth0 自适应…）
- 生成 root 口令、/etc/rc.d 启动链接

用法: luci-rootfs.py <输出目录> [--release 24.10.1] [--cache 目录]
产出: <输出目录>/rootfs/  （后面 build-luci.sh 打 cpio.gz + FIT）
"""
import argparse
import gzip
import os
import re
import shutil
import subprocess
import sys
import urllib.request

ARCH = "aarch64_cortex-a53"
TARGET = "rockchip/armv8"

SEEDS = [
    # OpenWrt 基础
    "base-files", "busybox", "procd", "uci", "rpcd", "ubus", "ubusd", "ubox", "jsonfilter",
    "netifd", "uhttpd", "uhttpd-mod-ubus", "uhttpd-mod-lua", "rpcd-mod-file", "rpcd-mod-luci",
    # LuCI
    "luci-base", "luci-mod-admin-full", "luci-mod-status", "luci-mod-system", "luci-mod-network",
    "luci-lua-runtime", "luci-theme-bootstrap", "luci-compat", "luci-i18n-base-zh-cn",
    "luci-app-ttyd", "ttyd",
    # 分区/格式化工具（安装器用）
    # resize2fs 单独一个包（v0.6.7）：真机上 e2fsprogs 里**没有** resize2fs，
    # 用户烧完镜像只能自己 e2fsck/mkfs 折腾 —— 「把分区扩到最大」这个功能靠它。
    "e2fsprogs", "resize2fs", "sfdisk", "blkid", "lsblk", "fdisk",
    # blockdev（v0.6.11）：dd 完整盘镜像后让内核**只读**重读分区表（blockdev --rereadpt = BLKRRPART），
    # 不写盘、不动一个字节。以前没有它，只能靠 sfdisk --reapply，再不行就要把分区表写回去（危险）。
    "blockdev",
    # 网线直连笔记本时自己当 DHCP 服务器（g68-fallback 起它）
    "dnsmasq",
    # wget：给 g68-install image <url> 下载镜像用（OpenWrt 的 busybox 没编 wget）
    "uclient-fetch",
]

# 这些依赖由我们自己内核内建 / 不需要打包
# 注意 libc：OpenWrt 的 aarch64 包**全是动态链接**的（PT_INTERP=/lib/ld-musl-aarch64.so.1），
# 而 musl 动态加载器不在任何 .ipk 里（它是 build 期 toolchain 产物）。所以这里跳过依赖解析，
# 由 install_musl_loader() 从官方 target rootfs 包里单独把加载器取出来装进去。
SKIP_DEPS = {
    "libc", "kernel", "libpthread", "libgcc", "libstdcpp", "libcrypt", "libnl-tiny",
    "kmod-", "libuci2",
}

# musl 动态加载器 + 编译器运行库：都不在官方 .ipk 里（是 toolchain 产物），
# 只能从官方 aarch64 target 的 rootfs.tar.gz 里取（见 install_toolchain_libs）
MUSL_LOADER = "lib/ld-musl-aarch64.so.1"
TOOLCHAIN_FILES = (
    "lib/ld-musl-aarch64.so.1",   # 所有动态程序的 PT_INTERP
    "lib/libgcc_s.so.1",          # libz / libcrypto / libmount / libcom_err 等 .so 的 DT_NEEDED
)
MUSL_ROOTFS_TARGETS = ("armsr/armv8",)  # 官方发布 rootfs.tar.gz 的 aarch64_cortex-a53 target


def fetch(url: str, timeout=120) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "curl/8"})
    return urllib.request.urlopen(req, timeout=timeout).read()


def index_urls(release: str):
    return {
        "target": f"https://downloads.openwrt.org/releases/{release}/targets/{TARGET}/packages/Packages.gz",
        "base": f"https://downloads.openwrt.org/releases/{release}/packages/{ARCH}/base/Packages.gz",
        "luci": f"https://downloads.openwrt.org/releases/{release}/packages/{ARCH}/luci/Packages.gz",
        "packages": f"https://downloads.openwrt.org/releases/{release}/packages/{ARCH}/packages/Packages.gz",
    }


def load_indexes(release: str):
    pkgs = {}
    provides = {}
    for feed, url in index_urls(release).items():
        txt = gzip.decompress(fetch(url)).decode(errors="replace")
        for block in txt.split("\n\n"):
            d = {}
            for line in block.splitlines():
                if ": " in line:
                    k, v = line.split(": ", 1)
                    d[k] = v
            if "Package" in d:
                d["_feed"] = feed
                pkgs.setdefault(d["Package"], d)
    # Provides: 虚拟包名 → 真实包（例如 libncursesw6 → libncurses6）
    for name, d in pkgs.items():
        for prov in d.get("Provides", "").split(","):
            prov = prov.strip()
            if prov:
                provides.setdefault(prov, name)
    return pkgs, provides


def deps_of(d):
    out = []
    for part in d.get("Depends", "").split(","):
        part = part.strip()
        if not part:
            continue
        alt = part.split("||")[0].strip()
        name = re.split(r"[\s(]", alt)[0]
        if name:
            out.append(name)
    return out


def is_skipped(name: str) -> bool:
    for s in SKIP_DEPS:
        if s.endswith("-"):
            if name.startswith(s):
                return True
        elif name == s:
            return True
    return False


def resolve(pkgs, provides, seeds):
    todo = list(seeds)
    seen, order, missing = set(), [], []
    while todo:
        n = todo.pop(0)
        if n in seen:
            continue
        seen.add(n)
        d = pkgs.get(n)
        if d is None and n in provides:
            n = provides[n]
            d = pkgs.get(n)
        if d is None:
            # 有些包名带版本后缀（libiwinfo → libiwinfo20230701），按前缀找
            cands = sorted(k for k in pkgs if k.startswith(n))
            if cands:
                print(f"[luci-rootfs] 依赖名 {n} 按前缀匹配为 {cands[0]}")
                d = pkgs[cands[0]]
                n = cands[0]
            else:
                if not is_skipped(n):
                    missing.append(n)
                continue
        order.append(n)
        for dep in deps_of(d):
            if dep in seen or is_skipped(dep):
                continue
            todo.append(dep)
    return order, missing


def download_ipk(pkgs, name, cache, release):
    d = pkgs[name]
    fn = d.get("Filename") or f"{name}_{d.get('Version')}_{d.get('Architecture')}.ipk"
    url = os.path.dirname(index_urls(release)[d["_feed"]]) + "/" + fn
    path = os.path.join(cache, os.path.basename(fn))
    if not (os.path.exists(path) and os.path.getsize(path) > 0):
        data = fetch(url, timeout=300)
        with open(path, "wb") as f:
            f.write(data)
    return path


def extract_ipk(ipk_path, rootfs):
    tmp = "/tmp/luci-ipk-tmp"
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    subprocess.run(["tar", "-xzf", ipk_path, "-C", tmp], check=True)
    for name in ("data.tar.gz", "data.tar.xz", "data.tar.zst"):
        p = os.path.join(tmp, name)
        if os.path.exists(p):
            cmd = ["tar", "-x", "--no-same-owner"]
            cmd += ["-z"] if name.endswith("gz") else (["-J"] if name.endswith("xz") else [])
            subprocess.run(cmd + ["-f", p, "-C", rootfs], check=True)
            return
    raise RuntimeError(f"{ipk_path} 里没有 data.tar.*")


def manifest_libc(release: str, target: str):
    """取某个 target 的 manifest 里 libc/busybox 版本行，用来确认两边同一份 musl。"""
    url = (f"https://downloads.openwrt.org/releases/{release}/targets/{target}/"
           f"openwrt-{release}-{target.replace('/', '-')}.manifest")
    try:
        txt = fetch(url, timeout=60).decode("utf-8", "replace")
    except Exception:
        return {}
    out = {}
    for line in txt.splitlines():
        p = line.split()
        if p and p[0] in ("libc", "busybox"):
            out[p[0]] = line.strip()
    return out


def install_toolchain_libs(rootfs: str, cache: str, release: str, target: str = TARGET):
    """把 toolchain 产物（musl 加载器、libgcc_s）塞进 rootfs。

    OpenWrt 官方 .ipk 里的二进制都是动态链接的（PT_INTERP=/lib/ld-musl-aarch64.so.1），
    但加载器/运行库本身不在任何 .ipk 里 —— 它们是 toolchain 产物，只出现在 target 的
    rootfs 包里。缺加载器 → 内核 exec 任何程序都返回 ENOENT（静默），/init 起不来：
        Kernel panic - not syncing: No working init found
    缺 libgcc_s.so.1 → libz/libcrypto/libmount 等 .so 加载失败，e2fsprogs/uci 跟着挂。
    所以这里从官方 target rootfs.tar.gz 里单取这几个文件，并比对 libc 版本保持一致。
    """
    todo = [f for f in TOOLCHAIN_FILES if not os.path.exists(os.path.join(rootfs, f))]
    if not todo:
        print("[luci-rootfs] toolchain 文件（musl 加载器 / libgcc_s）已齐")
        return

    last_err = None
    for tgt in MUSL_ROOTFS_TARGETS:
        url = (f"https://downloads.openwrt.org/releases/{release}/targets/{tgt}/"
               f"openwrt-{release}-{tgt.replace('/', '-')}-rootfs.tar.gz")
        fn = os.path.join(cache, os.path.basename(url))
        try:
            if not (os.path.exists(fn) and os.path.getsize(fn) > 0):
                print(f"[luci-rootfs] 下载 toolchain 文件来源: {url}")
                data = fetch(url, timeout=600)
                with open(fn, "wb") as f:
                    f.write(data)
            import tarfile
            got = {}
            with tarfile.open(fn, "r:gz") as tf:
                for m in tf.getmembers():
                    nm = m.name.lstrip("./")
                    if nm in todo:
                        got[nm] = tf.extractfile(m).read()
            lack = [f for f in todo if f not in got]
            if lack:
                raise RuntimeError(f"{fn} 里没有 {lack}")
            for rel, body in got.items():
                if body[:4] != b"\x7fELF":
                    raise RuntimeError(f"/{rel} 不是 ELF")
                dst = os.path.join(rootfs, rel)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                with open(dst, "wb") as f:
                    f.write(body)
                os.chmod(dst, 0o755)
                print(f"[luci-rootfs] toolchain 文件就位: /{rel} {len(body)} 字节")
            # /lib/libc.so 跟着补上（官方 rootfs 里与加载器同一份）
            libc_so = os.path.join(rootfs, "lib/libc.so")
            if not os.path.lexists(libc_so) and MUSL_LOADER in got:
                with open(libc_so, "wb") as f:
                    f.write(got[MUSL_LOADER])
                os.chmod(libc_so, 0o755)

            # 版本一致性守卫：rootfs 里的 busybox 与加载器来源 target 必须同一份 libc
            want = manifest_libc(release, target).get("libc")
            gotv = manifest_libc(release, tgt).get("libc")
            if want and gotv and want != gotv:
                raise RuntimeError(f"libc 版本不一致: {target} [{want}] vs {tgt} [{gotv}]")
            if want and gotv:
                print(f"[luci-rootfs] libc 版本一致: {want}")
            return
        except Exception as e:  # noqa: BLE001
            last_err = e
            print(f"[luci-rootfs] 从 {tgt} 取 toolchain 文件失败: {e}")
    raise RuntimeError(f"取不到 {todo}: {last_err}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("outdir")
    ap.add_argument("--release", default="24.10.1")
    ap.add_argument("--cache", default=None)
    ap.add_argument("--files", default=None, help="overlay 目录（默认 ../files）")
    # 默认**空口令**（root 直接登录、密码留空）；要用口令时传 --root-pass / 设 G68_ROOT_PASS
    ap.add_argument("--root-pass", default=os.environ.get("G68_ROOT_PASS", ""))
    args = ap.parse_args()

    here = os.path.dirname(os.path.abspath(__file__))
    files_dir = args.files or os.path.join(here, "files")
    outdir = os.path.abspath(args.outdir)
    cache = args.cache or os.path.join(outdir, "ipk-cache")
    rootfs = os.path.join(outdir, "rootfs")
    os.makedirs(cache, exist_ok=True)
    shutil.rmtree(rootfs, ignore_errors=True)
    os.makedirs(rootfs)

    print(f"[luci-rootfs] 读 {args.release} 索引 …")
    pkgs, provides = load_indexes(args.release)
    order, missing = resolve(pkgs, provides, SEEDS)
    print(f"[luci-rootfs] {len(order)} 个包" + (f"，未找到: {missing}" if missing else ""))

    total = 0
    for n in order:
        p = download_ipk(pkgs, n, cache, args.release)
        total += os.path.getsize(p)
        extract_ipk(p, rootfs)
    print(f"[luci-rootfs] ipk 合计 {total/1048576:.2f} MiB")

    # --- toolchain 文件（musl 加载器 / libgcc_s：不在任何 .ipk 里，缺了程序全都跑不起来）---
    install_toolchain_libs(rootfs, cache, args.release)

    # --- overlay（我们的配置）---
    #  git 里存的是 100644 就不会带 +x（v0.4 的 /init 就是这样丢了可执行位 →
    #  内核 "Failed to execute /init (error -13)" → No working init found）。
    #  所以既有 shebang 的文件 / etc/init.d 下的脚本，复制后统一补 0755。
    for base, _dirs, files in os.walk(files_dir):
        for fn in files:
            src = os.path.join(base, fn)
            rel = os.path.relpath(src, files_dir)
            dst = os.path.join(rootfs, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
            if rel.startswith("etc/init.d/") or os.path.isfile(src) and open(src, "rb").read(2) == b"#!":
                os.chmod(dst, 0o755)
    print(f"[luci-rootfs] 覆盖配置: {files_dir}")

    # 兜底：/init 必须可执行（cpio 里的 mode 直接决定内核能不能 exec）
    chmod_i = os.path.join(rootfs, "init")
    if os.path.exists(chmod_i) and not os.access(chmod_i, os.X_OK):
        os.chmod(chmod_i, 0o755)
        print("[luci-rootfs] 修正 /init 可执行位 → 0755")
    if not os.path.exists(chmod_i):
        raise RuntimeError("overlay 里没有 /init（device/spi-luci/files/init）")

    # --- root 口令（v0.6.2 起默认为空）---
    #  空口令 → /etc/shadow 写成 root::…（与 OpenWrt 出厂镜像一致），LuCI 账号 root 密码留空即可登录。
    try:
        shadow = os.path.join(rootfs, "etc/shadow")
        if args.root_pass == "":
            h = ""          # 空 hash = 不需要密码
        else:
            h = subprocess.run(["openssl", "passwd", "-6", args.root_pass], capture_output=True,
                               text=True, check=True).stdout.strip()
        lines = open(shadow).read().splitlines()
        lines = [f"root:{h}:19000:0:99999:7:::" if l.startswith("root:") else l for l in lines]
        open(shadow, "w").write("\n".join(lines) + "\n")
        if h == "":
            print("[luci-rootfs] root 口令为空（登录: 账号 root，密码留空直接登录）")
        else:
            print("[luci-rootfs] root 口令已设置（登录: root / " + args.root_pass + "）")
    except Exception as e:
        print("[luci-rootfs] 警告: 设置 root 口令失败:", e)

    # --- /etc/rc.d 启动链接 ---
    rcd = os.path.join(rootfs, "etc/rc.d")
    os.makedirs(rcd, exist_ok=True)
    enable = {
        "S10boot": "boot", "S11sysctl": "sysctl", "S12rpcd": "rpcd", "S20network": "network",
        "S50uhttpd": "uhttpd", "S95done": "done", "S99ttyd": "ttyd",
        "S99g68-fallback": "g68-fallback",
    }
    for link, target in enable.items():
        src = os.path.join(rootfs, "etc/init.d", target)
        if os.path.exists(src):
            lp = os.path.join(rcd, link)
            if os.path.lexists(lp):
                os.remove(lp)
            os.symlink(f"../init.d/{target}", lp)
        else:
            print(f"[luci-rootfs] 警告: /etc/init.d/{target} 不存在，跳过 {link}")

    # --- opkg 的 Alternatives 我们没跑，这里手工补齐 ---
    # uclient-fetch 包的 control 里写着 Alternatives: 200:/usr/bin/wget:/bin/uclient-fetch
    uf = os.path.join(rootfs, "bin/uclient-fetch")
    if os.path.exists(uf):
        wg = os.path.join(rootfs, "usr/bin/wget")
        os.makedirs(os.path.dirname(wg), exist_ok=True)
        if os.path.lexists(wg):
            os.remove(wg)
        os.symlink("/bin/uclient-fetch", wg)
        print("[luci-rootfs] /usr/bin/wget -> /bin/uclient-fetch（g68-install image 用）")

    # --- 瘦身 ---
    for p in ("usr/share/man", "usr/share/doc", "usr/lib/opkg", "var/opkg-lists", "tmp",
              "overlay", "rom"):
        shutil.rmtree(os.path.join(rootfs, p), ignore_errors=True)
    os.makedirs(os.path.join(rootfs, "tmp"), exist_ok=True)

    print("[luci-rootfs] 完成:", rootfs)
    # 统计
    n = sum(len(f) for _, _, f in os.walk(rootfs))
    print(f"[luci-rootfs] 文件数 {n}")


if __name__ == "__main__":
    main()
