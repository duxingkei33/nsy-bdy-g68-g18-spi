#!/usr/bin/env bash
# Tests control flow with mocks, not U-Boot/hardware.
set -euo pipefail
program=$(cd "$(dirname "$0")" && pwd)/bootcmd.txt
run() (
    set +e
    local mode=$1
    local expected=(usb mmc0 nvme dhcp)
    if [[ "$mode" == skip_dhcp ]]; then expected=(usb mmc0 nvme); fi
    local calls=0
    local complete=0
    local scriptaddr=mock
    local distro_bootpart=none
    env() {
        case "$2" in
            spi_once) [[ "$mode" == nosystem || "$mode" == fnos || "$mode" == skip_dhcp ]] ;;
            spi_skip_dhcp) [[ "$mode" == skip_dhcp ]] ;;
            boot_script_dhcp) return 1 ;;
            *) return 99 ;;
        esac
    }
    setenv() {
        local key=$1
        shift
        if [[ $key == boot_targets && "$*" != "usb mmc0 nvme dhcp" ]]; then exit 90; fi
        printf -v "$key" '%s' "$*"
    }
    bootflow() {
        [[ "$1" == scan && "$2" == -lbG && "$3" == "${expected[calls%${#expected[@]}]}" ]] || exit 91
        calls=$((calls+1))
        printf 'FLOW %s\n' "$3"
        if [[ $mode == usb && $calls == 1 ]]; then exit 17; fi
        if [[ $mode == repeat && $calls == 13 && $complete == 1 ]]; then exit 19; fi
        return 0 # "scan completed", NOT boot success
    }
    sleep() { [[ $1 == 5 ]] && complete=1; return 0; }
    pci() { return 0; }
    nvme() { return 0; }
    usb() { echo "USB $*"; }
    test() {
        if [[ $1 == -e ]]; then
            [[ "$mode" == fnos && "$2" == nvme && "$3" == 0:4 && "$4" == /vmlinuz ]]
        else
            builtin test "$@"
        fi
    }
    load() { [[ $mode == fnos && $2 == 0:4 && $4 == /boot.scr ]]; }
    # SPI system fallback mocks (only used after the scan chain and fnOS fallback fail)
    sf() {
        [[ $1 == probe || $1 == read ]] || return 1
        echo "SF $*"
        return 0
    }
    bootm() {
        if [[ $mode == spi ]]; then echo "BOOTM $*"; exit 20; fi
        return 1
    }
    source() {
        [[ $1 == mock && "$devtype" == nvme && "$devnum" == 0 && $distro_bootpart == 4 ]] ||
            exit 93
        exit 18
    }
    . "$program"
)
check() {
    local ret=0 output
    output=$(run "$1") || ret=$?
    [[ $ret == "$2" ]] || { printf '%s\n' "$output"; exit 1; }
    [[ $(grep -c '^FLOW ' <<< "$output") == "$3" ]] || { printf '%s\n' "$output"; exit 1; }
    if [[ "$1" == skip_dhcp ]]; then
        [[ $(grep -c '^SPI-BOOT skip dhcp$' <<< "$output") == 3 ]]
        ! grep -q '^FLOW dhcp$' <<< "$output"
    fi
    if [[ "$1" == spi ]]; then
        # SPI 系统兜底必须排在 12 次 bootflow 扫描与 fnOS 兜底之后
        grep -qx 'SPI-FB SPI system fallback' <<< "$output" || exit 1
        grep -qx 'SF probe' <<< "$output" || exit 1
        grep -qx 'BOOTM 0x10000000' <<< "$output" || exit 1
        [ "$(grep -n '^FLOW ' <<< "$output" | tail -1 | cut -d: -f1)" \
          -lt "$(grep -n '^SPI-FB SPI system fallback$' <<< "$output" | head -1 | cut -d: -f1)" ] || exit 1
    fi
}
check usb 17 1
check nosystem 1 12
check fnos 18 12
check repeat 19 13
check skip_dhcp 1 9
check spi 20 12
echo 'PASS: strict order; handoff stops scanning; three failed rounds trigger fallback; retry cycles continue; DHCP opt-out; SPI system fallback last'
