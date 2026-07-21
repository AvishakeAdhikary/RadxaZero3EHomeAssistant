#!/usr/bin/env bash
# Top-level orchestrator: rebuilds the Home Assistant appliance image from a vendor Radxa
# Zero 3E Debian image, end to end. Run from WSL2 (or any Linux host, incl. CI) as root (sudo).
#
# Usage: sudo bash build_image.sh [--fresh]
#   --fresh   discard any existing work image and start over from the backup/original
#
# Interactive by default (prompts for the original image path and admin credentials). Fully
# non-interactive if ORIGINAL_IMG / TARGET_USER / TARGET_PASS are already set as env vars —
# this is how the GitHub Actions release workflow drives it without a terminal attached.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib_paths.sh"

if [ "$(id -u)" -ne 0 ]; then echo "E: run as root (sudo)"; exit 1; fi

FRESH_ARG="${1:-}"
mkdir -p "$BUILD_ROOT/notes" "$OUTPUT_DIR"

is_tty() { [ -t 0 ] && [ -t 1 ]; }

# --- Prompt 1: original image path ---------------------------------------------------------
# Note: --fresh only tells 10_setup_chroot.sh to recopy the mutable work image from the
# read-only backup — it does NOT require re-supplying the original vendor image. The backup
# already holds a full copy of it, so gating this prompt on --fresh (as an earlier version of
# this script did) would wrongly demand ORIGINAL_IMG on every --fresh rebuild even when a
# perfectly good backup already exists.
if [ -z "${ORIGINAL_IMG:-}" ]; then
  if [ -f "$BACKUP_IMG" ]; then
    if is_tty; then
      read -rp "Path to original Radxa .img file [Enter to reuse existing backup at $BACKUP_IMG]: " reply
      [ -n "$reply" ] && ORIGINAL_IMG="$(to_wsl_path "$reply")"
    fi
  else
    if is_tty; then
      while true; do
        read -rp "Path to the original Radxa Zero 3E .img file: " reply
        ORIGINAL_IMG="$(to_wsl_path "$reply")"
        if [ -f "$ORIGINAL_IMG" ]; then break; fi
        echo "  File not found: '$ORIGINAL_IMG' — check the path and try again."
      done
    else
      echo "E: no existing backup and not running interactively — set ORIGINAL_IMG"
      exit 1
    fi
  fi
fi

# --- Prompt 2: admin account credentials ----------------------------------------------------
if [ -z "${TARGET_USER:-}" ] || [ -z "${TARGET_PASS:-}" ]; then
  if is_tty; then
    while true; do
      read -rp "Keep the default admin account radxa/radxa@1234? [Y/n]: " ans
      case "$ans" in
        [Yy]|"")
          TARGET_USER="radxa"; TARGET_PASS="radxa@1234"
          break
          ;;
        [Nn])
          while true; do
            read -rp "  New username: " TARGET_USER
            if [[ "$TARGET_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then break; fi
            echo "  Invalid username — lowercase letters/digits/-/_ only, must start with a letter or underscore. Try again."
          done
          while true; do
            read -rsp "  New password: " TARGET_PASS; echo
            [ -n "$TARGET_PASS" ] && break
            echo "  Password cannot be empty. Try again."
          done
          break
          ;;
        *)
          echo "  Please answer 'y' or 'n'."
          ;;
      esac
    done
  else
    TARGET_USER="${TARGET_USER:-radxa}"
    TARGET_PASS="${TARGET_PASS:-radxa@1234}"
  fi
fi
export TARGET_USER TARGET_PASS

echo "P: admin account will be '$TARGET_USER'; image source: ${ORIGINAL_IMG:-<reusing existing backup>}"

# Keep .claude/secrets.local.json (git-ignored, local dev convenience only) in sync, best-effort.
SECRETS_FILE="$PROJECT_ROOT/.claude/secrets.local.json"
if [ -f "$SECRETS_FILE" ] && command -v python3 >/dev/null 2>&1; then
  python3 - "$SECRETS_FILE" "$TARGET_USER" "$TARGET_PASS" <<'PYEOF' 2>/dev/null || true
import json, sys
path, user, pw = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path) as f:
        data = json.load(f)
except Exception:
    data = {}
data.setdefault("device_admin", {})["username"] = user
data["device_admin"]["password"] = pw
data["device_admin"]["_comment"] = "Hardened admin account baked into the appliance image, replacing Radxa's default radxa/radxa + rock/rock accounts."
with open(path, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
PYEOF
fi

echo "=== [1/6] setup chroot ==="
bash "$HERE/10_setup_chroot.sh" $FRESH_ARG 2>&1 | tee "$BUILD_ROOT/notes/01-setup.log"

echo "=== [2/6] phase 1: headless/service/account hardening ==="
chroot "$MNT_ROOT" /usr/bin/env TARGET_USER="$TARGET_USER" TARGET_PASS="$TARGET_PASS" \
  /bin/bash "/$CHROOT_BUILD_DIR/20_phase1_headless.sh" 2>&1 | tee "$BUILD_ROOT/notes/02-phase1.log"

echo "=== [3/6] phase 2: remove desktop, install docker + HA supervisor prerequisites ==="
chroot "$MNT_ROOT" /bin/bash "/$CHROOT_BUILD_DIR/30_phase2_install_ha.sh" 2>&1 | tee "$BUILD_ROOT/notes/03-phase2.log"

echo "=== disk usage sanity check ==="
df -h "$MNT_ROOT" 2>&1 | tee -a "$BUILD_ROOT/notes/03-phase2.log"

echo "=== [4/6] teardown chroot ==="
bash "$HERE/90_teardown_chroot.sh" 2>&1 | tee "$BUILD_ROOT/notes/04-teardown.log"

echo "=== [5/6] zero free blocks (shrinks compressed output significantly) ==="
# deleted files leave stale data in now-free ext4 blocks; zeroing them first lets gzip compress
# the image down from ~7.5GB raw to under 1GB — also avoids re-attaching on top of a live mount.
command -v zerofree >/dev/null || apt-get install -y zerofree
LOOP_DEV="$(losetup -Pf --show "$WORK_IMG")"
sleep 1; udevadm settle 2>/dev/null || true
zerofree -v "${LOOP_DEV}p3" 2>&1 | tail -3 | tee "$BUILD_ROOT/notes/05-zerofree.log"
losetup -d "$LOOP_DEV"

echo "=== [6/6] compress and export finished image ==="
STAMP_NAME="radxa-zero3-homeassistant.img.gz"
gzip -c9 "$WORK_IMG" > "$OUTPUT_DIR/$STAMP_NAME"
sha256sum "$OUTPUT_DIR/$STAMP_NAME" | tee "$OUTPUT_DIR/$STAMP_NAME.sha256"

echo "=== build complete: $OUTPUT_DIR/$STAMP_NAME ==="
