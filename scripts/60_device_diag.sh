#!/usr/bin/env bash
# Diagnostic sweep — run over SSH against a live, booted device (not a build-time chroot).
# Read-only, makes no changes. Requires sshpass on the machine invoking this script.
#
# Usage: bash 60_device_diag.sh <host> [user] [password]
#   defaults: user=radxa, password read from .claude/secrets.local.json device_admin.password
set -uo pipefail
HOST="${1:?usage: 60_device_diag.sh <host> [user] [password]}"
USER_="${2:-radxa}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS="${3:-$(grep -A3 device_admin "$HERE/../.claude/secrets.local.json" 2>/dev/null | grep password | sed -E 's/.*: *"([^"]*)".*/\1/')}"

if [ -z "$PASS" ]; then echo "E: no password given and none found in secrets.local.json"; exit 1; fi

SSH="sshpass -p $PASS ssh -o StrictHostKeyChecking=accept-new ${USER_}@${HOST}"
REMOTE_SUDO="echo $PASS | sudo -S -p ''"

run() { $SSH "$1" 2>&1; }
run_sudo() { $SSH "$REMOTE_SUDO $1" 2>/dev/null; }

echo "=== uname / uptime / hostname ==="
run "uname -a; uptime; hostname"

echo; echo "=== disk usage ==="
run "df -h /"

echo; echo "=== failed systemd units ==="
run "systemctl --failed --no-pager"

echo; echo "=== key service status ==="
run "systemctl is-active ssh docker haos-agent ha-supervisor-install NetworkManager"

echo; echo "=== ha-supervisor-install status + journal ==="
run "systemctl status ha-supervisor-install.service --no-pager -l"
run_sudo "journalctl -u ha-supervisor-install -b --no-pager | tail -60"

echo; echo "=== docker containers ==="
run_sudo "docker ps -a"

echo; echo "=== HA web UI reachability ==="
run "curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 5 http://localhost:8123/"

echo; echo "=== apparmor ==="
run "cat /sys/module/apparmor/parameters/enabled"
run_sudo "aa-status | head -5"

echo; echo "=== machine-id (should be non-empty, unique) ==="
run "cat /etc/machine-id"

echo; echo "=== journal errors this boot (priority err+) ==="
run_sudo "journalctl -b -p err --no-pager"
