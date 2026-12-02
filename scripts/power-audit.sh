#!/usr/bin/env bash
set -u
OUT="/tmp/loq-power-audit-$(date +%Y%m%d-%H%M%S).log"

{
  echo "=== 1. BATTERY & PLATFORM PROFILE ==="
  awk '{printf "BAT1 power_now: %.2f W\n", $1/1e6}' /sys/class/power_supply/BAT1/power_now
  echo "platform_profile: $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo N/A)"
  echo "backlight: $(cat /sys/class/backlight/intel_backlight/brightness)/$(cat /sys/class/backlight/intel_backlight/max_brightness)"

  echo -e "\n=== 2. TURBOSTAT (10s SAMPLE: C-STATES & RAPL) ==="
  turbostat --Summary --quiet --interval 10 --num_iterations 1 \
    --show Avg_MHz,Busy%,Bzy_MHz,IRQ,CoreTmp,PkgTmp,CPU%c1,CPU%c6,CPU%c7,Pkg%pc2,Pkg%pc3,Pkg%pc6,Pkg%pc8,Pkg%pc10,PkgWatt,CorWatt,GFXWatt,RAMWatt,PKG_%

  echo -e "\n=== 3. INTEL RAPL LIMITS (MSR & MMIO) ==="
  for d in /sys/class/powercap/intel-rapl*; do
    [ -f "$d/name" ] || continue
    echo "$d ($(cat "$d/name")): PL1=$(cat "$d/constraint_0_power_limit_uw" 2>/dev/null)uW PL2=$(cat "$d/constraint_1_power_limit_uw" 2>/dev/null)uW"
  done

  echo -e "\n=== 4. PMC_CORE PC6-PC10 BLOCKERS ==="
  for f in package_cstate_show ltr_show substate_requirements pch_ip_power_gating_status; do
    echo "--- $f ---"
    cat "/sys/kernel/debug/pmc_core/$f" 2>/dev/null || echo "unavailable"
  done

  echo -e "\n=== 5. NVIDIA dGPU & ROOT PORT 00:01.0 ==="
  cat /proc/driver/nvidia/gpus/0000:01:00.0/power 2>/dev/null || echo "no nvidia procfs"
  for p in 0000:00:01.0 0000:01:00.0 0000:01:00.1 0000:00:14.3 0000:06:00.0 0000:07:00.0; do
    printf "%s state=%s runtime=%s control=%s d3cold=%s\n" "$p" \
      "$(cat /sys/bus/pci/devices/$p/power_state 2>/dev/null)" \
      "$(cat /sys/bus/pci/devices/$p/power/runtime_status 2>/dev/null)" \
      "$(cat /sys/bus/pci/devices/$p/power/control 2>/dev/null)" \
      "$(cat /sys/bus/pci/devices/$p/d3cold_allowed 2>/dev/null)"
  done

  echo -e "\n=== 6. PCIe ASPM & L1 SUBSTATES ==="
  for dev in 00:01.0 01:00.0 00:14.3 06:00.0 07:00.0 00:1f.0; do
    echo "--- $dev ---"
    lspci -vv -s "$dev" | grep -E "LnkCap:|LnkCtl:|L1SubCap:|L1SubCtl1:|LTR"
  done

  echo -e "\n=== 7. i915 PSR / DMC / RC6 ==="
  for d in /sys/kernel/debug/dri/*; do
    [ -f "$d/i915_edp_psr_status" ] || continue
    echo "--- $d ---"
    cat "$d/i915_edp_psr_status" 2>/dev/null
    cat "$d/i915_dmc_info" 2>/dev/null | head -n 30
    cat "$d/i915_drpc_info" 2>/dev/null | head -n 25
  done

  echo -e "\n=== 8. idma64.0 & I2C INTERRUPT DELTA (3s) ==="
  grep -E "idma64|i2c_designware|i8042|nvidia|i915|iwlwifi" /proc/interrupts > /tmp/irq1
  sleep 3
  grep -E "idma64|i2c_designware|i8042|nvidia|i915|iwlwifi" /proc/interrupts > /tmp/irq2
  cat /tmp/irq1; echo "--- +3s ---"; cat /tmp/irq2

  echo -e "\n=== 9. NVMe APST & USB AUTOSUSPEND ==="
  nvme get-feature /dev/nvme0 -f 0x0c -H 2>/dev/null || echo "nvme failed"
  for u in /sys/bus/usb/devices/*/power/runtime_status; do
    d="$(dirname "$(dirname "$u")")"
    [ -f "$d/idVendor" ] || continue
    printf "%s:%s (%s) status=%s control=%s maxPower=%s\n" \
      "$(cat "$d/idVendor")" "$(cat "$d/idProduct")" "$(cat "$d/product" 2>/dev/null)" \
      "$(cat "$u")" "$(cat "$d/power/control")" "$(cat "$d/bMaxPower" 2>/dev/null)"
  done
} > "$OUT" 2>&1
echo "Saved telemetry to $OUT"
