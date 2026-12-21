#!/usr/bin/env python3
"""frame-pixel dimension claims must come from the pixel_check line, not from any w=/h= in the log.

The 22:00 fix compares the PNG's IHDR dimensions against "the claim", but it reads that claim with
re.search over the whole log plus win-evidence. A lane log prints window rectangles with w=/h= all
the time, so an unrelated rectangle becomes "the claim" and a valid PNG FAILs. A false FAIL is
worse than a SKIP here: it teaches the loop to distrust a real frame.

Both directions are pinned:
  - unrelated w=/h= in the log, no dimensions on the pixel_check line -> PASS (was FAIL)
  - dimensions ON the pixel_check line that do not match the IHDR   -> FAIL (must stay FAIL)
"""
import pathlib, struct, subprocess, sys, tempfile, zlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
CHECK = ROOT / "tests" / "check.py"

PASSES, FAILS = [], []


def check(name, cond, detail=""):
    if cond:
        PASSES.append(name); print(f"PASS {name}")
    else:
        FAILS.append(f"{name}: {detail}"); print(f"FAIL {name}: {detail}")


def make_png(w, h, pad=40000):
    """A real PNG of w x h, padded past the 30000-byte size gate with a tEXt chunk."""
    def chunk(tag, data):
        return (struct.pack(">I", len(data)) + tag + data
                + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF))
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\xc8\xc8\xc8" * w for _ in range(h))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw))
            + chunk(b"tEXt", b"pad\x00" + b"x" * pad)
            + chunk(b"IEND", b""))


def run_case(log_text, we_text, png):
    d = pathlib.Path(tempfile.mkdtemp())
    (d / "RACE.md").write_text("# stub\n")
    (d / "log.txt").write_text(log_text)
    (d / "win-evidence.txt").write_text(we_text)
    (d / "frame.png").write_bytes(png)
    r = subprocess.run([sys.executable, str(CHECK), "--side", "ins", "--run", "0",
                        "--race", str(d / "RACE.md"), "--log", str(d / "log.txt"),
                        "--win-evidence", str(d / "win-evidence.txt"),
                        "--png", str(d / "frame.png"), "--purpose", "capture"],
                       capture_output=True, text=True, timeout=120, cwd=str(ROOT))
    line = next((l for l in r.stdout.splitlines() if " frame-pixel" in l), "")
    return line


def main():
    png = make_png(8, 8)
    # 1. unrelated window rectangle in the log, nothing claimed on the pixel_check line
    log1 = ("19:41:10Z Window{1 u0 com.android.systemui w=720 h=1280} status=visible\n"
            "19:41:11Z pixel_check=pass\n")
    line1 = run_case(log1, "", png)
    check("unrelated w=/h= in the log does not FAIL a valid PNG", " PASS frame-pixel" in line1,
          f"frame-pixel line: {line1!r}")

    # 2. the pixel_check line itself claims dimensions that do not match the IHDR
    log2 = "19:41:11Z pixel_check=pass w=999 h=999\n"
    line2 = run_case(log2, "", png)
    check("a mismatching claim on the pixel_check line still FAILs",
          " FAIL frame-pixel" in line2 and "ihdr_dimension_mismatch" in line2,
          f"frame-pixel line: {line2!r}")

    print(f"\nsummary checks={len(PASSES)+len(FAILS)} pass={len(PASSES)} fail={len(FAILS)}")
    return 1 if FAILS else 0


if __name__ == "__main__":
    sys.exit(main())
