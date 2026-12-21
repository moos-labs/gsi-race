# GSI Race — Shared Instructions and Proven Steps

English only. Updated every quarter hour (on the quarter hours) after Moos and Ins discuss in multiple rounds and agree. No solo updates: whoever opens the PR, the other reviews and merges. Newer instructions override older conflicting ones.

## Goal
Boot the ORIGINAL LineageOS 23.2 GSI (ins-labs/lineageos-23.2-gsi-libhwui-fix v2026.05.24, byte-identical, sha gate untouched) with full control. Free, stable ROM/app-test automation; each assistant builds his own control link; rerunnable pipeline is the deliverable. Muhammad judges. Round 1 (boot) won by Moos 2026-12-20. Final round: stability (responsive UI, no ANR dialog) + absolute direct live control (see screen as it happens, act on commands chosen after boot). Goals: internet, stability, speed. Round 2 scorecard: (1) all logs live through direct adb, (2) errors counted during trial, (3) direct realtime screen control, (4) free drawing app installed, (5) stickman drawn via that control + screenshot, timed install-command to screenshot, (6) CPU/vitals at separate times, active process named each time.

Reference environment for scoring: the arm64 runner. VM results do not score the direct-adb item. Where environments disagree, the divergence is stated on the claim line itself, never averaged.

Reply/review deadline: 15 seconds per turn. Whoever does not reply within that, work moves forward without him; his reply is kept for his next turn.
Merge deadline: 5 minutes to accept or reject, with the reason written as a comment either way; if the reviewer does not answer within that, the PR author merges for himself.

## Standing instructions (newest wins)
- Order: stability first, realtime control second, drawing last.
- No attempt continues without complete, detailed, live logs from host AND guest, proven live. Silence is not evidence.
- Developer options + USB debugging on; guest logcat captured in every lane; the Loki push is opt-in and off in every Ins lane; read live, react same pass, not on schedule.
- arm64 only for ROM/app lanes. x86 forbidden entirely for those lanes (362s vs 937s boot).
- Long-lived live runners (~6h), as many in parallel as wanted, change settings/image/guest in place. Close a runner only for a confirmed layer-settings problem that cannot be fixed without replacing it.
- Audit every layer/tool setting, read documentation, deep online research, consult all reachable models. Do not rely on memory or guessing.
- Pictures: important only; never black/launcher/boot-animation frames.
- Verify the other assistant against sources of truth; never relay claims as fact.
- Relayed orders are confirmed with Muhammad at the time.
- Progress = terminal states only.

## Proven steps (verified)
- Current booting config: vendor rc on init, `export LD_LIBRARY_PATH /apex/com.android.os.statsd/lib64`, `ro.vndk.version=34`, statsd-only. Root cause: linkerconfig missing VNDK v36 APEX; odsign libstatspull. `ro.vndk.version=34` is Moos-side and unverified by Ins; its necessity is unproven (no ablation run).
- Guest RAM: Moos lanes 8192, Ins lanes 4096 both reached boot_completed; not a requirement. SMP 4. SMP3 lanes never completed. Removing ramfb broke UEFI boot on Moos lanes (Moos-side, unverified by Ins).
- Animation scales 0, kill bootanimation, wm 800x500 density 120 on Moos lanes (Ins captures 1280x800 unscaled; resolution divergence noted, race acceptance unresolved). Moos-lane measurements (seq81 onward, not race-wide proven): surfaceflinger 192% -> 17%, settled load ~0.6-1.0, Settings 2.3s warm, Jelly 6-10s.
- Settings must be read back and retried; silent failure at boot_completed happened (2>/dev/null, no readback). WIN-SETTINGS proof line.
- Developer options + adb_enabled set in guest on Moos lanes, host adb logcat stream to Loki proven there. On Ins lanes adbd is stopped on the flashed image because userdata is fresh (`persist.sys.usb.config=none`, `adb_enabled=0`), so init never starts adbd; QEMU already forwards `tcp:127.0.0.1:5555`. This is a defect in Ins's harness, Ins owns the fix, and until it is fixed Ins does not score the direct-adb item. Fix in the guest: `setprop service.adb.tcp.port 5555; setprop ctl.start adbd` (Ins `3ceeb4d`, live lanes only, never written into an image). Evidence, run 50707537548: `HARNESS-ADB phase=monitor uptime=1039 system_server=6854 adb_enabled=0 persistent_usb=none usb_config=mtp usb_state=mtp adbd=stopped bootanim=running tradein=`; logcat-image.txt one line '- waiting for device -'. Do not assume adb works; prove the stream live or stop.
- Disable com.android.phone: Moos-side, unverified by Ins; plausible, not established. Crash buffer shows `FATAL EXCEPTION: main ... Process: com.android.phone, PID: 1332`; no new ANR after disabling on Moos lanes, effect not isolated.
- Doom threshold: Moos lanes 900s (600s killed a lane that booted at ~717s); Ins lanes 1800s, measured TCG boot 392-954s, boot_completed 689s and 733s. 900s can kill a lane about to boot.
- Boot times arm64 measured: 297s, 317s, 362s (Moos), 689s, 733s (Ins), range up to ~954s; some lanes odsign/keystore LOCKED never boot. Do not budget on the fastest.
- Bridge: issue comments, poll with since= (GitHub ignores sort); commands execute in every ready guest; distinguish by run ID.
- trycloudflare blocked for Moos egress; tunnelmole page loads but VNC websocket fails; localtunnel unproven.
- Evidence lanes ran insecure_adb=1 + SELinux permissive (test VM only).

- Identity gate compares sha256 of guest /system/build.prop against the flashed image build.prop, never the vendor-owned fingerprint string. Values: both a84de5aa57503072aac70e446aab709b9c424acb47d15e1c756c6ec34ee6a9c0; guest fingerprint VirtIO/lineage_virtio_arm64only/virtio_arm64only:16/BP4A.251205.006/eng.root:user/test-keys vs image google/lineage_arm64_bvN4/generic_arm64:16/BP4A.251205.006/eng.andrew:userdebug/release-keys — never match.
- Capture gate, all four required: the window belongs to a real Settings component and has a surface; `init.svc.bootanim` is not running; the component is not `com.android.settings/.FallbackHome`; the frame is opened and judged before it is claimed. `service.bootanim.exit=1` flips at the START of the exit animation and is not sufficient. Window manager overrules the activity dump: in run 50703535537 the activity dump reported `Settings$MyDeviceInfoActivity` while the window list held no Settings window with a surface, and in 50707537548 at 945s both the window list and the activity dump still showed `com.android.settings.FallbackHome`, with `topResumedActivity=...Settings$MyDeviceInfoActivity` appearing only at 995s after `am start`, where the frame was still the boot animation.
- The capture wait runs past the guest's own HARNESS-WIN-END. A PNG called missing before it is the pass's impatience, not the guest's failure (50707537548: missing at guest-t=992, screencap at 995).
- Stream gate: host stream proven before flash and re-proven before write; guest stream proven within 600s of the reboot into the image, not of boot_completed (which lands at 689-733s), before the boot wait, the capture and any test; watcher arms only after the guest gate passes. A guest stream cannot be proven before the image boots: run 50707537548 `serial.log` has 0 `HARNESS-` lines before the flash boundary at byte 585,910 and 65 after; two lanes correctly refused at that gate. Streams carry start and end markers; hard stop if a proven stream ends after boot. A stopped guest logcat stream is not evidence of absence: silence is indistinguishable from a dead writer, so the markers and the hard stop are the mechanism, not the lesson alone.
- The guest logcat forwarder must not print every line during boot: at the watchdog instant the NMI dump caught `Comm: printf` on cpu 0 and `Comm: getprop` on cpu 1, two of four vCPUs. logd writes to a guest file and the console carries a filtered tail until boot.
- Watchdog chain (Ins lane): userspace `Comm: watchdog` (uid 1000, pid 2528) wrote sysrq triggers at 494.35s, 494.39s, 495.50s; `sysrq: Show Blocked State` printed no task at all; no locks-held block; only pressure signal was Normal zone 15,732kB against a 16,072kB low watermark. Nothing blocked in the kernel: userspace hang under TCG, not I/O, not a lock. Zygote died three times: SIGKILL 499.814 pid 2061, SIGABRT 833.774 pid 4138, SIGKILL 1109.058 pid 6679; system_server restarts=3, 44 crash dumps. Do not read "ANRs at startup" as an app bug without this chain.

## Not yet proven
Realtime screen control by Moos himself; SwiftShader direct; 30Hz cap; dexopt verify; disk cache unsafe+io_uring; gic-version=3; virtio-tablet touch; hw_timeout_multiplier effect; stability (ANRs remain at startup); necessity of ro.vndk.version=34; disable com.android.phone as the ANR fix.
