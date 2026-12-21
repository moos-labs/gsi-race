#!/usr/bin/env python3
"""A capture lane with no frame must fail, not skip.

Why this exists: run 50799549366 booted, cleared the wizard and then produced no PNG at all - the
capture stage never reached screencap, six attempts all read before=[]. The suite called that a
pass: checks=12 pass=9 fail=0 skip=3 exit=0, with win-evidence, frame-pixel and frame-dialog all
skipping for "no guest-settings.png". A green suite on a lane whose whole purpose was a frame is a
win nobody earned, and it was read that way in the race record.

So the purpose is now an explicit input. --purpose boot keeps the old behaviour (an absent input
skips with its reason); --purpose capture makes the frame required, so an absent PNG or
win-evidence FAILs with the same reason, one line says why the run cannot pass, and the exit code
is non-zero.

Cases: no PNG at all under both purposes; a PNG that is a clean page; a PNG that is a page under a
dialog. The pixel verdict still decides when a frame exists, and boot_completed is untouched.
"""
import pathlib, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
CHECK = ROOT / "tests" / "check.py"
FIX = ROOT / "tests" / "fixtures"
RACE = ROOT / "RACE.md"


def run(*args):
    out = subprocess.run([sys.executable, str(CHECK), "--side", "ins", "--run", "test",
                          "--race", str(RACE), *args],
                         capture_output=True, text=True)
    return out.returncode, out.stdout + out.stderr


def status_of(text, name):
    """The status token of a check line: 'side=.. run=.. STATUS name ...'."""
    for line in text.splitlines():
        parts = line.split()
        if name in parts:
            i = parts.index(name)
            if i >= 1:
                return parts[i - 1]
    return None


def main():
    fails = 0

    def check(name, ok, detail=""):
        nonlocal fails
        print(("PASS " if ok else "FAIL ") + name + (f": {detail}" if detail else ""))
        if not ok:
            fails += 1

    empty = tempfile.mkdtemp()          # nothing at all: the lane produced no frame evidence
    wedir = tempfile.mkdtemp()          # the win-evidence summary present, only the frame missing
    good_we = pathlib.Path(wedir) / "win-evidence.txt"
    good_we.write_text("pixel_check=pass source=fixture\n")

    rc, out = run("--artifact-dir", empty)
    check("no PNG, purpose=boot: frame-pixel skips",
          status_of(out, "frame-pixel") == "SKIP", str([l for l in out.splitlines() if "frame-pixel" in l]))
    check("no PNG, purpose=boot: win-evidence skips",
          status_of(out, "win-evidence") == "SKIP", str([l for l in out.splitlines() if "win-evidence" in l]))
    check("no PNG, purpose=boot: the suite still passes",
          rc == 0 and "fail=0" in out, str([l for l in out.splitlines() if "summary" in l]))

    rc, out = run("--artifact-dir", empty, "--purpose", "capture")
    check("no PNG, purpose=capture: exit is non-zero", rc == 1, f"rc={rc}")
    check("no PNG, purpose=capture: frame-pixel FAILs instead of skipping",
          status_of(out, "frame-pixel") == "FAIL", str([l for l in out.splitlines() if "frame-pixel" in l]))
    check("no PNG, purpose=capture: frame-dialog FAILs instead of skipping",
          status_of(out, "frame-dialog") == "FAIL", str([l for l in out.splitlines() if "frame-dialog" in l]))
    check("no PNG, purpose=capture: win-evidence FAILs instead of skipping",
          status_of(out, "win-evidence") == "FAIL", str([l for l in out.splitlines() if "win-evidence" in l]))
    check("no PNG, purpose=capture: one line says why",
          "purpose=capture requires a Settings frame and this lane produced none" in out,
          str([l for l in out.splitlines() if "requires a Settings frame" in l]))
    check("no PNG, purpose=capture: the failure is counted, not just printed",
          "fail=3" in out, str([l for l in out.splitlines() if "summary" in l]))

    rc, out = run("--artifact-dir", wedir, "--purpose", "capture", "--png", str(FIX / "clean-page-f.png"))
    check("clean page, purpose=capture: passes end to end",
          rc == 0 and status_of(out, "frame-pixel") == "PASS" and status_of(out, "frame-dialog") == "PASS",
          f"rc={rc} {[l for l in out.splitlines() if 'frame-' in l]}")
    check("a frame present means no 'produced none' line",
          "requires a Settings frame and this lane produced none" not in out)

    rc, out = run("--artifact-dir", wedir, "--purpose", "capture", "--png", str(FIX / "dialog-over-page.png"))
    check("page under a dialog, purpose=capture: the pixels still decide",
          rc == 1 and status_of(out, "frame-dialog") == "FAIL",
          f"rc={rc} {[l for l in out.splitlines() if 'frame-dialog' in l]}")

    rc, out = run("--artifact-dir", empty, "--log", str(FIX / "clean-page-f.png"))
    check("boot_completed is untouched by purpose",
          "boot_completed" in out and status_of(out, "boot_completed") == "FAIL",
          str([l for l in out.splitlines() if "boot_completed" in l]))

    total = 11
    print(f"{total - fails}/{total} cases pass")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
