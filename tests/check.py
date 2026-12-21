#!/usr/bin/env python3
"""LLM-free GSI race checks: document rules + log/artifact evidence.
Usage: check.py --side moos|ins --run <id> [--race RACE.md] [--log guest.log]
Exit 0 pass, 1 fail, 2 usage/missing file (named error, no traceback)."""
import argparse, importlib.util, pathlib, re, sys


def load_frame_check():
    """The frame verdict lives in its own file so it can be run on any PNG by hand; the suite
    imports it rather than reimplementing it. Its exit code carries a reason, and the reason is
    printed with the check: exit 1 (a card on a drawn page) and exit 2 (no page) are different
    failures, and a reader that only tests zero-versus-nonzero collapses them."""
    path = pathlib.Path(__file__).with_name("check-frame.py")
    spec = importlib.util.spec_from_file_location("check_frame", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module
ap = argparse.ArgumentParser()
ap.add_argument("--side", required=True, choices=["moos", "ins"])
ap.add_argument("--run", required=True)
ap.add_argument("--race", default="RACE.md")
ap.add_argument("--log", required=True)
ap.add_argument("--win-evidence", help="optional win-evidence.txt")
ap.add_argument("--png", required=True, help="guest-settings.png; size>10000 and not ANR-sized")
ap.add_argument("--milestones", required=True, help="milestones.txt with stream-gate")
a = ap.parse_args()
p = pathlib.Path(a.race)
if not p.exists():
    print(f"side={a.side} run={a.run} FAIL missing file: {a.race}"); sys.exit(2)
s = p.read_text()
checks = [
 ("order", "stability first, realtime control second, drawing last" in s),
 ("15s", bool(re.search(r"15 seconds per turn", s))),
 ("5min", bool(re.search(r"5 minutes to accept or reject", s))),
 ("hash", "a84de5aa57503072aac70e446aab709b9c424acb47d15e1c756c6ec34ee6a9c0" in s),
 ("adb-fix", "ctl.start adbd" in s),
 ("suite", "test suite" in s.lower()),
]
if a.log:
    lp = pathlib.Path(a.log)
    if not lp.exists():
        print(f"side={a.side} run={a.run} FAIL missing log: {a.log}"); sys.exit(2)
    t = lp.read_text(errors="replace")
    checks += [
     ("boot_completed", bool(re.search(r"sys\.boot_completed=1", t))),
     ("run-id-match", a.run in t),
    ]
png = pathlib.Path(a.png)
if not png.exists():
    print(f"side={a.side} run={a.run} FAIL missing png: {a.png}"); sys.exit(2)
checks.append(("frame-pixel", png.stat().st_size > 30000))  # calibrated: F/H ~42k pass, G ANR 16917 fail, I blank 7297 fail
frame_code, frame_reason, _frame_lines = load_frame_check().verdict(png)
checks.append(("frame-dialog", frame_code == 0, f"frame_exit={frame_code} reason={frame_reason}"))
ms = pathlib.Path(a.milestones)
if not ms.exists():
    print(f"side={a.side} run={a.run} FAIL missing milestones: {a.milestones}"); sys.exit(2)
checks.append(("stream-milestones", bool(re.search(r"stream-gate .*starts=\d+ ends=0", ms.read_text()))))
fails = 0
for entry in checks:
    n, ok = entry[0], entry[1]
    detail = f" {entry[2]}" if len(entry) > 2 else ""
    print(f"side={a.side} run={a.run} artifact={a.log} {'PASS' if ok else 'FAIL'} {n}{detail}")
    fails += 0 if ok else 1
sys.exit(1 if fails else 0)
