#!/usr/bin/env bash
set -uo pipefail
R=/mnt/radxa/root

echo "=== disk usage ==="
df -h "$R"
echo

echo "=== package count now ==="
grep -c '^Package:' "$R/var/lib/dpkg/status"
echo

echo "=== docker / os-agent / apparmor installed? ==="
chroot "$R" dpkg -l docker-ce os-agent apparmor udisks2 network-manager 2>&1 | tail -8
echo

echo "=== docker.service enabled? ==="
readlink "$R/etc/systemd/system/multi-user.target.wants/docker.service" 2>&1
echo

echo "=== haos-agent.service enabled? ==="
readlink "$R/etc/systemd/system/multi-user.target.wants/haos-agent.service" 2>&1
echo

echo "=== ha-supervisor-install.service enabled? ==="
readlink "$R/etc/systemd/system/multi-user.target.wants/ha-supervisor-install.service" 2>&1
cat "$R/etc/systemd/system/ha-supervisor-install.service"
echo

echo "=== staged installer files ==="
ls -la "$R/opt/ha-staging/"
echo

echo "=== no leftover build artifacts ==="
ls "$R/build" 2>&1
ls -la "$R/usr/sbin/policy-rc.d" 2>&1
ls -la "$R/etc/machine-id" 2>&1
cat "$R/etc/machine-id" 2>&1; echo "[end machine-id, should be empty above]"
echo

echo "=== still no GUI trying to start? default target + masked units ==="
readlink "$R/etc/systemd/system/default.target"
readlink "$R/etc/systemd/system/gdm3.service"
readlink "$R/etc/systemd/system/sddm.service"
dpkg-query -W -f='${Status}\n' --admindir="$R/var/lib/dpkg" xserver-xorg 2>&1
