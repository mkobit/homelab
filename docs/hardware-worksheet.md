# Hardware procurement worksheet

Status: **Pre-procurement (target purchase: post-Christmas 2026)**

## Fixed constraints

- **Owned RAM ($0)**: Corsair Vengeance RGB PRO 32GB (2x16GB) DDR4-3600 CL18 (`CMW32GX4M2D3600C18`), non-ECC, **51mm DIMM height**.
  - Run at conservative JEDEC speed (e.g. 3200 MT/s) if lower `VSOC` reduces idle draw.
  - Disable RGB LEDs in UEFI/Linux.
- **Compute**: AMD Socket AM4 monolithic APU with integrated Radeon Vega graphics (`/dev/dri/renderD128` VA-API).
- **Environment**: Headless closet, target `<25 dB` and low idle power (`20W–30W` server target; `30W–40W` realistic wall budget when 3.5-inch HDDs are active).
- **Storage**: 1x TLC NVMe SSD (OS, container state, Immich DB) + **CMR-only** SATA HDDs in a ZFS pool (2-drive mirror or multi-drive mirror/RAIDZ1 depending on post-Christmas pricing; no SMR drives).
- **Power protection**: Compact USB UPS with `nut` (`usbhid-ups`) support for clean shutdown on power loss (`BR-04`).

## Component matrix and estimated costs (late-2026 USD)

| Slot | Hard constraints | Candidate parts | Est. used / new | Notes |
| :--- | :--- | :--- | :--- | :--- |
| RAM (owned) | 32GB DDR4-3600, 51mm height, non-ECC | Corsair Vengeance RGB PRO | $0 | Already owned |
| CPU | AM4 monolithic APU, Vega iGPU, low idle | Ryzen 5 5500GT or 5600G | $75–$105 / $110–$150 | Avoid chiplet CPUs (3600/5600X) |
| Motherboard | mATX A520/B550, >=2 SATA, >=1 M.2 NVMe, Linux NIC | MSI A520M-A PRO, ASRock B550M Pro4, MSI B550M PRO-VDH | $50–$80 / $75–$115 | Avoid X570 (chipset fan + idle draw) |
| CPU cooler | `<25 dB` PWM, clears 51mm RAM | Offset single-tower 120mm (Noctua NH-U12S, Scythe/Thermalright offset) | $25–$40 / $35–$75 | Confirm raised fan fits case height |
| Case | `>=155mm` cooler clearance, damped 2x 3.5-inch bays | Fractal Define Mini / Node 804 / Pop Mini Silent | $50–$85 / $85–$130 | Avoid `<140mm` SFF unless clearance verified |
| PSU | High 20–40W efficiency, quiet/zero-RPM | HDPLEX 250W GaN, Corsair SF450/SF750 Plat, or 450–550W Gold | $50–$85 / $85–$145 | Avoid 750W+ budget ATX units |
| Boot/app SSD | 500GB–1TB TLC NVMe, high TBW, low idle | SK hynix Gold P31, WD Blue SN580, Samsung 990 Evo | $40–$65 / $55–$95 | Avoid QLC for Immich DB writes |
| Data HDDs (x2) | **Strictly CMR**, ZFS mirror, `<25 dB` | 2x WD Red Plus (5400-class) or IronWolf 8–12TB | $140–$220 recert / $280–$450 ea | 5400-class runs quieter than 7200 RPM |
| USB UPS | Compact, `nut` `usbhid-ups` Linux support | APC BE600M1, CyberPower EC650LCD, CyberPower CP600LCDa | $45–$70 / $90–$130 | Replace battery if bought used |
| Test meter | Wall AC wattage verification | Kill A Watt or calibrated smart plug | $15–$30 | Optional if already owned |

## Phased procurement plan

1. **Phase 1 — Core build (~$295–$460 new; less used)**: CPU, motherboard, cooler, case, PSU, and 1TB TLC NVMe. Enables `memtest86+`, `powertop`, Tailscale, and SOPS/OS bring-up before HDDs arrive.
2. **Phase 2 — Mirror storage and UPS (~$650–$1,030 new)**: 2x CMR HDDs + USB UPS. Enables `badblocks`, ZFS mirror creation, and `nut` pull-plug testing.
3. **Phase 3 — Hardware key (~$55–$75, optional)**: YubiKey 5C NFC for `age-plugin-yubikey` operator custody.

## Verification gate checklist (before loading data)

1. **Memory gate (`memtest86+`)**: >=4 clean overnight passes (~8–12h) at final RAM speed.
2. **Drive gate (`badblocks` + `SMART`)**: Baseline `smartctl -a`, full `badblocks -wsv -b 4096` on each bare CMR HDD, followed by `smartctl -t long` with zero reallocated/pending/uncorrectable sectors.
3. **Power and ASPM gate**: Enable Global C-States and PCIe ASPM in BIOS; verify `LnkCtl: ASPM L1 Enabled` (`lspci -vvv`), package C-states (`powertop`), and wall wattage across idle (spun down), active, VA-API transcode, and ZFS scrub.
4. **Acoustic gate (`<25 dB`)**: Tune PWM fan curves and verify quiet operation at 1 meter.
5. **UPS gate (`nut`)**: Unplug UPS wall cord, verify `upsc` reports `OB`, and confirm clean ZFS export and host shutdown.
