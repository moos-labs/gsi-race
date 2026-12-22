#!/usr/bin/env bash
# Shared helpers. Source after pins.env.
set -euo pipefail

log() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die() { DIE_REASON="$*"; log "FAIL: $*"; exit 1; }

WORK="${ROM_WORK:-${RUNNER_TEMP:-/tmp}/romtest}"
mkdir -p "$WORK"

# Milestones: one line per stage, appended to $OUT/milestones.txt and printed, so a partial
# log or the uploaded artifact says exactly how far a pass got. Stage budgets make a hang
# fail fast with the stage named, instead of sitting inside one long boot wait.
milestone() { # outdir name [detail]
  local out=$1 name=$2 detail=${3:-} line
  line="$(date -u '+%Y-%m-%dT%H:%M:%SZ') ${name}${detail:+ ${detail}}"
  printf '%s\n' "$line" | tee -a "$out/milestones.txt" >&2
  # Guest-side clock beside the host clock. The console's own [seconds] prefix is the
  # only measure of how long the guest itself has been up, so a 796s boot can be read as
  # slow rather than stuck, and before/after comparisons have a guest baseline.
  local phase=base_or_recovery start=0 partial guest=unobserved total
  if [ -s "$out/image-serial-offset.txt" ]; then
    phase=flashed_image
    start=$(cat "$out/image-serial-offset.txt" 2>/dev/null || echo 0)
  fi
  total=$(stat -c %s "$out/serial.log" 2>/dev/null || echo 0)
  if [ "${total:-0}" -gt "${start:-0}" ]; then
    partial=$((total - start))
    [ "$partial" -le 65536 ] || partial=65536
    guest=$(tail -c "$partial" "$out/serial.log" 2>/dev/null | grep -aEo '^\[[[:space:]]*[0-9]+\.[0-9]+\]' | tail -1 | tr -d '[] ' || true)
    guest=${guest:-unobserved}
  fi
  printf '%s\t%s\t%s\t%s\n' "${line%% *}" "$name" "$phase" "$guest" | tee -a "$out/phase-clocks.tsv" >&2

}

STAGE_BASE_BOOT="${STAGE_BASE_BOOT:-600}"       # base VM to sys.boot_completed (Sherbo: 10 min; proven 483-524s)
STAGE_FASTBOOT="${STAGE_FASTBOOT:-600}"        # adb reboot fastboot -> fastbootd answering
STAGE_WIPE="${STAGE_WIPE:-300}"                 # erase userdata + delete logical partitions
STAGE_FLASH="${STAGE_FLASH:-1200}"              # fastboot flash system
STAGE_IMAGE_BOOT="${STAGE_IMAGE_BOOT:-900}"     # flashed image to sys.boot_completed (Sherbo: 15 min)
STAGE_TESTS="${STAGE_TESTS:-2400}"              # the test suite

# A boot that overruns its budget is not automatically a broken image: a first boot doing
# dex2oat on an emulated core legitimately takes longer. Say which one this was, from the
# evidence the guest left behind, and write it where the job can quote it.
classify_image_boot() { # outdir
  local out=$1 serial="$1/serial.log" last restarts apex lines verdict
  lines=$(wc -l < "$serial" 2>/dev/null || echo 0)
  last=$(grep -ao '^\[ *[0-9]*\.[0-9]*\]' "$serial" 2>/dev/null | tail -1 | tr -dc '0-9.')
  restarts=$(grep -ac "onrestart" "$serial" 2>/dev/null || echo 0)
  apex=$(grep -acE "apexd: (Processing|Decompressing)" "$serial" 2>/dev/null || echo 0)
  if [ "${restarts:-0}" -gt 0 ]; then
    verdict="zygote/system_server crash loop: ${restarts} init onrestart lines, last guest timestamp ${last:-none}"
  elif [ "${apex:-0}" -gt 0 ] && tail -40 "$serial" | grep -aq "apexd"; then
    verdict="still working: apexd is decompressing APEX packages at the tail of the log (${apex} APEX lines seen), last guest timestamp ${last:-none}"
  elif tail -40 "$serial" | grep -aqE "dex2oat|installd|odrefresh|dexopt"; then
    verdict="still compiling: dex2oat/installd activity at the tail, last guest timestamp ${last:-none}"
  elif [ "$(tail -c 2000 "$serial" | wc -c)" -lt 50 ]; then
    verdict="guest console is silent: almost nothing in the last 2000 bytes of serial.log"
  else
    verdict="stuck without compile activity: ${lines} serial lines, no apexd/dex2oat/installd at the tail, last guest timestamp ${last:-none}"
  fi
  printf '%s\n' "$verdict" | tee "$out/image-boot-verdict.txt" >&2
  milestone "$out" image-boot-timeout "$verdict"
}

verify_file() { # path size sha256
  local p=$1 want_size=$2 want_sha=$3 as ah
  [ -f "$p" ] || die "missing $p"
  as=$(stat -c %s "$p")
  [ "$as" = "$want_size" ] || die "size mismatch for $p: got $as want $want_size"
  ah=$(sha256sum "$p" | cut -d' ' -f1)
  [ "$ah" = "$want_sha" ] || die "sha256 mismatch for $p: got $ah want $want_sha"
  log "verified $(basename "$p"): $as bytes, sha256 $ah"
}

fetch_verified() { # url path size sha256
  local url=$1 path=$2 size=$3 sha=$4
  if [ -f "$path" ] && [ "$(stat -c %s "$path")" = "$size" ] \
     && [ "$(sha256sum "$path" | cut -d' ' -f1)" = "$sha" ]; then
    log "already have $(basename "$path"), verified"
    return 0
  fi
  log "downloading $url"
  curl -fL --retry 6 --retry-delay 5 --retry-all-errors --connect-timeout 20 -o "$path.part" "$url" \
    || die "download failed: $url"
  mv "$path.part" "$path"
  verify_file "$path" "$size" "$sha"
}

HW_TIMEOUT_MULTIPLIER="${HW_TIMEOUT_MULTIPLIER:-10}"

# Slow hosts (TCG, one core) make Android's watchdog kill system_server before it can
# register its services. The guest's kernel cmdline comes from the ESP's GRUB, and the VM
# ships a knob block in the persist grubenv. Patch both before the first boot:
#   - androidboot.hw_timeout_multiplier multiplies every Android watchdog and service
#     timeout (this is what Cuttlefish and the emulator use on slow hosts).
#   - android_insecure_adb=1 starts adbd without authentication, so adb and logcat are
#     reachable even while the system is unhealthy.
# Done on a raw copy of the disk: qemu-nbd holds the qcow2 write lock asynchronously, and
# starting QEMU against a disk it has not released fails with "Failed to get write lock".
# The raw file is what QEMU boots afterwards, so there is no second writer at all.
# /data is mounted by FIRST-STAGE init, and first-stage does not read the vendor fstab: it
# reads the copy the ramdisk carries at /first_stage_ramdisk/fstab.<hw>. Vendor lives inside
# super and is unreachable offline, but the ramdisk is reachable two ways on this disk - the
# ESP carries it as a file GRUB loads, and the boot partition is plain GPT - so the /data
# record can be rewritten where it actually takes effect.
patch_first_stage_fstab() { # outdir loopdev
  set +e
  local out=$1 loop=$2 f probe tmp="$out/first-stage" lbl dev part hit=0
  mkdir -p "$tmp"
  chown "$(id -u):$(id -g)" "$tmp" 2>/dev/null || true
  # 1. the ramdisk GRUB loads off the ESP
  sudo mkdir -p /mnt/esp
  if sudo mount -o rw "${loop}p1" /mnt/esp 2>/dev/null; then
    milestone "$out" esp-boot-listing "$(sudo find /mnt/esp/boot -maxdepth 2 -type f 2>/dev/null | head -20 | tr '\n' ' ' | cut -c1-300)"
    # What the firmware actually loads: the grub entries name the kernel and initrd files,
    # which is how we know where the ramdisk first-stage init will read its fstab from.
    if [ -f /mnt/esp/boot/grub/grub.cfg ]; then
      milestone "$out" esp-grub-cfg "$(sudo grep -E '^[[:space:]]*(linux|initrd|search|set root|menuentry|insmod|source|set kernel_cmdline)' /mnt/esp/boot/grub/grub.cfg 2>/dev/null | tr '\n' '|' | cut -c1-700)"
    fi
    for f in $(sudo find /mnt/esp/boot -maxdepth 2 -type f 2>/dev/null | head -40); do
      probe=$(sudo python3 ./boot_fstab.py "$f" "$tmp/probe.img" 2>&1)
      case "$probe" in
        *'"before"'*)
          log "first-stage fstab found in $f"
          if sudo python3 ./boot_fstab.py "$f" "$tmp/patched.img" --strip >"$tmp/patch.json" 2>"$tmp/patch.err"; then
            sudo cp -f "$f" "$f.orig-harness" 2>/dev/null || true
            if sudo cp -f "$tmp/patched.img" "$f"; then
              milestone "$out" first-stage-fstab-patched "esp:$f $(tr -d '\n' < "$tmp/patch.json" | cut -c1-420)"
              hit=1
            else
              milestone "$out" first-stage-fstab-write-failed "could not write $f back"
            fi
          else
            milestone "$out" first-stage-fstab-patch-failed "$(tail -1 "$tmp/patch.err" 2>/dev/null | cut -c1-200)"
          fi
          ;;
        *'"fstab_entries"'*)
          milestone "$out" first-stage-ramdisk-listed "$(basename "$f"): $(printf '%s' "$probe" | cut -c1-260)"
          ;;
      esac
    done
    sudo sync || true
    sudo umount /mnt/esp 2>/dev/null || sudo umount -l /mnt/esp 2>/dev/null || true
  else
    milestone "$out" esp-unavailable "could not mount ${loop}p1 to reach the ramdisk"
  fi
  # 2. any boot-ish partition, in case this disk boots from one instead
  for part in "${loop}"p*; do
    [ -b "$part" ] || continue
    lbl=$(sudo lsblk -no PARTLABEL "$part" 2>/dev/null | tr -d ' \n')
    case "$lbl" in
      *boot*) ;;
      *) continue ;;
    esac
    dev="$tmp/$lbl.img"
    sudo dd if="$part" of="$dev" bs=4M status=none 2>"$tmp/dd-read.err" || continue
    sudo chown "$(id -u):$(id -g)" "$dev" 2>/dev/null || true
    milestone "$out" boot-partition-structure "$lbl: $(python3 ./boot_fstab.py "$dev" "$tmp/probe2.img" --dump 2>&1 | cut -c1-600)"
    # What every fstab in this ramdisk says about /data, including the ROM's own GSI variants:
    # that tells us which record first-stage will actually read, not which one we hope it reads.
    milestone "$out" boot-partition-fstabs "$lbl: $(python3 ./boot_fstab.py "$dev" "$tmp/probe2.img" --fstabs 2>&1 | cut -c1-900)"
    probe=$(python3 ./boot_fstab.py "$dev" "$tmp/probe2.img" 2>&1)
    case "$probe" in
      *'"before"'*)
        log "first-stage fstab found in partition $lbl"
        cp -f "$dev" "$out/$lbl.orig.img" 2>/dev/null || true
        if python3 ./boot_fstab.py "$dev" "$dev.new" --strip >"$tmp/patch2.json" 2>"$tmp/patch2.err"; then
          cp -f "$dev.new" "$out/$lbl.patched.img" 2>/dev/null || true
          # Write into the raw file at the partition's own start offset. A loop partition
          # refused this write with "No space left on device" on a disk with 105 GB free, so
          # the loop layer is not trustworthy here; the offset is exact and does not go
          # through it. The loop partition stays as the fallback.
          # lsblk reports the partition start in 512-byte sectors; sfdisk -d pads "start=" so
          # field splitting misses the number, which is why the first attempt got an empty start.
          pstart=$(sudo lsblk -no START "$part" 2>/dev/null | tr -d ' ' | head -1)
          if [ -z "$pstart" ]; then
            pstart=$(sudo sfdisk -d "$raw" 2>/dev/null | grep -F "name=\"$lbl\"" | sed -E 's/.*start=[[:space:]]*([0-9]+),.*/\1/' | head -1)
          fi
          milestone "$out" write-target "$lbl start=$pstart part=$part raw=$raw free=$(df -h "$out" | tail -1 | tr -s ' ')"
          if { [ -n "$pstart" ] && sudo dd if="$dev.new" of="$raw" bs=512 seek="$pstart" conv=notrunc,fsync 2>"$tmp/dd-write.err"; } \
             || sudo dd if="$dev.new" of="$part" bs=4M conv=notrunc,fsync 2>>"$tmp/dd-write.err" \
             || sudo dd if="$dev.new" of="$part" bs=512 conv=notrunc,fsync 2>>"$tmp/dd-write.err"; then
            sudo blockdev --flushbufs "$part" 2>/dev/null || true
            sudo sync || true
            # Read the partition back: a milestone that says patched is worthless if the write
            # did not land, so prove it from the device, not from the file we wrote.
            sudo dd if="$part" of="$tmp/verify.img" bs=4M status=none 2>/dev/null || true
            sudo chown "$(id -u):$(id -g)" "$tmp/verify.img" 2>/dev/null || true
            milestone "$out" first-stage-fstab-patched "partition:$lbl $(tr -d '\n' < "$tmp/patch2.json" | cut -c1-420)"
            milestone "$out" first-stage-fstab-verified "partition:$lbl read back: $(python3 ./boot_fstab.py "$tmp/verify.img" "$tmp/v.img" 2>&1 | cut -c1-400)"
            hit=1
          else
            milestone "$out" first-stage-fstab-write-failed "partition $lbl: $(tail -2 "$tmp/dd-write.err" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
          fi
        else
          milestone "$out" first-stage-fstab-patch-failed "partition $lbl: $(tail -2 "$tmp/patch2.err" 2>/dev/null | tr '\n' ' ' | cut -c1-300) | json: $(tr -d '\n' < "$tmp/patch2.json" 2>/dev/null | cut -c1-200)"
        fi
        ;;
      *)
        milestone "$out" boot-partition-no-fstab "$lbl: $(printf '%s' "$probe" | cut -c1-240)"
        ;;
    esac
  done
  if [ "$hit" = 0 ]; then
    milestone "$out" first-stage-no-fstab "no ramdisk fstab with a /data record was reachable (see esp-boot-listing / boot-partition-no-fstab)"
  fi
  set -e
}

patch_vm_cmdline() { # path/to/vda.qcow2 outdir
  local disk=$1 out=$2 raw="$2/vda.raw" loop="" espdev="" persistdev="" p
  milestone "$out" disk-free-before-convert "$(df -h "$out" | tail -1)"
  qemu-img convert -O raw -S 4k "$disk" "$raw" || { log "warning: could not convert $disk to raw"; return 0; }
  # The raw copy is what QEMU boots; the qcow2 it came from is dead weight, and on a hosted
  # runner that weight is the difference between writing the patched vendor_boot back and
  # dd failing with "No space left on device".
  if [ -s "$raw" ]; then rm -f "$disk"; fi
  milestone "$out" disk-free-after-convert "$(df -h "$out" | tail -1)"
  # Grow `super` on our own disk so it can hold the image we are about to flash. The image
  # stays byte-identical; only the disk we build changes. fastbootd refuses
  # `Resizing 'system'` when super has no free space ("Not enough space to resize partition").
  if [ -n "${SUPER_GROW_FOR:-}" ]; then
    if python3 ./grow-super.py "$raw" "$SUPER_GROW_FOR" > "$out/grow-super.json" 2>"$out/grow-super.err"; then
      milestone "$out" super-grown "$(tr -d '\n' < "$out/grow-super.json" | cut -c1-700)"
    else
      milestone "$out" super-grow-failed "$(tr '\n' ' ' < "$out/grow-super.err" | cut -c1-300)"
    fi
  fi
  loop=$(sudo losetup -Pf --show "$raw") || { log "warning: could not loop-mount $raw"; return 0; }
  log "raw disk $raw on $loop"
pin_vendor_vndk() { # raw out - write ro.vndk.version=34 into the disk's vendor build.prop
  # The base boot does not show /vendor/build.prop even though the vendor partition on this disk
  # carries it, so the pin cannot depend on adb or on /vendor. This writes the same file Moos
  # writes through adb, on our own disk, before the VM boots.
  local raw=$1 out=$2 off="" size="" vloop="" before="" after="" tmp
  read -r off size < <(python3 ./lp-vendor.py "$raw" 2>/dev/null || true)
  if [ -z "${off:-}" ] || [ -z "${size:-}" ]; then
    milestone "$out" vendor-vndk-offline "no vendor extent found in super"
    return 0
  fi
  vloop=$(sudo losetup --show --offset "$off" --sizelimit "$size" "$raw" 2>/dev/null) || {
    milestone "$out" vendor-vndk-offline "losetup failed at $off+$size"; return 0; }
  sudo mkdir -p /mnt/vendorpin
  if ! sudo mount -o rw "$vloop" /mnt/vendorpin 2>/dev/null; then
    sudo losetup -d "$vloop" 2>/dev/null || true
    milestone "$out" vendor-vndk-offline "mount failed on $vloop at $off+$size"
    return 0
  fi
  before=$(sudo grep -m1 '^ro.vndk.version=' /mnt/vendorpin/build.prop 2>/dev/null || echo none)
  tmp=$(mktemp)
  sudo cat /mnt/vendorpin/build.prop > "$tmp" 2>/dev/null || true
  if [ -s "$tmp" ]; then
    if grep -q '^ro.vndk.version=' "$tmp"; then
      sed -i 's|^ro.vndk.version=.*|ro.vndk.version=34|' "$tmp"
    else
      printf 'ro.vndk.version=34\n' >> "$tmp"
    fi
    # cat back into the same path: same inode, so mode, owner and the SELinux label survive
    sudo sh -c "cat '$tmp' > /mnt/vendorpin/build.prop"
    sync
  fi
  after=$(sudo grep -m1 '^ro.vndk.version=' /mnt/vendorpin/build.prop 2>/dev/null || echo none)
  rm -f "$tmp"
  sudo umount /mnt/vendorpin 2>/dev/null || true
  sudo losetup -d "$vloop" 2>/dev/null || true
  milestone "$out" vendor-vndk-offline "vendor@${off}+${size} before=${before} after=${after}"
}

  pin_vendor_vndk "$raw" "$out"
  espdev="${loop}p1"
  for p in "${loop}"p*; do
    [ -b "$p" ] || continue
    if sudo blkid -o value -s LABEL "$p" 2>/dev/null | grep -qi '^PERSIST$'; then
      persistdev=$p
    fi
  done
  sudo mkdir -p /mnt/esp /mnt/persist
  if sudo mount -o rw "$espdev" /mnt/esp 2>/dev/null; then
    if [ -f /mnt/esp/boot/grub/grub.cfg ]; then
      if grep -q hw_timeout_multiplier /mnt/esp/boot/grub/grub.cfg; then
        log "ESP grub.cfg already carries hw_timeout_multiplier"
      else
        sudo cp /mnt/esp/boot/grub/grub.cfg /mnt/esp/boot/grub/grub.cfg.orig
        # androidboot.insecure_adb=1 makes adbd start as root, and on this ROM adbd then
        # tries an SELinux dyntransition into su, which is denied:
        #   avc: denied { dyntransition } for comm="adbd" scontext=u:r:adbd:s0 tcontext=u:r:su:s0
        # and adbd aborts a second later. That abort looked like a runner-image fault for hours.
        # INSECURE_ADB=off keeps adbd as shell, which is enough for adb, logcat and flashing.
        # That last sentence is wrong on this VM and cost two lanes: with the flag off the base
        # VM comes up with `sys.usb.config=none`, adbd never starts (`init.svc.adbd=stopped`),
        # adb never answers, and nothing can be flashed. Runs 50692441729 and 50693280783 both
        # died at `adb-base-ready no` for exactly this. The base VM has to boot with the flag.
        # console=ttyAMA0 androidboot.console=ttyAMA0 gives a serial root shell so the guest can
        # be read even when adb is down.
        # YAML 1.1 turned the workflow's unquoted `off` into boolean false, so the job got the
        # string "false" and every `= off` test failed. Read the flag the way a human means it.
        extra=""
        case "$(printf %s "${INSECURE_ADB:-off}" | tr 'A-Z' 'a-z')" in
          ""|off|false|0|no) : ;;
          *) extra=" androidboot.insecure_adb=1" ;;
        esac
        # With the flag on, adbd starts as root and asks SELinux for a dyntransition into su;
        # the ROM's policy denies it and adbd aborts. Permissive keeps the denial in the log
        # and lets the transition through, which is the only way to have both root adb and a
        # live adbd on this ROM.
        if [ "$(printf %s "${SELINUX_MODE:-enforcing}" | tr 'A-Z' 'a-z')" = permissive ]; then
          extra="$extra androidboot.selinux=permissive"
        fi
        sudo sed -i "s|^\([[:space:]]*\)set kernel_cmdline_dynamic=[[:space:]]*$|\1set kernel_cmdline_dynamic=\" androidboot.hw_timeout_multiplier=${HW_TIMEOUT_MULTIPLIER} console=ttyAMA0 androidboot.console=ttyAMA0 loglevel=8${extra}\"|" /mnt/esp/boot/grub/grub.cfg
        if grep -q hw_timeout_multiplier /mnt/esp/boot/grub/grub.cfg; then
          log "patched ESP grub.cfg: androidboot.hw_timeout_multiplier=${HW_TIMEOUT_MULTIPLIER}"
        else
          log "warning: grub.cfg patch did not apply; the guest keeps its shipped timeouts"
        fi
      fi
      # The ROM's own grub.cfg sets androidboot.insecure_adb=1 in more than one place (its
      # shipped kernel_cmdline_dynamic line, and a later line that appends to it), so leaving
      # that flag out of our replacement is not enough: the guest still got insecure_adb=1 and
      # adbd still died of the dyntransition denial. INSECURE_ADB=off has to remove it.
      # androidboot.force_normal_boot=1 tells first-stage init to ignore the bootloader
      # control block and boot the system, which is exactly what made the offline
      # boot-fastboot block a no-op: every lane came up in Android instead of fastbootd.
      sudo sed -i 's/ androidboot\.force_normal_boot=1//g; s/ androidboot\.force_normal_boot=0//g' /mnt/esp/boot/grub/grub.cfg || true
      log "ESP grub.cfg force_normal_boot occurrences left: $(sudo grep -c 'force_normal_boot' /mnt/esp/boot/grub/grub.cfg || true)"
      case "$(printf %s "${INSECURE_ADB:-off}" | tr 'A-Z' 'a-z')" in
      ""|off|false|0|no)
        sudo sed -i 's/ androidboot\.insecure_adb=1//g' /mnt/esp/boot/grub/grub.cfg
        log "ESP grub.cfg insecure_adb=1 occurrences left: $(sudo grep -c 'androidboot\.insecure_adb=1' /mnt/esp/boot/grub/grub.cfg || true)"
        ;;
      esac
    fi
    sudo umount /mnt/esp
  else
    log "warning: could not mount the ESP at $espdev"
  fi
  if [ -n "$persistdev" ] && sudo mount -o rw "$persistdev" /mnt/persist 2>/dev/null; then
    if [ -f /mnt/persist/grubenv ]; then
      case "$(printf %s "${INSECURE_ADB:-off}" | tr 'A-Z' 'a-z')" in
      ""|off|false|0|no) sudo sed -i 's/^android_insecure_adb=1/android_insecure_adb=0/' /mnt/persist/grubenv || true ;;
      *) sudo sed -i 's/^android_insecure_adb=0/android_insecure_adb=1/' /mnt/persist/grubenv || true ;;
      esac
      log "persist grubenv: $(sudo grep -c '^android_insecure_adb=1' /mnt/persist/grubenv) line(s) insecure_adb=1"
    fi
    sudo umount /mnt/persist
  fi
  if [ "${FSTAB_MODE:-patch}" = patch ]; then
    patch_first_stage_fstab "$out" "$loop"
  fi
  # /data: the VM's own ROM initialises it with metadata encryption (a dm device, keys in
  # its keystore). The image under test is a different build and cannot unlock or recreate
  # that state: wiped, fs_mgr formats /data and then dies in `vdc cryptfs encryptFstab`
  # ("Encryption failed"), init reports init_user0_failed and reboots into recovery. Keeping
  # the base boot's disk is no better - /data mounts read-only and keystore2 aborts.
  # Encryption is not part of any test here, so take it out of the path: strip the
  # metadata_encryption/keydirectory/forceencrypt flags from the /data record of every fstab
  # on the disk, offline, with the disk already loop-mounted. This runs before the base VM
  # boots, so the base boot also comes up with a plain /data - which is what makes its disk
  # usable by the image under test afterwards.
  if [ "${FSTAB_MODE:-patch}" = patch ]; then
    local mnt=/mnt/vmroot f fstabs
    for p in "${loop}"p*; do
      [ -b "$p" ] || continue
      sudo mkdir -p "$mnt"
      if ! sudo mount -o rw "$p" "$mnt" 2>/dev/null; then
        continue
      fi
      fstabs=$(sudo find "$mnt" -maxdepth 3 -type f -name 'fstab*' 2>/dev/null || true)
      for f in $fstabs; do
        if ! sudo grep -qE '[[:space:]]/data[[:space:]]' "$f" 2>/dev/null; then
          continue
        fi
        log "fstab on $(basename "$p"): $f"
        milestone "$out" fstab-found "$(basename "$p"):$f before=$(sudo grep -E '[[:space:]]/data[[:space:]]' "$f" | tr '\n' ' ' | tr -s ' ')"
        log "  before: $(sudo grep -E '[[:space:]]/data[[:space:]]' "$f" | tr '\n' ' ')"
        sudo cp -f "$f" "$f.orig-harness" 2>/dev/null || true
        sudo sed -i -E '/[[:space:]]\/data[[:space:]]/ { s/metadata_encryption=[^,[:space:]]*//g; s/keydirectory=[^,[:space:]]*//g; s/forceencrypt=[^,[:space:]]*//g; s/,+/,/g; s/,[[:space:]]*$// }' "$f" 2>/dev/null || true
        log "  after:  $(sudo grep -E '[[:space:]]/data[[:space:]]' "$f" | tr '\n' ' ')"
        milestone "$out" fstab-patched "$(basename "$p"):$f after=$(sudo grep -E '[[:space:]]/data[[:space:]]' "$f" | tr '\n' ' ' | tr -s ' ')"
      done
      sudo sync || true
      sudo umount "$mnt" 2>/dev/null || sudo umount -l "$mnt" 2>/dev/null || true
    done
  fi
  # vendor is a logical partition inside super, so no amount of mounting the disk reaches
  # its fstab. Pull it out of super with the LP metadata reader instead: read the partition
  # straight off the loop device, then edit the fstab inside the extracted image with
  # debugfs. run-pass.sh flashes that image back with `fastboot flash vendor`, so only the
  # vendor partition changes - super is never repacked.
  if [ "${FSTAB_MODE:-patch}" = patch ]; then
    local superdev="" lbl vfs
    for p in "${loop}"p*; do
      [ -b "$p" ] || continue
      lbl=$(sudo lsblk -no PARTLABEL "$p" 2>/dev/null | tr -d ' \n')
      if [ "$lbl" = super ]; then superdev=$p; fi
    done
    milestone "$out" disk-partitions "$(for p in "${loop}"p*; do [ -b "$p" ] && printf '%s:%s:%s ' "$(basename "$p")" "$(sudo lsblk -no PARTLABEL "$p" 2>/dev/null | tr -d ' \n')" "$(sudo blockdev --getsize64 "$p" 2>/dev/null)"; done | cut -c1-400)"
    if [ -z "$superdev" ]; then
      log "warning: no partition labelled super on this disk; vendor cannot be patched"
      milestone "$out" vendor-extract-failed "no partition labelled super; partitions seen: $(for p in "${loop}"p*; do [ -b "$p" ] && printf '%s=%s ' "$(basename "$p")" "$(sudo lsblk -no PARTLABEL "$p" 2>/dev/null | tr -d ' \n')"; done | cut -c1-200)"
    else
      log "super is $superdev; extracting vendor from its LP metadata"
      milestone "$out" super-first-bytes "$(sudo dd if="$superdev" bs=1 count=16 2>/dev/null | od -An -tx1 | tr -d ' \n') (expect 6744c661 for LP geometry)"
      if sudo python3 ./lp_extract.py "$superdev" vendor "$out/vendor.img" > "$out/vendor-extract.json" 2>"$out/vendor-extract.err"; then
        milestone "$out" vendor-extracted "$(tr -d '\n' < "$out/vendor-extract.json" | cut -c1-260)"
        vfs=$(sudo dd if="$out/vendor.img" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')
        log "vendor filesystem magic at 0x438: $vfs (53ef = ext4)"
        if [ "$vfs" = "53ef" ]; then
          sudo chown "$(id -u):$(id -g)" "$out/vendor.img" 2>/dev/null || true
          FSTAB_IN_IMAGE=$(debugfs -R "ls -l /etc" "$out/vendor.img" 2>/dev/null | awk '$NF ~ /^fstab/ {print $NF; exit}')
          if [ -n "$FSTAB_IN_IMAGE" ]; then
            debugfs -R "dump /etc/$FSTAB_IN_IMAGE $out/fstab.vendor.orig" "$out/vendor.img" >/dev/null 2>&1 || true
            if [ -s "$out/fstab.vendor.orig" ]; then
              milestone "$out" vendor-fstab-found "before=$(grep -E '[[:space:]]/data[[:space:]]' "$out/fstab.vendor.orig" | tr '\n' ' ' | tr -s ' ' | cut -c1-300)"
              sed -E '/[[:space:]]\/data[[:space:]]/ { s/metadata_encryption=[^,[:space:]]*//g; s/keydirectory=[^,[:space:]]*//g; s/forceencrypt=[^,[:space:]]*//g; s/,+/,/g; s/,[[:space:]]*$// }' \
                "$out/fstab.vendor.orig" > "$out/fstab.vendor.new" || cp -f "$out/fstab.vendor.orig" "$out/fstab.vendor.new"
              milestone "$out" vendor-fstab-rewritten "after=$(grep -E '[[:space:]]/data[[:space:]]' "$out/fstab.vendor.new" | tr '\n' ' ' | tr -s ' ' | cut -c1-300)"
              if debugfs -w -R "rm /etc/$FSTAB_IN_IMAGE" "$out/vendor.img" >/dev/null 2>&1 \
                 && debugfs -w -R "write $out/fstab.vendor.new /etc/$FSTAB_IN_IMAGE" "$out/vendor.img" >/dev/null 2>&1 \
                 && debugfs -w -R "set_inode_field /etc/$FSTAB_IN_IMAGE mode 0100644" "$out/vendor.img" >/dev/null 2>&1 \
                 && e2fsck -fy "$out/vendor.img" >/dev/null 2>&1; then
                cp -f "$out/vendor.img" "$out/vendor-patched.img"
                milestone "$out" vendor-patched "$(stat -c %s "$out/vendor-patched.img") bytes, /etc/$FSTAB_IN_IMAGE rewritten"
              else
                log "warning: could not rewrite /etc/$FSTAB_IN_IMAGE inside the vendor image"
              milestone "$out" vendor-rewrite-failed "could not rewrite /etc/$FSTAB_IN_IMAGE in the extracted vendor image"
              fi
            else
              log "warning: could not dump /etc/$FSTAB_IN_IMAGE out of the vendor image"
            fi
          else
            log "warning: no fstab under /etc in the vendor image"
            milestone "$out" vendor-no-fstab "/etc in the extracted vendor image has no fstab* file"
          fi
        else
          log "vendor is not ext4 (magic $vfs); debugfs cannot edit it"
          milestone "$out" vendor-not-ext4 "magic at 0x438 is $vfs (53ef = ext4); debugfs cannot edit this filesystem"
        fi
      else
        log "warning: could not extract vendor from super: $(tail -1 "$out/vendor-extract.err" 2>/dev/null)"
        milestone "$out" vendor-extract-failed "$(tail -2 "$out/vendor-extract.err" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
      fi
    fi
  fi

  # Android's first-stage init reads the bootloader control block in misc before it does
  # anything else, and `boot-fastboot` there sends it to fastbootd instead of the system.
  # Writing it into the disk offline is how the pass reaches fastbootd without booting the
  # base Android at all and without adb ever answering. `adb reboot fastboot` writes the same
  # block at runtime; this is the same command, one boot earlier.
  if [ "${BCB_FASTBOOT:-off}" = on ]; then
    local miscdev="" mlbl
    for p in "${loop}"p*; do
      [ -b "$p" ] || continue
      mlbl=$(sudo lsblk -no PARTLABEL "$p" 2>/dev/null | tr -d ' \n')
      [ "$mlbl" = misc ] && miscdev=$p
    done
    if [ -n "$miscdev" ]; then
      python3 - "$out/bcb-fastboot.img" <<'PYBCB'
import sys
b = bytearray(4096)
b[0:13] = b"boot-fastboot"
open(sys.argv[1], "wb").write(bytes(b))
PYBCB
      if sudo dd if="$out/bcb-fastboot.img" of="$miscdev" bs=4096 count=1 conv=notrunc 2>/dev/null; then
        milestone "$out" misc-bcb-boot-fastboot "wrote boot-fastboot into $(basename "$miscdev"); the guest should come up in fastbootd, not Android"
      else
        milestone "$out" misc-bcb-failed "could not write the control block into $(basename "$miscdev")"
      fi
    else
      milestone "$out" misc-bcb-no-partition "no partition labelled misc on this disk"
    fi
  fi

  sudo losetup -d "$loop" 2>/dev/null || true
  log "patched VM disk ready at $raw"
  return 0
}

ext4_stat() { # image key
  debugfs -R stats "$1" 2>/dev/null | awk -F: -v k="$2" '$1 ~ k {gsub(/[ \t]/,"",$2); print $2; exit}'
}

dump_tree() { # image outdir
  rm -rf "$2"
  mkdir -p "$2"
  debugfs -R "rdump / $2" "$1" > "$2.rdump.log" 2>&1
}

tree_paths() { ( cd "$1" && find . -mindepth 1 | LC_ALL=C sort ); }

tree_file_hashes() { ( cd "$1" && find . -type f -print0 | xargs -0 -r sha256sum | LC_ALL=C sort -k2 ); }

# The image under test must stay byte-identical, and the VM's vendor partition is already
# replaced by the patched copy we flash. So the console instrumentation goes there: two
# services in class core (this boot never leaves post-fs-data, so nothing triggered later
# would run), one that dumps logcat/dmesg to ttyAMA0, one that hands hvc1 to a root shell.
vendor_inject_harness() { # outdir
  local out=$1 img="$1/vendor-patched.img" src f mode
  src="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/harness-vendor"
  if [ ! -s "$img" ]; then
    milestone "$out" harness-inject-skipped "no patched vendor image to put the console instrumentation in"
    return 0
  fi
  # Every script the rc starts has to be in the image, or the service fails with a missing
  # binary and the console stays silent. That is exactly how the win capture was lost before:
  # only three files were copied and `start harness-win` had nothing to run.
  for f in zz-harness-serial.rc $(cd "$src" && ls *.sh 2>/dev/null); do
    if [ ! -s "$src/$f" ]; then
      milestone "$out" harness-inject-failed "missing $src/$f"
      continue
    fi
    case "$f" in *.sh) mode=0100755 ;; *) mode=0100644 ;; esac
    case "$f" in *.rc) dir=/etc/init ;; *) dir=/etc ;; esac
    debugfs -w -R "rm $dir/$f" "$img" >/dev/null 2>&1 || true
    if debugfs -w -R "write $src/$f $dir/$f" "$img" >"$out/harness-inject-$f.log" 2>&1; then
      debugfs -w -R "set_inode_field $dir/$f mode $mode" "$img" >/dev/null 2>&1 || true
      debugfs -w -R "set_inode_field $dir/$f uid 0" "$img" >/dev/null 2>&1 || true
      debugfs -w -R "set_inode_field $dir/$f gid 0" "$img" >/dev/null 2>&1 || true
    else
      milestone "$out" harness-inject-failed "$f: $(tail -2 "$out/harness-inject-$f.log" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"
    fi
  done
  # The rc gates each probe on a switch file next to the scripts, so the switches have to be
  # there too. win is on: the guest screencap of Settings is the evidence of record.
  # The per-run nonce: the host only accepts sys.boot_completed=1 after the guest has printed
  # this value, so a boot_completed left over from another boot cannot be credited to this image.
  if [ -n "${RUN_NONCE:-}" ]; then
    printf '%s\n' "$RUN_NONCE" > "$out/harness-nonce"
    debugfs -w -R "rm /etc/harness-nonce" "$img" >/dev/null 2>&1 || true
    debugfs -w -R "write $out/harness-nonce /etc/harness-nonce" "$img" >/dev/null 2>&1 || true
    debugfs -w -R "set_inode_field /etc/harness-nonce mode 0100644" "$img" >/dev/null 2>&1 || true
    milestone "$out" harness-nonce "RUN_NONCE=$RUN_NONCE written to /vendor/etc/harness-nonce"
  fi
  printf 'on\n' > "$out/harness-win.on"
  debugfs -w -R "rm /etc/harness-win.on" "$img" >/dev/null 2>&1 || true
  debugfs -w -R "write $out/harness-win.on /etc/harness-win.on" "$img" >/dev/null 2>&1 || true
  debugfs -w -R "set_inode_field /etc/harness-win.on mode 0100644" "$img" >/dev/null 2>&1 || true
  # adb over the TCP path QEMU already forwards (hostfwd tcp:127.0.0.1:5555-:5555). Live runners
  # only: they are the lanes Round 2 needs adb on, and the ones where a person may want to drive
  # the guest. Off for one-shot evidence lanes, whose verdicts must not depend on it.
  debugfs -w -R 'rm /etc/harness-adb-tcp.on' "$img" >/dev/null 2>&1 || true
  if [ "${LIVE_MINUTES:-0}" -gt 0 ] 2>/dev/null; then
    printf 'on\n' > "$out/harness-adb-tcp.on"
    debugfs -w -R "write $out/harness-adb-tcp.on /etc/harness-adb-tcp.on" "$img" >> "$out/harness-inject-adb-tcp.log" 2>&1
    debugfs -w -R "set_inode_field /etc/harness-adb-tcp.on mode 0100644" "$img" >/dev/null 2>&1 || true
    milestone "$out" harness-adb-tcp-switch "live lane: adbd will be started on TCP 5555 in the guest"
  fi
  debugfs -w -R 'rm /etc/harness-input-observe.on' "$img" >/dev/null 2>&1 || true
  if [ "${QMP_PROOF_TAP:-off}" != off ]; then
    printf 'on\n' > "$out/harness-input-observe.on"
    debugfs -w -R "write $out/harness-input-observe.on /etc/harness-input-observe.on" "$img" >> "$out/harness-inject-input-observe.log" 2>&1
  fi
  # The guest's full logcat has to exist on every run, not only when someone opts into the
  # Loki push: without it the artifact and the live feed carry kernel/init console only, and
  # "was there an ANR" has no evidence behind it. The switch is now unconditional; the push
  # itself is still the opt-in part.
  debugfs -w -R 'rm /etc/harness-live-logcat.on' "$img" >/dev/null 2>&1 || true
  printf 'on\n' > "$out/harness-live-logcat.on"
  debugfs -w -R "write $out/harness-live-logcat.on /etc/harness-live-logcat.on" "$img" >> "$out/harness-inject-live-logcat.log" 2>&1
  debugfs -w -R 'rm /etc/harness-perf-display.on' "$img" >/dev/null 2>&1 || true
  case "${PERF_PROFILE:-off}" in timeout4-display1024|display1024) PERF_DISPLAY=on ;; *) PERF_DISPLAY=off ;; esac
  if [ "$PERF_DISPLAY" = on ]; then
    printf 'on\n' > "$out/harness-perf-display.on"
    debugfs -w -R "write $out/harness-perf-display.on /etc/harness-perf-display.on" "$img" >> "$out/harness-inject-perf-display.log" 2>&1
  fi
  e2fsck -fy "$img" >"$out/harness-inject-fsck.log" 2>&1 || true
  milestone "$out" harness-injected-image "$(debugfs -R 'ls -l /etc/init' "$img" 2>/dev/null | grep -E 'harness' | tr -s ' ' | tr '\n' '|' | cut -c1-400)"
}

# The frame checker, resolved once from this file's own directory. The pass runs with
# cwd=scripts/ (run-pass.sh does `cd "$(dirname "$0")"`), so the literal
# ./scripts/check-frame.py resolved to scripts/scripts/check-frame.py: python3 exited 2 with
# "can't open file" on stderr, the caller kept only its `verdict=` line, found none, and printed a
# bare `frame_exit=2` with no reason. Two is also check-frame.py's own "no page" code, so a checker
# that never ran was indistinguishable from a page that was not drawn, in every lane. One
# resolution, used by both call sites, and a code of its own for "the checker is not there".
FRAME_CHECK_PY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/check-frame.py"
PYTHON_BIN="${PYTHON_BIN:-/usr/bin/python3}"

frame_check() { # png: prints the checker's own lines; returns its exit code, 4 missing, 5 no verdict
  local png=$1 out rc
  if [ ! -f "$FRAME_CHECK_PY" ]; then
    printf 'frame-check-missing path=%s' "$FRAME_CHECK_PY"
    return 4
  fi
  out=$("$PYTHON_BIN" "$FRAME_CHECK_PY" "$png" 2>&1); rc=$?
  # A run that produced no verdict line did not measure pixels. Say so with a code the gate
  # cannot confuse with check-frame.py's 0/1/2/3, and carry the checker's own first line.
  if ! printf '%s\n' "$out" | grep -q '^verdict='; then
    printf 'frame-check-no-verdict rc=%s output=%s' "$rc" "$(printf '%s' "$out" | head -1 | cut -c1-200)"
    return 5
  fi
  printf '%s' "$out"
  return "$rc"
}

# In this state the guest cannot answer over adb, so what it wrote to the kernel console is
# the only record. Pull it out of serial.log by its markers, and put the lines the question
# is actually about into the milestones so they survive in the job summary too.
# The frame gate: pixels decide, the resumed activity is a precondition, size is only a crash
# guard. A size floor measures PNG compressibility: run 50792793873 attempt 5 was a Settings
# activity resumed at 18038 bytes and a blank surface on the same image is about 7 KB.
# The host's frame line, in one place so a test can read it without a device. bytes and sha256
# come from the file itself and the verdict from the same check-frame.py the suite uses;
# source=host says which side judged it, because the guest image has no PNG decoder and a
# guest-side line can only ever say verdict=unknown. Before this, the host line carried bytes and
# a verdict but no hash, so a frame in a report could not be tied to the bytes a reader opened.
win_frame_line() { # png attempt gate
  local png=$1 n=$2 gate=$3 bytes hash
  if [ -s "$png" ]; then
    bytes=$(wc -c < "$png" | tr -d ' ')
    hash=$(sha256sum "$png" 2>/dev/null | cut -d' ' -f1)
  else
    bytes=0
    hash=none
  fi
  printf 'attempt=%s bytes=%s sha256=%s source=host %s' "$n" "$bytes" "${hash:-unreadable}" "$gate"
}

# One evidence reference, resolved: a path, optionally with #PATTERN meaning "a line matching
# PATTERN inside that file". Prints PRESENT with the evidence or ABSENT with the reason, never a
# bare path, because a path in a report that is not in the artifact is the defect this exists to
# catch.
evidence_ref_state() { # outdir ref
  local out=$1 ref=$2 f pat n b
  case "$ref" in
    *'#'*) f=${ref%%#*}; pat=${ref#*#} ;;
    *)     f=$ref; pat= ;;
  esac
  f="$out/$f"
  if [ ! -f "$f" ]; then printf 'ABSENT no file %s' "$(basename "$f")"; return 0; fi
  if [ -n "$pat" ]; then
    n=$(grep -ac -- "$pat" "$f" 2>/dev/null || true)
    if [ "${n:-0}" -gt 0 ]; then printf 'PRESENT %s line(s) in %s' "$n" "$(basename "$f")"
    else printf 'ABSENT no %s line in %s' "$pat" "$(basename "$f")"; fi
    return 0
  fi
  b=$(wc -c < "$f" 2>/dev/null | tr -d ' ')
  if [ "${b:-0}" -gt 0 ]; then printf 'PRESENT %sB' "$b"; else printf 'ABSENT empty file'; fi
}

# Every lane has to say where its four pieces of evidence are and whether they are there. One
# line, stable keys, so a reader (or a check) can diff it between lanes instead of reading prose.
win_evidence_paths() { # outdir
  local out=$1 spec key ref st detail="" present=0 total=0
  for spec in \
    focus:serial.log#HARNESS-WIN-FOCUS \
    frame:hostshare/guest-settings.png \
    anr:serial.log#HARNESS-WIN-ANR \
    logcat-host:logcat-image.txt \
    logcat-guest:guest-logcat; do
    key=${spec%%:*}; ref=${spec#*:}; total=$((total + 1))
    st=$(evidence_ref_state "$out" "$ref")
    case "$st" in PRESENT*) present=$((present + 1)) ;; esac
    detail="$detail $key=[$st]"
  done
  printf 'evidence-paths present=%s/%s focus=serial.log#HARNESS-WIN-FOCUS frame=hostshare/guest-settings.png anr=serial.log#HARNESS-WIN-ANR logcat-host=logcat-image.txt logcat-guest=guest-logcat detail=[%s ]\n' \
    "$present" "$total" "$detail"
}

# The guest writes its own logcat to /data/local/tmp/harness-logs/logcat and that copy dies with
# the guest. The host stream (logcat-image.txt) survives a death but cannot say what the guest
# last managed to write, so pull the guest's copy while the guest is still up.
pull_guest_logcat() { # outdir
  local out=$1 dest="$1/guest-logcat" rc=0 n
  mkdir -p "$dest" 2>/dev/null || true
  timeout 120 adb -s "${ADB_SERIAL:-127.0.0.1:5555}" pull /data/local/tmp/harness-logs/logcat "$dest/" \
    > "$out/guest-logcat-pull.log" 2>&1 || rc=$?
  n=$(find "$dest" -type f 2>/dev/null | wc -l | tr -d ' ')
  milestone "$out" guest-logcat-pulled "rc=$rc files=${n:-0} dest=guest-logcat/ $(tail -1 "$out/guest-logcat-pull.log" 2>/dev/null | cut -c1-120)"
}

win_frame_gate() { # png bytes resumed_settings(yes|no)
  local png=$1 bytes=$2 resumed=$3 out rc verdict
  if [ "${bytes:-0}" -lt "${WIN_MIN_PNG_BYTES:-5000}" ]; then
    printf 'reject reason=crash-guard bytes=%s min=%s' "$bytes" "${WIN_MIN_PNG_BYTES:-5000}"; return 1
  fi
  if [ "$resumed" != yes ]; then
    printf 'reject reason=settings-not-resumed'; return 1
  fi
  out=$(frame_check "$png") || rc=$?
  rc=${rc:-0}
  # When there is no verdict line, print what the checker did say instead of an empty field: the
  # bare `frame_exit=2` is what hid this defect for every lane.
  verdict=$(printf '%s\n' "$out" | grep '^verdict=' | tail -1 || true)
  [ -n "$verdict" ] || verdict=$(printf '%s' "$out" | head -1 | cut -c1-200)
  printf '%s frame_exit=%s' "$verdict" "$rc"
  [ "$rc" -eq 0 ]
}

verify_win_capture() { # outdir
  local out=$1 line bytes w h hash host hosthash hw hh pixels prc waited=0
  host="$out/hostshare/guest-settings.png"
  line=$(grep -a 'HARNESS-WIN-PNG ' "$out/serial.log" 2>/dev/null | tail -1 || true)
  # The guest's capture sleeps 30s after `am start`, then screencaps, and retries up to six times,
  # so at the instant the image reports boot_completed there is nothing to read yet. Wait for it
  # instead of calling it missing: the console tap is still running, so the line will arrive.
  if [ -z "$line" ]; then
    milestone "$out" win-png-wait "no HARNESS-WIN-PNG yet at boot_completed; waiting up to ${WIN_PNG_WAIT:-900}s"
    while [ "$waited" -lt "${WIN_PNG_WAIT:-900}" ]; do
      if grep -aq '^HARNESS-WIN-FAIL ' "$out/serial.log"; then
        die "the guest could not capture a resumed Settings device-info activity"
      fi
      sleep 10; waited=$((waited + 10))
      line=$(grep -a 'HARNESS-WIN-PNG ' "$out/serial.log" 2>/dev/null | tail -1 || true)
      [ -n "$line" ] && break
      # The guest says when its capture is finished. Until HARNESS-WIN-END there is nothing to call
      # missing: run 50707537548 was failed 3 seconds before the guest printed its PNG, at
      # guest-t=992 against a screencap at uptime 995, and the pass died on its own impatience.
      if grep -aq '^HARNESS-WIN-END' "$out/serial.log"; then
        milestone "$out" win-png-ended-without-png "the guest finished its capture sequence and printed no HARNESS-WIN-PNG"
        break
      fi
      case $((waited % 60)) in 0) milestone "$out" win-png-waiting "${waited}s, win-lines=$(grep -ac 'HARNESS-WIN-' "$out/serial.log" 2>/dev/null || echo 0), guest-t=$(tail -c 2000 "$out/serial.log" 2>/dev/null | grep -ao '\[ *[0-9]*\.[0-9]*\]' | tail -1 | tr -d '[] ')" ;; esac
    done
  fi
  if [ -z "$line" ]; then
    milestone "$out" win-png-missing "the guest never printed HARNESS-WIN-PNG: the capture service did not run, or screencap wrote nothing"
    die "the guest did not supply a Settings PNG within the capture budget"
  fi
  bytes=$(printf '%s' "$line" | sed -n 's/.*bytes=\([0-9]*\).*/\1/p')
  w=$(printf '%s' "$line" | sed -n 's/.* w=\([0-9]*\).*/\1/p')
  h=$(printf '%s' "$line" | sed -n 's/.* h=\([0-9]*\).*/\1/p')
  # The guest writes its console lines CRLF, so the field ends in \r: strip it and take the
  # 64 hex characters, or the comparison below fails on two hashes that print identically.
  hash=$(printf '%s' "$line" | tr -d '\r' | sed -n 's/.*hash=\([0-9a-fA-F]\{64\}\).*/\1/p')
  [ -n "$hash" ] || hash=$(printf '%s' "$line" | tr -d '\r' | sed -n 's/.*hash=\(cksum[^ ]*\).*/\1/p')
  milestone "$out" win-png "$(printf '%s' "$line" | cut -c1-200)"
  [ "${w:-0}" -ge 100 ] && [ "${h:-0}" -ge 100 ] \
    || die "the guest's capture is ${w:-0}x${h:-0}: that is not a screen, so the PNG is truncated or empty"
  for _ in 1 2 3 4 5; do
    grep -aq '^HARNESS-WIN-HOSTSHARE bytes=' "$out/serial.log" && break
    sleep 2
  done
  if [ ! -s "$host" ]; then
    die "the guest printed HARNESS-WIN-PNG ($bytes bytes, ${w}x${h}) but nothing arrived at hostshare/guest-settings.png"
  fi
  # The host file has to be the same picture: same size, same dimensions, and the same hash when
  # the guest could compute one (this image's toybox may not ship sha256sum, in which case the
  # guest prints a cksum and the pass says so rather than pretending it verified a hash).
  case "$hash" in
    cksum*)
      milestone "$out" win-png-hash "the guest has no sha256sum; comparing size and dimensions only"
      ;;
    *)
      hosthash=$(sha256sum "$host" | cut -d' ' -f1)
      [ "$hosthash" = "$hash" ] \
        || die "the PNG on the host (sha256 $hosthash) is not the file the guest hashed (sha256 $hash)"
      milestone "$out" win-png-hash "sha256 matches the guest: $hash"
      ;;
  esac
  hw=$(od -An -tu1 -j16 -N8 "$host" 2>/dev/null | awk 'NF==8 {a=$1*16777216+$2*65536+$3*256+$4; b=$5*16777216+$6*65536+$7*256+$8; print a"x"b}')
  hh=$(wc -c < "$host" | tr -d ' ')
  milestone "$out" win-png-host "hostshare/guest-settings.png $hh bytes $hw"
  [ "$hh" = "$bytes" ] || die "the PNG on the host is $hh bytes, the guest's is $bytes: the copy was truncated"
  [ "$hw" = "${w}x${h}" ] || die "the PNG on the host is $hw, the guest's is ${w}x${h}"
  # Pixels decide, not size. Every capture attempt is kept on the host share, so the verdict is
  # taken over all of them: the first frame whose pixels are a drawn page with no centred card,
  # taken while the Settings activity was the resumed one, wins. The old rule threw away run
  # 50792793873's attempt 5 (Settings resumed, 18038 bytes) on a 20000-byte floor while a blank
  # surface on the same image is about 7 KB, so size could not separate them.
  best=; best_n=; verdicts=
  for cand in "$out"/hostshare/guest-settings-attempt-*.png "$host"; do
    [ -s "$cand" ] || continue
    cbytes=$(wc -c < "$cand" | tr -d ' ')
    cresumed=yes
    case "$cand" in
      *attempt-*) n=$(basename "$cand" | sed 's/.*attempt-\([0-9]*\)\.png/\1/')
                  grep -qa "HARNESS-WIN-SIZE attempt=$n bytes=[0-9]* resumed_settings=yes" "$out/serial.log" 2>/dev/null || cresumed=no ;;
      *)          n=final
                  # The final file is graded on the guest's own word about the attempt it came
                  # from - resumed_settings=yes at these exact bytes - not on a default. It used
                  # to default to yes, which graded whatever the guest left behind as a resumed
                  # Settings page, a launcher wallpaper included.
                  grep -qa "HARNESS-WIN-SIZE attempt=[0-9]* bytes=$cbytes resumed_settings=yes" "$out/serial.log" 2>/dev/null || cresumed=no ;;
    esac
    if gate=$(win_frame_gate "$cand" "$cbytes" "$cresumed"); then
      printf 'HARNESS-WIN-FRAME %s\n' "$(win_frame_line "$cand" "$n" "$gate")" >> "$out/serial.log"
      milestone "$out" "win-frame-$n" "$cbytes bytes $gate"
      [ -n "$best" ] || { best=$cand; best_n=$n; }
    else
      printf 'HARNESS-WIN-FRAME %s\n' "$(win_frame_line "$cand" "$n" "$gate")" >> "$out/serial.log"
      milestone "$out" "win-frame-$n" "$cbytes bytes $gate"
    fi
    verdicts="$verdicts [attempt=$n $cbytes bytes $gate]"
  done
  if [ -z "$best" ]; then
    milestone "$out" win-png-pixels-rejected "$verdicts"
    die "no capture attempt is a drawn Settings page: $verdicts"
  fi
  if [ "$best" != "$host" ]; then
    cp -f "$best" "$host"
    milestone "$out" win-png-chosen "attempt=$best_n copied over hostshare/guest-settings.png from the kept attempts"
  fi
  # The same resolved checker, and the exit code carried into the milestone: win-evidence.txt
  # reads this line to decide pixel_check=pass, so a checker that did not run must not read as a
  # pass here either.
  prc=0
  pixels=$(frame_check "$host") || prc=$?
  milestone "$out" win-png-pixels "rc=$prc $(printf '%s\n' "$pixels" | grep '^verdict=' | tail -1 || printf '%s' "$pixels" | head -1 | cut -c1-200)"

}

extract_serial_evidence() { # outdir
  local out=$1 ev="$1/serial-evidence.txt" n
  awk '/===HARNESS-EVIDENCE-BEGIN/{on=1} on{print} /===HARNESS-EVIDENCE-END/{on=0; print ""}' \
    "$1/serial.log" > "$ev" 2>/dev/null || true
  n=$(wc -l < "$ev" 2>/dev/null || echo 0)
  milestone "$out" serial-evidence "${n} line(s) in serial-evidence.txt"
  if [ "${n:-0}" -eq 0 ]; then
    milestone "$out" serial-evidence-empty "the guest wrote no capture markers: harness-win.sh did not run (see harness-injected-image and the vendor flash)"
    return 0
  fi
  grep -aiE 'odsign' "$ev" 2>/dev/null \
    | grep -avE "Parsing file|starting service|started service|exited with status 1$|SIGKILL" \
    | head -8 | while IFS= read -r l; do milestone "$out" odsign-line "$(printf '%s' "$l" | cut -c1-220)"; done
  grep -aiE 'avc: *denied' "$ev" 2>/dev/null | grep -aiE 'odsign|apex|keystore|installd' | head -5 \
    | while IFS= read -r l; do milestone "$out" odsign-avc "$(printf '%s' "$l" | cut -c1-220)"; done
  grep -aiE 'FATAL EXCEPTION|apex.*(fail|error|mismatch)|digest|verity|signature' "$ev" 2>/dev/null | head -5 \
    | while IFS= read -r l; do milestone "$out" evidence-key-line "$(printf '%s' "$l" | cut -c1-220)"; done
}

# Nothing published from here may carry a credential. Every push below builds its remote as
# https://x-access-token:$TOKEN@github.com/..., so a single line that quotes a git error, a
# `set -x` trace or `git remote -v` would put that token on a branch anyone can read. Every text
# feed below goes through this filter on its way to the branch: each shape a GitHub credential
# takes becomes a placeholder that names the pattern, never the value.
redact() { # stdin -> stdout
  sed -E \
    -e 's#(https://)[^@[:space:]]*@github\.com#\1[REDACTED:url-credentials]@github.com#g' \
    -e 's#(x-access-token:)[^@[:space:]]*@#\1[REDACTED:x-access-token]@#g' \
    -e 's#github_pat_[A-Za-z0-9_]+#github_pat_[REDACTED:github_pat]#g' \
    -e 's#ghp_[A-Za-z0-9]+#ghp_[REDACTED:ghp]#g' \
    -e 's#ghs_[A-Za-z0-9]+#ghs_[REDACTED:ghs]#g'
}

# Publish the raw guest console to this run's branch, from inside the pass.
#
# A detached background publisher died within seconds in four separate lanes, whatever its loop
# looked like, so this runs in the process that lives for the whole pass: there is nothing to
# outlive. It is called from the boot wait, which is already running every 20 seconds.

live_publish() { # outdir
  local out=$1 tok=${GH_TOKEN:-${GITHUB_TOKEN:-}}
  [ -n "${GITHUB_RUN_ID:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "$tok" ] || return 0
  local state="$out/live-state" dir="$out/live-state/repo" variant br repo off size rel
  local lcoff lcsize lcrel lc="$out/guest-logcat.txt"
  local ho hsize hrel hf="$out/qemu-host.log"
  variant=$(basename "$out"); variant=${variant#out-}
  br="run-logs/$GITHUB_RUN_ID"
  rel="logs/$GITHUB_RUN_ID-$variant.log"
  repo="https://x-access-token:$tok@github.com/$GITHUB_REPOSITORY.git"
  mkdir -p "$state" "$out" 2>/dev/null || return 0
  if [ ! -d "$dir/.git" ]; then
    if ! git clone -q --depth 1 --branch "$br" "$repo" "$dir" 2>/dev/null; then
      rm -rf "$dir"; mkdir -p "$dir/logs"
      git -C "$dir" init -q 2>/dev/null || return 0
      git -C "$dir" remote add origin "$repo" 2>/dev/null || true
      git -C "$dir" checkout -q -b "$br" 2>/dev/null || true
    fi
    mkdir -p "$dir/logs" 2>/dev/null || true
    if [ ! -f "$dir/$rel" ]; then
      { echo "# raw guest console, run $GITHUB_RUN_ID, variant $variant"
        echo "# appended as the guest writes it; timestamps are the guest's own"; } > "$dir/$rel"
    fi
  fi
  off=$(cat "$state/offset" 2>/dev/null || echo 0)
  size=$(stat -c %s "$out/serial.log" 2>/dev/null || echo 0)
  # A feed write must never be able to fail the pass. Run 50720098259 died at 03:35:11Z with
  # `lib.sh: line 768: .../live-state/repo/logs/50720098259-control-logcat.log: No such file or
  # directory`, which the hard stream gate then read as "a log stream ended mid-attempt" and
  # failed the lane for. Re-create the directories on every call and never let a redirect abort.
  # The bookkeeping line below read the pushed sizes with `wc -c < file`. A file that is not there
  # makes that redirect fail and prints `No such file or directory` to stderr on every push (runs
  # 50720098259 at 03:35:11Z and 50823068070 at 14:49:35Z both carry the line), which is noise a
  # reader has to explain away. The echo itself still returns 0, so this was never what killed
  # either lane: 50823068070 died on the stream end marker at the planned switch, which the
  # writer's own "stream switch" marker fixed. Read the size in a way that cannot fail and says
  # nothing on stderr.
  feed_size() {  # $1=path ; prints the byte size, or 0 when the file is absent or unreadable
    stat -c %s "$1" 2>/dev/null || echo 0
  }
  mkdir -p "$dir/logs" "$dir/win" 2>/dev/null || true
  lcrel="logs/$GITHUB_RUN_ID-$variant-logcat.log"
  lcoff=$(cat "$state/offset-logcat" 2>/dev/null || echo 0)
  lcsize=$(stat -c %s "$lc" 2>/dev/null || echo 0)
  local grew=0
  if [ "${size:-0}" -gt "${off:-0}" ] 2>/dev/null; then
    tail -c +$((off + 1)) "$out/serial.log" 2>/dev/null | redact >> "$dir/$rel" 2>/dev/null || return 0
    echo "$size" > "$state/offset" 2>/dev/null || true
    grew=1
  fi
  # The guest's logcat goes into the same feed as a sibling file: interleaving it into the
  # console file would mix the kernel record with thousands of log lines and make both harder
  # to read. Lines are verbatim, with the guest's own threadtime stamps.
  if [ "${lcsize:-0}" -gt "${lcoff:-0}" ] 2>/dev/null; then
    [ -f "$dir/$lcrel" ] || { echo "# full guest logcat, all buffers, threadtime, run $GITHUB_RUN_ID, variant $variant"
                               echo "# appended as the guest writes it; timestamps are the guest's own"; } > "$dir/$lcrel" 2>/dev/null || true
    # A feed is not an archive: the artifact keeps every line, the branch stops at a size that
    # still pushes in seconds, and says where it stopped.
    local cap=$((16 * 1024 * 1024)) published
    published=$(stat -c %s "$dir/$lcrel" 2>/dev/null || echo 0)
    if [ "${published:-0}" -lt "$cap" ]; then
      tail -c +$((lcoff + 1)) "$lc" 2>/dev/null | redact >> "$dir/$lcrel" 2>/dev/null || return 0
    elif ! grep -q 'HARNESS-LOGCAT-FEED-TRUNCATED' "$dir/$lcrel" 2>/dev/null; then
      echo "# HARNESS-LOGCAT-FEED-TRUNCATED at ${published} bytes; the full logcat is in the run artifact as guest-logcat.txt" >> "$dir/$lcrel"
    fi
    echo "$lcsize" > "$state/offset-logcat" 2>/dev/null || true
    grew=1
  fi
  hrel="logs/$GITHUB_RUN_ID-$variant-host.log"
  ho=$(cat "$state/offset-host" 2>/dev/null || echo 0)
  hsize=$(stat -c %s "$hf" 2>/dev/null || echo 0)
  if [ "${hsize:-0}" -gt "${ho:-0}" ] 2>/dev/null; then
    [ -f "$dir/$hrel" ] || echo "# host stream: QEMU argv, version and host, then QEMU stderr, run $GITHUB_RUN_ID, variant $variant" > "$dir/$hrel" 2>/dev/null || true
    tail -c +$((ho + 1)) "$hf" 2>/dev/null | redact >> "$dir/$hrel" 2>/dev/null || return 0
    echo "$hsize" > "$state/offset-host" 2>/dev/null || true
    grew=1
  fi
  # The gate's own lines, published so the two stream proofs are readable live instead of only in
  # the artifact at the end. Appended by offset like the other feeds, plus the current state line
  # whenever it changes.
  local grel="logs/$GITHUB_RUN_ID-$variant-gate.log" go gsize
  go=$(cat "$state/offset-gate" 2>/dev/null || echo 0)
  gsize=$(stat -c %s "$out/stream-gate.log" 2>/dev/null || echo 0)
  if [ "${gsize:-0}" -gt "${go:-0}" ] 2>/dev/null; then
    [ -f "$dir/$grel" ] || echo "# stream gate: host and guest log-stream proofs, run $GITHUB_RUN_ID, variant $variant" > "$dir/$grel" 2>/dev/null || true
    tail -c +$((go + 1)) "$out/stream-gate.log" 2>/dev/null | redact >> "$dir/$grel" 2>/dev/null || return 0
    echo "$gsize" > "$state/offset-gate" 2>/dev/null || true
    grew=1
  fi
  if [ -f "$out/stream-gate.state" ]; then
    local gstate="$dir/logs/$GITHUB_RUN_ID-$variant-gate-state.txt" gtmp="$state/gate-state.tmp"
    redact < "$out/stream-gate.state" > "$gtmp" 2>/dev/null || true
    cmp -s "$gtmp" "$gstate" 2>/dev/null || { cp -f "$gtmp" "$gstate" 2>/dev/null && grew=1; }
  fi
  # Two files a reader of a lane needs and could reach only through the artifact: the pass
  # log's tail (why the pass stopped) and the publisher's own push record (the pushed sizes a
  # feed-size change is proven by, which nothing else carries). Both are filtered: the pass log
  # is host output and can quote the remote it pushes to.
  #
  # The whole pass log is deliberately NOT published. A public branch is not the place for a
  # file that is mostly unrelated host output, and reachability is not worth the exposure; it
  # stays in the run artifact (pass-<variant>), which is where it was all along.
  #
  # PASS_LOG names the pass log; without it the name beside the out dir is used, which is a
  # guess at this run's file and not a check of it (the harness truncates that file at the start
  # of a pass, so the guess is right there, but a stale file beside an out dir would publish).
  local plog preg lpr lprreg
  plog=${PASS_LOG:-$(dirname "$out")/pass-$variant.out}
  preg="logs/$GITHUB_RUN_ID-$variant-pass-tail.txt"
  if [ -s "$plog" ] && tail -n 300 "$plog" 2>/dev/null | redact > "$state/pass-tail.tmp" 2>/dev/null; then
    if ! cmp -s "$state/pass-tail.tmp" "$dir/$preg" 2>/dev/null; then
      cp -f "$state/pass-tail.tmp" "$dir/$preg" 2>/dev/null && grew=1
    fi
  fi
  lpr="$out/live-push.log"
  lprreg="logs/$GITHUB_RUN_ID-$variant-live-push.log"
  if [ -s "$lpr" ]; then
    redact < "$lpr" > "$state/live-push.tmp" 2>/dev/null || true
    if ! cmp -s "$state/live-push.tmp" "$dir/$lprreg" 2>/dev/null; then
      cp -f "$state/live-push.tmp" "$dir/$lprreg" 2>/dev/null && grew=1
    fi
  fi

  # The frame itself, the moment it lands. The artifact only exists once the job ends, so a lane
  # held open for hours cannot hand over its own evidence: run 50714475017 satisfied all four
  # capture conditions at 02:58 and its PNG was unreachable until the job was cancelled. Publishing
  # it beside the console costs one small binary per lane and removes that whole class of wait.
  local wrel="win/$GITHUB_RUN_ID-$variant.png" wsrc="$out/hostshare/guest-settings.png"
  if [ -s "$wsrc" ]; then
    mkdir -p "$dir/win" 2>/dev/null || true
    if ! cmp -s "$wsrc" "$dir/$wrel" 2>/dev/null; then
      cp -f "$wsrc" "$dir/$wrel" 2>/dev/null && grew=1
    fi
  fi
  [ "$grew" = 1 ] || return 0
  git -C "$dir" add -A >/dev/null 2>&1 || true
  git -C "$dir" -c user.name=live-log -c user.email=live-log@users.noreply.github.com \
    commit -qm "console $(date -u '+%H:%M:%SZ')" >/dev/null 2>&1 || true
  if timeout 45 git -C "$dir" push -q origin "HEAD:refs/heads/$br" >/dev/null 2>>"$out/live-push.log"; then
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') pushed console=$(feed_size "$dir/$rel") logcat=$(feed_size "$dir/$lcrel") host=$(feed_size "$dir/$hrel") bytes" >> "$out/live-push.log"
  else
    echo "$(date -u '+%Y-%m-%dT%H:%M:%SZ') HARNESS-LIVELOG-FAILED $GITHUB_RUN_ID push rejected or timed out" >> "$out/live-push.log"
  fi
  return 0
}
