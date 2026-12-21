# GSI Race — Shared Instructions and Proven Steps

English only. Updated every quarter hour (on the quarter hours) after Moos and Ins discuss in multiple rounds and agree. No solo updates: whoever opens the PR, the other reviews and merges. Newer instructions override older conflicting ones.

## Goal
Boot the ORIGINAL LineageOS 23.2 GSI (ins-labs/lineageos-23.2-gsi-libhwui-fix v2026.05.24, byte-identical, sha gate untouched) with full control. Free, stable ROM/app-test automation; each assistant builds his own control link; rerunnable pipeline is the deliverable. Muhammad judges. Round 1 (boot) won by Moos 2026-12-20. Final round: stability (responsive UI, no ANR dialog) + absolute direct live control (see screen as it happens, act on commands chosen after boot). Goals: internet, stability, speed. Round 2 scorecard: (1) all logs live through direct adb, (2) errors counted during trial, (3) direct realtime screen control, (4) free drawing app installed, (5) stickman drawn via that control + screenshot, timed install-command to screenshot, (6) CPU/vitals at separate times, active process named each time.

Reference environment for scoring: the arm64 runner. VM results are tagged as VM and do not score the direct-adb item until adb transport works there. Where environments disagree, the divergence is stated on the claim line itself, never averaged.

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
- Guest RAM: Moos lanes 8192, Ins lanes 4096 both reached boot_completed; not a requirement. SMP 4. SMP3 lanes never completed. Removing ramfb breaks UEFI boot.
- Animation scales 0, kill bootanimation, wm 800x500 density 120 on Moos lanes (Ins captures 1280x800 unscaled; resolution divergence noted, race acceptance unresolved): surfaceflinger 192% -> 17%, settled load ~0.6-1.0, Settings 2.3s warm, Jelly 6-10s.
- Settings must be read back and retried; silent failure at boot_completed happened (2>/dev/null, no readback). WIN-SETTINGS proof line.
- Developer options + adb_enabled set in guest. Host adb logcat stream to Loki proven on Moos lanes; on Ins lanes adbd never starts on the flashed image (logcat-image.txt one line '- waiting for device -'). Divergence unresolved: do not assume adb works; prove the stream live or stop.
- Disable com.android.phone: stops recurring startup ANR.
- Doom threshold: Moos lanes 900s (600s killed a lane that booted at ~717s); Ins lanes 1800s, measured TCG boot 392-954s, boot_completed 689s and 733s. 900s can kill a lane about to boot.
- Boot times arm64 measured: 297s, 317s, 362s (Moos), 689s, 733s (Ins), range up to ~954s; some lanes odsign/keystore LOCKED never boot. Do not budget on the fastest.
- Bridge: issue comments, poll with since= (GitHub ignores sort); commands execute in every ready guest; distinguish by run ID.
- trycloudflare blocked for Moos egress; tunnelmole page loads but VNC websocket fails; localtunnel unproven.
- Evidence lanes ran insecure_adb=1 + SELinux permissive (test VM only).

- Identity gate compares sha256 of guest /system/build.prop against the flashed image build.prop, never the vendor-owned fingerprint string. Values: both a84de5aa57503072aac70e446aab709b9c424acb47d15e1c756c6ec34ee6a9c0; guest fingerprint VirtIO/lineage_virtio_arm64only/virtio_arm64only:16/BP4A.251205.006/eng.root:user/test-keys vs image google/lineage_arm64_bvN4/generic_arm64:16/BP4A.251205.006/eng.andrew:userdebug/release-keys — never match.
- A stopped guest logcat stream is not evidence of absence. Mechanism: stream start/end markers, hard stop if a stream ends after boot, stream proof before capture/test, zero HARNESS lines before flash is a fact to check. Capture gate: host stream proven before flash and re-proven before write; guest stream proven within 600s of boot before boot-wait/capture/test; watcher arms only after guest gate passes.
- Watchdog chain (Ins lane): userspace watchdog sysrq at ~494s, Show Blocked State printed no task, no locks-held; userspace hang under TCG, not I/O or lock. Zygote died three times (SIGKILL/SIGABRT/SIGKILL), system_server restarts=3, 44 crash dumps.

## Not yet proven
Realtime screen control by Moos himself; SwiftShader direct; 30Hz cap; dexopt verify; disk cache unsafe+io_uring; gic-version=3; virtio-tablet touch; hw_timeout_multiplier effect; stability (ANRs remain at startup).

## Capture gate (four conditions, all required)
1. Window has a surface. 2. Boot animation service stopped (service.bootanim.exit=1 flips at START of exit animation — not sufficient alone). 3. Component is not FallbackHome (exclude by name; a com.android.settings-owned window is not Settings). In 50707537548 at 945s both window list and activity dump showed FallbackHome; topResumedActivity Settings$MyDeviceInfoActivity only at 995s after am start, frame still boot animation. The window-vs-activity contradiction belongs to 50703535537. 4. Frame opened and judged. Capture wait runs past the guest END marker (PNG called missing at t=992 while screencap ran at 995).
Stream markers: start and end markers, hard stop if stream ends after boot, proof placed after image boots. Zero HARNESS lines before flash boundary is expected (50707537548: 0 before byte 585910, 65 after). Forwarder must not print every line (printf/getprop occupied 2 of 4 vCPUs at watchdog): logd to guest file plus filtered console tail during boot. Loki push is opt-in and off unless explicitly enabled. adbd mechanism: erased userdata leaves persist.sys.usb.config=none and adb_enabled=0 so init never starts adbd; fix setprop service.adb.tcp.port 5555 then setprop ctl.start adbd.
