#!/usr/bin/env python3
"""用 OpenWrt 24.10.1 官方 aarch64 包拼一个最小 rootfs（含 LuCI + ttyd），供 SPI 应急系统 B 方案用。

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
    "e2fsprogs", "sfdisk", "blkid", "lsblk", "fdisk",
    # 网线直连笔记本时自己当 DHCP 服务器（g68-fallback 起它）
    "dnsmasq",
    # wget：给 g68-install image <url> 下载镜像用（OpenWrt 的 busybox 没编 wget）
    "uclient-fetch",
]

# 这些依赖由我们自己内核内建 / 不需要打包
SKIP_DEPS = {
    "libc", "kernel", "libpthread", "libgcc", "libstdcpp", "libcrypt", "libnl-tiny",
    "kmod-", "libuci2",
}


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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("outdir")
    ap.add_argument("--release", default="24.10.1")
    ap.add_argument("--cache", default=None)
    ap.add_argument("--files", default=None, help="overlay 目录（默认 ../files）")
    ap.add_argument("--root-pass", default=os.environ.get("G68_ROOT_PASS", "g68rescue"))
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

    # --- overlay（我们的配置）---
    for base, _dirs, files in os.walk(files_dir):
        for fn in files:
            src = os.path.join(base, fn)
            rel = os.path.relpath(src, files_dir)
            dst = os.path.join(rootfs, rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
    print(f"[luci-rootfs] 覆盖配置: {files_dir}")

    # --- root 口令 ---
    try:
        h = subprocess.run(["openssl", "passwd", "-6", args.root_pass], capture_output=True,
                           text=True, check=True).stdout.strip()
        shadow = os.path.join(rootfs, "etc/shadow")
        lines = open(shadow).read().splitlines()
        lines = [f"root:{h}:19000:0:99999:7:::" if l.startswith("root:") else l for l in lines]
        open(shadow, "w").write("\n".join(lines) + "\n")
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
