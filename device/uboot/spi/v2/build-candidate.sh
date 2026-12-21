#!/usr/bin/env bash
# Builds files only. Never operates on any disk device, router, or release.
set -euo pipefail
here=$(cd -- "$(dirname -- "$0")" && pwd)
[[ $# == 5 ]] || { echo "Usage: $0 FULL_CHECKOUT CLEAN_UBOOT_SOURCE DDR_BLOB BL31_ELF NEW_OUTPUT_DIR" >&2; exit 2; }
full=$(realpath -e "$1")
up=$(realpath -e "$2")
ddr=$(realpath -e "$3")
bl31=$(realpath -e "$4")
out=$(realpath -m "$5")
test -f "$ddr" && test -s "$ddr" && test -f "$bl31" && test -s "$bl31"
for x in bash make gcc bison flex fdtget python3 sha256sum readelf "${CROSS_COMPILE:-aarch64-linux-gnu-}gcc" "${CROSS_COMPILE:-aarch64-linux-gnu-}nm"; do
    command -v "$x" >/dev/null || { echo "Missing build tool: $x" >&2; exit 2; }
done
git -C "$full" diff --quiet HEAD -- device/uboot ||
    { echo "The U-Boot overlay differs from the checked-out commit" >&2; exit 2; }
grep -Eq '^VERSION[[:space:]]*=[[:space:]]*2024$' "$up/Makefile"
grep -Eq '^PATCHLEVEL[[:space:]]*=[[:space:]]*10$' "$up/Makefile"
grep -q 'filename = "u-boot-rockchip-spi.bin"' "$up/arch/arm/dts/rockchip-u-boot.dtsi"
grep -q 'offset = <0x8000>' "$up/arch/arm/dts/rk356x-u-boot.dtsi"
[[ ! -e "$up/.config" && ! -e "$up/include/config/auto.conf" ]] ||
    { echo "Provide a clean, complete (not sparse) source tree" >&2; exit 2; }
readelf -h "$bl31" | grep -qi aarch64 || { echo "BL31 must be an AArch64 ELF" >&2; exit 2; }
mkdir -- "$out"
src="$out/src"
obj="$out/obj"
mkdir -- "$src" "$obj"
(cd "$up"; tar --exclude=.git -cf - .) | (cd "$src"; tar -xf -)
cp -a "$full/device/uboot/overlay/." "$src/"
cp "$full/device/uboot/static/"*.dts* "$src/arch/arm/dts/"
cp "$full/device/uboot/static/nsy-g68-plus-rk3568_defconfig" "$src/configs/"
cat "$here/spi-v2.dtsi" >> "$src/arch/arm/dts/rk3568-nsy-g68-plus-u-boot.dtsi"
export CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}
export ROCKCHIP_TPL="$ddr" BL31="$bl31"
make -C "$src" O="$obj" nsy-g68-plus-rk3568_defconfig
symbols=(
    ROCKCHIP_SPI_IMAGE ROCKCHIP_SFC SPI DM_SPI SPI_FLASH DM_SPI_FLASH
    SPL_SPI SPL_DM_SPI SPL_DM_SPI_FLASH SPL_SPI_FLASH_SUPPORT SPL_SPI_LOAD
    SPI_FLASH_SFDP_SUPPORT SPI_FLASH_WINBOND SPL_BOARD_INIT ROCKCHIP_EXTERNAL_TPL ADC SPL_ADC SARADC_ROCKCHIP
    SYSRESET SYSRESET_CMD_RESET SPL_SYSRESET
    SPL_POWER DM_REGULATOR DM_REGULATOR_FIXED SPL_DM_REGULATOR SPL_DM_REGULATOR_FIXED
    DM_GPIO SPL_GPIO SPL_DM_GPIO ROCKCHIP_GPIO
    BOOTSTD BOOTSTD_FULL CMD_BOOTFLOW CMD_BOOTFLOW_FULL BOOTMETH_SCRIPT BOOTMETH_EXTLINUX
    HUSH_PARSER USE_BOOTCOMMAND BOARD_LATE_INIT CMD_NVME CMD_PCI
    CMD_SOURCE CMD_FS_GENERIC CMD_SLEEP CMD_PART CMD_BOOTI CMD_IMPORTENV
    CMD_DHCP CMD_USB DOS_PARTITION EFI_PARTITION
)
for sym in "${symbols[@]}"; do "$src/scripts/config" --file "$obj/.config" -e "$sym"; done
"$src/scripts/config" --file "$obj/.config" --set-val SF_DEFAULT_BUS 4
# round4: spl_spi_load_image() passes CONFIG_SF_DEFAULT_SPEED to spi_flash_probe();
# _spi_get_bus_and_cs() applies it over the DT spi-max-frequency. U-Boot default is
# 1MHz, below RK3568 SFC's 24MHz floor -> clk_set_rate -2 -> "set_freq=1000000Hz
# fail" -> SPI probe failed -> no boot device at all. Pin 24MHz explicitly.
"$src/scripts/config" --file "$obj/.config" --set-val SF_DEFAULT_SPEED 24000000
"$src/scripts/config" --file "$obj/.config" --set-val SYS_SPI_U_BOOT_OFFS 0x60000
python3 "$here/set-bootcommand.py" write "$obj/.config" "$here/bootcmd.txt"
make -C "$src" O="$obj" olddefconfig
cp "$obj/.config" "$out/final.config"
python3 "$here/set-bootcommand.py" check "$obj/.config" "$here/bootcmd.txt"
for sym in "${symbols[@]}"; do
    grep -qx "CONFIG_${sym}=y" "$obj/.config" ||
        { echo "Kconfig dropped CONFIG_${sym}; resolve dependencies, do not package" >&2; exit 1; }
done
grep -qx 'CONFIG_SF_DEFAULT_BUS=4' "$obj/.config"
grep -qx 'CONFIG_SF_DEFAULT_SPEED=24000000' "$obj/.config" ||
    { echo "SF_DEFAULT_SPEED is not 24MHz; SPL SPI probe would fail with 1MHz" >&2; exit 1; }
grep -Eiq '^CONFIG_SYS_SPI_U_BOOT_OFFS=0x0*60000$' "$obj/.config"
grep -Eiq '^CONFIG_ROCKCHIP_BOOT_MODE_REG=0x0*fdc20200$' "$obj/.config"
make -C "$src" O="$obj" -j"${JOBS:-4}" 2>&1 | tee "$out/build.log"
test -s "$obj/u-boot-rockchip-spi.bin"
"${CROSS_COMPILE}nm" --defined-only "$obj/spl/u-boot-spl" > "$out/spl-symbols.txt"
for sym in spl_board_init setup_boot_mode rockchip_dnl_key_pressed rockchip_sysreset_request; do
    grep -Eq "[[:space:]]$sym$" "$out/spl-symbols.txt" ||
        { echo "Required SPI SPL symbol not linked: $sym" >&2; exit 1; }
done
dt="$obj/spl/u-boot-spl.dtb"
test -s "$dt"
cp "$dt" "$out/spl.dtb"
test "$(fdtget -t s "$dt" /spi@fe300000 status)" = okay
# Board SPI NOR is Winbond W25Q256JWEQ (W25Q256JW series, JEDEC 0xef6019;
# U-Boot's ID-table template name w25q256fw is not the physical part number).
# With SPL_SPI_FLASH_TINY
# Y, spi_nor_ids[] is still compiled from spi-nor-ids.c and entries are gated
# per vendor. Without SPI_FLASH_WINBOND the table is empty: spi_nor_read_id()
# returns -EMEDIUMTYPE (dev_dbg, silent on TTL), flash probe fails and
# spl_node_to_boot_device() falls back to BOOT_DEVICE_MMC1.
grep -qx 'CONFIG_SPI_FLASH_WINBOND=y' "$obj/.config" ||
    { echo "SPI flash vendor ID table lacks WINBOND; flash@0 probe would fail -> MMC1" >&2; exit 1; }
# SPL boot-order mapping requires a DM-bindable SPI flash node.  The board
# DTS only has legacy "spi-nor", which U-Boot 2024.10's jedec_spi_nor driver
# does not match; then board_boot_order() falls back to BOOT_DEVICE_MMC1.
flash_compat=$(fdtget -t s "$dt" /spi@fe300000/flash@0 compatible)
printf '%s\n' "$flash_compat" | tr ' ' '\n' | grep -qx 'jedec,spi-nor' ||
    { echo "SPL DTB flash@0 must include jedec,spi-nor (got: $flash_compat)" >&2; exit 1; }
printf '%s\n' "$flash_compat" | tr ' ' '\n' | grep -qx 'spi-nor' ||
    { echo "SPL DTB flash@0 must keep legacy spi-nor compatibility" >&2; exit 1; }
# RK3568 CRU sclk_sfc has no divider; reachable rates are 24/50/75/100/125/150
# MHz. A request below 24 MHz (e.g. 20 MHz) makes clk_set_rate() return -ENOENT,
# SFC probe aborts and SPL falls back to MMC1 (TTL round2:
# "set_freq=20000000Hz fail ... err=-2"). A 25 MHz request would be rounded
# down to 24 MHz; we pin the explicit 24 MHz value in both DT and guard.
sfc_hz=$(fdtget -t u "$dt" /spi@fe300000/flash@0 spi-max-frequency)
case "$sfc_hz" in
    24000000|50000000|75000000|100000000|125000000|150000000) ;;
    *) echo "SPL DTB flash@0 spi-max-frequency=$sfc_hz must be an explicit RK3568 SFC rate >=24MHz (25MHz would round to 24MHz; <24MHz fails)" >&2; exit 1 ;;
esac
test "$(fdtget -t s "$dt" /saradc@fe720000 status)" = okay
test "$(fdtget -t s "$dt" /vcc1v8-adc regulator-name)" = vcc1v8_adc
fdtget -t x "$dt" /saradc@fe720000 vref-supply > /dev/null
fdtget -t x "$dt" /saradc@fe720000 clocks > /dev/null
# SPL boot order must be pinned to SPI (no same-as-spl, no eMMC fallback):
# the SPL FIT is loaded from the on-chip SPI NOR at 0x60000 on every cold boot.
test "$(fdtget -t s "$dt" /chosen u-boot,spl-boot-order)" = '/spi@fe300000/flash@0'
python3 "$here/verify-spi.py" "$obj/u-boot-rockchip-spi.bin" "$out/SPI-v2-CANDIDATE.img"
(
    cd "$out"
    sha256sum "$ddr" "$bl31" SPI-v2-CANDIDATE.img final.config spl.dtb > sha256sums
    git -C "$full" rev-parse HEAD > full-commit.txt
    sha256sum "$up/Makefile" "$up/arch/arm/dts/rk356x-u-boot.dtsi" > base-files.sha256
)
echo 'Static checks passed. Still NOT a hardware-validated release.'
