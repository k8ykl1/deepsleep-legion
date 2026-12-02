# deepsleep-legion

Sleep architecture, runtime power-mode management, configuration, and telemetry scripts for low-drain sleep, zero-drain overnight standby, and multi-mode battery tuning on a **Lenovo LOQ 15IRX9 (`83DV`)** running **Artix Linux (`runit` + `elogind`)**.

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
2. **dGPU S0ix unsupported and boot-time RTD3 regression**:
   - Upstream PCIe root port `0000:00:01.0` (`PEG010`) exposes `power_resources_D0` and `power_resources_D3hot` (`LNXPOWER:00`), while `S0ix Power Management: Platform Support: Not Supported` (`Status: Disabled`).
   - At boot, `/proc/driver/nvidia/gpus/*/power` reports `Runtime D3 status: Not supported` due to a Linux 7.3+ kernel-thread initialization regression (fixed at runtime via `nvidia-rtd3-rebind` below, which enables `D3cold`).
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

## Runtime Power Modes & Battery Optimizations

In addition to `S3`/`S4` sleep, runtime power management uses **TLP 1.10.2** (`PRF`/`BAL`/`SAV`) paired with [configs/usr/local/sbin/loq-power-switch](configs/usr/local/sbin/loq-power-switch) and [configs/usr/local/sbin/nvidia-rtd3-rebind](configs/usr/local/sbin/nvidia-rtd3-rebind) so non-TLP hardware settings mutate together across all three modes.

### Runtime Issues Identified and Fixed

#### 1. Linux 7.3+ NVIDIA RTD3 Regression (`0000:01:00.0` + `0000:00:01.0`)
- **Symptom**: On `7.3.4-1-cachyos-gcc` + `nvidia-open 620.73.04`, boot-time module probe leaves `Runtime D3 status: Not supported` and locks `0000:01:00.0` in `D0` (`Video Memory: Active`). Testing `NVreg_DynamicPowerManagement=0x03` reported `Disabled by default`; `0x02` is required.
- **Root cause**: Starting in Linux 7.3, `kthreadd` runs in an empty `nullfs` root, so driver probe in kernel-thread context cannot read `/sys/bus/pci/devices/0000:01:00.0/config`. Additionally, leaving `nvidia_drm` loaded allows Wayland/Chromium DRM probing of `/dev/dri/card0` to wake the dGPU back to `D0`.
- **Fix** ([configs/usr/local/sbin/nvidia-rtd3-rebind](configs/usr/local/sbin/nvidia-rtd3-rebind), [configs/etc/rc.local](configs/etc/rc.local)):
  - Unbinds and rebinds `0000:01:00.0` synchronously from userspace at boot, switching RTD3 to `Enabled (fine-grained)` and allowing both `0000:01:00.0` and `0000:00:01.0` to enter **`D3cold`** (`Video Memory: Off`).
  - `loq-power-switch` unloads `nvidia_drm` + `nvidia_modeset` in `power-saver` mode (when unused) so `0000:01:00.0` stays in `D3cold`, and reloads `nvidia_drm` in `balanced` / `performance` modes.

#### 2. PCIe ASPM L1.2 Substates and Idle `r8169`
- **Symptom**: `PCIE_ASPM_ON_SAV="powersave"` left `L1SubCtl1` disabled (`PCI-PM_L1.2- ASPM_L1.2-`) on `01:00.0`, `06:00.0` (SK hynix BC901 NVMe), and `07:00.0` (`r8169`).
- **Fix**: Enabled `powersupersave` in [configs/etc/tlp.d/99-custom.conf](configs/etc/tlp.d/99-custom.conf) (enables `PCI-PM_L1.2+` and `ASPM_L1.2+` on `06:00.0`) and unbound idle `0000:07:00.0` (`r8169`) in `power-saver`.

#### 3. Touchpad I2C/DMA Interrupt Storm (`idma64.0` / `FTCS0038:00`)
- **Symptom**: Even hands-off, `idma64.0, i2c_designware.0` (`IRQ 27`) + `FTCS0038:00` (`IRQ 150`, `intel-gpio 455`) fired **~924–2,973 IRQ/s**, keeping CPU `Busy%` elevated and `Pkg%pc2`/`Pkg%pc3` near `0%`. Reloading `i2c_hid_acpi` did not clear the storm.
- **Measured impact of unloading `i2c_hid_acpi`**: `idma64.0` dropped to **0/s**, 5-second total interrupts fell **50,146 -> 9,210 (-82%)**, `Busy%` fell **10.25% -> 1.64%**, `Pkg%pc2` rose **0% -> 44.17%**, and `Pkg%pc3` rose **0% -> 16.70%**.
- **Fix**: `loq-power-switch` unloads `i2c_hid_acpi` in `power-saver` (assuming external mouse / keyboard workflow) and reloads it in `balanced` / `performance`.

#### 4. RAPL Caps, Backlight, USB PM, Services, and Refresh Rate
- **RAPL tuning**: Uncapped `intel-rapl:0` (`95 W / 162 W`) allowed high spikes, while `PL1=6 W` throttled cores (`PKG_% ~97.7%`) to `400 MHz` because uncore/package overhead took ~5.5–8.4 W, making Electron apps (`helium`, `signal`) lag. `power-saver` sets `PL1=15 W / PL2=28 W` for smooth UI responsiveness.
- **Backlight & `i915`**: Display backlight uses `nvidia_wmi_ec_backlight` (`max_brightness=800`; `intel_backlight` and eDP PSR are absent). `power-saver` saves brightness `> 200` to `/run/loq-prev-brightness` and dims to `180`; `balanced`/`performance` restore the saved value (default `320`).
- **TLP + USB + Services + Refresh Rate**: `RUNTIME_PM_DRIVER_DENYLIST=""` and `USB_EXCLUDE_AUDIO=0` allow `nvidia`, `xhci_hcd`, and Jabra (`0b0e:0300`) runtime PM; `ananicy-cpp` and `ssh-reverse-tunnel` are stopped (`sv down`) in `power-saver`; [configs/etc/udev/rules.d/95-power-refresh-rate.rules](configs/etc/udev/rules.d/95-power-refresh-rate.rules) + [configs/home/.local/bin/refresh-rate](configs/home/.local/bin/refresh-rate) switch `eDP-1` between `60 Hz` (BAT) and `144 Hz` (AC).
- **Remaining `PC6`/`PC8` blocker**: With USB audio (`0b0e:0300`) or a 2.4G dongle (`1ea7:0066`) active, `PMC0:XHCI` reports `State: On` with `LTR 153.6–317.4 us`, preventing `Pkg%pc6`/`Pkg%pc8` entry, and `linux-cachyos-gcc` (`1000 Hz`) generates ~`2,085/s` `LOC` timer interrupts under active Electron load.

### Three-Mode Matrix (`loq-power-switch` + `tlp`)

`ACAD` udev events ([configs/etc/udev/rules.d/99-loq-power-switch.rules](configs/etc/udev/rules.d/99-loq-power-switch.rules)) run `loq-power-switch auto`, mapping battery (`0`) to `power-saver` and AC (`1`) to `balanced`.

| Subsystem | `power-saver` (`SAV`, BAT auto) | `balanced` (`BAL`, AC auto) | `performance` (`PRF`, manual) |
| --- | --- | --- | --- |
| TLP / ACPI `platform_profile` | `SAV` / `low-power` | `BAL` / `balanced` | `PRF` / `performance` |
| CPU Governor / EPP | `powersave` / `power` | `powersave` / `balance_performance` | `performance` / `performance` |
| `CPU_MAX_PERF` / Boost / HWP Dyn | `50%` / off / off | `100%` / on / on | `100%` / on / on |
| RAPL `PL1` / `PL2` (`msr` + `mmio`) | `15 W` / `28 W` | `45 W` / `90 W` | `95 W` / `162 W` |
| PCIe ASPM | `powersupersave` | `powersupersave` | `default` |
| `nvidia_drm` + `01:00.0` PM | unloaded / `auto` (`D3cold`) | loaded / `auto` | loaded / `auto` |
| Touchpad (`i2c_hid_acpi`) | unloaded | loaded | loaded |
| Ethernet (`r8169` `07:00.0`) | unbound | bound | bound |
| `ananicy-cpp` + `ssh-reverse-tunnel` | `sv down` | `sv up` | `sv up` |
| USB PM (`0b0e:0300` / `048d:*`) | `auto` / `auto` | `on` / `auto` | `on` / `on` |
| Backlight (`nvidia_wmi_ec_backlight`) | save & dim to `180` | restore (default `320`) | restore (default `320`) |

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
│   │   ├── rc.local
│   │   ├── tlp.d/99-custom.conf
│   │   └── udev/rules.d/
│   │       ├── 90-sleep-wakeups.rules
│   │       ├── 95-power-refresh-rate.rules
│   │       └── 99-loq-power-switch.rules
│   ├── home/
│   │   ├── .config/emptty
│   │   └── .local/bin/refresh-rate
│   └── usr/local/
│       ├── bin/refresh-rate-udev
│       └── sbin/
│           ├── loq-power-switch
│           └── nvidia-rtd3-rebind
└── scripts/
    ├── apply_deepsleep.sh
    ├── measure_sleep_watts.sh
    └── power-audit.sh
```

---

## Usage

### Sleep Setup

Apply the sleep setup (requires root; targets Btrfs root with `systemd-boot` and `mkinitcpio`):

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

### Runtime Power Mode Switching & Telemetry

Install runtime power configs/scripts (if not already present on `/`):

```sh
sudo install -m 644 configs/etc/tlp.d/99-custom.conf /etc/tlp.d/99-custom.conf
sudo install -m 644 configs/etc/udev/rules.d/99-loq-power-switch.rules /etc/udev/rules.d/99-loq-power-switch.rules
sudo install -m 755 configs/usr/local/sbin/nvidia-rtd3-rebind /usr/local/sbin/nvidia-rtd3-rebind
sudo install -m 755 configs/usr/local/sbin/loq-power-switch /usr/local/sbin/loq-power-switch
sudo install -m 755 configs/etc/rc.local /etc/rc.local
sudo udevadm control --reload-rules
```

Switch modes manually (or let `ACAD` udev auto-switch `power-saver` / `balanced`):

```sh
sudo loq-power-switch power-saver   # low-power mode
sudo loq-power-switch balanced      # balanced mode
sudo loq-power-switch performance   # max performance mode
sudo loq-power-switch auto          # match current AC/BAT state
```

Capture a single-pass power/C-state/IRQ telemetry log on battery (`power-audit.sh` requires `turbostat` and `nvme-cli`; note `turbostat` on this CPU does not support `Pkg%pc10` and backlight is under `nvidia_wmi_ec_backlight`):

```sh
sudo ./scripts/power-audit.sh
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
- Runtime `nvidia-rtd3-rebind` (`0x02`) + unloading `nvidia_drm`: `Runtime D3 status: Enabled (fine-grained)`, both `0000:01:00.0` and `0000:00:01.0` enter `D3cold` (`Video Memory: Off`).
- Runtime `powersupersave`: `0000:06:00.0` (`nvme0`) enabled `PCI-PM_L1.2+` and `ASPM_L1.2+`.
- Runtime `i2c_hid_acpi` unload: `idma64.0` dropped from `~924–2,973/s` to `0/s`; 5s `turbostat` IRQs fell `50,146 -> 9,210`, `Pkg%pc2` rose `0% -> 44.17%`, and `Pkg%pc3` rose `0% -> 16.70%`.
- `tlp-stat -c` parsed all three modes (`PRF`, `BAL`, `SAV`) in `99-custom.conf`, and `loq-power-switch` `power-saver` state verified live (`low-power`, `powersupersave`, `RAPL=15W/28W`, `EPP=power`, `no_turbo=1`, `max_perf_pct=50`, `i2c_hid_acpi` & `nvidia_drm` unloaded, `r8169` unbound, `ananicy-cpp` & `ssh-reverse-tunnel` down).

### Pending Manual Verification
- 1-hour `measure_sleep_watts.sh` run on battery for steady-state S3 wattage.
- `loginctl hibernate` resume test from `/swap/swapfile`.
- Full 2-hour `suspend-then-hibernate` transition test.
- Live transition checks for `loq-power-switch balanced` and `loq-power-switch performance`, plus AC/BAT udev plug/unplug cycling.
