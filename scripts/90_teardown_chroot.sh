#!/usr/bin/env bash
# Cleans up the chroot environment: removes temp resolv.conf/policy-rc.d/machine-id,
# unmounts everything, detaches the loop device.
# Usage: sudo bash 90_teardown_chroot.sh
set -uo pipefail  # not -e: we want to attempt every cleanup step even if one fails
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib_paths.sh"

if [ "$(id -u)" -ne 0 ]; then echo "E: run as root (sudo)"; exit 1; fi

# machine-id must NOT be baked into the shipped image (systemd/os-agent need it unique per device)
rm -f "$MNT_ROOT/etc/machine-id" "$MNT_ROOT/var/lib/dbus/machine-id" 2>/dev/null
: > "$MNT_ROOT/etc/machine-id" 2>/dev/null  # empty file = systemd's documented "regenerate on first boot" marker
rm -f "$MNT_ROOT/etc/resolv.conf" 2>/dev/null
rm -f "$MNT_ROOT/usr/sbin/policy-rc.d" 2>/dev/null
rm -rf "$MNT_ROOT/$CHROOT_BUILD_DIR" 2>/dev/null

for d in dev/pts dev proc sys; do
  umount "$MNT_ROOT/$d" 2>/dev/null
done
umount "$MNT_ROOT/boot/efi" 2>/dev/null
umount "$MNT_ROOT/config" 2>/dev/null
umount "$MNT_ROOT" 2>/dev/null

LOOP_DEV="$(current_loop)"
if [ -n "$LOOP_DEV" ]; then
  losetup -d "$LOOP_DEV" 2>/dev/null
  rm -f "$LOOP_FILE"
fi

echo "P: teardown complete"
losetup -a
mount | grep -F "$MNT_ROOT" || echo "P: no leftover mounts under $MNT_ROOT"
