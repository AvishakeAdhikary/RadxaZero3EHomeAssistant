# Radxa Zero 3E → Home Assistant Appliance

![Home Assistant](https://design.home-assistant.io/images/brand/logo.png)
![Radxa Zero 3E Banner](https://radxa.com/zero/3e/banner_zero3e.webp)

Transforms the vendor Radxa Zero 3E Debian 12 (bookworm) desktop image into a minimal,
headless Home Assistant appliance with Supervisor (Add-ons, Backups), while preserving
100% of the vendor's board support (U-Boot, kernel, device tree, Wi-Fi/BT firmware).

**Base image**: built from the official `bookworm` KDE release on
[radxa-build/radxa-zero3 releases](https://github.com/radxa-build/radxa-zero3/releases)
(currently tag `rsdk-b1`, asset `radxa-zero3_bookworm_kde_b1.output_512.img.xz`). The original
`.img` is not tracked in this repository (download it from that release page, or let the
[release workflow](#building-a-release-via-github-actions) do it for you — see `.gitignore`);
everything needed to reproduce the transformation lives in `scripts/`.

Full investigation notes, findings, and rationale for every decision: [notes/INVESTIGATION.md](notes/INVESTIGATION.md).
Guidance for AI agents extending this project: [AGENTS.md](AGENTS.md).

**Validated on real hardware**: flashed via balenaEtcher and booted on an actual Radxa Zero 3E
— SSH, Docker, os-agent, AppArmor (10 profiles enforcing), USB audio/storage/serial kernel
support, and the full HA Supervisor + Core stack all confirmed working end to end (see "Known
gotchas" and "Hardware notes" below for what this surfaced and how it was handled).

## What this does

**Kept untouched (board support):** U-Boot/idbloader (lives in raw sectors before the first
GPT partition — never touched), kernel (`6.1.84-10-rk2410-nocsf`), device tree
(`rk3566-radxa-zero-3e.dtb`), all overlay files, `rsetup`/`u-boot-update` tooling, Wi-Fi/BT
(AIC8800) firmware + DKMS driver, NetworkManager, zram swap, the Rockchip hardware media/NPU
stack (kept per explicit choice — see below).

**Removed:** the entire desktop stack — KDE Plasma, KDE PIM (KMail, Akonadi, etc.), GNOME
Shell/GDM, Xorg + all video drivers, Firefox, Chromium, PipeWire/Wireplumber, CUPS printing,
Samba/AD-DC, dnsmasq. ~1170 packages removed, disk usage dropped from 5.4GB to 2.3GB (of a
7.0GB rootfs).

**Added:** Docker CE (official repo, not Debian's `docker.io`), `os-agent` v1.10.0,
`homeassistant-supervised` v4.0.1 (staged — see "First boot" below), AppArmor kernel cmdline
args, a hardened `radxa` admin account.

## First boot: what happens automatically

1. Radxa's `rsetup` first-boot flow runs: resizes the root partition to fill your SD card,
   regenerates unique SSH host keys, sets locale. (Patched to drop the default weak
   `radxa`/`radxa` + `rock`/`rock` accounts and the "only enable SSH if headless" heuristic —
   SSH is unconditionally enabled instead.)
2. Once the network comes up and Docker is running, `ha-supervisor-install.service` runs
   **once** — this is the piece that genuinely cannot be done in an offline build chroot
   (it needs a live Docker daemon and a real internet connectivity check against
   home-assistant.io). It installs the staged `homeassistant-supervised.deb`
   (`MACHINE=qemuarm-64 BYPASS_OS_CHECK=true`), which pulls and starts the actual Supervisor
   container plus, shortly after, the Home Assistant Core image itself (a few hundred MB —
   Core stays on a "preparing" landing page at port 8123 until that finishes).
3. **You may or may not have internet connected at first boot — both are handled.** The
   installer does a quick (~15s) connectivity check; if there's no internet yet, it exits and
   systemd automatically retries every 5 minutes, indefinitely, until it succeeds — no manual
   step needed once you do connect the network. Watch progress any time with:
   ```
   sudo systemctl status ha-supervisor-install.service
   sudo journalctl -u ha-supervisor-install -f
   ```
   To force an immediate retry rather than waiting for the next 5-minute window:
   `sudo systemctl restart ha-supervisor-install.service`.

## Login

- SSH: whatever username/password you chose at build time (default `radxa` / `radxa@1234` if
  you didn't change it — **change the password after first login regardless**, via `passwd`).
  For a local build, the credentials actually used are also recorded in
  `.claude/secrets.local.json` (git-ignored, local-only) under `device_admin`.
- Hostname: `homeassistant` (`ssh <user>@homeassistant.local` once mDNS/avahi resolves it).
- Once the Supervisor finishes installing, Home Assistant's web UI is on port 8123.
- **Starts automatically on power loss/reboot**: `docker.service` + `hassio-supervisor.service`
  are both enabled at boot (confirmed on real hardware — verified `enabled`+`active` after a
  cold reboot). Supervisor's own startup sequence then brings up Core and all its managed
  containers; you don't need to do anything for this to happen.

## Flashing

`output/radxa-zero3-homeassistant.img.gz` (with matching `.sha256`) is a gzip-compressed raw
disk image (~850MB compressed from a 7.5GB raw image — free blocks are explicitly zeroed with
`zerofree` before compression so it packs down well). Flash it to a microSD card (16GB
minimum, **32GB+ recommended** for Add-ons/Recorder/Backups headroom — the image itself is
small on disk; `resize_root` expands the partition to fill whatever card you use, on first boot).

```
# Windows: Raspberry Pi Imager or balenaEtcher both accept .img.gz directly ("custom image")
# Linux/WSL2 (decompress on the fly, no need to unpack first):
gzip -dc output/radxa-zero3-homeassistant.img.gz | sudo dd of=/dev/sdX bs=4M status=progress conv=fsync
```

Verify the checksum first: `sha256sum -c output/radxa-zero3-homeassistant.img.gz.sha256`.

## Rebuilding from scratch

Everything is scripted and idempotent — re-running reproduces the same result from the
original vendor image, never the original file itself. `build_image.sh` is the single entry
point for the whole pipeline:

```bash
# from WSL2 Ubuntu (or any Linux host), as root
sudo bash scripts/build_image.sh --fresh
```

It's **interactive by default** and will prompt you for two things, looping until it gets a
valid answer:
1. **Path to the original Radxa `.img` file.** On a repeat run it offers to reuse the backup
   from last time (just press Enter); on a first run, or with `--fresh`, it requires a path —
   accepts Windows-style paths too (`C:\Users\you\radxa.img` gets translated to
   `/mnt/c/Users/you/radxa.img` automatically under WSL2). Accepts a raw `.img`, or a
   `.img.xz`/`.img.gz` — decompressed automatically (detected by content, not filename).
2. **Whether to keep the default admin account** (`radxa`/`radxa@1234`) **or set your own**
   username/password. Username is validated (lowercase, starts with a letter/underscore);
   password just needs to be non-empty. Invalid input re-prompts rather than proceeding with
   something broken.

For non-interactive use (scripting a repeat build, or CI), set `ORIGINAL_IMG`, `TARGET_USER`,
`TARGET_PASS` as environment variables beforehand and both prompts are skipped automatically —
this is exactly how the [GitHub Actions release workflow](#building-a-release-via-github-actions)
drives it.

Under the hood this runs, in order: `10_setup_chroot.sh` (establish the backup from
`ORIGINAL_IMG` if given, mount + chroot prep) → `20_phase1_headless.sh` (disable desktop
services, set `multi-user.target`, fix SSH/account config, AppArmor cmdline) →
`30_phase2_install_ha.sh` (purge desktop packages, install Docker/os-agent, stage HA
Supervisor) → `90_teardown_chroot.sh` (clean `machine-id`, unmount) → `zerofree` the rootfs's
free blocks → `gzip -9` to `output/`.

Verification scripts (`40_verify_phase1.sh`, `50_verify_final.sh`) check expected state
(masked services, enabled units, package presence, disk usage) — useful after any manual
re-run or script edit, run against the still-mounted chroot before teardown.

## Building a release via GitHub Actions

`.github/workflows/release.yml` runs the exact same `build_image.sh` pipeline in CI and
publishes the result as a GitHub Release. **Manual trigger only** (`workflow_dispatch`) — it
never runs on push or PR, since a build downloads a multi-GB image and takes a while.

To run it: Actions tab → "Build and publish release image" → "Run workflow", fill in:
- **release_tag** (required) — e.g. `v1.0.0`
- **original_image_url** — defaults to the current `rsdk-b1` release asset; override if Radxa
  publishes a newer build
- **target_username** / **target_password** — defaults to `radxa`/`radxa@1234`; whatever you
  set here ends up in a *public* release asset, so treat it accordingly (change the password
  after flashing regardless)

It runs on a standard `ubuntu-latest` runner: frees up disk space (removes preinstalled
toolchains the build doesn't need — dotnet, Android SDK, GHC — to make room for the ~8GB of
working images), installs `qemu-user-static`/`zerofree`, downloads the vendor image, runs the
build, and attaches `radxa-zero3-homeassistant.img.gz` + its checksum to a new release via
[softprops/action-gh-release](https://github.com/softprops/action-gh-release). Expect it to
take roughly 20–40 minutes; comfortably within the 6-hour job limit, and free for public
repositories (GitHub Actions minutes are metered only for private repos).

### Known gotchas this build hit (fixed, documented for future reference)
- **`task-rockchip` hard-`Depends` on `task-rockchip-xorg`** in Radxa's own packaging — they
  are **not** separable at the meta-package level. `30_phase2` purges the real desktop
  packages by name (not just the `task-*` wrappers, which turned out to be independently
  marked "manually installed" and survive a meta-package-only purge — the actual KDE/GNOME/
  Xorg/Firefox/Chromium packages needed an explicit ~140-package purge list) and then
  explicitly reinstalls the real hardware-acceleration packages (`librockchip-mpp1`,
  `rknpu2-rk356x`, `rockchip-udev`, V4L2/DRM libs, camera ISP, etc.) by name afterward,
  bypassing the Xorg-entangled meta-package.
- **`systemd-resolved`'s postinst breaks DNS mid-build** — it converts `/etc/resolv.conf` into
  a symlink to `/run/systemd/resolve/stub-resolv.conf`, which is never populated since resolved
  isn't actually running in the chroot. `30_phase2` re-asserts a real `resolv.conf` right
  before the steps that need network access (os-agent/Supervisor downloads).
- **Repeated `--fresh` reruns without tearing down first stack mounts** — each run attached a
  new loop device and mounted on top of the previous run's still-active mount, without
  detaching it. `10_setup_chroot.sh` now detects and cleans up any existing loop device for
  the work image before proceeding.
- **The Windows C: drive doesn't have room for an 8GB raw image** (and a naive `cp` across the
  WSL2↔Windows 9p filesystem bridge silently truncated to a *different* wrong size on each
  attempt, rather than erroring — root cause turned out to be disk space, not sparse-file
  handling). Fixed by zeroing free ext4 blocks (`zerofree`) before `gzip`, shrinking the
  deliverable to under 1GB.

### Found on real hardware (fixed after flashing + booting an actual device)
- **`rsetup-aic8800-reset@ttyS1.service` fails at every boot** — this board's shipped device
  tree doesn't expose UART1 as `/dev/ttyS1` at all (confirmed: the 8250 driver registers
  generic port slots but never binds one there; Wi-Fi over the *same* AIC8800 combo chip's
  SDIO interface works fine, so this is specifically the UART-attached Bluetooth HCI side).
  This is a **pre-existing Radxa packaging/DTB gap**, not something this build introduced —
  `rsetup-config-aic8800-ttys1` assumes an interface this board's base DTB doesn't enable.
  Rather than guessing at a device-tree overlay fix (real risk of hardware misconfiguration
  without board schematics) or disabling vendor hardware-enablement outright, `20_phase1` adds
  a `ConditionPathExists=/dev/%i` drop-in so the service **skips cleanly** when its
  prerequisite device isn't present, instead of failing — non-destructive, and it'll still
  work correctly if Radxa ships a DTB fix later. Net effect: no Bluetooth today (Wi-Fi
  unaffected), no more failed-unit noise.
- Everything else verified clean on hardware: `resize_root` correctly grew the partition to
  the SD card's actual size, AppArmor loaded 10 profiles all in enforce mode (confirming the
  kernel cmdline fix works), the hardened account/SSH/hostname config all matched what the
  build set, and the full Supervisor→Core install completed successfully end to end.

## Hardware notes — USB peripherals, NPU, boot logging

Checked directly on real hardware ahead of connecting a USB mic/hub/AI accelerator, so there
are no surprises later:

- **USB audio, storage, and serial**: all fully ready. Kernel confirms `CONFIG_SND_USB_AUDIO=m`,
  `CONFIG_USB_STORAGE=m`, `CONFIG_USB_SERIAL=m`, and the actual `snd-usb-audio.ko.xz` module is
  present — plugging in a USB microphone, flash drive, or a Zigbee/Z-Wave USB stick should just
  work (the kernel module auto-loads via udev on device insertion; no manual `modprobe` needed).
  The `radxa` (or your chosen) account is already in the `audio`/`video`/`plugdev`/`render`
  groups. Add-ons/Core get USB access via Supervisor's own device mapping regardless of host
  group membership, since Supervisor-managed containers run with broad device cgroup access.
- **USB hub**: no OS-level configuration needed (hubs are transparent to Linux) — the one thing
  software can't fix is power budget, so for a hub with several power-hungry devices, use a
  **self-powered** hub rather than relying on the board's own 5V rail.
- **No on-die NPU on this board — this is a hardware fact, not a bug.** Confirmed by querying
  `/proc/device-tree` directly on real hardware: there is no NPU node anywhere in this board's
  device tree, despite the kernel having `CONFIG_ROCKCHIP_RKNPU=y` compiled in (that's a
  generic RK356x-family kernel config option — the actual NPU silicon block is a
  RK3568/RK3588 differentiator; the Zero 3E's RK3566 doesn't have one). If you want local AI
  inference on this board, plan for either CPU-based inference (the 4×Cortex-A55 cores handle
  lightweight models — e.g. `whisper.cpp` tiny/base for speech-to-text — reasonably) or a
  USB-attached accelerator (Coral USB Accelerator, Hailo-8, etc.) — the USB subsystem is fully
  ready for that (see above).
- **PulseAudio D-Bus / BlueZ warnings in the logs are expected, not bugs in this build.** The
  Supervisor-managed `hassio_audio` container runs PulseAudio in "system mode" (an upstream HA
  design choice, not something this repo controls) which logs a `Failed to acquire
  org.pulseaudio.Server` D-Bus ownership warning on every boot — seen across HA Supervised
  installs generally, not specific to this board, and doesn't block actual audio I/O. Its
  BlueZ D-Bus timeout warning is a direct, expected consequence of the AIC8800/`ttyS1` gap
  above (BlueZ has no working Bluetooth adapter to report on).
- **Boot logging already persists across reboots by default** — `/var/log/journal` exists in
  the vendor image, so `journalctl`'s `Storage=auto` setting persists rather than staying
  volatile. `journalctl --list-boots` shows history going back to the image's original build
  date; `journalctl -b -1` (or any earlier boot index) reviews a previous boot's log after a
  power cycle, no extra setup required.

## Diagnosing a live device

`scripts/60_device_diag.sh <ip-address>` runs a read-only diagnostic sweep over SSH (failed
units, service status, Docker containers, HA UI reachability, AppArmor status, boot errors) —
useful any time something looks off after flashing. Reads the device password from
`.claude/secrets.local.json` by default.

## Layout

```
scripts/            build scripts (numbered = pipeline order; lib_paths.sh = shared config)
.github/workflows/   manual-trigger CI that runs the same pipeline and publishes a release
notes/               investigation findings and decisions
output/              final built image + checksum (git-ignored, not tracked — rebuild with
                     scripts/build_image.sh)
.claude/             local secrets (WSL sudo + device admin credentials) — git-ignored
AGENTS.md            guidance for AI agents (or humans) extending this project
LICENSE              MIT
```

## License

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 Avishake Adhikary
(avhishe.adhikary11@gmail.com).
