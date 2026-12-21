#!/usr/bin/env python3
"""Robust Loki live read for gsi-boot-test realtime reaction.

Usage: loki_live.py [--run ID] [--variant V] [--log pass|serial|meta]
                    [--mins N] [--limit N] [--all]
Default: last 10 min, all runs, server-side regex filter to signal lines
(odsign/boot_completed/milestones/fatal), limit 200, gzip, 4 retries.
Exit 0 always; prints LOKI_ERROR line instead of crashing.
"""
import argparse, base64, gzip, json, pathlib, sys, time
import urllib.parse, urllib.request

p = argparse.ArgumentParser()
p.add_argument('--run'); p.add_argument('--variant')
p.add_argument('--log'); p.add_argument('--mins', type=int, default=10)
p.add_argument('--limit', type=int, default=200)
p.add_argument('--all', action='store_true', help='no signal-line filter')
p.add_argument('--ago', type=float, default=0, help='window ends this many minutes ago')
p.add_argument('--grep', help='custom server-side regex filter')
p.add_argument('--full', action='store_true', help='print all lines untruncated')
a = p.parse_args()

import os
token = pathlib.Path(os.environ.get('GRAFANA_LOKI_KEY_FILE', str(pathlib.Path.home()/'.secrets/grafana-master.key'))).read_text().strip()
loki_user = os.environ.get('GRAFANA_LOKI_USER', '')
auth = base64.b64encode(f'{loki_user}:{token}'.encode()).decode()

sel = ['job="gsi-boot-test"']
if a.run: sel.append(f'run_id="{a.run}"')
if a.variant: sel.append(f'variant="{a.variant}"')
if a.log: sel.append(f'log="{a.log}"')
q = '{' + ','.join(sel) + '}'
if a.grep:
    q += ' |~ "' + a.grep.replace('"', '') + '"'
elif not a.all:
    q += ' |~ "(?i)odsign|boot_completed|milestone|fatal|image-boot|CANNOT LINK|flash-done|fastbootd"'

end = int((time.time() - a.ago * 60) * 1e9); start = end - a.mins * 60 * 10**9
url = 'https://logs-prod-039.grafana.net/loki/api/v1/query_range?' + urllib.parse.urlencode(
    {'query': q, 'start': start, 'end': end,
     'limit': min(a.limit, 5000), 'direction': 'backward'})

last = None
for attempt in range(4):
    try:
        req = urllib.request.Request(url, headers={
            'Authorization': f'Basic {auth}',
            'Accept-Encoding': 'gzip',
            'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36'})
        with urllib.request.urlopen(req, timeout=20) as resp:
            raw = resp.read()
            if resp.headers.get('Content-Encoding') == 'gzip':
                try: raw = gzip.decompress(raw)
                except Exception:
                    import zlib; raw = zlib.decompressobj(31).decompress(raw)
        # Serial garbage can put invalid UTF-8 in Loki JSON (2026-12-20).
        d = json.loads(raw.decode('utf-8', 'replace'))
        break
    except Exception as e:
        last = e
        if attempt < 3:
            time.sleep(2 ** attempt)
else:
    print('LOKI_ERROR', type(last).__name__, str(last)[:200]); sys.exit(0)

lines = []
for s in d.get('data', {}).get('result', []):
    lbl = s.get('stream', {})
    tag = lbl.get('variant') or lbl.get('run_id') or '?'
    for ts, line in s.get('values', []):
        lines.append((int(ts), tag, lbl.get('log', ''), line))
lines.sort()
print(f'loki_live mins={a.mins} lines={len(lines)} query={q}')
for ts, tag, log, line in (lines if a.full else lines[-60:]):
    print(time.strftime('%H:%M:%S', time.gmtime(ts / 1e9)), tag, log,
          line if a.full else line[:220])
