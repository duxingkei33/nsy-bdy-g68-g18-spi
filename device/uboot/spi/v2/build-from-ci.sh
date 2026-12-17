#!/usr/bin/env bash
set -euo pipefail
top=$(git rev-parse --show-toplevel)
here=$(cd "$(dirname "$0")" && pwd)
os=$(realpath -e "${1:?iStoreOS directory}")
out=$(realpath -m "${2:?candidate output directory}")
test ! -e "$out"

# Use the exact U-Boot tree prepared by the audited OpenWrt package, including patches.
# Keep the eMMC build products untouched.
mapfile -t bins < <(find "$os/build_dir" -type f -name u-boot-rockchip.bin -path '*nsy-g68-plus*')
[[ ${#bins[@]} == 1 ]] || { printf 'Expected one G68 eMMC build, got %s\n' "${#bins[@]}" >&2; exit 1; }
temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
src="$temp/src"
cp -a -- "$(dirname "${bins[0]}")" "$src"
mkdir -p "$out"
{
    cd "$top"
    make -C "$src" mrproper
    mapfile -t ddr < <(find "$os/staging_dir" -type f -name rk3568_ddr_1560MHz_v1.21.bin)
    mapfile -t bl31 < <(find "$os/staging_dir" -type f -name rk3568_bl31_v1.44.elf)
    [[ ${#ddr[@]} == 1 && ${#bl31[@]} == 1 ]] ||
        { echo 'Missing/ambiguous board DDR and BL31 inputs; stop rather than use other blobs' >&2; exit 1; }
    git -C "$os" rev-parse HEAD > "$out/istoreos-commit.txt"
    if bash "$here/build-candidate.sh" "$top" "$src" "${ddr[0]}" "${bl31[0]}" "$out/candidate"; then
        for f in SPI-v2-CANDIDATE.img build.log sha256sums final.config spl.dtb spl-symbols.txt full-commit.txt base-files.sha256; do
            mv -- "$out/candidate/$f" "$out/$f"
        done
    else
        if [[ -f "$out/candidate/build.log" ]]; then cp "$out/candidate/build.log" "$out/build.log"; fi
        if [[ -f "$out/candidate/spl-symbols.txt" ]]; then cp "$out/candidate/spl-symbols.txt" "$out/spl-symbols.txt"; fi
        exit 1
    fi
} 2>&1 | tee "$out/pipeline.log"
