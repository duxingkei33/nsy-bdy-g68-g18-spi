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
