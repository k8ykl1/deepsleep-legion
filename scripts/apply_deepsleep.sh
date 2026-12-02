#!/usr/bin/env bash
set -euo pipefail

# Setup script for Lenovo LOQ 15IRX9 (Artix Linux, runit + elogind, Btrfs).
# Must be run as root (e.g. via sudo).

BTRFS_UUID="${BTRFS_UUID:-$(findmnt -no UUID /)}"

echo "[1/5] Writing /etc/modprobe.d/nvidia-pm.conf..."
cat > /etc/modprobe.d/nvidia-pm.conf <<'EOF'
options nvidia NVreg_DynamicPowerManagement=0x02 NVreg_PreserveVideoMemoryAllocations=1
options nvidia-drm modeset=1
EOF

echo "[2/5] Installing elogind NVIDIA sleep hooks..."
mkdir -p /etc/elogind/system-sleep
cat > /etc/elogind/system-sleep/10-nvidia-pre-suspend <<'EOF'
#!/bin/sh
# Artix/elogind lacks systemd's nvidia-suspend/nvidia-hibernate services.
# Save NVIDIA VRAM state before suspend, hibernate, and initial suspend-then-hibernate.
case "$1:$2:${SYSTEMD_SLEEP_ACTION:-}" in
    pre:suspend:*|pre:hybrid-sleep:*)
        /usr/bin/nvidia-sleep.sh "suspend"
        ;;
    pre:hibernate:*)
        /usr/bin/nvidia-sleep.sh "hibernate"
        ;;
    pre:suspend-then-hibernate:suspend|pre:suspend-then-hibernate:)
        /usr/bin/nvidia-sleep.sh "suspend"
        ;;
esac
EOF
chmod 0755 /etc/elogind/system-sleep/10-nvidia-pre-suspend

cat > /etc/elogind/system-sleep/99-nvidia-vt-restore <<'EOF'
#!/bin/sh
# /usr/lib/elogind/system-sleep/nvidia omits RestoreVT on post:suspend-then-hibernate.
# Restore the original VT if nvidia-sleep.sh switched away from it.
XORG_VT_FILE="/var/run/nvidia-sleep/Xorg.vt_number"
if [ "$1" = "post" ] && [ "$2" = "suspend-then-hibernate" ] && [ -f "$XORG_VT_FILE" ]; then
    VT=$(cat "$XORG_VT_FILE" 2>/dev/null || true)
    rm -f "$XORG_VT_FILE"
    if [ -n "$VT" ]; then
        chvt "$VT" 2>/dev/null || true
    fi
fi
EOF
chmod 0755 /etc/elogind/system-sleep/99-nvidia-vt-restore

echo "[3/5] Installing udev wakeup rules..."
cat > /etc/udev/rules.d/90-sleep-wakeups.rules <<'EOF'
# Disable wakeup from internal ITE RGB/HID controllers (1-7 and 1-8)
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="048d", ATTR{idProduct}=="c993", ATTR{power/wakeup}="disabled"
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="048d", ATTR{idProduct}=="c996", ATTR{power/wakeup}="disabled"

# Disable wakeup from Realtek Ethernet root port RP07 (0000:00:1c.0) and NIC (r8169)
ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:00:1c.0", ATTR{power/wakeup}="disabled"
ACTION=="add", SUBSYSTEM=="pci", KERNEL=="0000:07:00.0", ATTR{power/wakeup}="disabled"
EOF
udevadm control --reload-rules
for p in \
    /sys/bus/usb/devices/1-7/power/wakeup \
    /sys/bus/usb/devices/1-8/power/wakeup \
    /sys/bus/pci/devices/0000:00:1c.0/power/wakeup \
    /sys/bus/pci/devices/0000:07:00.0/power/wakeup; do
    if [ -w "$p" ]; then
        echo disabled > "$p"
    fi
done

echo "[4/5] Configuring 26 GiB Btrfs @swap subvolume and swapfile..."
MNT_TMP=$(mktemp -d)
cleanup() {
    if mountpoint -q "$MNT_TMP"; then
        umount "$MNT_TMP" || true
    fi
    rmdir "$MNT_TMP" 2>/dev/null || true
}
trap cleanup EXIT

mount -t btrfs -o subvolid=5 "UUID=$BTRFS_UUID" "$MNT_TMP"
if [ ! -d "$MNT_TMP/@swap" ]; then
    btrfs subvolume create "$MNT_TMP/@swap"
fi
umount "$MNT_TMP"

mkdir -p /swap
if ! grep -qE '[[:space:]]/swap[[:space:]]' /etc/fstab; then
    printf '\n# Hibernation swap subvolume\nUUID=%s\t/swap\tbtrfs\trw,noatime,subvol=/@swap\t0 0\n' "$BTRFS_UUID" >> /etc/fstab
fi
if ! mountpoint -q /swap; then
    mount /swap
fi

if [ ! -f /swap/swapfile ]; then
    btrfs filesystem mkswapfile --size 26g /swap/swapfile
fi
if ! grep -qE '^/swap/swapfile[[:space:]]' /etc/fstab; then
    printf '/swap/swapfile\tnone\tswap\tdefaults,pri=10\t0 0\n' >> /etc/fstab
fi
if ! swapon --show=NAME --noheadings | grep -qx '/swap/swapfile'; then
    swapon -p 10 /swap/swapfile
fi

OFFSET=$(btrfs inspect-internal map-swapfile -r /swap/swapfile)
echo "Swapfile physical resume_offset=$OFFSET"

echo "[5/5] Updating mkinitcpio, systemd-boot entries, and elogind sleep config..."
if ! grep -Eq '^HOOKS=.*\bresume\b' /etc/mkinitcpio.conf; then
    sed -i -E 's/^(HOOKS=.*\bfilesystems\b)/\1 resume/' /etc/mkinitcpio.conf
fi
mkinitcpio -P

for entry in /boot/loader/entries/*.conf; do
    [ -f "$entry" ] || continue
    sed -i -E 's/[[:space:]]+resume=[^[:space:]]+//g; s/[[:space:]]+resume_offset=[^[:space:]]+//g' "$entry"
    sed -i -E "/^options / s|$| resume=UUID=${BTRFS_UUID} resume_offset=${OFFSET}|" "$entry"
done

mkdir -p /etc/elogind/logind.conf.d /etc/elogind/sleep.conf.d
cat > /etc/elogind/logind.conf.d/20-sleep.conf <<'EOF'
[Login]
HandleLidSwitch=suspend-then-hibernate
HandleLidSwitchExternalPower=suspend
EOF

cat > /etc/elogind/sleep.conf.d/20-sleep.conf <<'EOF'
[Sleep]
AllowSuspendThenHibernate=yes
SuspendMode=deep
HibernateMode=platform shutdown
HibernateDelaySec=2h
EOF

echo "DONE"
