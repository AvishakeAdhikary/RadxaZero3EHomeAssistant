#!/usr/bin/env bash
# Prepares the mutable working image for chroot-based modification:
#   - (re)creates the mutable work image from the read-only backup if requested or missing
#   - attaches it as a loop device with partition scanning
#   - mounts config/efi/root read-write
#   - bind-mounts /dev /dev/pts /proc /sys for chroot use
#   - registers the aarch64 binfmt handler (idempotent)
#   - writes a temporary resolv.conf so apt works inside the chroot
#   - installs a policy-rc.d shim so package postinst scripts don't try to start services
#
# Usage: sudo bash 10_setup_chroot.sh [--fresh]
#   --fresh  discard any existing work image and recopy from the read-only backup
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib_paths.sh"

if [ "$(id -u)" -ne 0 ]; then echo "E: run as root (sudo)"; exit 1; fi

FRESH=0
if [ "${1:-}" == "--fresh" ]; then FRESH=1; fi

mkdir -p "$BUILD_ROOT"/{work,backup,notes} "$MNT_ROOT"

# If an original image was supplied (interactive prompt, or ORIGINAL_IMG env var from CI),
# (re)establish the read-only backup from it — this is the only place the vendor .img is ever
# read; everything downstream works off the mutable copy at $WORK_IMG.
if [ -n "${ORIGINAL_IMG:-}" ]; then
  if [ ! -f "$ORIGINAL_IMG" ]; then
    echo "E: ORIGINAL_IMG='$ORIGINAL_IMG' does not exist"
    exit 1
  fi
  chmod 644 "$BACKUP_IMG" 2>/dev/null || true
  # detect compression by magic bytes, not filename extension — a downloaded file (e.g. from
  # the CI release workflow) may not keep its original .xz/.gz suffix
  MAGIC="$(head -c6 "$ORIGINAL_IMG" | od -An -tx1 | tr -d ' \n')"
  case "$MAGIC" in
    fd377a585a00*)  # xz
      echo "P: decompressing xz-compressed original image ($ORIGINAL_IMG) into read-only backup"
      xz -dc "$ORIGINAL_IMG" > "$BACKUP_IMG.tmp"
      ;;
    1f8b*)  # gzip
      echo "P: decompressing gzip-compressed original image ($ORIGINAL_IMG) into read-only backup"
      gzip -dc "$ORIGINAL_IMG" > "$BACKUP_IMG.tmp"
      ;;
    *)
      echo "P: copying original image ($ORIGINAL_IMG) to read-only backup"
      cp "$ORIGINAL_IMG" "$BACKUP_IMG.tmp"
      ;;
  esac
  mv "$BACKUP_IMG.tmp" "$BACKUP_IMG"
  chmod 444 "$BACKUP_IMG"
  sha256sum "$BACKUP_IMG" | tee "$BACKUP_IMG.sha256"
fi

if [ ! -f "$BACKUP_IMG" ]; then
  echo "E: no backup image available — provide ORIGINAL_IMG (path to the vendor .img) and re-run"
  exit 1
fi

# safety: detach any loop device(s) already attached to a prior work image before proceeding —
# otherwise a repeat run mounts on top of a still-mounted mountpoint without ever unmounting the
# previous attempt's stack (this bit us once: 3 rebuild attempts left 3 stacked mount layers and
# 2 orphaned loop devices at $MNT_ROOT before this check existed).
EXISTING_LOOPS="$(losetup -a | grep -F "$WORK_IMG" | cut -d: -f1 || true)"
if [ -n "$EXISTING_LOOPS" ]; then
  echo "P: found existing loop device(s) for $WORK_IMG — unmounting/detaching first"
  for i in $(seq 1 20); do
    CHANGED=0
    for m in "$MNT_ROOT/dev/pts" "$MNT_ROOT/dev" "$MNT_ROOT/proc" "$MNT_ROOT/sys" \
             "$MNT_ROOT/boot/efi" "$MNT_ROOT/config" "$MNT_ROOT"; do
      if mountpoint -q "$m" 2>/dev/null; then umount "$m" 2>/dev/null && CHANGED=1; fi
    done
    [ "$CHANGED" -eq 0 ] && break
  done
  echo "$EXISTING_LOOPS" | while read -r dev; do losetup -d "$dev" 2>/dev/null || true; done
fi

if [ "$FRESH" -eq 1 ] || [ ! -f "$WORK_IMG" ]; then
  echo "P: (re)creating mutable work image from backup"
  cp "$BACKUP_IMG" "$WORK_IMG"
  chmod 644 "$WORK_IMG"
fi

# binfmt (idempotent — no-op if already registered)
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
  echo "P: registering qemu-aarch64 binfmt handler"
  /lib/systemd/systemd-binfmt || /usr/lib/systemd/systemd-binfmt
fi

LOOP_DEV="$(losetup -Pf --show "$WORK_IMG")"
echo "$LOOP_DEV" > "$LOOP_FILE"
echo "P: attached as $LOOP_DEV"
# udev needs a moment to create the partition device nodes
sleep 1
udevadm settle 2>/dev/null || true

# mount root first, then config/efi at their real fstab locations *inside* it,
# so /config and /boot/efi are reachable from the chroot exactly like on real hardware
mount -o rw "${LOOP_DEV}p3" "$MNT_ROOT"
mkdir -p "$MNT_ROOT/config" "$MNT_ROOT/boot/efi"
mount -o rw "${LOOP_DEV}p1" "$MNT_ROOT/config"
mount -o rw "${LOOP_DEV}p2" "$MNT_ROOT/boot/efi"

for d in dev dev/pts proc sys; do
  mkdir -p "$MNT_ROOT/$d"
  mount --bind "/$d" "$MNT_ROOT/$d"
done

# temporary resolv.conf for apt DNS resolution inside the chroot (removed in teardown)
cp /etc/resolv.conf "$MNT_ROOT/etc/resolv.conf"

# prevent package postinst scripts from trying to actually start services (no init running here)
cat > "$MNT_ROOT/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "$MNT_ROOT/usr/sbin/policy-rc.d"

mkdir -p "$MNT_ROOT/$CHROOT_BUILD_DIR"
cp "$SCRIPTS_DIR"/20_*.sh "$SCRIPTS_DIR"/30_*.sh "$MNT_ROOT/$CHROOT_BUILD_DIR/" 2>/dev/null || true
chmod +x "$MNT_ROOT/$CHROOT_BUILD_DIR"/*.sh 2>/dev/null || true

echo "P: chroot ready at $MNT_ROOT (loop $LOOP_DEV)"
