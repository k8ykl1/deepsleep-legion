# deepsleep-legion

Sleep architecture analysis, configuration, and automation scripts for achieving low-drain sleep and zero-drain overnight standby on a **Lenovo LOQ 15IRX9 (`83DV`)** running **Artix Linux (`runit` + `elogind`)**.

---

## Hardware and OS Baseline

| Component | Specification |
| --- | --- |
| Laptop | Lenovo LOQ 15IRX9 (`83DV`), BIOS `NECN50WW` (01/16/2026), UEFI 2.80 |
| CPU / Chipset | Intel Core i7-13650HX (20 threads, Raptor Lake-HX), HM770 PCH (`00:1f.0`) |
| Memory | 23 GiB reported (`24 GB` slotted DDR5), `/dev/zram0` (5.8 GiB) |
| Battery | `BAT1` (`SMP L23M4PK4`), 60.00 Wh design / 56.56 Wh full, 15.44 V min |
| iGPU | `00:02.0` (`8086:a78b`) Intel Raptor Lake-S UHD Graphics (`i915`, `card1`, `eDP-1`) |
| dGPU | `01:00.0` (`10de:28e0`) NVIDIA AD107M GeForce RTX 4060 Max-Q / Mobile (`nvidia-open-dkms 620.73.04`, `card0`) + `01:00.1` (`10de:22be`) HDA Audio behind `00:01.0` (`PEG010`) |
| NVMe | `06:00.0` (`1c5c:1d59`) SK hynix BC901 NVMe, Btrfs (`UUID=f6647ea5-5f7d-492e-a5ba-c2a7164c6275`) |
| Network | `00:14.3` (`8086:7a70`) Intel CNVi Wi-Fi (`iwlwifi`), `07:00.0` (`10ec:8168`) Realtek RTL8111/8168 (`r8169` behind `00:1c.0` `RP07`) |
| OS / Init / Session | Artix Linux, kernel `7.3.4-1-cachyos-gcc`, `runit`, `elogind 257.16-1`, `emptty`, `river 0.3.18` (`libwlroots-0.20.so`), `systemd-boot 262-1-arch`, `mkinitcpio 42.2-1`, `tlp 1.10.2-1` |
| Secure Boot / Lockdown | Disabled / `[none]` |

---

## Why ACPI S3 (`deep`) + `suspend-then-hibernate` Is Used Instead of `s2idle`

Background silicon and firmware constraints (detailed in [deepsleepanalysis.md](deepsleepanalysis.md)) dictate the sleep strategy on this hardware:

1. **ACPI S3 is exposed and supported**: `/sys/power/mem_sleep` reports `s2idle [deep]`, and `dmesg` logs `ACPI: PM: (supports S0 S3 S4 S5)`.
2. **dGPU lacks ACPI D3cold (`_PR3`) and S0ix support**:
   - Upstream PCIe root port `0000:00:01.0` (`PEG010`) exposes `power_resources_D0` and `power_resources_D3hot` (`LNXPOWER:00`), with no `power_resources_D3cold`.
   - `/proc/driver/nvidia/gpus/*/power` reports `Runtime D3 status: Not supported` and `S0ix Power Management: Platform Support: Not Supported` (`Status: Disabled`).
3. **DDR5 / HX floor**: Slotted DDR5 self-refresh and Raptor Lake-HX + HM770 power rails impose a higher suspend-to-RAM floor than soldered-LPDDR5X ultrabooks.
4. **Secure Boot is disabled (`lockdown: [none]`)**: Kernel lockdown does not block hibernation (`S4`).

Using **ACPI S3 (`deep`)** for short breaks (`2h`) followed by automatic transition to **hibernation (`S4`)** provides fast resume during the day and ~0.00 W overnight battery drain.

---

## Issues Identified and Fixed

### 1. `emptty` Skipping User Session Exports and `WLR_DRM_DEVICES` Colon Parsing
- **Symptom**: `river` opened `/dev/nvidia0`, `/dev/nvidiactl`, `/dev/nvidia-modeset`, `/dev/dri/card0`, and `/dev/dri/renderD129` on startup, and `/proc/$(pidof river)/environ` lacked `__EGL_VENDOR_LIBRARY_FILENAMES`, `MESA_VK_DEVICE_SELECT`, and `WLR_DRM_DEVICES`.
- **Root causes**:
  1. `~/.config/emptty` contained `Exec=/usr/bin/river`, causing `emptty` to treat it as a declarative config rather than execute it as a shell script (skipping all `export` lines and `dbus-run-session`).
  2. `WLR_DRM_DEVICES` splits on `:`, so a `by-path` string containing PCI colons (`pci-0000:00:02.0-card`) breaks into invalid path segments.
- **Fix** ([configs/home/.config/emptty](configs/home/.config/emptty)):
  - Commented out `Exec=/usr/bin/river` in the executable (`0755`) `#!/bin/sh` `~/.config/emptty` file.
  - Added a loop resolving `/sys/class/drm/card[0-9]*` for PCI slot `0000:00:02.0` to its colon-free `/dev/dri/cardN` node (`export WLR_DRM_DEVICES=/dev/dri/card1`).
  - Note: If an external monitor wired directly to the RTX 4060 (`card0`) is required, append `:<dgpu-card-node>` to `WLR_DRM_DEVICES`.

### 2. Missing NVIDIA Pre-Suspend Hook Under `runit` + `elogind`
- **Symptom**: On Artix (`runit`), systemd units (`nvidia-suspend.service`, `nvidia-hibernate.service`, `nvidia-resume.service`) do not exist. The packaged `/usr/lib/elogind/system-sleep/nvidia` script performs no `pre` action for standard `suspend`/`hibernate` and omits `RestoreVT` on `post:suspend-then-hibernate`. Additionally, `NVreg_PreserveVideoMemoryAllocations` defaulted to `2`.
- **Fix**:
  - [configs/etc/modprobe.d/nvidia-pm.conf](configs/etc/modprobe.d/nvidia-pm.conf): Set `NVreg_DynamicPowerManagement=0x02 NVreg_PreserveVideoMemoryAllocations=1` and `nvidia-drm modeset=1`.
  - [configs/etc/elogind/system-sleep/10-nvidia-pre-suspend](configs/etc/elogind/system-sleep/10-nvidia-pre-suspend): Calls `/usr/bin/nvidia-sleep.sh` on `pre` for `suspend`, `hybrid-sleep`, `hibernate`, and the initial suspend of `suspend-then-hibernate`.
  - [configs/etc/elogind/system-sleep/99-nvidia-vt-restore](configs/etc/elogind/system-sleep/99-nvidia-vt-restore): Restores the saved VT from `/var/run/nvidia-sleep/Xorg.vt_number` on `post:suspend-then-hibernate` if present.
  - Note: `nvidia-open 620.73.04` exposes `/proc/driver/nvidia/suspend_depth` (`default modeset uvm`) rather than `/proc/driver/nvidia/suspend`, so `/usr/bin/nvidia-sleep.sh` exits `0` when `/proc/driver/nvidia/suspend` is absent while `PreserveVideoMemoryAllocations=1` remains active in `/proc/driver/nvidia/params`.

### 3. Spurious Wakeup Sources
- **Symptom**: Internal ITE USB HID/RGB controllers (`1-7` `048d:c993`, `1-8` `048d:c996`) had `power/wakeup=enabled`, and Realtek Ethernet root port `RP07` (`0000:00:1c.0`) had ACPI wakeup `*enabled`.
- **Fix** ([configs/etc/udev/rules.d/90-sleep-wakeups.rules](configs/etc/udev/rules.d/90-sleep-wakeups.rules)): Disabled `power/wakeup` on `048d:c993`, `048d:c996`, `0000:00:1c.0` (`RP07`), and `0000:07:00.0` (`r8169`). Note that `0000:07:00.0/power/wakeup` resets to `enabled` on `r8169` driver bind, while upstream `RP07` (`0000:00:1c.0`) stays `*disabled` in `/proc/acpi/wakeup`.

### 4. Hibernation Swapfile on Btrfs and `elogind` `suspend-then-hibernate`
- **Setup** (automated by [scripts/apply_deepsleep.sh](scripts/apply_deepsleep.sh)):
  - Created Btrfs subvolume `@swap` on `/dev/nvme0n1p2`, mounted at `/swap`, and created a 26.00 GiB swapfile via `btrfs filesystem mkswapfile --size 26g /swap/swapfile` (`resume_offset=23109385`).
  - Added `/swap` and `/swap/swapfile` (`pri=10`, lower than `/dev/zram0` at `pri=32767`) to `/etc/fstab`.
  - Added the `resume` hook after `filesystems` in `/etc/mkinitcpio.conf` and rebuilt all initramfs presets (`mkinitcpio -P`).
  - Appended `resume=UUID=f6647ea5-5f7d-492e-a5ba-c2a7164c6275 resume_offset=23109385` to both entries in `/boot/loader/entries/*.conf` (`vmlinuz-linux-cachyos-gcc` and `vmlinuz-linux-lts`).
  - [configs/etc/elogind/logind.conf.d/20-sleep.conf](configs/etc/elogind/logind.conf.d/20-sleep.conf): `HandleLidSwitch=suspend-then-hibernate`, `HandleLidSwitchExternalPower=suspend`.
  - [configs/etc/elogind/sleep.conf.d/20-sleep.conf](configs/etc/elogind/sleep.conf.d/20-sleep.conf): `AllowSuspendThenHibernate=yes`, `SuspendMode=deep`, `HibernateMode=platform shutdown`, `HibernateDelaySec=2h`. (`elogind 257.16` does not implement systemd's `HibernateOnACPower=`; AC lid behavior is handled by `HandleLidSwitchExternalPower=suspend`.)

---

## Repository Contents

```text
.
├── README.md
├── deepsleepanalysis.md
├── configs/
│   ├── etc/
│   │   ├── elogind/
│   │   │   ├── logind.conf.d/20-sleep.conf
│   │   │   ├── sleep.conf.d/20-sleep.conf
│   │   │   └── system-sleep/
│   │   │       ├── 10-nvidia-pre-suspend
│   │   │       └── 99-nvidia-vt-restore
│   │   ├── modprobe.d/nvidia-pm.conf
│   │   └── udev/rules.d/90-sleep-wakeups.rules
│   └── home/
│       └── .config/emptty
└── scripts/
    ├── apply_deepsleep.sh
    └── measure_sleep_watts.sh
```

---

## Usage

Apply the system-wide setup (requires root; targets Btrfs root with `systemd-boot` and `mkinitcpio`):

```sh
sudo ./scripts/apply_deepsleep.sh
cp configs/home/.config/emptty ~/.config/emptty
chmod +x ~/.config/emptty
```

Reboot after applying so `NVreg_PreserveVideoMemoryAllocations=1`, `resume=`/`resume_offset=`, `elogind` sleep drop-ins, and `emptty` exports take effect.

Manual sleep commands:

```sh
loginctl suspend
loginctl hibernate
loginctl suspend-then-hibernate
```

Measure average S3 battery draw over a 1-hour timed suspend (unplug AC power and unnecessary USB peripherals first):

```sh
sudo ./scripts/measure_sleep_watts.sh 3600
```

---

## Verification Status

### Verified
- `river` session environment exports `WLR_DRM_DEVICES=/dev/dri/card1`, `__EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/50_mesa.json`, and `MESA_VK_DEVICE_SELECT=8086:a78b!`; `fuser -v /dev/nvidia*` returns no processes.
- `/proc/cmdline` includes `resume=UUID=f6647ea5-5f7d-492e-a5ba-c2a7164c6275 resume_offset=23109385` (`dmesg` confirms `PM: Image not found (code -22)`).
- `swapon --show` reports `/dev/zram0` (`5.8G`, `pri=32767`) and `/swap/swapfile` (`26G`, `pri=10`).
- `/proc/driver/nvidia/params` reports `PreserveVideoMemoryAllocations: 1` and `DynamicPowerManagement: 2`.
- `/sys/power/mem_sleep` is `s2idle [deep]`.
- `1-7`, `1-8`, and `0000:00:1c.0` report `power/wakeup` = `disabled`; `RP07` in `/proc/acpi/wakeup` is `*disabled`.
- Timed 30-second S3 test (`rtcwake -m mem -s 30` on battery): entered `PM: suspend entry (deep)` -> `S3`, woke cleanly in `34s` (`suspend_success=1`), `BAT1/energy_now` moved from `37.84 Wh` to `37.82 Wh` (too short for steady-state wattage due to `0.01 Wh` resolution and suspend/wake overhead).

### Pending Manual Verification
- 1-hour `measure_sleep_watts.sh` run on battery for steady-state S3 wattage.
- `loginctl hibernate` resume test from `/swap/swapfile`.
- Full 2-hour `suspend-then-hibernate` transition test.
