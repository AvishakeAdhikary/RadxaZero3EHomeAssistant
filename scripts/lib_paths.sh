#!/usr/bin/env bash
# Shared path/variable definitions, sourced by orchestration scripts.
# Portable across WSL2 (interactive dev use) and a plain Linux CI runner (GitHub Actions) —
# NOT copied into the chroot.

HERE_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$HERE_LIB/.." && pwd)"
SCRIPTS_DIR="$HERE_LIB"
OUTPUT_DIR="$PROJECT_ROOT/output"

# BUILD_ROOT must be on a native Linux filesystem (loop-mount performance is unusable over
# WSL2's 9p bridge to /mnt/c) — resolution order: explicit override > WSL2 sudo user's home >
# CI runner temp dir > /tmp.
if [ -z "${BUILD_ROOT:-}" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ -d "/home/${SUDO_USER}" ]; then
    BUILD_ROOT="/home/${SUDO_USER}/radxa-ha-build"
  else
    BUILD_ROOT="${RUNNER_TEMP:-/tmp}/radxa-ha-build"
  fi
fi

BACKUP_IMG="$BUILD_ROOT/backup/radxa-original-readonly.img"
WORK_IMG="$BUILD_ROOT/work/radxa-work.img"
MNT="/mnt/radxa"
MNT_CONFIG="$MNT/config"
MNT_EFI="$MNT/efi"
MNT_ROOT="$MNT/root"
LOOP_FILE="$BUILD_ROOT/work/loop-device.txt"
CHROOT_BUILD_DIR="build"   # relative to rootfs, i.e. $MNT_ROOT/build

# Back-compat aliases (older scripts in this repo may still reference these names)
WIN_PROJECT="$PROJECT_ROOT"
WIN_SCRIPTS="$SCRIPTS_DIR"

current_loop() {
  if [ -f "$LOOP_FILE" ]; then cat "$LOOP_FILE"; fi
}

# Translates a Windows-style path (C:\foo\bar.img) to its WSL2 mount equivalent
# (/mnt/c/foo/bar.img). Leaves already-POSIX paths untouched. Used only for the interactive
# prompt convenience — has no effect on a native Linux runner where users won't type such paths.
to_wsl_path() {
  local p="$1"
  if [[ "$p" =~ ^([A-Za-z]):[\\/](.*)$ ]]; then
    local drive rest
    drive="$(echo "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
    rest="${BASH_REMATCH[2]//\\//}"
    echo "/mnt/$drive/$rest"
  else
    echo "$p"
  fi
}
