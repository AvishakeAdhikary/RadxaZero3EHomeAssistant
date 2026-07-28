#!/usr/bin/env bash
# Build a Radxa ZERO 3E bootable Armbian image, from a URL or a local file.
#
#   sudo bash scripts/fix_armbian_for_zero3e.sh                 # all defaults
#   sudo bash scripts/fix_armbian_for_zero3e.sh --source <path|url> --donor <path> --output <path>
#   sudo bash scripts/fix_armbian_for_zero3e.sh --source armbian-minimal --no-gz
#
# Produces exactly two artifacts (both git-ignored):
#   armbian-zero3-output.img      raw image
#   armbian-zero3-output.img.gz   same image, gzipped - balenaEtcher flashes this directly
#
#
# WHY THE STOCK IMAGE DOES NOT BOOT A ZERO 3E
# -------------------------------------------
# Armbian ships ONE image for the merged `radxa-zero3` target, covering both the ZERO 3W (Wi-Fi,
# no Ethernet) and the ZERO 3E (Ethernet, no Wi-Fi). Two things in it are biased toward the 3W and
# both fail before any console exists, which is why an unpatched card leaves the board sitting at a
# solid green LED with nothing on HDMI:
#
#   1. DDR INIT BLOB. The Rockchip TPL that runs first out of the BootROM and brings up LPDDR4 is
#      rkbin `ddr-v1.21` (2024-01-20) in Armbian 26.2.1 and 26.2.5 alike. Radxa's own image for
#      this board ships `ddr-v1.23` (2024-09-03). DRAM init happens before any UART or HDMI output
#      is possible, so a failure there is completely silent. We splice in the v1.23 blob harvested
#      from a Radxa image known to boot the target board, keeping Armbian's own SPL beside it (the
#      SPL must stay Armbian's - it is what loads Armbian's u-boot.itb). Both blobs are 59392
#      bytes, so this is like-for-like. Confirmed on hardware: this is what made the board boot.
#
#      NOTE ON WHY A DONOR IMAGE IS STILL REQUIRED: rkbin upstream does not carry v1.23 at all -
#      it has v1.10, v1.20 and v1.25 only (checked against the rockchip-linux/rkbin tree). v1.23
#      appears to be a Radxa vendor build. v1.25 is newer but UNVERIFIED on this board, and since
#      v1.23 is the version proven to boot it, the script does not silently substitute it.
#
#   2. U-BOOT FIT DEFAULT CONFIG. Armbian's u-boot.itb carries two control device trees -
#      config-1 (`radxa,zero-3w`) and config-2 (`radxa,zero-3e`) - and chooses at runtime by
#      reading SARADC channel 1 (3W ~230-270, 3E ~400-450; U-Boot board/radxa/zero3-rk3566).
#      `default` is config-1, so ANY failure of that ADC probe silently lands a 3E on the 3W tree,
#      which enables a non-existent eMMC as mmc0 and has no Ethernet at all. We repoint the
#      default at config-2; runtime detection still wins whenever it works.
#
# NOT the problem, despite the Armbian forum thread on this exact build: the initramfs is not
# missing ext4/MMC drivers. This kernel has CONFIG_EXT4_FS=y, CONFIG_MMC_BLOCK=y,
# CONFIG_MMC_DW_ROCKCHIP=y and CONFIG_EFI_PARTITION=y built in, so mounting root needs no modules
# whatsoever. The initramfs is left untouched deliberately.
#
#
# ON --source AND THE HOME ASSISTANT IMAGE
# ----------------------------------------
# The image this project is built on - Armbian_26.2.1_Radxa-zero3_trixie_vendor_6.1.115-
# homeassistant.img - has Home Assistant Supervisor preinstalled but is NOT published on any
# Armbian mirror (verified: 404 on dl.armbian.com, imola.armbian.com, mirrors.dotsrc.org and
# github.com/armbian/os; the archive index lists only _minimal and _*_desktop variants). It is a
# custom appliance build. So the default source is the local copy, and `--source` accepts a URL
# only for the stock variants that really are downloadable.
#
# Named shortcuts for --source:
#   armbian-minimal    Armbian 26.2.1 trixie vendor 6.1.115 minimal  (verified downloadable)
#   armbian-latest     Armbian 26.2.5 resolute vendor 6.1.115 minimal
# Either of those gives a bootable ZERO 3E but WITHOUT Home Assistant.
#
#
# DISK LAYOUT / FREE SPACE
# ------------------------
# Nothing is added here for growing the filesystem: Armbian's own
# armbian-resize-filesystem.service is already enabled via basic.target.wants and on first boot
# expands the last partition to 99% of the card (1% spare for wear levelling on >8GiB media) and
# runs resize2fs. The script only asserts that it is still enabled and that nothing has left a
# /root/.no_rootfs_resize opt-out behind.
#
# LOGGING
# -------
# Stock Armbian enables armbian-ramlog, which mounts /var/log as a 50M tmpfs and only rsyncs it
# to disk on a CLEAN shutdown, so a hang or a power cut loses everything. That stays disabled and
# journald is switched to persistent storage with bounded size, so logs survive reboots and live
# on the card's now-plentiful free space. The heavyweight boot-diag tracer used while debugging the
# no-boot fault is removed (and actively stripped if the source image still carries it).
#
# The tracer's removal also fixes a real problem it caused. On the card pulled after a successful
# run, the journal shows "systemd-journald.service: Watchdog timeout (limit 3min)!" followed by a
# SIGABRT, plus containerd "context deadline exceeded" and vnstat taking 34s to write its DB --
# all symptoms of the SD card being saturated. The tracer ran `sync` every 2 seconds, which forces
# a full ext4 journal commit each time; combined with the debug journald settings it used
# (SyncIntervalSec=5s, Compress=no, rate limiting off) that was enough to stall journald past its
# watchdog. The settings below are the gentle production versions: default 5-minute sync interval,
# compression on, rate limiting left at systemd's defaults.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

MIRROR="https://imola.armbian.com/dl/radxa-zero3/archive"
URL_MINIMAL="$MIRROR/Armbian_26.2.1_Radxa-zero3_trixie_vendor_6.1.115_minimal.img.xz"
URL_LATEST="$MIRROR/Armbian_26.2.5_Radxa-zero3_resolute_vendor_6.1.115_minimal.img.xz"

SOURCE=""
DONOR="$ROOT/radxa-work.img"
OUT="$ROOT/armbian-zero3-output.img"
MAKE_GZ=1
CACHE="$ROOT/.download-cache"

while [ $# -gt 0 ]; do
  case "$1" in
    --source) SOURCE="$2"; shift 2 ;;
    --donor)  DONOR="$2";  shift 2 ;;
    --output) OUT="$2";    shift 2 ;;
    --no-gz)  MAKE_GZ=0;   shift ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "E: unknown argument '$1'"; exit 1 ;;
  esac
done

# default source: whichever proven local copy exists, newest-first preference
if [ -z "$SOURCE" ]; then
  for cand in \
    "$ROOT/test-image.img" \
    "$HOME/Downloads/Armbian_26.2.1_Radxa-zero3_trixie_vendor_6.1.115-homeassistant.img" \
    "/mnt/c/Users/$(logname 2>/dev/null || echo nobody)/Downloads/Armbian_26.2.1_Radxa-zero3_trixie_vendor_6.1.115-homeassistant.img.xz"
  do
    [ -f "$cand" ] && { SOURCE="$cand"; break; }
  done
  [ -n "$SOURCE" ] || SOURCE=armbian-minimal
fi
case "$SOURCE" in
  armbian-minimal) SOURCE="$URL_MINIMAL" ;;
  armbian-latest)  SOURCE="$URL_LATEST"  ;;
esac

if [ "$(id -u)" -ne 0 ]; then echo "E: run as root (sudo)"; exit 1; fi
for t in mkimage dtc fdtget python3 strings blkid e2fsck resize2fs; do
  command -v "$t" >/dev/null || { echo "E: missing '$t' (apt install u-boot-tools device-tree-compiler binutils util-linux e2fsprogs)"; exit 1; }
done
command -v zerofree >/dev/null || { echo "P: installing zerofree"; apt-get install -y -qq zerofree >/dev/null; }

WORK="$(mktemp -d)"
MOUNTED=0; LOOP=""
cleanup() {
  [ "$MOUNTED" = 1 ] && umount "$WORK/mnt" 2>/dev/null
  [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
  rm -rf "$WORK"
  return 0
}
trap cleanup EXIT

echo "P: source $SOURCE"
echo "P: donor  $DONOR"
echo "P: output $OUT"
[ -f "$DONOR" ] || { echo "E: donor image not found: $DONOR (needed for the ddr-v1.23 blob)"; exit 1; }

# ---------------------------------------------------------------------------------------------
echo
echo "=== [1/7] obtain source image ==="
mkdir -p "$CACHE"
case "$SOURCE" in
  http://*|https://*)
    FNAME="$(basename "${SOURCE%%\?*}")"
    LOCAL="$CACHE/$FNAME"
    if [ -s "$LOCAL" ]; then
      echo "   using cached $LOCAL"
    else
      echo "   downloading $FNAME"
      curl -fL --retry 3 --retry-delay 2 -o "$LOCAL.part" "$SOURCE"
      mv -f "$LOCAL.part" "$LOCAL"
    fi
    SRC_FILE="$LOCAL"
    ;;
  *)
    [ -f "$SOURCE" ] || { echo "E: source not found: $SOURCE"; exit 1; }
    SRC_FILE="$SOURCE"
    ;;
esac

rm -f "$OUT"
case "$SRC_FILE" in
  *.xz) echo "   decompressing .xz -> $(basename "$OUT")"; xz -t "$SRC_FILE"; xz -dc "$SRC_FILE" > "$OUT" ;;
  *.gz) echo "   decompressing .gz -> $(basename "$OUT")"; gzip -t "$SRC_FILE"; gzip -dc "$SRC_FILE" > "$OUT" ;;
  *)    echo "   copying raw image -> $(basename "$OUT")";  cp "$SRC_FILE" "$OUT" ;;
esac
[ -s "$OUT" ] || { echo "E: produced an empty image"; exit 1; }
echo "   $(stat -c%s "$OUT") bytes"

# --- Rockchip RKNS idbloader helpers ---------------------------------------------------------
# Layout: 512-byte RKNS header at image sector 64, then the stages. Entry table starts at header
# offset 0x78, stride 0x58: u16 sector, u16 sector count, ..., sha256 of the stage at +0x18.
extract_stage() {  # <image> <stage 0|1> <outfile>
  python3 - "$1" "$2" "$3" <<'PY'
import sys, struct, hashlib
img, idx, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
with open(img, 'rb') as f:
    f.seek(64*512); hdr = f.read(512)
    if hdr[:4] != b'RKNS': sys.exit("E: no RKNS header at sector 64 of " + img)
    off = 0x78 + idx*0x58
    sec, cnt = struct.unpack('<HH', hdr[off:off+4])
    want = hdr[off+0x18:off+0x38]
    if cnt == 0: sys.exit(f"E: stage {idx} is empty")
    f.seek((64+sec)*512); data = f.read(cnt*512)
if hashlib.sha256(data).digest() != want:
    sys.exit(f"E: stage {idx} sha256 mismatch - {img} is damaged")
open(out, 'wb').write(data)
print(f"   stage{idx}: {cnt} sectors / {len(data)} bytes, sha256 verified")
PY
}

echo
echo "=== [2/7] harvest boot stages ==="
extract_stage "$OUT"   0 "$WORK/armbian_ddr.bin"
extract_stage "$OUT"   1 "$WORK/armbian_spl.bin"
extract_stage "$DONOR" 0 "$WORK/donor_ddr.bin"
ddrver() { strings -n 6 "$1" | grep -oE 'ddr-v[0-9.]+-[0-9a-f]+' | head -1; }
echo "   source DDR: $(ddrver "$WORK/armbian_ddr.bin")"
echo "   donor  DDR: $(ddrver "$WORK/donor_ddr.bin")  ($(basename "$DONOR"))"
[ "$(stat -c%s "$WORK/donor_ddr.bin")" = "$(stat -c%s "$WORK/armbian_ddr.bin")" ] \
  || { echo "E: donor DDR blob is a different size - refusing to splice"; exit 1; }
case "$(ddrver "$WORK/donor_ddr.bin")" in
  ddr-v1.2[3-9]*) ;;
  *) echo "W: donor DDR is $(ddrver "$WORK/donor_ddr.bin"); v1.23+ is what is proven on this board" ;;
esac

echo
echo "=== [3/7] rebuild idbloader: donor DDR init + Armbian SPL ==="
mkimage -n rk3568 -T rksd -d "$WORK/donor_ddr.bin:$WORK/armbian_spl.bin" "$WORK/idbloader.img" >/dev/null
dd if="$WORK/idbloader.img" of="$OUT" bs=512 seek=64 conv=notrunc,fsync status=none
echo "   written to sector 64"

echo
echo "=== [4/7] point the u-boot FIT default at the ZERO 3E config ==="
# The FIT header is 4096 bytes with EXTERNAL data: every image's data-offset is relative to
# ALIGN(fdt_totalsize,4). Repacking with fdtput shrinks the header and silently invalidates all of
# those offsets, so patch the property value in place - "config-1"/"config-2" are the same length,
# so nothing moves and every embedded sha256 stays valid.
dd if="$OUT" bs=512 skip=16384 count=8 of="$WORK/fit.dtb" status=none
python3 - "$WORK/fit.dtb" <<'PY'
import sys, struct
p = sys.argv[1]
d = bytearray(open(p, 'rb').read())
magic, total, off_struct, off_strings = struct.unpack('>4I', d[0:16])
size_struct = struct.unpack('>I', d[36:40])[0]
if magic != 0xd00dfeed: sys.exit("E: no FIT found at sector 16384")
def cstr(b, o): return b[o:b.index(b'\0', o)].decode()
i, end, path, hit = off_struct, off_struct + size_struct, [], None
while i < end:
    tok = struct.unpack('>I', d[i:i+4])[0]; i += 4
    if tok == 1:
        n = cstr(d, i); path.append(n); i += len(n) + 1; i = (i + 3) & ~3
    elif tok == 2:
        path.pop()
    elif tok == 3:
        ln, nameoff = struct.unpack('>II', d[i:i+8]); i += 8
        if path and path[-1] == 'configurations' and cstr(d, off_strings + nameoff) == 'default':
            hit = (i, ln, bytes(d[i:i+ln]))
        i += ln; i = (i + 3) & ~3
    elif tok == 9:
        break
if not hit: sys.exit("E: /configurations/default not found")
off, ln, cur = hit
new = b'config-2\0'
if cur == new:
    print("   already config-2 (ZERO 3E)"); raise SystemExit
if ln != len(new): sys.exit(f"E: unexpected default value {cur!r}")
d[off:off+ln] = new
open(p, 'wb').write(d)
old = cur.rstrip(b'\0').decode()
print(f"   default {old} -> config-2 (Radxa ZERO 3E)")
PY
dd if="$WORK/fit.dtb" of="$OUT" bs=512 seek=16384 conv=notrunc,fsync status=none

echo
echo "=== [5/7] rootfs: boot env, logging, resize ==="
LOOP="$(losetup --find --show --partscan "$OUT")"
sleep 1; partx -a "$LOOP" 2>/dev/null || true
MP="$WORK/mnt"; mkdir -p "$MP"
mount "${LOOP}p1" "$MP"; MOUNTED=1

ENVF="$MP/boot/armbianEnv.txt"
[ -f "$ENVF" ] || { echo "E: no /boot/armbianEnv.txt - is this an Armbian image?"; exit 1; }

# Edit keys in place rather than rewriting: the correct fdtfile, overlay set and extra kernel args
# differ between Armbian's vendor (6.1.x) and current/edge (mainline) builds, and clobbering them
# is how a bootable image becomes an unbootable one.
setkey() {
  if grep -q "^$1=" "$ENVF"; then sed -i "s|^$1=.*|$1=$2|" "$ENVF"
  else printf '%s=%s\n' "$1" "$2" >> "$ENVF"; fi
}
delkey() { sed -i "/^$1=/d" "$ENVF"; }

setkey verbosity 1        # production-quiet; journald keeps the real record on disk
setkey console both       # keep a console on HDMI tty1 as well as UART
delkey earlycon           # debug-only, was needed while chasing the no-boot fault

# Prefer a dedicated 3E device tree when the kernel ships one (mainline calls it
# rk3566-radxa-zero-3e.dtb); the vendor kernel only has the merged rk3566-radxa-zero3.dtb.
CUR_FDT="$(sed -n 's/^fdtfile=//p' "$ENVF" | head -1)"
if [ -e "$MP/boot/dtb/rockchip/rk3566-radxa-zero-3e.dtb" ]; then
  CUR_FDT=rockchip/rk3566-radxa-zero-3e.dtb
elif [ -n "$CUR_FDT" ] && [ ! -e "$MP/boot/dtb/$CUR_FDT" ]; then
  echo "W: fdtfile=$CUR_FDT is missing from the image; falling back"
  CUR_FDT=rockchip/rk3566-radxa-zero3.dtb
fi
setkey fdtfile "$CUR_FDT"
echo "   fdtfile  = $CUR_FDT"

# Only meaningful for the merged vendor DTB, which leaves the 3W's SDIO Wi-Fi and uart1 enabled.
if [ "$CUR_FDT" = "rockchip/rk3566-radxa-zero3.dtb" ] \
   && [ -e "$MP/boot/dtb/rockchip/overlay/radxa-zero3-disabled-wireless.dtbo" ]; then
  setkey overlays radxa-zero3-disabled-wireless
  echo "   overlays = radxa-zero3-disabled-wireless"
fi

UUID="$(blkid -s UUID -o value "${LOOP}p1")"
setkey rootdev "UUID=$UUID"
echo "   rootdev  = UUID=$UUID"
chmod 644 "$ENVF"

# `defaults,,commit=120` - the empty option is an unexpanded-variable artifact of the Armbian build
sed -i 's|defaults,,commit=120|defaults,noatime,commit=120|' "$MP/etc/fstab"

# --- strip the debug-era boot tracer, if this source image still carries it -------------------
STRIPPED=0
for f in \
  "$MP/usr/local/sbin/boot-diag.sh" \
  "$MP/etc/systemd/system/boot-diag.service" \
  "$MP/etc/systemd/system/boot-diag-final.service" \
  "$MP/etc/systemd/system/sysinit.target.wants/boot-diag.service" \
  "$MP/etc/systemd/system/multi-user.target.wants/boot-diag-final.service"
do
  [ -e "$f" ] && { rm -f "$f"; STRIPPED=1; }
done
rm -rf "$MP/var/log/boot-diag"
[ "$STRIPPED" = 1 ] && echo "   boot-diag tracer removed" || echo "   boot-diag tracer: not present"

# --- disable units for hardware a ZERO 3E does not have --------------------------------------
# aic-bluetooth.service drives the AIC8800 Wi-Fi/BT combo, which only exists on the ZERO 3W. On a
# 3E it is the single unit that actually lands in `systemctl --failed` every boot: the kernel logs
# "aicbsp: aicbsp_set_subsys, fail to set AIC_BLUETOOTH power state to 1" and the unit gives up.
# Verified against a real boot captured off the flashed card.
for u in aic-bluetooth.service; do
  if [ -e "$MP/usr/lib/systemd/system/$u" ] || [ -e "$MP/lib/systemd/system/$u" ]; then
    rm -f "$MP/etc/systemd/system/multi-user.target.wants/$u"
    ln -sf /dev/null "$MP/etc/systemd/system/$u"      # mask
    echo "   $u disabled+masked (no AIC8800 on a ZERO 3E)"
  fi
done

# --- logging: /var/log really on disk, journald persistent but bounded -----------------------
if [ -f "$MP/etc/default/armbian-ramlog" ]; then
  sed -i 's/^ENABLED=.*/ENABLED=false/' "$MP/etc/default/armbian-ramlog"
fi
rm -f "$MP/etc/systemd/system/sysinit.target.wants/armbian-ramlog.service"
ln -sf /dev/null "$MP/etc/systemd/system/armbian-ramlog.service"   # mask
mkdir -p "$MP/etc/systemd/journald.conf.d" "$MP/var/log/journal"
cat > "$MP/etc/systemd/journald.conf.d/99-persistent.conf" <<'JCONF'
# Keep logs across reboots. Stock Armbian puts /var/log on a 50M tmpfs (armbian-ramlog) and only
# flushes on a clean shutdown, so an unexpected reset loses the evidence. The card has room.
[Journal]
Storage=persistent
Compress=yes
SystemMaxUse=256M
SystemMaxFileSize=32M
MaxRetentionSec=1month
JCONF
echo "   armbian-ramlog disabled+masked; journald persistent (max 256M)"

# --- first-boot filesystem expansion (Armbian's own service; just assert it is armed) ---------
RESIZE_UNIT=""
for p in "$MP/usr/lib/systemd/system/armbian-resize-filesystem.service" \
         "$MP/lib/systemd/system/armbian-resize-filesystem.service"; do
  [ -e "$p" ] && { RESIZE_UNIT="${p#$MP}"; break; }
done
if [ -n "$RESIZE_UNIT" ]; then
  mkdir -p "$MP/etc/systemd/system/basic.target.wants"
  ln -sf "$RESIZE_UNIT" "$MP/etc/systemd/system/basic.target.wants/armbian-resize-filesystem.service"
  rm -f "$MP/root/.no_rootfs_resize" "$MP/root/.rootfs_resize"
  echo "   armbian-resize-filesystem armed (expands to 99% of the card on first boot)"
else
  echo "W: armbian-resize-filesystem.service not found - the rootfs will NOT auto-expand"
fi

# --- sanity: everything boot.cmd reaches for must exist --------------------------------------
# -L as well as -e: the .wants entries are symlinks to absolute in-image paths, which do not
# resolve from the build host, so -e alone would wrongly call a correct symlink missing.
for f in boot/boot.scr boot/uInitrd "boot/dtb/$CUR_FDT" \
         etc/systemd/system/basic.target.wants/armbian-resize-filesystem.service; do
  [ -e "$MP/$f" ] || [ -L "$MP/$f" ] || { echo "E: missing $f"; exit 1; }
done
echo "   --- armbianEnv.txt ---"; sed 's/^/     /' "$ENVF"

sync
umount "$MP"; MOUNTED=0

echo
echo "=== [6/7] zero free blocks (so the .gz is small) ==="
e2fsck -fp "${LOOP}p1" >/dev/null 2>&1 || true
zerofree -v "${LOOP}p1" 2>&1 | tail -1
losetup -d "$LOOP"; LOOP=""

echo
echo "=== [7/7] verify + compress ==="
echo -n "   idbloader  : "
dd if="$OUT" bs=512 skip=64 count=16320 status=none | strings -n 6 \
  | grep -oE 'ddr-v[0-9.]+-[0-9a-f]+|U-Boot SPL 20[^ ]*' | sort -u | tr '\n' ' '; echo
dd if="$OUT" bs=512 skip=16384 count=8 status=none > "$WORK/chk.dtb"
echo "   FIT default: $(fdtget "$WORK/chk.dtb" /configurations default)"
VL="$(losetup --find --show --partscan "$OUT")"; sleep 1; partx -a "$VL" 2>/dev/null || true
if e2fsck -fn "${VL}p1" >/dev/null 2>&1; then echo "   filesystem : clean"; else echo "   filesystem : E2FSCK REPORTED ERRORS"; fi
losetup -d "$VL"

if [ "$MAKE_GZ" = 1 ]; then
  echo "   gzipping (this takes a few minutes)..."
  rm -f "$OUT.gz"
  gzip -9c "$OUT" > "$OUT.gz"
  gzip -t "$OUT.gz"
  echo "   $(basename "$OUT").gz  $(stat -c%s "$OUT.gz") bytes (verified)"
fi

echo
echo "P: done"
if [ "$MAKE_GZ" = 1 ]; then ls -l "$OUT" "$OUT.gz"; else ls -l "$OUT"; fi
