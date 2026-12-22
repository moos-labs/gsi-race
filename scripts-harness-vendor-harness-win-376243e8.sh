#!/system/bin/sh
# The image has no adbd at all (adbd is in com.android.adbd.capex and never starts in this VM),
# so the guest cannot be asked for a screenshot over adb. The hvc1 root shell and this console
# can still run commands inside the guest, and screencap writes a real PNG of the guest's own
# framebuffer. Carry it out over the console as base64 with explicit markers: toybox here has
# no fold applet, so base64 wraps itself with -w 76.
OUT=/dev/ttyAMA0
say() { echo "$*" > $OUT; }
# What the bootloader control block holds now: if it still says boot-fastboot the guest will
# come back to fastbootd instead of the system, and this line is the proof either way.
MISC=/dev/block/by-name/misc
say "HARNESS-MISC cmd=[$(dd if=$MISC bs=1 count=13 2>/dev/null | tr -c '[:print:]' '.')]"
say "HARNESS-SCRIPT name=harness-win pid=$$ uid=$(id -u) uptime=$(cut -d. -f1 /proc/uptime)"
say "HARNESS-WIN-ENTER uptime=$(cut -d. -f1 /proc/uptime) flag=$([ -f /vendor/etc/harness-win.on ] && echo yes || echo no)"
[ -f /vendor/etc/harness-win.on ] || { say "HARNESS-WIN-OFF"; exit 0; }

i=0
while [ "$i" -lt 1200 ]; do
  [ "$(getprop sys.boot_completed)" = "1" ] && break
  sleep 2
  i=$((i + 2))
done
# The control transcript: commands with their real output, so the artifact itself proves the
# guest can be driven, not just observed.
ctl() { say "CTL$ $*"; "$@" 2>&1 | head -6 | sed 's/^/CTL> /' > $OUT; }
ctl getprop ro.build.version.release
ctl getprop ro.lineage.build.version
ctl ls /system/system_ext/priv-app/Settings
ctl /system/bin/am start -a android.settings.DEVICE_INFO_SETTINGS
# odsign writes to logcat, not to the kernel console, so the host cannot see its done-markers in
# serial.log. Ask the guest for them and print them here, which puts them where the host reads.
say "HARNESS-ODSIGN $(/system/bin/logcat -b all -d 2>/dev/null | grep -aE 'odsign\.(key|verification)\.done' | head -4 | tr '\n' '|' | cut -c1-400)"
say "HARNESS-WIN-BOOTED boot_completed=$(getprop sys.boot_completed) waited=${i}s uptime=$(cut -d. -f1 /proc/uptime)"
# Do not stake the picture on one moment: this image's system_server can still be settling, and a
# frame taken too early is the boot animation. Try the page a few times, keep the first frame that
# is big enough to be a real screen, and say which attempt produced it.
n=0
while [ "$n" -lt 6 ]; do
  n=$((n + 1))
  say "HARNESS-WIN-AM attempt=$n $(/system/bin/am start -a android.settings.DEVICE_INFO_SETTINGS 2>&1 | head -2 | tr '\n' ' ')"
  sleep 30
  say "HARNESS-WIN-SCREENCAP attempt=$n uptime=$(cut -d. -f1 /proc/uptime)"
  # Write to a temp name, sync, then rename: a reader never sees a half-written PNG, and the
  # size the guest reports is the size of a complete file.
  /system/bin/screencap -p /data/local/tmp/harness-win.tmp 2>&1
  sync
  mv -f /data/local/tmp/harness-win.tmp /data/local/tmp/harness-win.png 2>/dev/null || cp -f /data/local/tmp/harness-win.tmp /data/local/tmp/harness-win.png
  bytes=$(wc -c < /data/local/tmp/harness-win.png 2>/dev/null || echo 0)
  say "HARNESS-WIN-SIZE attempt=$n bytes=$bytes"
  [ "$bytes" -gt 20000 ] && break
  sleep 30
done
say "HARNESS-WIN-SETTINGS-ACTIVITY $(/system/bin/dumpsys activity activities 2>/dev/null | grep -m1 -o 'mResumedActivity[^\n]*' | cut -c1-120)"
# The picture has to prove itself. Print the size, the dimensions out of the PNG header and a
# hash of the exact file, so a truncated copy can never pass for a screenshot: the pass compares
# this line against the file that actually arrives on the host.
PNG=/data/local/tmp/harness-win.png
PBYTES=$(wc -c < "$PNG" 2>/dev/null || echo 0)
PWH=$(od -An -tu1 -j16 -N8 "$PNG" 2>/dev/null | awk 'NF==8 {w=$1*16777216+$2*65536+$3*256+$4; h=$5*16777216+$6*65536+$7*256+$8; print w" "h}')
PW=$(printf '%s' "$PWH" | cut -d' ' -f1); PH=$(printf '%s' "$PWH" | cut -d' ' -f2)
PHASH=$(sha256sum "$PNG" 2>/dev/null | cut -d' ' -f1)
[ -n "$PHASH" ] || PHASH="cksum$(cksum "$PNG" 2>/dev/null | cut -d' ' -f1)"
say "HARNESS-WIN-PNG bytes=$PBYTES w=${PW:-0} h=${PH:-0} hash=$PHASH"
# Straight to the host share when it is there: no base64, no lost lines.
mkdir -p /mnt/host 2>/dev/null
mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host 2>/dev/null
if mountpoint -q /mnt/host 2>/dev/null; then
  cp /data/local/tmp/harness-win.png /mnt/host/guest-settings.png 2>&1
  say "HARNESS-WIN-HOSTSHARE bytes=$(wc -c < /mnt/host/guest-settings.png 2>/dev/null)"
else
  say "HARNESS-WIN-HOSTSHARE absent"
fi
# The console carries a 64-byte stub, not the picture: base64 of a PNG this size drops lines on
# this console and once produced a truncated file that looked like a result. The 9p share is the
# only route the pass accepts; the stub is just proof the file existed at this moment.
say "===WINPNG-STUB $(dd if=/data/local/tmp/harness-win.png bs=1 count=64 2>/dev/null | base64 -w 0 2>/dev/null)==="
say "HARNESS-WIN-END"
