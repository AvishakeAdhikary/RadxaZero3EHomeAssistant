#!/usr/bin/env bash
# PHASE 2 — runs INSIDE the chroot (via: chroot $MNT_ROOT /bin/bash /build/30_phase2_install_ha.sh)
#
# IMPORTANT ARCHITECTURAL NOTE:
# This chroot has no live init system, no running Docker daemon, and no real cgroup/network
# namespace of its own (dockerd needs an actually-booted kernel session to create containers).
# So this phase does everything that CAN be done offline (purge desktop packages, install
# Docker/os-agent packages, stage the homeassistant-supervised .deb), and installs a systemd
# oneshot unit that performs the *actual* `dpkg -i homeassistant-supervised.deb` on the real
# device's first real boot, once Docker is genuinely running and the device has internet access.
set -uo pipefail
LOG() { echo "P2: $*"; }

export DEBIAN_FRONTEND=noninteractive

# defensive: if this chroot was already partially processed (e.g. a re-run after systemd-resolved
# was installed), /etc/resolv.conf may already be the dead stub-resolv.conf symlink from its
# postinst — reset it before the first apt-get update rather than only right before os-agent.
if [ -L /etc/resolv.conf ] || [ ! -s /etc/resolv.conf ]; then
  rm -f /etc/resolv.conf
  cat > /etc/resolv.conf <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
fi

LOG "=== apt-get update ==="
apt-get update

# --- 1. Remove the desktop/GUI stack ---
# IMPORTANT: task-desktop/task-kde-desktop/task-rockchip-xorg are empty meta-packages, but the
# *actual* desktop components (kde-plasma-desktop, gdm3, sddm, gnome-shell, xserver-xorg,
# firefox-esr, chromium-x11, ...) were independently marked "manually installed" in the original
# image (verified via `apt-mark showmanual`) — purging just the meta-packages + autoremove does
# NOT remove them (confirmed by testing: they were still fully present afterward). They must be
# purged explicitly by name. Deliberately EXCLUDES libblockdev-* (udisks2's backend library —
# udisks2 is kept for HA Supervisor's backup-drive mounting) and low-level libs that autoremove
# will correctly sweep once their real consumers below are gone (libx11-6, libwayland-*, etc.).
DESKTOP_META="task-desktop task-kde-desktop task-rockchip-xorg task-rockchip-chromium"
DESKTOP_REAL="kde-baseapps kde-cli-tools kde-cli-tools-data kde-config-plymouth \
  kde-config-screenlocker kde-config-sddm kde-config-systemd kde-plasma-desktop kde-spectacle \
  kde-standard kde-style-breeze kdeconnect kded5 kdepim-runtime kdeplasma-addons-data konsole \
  konsole-kpart kwin-common kwin-data kwin-style-breeze kwin-wayland kwin-x11 \
  plasma-dataengines-addons plasma-desktop plasma-desktop-data plasma-discover \
  plasma-discover-common plasma-framework plasma-integration plasma-nm plasma-pa \
  plasma-runners-addons plasma-wallpapers-addons plasma-widgets-addons plasma-workspace \
  plasma-workspace-data plasma-workspace-wayland polkit-kde-agent-1 \
  qml-module-org-kde-bluezqt qml-module-org-kde-draganddrop qml-module-org-kde-kcm \
  qml-module-org-kde-kcmutils qml-module-org-kde-kconfig qml-module-org-kde-kcoreaddons \
  qml-module-org-kde-kholidays qml-module-org-kde-kio qml-module-org-kde-kirigami2 \
  qml-module-org-kde-kitemmodels qml-module-org-kde-kquickcontrols \
  qml-module-org-kde-kquickcontrolsaddons qml-module-org-kde-ksysguard \
  qml-module-org-kde-kwindowsystem qml-module-org-kde-newstuff qml-module-org-kde-people \
  qml-module-org-kde-pipewire qml-module-org-kde-prison qml-module-org-kde-purpose \
  qml-module-org-kde-qqc2desktopstyle qml-module-org-kde-quickcharts qml-module-org-kde-solid \
  qml-module-org-kde-sonnet qml-module-org-kde-syntaxhighlighting qml-module-org-kde-userfeedback \
  xdg-desktop-portal-kde sddm sddm-theme-breeze radxa-system-config-gdm3-disable-sleep gdm3 \
  gnome-shell gnome-shell-common gnome-session-bin gnome-session-common gnome-settings-daemon \
  gnome-settings-daemon-common gnome-backgrounds gnome-desktop3-data gir1.2-gnomedesktop-3.0 \
  gir1.2-gnomebluetooth-3.0 gnome-bluetooth-3-common libgnome-bluetooth-3.0-13 \
  libgnome-desktop-3-20 libgnome-autoar-0-0 dolphin libdolphinvcs5 firefox-esr chromium-x11 \
  xserver-xorg xserver-xorg-core xserver-xorg-legacy xserver-xorg-input-all \
  xserver-xorg-input-libinput xserver-xorg-video-all xserver-xorg-video-amdgpu \
  xserver-xorg-video-ati xserver-xorg-video-fbdev xserver-xorg-video-nouveau \
  xserver-xorg-video-radeon xserver-xorg-video-vesa xserver-common x11-common x11-utils \
  x11-xkb-utils x11-xserver-utils xorg-docs-core xwayland qtwayland5 kwayland-data \
  kwayland-integration libqt5waylandclient5 libqt5waylandcompositor5 libkf5plasma5 \
  libkf5plasmaquick5 libkf5waylandclient5 libkwineffects14 libkwinglutils14 \
  libkdecorations2-5v5 libkdecorations2private10 libkf5kdelibs4support5 \
  libkf5kdelibs4support5-bin libkf5kdelibs4support-data libkf5libkdepim5 libkf5libkdepim-data \
  libplasma-geolocation-interface5 libsasl2-modules-kdexoauth2 libva-wayland2 libva-x11-2 \
  libwayland-client0 libwayland-cursor0 libwayland-egl1 libwayland-server0 wayland-utils \
  libx11-6 libx11-data libx11-xcb1 libxkbcommon-x11-0"

LOG "=== dry-run: what purging the desktop/GUI package set + autoremove would remove ==="
apt-get -s purge $DESKTOP_META $DESKTOP_REAL
apt-get -s autoremove --purge

LOG "=== purging desktop meta-packages + real desktop/GUI packages ==="
apt-get purge -y $DESKTOP_META $DESKTOP_REAL

LOG "=== autoremove (cascades to remaining orphaned Qt/mesa/etc libs) ==="
# NOTE: task-rockchip hard-Depends on task-rockchip-xorg in Radxa's own packaging (confirmed via
# `apt-cache depends task-rockchip`), so purging task-rockchip-xorg also cascades to remove the
# task-rockchip/task-rk356x meta-packages themselves. That's fine — they're empty meta-packages.
# The actual hardware media/NPU/camera packages they used to pull in are restored by name
# (bypassing the Xorg-entangled meta-packages) in the next step, per the user's decision to keep
# hardware acceleration while removing the desktop/GUI stack.
apt-get autoremove --purge -y

LOG "=== restoring hardware media/NPU/camera packages (kept per user decision; installed directly, not via the Xorg-entangled task-rockchip meta-package) ==="
HW_KEEP="librockchip-mpp1 librockchip-vpu0 librga2 gstreamer1.0-rockchip1 \
  libdvbv5-0 libv4l-0 libv4l-rkmpp libv4l2rds0 libv4lconvert0 v4l-utils \
  libdrm-cursor libdrm2 \
  rknpu2-rk356x python3-rknnlite2 \
  camera-engine-rkaiq rockchip-iqfiles-rk356x \
  rockchip-alsa-config rockchip-pulseaudio-config radxa-alsa-config \
  rockchip-udev radxa-system-config-rockchip"
apt-get install -y $HW_KEEP

# --- 2. Docker CE (official repo, not Debian's older docker.io) ---
LOG "=== installing Docker CE prerequisites + repo ==="
apt-get install -y ca-certificates curl gnupg
install -m 0755 -d /etc/apt/keyrings
if [ ! -f /etc/apt/keyrings/docker.asc ]; then
  curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
fi
ARCH="$(dpkg --print-architecture)"
echo "deb [arch=${ARCH} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian bookworm stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# --- 3. HA Supervisor prerequisite packages (per home-assistant/supervised-installer control file) ---
LOG "=== installing HA Supervisor prerequisite packages ==="
apt-get install -y \
  jq wget udisks2 libglib2.0-bin dbus apparmor systemd-timesyncd systemd-journal-remote \
  systemd-resolved bluez cifs-utils nfs-common iproute2

# --- 4. os-agent (host-side D-Bus daemon, fetch latest aarch64 .deb from GitHub releases) ---
# systemd-resolved's postinst (installed in step 3) converts /etc/resolv.conf into a symlink to
# /run/systemd/resolve/stub-resolv.conf, which is never populated since resolved isn't actually
# running in this chroot — that silently breaks DNS for everything from here on. Re-assert a
# real resolv.conf (this is a build-time-only file; teardown removes it before the image ships).
LOG "re-asserting resolv.conf (systemd-resolved postinst replaced it with a dead symlink)"
rm -f /etc/resolv.conf
cat > /etc/resolv.conf <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

LOG "=== installing os-agent ==="
mkdir -p /opt/ha-staging
OS_AGENT_URL="$(curl -fsSL https://api.github.com/repos/home-assistant/os-agent/releases/latest \
  | grep -o '"browser_download_url": *"[^"]*aarch64[^"]*\.deb"' | grep -o 'https://[^"]*' | head -n1)"
if [ -z "$OS_AGENT_URL" ]; then
  LOG "ERROR: could not resolve os-agent aarch64 .deb download URL — check network/GitHub API rate limit"
  exit 1
fi
LOG "os-agent url: $OS_AGENT_URL"
curl -fsSL "$OS_AGENT_URL" -o /opt/ha-staging/os-agent.deb
apt-get install -y /opt/ha-staging/os-agent.deb

# --- 5. Stage (but do NOT run) the homeassistant-supervised installer ---
# Its postinst needs a live Docker daemon + real internet connectivity check against
# home-assistant.io — neither is available in this offline chroot. It's installed for real
# by the ha-supervisor-install.service unit below, on the device's actual first boot.
LOG "=== staging homeassistant-supervised installer ==="
SUPERVISED_URL="$(curl -fsSL https://api.github.com/repos/home-assistant/supervised-installer/releases/latest \
  | grep -o '"browser_download_url": *"[^"]*\.deb"' | grep -o 'https://[^"]*' | head -n1)"
if [ -z "$SUPERVISED_URL" ]; then
  LOG "ERROR: could not resolve homeassistant-supervised .deb download URL"
  exit 1
fi
LOG "supervised-installer url: $SUPERVISED_URL"
curl -fsSL "$SUPERVISED_URL" -o /opt/ha-staging/homeassistant-supervised.deb

# --- 6. First-real-boot finalization: systemd oneshot, retryable, observable via systemctl/journalctl ---
LOG "=== installing ha-supervisor-install.service (runs once on first real boot) ==="
cat > /usr/local/sbin/install-ha-supervisor.sh <<'SCRIPT'
#!/bin/bash
# Finishes the Home Assistant Supervisor install. Requires a live Docker daemon + internet —
# can only run on the real device, not in the offline build chroot.
#
# The device may or may not have internet at first boot. This does a QUICK connectivity check
# (a few short retries, ~15s total) and, if still offline, exits non-zero fast — the systemd
# unit's Restart=on-failure/RestartSec then retries this automatically every few minutes,
# indefinitely, until connectivity shows up (e.g. the user configures Wi-Fi later via nmtui).
# This keeps each individual attempt fast and avoids holding the service in a long-running
# "activating" state — no need to ever touch this manually unless you want to force an
# immediate retry (`sudo systemctl restart ha-supervisor-install.service`).
set -e
MARKER=/var/lib/ha-supervisor-install.done
DEB=/opt/ha-staging/homeassistant-supervised.deb

if [ -f "$MARKER" ]; then
  echo "HA Supervisor already installed (marker present) — nothing to do."
  exit 0
fi

CONNECTED=0
for i in 1 2 3; do
  if curl -fsSL --max-time 5 https://checkonline.home-assistant.io/online.txt >/dev/null 2>&1; then
    CONNECTED=1
    break
  fi
  sleep 5
done

if [ "$CONNECTED" -ne 1 ]; then
  echo "No internet connectivity yet — will retry automatically in a few minutes."
  exit 1
fi

# Debian's stock apt-daily/apt-daily-upgrade timers can be running in the background right at
# first boot and hold the dpkg/debconf lock (observed on real hardware: the very first install
# attempt failed with "debconf: ... is locked by another process", and only succeeded on the
# systemd-level Restart=on-failure retry 5 minutes later — HA appliance not the fault of this
# script, but no reason to always eat the full 5-minute penalty). Wait for the lock using the
# same flock(2) primitive dpkg itself uses, up to 3 minutes, before attempting dpkg -i.
for lockfile in /var/lib/dpkg/lock-frontend /var/cache/debconf/config.dat; do
  [ -e "$lockfile" ] || continue
  flock -w 180 "$lockfile" true 2>/dev/null || echo "Proceeding despite still-held lock on $lockfile (will retry via systemd if dpkg fails)"
done

echo "Installing $DEB ..."
MACHINE=qemuarm-64 BYPASS_OS_CHECK=true dpkg -i "$DEB" || apt-get install -f -y

touch "$MARKER"
echo "HA Supervisor install complete."
SCRIPT
chmod +x /usr/local/sbin/install-ha-supervisor.sh

cat > /etc/systemd/system/ha-supervisor-install.service <<'UNIT'
[Unit]
Description=One-time Home Assistant Supervisor installation (finishes what the image build could not do offline)
After=network-online.target docker.service rsetup.service
Wants=network-online.target
ConditionPathExists=!/var/lib/ha-supervisor-install.done
StartLimitIntervalSec=0

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/install-ha-supervisor.sh
RemainAfterExit=yes
TimeoutStartSec=600
Restart=on-failure
RestartSec=5min

[Install]
WantedBy=multi-user.target
UNIT
systemctl enable ha-supervisor-install.service

# --- 7. Reclaim disk space: downloaded .deb archives + apt index metadata (~220MB) aren't needed
# in the shipped image; apt will refresh indexes itself the next time it's actually invoked. ---
LOG "=== apt-get clean (freeing archive cache + index metadata) ==="
apt-get clean
rm -rf /var/lib/apt/lists/*
mkdir -p /var/lib/apt/lists/partial

LOG "Phase 2 complete"
