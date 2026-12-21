# SPI v2 candidate change record

Base: Full `a4f388b7a798ced5331b13d9c2d98bd265d2f2c4`, public v1 asset `g68-hybrid-2026.12.16-r1`.

CI follow-up: [run 49967096236](https://github.com/iiibeloved/iStoreOS-G68-Full/actions/runs/49967096236) exposed `scripts/config --set-str` inserting the previous value for each unescaped ampersand. Use nested DHCP checks and write the boot command without sed; require exact round-trip through olddefconfig. Keep failing configuration and DT (when built) in diagnostics. Add regression coverage for the DHCP opt-out and command serialization.

| v1 finding | v2 change | Verification boundary |
|---|---|---|
| The published SPI prefix is byte-for-byte the eMMC boot area; the RK356x SPI format was never built. | Use the same prepared U-Boot sources but build an independent SPI target. Enforce RKNS at 0x8000, FIT at 0x60000, and verified component hashes. | v1 negative test verified locally; candidate cross-build and positive byte verification required. |
| Published SPL DT lacks SPI controller/flash and SARADC. | Retain SFC/NOR and ADC/reference-supply in SPL and explicitly enable SPL board init and the Rockchip system-reset backend; verify the real compiled DT and linked SPL symbols. | Compile/DT still do not prove real ADC readings, BootROM USB enumeration or autonomous SPI start. |
| `bootflow scan -lb` returns 0 after an ordinary scan even when no OS boots. | Treat all returned scans as no handoff; explicitly scan USB/eMMC/NVMe/DHCP in order, repeat a group after the guarded fnOS fallback. | Mock tested; real U-Boot, slow media, DHCP and target board must pass. |
| Raw NVMe fallback read only a kernel, passed uninitialised ramdisk/DTB addresses. | Use only a validated file-based boot script on the identified fnOS BOOT layout. | Test actual installed fnOS version on fixture; do not infer success from a mock script. |
| SPI and eMMC could be rebuilt against different revisions or tagged with newer docs instead of the build commit. | Capture one iStoreOS SHA per workflow; candidate and firmware jobs can succeed/fail independently. Attach exact commits, hash and final DT/Kconfig to Actions. SPI candidate stays out of stable Releases. | Keep GitHub Actions run link and retain the log; no real board claim until report with hashes and board ID exists. |

## v3 (nsy-bdy-g68-g18-spi): cold-boot SPI-FIT-first

Repo forked from `iStoreOS-G68-Full@fix/g68-spi-v2` into standalone
`iiibeloved/nsy-bdy-g68-g18-spi`. This change touches only **where SPL loads
U-Boot proper from**; bootcmd scanning, eMMC/NVMe payloads and the MaskROM
key path are unchanged.

- **Root cause confirmed from U-Boot v2024.10 source**: Rockchip `spl_boot_device()`
  hardcodes `BOOT_DEVICE_MMC1` for non-ChromeBook targets, and
  `board_boot_order()` resolves the `same-as-spl` entry via
  `board_spl_was_booted_from()` reading the BROM bootsource ID register. On real
  hardware that register reports eMMC, so `same-as-spl` resolved to
  `/mmc@fe310000` and the console showed `Trying to boot from MMC1` even though
  SPL itself was loaded from SPI. Consequence: an eMMC-less SPI+NVMe machine
  cannot find any SPL boot device.
- **Fix**: `device/uboot/spi/v2/spi-v2.dtsi` sets
  `u-boot,spl-boot-order = "/spi@fe300000/flash@0";` (explicit SPI flash node,
  no `same-as-spl`). `spl_node_to_boot_device()` probes that node as
  `UCLASS_SPI_FLASH` -> `BOOT_DEVICE_SPI`, so `boot_from_devices()` loads the
  FIT at `0x60000` directly. eMMC fallback intentionally omitted per decision;
  recovery is via long-press MaskROM + RKDevTool. Re-enable fallback by
  appending `, &sdhci` to the same property and updating the assertion.
- **Guards updated**: `build-candidate.sh` fdtget assertion now expects the
  SPI-only string; `scripts/verify-uboot.sh` gained section 1b to reject any
  regression to `same-as-spl`/MMC-first and to require the assertion sync.
- **Verification boundary**: static/source + build-guard level only. Real
  cold-boot TTL (expect `Trying to boot from SPI` and a Dec17 v2 U-Boot banner)
  is still required before any hardware-validated claim.

## v4 (2026-12-20): fix DM-compatible blind spot in SPI-first pinning

Real-board TTL from 2026-12-20 showed the v3 pinning was still ineffective:
the new SPL banner appeared, but the console printed `Trying to boot from MMC1`
and the old eMMC U-Boot proper (`Oct 15 2026`) was loaded. Source-level
re-check found the remaining gap in U-Boot 2024.10's `spl-boot-order.c`:
`board_boot_order()` only maps a DT node to `BOOT_DEVICE_SPI` when
`uclass_get_device_by_of_offset(UCLASS_SPI_FLASH, node, ...)` succeeds. The
`jedec_spi_nor` DM driver matches `jedec,spi-nor`, but the board DTS only had
legacy `spi-nor`; the mapping failed, so SPL fell back to
`spl_boot_device()` = `BOOT_DEVICE_MMC1`.

- `spi-v2.dtsi`: override `flash@0` compatible to
  `"jedec,spi-nor", "spi-nor"` while keeping `bootph-pre-ram` and the
  conservative 1-line SPI settings.
- `build-candidate.sh`: after `olddefconfig`, assert the *compiled* SPL DTB
  flash node contains both `jedec,spi-nor` and `spi-nor`; refuse to package
  otherwise.
- `verify-spi.py`: parse the SPL DTB from the final image and assert
  `u-boot,spl-boot-order = /spi@fe300000/flash@0`, `sfc` status `okay`, and
  the two flash compatibles.
- `scripts/verify-uboot.sh`: section 1b now cross-checks all three assets so
  a future drop of `jedec,spi-nor` fails at repo level.

Expected cold-boot evidence after this fix: `Trying to boot from SPI`, followed
by the Dec18 v2 U-Boot banner and `SPI-BOOT scan ...` lines.

## v5 (2026-12-20, round 2): fix illegal SFC clock frequency

Second real-board TTL (2026-12-20 22:02) showed the v4 compatible fix **did**
take effect — the console now printed `rockchip_sfc spi@fe300000:
set_freq=20000000Hz fail, check if it's the cru support level` and
`Cannot set speed (err=-2)`, which only happens once SPL DM binds the SFC node.
But `Trying to boot from MMC1` and the old `Oct 15 2026` proper remained.

Root cause: RK3568 `sclk_sfc` is a `COMPOSITE_NODIV` mux whose parent list is
`xin24m/cpll_50m/gpll_75m/gpll_100m/cpll_125m/gpll_150m` — i.e. only
24/50/75/100/125/150 MHz. The DTS `spi-max-frequency = <20000000>` (20 MHz)
is unreachable, so `clk_set_rate()` returns `-EINVAL` (-2),
`rockchip_sfc_set_speed()` aborts SFC probe, SPL cannot read the FIT and again
falls back to `BOOT_DEVICE_MMC1`.

- `spi-v2.dtsi` / hybrid board DTS + u-boot.dtsi: set
  `spi-max-frequency = <24000000>` (xin24m, slowest CRU-reachable rate).
- `build-candidate.sh`: assert the compiled SPL DTB flash frequency is one of
  the six explicit CRU rates (24000000 etc.). `<24 MHz` (e.g. 20 MHz) is
  rejected because `clk_set_rate()` returns `-ENOENT`; a 25 MHz request is
  actually accepted and rounded down to 24 MHz, but the DT/guard pin 24000000
  explicitly so the declared rate equals the real clock.
- `verify-spi.py`: parse frequency from the final image SPL DTB and reject
  non-reachable values.
- `scripts/verify-uboot.sh`: cross-check the 24 MHz value in both repos.

Expected evidence after v5: the `set_freq ... fail / Cannot set speed` lines
disappear and `Trying to boot from SPI` appears. Hardware validation pending.

## v6 (2026-12-20, round 3): empty SPI NOR ID table in SPL

Third real-board TTL (2026-12-20 22:19/22:32, fix2 image) showed the v5 clock
fix **did** take effect (no `set_freq=20000000Hz fail` / `Cannot set speed`),
yet SPL still printed `Trying to boot from MMC1` and loaded the old Oct 15
proper. Root cause is **not** DT/bootph (fdtgrep strips `bootph-pre-ram`
markers from the final SPL DTB, so their absence there is expected):

- SPL builds `spi-nor-tiny.o` (`CONFIG_SPL_SPI_FLASH_TINY=y`) plus
  `spi-nor-ids.o`. In `spi-nor-ids.c`, every Winbond entry (including
  `w25q256fw` = JEDEC `0xef6019`; that is only U-Boot's ID-table template
  name, while the board's physical chip is W25Q256JWEQ, W25Q256JW series)
  is wrapped in
  `#ifdef CONFIG_SPI_FLASH_WINBOND`.
- The candidate `.config` had **all** `CONFIG_SPI_FLASH_{WINBOND,MACRONIX,
  GIGADEVICE,...}` unset, so `spi_nor_ids[]` contained only the terminating
  `{ }` entry.
- After `spi_claim_bus()` succeeded at 24 MHz, `spi_nor_read_id()` read the
  real JEDEC ID but found no matching entry, returned `-EMEDIUMTYPE`
  (`dev_dbg`, invisible on TTL); `spi_flash_std_probe()` failed;
  `uclass_get_device_by_of_offset(UCLASS_SPI_FLASH, node)` failed inside
  `spl_node_to_boot_device()`; `board_boot_order()` produced no valid entry and
  fell back to `spl_boot_device()` = `BOOT_DEVICE_MMC1`.

- `device/uboot/static/nsy-g68-plus-rk3568_defconfig`: add
  `CONFIG_SPI_FLASH_WINBOND=y`.
- `build-candidate.sh`: require `SPI_FLASH_WINBOND` in `symbols[]` and assert
  `CONFIG_SPI_FLASH_WINBOND=y` after `olddefconfig`.
- `scripts/verify-uboot.sh`: guard both the defconfig and build script so the
  Winbond ID table cannot silently disappear again.

Expected evidence after v6: no SFC/SPI error lines, and `Trying to boot from
SPI` + `SPI-BOOT scan ...`. Hardware validation pending.

## round4 (2026-12-21) — SF_DEFAULT_SPEED 1MHz overrides DT 24MHz

Real board after v6: `Trying to boot from SPI` now appears (all prior fixes
worked), but SPL dies with `set_freq=1000000Hz fail ... Cannot set speed
(err=-2)` / `SPI probe failed` / `failed to boot from all boot devices`. All
media failed because SPL never loaded any proper and there is no fallback.

Root cause: `spl_spi_load_image()` calls `spi_flash_probe(bus, cs,
CONFIG_SF_DEFAULT_SPEED, CONFIG_SF_DEFAULT_MODE)`. In the DM path,
`_spi_get_bus_and_cs()` finally applies that `speed` over the DT-derived
`spi-max-frequency` (`spi_set_speed_mode(bus, speed, mode)`), so the compiled
default `CONFIG_SF_DEFAULT_SPEED=1000000` (1MHz) wins. 1MHz is below RK3568
`sclk_sfc`'s 24MHz floor, `clk_set_rate()` returns -ENOENT (-2), SFC probe
fails. The earlier 20/24MHz errors were printed by the OLD proper on eMMC;
this 1MHz is printed by SPL itself on the real SPI path.

Fix: pin `CONFIG_SF_DEFAULT_SPEED=24000000` in defconfig and build-candidate,
and assert it in `verify-uboot.sh`. Expected TTL afterwards: no `set_freq`
error, `Trying to boot from SPI`, then `SPI-BOOT scan ...`.
