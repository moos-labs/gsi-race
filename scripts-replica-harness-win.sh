#!/system/bin/sh
# Moos's capture, exactly: Settings' About page, then a base64 dump of the PNG over
# /dev/ttyAMA0 between markers. Runs once per sys.boot_completed=1.
OUT=/dev/ttyAMA0
say() { echo "$*" > $OUT; }

say "REPLICA-WIN-ENTER uptime=$(cut -d. -f1 /proc/uptime)"

# Provisioned and setup complete, error dialogs hidden, before anything is started.
settings put global device_provisioned 1
settings put secure user_setup_complete 1
settings put global hide_error_dialogs 1

# Keyguard disabled and unlocked before each capture.
locksettings set-disabled true
input keyevent 82
wm dismiss-keyguard

# Density 80.
wm density 80

PNG=/data/local/tmp/replica-settings.png
n=0
while [ "$n" -lt 4 ]; do
  n=$((n + 1))
  say "REPLICA-WIN-AM attempt=$n $(/system/bin/am start -n com.android.settings/.Settings\$MyDeviceInfoActivity 2>&1 | head -2 | tr '\n' ' ')"
  sleep 20
  wm dismiss-keyguard
  /system/bin/screencap -p "$PNG"
  sync
  say "REPLICA-WIN-SIZE attempt=$n bytes=$(wc -c < "$PNG" 2>/dev/null || echo 0)"
  bytes=$(wc -c < "$PNG" 2>/dev/null || echo 0)
  [ "$bytes" -gt 20000 ] && break
  sleep 10
done

say "REPLICA-WIN-PNG bytes=$(wc -c < "$PNG" 2>/dev/null || echo 0) w=$(od -An -tu1 -j16 -N4 "$PNG" 2>/dev/null | awk '{print $1*16777216+$2*65536+$3*256+$4}') h=$(od -An -tu1 -j20 -N4 "$PNG" 2>/dev/null | awk '{print $1*16777216+$2*65536+$3*256+$4}')"
say "===REPLICA-PNG-BEGIN==="
base64 "$PNG" 2>/dev/null > $OUT
say "===REPLICA-PNG-END==="
say "REPLICA-WIN-END uptime=$(cut -d. -f1 /proc/uptime)"
