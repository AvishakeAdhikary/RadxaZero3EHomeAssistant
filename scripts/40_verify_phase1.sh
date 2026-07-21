#!/usr/bin/env bash
set -uo pipefail
R=/mnt/radxa/root

echo "=== default.target ==="
readlink "$R/etc/systemd/system/default.target"

echo "=== display-manager / gdm3 / sddm ==="
readlink "$R/etc/systemd/system/display-manager.service"
readlink "$R/etc/systemd/system/gdm3.service"
readlink "$R/etc/systemd/system/sddm.service"

echo "=== disabled services (should be gone from multi-user.target.wants) ==="
ls "$R/etc/systemd/system/multi-user.target.wants/" | sort

echo "=== graphical.target.wants (accounts-daemon should be gone) ==="
ls "$R/etc/systemd/system/graphical.target.wants/" 2>&1

echo "=== ssh enabled? ==="
ls -la "$R/etc/systemd/system/sockets.target.wants/ssh.socket" 2>&1
ls -la "$R/etc/systemd/system/multi-user.target.wants/ssh.service" 2>&1

echo "=== udisks2 enablement ==="
find "$R/etc/systemd/system" -iname "udisks2*"
grep -A3 '\[Install\]' "$R/lib/systemd/system/udisks2.service" 2>&1

echo "=== before.txt (patched) ==="
cat "$R/config/before.txt"

echo "=== radxa user ==="
grep '^radxa:' "$R/etc/passwd"
grep '^radxa:' "$R/etc/shadow" | cut -d: -f1-2
id_groups=$(grep '^radxa:' "$R/etc/group" -r 2>/dev/null)
grep -E ':.*radxa(,|$)' "$R/etc/group"

echo "=== kernel cmdline ==="
cat "$R/etc/kernel/cmdline"
echo
echo "=== extlinux.conf append line ==="
grep append "$R/boot/extlinux/extlinux.conf"

echo "=== hostname ==="
cat "$R/etc/hostname"
grep 127.0.1.1 "$R/etc/hosts"
