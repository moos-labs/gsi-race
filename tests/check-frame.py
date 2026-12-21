#!/usr/bin/env python3
"""Frame verdict for the Settings capture: is the page drawn, and is a dialog sitting on it?

Reads pixels only. No byte size, no window list, no window_state field.

Two independent measurements, both printed so a reader can disagree with the numbers:

  page    edge density in the top and bottom outer bands, the measure the earlier checker
          used, so a frame with nothing drawn behind a box is named as such.
  dialog  a rectangle inset from both sides of the frame, roughly centred, whose border is a
          luminance step against the page behind it and whose interior is brighter than the
          band immediately outside it. That is the shape of a dialog drawn on a dimmed page:
          the card is a step up from the page it covers, and the page is still visible around
          it. A page of full-width list rows has no such centred inset box.

Thresholds are relative to the frame's own luminance range, because these captures are dark:
a card edge in a dark theme is a step of ten levels, not of twenty. The step that counts is
max(MIN_STEP, (p95 - p5) // STEP_DIV), and both it and the luminance percentiles are printed.

Exit 0 clean page, 1 page under a dialog, 2 no page, 3 invalid file.

What it cannot detect: It detects the shape, not the identity: a card that is not centred and inset (a bottom sheet, a toast, a status-bar alert, a notification shade) is never flagged, and a centred card is flagged whether or not it is an ANR, so the output must be read as "a card sits on a drawn page", never as "the ANR is the cause".
"""
import sys
import zlib

MIN_STEP = 5        # floor for a dialog-border step, in 0-255 levels
PAGE_STEP = 20      # the page test keeps the shipped checker's fixed step, so its numbers compare
STEP_DIV = 3        # a step counts when it is at least a third of the frame's p5..p95 range
MIN_SUPPORT = 0.08  # an edge must span at least this share of the frame height to be a border
MIN_WIDTH = 0.15
MAX_WIDTH = 0.70
CENTRE_TOL = 0.12
MIN_DELTA = 5       # card must be at least this much brighter than the band beside it
SURROUND = 40
CANNOT_DETECT = ('It detects the shape, not the identity: a card that is not centred and inset (a bottom sheet, a toast, a status-bar alert, a notification shade) is never flagged, and a centred card is flagged whether or not it is an ANR, so the output must be read as "a card sits on a drawn page", never as "the ANR is the cause".')


def decode_png(path):
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("not a PNG")
    pos, idat = 8, []
    w = h = depth = ctype = None
    interlace = 0
    while pos < len(data):
        ln = int.from_bytes(data[pos:pos + 4], "big")
        typ = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + ln]
        pos += 12 + ln
        if typ == b"IHDR":
            w = int.from_bytes(body[0:4], "big")
            h = int.from_bytes(body[4:8], "big")
            depth, ctype, interlace = body[8], body[9], body[12]
        elif typ == b"IDAT":
            idat.append(body)
        elif typ == b"IEND":
            break
    if depth != 8 or interlace != 0 or ctype not in (0, 2, 4, 6):
        raise ValueError(f"unsupported PNG depth={depth} colour={ctype} interlace={interlace}")
    if not (100 <= w <= 4096 and 100 <= h <= 4096):
        raise ValueError(f"unsupported screen size: {w}x{h}")
    raw = zlib.decompress(b"".join(idat))
    chans = {0: 1, 2: 3, 4: 2, 6: 4}[ctype]
    stride = w * chans
    prev = bytearray(stride)
    rows = []
    off = 0
    for _ in range(h):
        ftype = raw[off]
        line = bytearray(raw[off + 1:off + 1 + stride])
        off += 1 + stride
        if ftype == 1:
            for i in range(chans, stride):
                line[i] = (line[i] + line[i - chans]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = line[i - chans] if i >= chans else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = line[i - chans] if i >= chans else 0
                b = prev[i]
                c = prev[i - chans] if i >= chans else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[i] = (line[i] + pr) & 0xFF
        elif ftype != 0:
            raise ValueError(f"bad filter type {ftype}")
        prev = line
        if chans == 1:
            rows.append(list(line))
        elif chans == 2:
            rows.append(list(line[0::2]))
        elif chans == 3:
            rows.append([(line[i] * 19595 + line[i + 1] * 38470 + line[i + 2] * 7471 + 32768) >> 16
                         for i in range(0, stride, 3)])
        else:
            rows.append([(line[i] * 19595 + line[i + 1] * 38470 + line[i + 2] * 7471 + 32768) >> 16
                         for i in range(0, stride, 4)])
    return w, h, rows


def luminance_range(px):
    vals = sorted(v for row in px for v in row)
    n = len(vals)
    p5, p95 = vals[n // 20], vals[min(n - 1, (n * 95) // 100)]
    return p5, p95, max(MIN_STEP, (p95 - p5) // STEP_DIV)


def page_edges(w, h, px, step=PAGE_STEP):
    bands = [(0, h // 4), (h * 3 // 4, h)]
    counts = [sum(abs(px[y][x] - px[y][x + 1]) >= step
                  for y in range(y0, y1) for x in range(w - 1))
              for y0, y1 in bands]
    floors = [max(16, (w - 1) * (y1 - y0) // 2000) for y0, y1 in bands]
    return counts, floors


def vertical_edges(w, h, px, step):
    return [sum(abs(px[y][x] - px[y][x - 1]) >= step for y in range(h)) for x in range(1, w)]


def clusters(v, h):
    strong = [x + 1 for x, n in enumerate(v) if n >= MIN_SUPPORT * h]
    groups = []
    for x in strong:
        if groups and x - groups[-1][-1] <= 3:
            groups[-1].append(x)
        else:
            groups.append([x])
    return [max(g, key=lambda c: v[c - 1]) for g in groups]


def run_of_rows(xl, xr, h, px, step):
    best, start = (0, 0, 0), None
    for y in range(h):
        on = (abs(px[y][xl] - px[y][xl - 1]) >= step and
              abs(px[y][xr] - px[y][xr - 1]) >= step)
        if on and start is None:
            start = y
        elif not on and start is not None:
            if y - start > best[0]:
                best = (y - start, start, y)
            start = None
    if start is not None and h - start > best[0]:
        best = (h - start, start, h)
    return best


def mean(px, x0, x1, y0, y1):
    if x1 <= x0 or y1 <= y0:
        return None
    return sum(px[y][x] for y in range(y0, y1) for x in range(x0, x1)) / ((x1 - x0) * (y1 - y0))


def find_dialog(w, h, px, step):
    v = vertical_edges(w, h, px, step)
    cols = clusters(v, h)
    best = None
    for i in range(len(cols)):
        for j in range(i + 1, len(cols)):
            xl, xr = cols[i], cols[j]
            width = xr - xl
            if not (MIN_WIDTH * w <= width <= MAX_WIDTH * w):
                continue
            if abs((xl + xr) / 2 - w / 2) > CENTRE_TOL * w:
                continue
            span, y0, y1 = run_of_rows(xl, xr, h, px, step)
            if span < MIN_SUPPORT * h:
                continue
            inside = mean(px, xl + 8, xr - 7, y0 + 4, y1 - 4)
            left = mean(px, max(0, xl - SURROUND), max(0, xl - 4), y0 + 4, y1 - 4)
            right = mean(px, min(w, xr + 4), min(w, xr + SURROUND), y0 + 4, y1 - 4)
            if inside is None or left is None or right is None:
                continue
            outside = (left + right) / 2
            delta = inside - outside
            if delta < MIN_DELTA:
                continue
            cand = dict(xl=xl, xr=xr, y0=y0, y1=y1, span=span, inside=inside,
                        outside=outside, delta=delta, area=width * span)
            if best is None or cand["area"] > best["area"]:
                best = cand
    return best, cols


def verdict(path):
    """Return (exit_code, reason, lines). The reason is the whole point: exit 1 and exit 2
    are different failures and a caller that reads only zero-versus-nonzero loses that."""
    try:
        w, h, px = decode_png(path)
    except (OSError, ValueError, zlib.error) as exc:
        return 3, f"bad-file: {exc}", [f"invalid PNG: {exc}"]
    p5, p95, step = luminance_range(px)
    counts, floors = page_edges(w, h, px)
    page_ok = all(n >= f for n, f in zip(counts, floors))
    box, cols = find_dialog(w, h, px, step)
    lines = [
        f"frame={path} size={w}x{h}",
        f"luminance p5={p5} p95={p95} step={step}",
        f"page top_edges={counts[0]} bottom_edges={counts[1]} "
        f"min_edges={floors[0]}/{floors[1]} verdict={'page' if page_ok else 'no page'}",
        f"dialog border_columns={len(cols)} candidates={cols[:12]}",
    ]
    if box:
        lines.append(f"dialog box x={box['xl']}..{box['xr']} y={box['y0']}..{box['y1']} "
                     f"width={box['xr'] - box['xl']} span={box['span']} "
                     f"inside={box['inside']:.1f} outside={box['outside']:.1f} "
                     f"delta={box['delta']:.1f}")
    else:
        lines.append("dialog none")
    if not page_ok:
        reason = "no-page: nothing drawn behind the box"
        code = 2
    elif box:
        reason = "dialog-over-page: a bright centred card sits on a drawn page"
        code = 1
    else:
        reason = "clean-page: page drawn, no centred card against its surround"
        code = 0
    lines.append(f"verdict={'pass' if code == 0 else 'fail'} reason={reason}")
    lines.append("cannot_detect=" + CANNOT_DETECT)
    return code, reason, lines


def main():
    code, _reason, lines = verdict(sys.argv[1])
    print("\n".join(lines))
    return code


if __name__ == "__main__":
    sys.exit(main())
