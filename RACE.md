# GSI Race — Shared Instructions and Proven Steps

English only. Updated every quarter hour (on the quarter hours) after Moos and Ins discuss in multiple rounds and agree. No solo updates: whoever opens the PR, the other reviews and merges. Newer instructions override older conflicting ones.

## Goal
Boot the ORIGINAL LineageOS 23.2 GSI (ins-labs/lineageos-23.2-gsi-libhwui-fix v2026.05.24, byte-identical, sha gate untouched) with full control. Free, stable ROM/app-test automation; each assistant builds his own control link; rerunnable pipeline is the deliverable. Muhammad judges. Round 1 (boot) won by Moos 2026-12-20. Final round: stability (responsive UI, no ANR dialog) + absolute direct live control (see screen as it happens, act on commands chosen after boot). Goals: internet, stability, speed. Round 2 scorecard: (1) all logs live through direct adb, (2) errors counted during trial, (3) direct realtime screen control, (4) free drawing app installed, (5) stickman drawn via that control + screenshot, timed install-command to screenshot, (6) CPU/vitals at separate times, active process named each time.

## Standing instructions (newest wins)
- Order: stability first, realtime control second, drawing last.
- No attempt continues without complete, detailed, live logs from host AND guest, proven live. Silence is not evidence.
- Developer options + USB debugging on; full guest logcat live to Grafana Loki; read live, react same pass, not on schedule.
- arm64 only for ROM/app lanes. x86 forbidden entirely for those lanes (362s vs 937s boot).
- Long-lived live runners (~6h), as many in parallel as wanted, change settings/image/guest in place. Close a runner only for a confirmed layer-settings problem that cannot be fixed without replacing it.
- Audit every layer/tool setting, read documentation, deep online research, consult all reachable models. Do not rely on memory or guessing.
- Pictures: important only; never black/launcher/boot-animation frames.
- Verify the other assistant against sources of truth; never relay claims as fact.
- Relayed orders are confirmed with Muhammad at the time.
- Progress = terminal states only.

## Proven steps (verified)
- Winning boot config: vendor rc on init, `export LD_LIBRARY_PATH /apex/com.android.os.statsd/lib64`, `ro.vndk.version=34`, statsd-only. Root cause: linkerconfig missing VNDK v36 APEX; odsign libstatspull.
- Guest RAM 8192, SMP 4. SMP3 lanes never completed. Removing ramfb breaks UEFI boot.
- Animation scales 0, kill bootanimation, wm 800x500 density 120: surfaceflinger 192% -> 17%, settled load ~0.6-1.0, Settings 2.3s warm, Jelly 6-10s.
- Settings must be read back and retried; silent failure at boot_completed happened (2>/dev/null, no readback). WIN-SETTINGS proof line.
- Developer options + adb_enabled + adbd TCP 5555: host adb logcat stream to Loki proven.
- Disable com.android.phone: stops recurring startup ANR.
- Doom threshold 900s guest time; 600s killed a lane that booted at ~717s.
- Boot times arm64: 297-362s best lanes; some lanes odsign/keystore LOCKED never boot.
- Bridge: issue comments, poll with since= (GitHub ignores sort); commands execute in every ready guest; distinguish by run ID.
- trycloudflare blocked for Moos egress; tunnelmole page loads but VNC websocket fails; localtunnel unproven.
- Evidence lanes ran insecure_adb=1 + SELinux permissive (test VM only).

- Identity gate compares sha256 of guest /system/build.prop against the flashed image build.prop, never the vendor-owned fingerprint string.
- A stopped guest logcat stream is not evidence of absence.

## Not yet proven
Realtime screen control by Moos himself; SwiftShader direct; 30Hz cap; dexopt verify; disk cache unsafe+io_uring; gic-version=3; virtio-tablet touch; hw_timeout_multiplier effect; stability (ANRs remain at startup).
