#!/usr/bin/env bash
set -euo pipefail

# Measure S3 (deep) battery wattage over a timed rtcwake sleep (default: 3600s).
# Usage: sudo ./measure_sleep_watts.sh [SECONDS]

SECS="${1:-3600}"
BAT=/sys/class/power_supply/BAT1

if [ "$(cat /sys/class/power_supply/ACAD/online)" = "1" ]; then
    echo "Error: unplug AC power before measuring battery drain." >&2
    exit 1
fi

E1=$(cat "$BAT/energy_now")
T1=$(date +%s)
rtcwake -m mem -s "$SECS"
T2=$(date +%s)
E2=$(cat "$BAT/energy_now")

ELAPSED=$((T2 - T1))
USED_UWH=$((E1 - E2))

awk -v uwh="$USED_UWH" -v secs="$ELAPSED" 'BEGIN {
    wh = uwh / 1000000.0;
    watts = (secs > 0) ? (wh / (secs / 3600.0)) : 0;
    printf "Elapsed: %ds | Used: %.4f Wh | Avg draw: %.3f W\n", secs, wh, watts;
}'
