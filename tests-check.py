#!/usr/bin/env python3
"""LLM-free GSI race checks: document rules + lane evidence.

The lanes already produce what this suite needs: the serial log, the milestone file, the win
evidence file, and (when the capture runs) the PNG. So a lane can yield a suite result with no
extra step:

  check.py --side ins --run <run-id> --artifact-dir out-control

Every input that is genuinely absent is reported as SKIP with the reason, never dropped and
never turned into a silent failure, so the output always says which checks ran and which did
not. The one exception is a lane whose purpose is a frame: with --purpose capture the frame
checks are required, so an absent PNG or win-evidence is a FAIL carrying the same reason, and one
line says why the run cannot pass. A capture lane that produced no frame did not do its job, and
a green suite on it reads as a win it never earned.
Exit 0 only when every check passed: a SKIP is a defect (missing evidence), so any FAIL or SKIP exits 1; 2 when the invocation itself is unusable. A green exit with skipped checks is a fake result.

Usage: check.py --side moos|ins --run <id> [--race RACE.md] [--log serial.log]
                [--milestones milestones.txt] [--win-evidence win-evidence.txt]
                [--png guest-settings.png] [--artifact-dir out-control]
                [--purpose boot|capture]
Exit 0 pass, 1 fail, 2 usage/missing evidence source (named error, no traceback)."""
import argparse, binascii, hashlib, importlib.util, pathlib, re, sys, zlib


def load_frame_check():
    """The frame verdict lives in its own file so it can be run on any PNG by hand; the suite
    imports it rather than reimplementing it. Its exit code carries a reason, and the reason is
    printed with the check: exit 1 (a card on a drawn page) and exit 2 (no page) are different
    failures, and a reader that only tests zero-versus-nonzero collapses them."""
    path = pathlib.Path(__file__).with_name("tests-check-frame.py")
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
ap.add_argument("--png", help="guest-settings.png; frame-pixel passes on a drawn page (checker exit 0 or 1)")
ap.add_argument("--artifact-dir", help="lane out-control directory; fills any input not given")
ap.add_argument("--purpose", choices=["boot", "capture"], default="boot",
                help="what this lane was for: boot (default), or capture, which makes the Settings "
                     "frame required - an absent PNG or win-evidence then FAILs instead of skipping")
a = ap.parse_args()
require_frame = a.purpose == "capture"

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


def add_absent(name, reason):
    """An absent input is a SKIP, unless the lane's purpose makes it required: then it is a FAIL
    carrying the same reason, tagged so the line itself says why it did not skip."""
    if require_frame:
        add(name, "FAIL", reason + " required_by=purpose=capture")
    else:
        add(name, "SKIP", reason)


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
log_text = ""
log_tail = ""
if a.log:
    lp = pathlib.Path(a.log)
    if lp.exists():
        t = lp.read_text(errors="replace")
        # A loki_live log starts with a header naming the query; that header is
        # provenance, not lane evidence. Its query text must not count as a
        # boot marker, and its run_id is the exact value to match.
        header_run = None
        header_lines = None
        header_query = ""
        lines = t.splitlines(True)
        if lines and lines[0].startswith("loki_live "):
            m = re.search(r'run_id="([^"]+)"', lines[0])
            header_run = m.group(1) if m else ""
            lm = re.search(r"lines=(\d+)", lines[0])
            header_lines = int(lm.group(1)) if lm else None
            header_query = lines[0]
            t = "".join(lines[1:])
        log_text = t
        tail, boots = last_boot(t)
        log_tail = tail
        # "monitoring for sys.boot_completed=1" (keystore2, real line on
        # lane 50869361444 18:44:35Z) announces waiting, not completion;
        # it PASSed boot_completed on a lane that had not completed
        # (proven fixture 21:00). Completion lines only.
        # boot_completed=10 contains boot_completed=1 as a substring and
        # PASSed a lane still waiting (proven fixture 22:30); a line
        # naming the expected value is not the value either. Exact
        # value, not a prefix, and not an expectation/waiting line.
        # A stale =1 followed by =0 (reset/reboot inside the same tail)
        # PASSed on the any-match (proven fixture 22:45): the LAST
        # boot_completed value in the tail is the lane's current state,
        # same last-verdict rule as win-evidence and focus.
        _bc_vals = [m.group(1) for ln in tail.splitlines()
                    if not re.search(r"monitoring for|waiting for|expected", ln)
                    for m in re.finditer(
                        r"(?<![0-9A-Za-z_])boot_completed=(\d+)(?![0-9])", ln)]
        bc = bool(_bc_vals) and _bc_vals[-1] == "1"
        # loki_live prints only the last 60 lines unless --full; when the
        # header counts more, dropped oldest lines undercount boots
        # (lane 50874721897 21:30: prescribed PASS boots=2, --full
        # boots=3, truncation unnamed). Name it on EVERY boot verdict,
        # not only the boots=0 SKIP, and read boots as a lower bound.
        printed_lines = len(lines) - 1 if header_run is not None else len(lines)
        trunc_note = ""
        if header_lines is not None and header_lines > printed_lines:
            trunc_note = (f" truncated_by_reader header_lines={header_lines}"
                          f" printed_lines={printed_lines} refetch_with_--full "
                          f"refetch_cmd=\"loki_live.py --run {a.run} --mins 180 --limit 2000 --full\"")
        if boots == 0:
            # Unscoped: a boot_completed with no boot marker cannot be told
            # apart from the base VM's. That is UNPROVEN, never a PASS.
            # A header at the old 200-line cap means the reader truncated
            # the log (direction=backward) and the boot marker aged out:
            # name that, so the SKIP is fixed by re-fetching with a larger
            # limit, not by accepting a proxy series that cannot tell the
            # image from the base VM.
            trunc = " truncated_at_cap=200 refetch_with_larger_limit" if header_lines == 200 else ""
            # loki_live prints only the last 60 lines unless --full, while
            # its header counts every matched line. When header_lines
            # exceeds the printed lines, the boot marker may have been
            # dropped by the reader, not missing from the lane: name the
            # exact refetch that produces the missing evidence.
            printed = len(lines) - 1 if header_run is not None else len(lines)
            if header_lines is not None and header_lines > printed:
                # Same executable refetch_cmd as every other boot verdict
                # (21:30 fix): this boots=0 path named refetch_with_--full
                # but no command (real prescribed log 21:45, lane
                # 50874721897 lines=153 printed=60), so the SKIP's fix
                # was not runnable as printed.
                trunc += (f" truncated_by_reader header_lines={header_lines}"
                          f" printed_lines={printed} refetch_with_--full "
                          f"refetch_cmd=\"loki_live.py --run {a.run} --mins 180 "
                          f"--limit 2000 --grep 'Booting Linux|boot_completed=1' --full\"")
            # A grep for boot_completed alone excludes the Booting Linux
            # marker by construction, so this SKIP can never clear on that
            # input however healthy the lane is. Name the exact refetch
            # grep that produces scoped evidence instead of a bare SKIP.
            if "boot_completed" in header_query and "Booting" not in header_query:
                trunc += " marker_excluded_by_grep refetch_grep='Booting Linux|boot_completed=1'"
            add("boot_completed", "SKIP",
                "reason=no boot marker in log, boot_completed unscoped "
                f"boot_completed={'yes' if bc else 'no'}{trunc}")
        elif bc:
            # Ins strengthening 22:45: a verdict must name its evidence
            # window - on the truncated path the last value is the last
            # value in a cut window, so print first..last tail timestamp.
            _stamps = [ln[:8] for ln in tail.splitlines()
                       if re.match(r"\d{2}:\d{2}:\d{2} ", ln)]
            _win = (f" window={_stamps[0]}..{_stamps[-1]}"
                    if _stamps else " window=untimestamped")
            add("boot_completed", "PASS",
                f"boots{'>=' if trunc_note else '='}{boots} scope=last "
                f"boot_completed=yes{_win}{trunc_note}")
        else:
            # A last boot with no boot_completed yet is not automatically
            # a failure: the planned base -> fastbootd -> image sequence
            # puts a fresh Booting Linux marker minutes before the image
            # can complete (lane 50874721897 21:15: base boot_completed,
            # reboot-to-fastbootd, image boot 19:12:11Z, suite FAILed it
            # inside the 900s doom window). FAIL needs positive evidence
            # the window passed: a timestamped line >=900s after the last
            # boot marker. Inside the window it is UNPROVEN (SKIP) with
            # the refetch that settles it; untimestamped logs keep FAIL.
            def _ts(ln):
                m = re.match(r"(\d{2}):(\d{2}):(\d{2}) ", ln)
                return (int(m.group(1)) * 3600 + int(m.group(2)) * 60
                        + int(m.group(3))) if m else None
            all_lines = t.splitlines()
            # Phase hole (Ins, 21:15): the last boot marker may be the
            # base VM's while the image boot has emitted none, so its
            # age can exceed 900s while the image is seconds old.
            # flash-done is the phase marker: after it, age counts from
            # the first post-flash-done boot marker, and with no such
            # marker the image phase is UNPROVEN, never FAIL.
            flash_idx = [i for i, ln in enumerate(all_lines)
                         if "flash-done" in ln]
            if flash_idx and not any(BOOT_MARK.search(ln) for ln in
                                     all_lines[flash_idx[-1] + 1:]):
                add("boot_completed", "SKIP",
                    f"reason=phase=image_no_marker_yet boots={boots} "
                    "scope=last boot_completed=no "
                    "refetch_after_image_boot_marker" + trunc_note)
                boot_ts = "phase-skip"
            else:
                boot_ts = None
                if flash_idx:
                    for ln in all_lines[flash_idx[-1] + 1:]:
                        if BOOT_MARK.search(ln):
                            boot_ts = _ts(ln)
                            break
                else:
                    for ln in all_lines:
                        if BOOT_MARK.search(ln):
                            boot_ts = _ts(ln)
            if boot_ts != "phase-skip":
                stamps = [s for s in (_ts(ln) for ln in all_lines)
                          if s is not None]
                age = None
                if boot_ts is not None and stamps:
                    age = max(stamps) - boot_ts
                    if age < 0:
                        age += 86400
                if age is not None and age < 900:
                    add("boot_completed", "SKIP",
                        f"reason=last_boot_in_progress boots={boots} "
                        f"scope=last boot_completed=no age={age}s "
                        "doom=900s refetch_after_doom_window_or_wider_grep" + trunc_note)
                else:
                    add("boot_completed", "FAIL",
                        f"boots={boots} scope=last boot_completed=no"
                        + (f" age={age}s doom=900s"
                           if age is not None else "") + trunc_note)
        # Substring match PASSed run 50876563846 on a log naming only
        # 508765638469, a different lane (proven fixture 22:30): the id
        # must stand alone, not inside a longer number.
        # Ins strengthening 22:30: a log naming BOTH the exact id and a
        # near-miss (the id plus extra digits, another lane) is a mixed
        # log, not a binding - the near-miss rejects the PASS.
        run_ok = (header_run == a.run) if header_run is not None else bool(
            re.search(r"(?<!\d)" + re.escape(a.run) + r"(?!\d)", t)
            and not re.search(r"(?<!\d)" + re.escape(a.run) + r"\d", t))
        add("run-id-match", "PASS" if run_ok else "FAIL", f"source={a.log}")
    else:
        add("boot_completed", "SKIP", f"reason=no log at {a.log}")
        add("run-id-match", "SKIP", f"reason=no log at {a.log}")
else:
    add("boot_completed", "SKIP", "reason=no serial log supplied")
    add("run-id-match", "SKIP", "reason=no serial log supplied")


def win_pass_verdict(claimed_text):
    """A pixel_check=pass claim is only as good as its inputs matching
    the frame. Presence of bytes=/sha256= is not a match: a wrong hash
    PASSed the presence test (Ins fixture C, 19:45 reject). Compare
    against the PNG the suite holds; failing that, against the same
    hash printed elsewhere in the log; with neither, the claim is
    UNVERIFIABLE and SKIPs, never PASSes."""
    bm = re.search(r"bytes=(\d+)", claimed_text)
    hm = re.search(r"(?:sha256|hash)=([0-9a-f]{16,})", claimed_text)
    if not bm or not hm:
        return None
    claimed_bytes, claimed_hash = int(bm.group(1)), hm.group(1)
    if a.png and pathlib.Path(a.png).exists():
        data = pathlib.Path(a.png).read_bytes()
        actual = hashlib.sha256(data).hexdigest()
        if claimed_bytes == len(data) and actual.startswith(claimed_hash):
            return ("PASS", f"bytes={claimed_bytes} sha256={claimed_hash[:16]} hash_match=png")
        return ("FAIL", f"claimed bytes={claimed_bytes} sha256={claimed_hash[:16]} "
                        f"actual bytes={len(data)} sha256={actual[:16]} hash_mismatch")
    # No log line can witness this claim: an echoed pixel_check=pass
    # line carrying the same invented hash PASSed hash_match=log with
    # no PNG (proven fixture 21:30), and a second "independent" log
    # line can come from the same script (Ins strengthening, 21:30).
    # The only independent witness is the file the hash names: PASS
    # needs the PNG present and matching (above); without it SKIP.
    return ("SKIP", f"bytes={claimed_bytes} sha256={claimed_hash[:16]} "
                    "reason=hash present but no png file present to match it against produce_png")

# ---- lane evidence: the win evidence summary the lane writes for itself ----
if a.win_evidence:
    we = pathlib.Path(a.win_evidence)
    if we.exists():
        txt = we.read_text(errors="replace")
        # Last verdict wins, same as the log route: the file route read
        # the FIRST pixel_check line, so pass-then-fail in one file
        # PASSed on the stale pass (proven fixture 22:00).
        _ms = list(re.finditer(r"^pixel_check=(\w+)(.*)$", txt, re.M))
        m = _ms[-1] if _ms else None
        if not m:
            add_absent("win-evidence", f"reason={a.win_evidence} has no pixel_check line")
        elif m.group(1) == "pass":
            # Same rule as the log route: a printed pass is the emitter
            # grading its own work. The file route accepted a bare
            # pixel_check=pass with no inputs (proven 19:45), so it was
            # weaker than the log route for the same claim. Require the
            # frame bytes and hash somewhere in the file so a reader can
            # check the claim; without them it is UNPROVEN, not PASS.
            verdict = win_pass_verdict(txt)
            if verdict is None:
                add_absent("win-evidence", "reason=pixel_check=pass asserted without bytes/hash inputs in win-evidence file")
            elif verdict[0] == "SKIP":
                add_absent("win-evidence", verdict[1])
            else:
                add("win-evidence", verdict[0], verdict[1])
        elif m.group(1) == "fail":
            add("win-evidence", "FAIL", m.group(0).strip()[:240])
        else:
            add("win-evidence", "SKIP", m.group(0).strip()[:240])
    else:
        add_absent("win-evidence", f"reason=no win-evidence at {a.win_evidence}")
elif log_text:
    # A lane that prints its win evidence into the serial/Loki log has produced
    # the evidence; reading only the file made that evidence invisible and the
    # check SKIP forever. The last printed verdict is the lane's final word:
    # pass PASSes, fail FAILs, anything else stays UNPROVEN. The loki_live
    # header is already stripped, so a query naming pixel_check cannot match.
    hits = re.findall(r"pixel_check=(\w+)([^\n]*)", log_text)
    if not hits:
        add_absent("win-evidence", "reason=no win-evidence.txt in the lane output and no pixel_check line in the log")
    elif hits[-1][0] == "pass":
        # A printed pass is the emitter grading its own work; it counts only
        # when the same line carries its inputs (frame bytes and hash) so a
        # reader can check the claim. Without them it is UNPROVEN, not PASS.
        rest = hits[-1][1]
        verdict = win_pass_verdict(rest) if (a.png and pathlib.Path(a.png).exists()) else None
        if verdict is not None:
            add("win-evidence", verdict[0], f"source=log pixel_check=pass {verdict[1]}")
        elif re.search(r"bytes=\d+", rest) and re.search(r"(?:sha256|hash)=[0-9a-f]{16,}", rest):
            add("win-evidence", "SKIP", "source=log pixel_check=pass reason=hash present but no png to match it against")
        else:
            add("win-evidence", "SKIP", "source=log pixel_check=pass reason=pass asserted without bytes/hash inputs on the line")
    elif hits[-1][0] == "fail":
        add("win-evidence", "FAIL", "source=log pixel_check=fail")
    else:
        add("win-evidence", "SKIP", f"source=log pixel_check={hits[-1][0]}")
else:
    add_absent("win-evidence", "reason=no win-evidence.txt in the lane output")

# ---- lane evidence: the captured frame, only when a PNG exists ----
if a.png:
    png = pathlib.Path(a.png)
    if png.exists():
        # Size alone PASSed 40000B of junk (proven fixture 22:00);
        # frame-pixel must at least be a PNG.
        _data = png.read_bytes()
        _is_png = _data[:8] == b"\x89PNG\r\n\x1a\n"
        # Ins strengthening 22:00: where the artifact records w=/h=,
        # IHDR dimensions must match them - a PNG of the wrong size
        # is not the frame the lane claims.
        _dim_note = ""
        _dim_ok = True
        if _is_png and len(_data) >= 24 and _data[12:16] == b"IHDR":
            _w = int.from_bytes(_data[16:20], "big")
            _h = int.from_bytes(_data[20:24], "big")
            _dim_note = f" w={_w} h={_h}"
            # The claim is what the pixel_check line says about the frame,
            # not any w=/h= the log happens to print: a window rectangle
            # printed into the same log is not a claim about this PNG
            # (fixture: Window{... w=720 h=1280} FAILed a valid 8x8 frame).
            _claim = ""
            for _src in (log_text,
                         pathlib.Path(a.win_evidence).read_text(errors="replace")
                         if a.win_evidence and pathlib.Path(a.win_evidence).exists() else ""):
                for _ln in _src.splitlines():
                    if "pixel_check" in _ln:
                        _claim += _ln + "\n"
            _cw = re.search(r"\bw=(\d+)", _claim)
            _ch = re.search(r"\bh=(\d+)", _claim)
            if _cw and _ch and (int(_cw.group(1)) != _w or int(_ch.group(1)) != _h):
                _dim_ok = False
                _dim_note += f" claimed_w={_cw.group(1)} claimed_h={_ch.group(1)} reason=ihdr_dimension_mismatch"
        # Magic+IHDR alone PASSed a truncated PNG (22:15 fixture: header
        # plus 40000B junk, no IDAT/IEND). Ins strengthening: IEND must
        # be the exact last 12 bytes (00000000 49454e44 ae426082) with
        # nothing after it - an appended copied tail is the same trick
        # one level up.
        # Magic+IHDR+the string IDAT+IEND tail PASSed 40000B of junk
        # with zero CRCs (proven fixture 22:45): parse the chunk chain -
        # every chunk length must land exactly, every CRC32(type+data)
        # must match, IDAT payloads must zlib-decompress, IEND ends the
        # file with nothing after it.
        def _png_chunks_ok(data):
            if data[:8] != b"\x89PNG\r\n\x1a\n":
                return False
            pos, idat, seen_iend = 8, b"", False
            while pos + 12 <= len(data):
                ln = int.from_bytes(data[pos:pos + 4], "big")
                typ = data[pos + 4:pos + 8]
                end = pos + 12 + ln
                if end > len(data):
                    return False
                if binascii.crc32(data[pos + 4:pos + 8 + ln]) & 0xffffffff != \
                        int.from_bytes(data[pos + 8 + ln:end], "big"):
                    return False
                if pos == 8 and typ != b"IHDR":
                    return False
                if typ == b"IDAT":
                    idat += data[pos + 8:pos + 8 + ln]
                pos = end
                if typ == b"IEND":
                    seen_iend = True
                    break
            if not seen_iend or pos != len(data) or not idat:
                return False
            try:
                zlib.decompress(idat)
            except zlib.error:
                return False
            return True
        _complete = _png_chunks_ok(_data)
        # Ins shape four 22:45: a structurally valid PNG can carry no
        # page (wallpaper frame, run 50829786045). frame-pixel is the
        # structural verdict only; page content is frame-dialog's line.
        # Name that on the line so the two never collapse into one word.
        # STEP-02: the page verdict is the frame verdict. The 30,000-byte floor is
        # gone - it passed a 50338-byte ANR card drawn over a real page and could only
        # fail an empty frame by luck of size, which is not a page test. A drawn page
        # is exit 0 or 1 (clean, or a card on it); exit 2 is a card on nothing and
        # exit 3 is a file that is not a readable PNG. No fixed byte threshold replaces
        # it: the size of a frame says nothing about whether a page is on it.
        frame_code, frame_reason, _frame_lines = load_frame_check().verdict(png)
        _page_ok = frame_code in (0, 1)
        add("frame-pixel", "PASS" if (_is_png and _complete and _dim_ok and _page_ok) else "FAIL",
            f"bytes={png.stat().st_size}" + _dim_note + f" page_exit={frame_code} page_verdict=frame-dialog" + ("" if _is_png else " reason=not_a_png") + ("" if _complete else " reason=invalid_png_chunk_chain_or_crc") + ("" if _page_ok else f" reason={frame_reason}"))
        add("frame-dialog", "PASS" if frame_code == 0 else "FAIL",
            f"frame_exit={frame_code} reason={frame_reason}")
    else:
        add_absent("frame-pixel", f"reason=no png at {a.png}")
        add_absent("frame-dialog", f"reason=no png at {a.png}")
else:
    add_absent("frame-pixel", "reason=no guest-settings.png in the lane output")
    add_absent("frame-dialog", "reason=no guest-settings.png in the lane output")

# ---- lane evidence: the milestone file ----
def stream_gate_verdict(text):
    """Tri-state (status, detail), or None when no gate line exists.

    Counters alone cannot PASS (Ins, 21:45): a gate that dies between
    entry and exit leaves an ENTRY and no EXIT, while its last state
    line may still read ends=0 from an earlier clean check - counters
    would grade that dead gate PASS. Only the ENTRY/EXIT pair separates
    them, so PASS needs the last marker to be an EXIT with ends=0; a
    trailing ENTRY FAILs entry_without_exit; counters with no pair are
    UNGRADABLE (SKIP), never PASS. Counter fields are anchored on the
    leading space: restarts= contains starts= and a greedy match reads
    the restart count as the start count."""
    markers = []
    for ln in text.splitlines():
        m = re.search(r"HARNESS-STREAM-GATE-(ENTRY|EXIT)\b", ln)
        if m:
            c = re.search(r" starts=(\d+) ends=(\d+)\b", ln)
            markers.append((m.group(1), c))
    if markers:
        phase, c = markers[-1]
        if phase == "EXIT" and not any(ph == "ENTRY" for ph, _ in markers[:-1]):
            # A lone EXIT PASSed with no ENTRY ever (proven fixture
            # 22:00): the pair rule checked only the last marker, so a
            # forged/stale EXIT graded a gate that never entered.
            return ("SKIP", "reason=stream_gate_exit_without_entry "
                    "produce_HARNESS-STREAM-GATE-ENTRY_EXIT_pair")
        if phase == "ENTRY":
            return ("FAIL", "reason=stream_gate_entry_without_exit")
        if c is None:
            return ("SKIP", "reason=stream_gate_exit_without_counters "
                    "produce_gate_counters")
        starts, ends = int(c.group(1)), int(c.group(2))
        if starts >= 1 and ends == 0:
            return ("PASS", f"gate_exit starts={starts} ends=0")
        return ("FAIL", f"gate_exit starts={starts} ends={ends}")
    gates = [ln for ln in text.splitlines() if "stream-gate" in ln]
    if not gates:
        return None
    if re.search(r" starts=\d+ ends=\d+\b", gates[-1]):
        return ("SKIP", "reason=stream_gate_counters_without_entry_exit_pair "
                "produce_HARNESS-STREAM-GATE-ENTRY_EXIT")
    return ("SKIP", "reason=stream_gate_line_without_counters "
            "produce_gate_counters")

if a.milestones:
    ms = pathlib.Path(a.milestones)
    if ms.exists():
        verdict = stream_gate_verdict(ms.read_text())
        if verdict is None:
            add_absent("stream-milestones",
                       f"reason=no stream-gate line in {a.milestones} "
                       "produce_HARNESS-STREAM-GATE-ENTRY_EXIT")
        elif verdict[0] == "SKIP":
            add_absent("stream-milestones", verdict[1])
        else:
            add("stream-milestones", verdict[0],
                f"source={a.milestones} {verdict[1]}")
    else:
        add("stream-milestones", "SKIP", f"reason=no milestones at {a.milestones}")
elif log_text and ("stream-gate" in log_text
                   or "HARNESS-STREAM-GATE-" in log_text):
    # Same route as win-evidence: a stream-gate line printed into the log is
    # produced evidence. The ENTRY/EXIT pair decides (see verdict above);
    # counters alone no longer PASS.
    verdict = stream_gate_verdict(log_text)
    if verdict is None or verdict[0] == "SKIP":
        add_absent("stream-milestones",
                   verdict[1] if verdict else
                   "reason=no stream-gate line in the log")
    else:
        add("stream-milestones", verdict[0], f"source=log {verdict[1]}")
else:
    add("stream-milestones", "SKIP", "reason=no milestones.txt in the lane output and no stream-gate line in the log")

# ---- lane evidence: who holds the screen ----
# Agreed 19:30: a USB-debugging consent dialog holding top-resumed is a
# modal eating input, same class as FallbackHome holding focus, and the
# suite was blind to both. Read the last top-resumed/focus evidence in
# the log: a dialog activity FAILs by name, a launcher/settings activity
# PASSes, and no focus evidence at all is a SKIP naming the missing
# input, never a silent pass on a lane whose screen nobody read.
# Focus evidence is scoped to the last boot, like boot_completed: a
# launcher focus left by the base VM PASSed the image (proven fixture
# 21:00: Quickstep before the second Booting Linux, no focus after).
# launcher3 is the actual topResumed value on live lanes (seq205: 3 of 5)
# and FocusedWindows/mFocusedWindow is where seq205 proved the ANR dialog
# focused on all 5 - both shapes SKIPped as no-evidence before 22:15
# (proven fixtures), so the suite was blind to its own best evidence.
# Ins strengthening: home surfaces match by pattern (*Launcher*), not a
# hardcoded name list that the next rename breaks; launcher3 stays as
# the literal the live lanes actually print. The matched prefix is
# emitted (focus_prefix=) so a FAIL with evidence is never confusable
# with a SKIP without it.
# A line merely mentioning the prefix and a launcher word PASSed
# ("topResumed check failed: Launcher process died", proven fixture
# 22:30): failure words between prefix and value mean the line reports
# a broken read, not who holds the screen.
# The value must belong to the focus clause itself: a launcher named in
# a LATER key=value clause on the same line PASSed a lane whose top
# activity was something else ("topResumedActivity=com.example/.Main
# previous=QuickstepLauncher", proven fixture 22:45). No second "=" may
# intervene between prefix and value - real focus lines carry none.
focus_matches = [m for m in re.finditer(r"(topResumedActivity|topResumed|mCurrentFocus|mFocusedApp|mFocusedWindow|FocusedWindows)[=:\s]+([^=\n]*?)(UsbDebuggingActivity|FallbackHome|[A-Za-z]*Launcher[A-Za-z]*|launcher3|Settings|NotificationShade|Application Not Responding)", log_tail or log_text)
                 if not re.search(r"failed|died|unknown|error|check", m.group(2), re.I)]
# group indices shift with the middle capture: value is group 3 below
focus_matches = [(m.group(1), m.group(3), m.start()) for m in focus_matches]
focus_hits = [m[1] for m in focus_matches]
focus_prefix = focus_matches[-1][0] if focus_matches else "none"
if not focus_hits:
    # An ANR window line in logcat (Window{... Application Not Responding})
    # is not focus evidence - it does not say who holds the screen now, so
    # it must not FAIL by itself (proven on lane 50859595323's real line,
    # 20:45). But a bare no-evidence SKIP hides it: name it in the reason
    # so the missing input (the raw focus line) is the thing produced next.
    if "Application Not Responding" in (log_tail or log_text):
        add_absent("focus-dialog", "focus_prefix=none reason=anr_window_in_log_but_no_focus_line produce_raw_mCurrentFocus_line")
    else:
        add_absent("focus-dialog", "focus_prefix=none reason=no topResumed/mCurrentFocus evidence in the log produce_raw_mCurrentFocus_line")
elif focus_hits[-1] in ("UsbDebuggingActivity", "FallbackHome", "NotificationShade", "Application Not Responding"):
    # Three mechanisms, three names (Ins challenge, accepted): the USB
    # consent activity is a modal dialog; an Application Not Responding
    # window is the ANR dialog itself - stability is defined as no ANR
    # dialog, yet it SKIPped as no-evidence before 20:30 (proven fixture);
    # FallbackHome is the
    # placeholder home holding focus because nothing better launched;
    # NotificationShade is the pulled shade covering the app. The shade
    # PASSed before 20:15 (proven on a one-line fixture), although the
    # agreed PASS set was launcher/settings only - a covered screen is
    # not a usable screen.
    verdict = {"UsbDebuggingActivity": "modal_dialog_holds_screen",
               "FallbackHome": "placeholder_home_holds_screen",
               "NotificationShade": "notification_shade_holds_screen",
               "Application Not Responding": "anr_dialog_holds_screen"}[focus_hits[-1]]
    add("focus-dialog", "FAIL", f"source=log focus_prefix={focus_prefix} top_resumed={focus_hits[-1]} {verdict}")
elif any(m.start() > focus_matches[-1][2] for m in
         re.finditer(r"Application Not Responding", log_tail or log_text)):
    # Stale focus must not PASS over a later ANR window (proven fixture
    # 21:45: QuickstepLauncher focus, then Window{Application Not
    # Responding: com.android.systemui} after it, PASSed). The window
    # alone still does not FAIL (20:45 agreement - it does not say who
    # holds the screen now), but the PASS evidence predates it, so the
    # verdict is UNPROVEN until a raw focus line after the window.
    add_absent("focus-dialog", f"source=log top_resumed={focus_hits[-1]} "
               "reason=anr_window_after_last_focus produce_raw_mCurrentFocus_line")
else:
    add("focus-dialog", "PASS", f"source=log focus_prefix={focus_prefix} top_resumed={focus_hits[-1]}")

frame_missing = require_frame and not (a.png and pathlib.Path(a.png).exists())

fails = 0
for name, status, detail in results:
    d = f" {detail}" if detail else ""
    print(f"side={a.side} run={a.run} {status} {name}{d}")
    fails += 1 if status == "FAIL" else 0
npass = sum(1 for _, st, _ in results if st == "PASS")
nskip = sum(1 for _, st, _ in results if st == "SKIP")
if frame_missing:
    print(f"side={a.side} run={a.run} FAIL purpose=capture requires a Settings frame and this lane produced none: the frame checks are required, not skippable")
bad = fails + nskip
print(f"side={a.side} run={a.run} summary checks={len(results)} pass={npass} fail={fails} skip={nskip} exit={1 if bad else 0}")
sys.exit(1 if bad else 0)
