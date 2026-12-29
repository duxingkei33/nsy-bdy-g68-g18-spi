#!/usr/bin/env bash
# =============================================================================
#  构建前置自检（跑在 uboot/luci/pack 三个编译 job 之前，几十秒内失败）
#
#  为什么要有：checkout 出来的脚本如果引用了仓库里不存在的文件，只有到
#  合并阶段才会炸（例如 `verify-full.py` 在 spi-system→spi-common 搬家时被漏掉，
#  55 分钟的 U-Boot + 内核编译全白跑）。这里提前把"引用存在性"和语法都查一遍。
#
#  用法: bash device/spi-common/preflight.sh   （仓库根目录执行）
# =============================================================================
set -euo pipefail
fail=0
bad() { echo "[preflight][FATAL] $*" >&2; fail=$((fail+1)); }

[ -f .github/workflows/spi-release.yml ] || { echo "[preflight][FATAL] 不在仓库根目录" >&2; exit 1; }

# 1) workflow 里显式写死的 device/** 文件路径都要存在
while IFS= read -r p; do
  [ -n "$p" ] || continue
  [ -e "$p" ] || bad "workflow 引用了不存在的路径: $p"
done < <(grep -ohE 'device/[A-Za-z0-9_./-]+\.(sh|py|json|conf|txt|its|ipk|bin)' \
           .github/workflows/spi-release.yml | sort -u)

# 2) 脚本里 "$here/<同目录文件>" 形式的引用都要存在
while IFS= read -r line; do
  f=${line%%:*}; ref=$(printf '%s' "$line" | sed -E 's/.*\$here\/([A-Za-z0-9_.-]+).*/\1/')
  [ -e "$(dirname "$f")/$ref" ] || bad "$f 引用了同目录下不存在的文件: $ref"
done < <(grep -rnE '\$here/[A-Za-z0-9_.-]+' device --include='*.sh' || true)

# 3) 语法自检
while IFS= read -r f; do
  bash -n "$f" || bad "bash 语法错误: $f"
done < <(find device .github -name '*.sh' -type f | sort)
while IFS= read -r f; do
  python3 -m py_compile "$f" || bad "python 语法错误: $f"
done < <(find device -name '*.py' -type f | sort)

# 4) pack 链路的关键件（历史上漏过）
for f in device/spi-common/pack-full.sh device/spi-common/verify-full.py \
         device/spi-common/installer.sh device/spi-luci/build-luci.sh \
         device/spi-luci/verify-luci.py device/spi-luci/fit-extract.py; do
  [ -s "$f" ] || bad "缺少关键文件: $f"
done

if [ "$fail" -ne 0 ]; then
  echo "[preflight] FAILED: $fail 项" >&2
  exit 1
fi
echo "[preflight] PASS: 引用完整性 + 语法自检通过"
