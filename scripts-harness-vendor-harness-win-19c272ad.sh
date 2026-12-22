#!/system/bin/sh
# The image does not reliably expose adbd after flash, so do not depend on adb for a screenshot. The hvc1 root shell and this console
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

# Read-only samples spanning the flashed boot; only emit when the observed PID changes.
observe_stability() {
  prev=unset
  ticks=0
  while [ "$ticks" -lt 180 ]; do
    pid=$(pidof -s system_server 2>/dev/null)
    case "$pid" in ''|*[!0-9]*) pid=none ;; esac
    if [ "$pid" != "$prev" ]; then
      say "HARNESS-STABILITY system_server=$pid uptime=$(cut -d. -f1 /proc/uptime)"
      prev=$pid
    fi
    ticks=$((ticks + 1))
    # 8s while the system is up, 30s while it is still coming up: our own polling must not take a
    # vCPU from the framework it is measuring (see the watchdog NMI dump in run 50707537548).
    if [ "$(getprop sys.boot_completed)" = "1" ]; then sleep 8; else sleep 30; fi
  done
}
observe_stability &
# Goal: name why the framework disappears, not only that it did. On run 50746900288 the host
# could not ask over adb - all 44 `adb shell getprop` calls returned `error: closed` - so this
# samples the console and carries the evidence out through the 9p share the screenshot already
# uses. Two seconds is tighter than the 12-second gap the 8s observe_stability loop let through
# (system_server present at uptime 1500, gone at 1512); every sample is recorded with its uptime
# and pid list, and a change of pid set triggers a dump. The dump runs on this loop, so the
# sampling gap it causes is measured and printed rather than silently lost.
sample_system_server() {
  mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host 2>/dev/null
  ss_prev=unset
  while :; do
    ss_up=$(cut -d. -f1 /proc/uptime)
    ss_pids=$(pidof system_server 2>/dev/null | tr ' ' ',')
    [ -n "$ss_pids" ] || ss_pids=none
    echo "$(date -u +%FT%TZ) uptime=$ss_up pids=$ss_pids" >> /mnt/host/ss-samples.txt 2>/dev/null
    if [ "$ss_prev" != unset ] && [ "$ss_pids" != "$ss_prev" ]; then
      ss_t0=$(cut -d. -f1 /proc/uptime)
      say "HARNESS-SS-TRANSITION uptime=$ss_up before=$ss_prev after=$ss_pids"
      logcat -d -b all > "/mnt/host/ss-dump-$ss_up-logcat.txt" 2>/dev/null
      dmesg > "/mnt/host/ss-dump-$ss_up-dmesg.txt" 2>/dev/null
      logcat -d -b all -s init > "/mnt/host/ss-dump-$ss_up-init.txt" 2>/dev/null
      ss_t1=$(cut -d. -f1 /proc/uptime)
      say "HARNESS-SS-DUMP uptime=$ss_up files=logcat,dmesg,init gap_s=$((ss_t1 - ss_t0))"
    fi
    ss_prev=$ss_pids
    sleep 2
  done
}
sample_system_server &
say "HARNESS-PERF-CONFIG uptime=$(cut -d. -f1 /proc/uptime) hw_timeout=$(getprop ro.hw_timeout_multiplier) boot_hw_timeout=$(getprop ro.boot.hw_timeout_multiplier)"


# The crash-buffer record names the process being dumped, while kernel init lines only
# name the crash_dump64/32 helper. Export only helper PID and target process, not log bodies.
report_input_axes() {
  # Device capability inventory only, never live keystrokes or taps.
  timeout 6 /system/bin/getevent -lp 2>/dev/null |
    awk '/add device/ {dev=$NF} /^[[:space:]]*name:/ {name=$0}
         /ABS_(X|Y|MT_POSITION_X|MT_POSITION_Y)[[:space:]]*:/ {
           printf "HARNESS-INPUT node=%s %s %s\n", dev, name, $0
         }' > "$OUT"
}

report_crash_targets() {
  timeout 6 /system/bin/logcat -b crash -d -v brief -s DEBUG:F 2>/dev/null |
    sed -nE 's/^F\/DEBUG[[:space:]]*\([[:space:]]*([0-9]+)[[:space:]]*\):.*>>>[[:space:]]*([[:alnum:]_.:+@/-]+)[[:space:]]*<<<.*/HARNESS-CRASH helper=\1 process=\2/p' |
    sort -u | tail -80 > "$OUT"
}

# Wait for boot_completed, with a ceiling that a slow-but-alive boot can use and a dead one cannot.
# The guest cannot see the host console growing, so progress is measured where the guest can see it:
# the property count climbs as services come up. 1800s covers our slowest measured image boot (954s)
# with room; a system that has added no property at all for five minutes is not booting slowly, it is
# not booting, and the script stops there instead of spending the window attempts on it.
i=0
stall=0
prev_props=$(getprop | wc -l)
while [ "$i" -lt 1800 ]; do
  [ "$(getprop sys.boot_completed)" = "1" ] && break
  sleep 5
  i=$((i + 5))
  if [ $((i % 60)) -eq 0 ]; then
    props=$(getprop | wc -l)
    if [ "${props:-0}" -gt "${prev_props:-0}" ]; then
      prev_props=$props
      stall=0
    else
      stall=$((stall + 60))
    fi
    if [ "$stall" -ge 300 ]; then
      say "HARNESS-WIN-STALL no new property for ${stall}s at uptime=$(cut -d. -f1 /proc/uptime) props=${props:-0} boot_completed=$(getprop sys.boot_completed): stopping the capture wait rather than spending attempts on a system that is not booting"
      exit 0
    fi
  fi
done
# adb over TCP. The image boots with persist.sys.usb.config=none and adb_enabled=0 because the
# userdata it was given is fresh, so init never starts adbd and host adb sits on "- waiting for
# device -". QEMU already forwards tcp:127.0.0.1:5555 to the guest, so the missing piece is adbd
# listening: setting service.adb.tcp.port and starting the service is what `adb tcpip 5555` does
# on a real device. It changes no persisted USB setting and exists only inside this disposable VM;
# nothing here is written into an image. Off unless the lane is a live runner.
adb_tcp() {
  [ -f /vendor/etc/harness-adb-tcp.on ] || { say "HARNESS-ADB-TCP off"; return 0; }
  say "HARNESS-ADB-TCP before port=$(getprop service.adb.tcp.port) adbd=$(getprop init.svc.adbd) secure=$(getprop ro.adb.secure) debuggable=$(getprop ro.debuggable) usb_config=$(getprop sys.usb.config) persist_usb=$(getprop persist.sys.usb.config)"
  setprop service.adb.tcp.port 5555
  setprop ctl.start adbd 2>&1 | head -2 | sed 's/^/HARNESS-ADB-TCP ctl> /' > $OUT
  sleep 5
  say "HARNESS-ADB-TCP after port=$(getprop service.adb.tcp.port) adbd=$(getprop init.svc.adbd)"
  # A listening socket is transport, not control. ro.adb.secure=1 means the host stays
  # `unauthorized` until its public key is in /data/misc/adb/adb_keys, owned system:system 0640 -
  # adbd silently ignores a file with the wrong owner or mode, and the failure then looks like a
  # key problem. The host leaves the key on the 9p share the guest already writes its PNG into.
  mkdir -p /mnt/host 2>/dev/null
  mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host 2>/dev/null
  if [ -f /mnt/host/adbkey.pub ]; then
    mkdir -p /data/misc/adb
    cat /mnt/host/adbkey.pub > /data/misc/adb/adb_keys
    chown system:system /data/misc/adb/adb_keys
    chmod 0640 /data/misc/adb/adb_keys
    setprop ctl.restart adbd
    sleep 3
    say "HARNESS-ADB-KEY installed bytes=$(wc -c < /data/misc/adb/adb_keys) sha256=$(sha256sum /data/misc/adb/adb_keys | cut -c1-16) owner=$(ls -ln /data/misc/adb/adb_keys | awk '{print $3":"$4}') mode=$(ls -l /data/misc/adb/adb_keys | cut -c1-10) adbd=$(getprop init.svc.adbd)"
  else
    say "HARNESS-ADB-KEY absent: no adbkey.pub on the share, so adb will report unauthorized"
  fi
  { netstat -ltn 2>/dev/null || cat /proc/net/tcp /proc/net/tcp6 2>/dev/null; } | grep -iE '5555|15B3' | head -6 | sed 's/^/HARNESS-ADB-LISTEN /' > $OUT
  say "HARNESS-ADB-TCP done"
}
adb_tcp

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
say "HARNESS-WIN-BOOTED boot_completed=$(getprop sys.boot_completed) hw_timeout=$(getprop ro.hw_timeout_multiplier) waited=${i}s uptime=$(cut -d. -f1 /proc/uptime)"
# The image's own identity, read inside the guest. adb is refused in Trade-In Mode, so the
# fingerprint gate cannot depend on it; this marker is the guest's word about what it runs.
bp_hash=$(sha256sum /system/build.prop 2>/dev/null | cut -d' ' -f1)
say "HARNESS-IMAGE-PROPS fingerprint=$(getprop ro.build.fingerprint) id=$(getprop ro.build.id) release=$(getprop ro.build.version.release) buildprop_sha256=${bp_hash:-unreadable} uptime=$(cut -d. -f1 /proc/uptime)"
# The picture is only evidence once the boot animation has exited: a frame taken before that is
# the animation, whatever the activity record says. Wait on the guest's own switch, say what it
# reads while waiting, and say plainly if it never flips.
ba=0
prev_ba=unset
while [ "$ba" -lt 420 ]; do
  exit_now=$(getprop service.bootanim.exit)
  if [ "$exit_now" != "$prev_ba" ]; then
    say "HARNESS-WIN-BOOTANIM exit=${exit_now:-unset} uptime=$(cut -d. -f1 /proc/uptime)"
    prev_ba=$exit_now
  fi
  [ "$exit_now" = "1" ] && break
  sleep 5
  ba=$((ba + 5))
done
if [ "$(getprop service.bootanim.exit)" = "1" ]; then
  say "HARNESS-WIN-BOOTANIM-DONE waited=${ba}s uptime=$(cut -d. -f1 /proc/uptime)"
else
  say "HARNESS-WIN-BOOTANIM-STUCK value=$(getprop service.bootanim.exit) waited=${ba}s uptime=$(cut -d. -f1 /proc/uptime)"
fi
# A resumed activity is not a drawn window, and service.bootanim.exit flipping to 1 is the START
# of the animation's exit, not the end of it: run 50703535537 captured at exit=1 and still got the
# three rings. So wait for the animation process to stop and for a Settings window that actually
# has a surface, print the state of every attempt verbatim, and only then capture.
# com.android.settings owns two very different windows: a real Settings activity and
# com.android.settings.FallbackHome, the "Android is starting" placeholder. A gate that only asks
# for a window owned by the Settings package passes on the placeholder and calls it a win, so
# FallbackHome is excluded by name and the accepted window's component is printed.
real_settings_window() {
  dumpsys window windows 2>/dev/null | awk '
    /com\.android\.settings\// && !/FallbackHome/ {blk=$0; n=9; next}
    n>0 {blk=blk "\n" $0; n--; if ($0 ~ /mHasSurface=true|isVisible=true/) {print blk; exit}}'
}
fallback_home_window() {
  dumpsys window windows 2>/dev/null | grep -a 'com\.android\.settings/com\.android\.settings\.FallbackHome' | head -1
}
# The capture line describes the picture. The window verdict belongs to the window loop, not to
# the frame, so it is carried here only as a labelled reference: which attempt decided it, what it
# decided and at what guest uptime. Run 50732050975 printed `window_state=missing component=none`
# beside a 47337-byte frame because the field was the loop's stored value, read as a description
# of the capture.
png_line() { # bytes w h hash hw_timeout bootanim uptime win_attempt win_state win_uptime component
  printf 'HARNESS-WIN-PNG bytes=%s w=%s h=%s hash=%s hw_timeout=%s window_verdict_attempt=%s window_verdict_state=%s window_verdict_uptime=%s component=%s bootanim_svc=%s uptime=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "${8:-none}" "${9:-unknown}" "${10:-never}" "${11:-none}" "$6" "$7"
}
window_component() {
  printf '%s' "$1" | grep -aoE 'com\.android\.settings/[^ }]*' | head -1
}

settings_window_count() {
  # The window list printed beside this is `head -6`, so a Settings window can be missing from it
  # while it exists in the window manager: a truncated list is not an absence. Count the matching
  # lines instead of listing them, because a number cannot be truncated. `dumpsys window windows`
  # is the first form; on an image where that prints nothing at all, `dumpsys window visible-apps`
  # is the fallback. The method used is printed with the count, so a reader can tell which answered.
  dump=$(dumpsys window windows 2>/dev/null)
  if [ -n "$dump" ]; then
    printf '%s windows\n' "$(printf '%s\n' "$dump" | grep -ac 'com\.android\.settings')"
  else
    printf '%s visible-apps\n' "$(dumpsys window visible-apps 2>/dev/null | grep -ac 'com\.android\.settings')"
  fi
}
win_state=missing
attempt=0
while [ "$attempt" -lt 18 ]; do
  attempt=$((attempt + 1))
  anim=$(getprop init.svc.bootanim)
  surface=$(real_settings_window)
  fallback=$(fallback_home_window)
  titles=$(dumpsys window windows 2>/dev/null | grep -aE 'Window\{' | sed 's/.*u0 //; s/}.*//' | head -6 | tr '\n' ',')
  say "HARNESS-WIN-WINDOW-TRY attempt=$attempt hw_timeout=$(getprop ro.hw_timeout_multiplier) bootanim_svc=${anim:-unset} settings_window=$([ -n "$surface" ] && echo yes || echo no) fallback_home=$([ -n "$fallback" ] && echo yes || echo no) component=$(window_component "$surface") windows=[${titles:-none}] uptime=$(cut -d. -f1 /proc/uptime)"
  wc_out=$(settings_window_count)
  wc_n=${wc_out%% *}; wc_via=${wc_out##* }
  [ -n "$wc_n" ] || { wc_n=0; wc_via=none; }
  say "HARNESS-WIN-WINDOWS-COUNT attempt=$attempt settings=$wc_n uptime=$(cut -d. -f1 /proc/uptime) via=$wc_via"
  if [ -n "$surface" ] && [ "${anim:-}" != running ]; then
    win_state=found
    WIN_COMPONENT=$(window_component "$surface")
    break
  fi
  sleep 10
done
win_checked_uptime=$(cut -d. -f1 /proc/uptime)
say "HARNESS-WIN-WINDOW attempt=$attempt state=$win_state component=${WIN_COMPONENT:-none} hw_timeout=$(getprop ro.hw_timeout_multiplier) bootanim_svc=$(getprop init.svc.bootanim) $(real_settings_window | tr '\n' '|' | cut -c1-500)"
say "HARNESS-WIN-ACTIVITY $(dumpsys activity activities 2>/dev/null | grep -aE 'mResumedActivity|topResumedActivity|visible=true' | head -3 | tr '\n' '|' | cut -c1-400)"
if [ "$win_state" != found ]; then
  if [ -n "$(fallback_home_window)" ]; then
    say "HARNESS-WIN-WINDOW-FALLBACKHOME after ${attempt} attempts: the only Settings-owned window is com.android.settings/com.android.settings.FallbackHome, the Android-is-starting placeholder, not Settings UI; the frame below is not evidence of a drawn Settings screen"
  fi
  say "HARNESS-WIN-WINDOW-MISSING after ${attempt} attempts: no real Settings window with a surface and no stopped boot animation; the frame below is not evidence of a drawn Settings screen"
fi
# Do not stake the picture on one moment: this image's system_server can still be settling, and a
# frame taken too early is the boot animation. Try the page a few times, keep the first frame that
# is big enough to be a real screen, and say which attempt produced it.
# Observe the settings and service state without enabling debugging or changing USB config.
# The start trigger is otherwise lost when system_server restarts before the host has ADB.
adb_diag() {
  phase=$1
  enabled=unknown
  if command -v timeout >/dev/null 2>&1; then
    result=$(timeout 3 /system/bin/settings get global adb_enabled 2>/dev/null) || result=
    case "$result" in 0|1|null) enabled=$result ;; esac
  fi
  sys_pid=$(pidof system_server 2>/dev/null | tr ' ' ',')
  say "HARNESS-ADB phase=$phase uptime=$(cut -d. -f1 /proc/uptime) system_server=${sys_pid:-none} adb_enabled=$enabled persistent_usb=$(getprop persist.sys.usb.config) usb_config=$(getprop sys.usb.config) usb_state=$(getprop sys.usb.state) adbd=$(getprop init.svc.adbd) bootanim=$(getprop init.svc.bootanim) tradein=$(getprop persist.adb.tradeinmode)"
}

resumed_activity() {
  timeout 6 /system/bin/dumpsys activity activities 2>/dev/null |
    awk '/(^|[[:space:]])topResumedActivity[[:space:]:=]/ && !top {top=$0}
         /(^|[[:space:]])mResumedActivity[[:space:]:=]/ && !other {other=$0}
         END {if (top) print top; else if (other) print other}' |
    tr -d '\r' | cut -c1-200
}
settings_resumed() {
  printf '%s\n' "$1" | grep -Eq '(^|[[:space:]])com\.android\.settings/[^[:space:]}]+([[:space:]}]|$)'
}
monitor_adb() {
  monitor=0
  while [ "$monitor" -lt 18 ]; do
    adb_diag monitor
    monitor=$((monitor + 1))
    sleep 8
  done
}

n=0
captured=no
while [ "$n" -lt 6 ]; do
  n=$((n + 1))
  adb_diag "attempt-$n"
  say "HARNESS-WIN-AM attempt=$n $(/system/bin/am start -a android.settings.DEVICE_INFO_SETTINGS 2>&1 | head -2 | tr '\n' ' ')"
  sleep 30
  activity=$(resumed_activity)
  if ! settings_resumed "$activity"; then
    say "HARNESS-WIN-settings-not-resumed attempt=$n before=[$activity]"
    continue
  fi
  say "HARNESS-WIN-SCREENCAP attempt=$n uptime=$(cut -d. -f1 /proc/uptime)"
  # Which surfaces the compositor is actually holding at this instant. A resumed activity is not a
  # drawn one, and when a frame comes back empty this line is the difference between "the app never
  # drew" and "the capture path grabbed the wrong layer".
  say "HARNESS-WIN-SURFACE attempt=$n $(dumpsys SurfaceFlinger --list 2>/dev/null | grep -aiE 'settings|bootanim|splash' | head -5 | tr '\n' '|' | cut -c1-300)"
  rm -f /data/local/tmp/harness-win.tmp
  if ! /system/bin/screencap -p /data/local/tmp/harness-win.tmp > "$OUT" 2>&1 || [ ! -s /data/local/tmp/harness-win.tmp ]; then
    say "HARNESS-WIN-capture-failed attempt=$n"
    continue
  fi
  activity_after=$(resumed_activity)
  if ! settings_resumed "$activity_after"; then
    say "HARNESS-WIN-settings-not-resumed attempt=$n after=[$activity_after]"
    continue
  fi
  if ! mv -f /data/local/tmp/harness-win.tmp /data/local/tmp/harness-win.png; then
    say "HARNESS-WIN-capture-failed attempt=$n could-not-move-png"
    continue
  fi
  say "HARNESS-WIN-SETTINGS-ACTIVITY $activity_after"
  fbytes=$(wc -c < /data/local/tmp/harness-win.png 2>/dev/null || echo 0)
  say "HARNESS-WIN-SIZE attempt=$n bytes=$fbytes"
  # Window state is not content. Run 50718849032 met all four window conditions and screencapped a
  # blank surface: 7297 bytes against 42072 and 42921 for the two drawn pages on the same image.
  # A PNG that small is an empty frame, not a capture, so it does not end the loop.
  if [ "${fbytes:-0}" -lt "${WIN_MIN_PNG_BYTES:-20000}" ] 2>/dev/null; then
    say "HARNESS-WIN-FRAME-EMPTY attempt=$n bytes=$fbytes min=${WIN_MIN_PNG_BYTES:-20000} resumed=[$(resumed_activity)] - retrying, this frame is not a capture"
    continue
  fi
  captured=yes
  break
done
if [ "$captured" != yes ]; then
  say "HARNESS-WIN-FAIL settings-not-resumed-or-capture-failed attempts=$n"
  say "HARNESS-WIN-END"
  report_crash_targets
  report_input_axes
  monitor_adb
  exit 1
fi
# The picture has to prove itself. Print the size, the dimensions out of the PNG header and a
# hash of the exact file, so a truncated copy can never pass for a screenshot: the pass compares
# this line against the file that actually arrives on the host.
PNG=/data/local/tmp/harness-win.png
PBYTES=$(wc -c < "$PNG" 2>/dev/null || echo 0)
PWH=$(od -An -tu1 -j16 -N8 "$PNG" 2>/dev/null | awk 'NF==8 {w=$1*16777216+$2*65536+$3*256+$4; h=$5*16777216+$6*65536+$7*256+$8; print w" "h}')
PW=$(printf '%s' "$PWH" | cut -d' ' -f1); PH=$(printf '%s' "$PWH" | cut -d' ' -f2)
PHASH=$(sha256sum "$PNG" 2>/dev/null | cut -d' ' -f1)
[ -n "$PHASH" ] || PHASH="cksum$(cksum "$PNG" 2>/dev/null | cut -d' ' -f1)"
say "$(png_line "$PBYTES" "${PW:-0}" "${PH:-0}" "$PHASH" \
  "$(getprop ro.hw_timeout_multiplier)" "$(getprop init.svc.bootanim)" "$(cut -d. -f1 /proc/uptime)" \
  "$attempt" "${win_state:-unknown}" "${win_checked_uptime:-never}" "${WIN_COMPONENT:-none}")"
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
adb_diag post-capture
report_crash_targets
report_input_axes
monitor_adb
