#!/bin/sh
# Assert the frame verdict on the four real captures this check was calibrated on.
# Each fixture states the exit code and the reason string it must produce.
set -u
here=$(cd "$(dirname "$0")" && pwd)
rc_all=0

check() { # name expected_exit expected_reason_fragment
  name=$1; want_rc=$2; want_reason=$3
  out=$(python3 "$here/tests-check-frame.py" "$here/tests-fixtures-$name" 2>&1)
  rc=$?
  verdict=$(printf '%s\n' "$out" | grep '^verdict=' | tail -1)
  if [ "$rc" = "$want_rc" ] && printf '%s' "$verdict" | grep -q "reason=$want_reason"; then
    printf 'PASS %-22s exit=%s %s\n' "$name" "$rc" "$verdict"
  else
    printf 'FAIL %-22s exit=%s want=%s/%s got=%s\n' "$name" "$rc" "$want_rc" "$want_reason" "$verdict"
    printf '%s\n' "$out" | sed 's/^/     /'
    rc_all=1
  fi
}

check dialog-over-page.png 1 dialog-over-page
check clean-page-f.png     0 clean-page
check clean-page-h.png     0 clean-page
check anr-no-page.png      2 no-page
exit $rc_all
