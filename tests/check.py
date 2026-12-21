#!/usr/bin/env python3
"""LLM-free GSI race checks. Run at quarter hours and at every runner start.
Usage: check.py [race_md_path]  — defaults to RACE.md beside this file's repo root.
Exit 0 all pass, 1 failures listed."""
import re, sys, pathlib
p = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "RACE.md")
s = p.read_text()
checks = [
 ("english-only headers", "## Goal" in s),
 ("15s rule", "15 seconds" in s),
 ("5min merge rule", "5 minutes" in s),
 ("stability first order", "stability first, realtime control second, drawing last" in s),
 ("stream gate", "stream" in s.lower() and "hard stop" in s),
 ("capture gate 4", "Capture gate" in s),
 ("build.prop hash", "a84de5aa57503072aac70e446aab709b9c424acb47d15e1c756c6ec34ee6a9c0" in s),
 ("arm64 only", "arm64 only" in s),
 ("no x86 rom/app", "x86" in s),
 ("boot range", "954" in s),
 ("adb mechanism", "ctl.start adbd" in s),
 ("test suite rule", "test suite" in s.lower()),
]
fails = [n for n, ok in checks if not ok]
for n, ok in checks:
    print(("PASS " if ok else "FAIL ") + n)
sys.exit(1 if fails else 0)
