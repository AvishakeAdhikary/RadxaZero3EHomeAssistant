# AGENTS.md

Guidance for AI coding agents (and humans) working on this repository.

## What this project is

A build pipeline that transforms the vendor Radxa Zero 3E Debian 12 "bookworm" (KDE) image
into a minimal, headless Home Assistant appliance with Supervisor (Add-ons, Backups) — while
preserving 100% of the vendor's board support (U-Boot, kernel, device tree, Wi-Fi/BT
firmware). It is **not** a from-scratch OS build; it's a scripted chroot transformation of an
existing, working vendor image.

Read [README.md](README.md) and [notes/INVESTIGATION.md](notes/INVESTIGATION.md) before
changing anything — they document *why* every decision was made, not just what. Many things
that look removable at a glance (a "task-rockchip-xorg" package, a udev rule, a kernel cmdline
flag) turned out to be load-bearing for something non-obvious. Assume nothing is dead weight
until you've traced why it's there.

## Hard constraints — do not touch without a very good, verified reason

- **U-Boot / idbloader**: lives in raw sectors before the first GPT partition. No script in
  this repo writes there, ever. If you find yourself wanting to `dd` to a raw offset, stop and
  reconsider — you're almost certainly about to brick the bootloader.
- **Kernel, device tree, DTBOs**: never rebuild, patch, or replace these. The board-specific
  packages (`linux-image-radxa-zero3`, `u-boot-radxa-zero3`, `radxa-overlays-dkms`, etc.) are
  explicitly excluded from every purge list for a reason — check `20_phase1_headless.sh` and
  `30_phase2_install_ha.sh`'s comments before touching package lists.
- **Wi-Fi/BT firmware and DKMS** (`aic8800-firmware`, `radxa-system-config-aic8800-sdio-dkms`):
  keep. Removing these breaks the onboard Wi-Fi entirely (Bluetooth is already limited by a
  hardware/DTB gap — see below — don't make Wi-Fi collateral damage while "fixing" that).
- **`rsetup`/`u-boot-update` tooling**: this is Radxa's own first-boot/overlay-management
  mechanism. We patch `/config/before.txt` surgically (a few `sed` deletions), we don't replace
  the mechanism.

## Architecture

```
scripts/lib_paths.sh          shared path resolution — portable across WSL2 dev and CI runners
scripts/10_setup_chroot.sh    mount the work image, chroot prep, binfmt, resolv.conf, policy-rc.d
scripts/20_phase1_headless.sh runs INSIDE the chroot: disable desktop services, harden accounts,
                               AppArmor cmdline, rsetup patch — no packages removed here
scripts/30_phase2_install_ha.sh runs INSIDE the chroot: purge desktop packages, install
                               Docker/os-agent, stage the HA Supervisor installer
scripts/90_teardown_chroot.sh clean machine-id, unmount everything
scripts/build_image.sh        orchestrator — the single entry point; prompts interactively for
                               the source image + admin credentials, or reads them from env vars
                               (ORIGINAL_IMG / TARGET_USER / TARGET_PASS) for non-interactive/CI use
scripts/40_verify_phase1.sh   post-phase-1 sanity check (re-run against a still-mounted chroot)
scripts/50_verify_final.sh    post-phase-2 sanity check
scripts/60_device_diag.sh     read-only SSH diagnostic sweep against a *booted* device
```

The chroot is aarch64 (the board is ARM), the build host is typically x86_64 — this works via
`qemu-user-static`'s binfmt registration (`systemd-binfmt`), which `10_setup_chroot.sh` sets up.
`chroot` itself, not `systemd-nspawn` or `docker run` — there is no live init system inside the
chroot, which is why `20_phase1_headless.sh`/`30_phase2_install_ha.sh` use `systemctl
enable/disable/mask` (works offline — systemd detects it's not PID 1 and just manages symlinks)
and why `30_phase2` installs a `policy-rc.d` shim so package postinst scripts don't try to
actually start daemons.

**The one thing that genuinely cannot happen inside the build chroot**: anything needing a
*live* Docker daemon or real internet connectivity (i.e., actually running
`homeassistant-supervised`'s installer). That's why it's staged as a `.deb` plus a systemd
oneshot unit (`ha-supervisor-install.service`) that runs on the device's real first boot
instead — see the "First boot" section in README.md.

## How to build

```bash
sudo bash scripts/build_image.sh --fresh
```

Interactive by default — prompts for the source `.img` path and admin credentials (validated,
loops on bad input). For non-interactive use (CI, or scripting a repeat build), set
`ORIGINAL_IMG`, `TARGET_USER`, `TARGET_PASS` as env vars and it skips straight past the
prompts — this is exactly what `.github/workflows/release.yml` does.

Output: `output/radxa-zero3-homeassistant.img.gz` + `.sha256`. The build ends with a mandatory
integrity self-check (re-decompresses its own output and spot-checks a few critical first-boot
files are present and non-zero) — a corrupted build deletes its own output and exits non-zero
instead of shipping silently. See "A rare, non-deterministic build corruption" in
notes/INVESTIGATION.md before removing or weakening this check; it exists because that exact
failure mode was observed once with no other symptom (correct exit code, correct file size,
zeroed content).

## Testing changes

There's no unit-test suite — this is infrastructure-as-shell-scripts operating on a real disk
image. Verification is:
1. Run the build (or an individual phase script against an already-mounted chroot — each
   numbered script documents its own invocation in its header comment).
2. Run `scripts/40_verify_phase1.sh` / `scripts/50_verify_final.sh` before tearing down.
3. **Actually flash and boot it on real hardware before considering a change done.** Multiple
   issues in this project's history (task-package dependency entanglement, a DNS-breaking
   `systemd-resolved` postinst, a boot-time service failure caused by a vendor DTB gap) were
   *only* visible after flashing and booting — chroot-time checks alone missed them. If you
   don't have hardware access, say so explicitly rather than claiming a fix is verified.
4. Use `scripts/60_device_diag.sh <ip>` against a live device to check service status, Docker
   containers, boot errors, USB/audio/NPU state, etc.

## Known dead ends (don't re-attempt these)

- **Purging `task-rockchip-xorg` alone to remove just the desktop, keeping hardware
  acceleration**: doesn't work. `task-rockchip` hard-`Depends` on `task-rockchip-xorg` in
  Radxa's own packaging — removing one takes down the meta-package tree for the other. The
  fix that works: purge the real desktop packages by explicit name, then reinstall the real
  hardware-acceleration packages by name afterward (see `30_phase2_install_ha.sh`).
- **Trusting `apt-get purge <meta-package> && apt-get autoremove` to remove a desktop
  environment**: on this image, KDE/GNOME/Xorg were independently marked "manually installed"
  in the original vendor image, not merely pulled in as automatic dependencies of the
  meta-packages. Autoremove alone does nothing to them. You need the explicit package list.
- **Fixing the AIC8800 Bluetooth HCI failure via a device-tree overlay**: investigated and
  deliberately not attempted. This board's shipped DTB never exposes UART1 as `/dev/ttyS1` at
  all (confirmed via `dmesg`/`/proc/device-tree` on real hardware) — Wi-Fi over the same combo
  chip's SDIO interface works fine, so the chip and driver aren't the problem. Guessing at an
  overlay without board schematics risks real hardware misconfiguration. The applied fix is a
  `ConditionPathExists=/dev/%i` systemd drop-in so the failing service skips cleanly instead of
  erroring — it costs nothing if Radxa ships a DTB fix later, and risks nothing now.
- **Expecting an on-die NPU**: this board's SoC (RK3566) has no NPU at all — confirmed by an
  empty `/proc/device-tree` NPU query on real hardware, despite the kernel having
  `CONFIG_ROCKCHIP_RKNPU=y` compiled in (a generic RK356x-family kernel config item; the actual
  hardware block is a differentiator reserved for RK3568/RK3588). Local AI workloads on this
  board mean CPU inference or a USB-attached accelerator — there is no software fix for missing
  silicon.

## Conventions

- Numbered scripts (`10_`, `20_`, ...) run in pipeline order; `lib_*.sh` files are shared
  libraries, sourced not executed.
- Every destructive/risky step gets a comment explaining *why*, not just *what* — match that
  style. A future reader (agent or human) should be able to tell from the comment alone
  whether it's safe to change.
- Prefer `systemctl mask`/drop-in overrides over editing vendor-shipped unit files directly —
  survives package upgrades, and is easy to spot/revert.
- When something surprises you during investigation (a dependency you didn't expect, a
  service that silently no-ops, a hardware limitation), verify it on the live device before
  writing a fix — don't guess from static analysis alone. This codebase has a specific history
  of static-analysis assumptions turning out wrong once actually tested (see "Known dead
  ends" above).

## License / attribution

MIT licensed (see [LICENSE](LICENSE)). Original project by Avishake Adhikary
(avhishe.adhikary11@gmail.com). If you fork or substantially extend this, keep the attribution
in place per the license terms.
