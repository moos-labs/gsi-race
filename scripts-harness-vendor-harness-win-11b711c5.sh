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
real_settings_window() {  # reads the attempt's dump on stdin
  awk '
    /com\.android\.settings\// && !/FallbackHome/ {blk=$0; n=9; next}
    n>0 {blk=blk "\n" $0; n--; if ($0 ~ /mHasSurface=true|isVisible=true/) {print blk; exit}}'
}
fallback_home_window() {  # reads the attempt's dump on stdin
  grep -a 'com\.android\.settings/com\.android\.settings\.FallbackHome' | head -1
}
window_component() {
  printf '%s' "$1" | grep -aoE 'com\.android\.settings/[^ }]*' | head -1
}
# Moos's three questions - which activity has focus, which app owns it, and whether the user is
# unlocked - were unanswerable from every artifact we hold, because nothing in this script asked
# them. Run 50810873822's HARNESS-WIN-ACTIVITY dump held three Task lines and nothing else: the
# mResumedActivity line, if the guest printed one, was dropped by `head -3 | cut -c1-400` before it
# reached the console. These print the answers beside the attempt they belong to, at the same
# uptime, with nothing inferred.
probe_field() {  # $1=value ; prints the value, or none when it is empty
  case "${1:-}" in
    '') printf 'none' ;;
    *) printf '%s' "$1" ;;
  esac
}
focus_line() {  # reads a window dump on stdin ; prints its mCurrentFocus or mFocusedApp line, or nothing
  grep -a "$1" | head -1 | tr -d '\r' | cut -c1-160
}

# The readiness test that matters is not the boot animation. On 50829786045 the animation was
# stopped at uptime 882, the probe at 903 showed settings_pid=none and mFocusedApp=null, and by 919
# mFocusedApp was ActivityRecord{176648055 u0 com.android.settings/.FallbackHome t5} with the
# settings process running: the device was in the placeholder home, so `am start` was delivered to a
# running top-most instance instead of opening a page. That one field names the problem and it was
# invisible until the probe printed it.
# Attempt 5 on 50829786045 is the case that settles what readiness means: mFocusedApp named
# com.android.launcher3/.uioverrides.QuickstepLauncher in task t6, and mCurrentFocus was still null.
# The home app was running and no window had input focus, so a tap had nowhere to land and the
# intent had nowhere to arrive. "A launcher is focused" is therefore not the gate; "a window whose
# package is a launcher holds input focus" is.
FOCUS_NOW=
APP_NOW=
window_focus_now() {  # one dumpsys window ; sets FOCUS_NOW and APP_NOW, empty when absent
  local dump
  dump=$(timeout 8 /system/bin/dumpsys window 2>/dev/null | grep -aE 'mCurrentFocus|mFocusedApp' | head -2 | tr -d '\r')
  FOCUS_NOW=$(printf '%s\n' "$dump" | focus_line mCurrentFocus)
  APP_NOW=$(printf '%s\n' "$dump" | focus_line mFocusedApp)
}
focus_window_is_launcher() {  # $1=mCurrentFocus line ; true when it names a launcher window
  printf '%s' "${1:-}" | grep -qE 'mCurrentFocus=Window\{[^}]*com\.android\.launcher3/'
}
app_is_placeholder() {  # $1=mFocusedApp line ; true when the focused app is the settings placeholder
  printf '%s' "${1:-}" | grep -q 'com\.android\.settings/\.FallbackHome'
}
settings_pid_now() {  # prints the settings pids comma-separated, or none
  local p
  p=$(pidof com.android.settings 2>/dev/null | tr ' ' ',')
  case "$p" in '') printf 'none' ;; *) printf '%s' "$p" ;; esac
}
# The `is-user-unlocked` subcommand of cmd does not exist in this image, and the probe printed the shell's
# own error text into a field that is supposed to carry state. Read the property, then dumpsys user,
# and when neither answers say UNKNOWN and name the source that was tried.
USER_UNLOCK_SRC=none
user_unlocked_now() {
  local v
  USER_UNLOCK_SRC=none
  v=$(getprop sys.user.0.ce_available 2>/dev/null | tr -d '\r')
  if [ -n "$v" ]; then USER_UNLOCK_SRC=ce_available; printf '%s' "$v"; return 0; fi
  v=$(timeout 8 /system/bin/dumpsys user 2>/dev/null | grep -m1 -aE 'State:' | tr -d '\r' | cut -c1-120)
  if [ -n "$v" ]; then USER_UNLOCK_SRC=dumpsys_user; printf '%s' "$v"; return 0; fi
  printf 'UNKNOWN'
}

# One dump per attempt, and one source for everything read from it. The list and the count used to
# be taken from different calls: the list from `dumpsys window windows`, the count from whichever
# of the two forms answered. Run 50782473606 printed settings=12/26/25/0 with the source flipping to
# visible-apps on the last of them, so that series was two instruments rather than a window count
# moving. Whatever answers first is now used for the list, the count and the window tests in the
# same attempt, every line carries via=<source>, and a source that answered nothing prints
# unavailable rather than 0, because 0 reads as a real zero.
window_dump() {  # sets WIN_DUMP, WIN_SOURCE, WIN_ERR; returns 1 when neither form answered
  # Both forms are asked twice before the source is called dead. Run 50792793873 attempts 6-8 read
  # via=unavailable while system_server was being replaced (none at uptime 887, new pid at 924), so
  # the dump had nothing to answer with for about 37s; one retry rides out a restart instead of
  # spending attempts blind. stderr is kept, because "printed nothing" with no error text is the
  # shape that made this unreadable: the failed line now carries its first line.
  WIN_ERR=
  : "${TMPWINERR:=/data/local/tmp/harness-winerr.txt}"
  for _try in 1 2; do
    WIN_SOURCE=windows
    WIN_DUMP=$(dumpsys window windows 2>"$TMPWINERR")
    [ -n "$WIN_DUMP" ] && return 0
    WIN_SOURCE=visible-apps
    WIN_DUMP=$(dumpsys window visible-apps 2>"$TMPWINERR")
    [ -n "$WIN_DUMP" ] && return 0
    WIN_ERR=$(head -1 "$TMPWINERR" 2>/dev/null | tr -d '\r' | cut -c1-120)
    [ "$_try" = 1 ] && sleep 5
  done
  WIN_SOURCE=unavailable
  WIN_DUMP=
  return 1
}
settings_window_count() {  # $1=source; reads the attempt's dump on stdin; matching lines, nothing else
  if [ "${1:-}" = unavailable ]; then printf 'source-failed\n'; return 0; fi
  grep -ac 'com\.android\.settings'
}
window_titles() {  # reads the attempt's dump on stdin; every title, untruncated
  grep -aE 'Window\{' | sed 's/.*u0 //; s/}.*//' | tr '\n' ','
}
# The image lands in Setup Wizard and its WelcomeActivity keeps the top window, so a Settings
# activity that is started resumes but never draws over it: run 50782473606 attempt 18 listed
# org.lineageos.setupwizard/org.lineageos.setupwizard.WelcomeActivity above every Settings
# window, and the 18-attempt loop ended missing with a clean set that could not exist. Clear the
# wizard before Settings is launched, say what it read before and after, and launch once so the
# window loop has something real to watch.
clear_setup_wizard() {
  say "HARNESS-WIN-WIZARD before setup_complete=$(settings get secure user_setup_complete 2>/dev/null) provisioned=$(settings get global device_provisioned 2>/dev/null) top=$(dumpsys window windows 2>/dev/null | grep -aE 'Window\{' | sed 's/.*u0 //; s/}.*//' | head -3 | tr '\n' ',') uptime=$(cut -d. -f1 /proc/uptime)"
  settings put secure user_setup_complete 1 2>/dev/null
  settings put global device_provisioned 1 2>/dev/null
  pm disable-user --user 0 org.lineageos.setupwizard >/dev/null 2>&1
  am force-stop org.lineageos.setupwizard >/dev/null 2>&1
  say "HARNESS-WIN-WIZARD after setup_complete=$(settings get secure user_setup_complete 2>/dev/null) provisioned=$(settings get global device_provisioned 2>/dev/null) wizard_in_disabled_list=$(pm list packages -d 2>/dev/null | grep -ac org.lineageos.setupwizard) uptime=$(cut -d. -f1 /proc/uptime)"
  # The start is deferred, not fired here. Run 50799549366 spent the only real Settings window it
  # ever got on an animation that had not finished: attempts 1 and 2 at uptime 779 and 796 had
  # settings_window=yes and the gate refused both on bootanim_svc=running, the animation stopped at
  # 878, and from attempt 6 to attempt 18 - thirteen attempts with the animation stopped - Settings
  # never appeared again. Launching while the animation owns the screen buys a window that is gone
  # by the time the animation is done, so the intent waits for the animation to stop and is re-fired
  # if the window service goes away underneath it.
  say "HARNESS-WIN-AM attempt=pre-window deferred=bootanim reason=the intent is fired once the boot animation has stopped, and again after a window-service loss (run 50799549366 lost its only real Settings window to a running animation)"
}
# One start per trigger, one trigger per poll: the animation stopping (once), or the window service
# coming back after a loss. `started` and `service_lost` are the loop's state, not this function's.
maybe_start_settings() {  # $1=attempt $2=bootanim_svc $3=system_server pid $4=service_lost yes|no
  [ "${2:-}" != running ] || return 0
  case "${3:-}" in ''|none) return 0 ;; esac
  FOCUS_NOW=; APP_NOW=
  if [ "${started:-no}" = no ] || [ "${4:-no}" = yes ]; then
    # Do not fire into the placeholder. Force-stopping com.android.settings is not the answer here:
    # on 50829786045 the focused app is com.android.settings/.FallbackHome in task t5, so the
    # package hosting it IS the device's current home task, and killing it would remove the home
    # the device is using. Wait for a real home instead, bounded, and record every poll and the
    # timeout, so a lane can tell "never became ready" from "became ready late".
    waited=0
    window_focus_now
    while ! focus_window_is_launcher "$FOCUS_NOW" && [ "$waited" -lt "${WIN_HOME_WAIT:-300}" ]; do
      say "HARNESS-WIN-HOME-WAIT waited=${waited}s focus=$(probe_field "$FOCUS_NOW") focused_app=$(probe_field "$APP_NOW") uptime=$(cut -d. -f1 /proc/uptime)"
      sleep 10
      waited=$((waited + 10))
      window_focus_now
    done
    if ! focus_window_is_launcher "$FOCUS_NOW"; then
      say "HARNESS-WIN-HOME-WAIT timed_out=yes waited=${waited}s focus=$(probe_field "$FOCUS_NOW") focused_app=$(probe_field "$APP_NOW") uptime=$(cut -d. -f1 /proc/uptime) - firing anyway, the record says no launcher window held input focus"
    fi
  fi
  if [ "${started:-no}" = no ]; then
    say "HARNESS-WIN-AM attempt=$1 via=bootanim-stopped ss=$3 focus=$(probe_field "$FOCUS_NOW") focused_app=$(probe_field "$APP_NOW") $(/system/bin/am start -a android.settings.DEVICE_INFO_SETTINGS 2>&1 | head -2 | tr '\n' ' ')"
    started=yes
    service_lost=no
    return 0
  fi
  if [ "${4:-no}" = yes ]; then
    say "HARNESS-WIN-AM attempt=$1 via=ss-return ss=$3 focus=$(probe_field "$FOCUS_NOW") focused_app=$(probe_field "$APP_NOW") $(/system/bin/am start -a android.settings.DEVICE_INFO_SETTINGS 2>&1 | head -2 | tr '\n' ' ')"
    service_lost=no
  fi
}
clear_setup_wizard
win_state=missing
attempt=0
started=no; service_lost=no
WIN_DUMP=; WIN_SOURCE=unavailable; WIN_ERR=
TMPWINERR=/data/local/tmp/harness-winerr.txt
ss_starts=0; ss_prev=
while [ "$attempt" -lt 18 ]; do
  attempt=$((attempt + 1))
  anim=$(getprop init.svc.bootanim)
  # Count the framework restarts the loop itself sees. 50829786045 came up with system_server 1566
  # at uptime 273, was gone by 529, back as 3405 at 561, again as 5492 at 810, gone by 820 and back
  # as 5874 at 848, with zygote killed twice and apexd started three times. A gate tuned on a device
  # that restarts every few minutes measures the restarts, not the gate, so the count is recorded
  # beside the verdict rather than left to be reconstructed from the console by hand.
  ss_now=$(pidof -s system_server 2>/dev/null)
  case "${ss_now:-}" in
    ''|*[!0-9]*) : ;;
    *) if [ -n "${ss_prev:-}" ] && [ "$ss_now" != "$ss_prev" ]; then ss_starts=$((ss_starts + 1)); fi
       [ -n "${ss_prev:-}" ] || ss_starts=$((ss_starts + 1))
       ss_prev=$ss_now ;;
  esac
  maybe_start_settings "$attempt" "${anim:-unset}" "$(pidof -s system_server 2>/dev/null || echo none)" "${service_lost:-no}"
  window_dump || true
  if [ "$WIN_SOURCE" = unavailable ]; then
    titles=source-unavailable
    wc_n=source-failed
  else
    titles=$(printf '%s\n' "$WIN_DUMP" | window_titles)
    wc_n=$(printf '%s\n' "$WIN_DUMP" | settings_window_count "$WIN_SOURCE")
  fi
  surface=$(printf '%s\n' "$WIN_DUMP" | real_settings_window)
  fallback=$(printf '%s\n' "$WIN_DUMP" | fallback_home_window)
  say "HARNESS-WIN-WINDOW-TRY attempt=$attempt via=$WIN_SOURCE ss=$(pidof -s system_server 2>/dev/null || echo none) winerr=${WIN_ERR:-none} hw_timeout=$(getprop ro.hw_timeout_multiplier) bootanim_svc=${anim:-unset} settings_window=$([ -n "$surface" ] && echo yes || echo no) placeholder_window=$([ -n "$fallback" ] && echo yes || echo no) placeholder_focused=$(app_is_placeholder "$(printf '%s\n' "$WIN_DUMP" | focus_line mFocusedApp)" && echo yes || echo no) component=$(window_component "$surface") windows=[${titles:-none}] focused_app=$(probe_field "$(printf '%s\n' "$WIN_DUMP" | focus_line mFocusedApp)") settings_pid=$(settings_pid_now) uptime=$(cut -d. -f1 /proc/uptime)"
  say "HARNESS-WIN-WINDOWS-COUNT attempt=$attempt settings=$wc_n uptime=$(cut -d. -f1 /proc/uptime) via=$WIN_SOURCE"
  # The window dump carries the focus lines when the guest prints them; when it does not, take one
  # `dumpsys window` and read them there, and say which source answered so the line cannot be read
  # as more than it is.
  probe_focus=$(printf '%s\n' "$WIN_DUMP" | focus_line mCurrentFocus)
  probe_app=$(printf '%s\n' "$WIN_DUMP" | focus_line mFocusedApp)
  probe_src=win_dump
  if [ -z "$probe_focus" ] && [ -z "$probe_app" ]; then
    probe_policy=$(dumpsys window 2>/dev/null | grep -aE 'mCurrentFocus|mFocusedApp' | head -2)
    probe_focus=$(printf '%s\n' "$probe_policy" | focus_line mCurrentFocus)
    probe_app=$(printf '%s\n' "$probe_policy" | focus_line mFocusedApp)
    probe_src=dumpsys_window
  fi
  probe_unlock=$(user_unlocked_now); probe_unlock_src=$USER_UNLOCK_SRC
  probe_settings=$(settings_pid_now)
  say "HARNESS-WIN-PROBE attempt=$attempt focus=$(probe_field "$probe_focus") focused_app=$(probe_field "$probe_app") user_unlocked=$(probe_field "$probe_unlock") user_unlocked_source=$probe_unlock_src settings_pid=$probe_settings source=$probe_src uptime=$(cut -d. -f1 /proc/uptime)"
  # A window dump that cannot find the service, or one that answers nothing at all, is a framework
  # death: remember it so the next poll re-fires the intent once the service answers again.
  case "${WIN_ERR:-}" in *"Can't find service: window"*) service_lost=yes ;; esac
  [ "$WIN_SOURCE" = unavailable ] && service_lost=yes
  if [ -n "$surface" ] && [ "${anim:-}" != running ]; then
    win_state=found
    WIN_COMPONENT=$(window_component "$surface")
    break
  fi
  sleep 10
done
say "HARNESS-WIN-RESTARTS system_server_starts=$ss_starts last_pid=${ss_prev:-none} attempts=$attempt uptime=$(cut -d. -f1 /proc/uptime)"
say "HARNESS-WIN-WINDOW attempt=$attempt state=$win_state component=${WIN_COMPONENT:-none} via=$WIN_SOURCE hw_timeout=$(getprop ro.hw_timeout_multiplier) bootanim_svc=$(getprop init.svc.bootanim) $(printf '%s\n' "$WIN_DUMP" | real_settings_window | tr '\n' '|' | cut -c1-500)"
say "HARNESS-WIN-ACTIVITY $(dumpsys activity activities 2>/dev/null | grep -aE 'mResumedActivity|topResumedActivity|visible=true' | head -3 | tr '\n' '|' | cut -c1-400)"
if [ "$win_state" != found ]; then
  if [ -n "$(printf '%s\n' "$WIN_DUMP" | fallback_home_window)" ]; then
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

# The window loop's gate is a poll, not an instant. It can pass on one attempt and the animation can
# be back before the screencap, and this stage runs minutes after that loop in any case. Re-check
# the animation where the picture is actually taken and refuse there, so a boot animation can never
# be carried out as a Settings frame.
capture_gate() {  # $1=attempt $2=init.svc.bootanim ; prints the refusal and returns 1 when running
  case "${2:-}" in
    running)
      say "HARNESS-WIN-capture-refused attempt=$1 reason=bootanim-running bootanim_svc=$2 uptime=$(cut -d. -f1 /proc/uptime)"
      return 1 ;;
  esac
  return 0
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
  capture_gate "$n" "$(getprop init.svc.bootanim)" || continue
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
  # Keep every attempt before any decision. Run 50792793873 attempt 5 had the Settings activity
  # resumed and 18038 bytes and was thrown away as FRAME-EMPTY on size alone; the guest then
  # overwrote it, so the one frame that might have been the page was lost. A rejected frame is
  # still evidence and the host decides on its pixels, not on this line.
  mount -t 9p -o trans=virtio,version=9p2000.L hostshare /mnt/host 2>/dev/null
  if cp /data/local/tmp/harness-win.png "/mnt/host/guest-settings-attempt-$n.png" 2>/dev/null; then
    say "HARNESS-WIN-KEPT attempt=$n path=guest-settings-attempt-$n.png bytes=$fbytes"
  else
    say "HARNESS-WIN-KEPT attempt=$n path=none bytes=$fbytes reason=host-share-unwritable"
  fi
  case "$activity_after" in
    *com.android.settings/.Settings\$*) resumed_settings=yes ;;
    *) resumed_settings=no ;;
  esac
  say "HARNESS-WIN-SIZE attempt=$n bytes=$fbytes resumed_settings=$resumed_settings"
  # Window state is not content. Run 50718849032 met all four window conditions and screencapped a
  # blank surface: 7297 bytes against 42072 and 42921 for the two drawn pages on the same image.
  # A PNG that small is an empty frame, not a capture, so it does not end the loop.
  # A size floor measures PNG compressibility, not content: a dark drawn page with a dialog is
  # about 18 KB on this image and a blank surface about 7 KB, so 20000 rejected real pages. This
  # is a crash guard only, low enough that no truncated or empty file passes and low enough to
  # keep a real dark page; the pixel verdict is the host's job (scripts/check-frame.py).
  if [ "${fbytes:-0}" -lt "${WIN_MIN_PNG_BYTES:-5000}" ] 2>/dev/null; then
    say "HARNESS-WIN-FRAME-EMPTY attempt=$n bytes=$fbytes min=${WIN_MIN_PNG_BYTES:-5000} resumed=[$(resumed_activity)] - retrying, this frame cannot be a screen"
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
say "HARNESS-WIN-PNG bytes=$PBYTES w=${PW:-0} h=${PH:-0} hash=$PHASH hw_timeout=$(getprop ro.hw_timeout_multiplier) window_state=${win_state:-missing} component=${WIN_COMPONENT:-none} bootanim_svc=$(getprop init.svc.bootanim)"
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
