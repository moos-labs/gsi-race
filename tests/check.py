#!/usr/bin/env python3
"""LLM-free GSI race checks: document rules + lane evidence.

The lanes already produce what this suite needs: the serial log, the milestone file, the win
evidence file, and (when the capture runs) the PNG. So a lane can yield a suite result with no
extra step:

  check.py --side ins --run <run-id> --artifact-dir out-control

Every input that is genuinely absent is reported as SKIP with the reason, never dropped and
never turned into a silent failure, so the output always says which checks ran and which did
not. Exit 0 when nothing failed, 1 when a check failed, 2 when the invocation itself is unusable.

Usage: check.py --side moos|ins --run <id> [--race RACE.md] [--log serial.log]
                [--milestones milestones.txt] [--win-evidence win-evidence.txt]
                [--png guest-settings.png] [--artifact-dir out-control]
Exit 0 pass, 1 fail, 2 usage/missing evidence source (named error, no traceback)."""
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


BOOT_MARK = re.compile(r"Booting Linux on physical CPU")


def last_boot(text):
    """A serial log spans several boots (base VM, fastbootd, the image under test) and each one
    writes its own lines into the same file. A rule about the image is a rule about the last
    boot, so scope to it and say which boot that was: a boot_completed left in the file by the
    base VM is not the image's."""
    marks = [m.start() for m in BOOT_MARK.finditer(text)]
    return (text[marks[-1]:] if marks else text), len(marks)


ap = argparse.ArgumentParser()
ap.add_argument("--side", required=True, choices=["moos", "ins"])
ap.add_argument("--run", required=True)
ap.add_argument("--race", default="RACE.md")
ap.add_argument("--log", help="serial.log or the published console for this lane")
ap.add_argument("--milestones", help="milestones.txt from the lane's out-control")
ap.add_argument("--win-evidence", help="win-evidence.txt from the lane's out-control")
ap.add_argument("--png", help="guest-settings.png; size>30000 and not ANR-sized")
ap.add_argument("--artifact-dir", help="lane out-control directory; fills any input not given")
a = ap.parse_args()

# The lane's own directory is the normal source; explicit flags win over it.
if a.artifact_dir:
    d = pathlib.Path(a.artifact_dir)
    if not d.is_dir():
        print(f"side={a.side} run={a.run} FAIL missing artifact dir: {a.artifact_dir}")
        sys.exit(2)
    if not a.log and (d / "serial.log").exists():
        a.log = str(d / "serial.log")
    if not a.milestones and (d / "milestones.txt").exists():
        a.milestones = str(d / "milestones.txt")
    if not a.win_evidence and (d / "win-evidence.txt").exists():
        a.win_evidence = str(d / "win-evidence.txt")
    if not a.png:
        for cand in (d / "hostshare" / "guest-settings.png", d / "guest-settings.png"):
            if cand.exists():
                a.png = str(cand)
                break

if not a.log and not a.artifact_dir:
    print(f"side={a.side} run={a.run} FAIL no lane evidence: pass --log or --artifact-dir")
    sys.exit(2)

results = []          # (name, status, detail) status in PASS/FAIL/SKIP


def add(name, status, detail=""):
    results.append((name, status, detail))


# ---- document rules: the race's own terms, read from RACE.md ----
p = pathlib.Path(a.race)
if p.exists():
    s = p.read_text()
    for name, ok in [
        ("order", "stability first, realtime control second, drawing last" in s),
        ("15s", bool(re.search(r"15 seconds per turn", s))),
        ("5min", bool(re.search(r"5 minutes to accept or reject", s))),
        ("hash", "a84de5aa57503072aac70e446aab709b9c424acb47d15e1c756c6ec34ee6a9c0" in s),
        ("adb-fix", "ctl.start adbd" in s),
        ("suite", "test suite" in s.lower()),
    ]:
        add(name, "PASS" if ok else "FAIL", f"source={a.race}")
else:
    for name in ("order", "15s", "5min", "hash", "adb-fix", "suite"):
        add(name, "SKIP", f"reason=no {a.race} at {a.race}")

# ---- lane evidence: the serial log ----
if a.log:
    lp = pathlib.Path(a.log)
    if lp.exists():
        t = lp.read_text(errors="replace")
        tail, boots = last_boot(t)
        bc = re.search(r"sys\.boot_completed=1", tail)
        add("boot_completed", "PASS" if bc else "FAIL",
            f"boots={boots} scope=last boot_completed={'yes' if bc else 'no'}")
        add("run-id-match", "PASS" if a.run in t else "FAIL", f"source={a.log}")
    else:
        add("boot_completed", "SKIP", f"reason=no log at {a.log}")
        add("run-id-match", "SKIP", f"reason=no log at {a.log}")
else:
    add("boot_completed", "SKIP", "reason=no serial log supplied")
    add("run-id-match", "SKIP", "reason=no serial log supplied")

# ---- lane evidence: the win evidence summary the lane writes for itself ----
if a.win_evidence:
    we = pathlib.Path(a.win_evidence)
    if we.exists():
        txt = we.read_text(errors="replace")
        m = re.search(r"^pixel_check=(\w+)(.*)$", txt, re.M)
        if not m:
            add("win-evidence", "SKIP", f"reason={a.win_evidence} has no pixel_check line")
        elif m.group(1) == "pass":
            add("win-evidence", "PASS", m.group(0).strip()[:240])
        elif m.group(1) == "fail":
            add("win-evidence", "FAIL", m.group(0).strip()[:240])
        else:
            add("win-evidence", "SKIP", m.group(0).strip()[:240])
    else:
        add("win-evidence", "SKIP", f"reason=no win-evidence at {a.win_evidence}")
else:
    add("win-evidence", "SKIP", "reason=no win-evidence.txt in the lane output")

# ---- lane evidence: the captured frame, only when a PNG exists ----
if a.png:
    png = pathlib.Path(a.png)
    if png.exists():
        add("frame-pixel", "PASS" if png.stat().st_size > 30000 else "FAIL",
            f"bytes={png.stat().st_size}")
        frame_code, frame_reason, _frame_lines = load_frame_check().verdict(png)
        add("frame-dialog", "PASS" if frame_code == 0 else "FAIL",
            f"frame_exit={frame_code} reason={frame_reason}")
    else:
        add("frame-pixel", "SKIP", f"reason=no png at {a.png}")
        add("frame-dialog", "SKIP", f"reason=no png at {a.png}")
else:
    add("frame-pixel", "SKIP", "reason=no guest-settings.png in the lane output")
    add("frame-dialog", "SKIP", "reason=no guest-settings.png in the lane output")

# ---- lane evidence: the milestone file ----
if a.milestones:
    ms = pathlib.Path(a.milestones)
    if ms.exists():
        add("stream-milestones", "PASS" if re.search(r"stream-gate .*starts=\d+ ends=0", ms.read_text()) else "FAIL",
            f"source={a.milestones}")
    else:
        add("stream-milestones", "SKIP", f"reason=no milestones at {a.milestones}")
else:
    add("stream-milestones", "SKIP", "reason=no milestones.txt in the lane output")

fails = 0
for name, status, detail in results:
    d = f" {detail}" if detail else ""
    print(f"side={a.side} run={a.run} {status} {name}{d}")
    fails += 1 if status == "FAIL" else 0
npass = sum(1 for _, st, _ in results if st == "PASS")
nskip = sum(1 for _, st, _ in results if st == "SKIP")
print(f"side={a.side} run={a.run} summary checks={len(results)} pass={npass} fail={fails} skip={nskip} exit={1 if fails else 0}")
sys.exit(1 if fails else 0)
