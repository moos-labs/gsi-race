# Frame verdict fixtures

Four real captures, all 1280x800 PNG from `screencap`, used to calibrate `tests/check-frame.py`.
Nothing here is synthetic; each file is an artifact from a named run.

| fixture | run | bytes | sha256 | must produce |
| --- | --- | --- | --- | --- |
| `dialog-over-page.png` | 50722610823 attempt 5 (image uptime 1264) | 50338 | `c5c8ed13c339748da3aa47c1fefaa4b916214f49a22f20d7ef30b721a1ca5eab` | exit 1, `reason=dialog-over-page` |
| `clean-page-f.png` | 50714475017 (lane F) | 42072 | `96d564ed42db16410953c0b42a63a578d98d7d13a636d839762b183e3a215e26` | exit 0, `reason=clean-page` |
| `clean-page-h.png` | 50717642277 (lane H) | 42921 | `86a93fd9ab9521478786743695ba53d370141e667537eaaea5e2f1a8f7928ab0` | exit 0, `reason=clean-page` |
| `anr-no-page.png` | 50714490163 (lane G) | 16917 | `6fbad468856763c4fbef7c2e8621ceaa54ebc864a0b0a148ec78c3885328d59e` | exit 2, `reason=no-page` |

What each one shows, from opening the pixels:

- `dialog-over-page.png`: the drawn Settings "About device" page (Device name and Model
  "VirtIO arm64-only", Android version 16) dimmed behind a centred "System UI isn't
  responding" card offering Close app and Wait. The page is real and the card is on top of it.
  This is the case that fooled the size and edge-density checks: 50338 bytes and
  `top_edges=1924` both read as a healthy page.
- `clean-page-f.png` and `clean-page-h.png`: the same Settings page, drawn, with no card on it.
- `anr-no-page.png`: the same System UI card at the same position, on near-black, with no page
  behind it. It must fail for the page reason, and the check must say `no-page`, not
  `dialog-over-page`: the two failures are different and only the second one is the new risk.

## Measurements the check prints

| fixture | page edges (top/bottom, step 20) | luminance p5/p95 | step | dialog box | inside/outside/delta | verdict |
| --- | --- | --- | --- | --- | --- | --- |
| dialog-over-page | 1924 / 1507 | 10 / 25 | 5 | x 368..912, y 336..492 | 30.1 / 13.7 / 16.4 | fail dialog-over-page |
| clean-page-f | 1811 / 1600 | 25 / 44 | 6 | none | — | pass |
| clean-page-h | 1667 / 2051 | 25 / 44 | 6 | none | — | pass |
| anr-no-page | 0 / 0 | 10 / 25 | 5 | x 368..912, y 336..492 | 30.1 / 9.8 / 20.3 | fail no-page |

The page numbers are the shipped edge-density measure at its fixed step of 20, so they compare
directly with the numbers already recorded for these files.

## Why these thresholds

The captures are dark: the page is 17, the card is 25, the dimmed page around the card is 15,
and a card border is a step of ten levels, not of twenty. A fixed step of 20 therefore cannot
see the card at all (it sees nothing on this frame), and a fixed step low enough to see it also
turns ordinary page rows into borders. So the border step is a third of the frame's own
p5..p95 range, floored at 5, and every value is printed so a reader can disagree with it.

The three conditions that carry the verdict, in order:

1. the page test (edge density in the outer bands) decides `no-page` first, so a card on
   nothing is never reported as a card on a page;
2. a border pair must be inset from both sides (width 15-70% of the frame) and centred within
   12% of the middle. Page list rows are ~97% of the width, so they cannot qualify, and a
   centred inset box is what a dialog is;
3. the interior must be at least 5 levels brighter than the band immediately outside the
   border, which is the dimmed page. Without this, any inset panel would count.

## What it cannot detect

It detects the shape, not the identity: a card that is not centred and inset (a bottom sheet, a
toast, a status-bar alert, a notification shade) is not flagged, and a centred card is flagged
whether or not it is an ANR dialog, so the output must be read as "a card sits on a drawn page",
never as "the ANR is the cause".

## Running it

    python3 tests/check-frame.py <png>      # 0 clean, 1 dialog over page, 2 no page, 3 bad file
    tests/run-frame-fixtures.sh             # asserts all four fixtures above
