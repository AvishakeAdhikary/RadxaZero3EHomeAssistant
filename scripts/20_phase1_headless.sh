#!/usr/bin/env bash
# PHASE 1 — runs INSIDE the chroot (via: chroot $MNT_ROOT /bin/bash /build/20_phase1_headless.sh)
# Disable-before-delete changes only: no packages are removed in this phase.
# Safe to re-run (idempotent).
set -uo pipefail
LOG() { echo "P1: $*"; }

# --- 1. Disable/mask the desktop + unnecessary services (packages stay installed for now) ---
LOG "masking display managers"
systemctl mask gdm3.service sddm.service 2>&1 | sed 's/^/  /'
rm -f /etc/systemd/system/display-manager.service
ln -sf /dev/null /etc/systemd/system/display-manager.service

LOG "disabling unneeded services (cups, samba, dnsmasq, accounts-daemon)"
for unit in cups.path cups.service smbd.service nmbd.service samba-ad-dc.service dnsmasq.service accounts-daemon.service; do
  systemctl disable "$unit" 2>&1 | sed 's/^/  /' || true
done

LOG "setting default.target to multi-user.target (was graphical.target)"
systemctl set-default multi-user.target 2>&1 | sed 's/^/  /'

LOG "ensuring udisks2 stays enabled independent of graphical.target (needed by os-agent backups)"
# udisks2.service's own [Install] section says WantedBy=graphical.target only, so a plain
# `systemctl enable` won't retarget it — we're dropping graphical.target as default, so link
# it into multi-user.target.wants directly (D-Bus activation would likely start it on-demand
# regardless, but this makes it boot-enabled explicitly rather than relying on that).
mkdir -p /etc/systemd/system/multi-user.target.wants
ln -sf /lib/systemd/system/udisks2.service /etc/systemd/system/multi-user.target.wants/udisks2.service

LOG "explicitly enabling ssh.service (must not depend on rsetup's headless heuristic)"
systemctl enable ssh.service 2>&1 | sed 's/^/  /' || true
# ssh.socket and ssh.service both binding :22 at boot is a real race (confirmed on real
# hardware: ssh.service always won, but ssh.socket logged "Failed to listen on ssh.socket"
# every boot). Only one should be enabled; ssh.service is the one that's actually granting
# access, so disable the socket-activated alternative rather than switch mechanisms.
LOG "disabling ssh.socket (races with ssh.service for :22 — see notes/INVESTIGATION.md)"
systemctl disable ssh.socket 2>&1 | sed 's/^/  /' || true

# --- 2. Fix rsetup's before.txt: unconditional SSH, no default weak accounts ---
BEFORE=/config/before.txt
if [ -f "$BEFORE" ]; then
  LOG "patching $BEFORE (SSH-always-on, drop default radxa/rock accounts)"
  if ! grep -q "Modified for headless Home Assistant appliance build" "$BEFORE"; then
    sed -i '1i # Modified for headless Home Assistant appliance build — see notes/INVESTIGATION.md\n# (removed: unconditional ssh disable, default radxa/rock accounts; SSH + admin account are baked into the image instead)' "$BEFORE"
  fi
  sed -i \
    -e '/^disable_service ssh$/d' \
    -e '/^disable_service ssh\.socket$/d' \
    -e '/^if headless enable_service ssh$/d' \
    -e '/^add_user radxa radxa$/d' \
    -e '/^user_append_group radxa /d' \
    -e '/^add_user rock rock$/d' \
    -e '/^user_append_group rock /d' \
    "$BEFORE"
else
  LOG "WARNING: $BEFORE not found, skipping (unexpected — check /config mount)"
fi

# --- 3. Hardened admin account (replaces vendor default radxa/radxa + rock/rock) ---
# TARGET_USER/TARGET_PASS come from the interactive prompt in build_image.sh (or env vars set
# by the CI release workflow) — default here only covers a direct/manual re-run of this script.
TARGET_USER="${TARGET_USER:-radxa}"
TARGET_PASS="${TARGET_PASS:-radxa@1234}"
NEEDED_GROUPS="sudo audio video plugdev render gpio i2c spidev pwm"
for g in $NEEDED_GROUPS; do
  getent group "$g" >/dev/null || { LOG "creating missing group $g"; groupadd "$g"; }
done
if id "$TARGET_USER" >/dev/null 2>&1; then
  LOG "user $TARGET_USER already exists, ensuring groups + password"
  usermod -a -G "$(echo $NEEDED_GROUPS | tr ' ' ',')" "$TARGET_USER"
else
  LOG "creating user $TARGET_USER"
  useradd -m -s /bin/bash -G "$(echo $NEEDED_GROUPS | tr ' ' ',')" "$TARGET_USER"
fi
echo "${TARGET_USER}:${TARGET_PASS}" | chpasswd

# --- 4. AppArmor: enable at boot (kernel already has CONFIG_SECURITY_APPARMOR=y compiled in) ---
CMDLINE_FILE=/etc/kernel/cmdline
if [ -f "$CMDLINE_FILE" ] && ! grep -q "apparmor=1" "$CMDLINE_FILE"; then
  LOG "adding apparmor=1 security=apparmor to $CMDLINE_FILE"
  sed -i 's/$/ apparmor=1 security=apparmor/' "$CMDLINE_FILE"
else
  LOG "apparmor cmdline args already present or cmdline file missing, skipping"
fi

# --- 5. Hostname ---
LOG "setting hostname to homeassistant"
echo "homeassistant" > /etc/hostname
sed -i 's/127\.0\.1\.1\s.*/127.0.1.1\thomeassistant/' /etc/hosts

# --- 6. Regenerate U-Boot extlinux.conf from /etc/kernel/cmdline ---
LOG "running u-boot-update to regenerate extlinux.conf"
u-boot-update 2>&1 | sed 's/^/  /'

# --- 7. Quiet a known pre-existing vendor gap: rsetup-aic8800-reset@ttyS1.service (and the
# rsetup-hciattach@ttyS1.service it pulls in) fail/timeout on boot because this board's base
# device tree doesn't expose UART1 as /dev/ttyS1 (confirmed on real hardware: Wi-Fi via the same
# AIC8800 combo chip works fine over SDIO; only the UART-attached Bluetooth HCI side is affected
# — a Radxa packaging/DTB gap, not something we introduced). Rather than disabling vendor
# hardware-enablement or guessing at a device-tree overlay fix (real risk of hardware
# misconfiguration without board schematics), make both services skip cleanly instead of failing
# when their prerequisite device genuinely isn't there — drop-ins (not touching the vendor unit
# files) so they still "just work" if Radxa ships a DTB fix later.
#
# IMPORTANT: both units need this condition independently. rsetup-aic8800-reset@.service has
# `Wants=rsetup-hciattach@%i.service` in its own [Unit] section — that Wants= relationship
# queues a start job for hciattach as soon as aic8800-reset is queued, REGARDLESS of whether
# aic8800-reset's own ConditionPathExists later causes it to skip. Conditioning only
# aic8800-reset (as an earlier version of this script did) leaves hciattach still trying to
# start, still binding to dev-%i.device, still timing out after ~90s and logging a dependency
# failure. Confirmed on real hardware — don't reintroduce the partial fix.
LOG "adding ConditionPathExists drop-ins so rsetup-aic8800-reset@ and rsetup-hciattach@ skip gracefully without /dev/ttySx"
for unit in rsetup-aic8800-reset@ rsetup-hciattach@; do
  mkdir -p "/etc/systemd/system/${unit}.service.d"
  cat > "/etc/systemd/system/${unit}.service.d/override.conf" <<'EOF'
[Unit]
# Skip (not fail) if this instance's serial device doesn't exist — see notes/INVESTIGATION.md
ConditionPathExists=/dev/%i
EOF
done

LOG "Phase 1 complete"
