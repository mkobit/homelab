# Hardware procurement worksheet

Status: **Finalized pre-procurement (target purchase: post-Christmas 2026)**

This worksheet locks the primary and backup hardware picks for a single headless AM4 homelab NAS.
The build prioritizes security, durability (`BR-01`–`BR-07`), `<=25 dBA` closet idle acoustics, and low idle power.

## Fixed constraints

- **Owned RAM ($0)**: Corsair Vengeance RGB PRO 32GB (2x16GB) DDR4-3600 CL18 (`CMW32GX4M2D3600C18`), non-ECC, **51mm DIMM height**.
  Lock RAM speed to `JEDEC DDR4-3200` in UEFI to reduce SoC idle draw.
  Disable RAM LEDs from Linux with `OpenRGB` over `i2c-dev` and `i2c-piix4`, because UEFI controls only toggle board headers.
- **Compute**: AMD Socket AM4 monolithic Cezanne APU with integrated Radeon Vega graphics (`/dev/dri/renderD128` VA-API).
  Disable AV1 hardware decode on Vega.
  Accept non-ECC operation because non-PRO Cezanne APUs disable ECC in silicon.
- **Environment**: Target `<=25 dBA` at `1 m` at idle and `<=30 dBA` during active HDD seeks in a headless closet.
  Budget `20W–30W` wall draw with HDDs spun down and `30W–40W` with two 3.5-inch HDDs active, measured ahead of the UPS.
- **Storage**: Use one 1TB TLC NVMe SSD for NixOS (`disko`), containers, and Immich PostgreSQL.
  Use strictly CMR 3.5-inch SATA HDDs in a ZFS pool created manually by the human operator (`zpool create`).
  Never use SMR drives, and never set `copies=2` on a ZFS mirror.
  Commit to a 2-drive ZFS mirror if selecting the 2-bay case, or select the 8-bay case for multi-drive expansion.
- **Power protection**: Use a pure sine wave USB UPS with `nut` (`usbhid-ups`) support for clean shutdown (`BR-04`).

## Component matrix and estimated costs (late-2026 USD)

The table below lists one primary pick and one backup pick for each hardware slot with verified clearances and late-2026 USD estimates.

| Slot | Primary pick | Backup pick | Hard constraints and clearances | Est. used / new (USD) |
| :--- | :--- | :--- | :--- | :--- |
| RAM (owned) | Corsair Vengeance RGB PRO 32GB (2x16GB) (`CMW32GX4M2D3600C18`) | None needed | `51mm` height, non-ECC; seat in slots `A2` and `B2` at `JEDEC DDR4-3200` | `$0` (already owned) |
| CPU | AMD Ryzen 5 5500GT | AMD Ryzen 5 5600G | Monolithic Cezanne, Vega 7 iGPU, PCIe 3.0, `65W` TDP; buy whichever costs less (`5500GT` needs 2024+ UEFI) | `$75–$105` / `$110–$140` |
| Motherboard | MSI B550M PRO-VDH (or `PRO-VDH WIFI` with Wi-Fi disabled) | ASRock B550M Pro4 | mATX, `RTL8111H/HN` 1GbE (`r8169`), ASPM in UEFI; MSI adds `Flash BIOS Button` and 4x unshared SATA; ASRock has 6x SATA (`M2_2` disables `SATA3_5` and `SATA3_6`) and no flashback | `$65–$85` / `$95–$120` |
| CPU cooler | Thermalright Assassin X 120 Refined SE | Noctua NH-U12S redux (or Thermalright Royal Knight 120) | Primary is `148mm` tall (`12.6–17.2 dBA` at 40–50% PWM) and clears `51mm` RAM in `A2`/`B2` (or via rear pull); Noctua `158mm` (`0mm` overhang) leaves only `2mm` in `Node 804` | `$15–$20` / `$18–$25` (backup `$25–$55`) |
| Case | Fractal Design Pop Mini Silent | Fractal Design Node 804 | Primary: `170mm` cooler, `150mm` max PSU, 2x damped 3.5-inch bays, 3x 3-pin DC fans; Node 804: `160mm` cooler, `260mm` PSU, 8–10x bays, open airflow | `$55–$85` / `$85–$105` (backup `$120–$140`) |
| PSU | Corsair RM650 (2023) (`CP-9020280-NA`, or `RM650e`) | be quiet! Pure Power 12 M 550W (`BN341`, `Node 804` only) | Primary is `140mm` deep (fits `Pop Mini Silent` `150mm` limit), Zero-RPM, 7x SATA; `Pure Power 12 M` is `160mm` (breaks `Pop Mini Silent` fit) and spins fan continuously | `$55–$75` / `$75–$105` |
| Boot and app SSD | SK hynix Gold P31 1TB (if stocked) | WD Blue SN580 1TB (`WDS100T3B0E`) | 1TB TLC NVMe; `Gold P31` offers DRAM, `750 TBW`, `50 mW` idle, and `5 mW` L1.2; `SN580` offers `600 TBW`, HMB, and `3.3 mW` sleep (both run PCIe 3.0 on Cezanne) | `$45–$65` / `$60–$100` |
| Data HDDs (x2) | 2x WD Red Plus 8TB (`WD80EFPX`, or `WD60EFPX` 6TB) | 2x Seagate IronWolf 12TB (`ST12000VN0008`) | Strictly CMR; `WD80EFPX` runs 5640 RPM (`24 dBA` idle, `29 dBA` seek, `3.1–3.4W` idle); `ST12000VN0008` runs 7200 RPM helium (`18 dBA` idle, `26–28 dBA` seek, `5.0W` idle) | `$130–$310` recertified / `$350–$499` per drive new (`WD60EFPX` `$270–$310` new) |
| USB UPS | CyberPower CP850PFCLCD (`850VA / 510W`) | APC Back-UPS BE600M1 (`600VA / 330W`) | Primary outputs pure sine wave (`0764:0501`, `usbhid-ups`, USB-A to USB-B cable included); APC outputs simulated sine wave (`051d:0002`, requires pull-plug APFC verification) | `$65–$100` used (+`$20–$35` battery) / `$150–$180` new (backup `$100–$130` new) |
| Test meter | P3 Kill A Watt P4400 | Calibrated local-readout smart plug | Verifies wall AC wattage across idle, active HDD, VA-API transcode, and ZFS scrub states | `$15–$20` / `$25–$30` |
| Hardware key (Phase 3) | YubiKey 5C NFC | Host-only + KeePassXC Day-1 baseline | Hardware PIV custody (`age-plugin-yubikey`); use a USB-A adapter or add `FD-A-USBC-001` (`~$12–$15`) if using `MSI B550M PRO-VDH` | N/A / `$58–$75` |

## Rejected parts and procurement caveats

Review these hardware incompatibilities, acoustic exclusions, and Linux quirks before ordering parts.

- **Dual-tower coolers (`Peerless Assassin 120 SE`, `Phantom Spirit 120 SE`)**: Do not buy these coolers.
  Their `42mm` stock RAM clearance forces raising the front fan to `~165mm` for `51mm` DIMMs, which exceeds `Node 804`'s `160mm` limit.
- **Noisy 7200 RPM air-filled HDDs (`WD101EFBX`, `WD100EFGX`, `WD120EFGX`, `ST8000VN004`)**: Do not buy these models.
  Air-filled 7200 RPM drives produce `28–34 dBA` at idle and `32–39 dBA` during seeks.
  WD replaced quiet helium `WD120EFBX` (`20 dBA` idle) with louder air-filled `WD120EFGX` (`34 dBA` idle).
- **Recertified HDD procurement risks**: Buy recertified drives from two separate vendors or manufacturing batches to reduce correlated mirror failure risk.
  Verify `SMART` power-on hours, warranty terms, and 3.3V `PWDIS` pin compatibility on enterprise pulls.
- **Discontinued and poor-ROI PSUs (`SF450`, `Focus GX-550`, `SF750`, `HDPLEX 250W GaN`)**: Skip `Corsair SF450 Platinum` and `Seasonic Focus GX-550`, which are discontinued.
  Skip `Corsair SF750 (2024)` (`$160–$185`) and `HDPLEX 250W GaN` (`$145` plus bracket and cable extensions).
  Their `~3–5W` idle savings (`~$5/yr`) never pay back the `+$70–$100` cost premium.
  Avoid `HDPLEX 250W GaN` inside enclosed PSU shrouds because it needs airflow and offers only one SATA ribbon.
  Never pair a `160mm` PSU (`Pure Power 12 M 550W`) with `Pop Mini Silent` (`150mm` PSU clearance).
- **Motherboard exclusions (`MSI A520M-A PRO`, `RTL8125B` 2.5GbE boards)**: Avoid `MSI A520M-A PRO` (`1x SYS_FAN1`, 2 DIMMs, 1x M.2, no Flashback).
  Use it only with a verified-UEFI `5600G`, `<=4` SATA drives, and a fan splitter.
  Avoid `RTL8125B` 2.5GbE boards because `r8169` disables ASPM by default on `RTL8125`, blocking deep C-states without `r8125` DKMS.
  If buying `MSI B550M PRO-VDH WIFI`, disable Wi-Fi and Bluetooth in UEFI to uphold `BR-01` and save `~1–2W`.
- **Discontinued cases and `Pop Mini Silent` quirks**: Avoid `Fractal Define Mini` and `Define 7 Mini` because both are discontinued or depleted.
  `Pop Mini Silent` includes three 3-pin DC `Aspect 12` fans (`18.3 dBA` max, `~7V` start floor) and no front USB-C.
  Add `FD-A-USBC-001` (`~$12–$15`) if you need front USB-C.
  Monitor HDD temperatures closely during sustained writes because the closed front restricts intake airflow.
- **UPS `nut` (`usbhid-ups`) caveats (`BR-04`)**: CyberPower firmware divides `offdelay` seconds by `60` and truncates down.
  Leaving `nut`'s default `offdelay = 20` causes an instant `0s` power cut on shutdown.
  Avoid `CyberPower EC650LCD` and `CP600LCDa` because they combine CyberPower HID quirks with simulated sine wave output.
  On `APC BE600M1`, plug the USB-A to USB-B data cable into the rear data port, not the top charging port.
  If using a simulated sine wave UPS, test Active PFC PSU transfer with a pull-plug drill.

## Phased procurement plan

Buy hardware in three phases so OS bring-up and burn-in complete before irreplaceable data moves onto the array.

1. **Phase 1 — Core build (`~$470–$625` new with primary picks; `~$325–$455` used)**: CPU, motherboard, cooler, case, PSU, SSD, and watt meter.
   This phase enables `memtest86+`, `turbostat`, `powertop`, `disko` on NVMe only, `OpenRGB`, Tailscale, and `SOPS` checks.
2. **Phase 2 — Mirror storage and UPS (`~$850–$1,020` new with 8TB `WD80EFPX`; `~$360–$500` recertified)**: `2x` CMR HDDs and USB UPS.
   Expect `~$950–$1,180` new (`~$660–$800` recertified drives) when pairing `2x` 12TB `ST12000VN0008` with `CP850PFCLCD`.
   This phase enables `badblocks`, human-gated `zpool create`, `nut` pull-plug testing, and `BR-07` backup checks.
3. **Phase 3 — Hardware key (`~$58–$75`, optional)**: `YubiKey 5C NFC` (`$58` direct from Yubico) for `age-plugin-yubikey` custody.
   `ADR 0002` keeps KeePassXC as the Day-1 baseline until Phase 3 completes.

## Provision the OS drive and HDD pool

Use disko for the OS NVMe. Keep `homelab.storage.dataPoolDevices` empty for the bare-metal NAS.
The optional disko definition for the HDD pool is active only when this list contains devices.
After the HDD burn-in checks, the human operator creates the data pool manually.
Then set `homelab.storage.dataPoolMountpoint` to the mount point of the pool. NixOS imports the pool at each boot only if this option is set.
After an OS reinstall with a different host ID, the import fails and sends an alert. Run `zpool import -f` one time.
Keep `copies=1` on the pool's root dataset and inherit it on its child datasets.
Use periodic `fstrim` for the mounted NVMe file systems and keep ZFS `autotrim` off for the HDD pool.

Keep the HDDs outside disko's disk configuration during an OS reinstall. Import an existing pool.
Do not run `zpool create`, disko's destructive modes, or a write-mode burn-in test on the disks of a populated pool.

## Verification gate checklist (before loading data)

Complete every check below in order before loading household photos, documents, or backups.

1. **UEFI and hardware bring-up gate**:
   - If `5500GT` fails to POST, flash `MSI.ROM` via `Flash BIOS Button` using an MBR FAT32 USB drive (`<=32GB`).
   - Seat RAM in slots `A2` and `B2` and lock speed to `JEDEC DDR4-3200`.
   - Enable `Global C-state Control`, `PCIe ASPM`, `PCI Express Native Control`, and `Low Current Idle` in UEFI.
   - If using `MSI B550M PRO-VDH WIFI`, disable Wi-Fi and Bluetooth in UEFI (`BR-01`).
   - Set `SYS_FAN` headers to `DC` mode when using `Pop Mini Silent` 3-pin fans.
   - Set `Restore AC Power Loss` to `Power Off` (or test AC-return behavior with the UPS).
   - Enable `OpenRGB` with `i2c-dev` and `i2c-piix4` (`openrgb --color 000000`) to disable RAM LEDs on boot.
2. **Memory gate (`memtest86+`)**:
   - Run `memtest86+` for at least 4 overnight passes (`~8–12h`) at `JEDEC DDR4-3200`.
   - Confirm zero errors before installing NixOS (`disko` on the OS NVMe only).
3. **Drive burn-in gate (`badblocks` + `SMART`)**:
   - Record baseline `smartctl -a` and `nvme smart-log` outputs using `/dev/disk/by-id/...` device paths.
   - Run one destructive pass `badblocks -wsv -b 4096 -p 1` (or 4-pass if time permits) on each bare HDD.
   - Run `smartctl -t long` on each HDD and an NVMe self-test after `badblocks` completes.
   - Confirm zero reallocated, pending, uncorrectable, or `UDMA_CRC_Error_Count` errors before human-gated `zpool create`.
4. **Power, ASPM, NIC, and VA-API gate**:
   - Confirm `LnkCtl: ASPM L1 Enabled` across chipset, NVMe, and NIC using `lspci -vvv`.
   - Check `PC6` package C-state residency and `PkgWatt` with `turbostat`.
   - Do not rely on `powertop` alone because it misses AMD Zen 3 package C-states.
   - Run `powertop --auto-tune` and verify zero NVMe APST timeout resets in `dmesg`.
   - Disable Realtek `EEE` (`ethtool --set-eee <iface> eee off`) and soak sustained `1GbE` traffic with zero `r8169` timeouts.
   - Verify `/dev/dri/renderD128` VA-API transcoding in Jellyfin with AV1 hardware decode disabled.
   - Measure wall draw ahead of the UPS (`<=30W` spun-down idle; `<=40W` active HDDs; record UPS draw separately).
5. **Acoustic and thermal scrub gate**:
   - Tune `CPU_FAN` PWM and `SYS_FAN` DC curves above the `7V` `Aspect 12` spin-up threshold.
   - Measure sound level at `1 m` (`<=25 dBA` at idle; `<=30 dBA` during active ZFS scrub).
   - Monitor `drivetemp` via `sensors` during a sustained ZFS scrub.
   - Confirm HDD temperatures stay `<=45°C` (`<=50°C` max) and NVMe stays `<=65°C`.
6. **UPS shutdown gate (`nut` + `BR-04`)**:
   - Set `offdelay = 120`, `ondelay = 0`, `pollonly = enabled`, and `pollinterval = 15` in `ups.conf`.
   - Add a `udev` rule setting `ATTR{power/control}="on"` so USB autosuspend and `powertop` never drop the UPS link.
   - Set Podman container stop timeouts shorter than `offdelay` and ensure clean `zpool export` before outlet cut.
   - Verify `upsc` stays online with zero `Data stale` errors over a multi-hour soak.
   - Disconnect the UPS wall cord and confirm `upsc` reports `OB`.
   - Confirm clean container stop, `zpool export`, and host halt before `offdelay` cuts power.
   - Test mid-shutdown AC power restoration to verify the host does not stall in a wedged state.
7. **Offsite backup and alerting gate (`BR-05`–`BR-07`)**:
   - Verify Backblaze B2 Object Lock (`Governance` mode) and an append-only B2 key (`no deleteFiles`) before loading data.
   - Test `smartd`, ZFS scrub, `nut`, and `systemd` `OnFailure=` alert delivery.
   - Complete one `BR-07` partial restore drill (`~100 MB` file sample plus `pg_dump -Fc` verification) on a test dataset.
