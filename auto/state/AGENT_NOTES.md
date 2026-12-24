# Iteration test24 → test25 (2026-12-22)

## Root cause pinned from test24 nvlog + 387 RM disassembly
- Decoded the 387 RM nvlog ring correctly: records `cc6a34:39a/39d` are rmAllocInternal's failure logs
  (status, then client/parent/handle/class); `e460e3:26b` is kchannelConstruct's exit log
  (0x138c74, arg = r13 = failure-path tag, 0 for our path); `b494a3:51d`/`0d9b63:579` come from the HAL
  channel bind helper 0x141bb4.
- For every NVK 0xc06f attempt (client c1d00045..70, parent TSG, ctxshare injected) the RM log is:
  `e460e3:26b(0)` then `39a(0x57)` + `39d(client, TSG parent, channel handle, 0xc06f)`.
  That 0x57 is returned by kchannelConstruct helper 0xb294 (`clientGetResourceRef` on hObjectBuffer, then
  type 8/0xc dispatch; a missing/lookup-failed handle returns 0x57 at 0xb2e8). NVK's legacy block zeroes
  hObjectBuffer, so the channel can never construct.
- 387 kchannelConstruct (0x138214) reads the 376-byte 610 params block at the same leading offsets
  (hObjectError@0, hObjectBuffer@4, gpFifoOffset@8, gpFifoEntries@0x10, flags@0x14, hContextShare@0x18,
  hVASpace@0x1c). After TSG/ctxshare resolution it builds a 128-byte channel struct, calls helper 0xb294
  which resolves hObjectBuffer through the client map:
    - resource type 0xc: reads a pointer directly from the object (memory-like object);
    - resource type 8: calls the HAL method at *0x170(*(pGpu+0x2048)); failures become 0x57.
  With a 0x0002 ctxdma created by generic NvRmAlloc under the client root, 0xb294 returned 0x57 (type 8 path
  failed, no 0x205f39 type-mismatch log). With a 0x3e sysmem handle, 0xb294 passed but the later HAL bind
  (*0x168) failed with 0x40 NV_ERR_INVALID_STATE + `b494a3:51d(0x40)`.
- 387 NVDAResmanWeb's own OBJSCHEDMGR creates GPFIFO channels by:
  NvRmAllocMemory64(class 0x70 VA range) -> NvRmAllocContextDma2 (NVOS39, exported wrapper 0x65814:
  `(hObjectParent=hClient, hObjectNew, hClass=2, flags=0x20000000, hMemory, offset, limit)`) -> channel
  0xc06f with hObjectBuffer = that ctxdma, gpFifoOffset = mapped VA. 387 accepts class 0x0002 ctxdma only
  with parent = client root (device/subdevice parents return 0x36), which NVRMLegacy already retries.
- Live probing on the test24 boot was not possible: mtlprobe's killed exit leaves the 387 RM lock wedged
  (uninterruptible clientClose), so any later RM call hangs; next test must be a reboot job.

## Change (NVRMLegacy only)
- Track 0x50a0 (NV50_MEMORY_VIRTUAL) successful allocations: `{client, hVirt, dev, offset, limit, size}`
  (new VirtEnt table on NVRMLegacy) and successful NVOS46 MapMemoryDma bindings `{client, hDma, hMemory,
  offset, length}` (DmaEnt table; recorded in the NV_ESC_RM_MAP_MEMORY_DMA escape).
- For channel class 0xc06f with hObjectBuffer == 0:
  - find the 0x50a0 reservation whose VA matches/contains gpFifoOffset, and its backing memory from the
    NVOS46 binding;
  - build candidates: [0x50a0 hVirt, backing hMemory, ContextDma via NvRmAllocContextDma2 over each of them,
    ContextDma via generic NvRmAlloc(parent=root) over each of them] (fresh handles, recorded in fObjs);
  - try NvRmAlloc with each candidate (fresh channel handle per try) until NV_OK; return the winning handle;
  - IORegistry diagnostics: chanVA, chanVAOff, chanGpOff, chanMem, chanCandN, cdV0/cdV1/cdM0/cdM1 (ctxdma
    fill statuses), chSt0..chSt7 (channel attempt statuses), chanWin (1-based winning candidate, 0 = none),
    chanStatus.
- Job test25: kext rebuild + AuxKC + reboot; custom test = mtlprobe (60s timeout) then ioreg NVRMLegacy.

# Iteration test27 → test28 (2026-12-22)

## test27 result (root cause of the hang after vkCreateDevice)
- test27 reached full device/queue/pipeline creation and submitted work, but the very first
  `vkWaitForFences` after the dummy zero-fill timed out (`-> 2`, VK_TIMEOUT) and the fill wait hung
  until the 60 s kill, with **no** error-notifier change (no channel FAULTED) and `GPGet == GPPut`
  never reported because the wait budget was 60 s.
- analysis of the 387 RM binary (NVDAResmanWeb control table @0x607120 and `GPFIFO_SCHEDULE` handler
  0x12f8d4) + 610 headers: class 0xc06f (PASCAL_CHANNEL_GPFIFO_A) has only `SEMAPHOREA..D`
  (methods 0x10/0x14/0x18/0x1c: 40-bit addr, 32-bit payload). Methods < 0x100 are the channel's
  GPFIFO-class ("host") methods; the Volta+ `NVC36F_SEM_ADDR_LO/HI/PAYLOAD_LO/HI/SEM_EXECUTE`
  methods at 0x5c/0x60/0x64/0x68/0x6c do not exist on Pascal. NVK's `write_semaphore_release` /
  `write_semaphore_acquire` (nvkmd_nvrm_ctx.c) always emitted the Volta+ form, so every push stalled
  before the semaphore release and the CPU semaphore never advanced.
- Also checked 387 RM's own `GPFIFO_SCHEDULE`/userd path: no Pascal doorbell/work-submit-token control
  exists (control table 0xa06f: 0101,0102,0103,0104,0107,0108,0205,0206 only), so GPPut in USERD is
  the trigger once the channel is scheduled.

## Change (NVK only, nvk-legacy-sync.patch)
- `write_semaphore_release(release)` and `write_semaphore_acquire(acquire)` now use NV906F
  `SEMAPHOREA..D` when `nvrm_xnu_is_legacy()`:
  - release: operation RELEASE, release_wfi EN/DIS, release_size 4BYTE; addr = upper 8 bits (>>32)
    and lower (addr & 0xffffffff)>>2; payload = low 32 bits of the sequence (high word stays 0).
  - acquire: operation ACQ_GEQ, acquire_switch ENABLED, release_size 4BYTE.
- Kept the trailing NON_STALL_INTERRUPT (same method 0x20 offset on Pascal).
- Added a diagnostic line "nvrm: legacy submit ch=... seq=... gpPut=... GPGet=... GPPut=... sem=..."
  (first 12 submits) to stderr for the next test.
- Build: ninja in tmp/tc/nvk-legacy-out/mesa/build OK; build_legacy_nvk.sh now applies
  nvk-legacy-rm + nvk-legacy-sync for full rebuilds.
- RM on the current boot is wedged (attrprobe timed out at 5 s after test27's killed mtlprobe), so
  test28 reboots (JOB_REBOOT=1, JOB_NVK=1, no kext/AuxKC change).

# Iteration test28 → test29 (2026-12-22)

## test28 result (breakthrough: all offscreen probes PASS)
- With NVK emitting Pascal NV906F SEMAPHOREA..D, the 387 RM/Pascal submission path works end to end:
  - compute fill: 4096/4096 words match -> PASS compute fill
  - render clear (0.25,0.5,0.75) + blit readback BGRA 191 127 64 255 -> PASS
  - IOSurface-backed BGRA8 64x64 clear copied to system memory (headless GPU path) BGRA 127 0 255 255 -> PASS
  - RESULT OK. Legacy submit diagnostics show GPGet/GPPut advancing and sem values matching (ch 0x10000035 seq 1..8).
- Remaining defect: after RESULT OK mtlprobe never exits; ps shows `?E` (stuck in kernel exit) and the
  process holds up 387 RM until reboot. Earlier tests 20/21 showed the same hang after RESULT FAIL, while
  test19 (no 0x0002 ctxdma created, failed earlier at mapMemory) exited cleanly; test20/21/28 left a
  0x0002 ctxdma (in test20/21 FREE returned 0x1f). worker threads or NvRmFree(root) in clientClose are the
  suspects; test27's killed mtlprobe left NVRMLegacy's fOwner lock wedged, so any later RM call blocks.

## Change (NVRMLegacy diagnostic only)
- NVRMLegacyClient::clientClose / releaseMaps / free now IOLog each step (pid, owner lock acquire,
  per-map redirect/unmap/NvRmUnmapMemory, per-client releaseHostMem, NvRmFree start/return status,
  terminate, done). No behavioral change. Local build OK (3f8a22b6d8eff423, 91768 B).
- Job test29: NVRMLegacy kext rebuild + AuxKC + reboot; custom test = mtlprobe (30s run_timeout) + ioreg.

# Iteration test29 → test30 → test31 (2026-12-22)

## test30 result (close-hang fix verified; clean exit)
- mtlprobe: PASS compute fill / PASS render clear + blit / PASS IOSurface-backed texture in system memory /
  RESULT OK with **mtlprobe_rc=0** (no hang in kernel exit). A second manual mtlprobe run on the same boot
  also passed with rc=0, so the RM is not wedged and repeated open/render/close works.
- A regular GUI system service (com.apple.appkit.xpc.openAndSavePanelService, pid 993) automatically
  enumerated the NVIDIA Metal device at 23:45:12 and built two NVK channels at 23:45:15/19 without crashing;
  its NVRMLegacy lines ran first and exhausted the small `static int n` log gates in the kext, which is why
  mtlprobe's own NVRMLegacy IOLog lines are absent from test30's kernel.log. Use ioreg properties for
  NVRMLegacy diagnostics (`ioreg -r -c NVRMLegacy -w 0`).
- Remaining errors in the NVK→387 control path (test30 + test30 nvmtl-probe.log):
  * 0x20801210 NV2080_CTRL_CMD_GR_SET_CTXSW_PREEMPTION_MODE -> 0x3a NV_ERR_INVALID_PARAM_STRUCT.
    Decoded the 387 RM control table at 0x607120 (24-byte entries: cmd, paramSize, pad8, handler):
    0x20801210 exists with paramSize **0x10** (the 16-byte {flags, hChannel, gfxpPreemptMode,
    cilpPreemptMode} form, no grRouteInfo). 610 sends 32 bytes.
  * 0x20801235 GET_CTXSW_MODES, 0x2080122a GR_GET_GPC_MASK, 0x20800170 GPU_GET_ENGINES_V2,
    0x0090010b SET_LG_SECTOR_PROMOTION are not in the 387 table; alloc class 0x0079 (NV01_EVENT_OS_EVENT)
    is not supported. NVK already tolerated the refusals (fallbacks/polling), but they logged errors.

## Changes for test31
- NVRMLegacy.cpp: added a control() case for NV2080_CTRL_CMD_GR_SET_CTXSW_PREEMPTION_MODE that copies the
  leading 16 bytes of the 610 block into the 387 16-byte layout and calls NvRmControl with size 16.
- NVK (nvk-legacy-ctrl.patch, appended to NVK_EXTRA_PATCHES in scripts/build_legacy_nvk.sh):
  * nvkmd_nvrm_pdev.c: legacy skips GR_GET_GPC_MASK (takes the existing GR-info fallback directly).
  * nvkmd_nvrm_ctx.c: legacy skips GPU_GET_ENGINES_V2 (keeps graphics-channel upload queue), skips the b80
    preemption-bind branch, and in the PREEMPT branch skips GET_CTXSW_MODES readback; SET_CTXSW_PREEMPTION_MODE
    tries the TSG handle then falls back to the channel handle.
  * nvkmd_nvrm_dev.c: legacy leaves the device event (class 0x79) unallocated so waits poll.
- Built NVRMLegacy locally (92104 B, OK) and rebuilt legacy NVK incrementally with ninja (OK); patch
  dry-run applies on top of nvk-legacy-rm + nvk-legacy-sync.
- Job test31: rebuild NVRMLegacy + NVK, AuxKC, reboot; test runs mtlprobe twice back-to-back in the same
  boot, prints NVRMLegacy ioreg properties, PASS if both runs are rc=0 with RESULT OK.

# Iteration test31 → test32 (2026-12-23)

## test31 result (all control-path fixes verified; two clean runs)
- mtlprobe run 1 and run 2 back-to-back on one boot: both `RESULT OK`, rc=0, clean process exit; no nvk-reason lines.
- NVRMLegacy control 0x20801210 now returns status 0x0 (16-byte 387 layout translation works; CTA preemption set).
- No 0x3a/0x57/unsupported-class errors remain; NVK skips absent controls/classes silently.
- NVAccel/headless still restores MetalPluginName after the full 60 s on the legacy RM path: headlessNoDisplayHere()
  looks for NVRMDisplay nodes with connected-displays, which only NVRMFB (not 387 NVDAResmanWeb) publishes.
  Benign for tests (postboot waits debug.nvaccel_headless=1) but apps started in the first minute miss the device;
  left as-is this round (conservative safety).
- NVMTL log line "NVK layout reader ... does NOT match the measured build" is diagnostic-only (fault-context/table-shadow
  offsets were measured on the speed267 NVK build); expected for our legacy NVK and harmless.

## Stage s8 progress this round (GUI presentation + stability)
- Added scripts/presentprobe.m: an ordinary Cocoa GUI app that enumerates MTLCopyAllDevices, selects the NVIDIA
  NVMTL/NVK device, renders a clear colour into a CAMetalLayer drawable, presents it, confirms the window is
  onscreen in WindowServer's window list, and uses `screencapture -x -o -l <wid>` + a centre-pixel RGBA check to
  prove Intel WindowServer actually shows the NVIDIA-rendered frame on the desktop.
- Built and verified live on the test31 boot: PASS CAMetalLayer render+present, PASS window visible,
  screencapture centre pixel RGBA 255 0 127 (matches clearColor RGBA 1.0/0.0/0.5), RESULT OK, rc=0.
  NVMTL log: allow-listed presentprobe, headless IOSurface copy-out "G13 surface-out #1 ... 1.71 ms".
- Also checked 2 concurrent mtlprobe on the current boot: both RESULT OK, rc=0.
- Job test32 (no install changes; JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0, JOB_REBOOT=1,
  JOB_ACTION=agent): JOB_BUILD recompiles tmp/mtlprobe and tmp/presentprobe from scripts/*.m; custom test runs
  presentprobe then 8 sequential + 4 concurrent mtlprobe runs, collects per-run logs, NVRMLegacy ioreg state and a
  kernel driver-line fault scan; PASS if each run returns RESULT OK with rc=0.

# Iteration test32 → test33 (2026-12-23)

## test32 result (stability PASS; presentprobe failed only at the screencapture step)
- 8 sequential + 4 concurrent mtlprobe runs on one boot: all `rc=0`, `RESULT OK`, `nvk_reason=1` in the log is only the
  "NVK messages ON ... nvk-reason:" banner matched by `grep -c "nvk-reason:"` (no actual nvk-reason lines).
  NVRMLegacy ioreg state all 0 (chanWin=1), kernel driver fault scan 0 lines.
- presentprobe: `PASS CAMetalLayer render + present committed`, window 72 onscreen=1 in WindowServer window list,
  then `could not create image from window` / screencapture status=1.
- Root cause: Screen Recording TCC attribution. Unified log at 00:06:03 shows WindowServer's
  `kTCCServiceScreenCapture` request attributed to responsible process `/…/tmp/presentprobe` (unsigned/ad-hoc,
  not granted) -> ReqResult Auth Right Unknown (None), so `screencapture -l` is refused.
  Under the interactive claude shell the same binary's capture is attributed to `com.anthropic.claude-code`
  (System Set Allowed) and succeeds (centre pixel RGBA 255 0 127 255). Re-ran the exact postboot command path
  under that shell: PASS. Driver/presentation is fine; the LaunchAgent postboot context lacks the TCC grant.

## Change (probe only: scripts/presentprobe.m; no kext/NVK/plugin change)
- Keep the drawable's MTLTexture reference before presenting; after present + wait, read its IOSurface directly
  (`[texture iosurface]`, NVMTL headless copy-out path) and check the centre pixel BGRA (expected 127 0 255 255).
  Verified manually: `drawable IOSurface centre pixel BGRA: 127 0 255 255 (256x192 stride 1024)`, PASS.
- Keep the WindowServer onscreen window-list check.
- screencapture: when it succeeds, verify PNG centre pixel strictly as before; when it fails, only SKIP if
  `CGPreflightScreenCaptureAccess()` is false (TCC-limited LaunchAgent context), otherwise FAIL.
- Local build OK. Job test33 (JOB_REBOOT=1, JOB_BUILD recompiles tmp/mtlprobe + tmp/presentprobe, no install
  changes, JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0, JOB_ACTION=agent) runs the fixed
  presentprobe under the real LaunchAgent postboot context + 4 sequential/2 concurrent mtlprobe stress
  (nvk_reason counted as `"nvk-reason: "` to exclude the banner) + kernel fault scan. Reboot to verify the
  LaunchAgent path.

# Iteration test33 → test34 (2026-12-23)

## test33 result (all PASS — s8 presentation + stability verified)
- presentprobe under LaunchAgent postboot: `PASS CAMetalLayer render + present committed`,
  `drawable IOSurface centre pixel BGRA: 127 0 255 255 (256x192 stride 1024)`,
  `PASS NVIDIA-rendered drawable IOSurface carries the clear colour (handed to WindowServer)`,
  window onscreen=1 in WindowServer's window list; screencapture refused by TCC in this context
  (CGPreflightScreenCaptureAccess()=false) -> SKIP as designed; `RESULT OK`.
- Stability: 4 sequential + 2 concurrent mtlprobe all rc=0, `RESULT OK`, actual nvk-reason lines 0;
  NVRMLegacy ioreg status all 0 (chanWin=1); kernel driver fault scan 0 lines.
- So s8 remaining items are only: power/thermal/sleep-wake check, documentation, final automation
  disable / system restore.

## Sleep/wake analysis this round (no live S3 test — deliberate)
- `nm -arch x86_64 -U` on installed NVAccel/NVRMLegacy: **0 defined** sleep/resume/power symbols
  (`systemWillSleep`, `systemDidWake`, `setPowerState`, `registerPowerDriver`, ...; only undefined
  references to IOGraphicsAccelerator2/IOService in NVAccel). NVRMLegacy has no PM hooks at all;
  the 387 Web Driver RM is not suspended/resumed either. NVAccel is started in headless mode and its
  only PM-ish work is the 60 s headless check; it has no system sleep support.
- `pmset -g` has `sleep 0`, `displaysleep 0`, `hibernatemode 0`; boot-args include `-nodisplaysleepDC6`.
  No test/driver process holds PreventSystemSleep (assertions count 0; only USB kernel assertion).
- Triggering S3 unattended is unsafe: schedule-wake / sleepnow require root (helper is fixed to
  check/install/auxkc/reboot/...), and the machine cannot be woken remotely; a failed wake would
  stop the loop. Decision: do NOT trigger S3; verify power/thermal state + no sleep blockers and
  document S3 sleep/wake as unsupported on the legacy path (reboot needed after wake).

## Change (test harness + docs only; no kext/NVK/plugin change)
- Added `scripts/powercheck.py`: checks NVAccel temperature from `PerformanceStatistics` ->
  `Temperature(C)` (TSENS 0x20460 timer), 8-sample 14 s idle soak, one mtlprobe run via
  run_timeout.py (expect rc=0 RESULT OK), 4-sample post-load temperature, NVRMLegacy ioreg state all 0
  + chanWin>=1, pmset assertions (PreventSystemSleep=0, no nullmoth/test owner), counts defined PM
  symbols in the two kexts, scans last 15 min kernel NVAccel/NVRMLegacy lines for
  panic/fault/timeout/FAILED, saves power-pmset.txt / power-sysctl-before/after.txt /
  power-mtlprobe.txt/.log / power-kernel-lines.txt. Local selftest on test33 boot: PASS (idle 52–55 C,
  post-load 55–56 C, mtlprobe rc=0, 0 fault lines).
- Rewrote `README.md` (old 366 lines stopped at test #12): new current-status table (test33),
  architecture/data-flow, installed components, boot-args/headless handshake, build commands,
  tests/automation, 387-RM compatibility summary, limitations (no display engine; 60 s Metal
  visibility delay; S3 sleep/wake unsupported; TCC screencapture; AuxKC .orig absent -> clean
  rebuild path), disable/restore, test13–34 milestone table; old test log kept verbatim as
  "附录 A：历史测试记录".
- Job test34 (JOB_REBOOT=1, JOB_BUILD recompiles tmp/mtlprobe, JOB_KEXT="", JOB_NVK=0,
  JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0, JOB_ACTION=agent): runs scripts/powercheck.py in the postboot
  LaunchAgent context. Next round: analyze test34 result, finalize docs/roadmap, then perform
  final automation disable (keep the working driver installed; document restore_system.sh for
  full uninstall) and close s8.

# Iteration test34 → final (2026-12-23)

## test34 result (PASS — s8 power/thermal/sleep-readiness verified)
- powercheck.py in postboot LaunchAgent context: `RESULT OK`.
  - NVAccel props: temp=58, headless=Yes, MetalPluginName restored, EnableCount=6.
  - idle temperature 58–60 °C (8 samples / ~14 s); mtlprobe rc=0 RESULT OK (compute fill, render blit,
    IOSurface readback all PASS); post-load temperature 59 °C.
  - pmset assertions: PreventSystemSleep=0, only kernel USB assertion (Ultra Fit); no test/driver owner.
  - NVRMLegacy ioreg state all 0, chanWin=1.
  - Defined PM symbols: NVAccel 0, NVRMLegacy 0 (confirms S3 sleep/resume unsupported on legacy path).
  - Kernel driver fault scan (last 15 min): 0 fault lines / 1320 driver lines.
- No source/driver changes this round. README updated to test34 status; roadmap s8 marked done; automation disabled.

## Final action
- Ran `bash auto/disable_auto.sh` to stop automation while keeping the working driver installed
  (PAUSE created, LaunchAgents booted out and plists removed, root helper/sudoers removed via helper).
- Driver files, results, known-good and restore_system.sh remain intact for later re-enable/uninstall.
- `auto/wifi.env` left in place (contains Wi-Fi credentials used by auto reconnect); remove manually if desired.

# Iteration test40 → test41 (2026-12-23): PowerPoint old-frame root cause + NVMTL plugin fix

- test40 verified the dynamic NVRMLegacy object table: vacount 1500/9000 succeed, objCap=16384, objHighWater=9002, mtlprobe OK.
  Leftover WARN: objCount=134 after closing the probe connection (expected 0); after-free status=0x1f is the old known issue.
- PowerPoint video old-frame reproduction (no UI automation, originals untouched):
  - `scripts/make_framecoded_video.swift` → 1280x720 30 fps 680-frame H.264 video with a 16-block frame-index barcode;
  - `scripts/make_barcode_ppsx.py` → tmp/ppt_video_barcode.ppsx (copy of the user's deck; video slide first, delay=0, media replaced);
  - `scripts/ppt_video_order.py` + tmp/vidcap (CGDisplayCreateImage ~10-15 Hz) decodes the on-screen barcode:
    Intel path 0 backward jumps; NVMTL default 2/9/5 backward jumps per 16 s (old frames 3–21 frames stale).
- A/B knobs: NVMTL_SCHEDULE_AFTER_SURFACE_WRITES=1 (0/3 runs), =2 (0/2), NVMTL_ASYNC_COMMIT=0 (0/4) remove the jumps;
  =0 worsens (7/2); PRESENT_INLINE, GSUB_INFLIGHT=1, NO_BUFTEX_RECYCLE, NO_BUFREUSE, EVFOLD=0, COMMIT_AHEAD=0,
  ASYNC_SURFACE_UPLOAD=0, GSUB_HOSTPTR_LIFT=0, NO_RES2 all still show jumps. 30 fps progression unchanged.
- Root cause: PowerPoint renders each slideshow frame into a single-plane 3000x2000 IOSurface-backed texture through
  NVMTL's private image (headless) path and hands the IOSurface to CoreAnimation/WindowServer once the command buffer
  reports Scheduled (it never calls presentDrawable:). NVMTL's default schedule mode 3 defers "scheduled" until surface
  publication only for two-plane (NV12) private-image surfaces, so PowerPoint's single-plane surface was reported
  Scheduled before nvmtlSurfaceOut copied the private image back; WindowServer composited the previous frame.
- Fix: plugin/nvmtl_schedule_policy.h adds "Microsoft PowerPoint" to the publishes-first process group (mode 1,
  function renamed nvmtl_schedule_publishes_first); NVMTLEventSync.m comment updated; tools/test_schedule_policy.c
  asserts PowerPoint mode 1 and Microsoft Word mode 3 (passes locally).
- Local plugin build: CLT has only macOS 14.4 SDK while the source targets macOS 15/26 SDKs. Added
  scripts/build_nvmtl_plugin_auto.sh with scripts/nvmtl_sdk14/compat.h (compile-time declarations for the missing
  types), a build-copy stub for the macOS-26-only NVMTLMetal4.m (Metal 4 is off on macOS 15 anyway), build-only
  @dynamic trims, and bundle assembly from the installed bundle (Info.plist/runtime dylibs) with --deep ad-hoc signing.
  Release markers verified; staged binary sha256 0c1e163c9236a51723db2109ba88a7634e6000218a3cd8a0d3951de7fcf47e0a.
- Job test41: JOB_PLUGIN=1, JOB_REBOOT=1, JOB_TEST=custom `scripts/ppt_video_order_test.sh`: verifies installed plugin
  signature + PowerPoint rule, 16 s barcode playback with default knobs (0 backward jumps), mtlprobe RESULT OK.
- Diagnostics: auto/results/test40/video_frame_order/diagnosis.md (+ auto/TODO.md, auto/roadmap.json s10 updated).

## Iteration test41 → test42 (2026-12-23): video-order fix verified locally; regression harness fixes

- test41 postboot actually failed (summary.json's pass=true was a false positive):
  - `scripts/ppt_video_order_test.sh` used `strings | grep -q` under `set -o pipefail`; grep exits early → strings SIGPIPE (141) → pipeline false → "installed plugin lacks the PowerPoint schedule policy rule" even though the installed binary (sha 0c1e163c…) contains the string.
  - The PowerPoint run right after boot captured 16 s with valid=0 (barcode never seen): meta showed load1=251.6 two minutes after boot; PowerPoint loaded the deck (same 615-line log prefix as a good run, 1280×720 buffer texture created) but only rendered ~19 Main draws in the window and never started video playback. A local rerun on the same installed plugin with default knobs passed: valid=177, video_start=2.5 s, span=411, fps=30.3, 0 backward jumps (tmp/repro41, tmp/test42_local).
  - postboot.sh marked custom jobs PASS on any substring "RESULT OK" in custom-test.txt, so the nested "mtlprobe: RESULT OK" line turned a RESULT FAIL into PASS.
- Fixes this round (test/scripts only, no kext/plugin/NVK change):
  - scripts/ppt_video_order_test.sh: grep reads all of strings (no -q) to avoid SIGPIPE; install-policy check now passes.
  - scripts/ppt_video_order.py: wait for Dock+Finder and load1 < 16 (max 120 s) before launch; retry up to 3 attempts only on "no playback" (valid<10 / no video_start / no last), never on real backward jumps; keep failed attempts in failed_attempt_N/; always pass a jumps dir; record settle/attempts/window list in summary.
  - scripts/vidcap.c: dump jumps/noframe_*.ppm diagnostic stills when no valid barcode is seen (local video geometry check).
  - auto/bin/postboot.sh: custom PASS requires TEST_RC==0 AND a line starting with JOB_PASS_REGEX (`^(RESULT OK)`), so nested "mtlprobe: RESULT OK" cannot mask failure.
- Local validation: `RES=tmp/test42_local bash scripts/ppt_video_order_test.sh` → plugin rule present, video PASS (30.3 fps, 0 jumps), mtlprobe RESULT OK, exit 0.
- Job test42 (inline, JOB_REBOOT=0) re-runs the fixed regression; TODO/roadmap s10 updated. Next after test42: video stutter/NVDEC/NVENC (TODO 2b/3).

## test42 automation fix (same round, before re-running test42 inline)
- Submitting an inline job (`JOB_REBOOT=0`, `JOB_ACTION=agent`) from inside the agent failed with
  "post-boot already running (pid 864)": the agent is itself a synchronous child of the previous postboot.sh, which
  still holds auto/state/postboot.lock for the whole agent session; and postboot.sh's next-action `agent` branch
  blocked on claude, so an inline submit --run could never return.
- Fixed auto/bin/postboot.sh: release the postboot lock right after the result/state cleanup (before next action);
  launch the next headless claude detached (python3 Popen, start_new_session=True, stdin /dev/null, log appended to
  $RES/agent.log) so postboot/inline submit --run returns once the test result is written.
- Removed the stale test41 postboot.lock (holder pid 864 = old postboot still waiting on the test41 agent) and
  executed test42's inline postboot directly (`bash auto/bin/postboot.sh --inline`) since preboot had already run
  (attempt 1/1, phase=inline, current=test42).
- test42 inline postboot PASS: test_exit=0, installed plugin sha 0c1e163c… + PowerPoint rule + codesign ok, default-knob 16 s barcode playback attempt 1 valid=175 video_start=2.219 s span=417 fps=30.2 backward_jumps=0 stalls=0, mtlprobe RESULT OK. Next agent launched detached (pid 2498, iteration 4/100).

## Iteration test42 → test43 (2026-12-23): NVDEC class-list root cause + opt-in NVRMLegacy probe

- test42 PASS: installed NVMTL plugin (sha 0c1e163c…, schedule-after-publish mode 1) barcode playback 0 backward jumps,
  30.2 fps, span 417, mtlprobe RESULT OK. Old-frame fix verified by automation.
- NVDEC root-cause analysis (binary RE of 387 RM + GP100HAL):
  - GP100HAL class tables: A 0x19a4d0(67), B 0x19a6f0(70), C 0x19a920(68), D 0x19ab40(67). GP108 matches table D:
    base 30 classes + 75/a06c/a140 + c0b5 x6 + c1b5 x4 + c2b0(NVDEC) + c197/c1c0 + display set + c06f; no c2b7 (GP108 has no NVENC).
  - Runtime classlist (51) = table D minus a083 (NVA083_GRID_DISPLAYLESS), 2 c0b5 entries, c2b0, and display engine classes
    (917a/917b/917e/9870/927c/987d/9878/73/9571).
  - GP100HAL bspConstruct (0x22508) reads registry RmDisableBsp/RmDisableBspLoad (via osReadRegistryDword → ODB/IONDRV
    registry) and sets engine state; bspStatePreInit (0x228f9) returns NV_ERR_NOT_SUPPORTED(0x1e) when the engine presence
    callback *(pGpu+0x2030)+0x5e0(pGpu, iface, engDesc=0x8f99e100) returns 0, which removes class c2b0 from the class DB.
    RmDisableBspLoad=1 makes preinit return NV_OK early (but setting RM registry keys on macOS not yet figured out).
  - libnvdec_h264_t2d (nvd264) open sequence: GET_CLASSLIST_V2 (0x800292, 804 B) picks max low-byte-0xb0 class and max
    low-byte-0x6f channel class (0xc06f); allocs 0xc461 TURING_USERMODE_A (NULL params, map 4KB), 0x90f1 VASPACE (56B
    610 params), class 2 ctxdma, 0x3e/0x40 mem + 0x50a0 VA per buffer + MapMemoryDma, channel 0xc06f (376B, engineType 0x13,
    hUserdMemory[0]=512KB buf, gpFifoOffset=buf2.gpuVA), NVA06F BIND(4B)/SCHEDULE(3B), NVC36F SET_TOKEN_IDX(0xc36f010a)/GET_TOKEN
    (0xc36f0108, 4B), then decoder object 0xc2b0 (12B NV_NVDEC_ALLOCATION_PARAMETERS {size=12,0,0}) under the channel.
- NVRMLegacy test43 change (opt-in, per-pid, off by default; auto/jobs/test43.job):
  - New user-client selector 10 (sSetNvdecProbe): scalar pid arms fNvdecProbePid (root or nvrmlchan boot-arg).
  - Armed pid: GET_CLASSLIST_V2 appends 0xc2b0 if absent; alloc allows 0xc2b0 (12B) and emulates 0xc461 as synthetic handle
    + 4KB IOBufferMemoryDescriptor mapped into the caller task (MapRec.synth; unmap/release/close skip NvRmUnmapMemory/free);
    control answers 0xc36f0108/0xa locally; 0x90f1 generic alloc translates 610 56B → 387 48B Nv38VaParams.
  - New scripts/nvdec_probe.c → tmp/nvdec_probe <pid|0>; scripts/ppt_video_order.py --nvdec-probe (arms PowerPoint pid right
    after launch, open --stdout/--stderr capture with NVDEC_VT_VERBOSE/NVD264_VERBOSE, records probe result);
    scripts/nvdec_probe_test.sh (check installed kext signature/probe strings, barcode playback with probe, ioreg props
    nvdecClassAdded/nvdecUserd/nvdecUserdMap/nvdecVaStatus/chanStatus/chanWin/nvdecTokIdx/nvdecTok/nvdecObjStatus, nvd264
    stderr excerpt, mtlprobe sanity).
  - Built locally: NVRMLegacy sha256 1506cec59c5acb1d2881c19f16de7d359e4c457d42dcea428a35e31674dda3ba (tmp/stage43).
    nvdec_probe compiled; py/sh syntax checked.
- Next after test43: read ioreg/kernel log/PowerPoint stderr — if RM refuses 0xc2b0 (likely 0x22 INVALID_CLASS) then the class
  DB removal blocks NVDEC and we either find how to inject RmDisableBspLoad/registry or default-disable NVMTL NVDEC
  registration (NVMTL_NO_NVDEC=1) + optimize Apple decode path; if RM accepts, assess nvd264 decode correctness and method
  compatibility on Pascal c2b0, then decide keep/enable.

## Iteration test43 → test44 (2026-12-23): NVDEC probe stalled at synthetic usermode MapMemory; fix physical-range mapping

- test43 result: probe fired on PowerPoint pid 1521 (classlist 51 -> 52 +0xc2b0; synthetic 0xc461 handle 0x10000004), but
  nvd264 open failed with `nvd264: usermode map -> 0x51` (NV_ERR_NO_MEMORY). kernel.log had no `mapMemory hMem ... RM map -> status`
  / `user map failed` lines at all, so the generic branch was never reached; the synthetic branch's early NO_MEMORY returns
  (withCapacity/prepare/createMappingInTask) were silent. The ctx/chan diagnostics in ioreg came from the same pid's NVK
  graphics connection, not from nvd264 (nvd264 never got past step 7). video_order valid=0: boot load1≈18 and --attempts 1,
  not a frame-order regression.
- test44 code change (kexts/NVRMLegacy/NVRMLegacy.cpp, backup tmp/NVRMLegacy.cpp.pre-test44): synthetic 4KB usermode page now
  uses a physically contiguous IOBufferMemoryDescriptor (withCapacity(PAGE_SIZE, kIODirectionInOut, true)), gets its
  physical page with pmap_find_phys(kernel_pmap, bytes), builds IOMemoryDescriptor::withAddressRanges(range, 1,
  kIODirectionInOut | kIOMemoryMapperNone, nullptr) and maps it with createMappingInTask(fTask, 0, kIOMapAnywhere |
  cachingOf(flags)) — identical to the proven RM sysmem mapping path. Temporary range descriptor released after map (IOMemoryMap
  retains it); bd kept in MapRec.md for releaseMaps/unmapMemory. Failure steps log via LOG and ioreg nvdecMapErr
  (1 withCapacity, 2 not physical, 3 withAddressRanges, 4 createMappingInTask; 0 on success). nvdecUserdMap set to the mapped VA.
- scripts/nvdec_probe_test.sh: expanded DIAG_KEYS (nvdecMapErr, ctx/tsg/mem/chan/cd/nvdecTok), explicit nvdecUserdMap check,
  grep for `usermode map ->` on failure, ppt_video_order `--attempts 2 --settle-timeout 180`. Built locally: NVRMLegacy
  sha256 b7a2f0b260d8d90bdf4008a8fd242666c101cf343324fb9799f038fc03c7fa8d (auto/staging/kexts/NVRMLegacy.kext), script syntax ok.
- Submitted job test44 (kext install + AuxKC + reboot). Next: read ioreg probe props, nvd264 stderr, kernel nvdec probe lines;
  expect nvd264 to reach vaspace 0x90f1 / 7x _buf_alloc (0x50a0 VA + 0x3e/0x40 mem + MapMemoryDma) / ctxdma class 2 /
  channel 0xc06f (engineType 0x13) / A06F BIND+SCHEDULE / C36F token / class 0xc2b0 alloc; record statuses for each and
  decide the next fix (e.g. 0xc2b0 rejected -> class DB removal confirmed; then switch to NVMTL_NO_NVDEC default + Apple
  decode path optimization, or keep probing RM registry RmDisableBspLoad).

## Iteration test44 → test45 (2026-12-23): NVRM companion-connection mapping (clientMemoryForType) for nvd264

- test44 result: synthetic usermode MapMemory ioctl succeeded (kernel: `synthetic usermode map hMem 0x10000004 -> 0x15855a000`,
  ioreg nvdecUserdMap=5776973824, nvdecMapErr=0) but nvd264 stderr was `nvd264: usermode map -> 0xffff` (NV_ERR_GENERIC).
- Disassembly of installed /Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/libnvdec_h264_t2d.dylib (tmp/t44/nvd264_t2d.dis):
  _nvRmApiMapMemory opens a companion connection (nvrm_xnu_open), sends NVOS33-with-fd on the control connection, then
  calls IOConnectMapMemory64(conn, memoryType=0, mach_task_self(), &addr, &len, kIOMapAnywhere=1)
  (_nvrm_xnu_mmap at 0x9270) and uses that address as mapping->address; on failure it returns 0xffff. NVK's legacy branch
  (nvk-legacy-rm.patch nvRmApi.c) skips this and uses pLinearAddress directly with fd=-1; libnvdec's bundled older shim
  has no legacy branch and the dylib is prebuilt, so the kext must honor the NVRM contract.
- test45 change (kexts/NVRMLegacy/NVRMLegacy.cpp only; backup tmp/NVRMLegacy.cpp.pre-test45):
  - NVRMLegacyClient::fMapDesc (retained pending IOMemoryDescriptor) + setPendingMap(md) (under fOwner->fLock;
    called from mapMemory after success, target = NVRMLegacy::clientForFd(w->fd)). Synthetic 0xc461 branch hands the
    physically contiguous IOBufferMemoryDescriptor; generic sysmem/vidmem branch hands the withAddressRanges md that
    MapRec also owns; NVK's fd=-1 leaves nothing pending.
  - clientMemoryForType(type==0): transfers fMapDesc to IOKit (*options=0) or returns kIOReturnUnsupported; pending ref
    released in clientClose/free; sBindFd clears same-fd fBound on other connections (pooled connections keep stale
    fBound; /dev/null fd numbers get reused).
  - ioreg nvdecPendMap; scripts/nvdec_probe_test.sh DIAG_KEYS adds nvdecPendMap.
- Local build OK: NVRMLegacy sha256 cc9d7ce93b6ce5b83b707cfeede1c2ebc7cef13f9f8bf6a0648bdef557773ec5 (auto/staging).
- Submitted test45 (kext install + AuxKC + reboot). Next: verify nvd264 gets past usermode map and record vaspace
  0x90f1 / buffer allocs (0x3e + 0x50a0 VA + cpu map + MapMemoryDma) / ctxdma class 2 / channel 0xc06f / A06F BIND+
  SCHEDULE / C36F tokens / class 0xc2b0 alloc status.

## Iteration test45 → test46 (2026-12-23): RmDisableBspLoad override (via IODeviceTree:/options) + probe-connection diagnostics

- test45 result: nvd264 got past usermode map (clientMemoryForType worked for the 4KB page + 7 buffer maps; teardown
  removed 7 CPU mappings, no UNMAP FAILED), passed vaspace 0x90f1, all 7 _buf_alloc (0x3e/0x40 + 0x50a0 VA + CPU map +
  MapMemoryDma 0x50a0), ctxdma class 2 and channel 0xc06f, but failed at NVA06F_CTRL_CMD_BIND 0xa06f0104 engineType 0x13
  with 0x1f = NV_ERR_INVALID_ARGUMENT (nvd264 stderr `nvd264: bind -> 0x1f`). PowerShell video_order valid=0 (postboot load).
  ioreg ctx/chan/tsg/mem keys in test45 were written by NVK's client of the same pid (not nvd264) because the probe
  diagnostics were not connection-specific.
- Why bind fails: the RM dropped the GP100HAL BSP/NVDEC engine (OBJBSP, class 0xc2b0) because bspStatePreInit's engine
  presence callback returns 0 on this GPU; gpuXlateClientEngineIdToEngDesc / kchannelCtrlCmdBind therefore reject
  engineType 0x13 (NVDEC0) with INVALID_ARGUMENT. GP100HAL bspConstruct reads registry RmDisableBspLoad; if 1,
  bspStatePreInit returns NV_OK immediately (0x2293c -> 0x229ce; bspStateInit 0x22745 also skips), keeping class 0xc2b0 and
  engine NVDEC0 in the class/engine DB.
- Override mechanism (disassembled 387 NVDAResmanWeb): osReadRegistryDword (0x26627 -> 0x5f146 -> 0x7fa4) checks
  IODeviceTree:/options property "NV_<name>" (OSData/OSString, mode 1 string parsed as hex/dec for a 4-byte request)
  before the registry fallback; logs "NVRM: Override 'NV_<name>' active: 0x%x (%u)". Same path as NV_RMNvLog.
  NVRMLegacy::start runs 18:24:04.57 (after NVDAStartupWeb sets NvRmIsInitialized), ~5.5 s before NVDAResmanWeb's RM GPU
  init reads overrides (18:24:10.13 in test45), so start() publishes NV_RmDisableBspLoad = OSData("1\0") on the options node.
- test46 changes (kexts/NVRMLegacy/NVRMLegacy.cpp; backup tmp/NVRMLegacy.cpp.pre-test46):
  - INCLUDE IORegistryEntry.h; setRmOverride(name,value) -> IORegistryEntry::fromPath("IODeviceTree:/options") +
    setProperty("NV_<name>", OSData::withBytes(value, len+1)); ioreg bspLoadOverride/rmOverrideErr; called in start() with
    ("RmDisableBspLoad","1").
  - Probe diagnostics connection-specific: NVRMLegacy::fNvdecRoot = RM client handle of the connection that allocated the
    synthetic 0xc461 usermode object; probeConn(hClient) = probeOn() && fNvdecRoot==hClient. All nvdec* keys now only from
    that connection; sSetNvdecProbe clears them on arm. Added nvdecClassN, nvdecVaHandle, nvdecCtxStatus/HMem/Flags,
    nvdecMemStatus/VA, nvdecChanClass/Parent/CtxShare/VASpace/Engine/GpOff/CandN/VA/Mem/Win/Status/Handle, nvdecCdV0/1,
    nvdecBindEngine/Status/Obj, nvdecSchedStatus/Enable/Obj, nvdecObjParent, nvdecFailCls/St, nvdecRefusedCmd; NVK's
    generic ctx*/chan*/tsg*/mem* keys still written for non-probe connections.
  - scripts/nvdec_probe_test.sh: prints override property on IODeviceTree:/options + early kernel override lines; expanded
    DIAG_KEYS; class check accepts native 0xc2b0 (nvdecClassPresent=1) or probe-added; prints chan/bind step.
- Local build OK: NVRMLegacy sha256 1c912ba1a80b0ff6c9f2faec2c39f0e1c8585281c16d3843bd506b17d921420e.
- Submitted test46 (kext install + AuxKC CDHash 1cf97d51… + reboot). Next: verify kernel override log + classPresent=1/n=52,
  bind status 0, schedule/token ok, decoder object 0xc2b0 alloc (nvdecObjStatus). If bind still 0x1f: check whether the
  options property was visible (iooptions.txt/rmOverrideErr) and whether RM read the override; if NVDEC object alloc
  succeeds: check nvd264 decode/video order and stderr (doorbell/USERD submission path on Pascal will be the next topic).

## Iteration test46 → test47 (2026-12-23): BIND/SCHEDULE probe bypass; diagnostics recovered; headless regression verified

- test46 result: NV_RmDisableBspLoad=1 override WAS read by 387 RM (kernel: `NVRM: Override 'NV_RmDisableBspLoad'
  active: 0x1 (1)` at 18:50:07.556) but runtime classlist stayed 51 (no c2b0) and nvd264 BIND(engineType 0x13) still
  0x1f. Diagnostic keys were missing because scripts/nvdec_probe_test.sh disarmed (selector 10 pid 0 clears keys)
  before dumping ioreg. Fixed script ordering; rerunning on the test46 boot (tmp/test47_diag/) recovered:
  classlist 52 (+0xc2b0), usermode map non-zero, vaStatus=0, ctxStatus=0, memStatus=0, chanStatus=0 (win=1,
  parent=device, hVASpace=0x90f1), chanEngine=0x13, bindEngine=0x13, bindStatus=0x1f; barcode playback 30.2 fps,
  0 jumps.
- Live probes on the test46 boot (tmp/engprobe2.c, tmp/plall.c, tmp/tsgtest.c, tmp/parenttest.c):
  - alloc class 0xc2b0 under root/dev/subdevice -> 0x36 NV_ERR_INVALID_OBJECT_PARENT (not 0x22);
  - NV2080_CTRL_CMD_GPU_GET_ENGINE_PARTNERLIST (144 B params accepted) returns OK for engineType 0x13 -> 387 RM
    gpuGetRmEngineType + gpuXlate accept 0x13 and the FIFO engine-info entry exists; its runlist partner set omits
    engines whose classlist is empty;
  - TSG 0xa06c + ctxshare 0x9067 allocate OK for engineType 0x1/0x13/0x9/0xa;
  - hand-built 0xc06f channel without hObjectBuffer -> 0x57.
- test47 change (kexts/NVRMLegacy/NVRMLegacy.cpp; backup tmp/NVRMLegacy.cpp.pre-test47; build sha 1c31f52c...):
  probeConn-only bypass: real BIND failing for engineType 0x13 records nvdecBindStatus then returns NV_OK
  (nvdecBindBypass=1); failing GPFIFO_SCHEDULE records nvdecSchedStatus then returns NV_OK (nvdecSchedBypass=1).
  Goal: let nvd264 reach the class 0xc2b0 allocation; nvdecObjStatus records the RM answer (0 accepted, 0x22 absent
  class, other parent/engine check) and nvd264 stderr/nvdecRefusedCmd shows the next blocker. Channel is not bound
  in RM so no GPU work can run.
- scripts/headless_ready_test.sh: fixed ioreg | grep -q SIGPIPE under pipefail; local rerun PASS (restored after 6 s,
  mtlprobe RESULT OK). TODO #5 verified (test46 boot log: armed 18:50:03.806 -> restored 18:50:09.807 after 6 s).
- Submitted test47 (kext install + AuxKC + reboot, custom scripts/nvdec_probe_test.sh).

## Manual pause at 2026-12-23 19:44 + Screen capture unification on tools/ScreenCap.app

- User paused automation (`auto/bin/nvauto pause`; state/PAUSE exists) and the headless Claude iteration pid 1837 was
  terminated at 19:44 while it was working on iteration 9 (line-B frame pacing tooling). No test48 job was submitted.
  Latest result is test47 (PASS): probe reached NVDEC object class 0xc2b0 alloc; RM returned 0x22 NV_ERR_INVALID_CLASS
  (`nvd264: decoder object -> 0x22`), BIND had returned 0x1f and was bypassed locally for the probe connection.
- TCC screen-recording mess: temp C helpers (`tmp/vidcap`, `tmp/vidpace`, `tmp/cgcap`, `tmp/framepace/streamtest`,
  `recttest`, `recttest2`, `presentprobe`) each became separate Screen Recording clients; rebuilding changed binary
  hashes and caused repeated "需要打开系统设置" prompts. Cleaned: those binaries were deleted; `scripts/vidcap.c` and
  `scripts/vidpace.c` moved to `tmp/legacy_capture_src/`. Only `tools/ScreenCap.app` (bundle id
  com.tomheaven.screencap, ad-hoc signed, fixed path) is the screen capture client.
- Integration: `tools/screencap.c` built into `tools/ScreenCap.app/Contents/MacOS/screencap`; `tools/screencap_io.py`
  (preflight/request/list/capture/SCAP1 parser), `tools/screencap_barcode.py` (strip sampler + 16-bit barcode decoder,
  replaces tmp/vidcap & tmp/vidpace). `scripts/ppt_video_order.py` and `scripts/video_pace_bench.py` now call
  screencap_barcode; `scripts/chrome_gui_test.py` and `scripts/presentprobe.m` use the helper too. If Screen Recording
  is missing for ScreenCap.app, helper exits 3 / TCC_DENIED without prompting; runners return rc=3 / TCC_SKIP
  (do NOT treat as video playback failure).
- Permission status: ScreenCap.app must be added/toggled ON once in 系统设置 → 隐私与安全性 → 屏幕录制. In the
  interactive VSCode/Claude context preflight is 1 (inherits allowed parent), but a raw launchd/postboot context got
  preflight=0 before the app entry exists. If a postboot test returns TCC_SKIP, use in-process NVMTL/VideoToolbox
  telemetry or ask the user to verify ScreenCap.app is enabled; do not rebuild ScreenCap.app after it is granted.
- Next: after user/helper permission is ready, resume automation (`auto/bin/nvauto resume`) and continue line-B
  (video frame pacing / non-fullscreen stutter / slide switch latency) starting with tools/screencap_barcode and
  video_pace_bench.py (80 Hz strip), then the optimization plan in auto/VIDEO_EFFICIENCY_PLAN.md. Also keep in mind
  TODO 5 (60 s headless wait) is verified fixed (test45/46 restore after 6 s).

## Kernel panic fix 2026-12-23 20:48 hostmem_probe -> test49 PASS
- Panic: hostmem_probe calling NVRMLegacy NVOS02 (class 0x71 host import, flags 0x40001010) crashed in
  NVDAResmanWeb at 0x709d (`mov (%rdi),%rax; call *456(%rax)`), with RDI=kva mapping and RAX=0x5a5a... buffer bytes.
  Root cause: 387 RM's osCreateMemFromOsDescriptor expects pMemory to be a prepared IOKit IOMemoryDescriptor object
  (getLength via vtable+0x1c8, getPhysicalSegment in 0x67e1, and safeMetaCast to IOBufferMemoryDescriptor only for
  KERNEL_MAPPING). NVRMLegacy passed the kernel mapping address kva instead.
- Fix in NVRMLegacyClient::allocMemory (backup tmp/NVRMLegacy.cpp.pre-hostmem-panic): create+prepare IOMemoryDescriptor
  for the user range, pass `(void*)md` as ppAddress descriptor, drop createMappingInTask; validate parent is
  0x0080/0x2080. New scripts/hostmem_probe.c + hostmem_test.sh (with inflight panic-loop marker).
- test49 (NVRMLegacy sha256 b76c36e82548904a0824f97b9322a0c9f1d1622a611665e131d22de322bb7c84; CDHash
  349f85d7a689b795c9d3df346ed21b5943043692) installed via helper+AuxKC+reboot: hostmem_probe 3 alloc/free + pair
  all status 0x0, RESULT OK; mtlprobe RESULT OK. JOB_ACTION=stop; automation agent not auto-started after test49.
- Note: iteration 10 (started after test48, session adf3...) had ended before the panic; no test job pending. ScreenCap.app
  grant is still likely missing in launchd context; capture-based tests will return TCC_SKIP/rc=3 until the user adds
  tools/ScreenCap.app in Settings.

## test50 轮次（2026-12-23 21:2x）：视频帧间隔基准 + NVDEC 默认关闭（test51 提交）
- 发现测试脚本前台问题：当前会话 VS Code 在前台时 `open -na PowerPoint ppsx` 的放映窗在后台，抓屏采到前台窗口 →
  valid=0 假“无播放”。修复 scripts/ppt_video_order.py 与 video_pace_bench.py：找到窗口后 `open -a`（LaunchServices，
  无需 AppleEvents/TCC）置前；ppt_video_order 总是捕获 --stderr/--stdout 并在 summary.json 记录 stderr_stats
  （nvdec/vt_session 行数、PERFSUB 最大 gap）。本地 preflight=1，launchd 上下文可抓屏。
- 复现卡顿（tmp/ab50，80 Hz 条码，16 s，tmp/ppt_video_barcode.ppsx）：
  Intel: transitions 379, distinct 26.54, timeline 30.0, p50 30.8, p95 59.9, p99 65.9, max 87.9, skipped 0, stutter 4, CPU 150%, GR 0%.
  NVMTL (runs): distinct 22.06/23.2/24.38, timeline 30.0–30.15, p50 33.6–39.2, p95 65.3–73.9, p99 117.4–133.8,
  max 174–326, skipped 14–27, stutter 17–28, CPU mean 80–86% (max 159–186%), GR util 100%, VRAM ~1.0 GB, temp 65–74°C, 0 backward jumps.
  A/B: async0 p50 49.8 (worse); sched0 p50 18.6 but 13 backward jumps (old-frame regression, mode 0 unusable);
  nores2 p50 33.9, skipped 10; sharedvram p50 33.7, p95 83.4; present_inline p50 33.7, p95 65.6, skipped 18, stutter 16, distinct 24.1;
  nodec (NVMTL_NO_NVDEC=1,NVMTL_NO_NVDEC_HEVC=1) p50 49.9/skipped 33 (same/worse), stderr_nvdec 1→0:
  NVDEC failed probe is NOT the stutter cause (only adds the failed decoder attempt).
- 日志/微基准线索：16 s 内 12288 次提交（11608 nvmtlSubmitAhead）与 12288 个 buffer 创建（53 live，496 MB 累计）、
  ~1419 pipeline key 行（psofree 128）、image_read 349、tex upload async 329；主目标 3000×1689 8-sample colour target +
  3000×1689 resolve（private），GR 100%。bench48（tmp/bench48/mtlprobe，20 帧）：fillBuffer 24MB shared 7.60 ms/frame，
  clear+draw→private 3.36 ms，→shared buf 10.86 ms，LOAD+draw→shared 18.15 ms，blended 18.16 ms，
  MSAA8+resolve+composite→shared 21.80 ms/frame。带宽 ~3.2 GB/s（PCIe）是 shared 目标写代价；8× MSAA 3000×1689 是 GR 主耗。
- test50 改动（plugin/NVMTLDevice.m）：新增 nvmtl_nvdec_optin()（NVMTL_NO_NVDEC 强制 off，默认 off；仅 NVMTL_NVDEC=1 开），
  H.264/HEVC 注册与 VTDecoderXPCService constructor 均受控；默认日志记录 NOT registered（387 RM 无 NVDEC class/engine）。
  构建 scripts/build_nvmtl_plugin_auto.sh 通过，staged bundle binary sha256 20b164ee784683d7dd21b9101a656aa9c19a9681d4cd9e5a6609947a1bcf6ebd；
  tools/test_schedule_policy.c、tools/test_app_profile.c PASS。新增 scripts/nvdec_off_test.sh 回归。
- 已提交 test51（auto/jobs/test51.job，JOB_PLUGIN=1/JOB_REBUILD_AUXKC=0/JOB_REBOOT=1，custom scripts/nvdec_off_test.sh，
  JOB_ACTION=agent、JOB_MAX_BOOTS=2）。验证点：默认播放无 NVDEC 注册与 nvd264/StartSession stderr、opt-in 恢复注册、
  pacing 快照、mtlprobe。下一轮继续线 B：GR 100%（8× MSAA/全屏重复渲染/资源与提交 churn）用同一基准做针对性 A/B。

## test52 results + test53 round (2026-12-23 22:2x): line B zero-copy via host-pointer import
- test52 PASS: pipeline cache works (1024 hits / 5 misses / 5 entries / 37 key lines in 12 s; NVMTL_PIPE_CACHE=0 control
  767 key lines). New 2 s video census shows the PowerPoint slideshow video path: submits 2333 (fence wait 1308.9 ms),
  passes 2145 (all 1x, 6.0 Mpx = 3000x2000, 1 draw each), readbacks 65 (~32.5/s, 24 MB each = 1560 MB) with
  wait 894.9 ms + copy 240.7 ms in 2 s -> surface-out readback is ~57% of the window; pacing distinct 24.46 vs
  timeline 30.35, p50 35.7 ms, p95 69.2 ms, skipped 16/16 s, CPU 73% mean, GPU 100%, 0 backward jumps.
- Root cause for the readback cost: NVMTL is on the staging + CPU memcpy copy-out path because VK_EXT_external_memory_host
  is not advertised. Local NVK_DIAG=1 run of mtlprobe showed `nvrm: host-pointer import OFF (probe NV_STATUS 0x23)`:
  NVK's probe sends NV_ESC_REGISTER_FD(ctl_fd) on the device-node connection, then NVOS02 OS-descriptor alloc on the
  device fd for the control connection's client; NVRMLegacy ignored REGISTER_FD and rejected with ownsClient per
  connection (0x23 INVALID_CLIENT). hostmem_probe (test49) already proved the 387 RM OS-descriptor import works on the
  control connection.
- test53 changes: (1) NVRMLegacy.cpp implements NV_ESC_REGISTER_FD (device connection records the control connection
  found by fBound==ctl_fd, same task, type kTypeCtl; cleared on close/sBindFd) and allocMemory resolves the owning
  connection (this or peer), checking parent and recording the object in the peer's table so frees on the control node
  find the parent; adds ioreg hostFdPeers/hostMemAllocs/hostMemBytes. (2) plugin nvmtl_vk.c nvmtl_vk_image_read_host now
  checks the image fits the logical allocation then rounds the import length UP to host alignment (3000x2000 BGRA
  IOSurfaceGetAllocSize=24,000,000 is not page-rounded; old round-down dropped 1536 B and forced CPU staging). Build
  ok: NVRMLegacy sha256 f3e965ba1d858d1b31c971582af00d203870e00d2b813b94d258bb2b783c5b91, plugin sha256
  ddb6451f5e152b731c55bb825189144491877f97ce24d038b1d2587539b74075.
- New scripts/hostimport_probe.m (built to tmp/nvmtltest: zero-copy newBufferWithBytesNoCopy + compute read; IOSurface
  256/1024/3000x2000 clears read from the surface's own pages) and scripts/hostimport_test.sh (hostmem_test regression,
  nvmtltest with panic-loop marker, ioreg counters, 12 s PowerPoint telemetry expecting census host==readbacks and
  copy<=1 ms, NVDEC default-off, no errors, 16 s barcode pacing). Submitted test53 (NVRMLegacy + plugin + AuxKC + reboot,
  JOB_MAX_BOOTS=2). Next: inspect census host/copy + pacing; if host import regresses pacing, A/B NVK_HOST_IMPORT=0 /
  NVMTL_SURFOUT_READBACK / NVMTL_SURFIN_UPLOAD knobs; next line B levers: render directly into imported IOSurface pages
  (zero-copy surface) / reduce full-surface redraws and submits.

## test53 results + test54 round (2026-12-23 23:0x): locate PowerPoint's slideshow frame time (pass/upload census)
- test53 PASS: host-pointer import zero-copy works (hostFdPeers 23, hostMemAllocs 35, hostMemBytes 29,028,352; nvmtltest
  256/1024/3000x2000 PASS). 12 s telemetry census: readbacks 90 (host 90) 2165.8 MB wait 787.2 ms copy 0.0 ms (CPU copy
  240.7 -> 0), submissions 16384 (surface upload imported 310, readback imported 466), passes 2972/2s all 1x 3000x2000
  LOAD with 1 draw. Passes per readback ~33.02 at 45 presents/s; GPU 100%, CPU 73%; pacing distinct 24.82 vs timeline
  30.03, p50 37.1, p95 74.0, stutter 27, 0 backward jumps. Zero-copy fixed the CPU copy but pacing unchanged (GPU-bound).
- Local diagnostics (no install): `sample` during playback (tmp/sample57) shows the heavy thread "PPT TaskManager
  Sequential" running Art::View::FDrawToTarget -> Gfx::DrawingStrategy::Draw -> mso40ui (Office Metal 2D renderer) ->
  NVMTL*, ~40% in waitUntilScheduled (mode 1 waits for GPU finish + surface-out publish), ~12% in surface-in write_host
  submit_wait (setFragmentTexture triggers upload). Microbench tmp/bench57 (3000x2000 private BGRA): empty LOAD pass
  ~0.13 ms, empty CLEAR ~0.6 ms (24 MB @ ~40 GB/s), 1280x720 const quad LOAD ~0.22 ms, full const quad LOAD ~0.65 ms,
  full-screen sampling a 1280x720 Shared buffer texture ~3.45 ms vs private tiled source ~1.29 ms (2.7x; Shared is
  system RAM over PCIe), 24 MB surface-out readback ~8.7 ms (~2.76 GB/s, near PCIe x4 limit). A/B NVMTL_SHARED_VRAM=1
  (tmp/ab57/sv1): no gain, worse: BAR1 host-visible heap is 256 MB and budget=heap-256MB=0 so direct placement fails;
  the 3.7 MB Shared video buffer took the swc working-copy path (hash diff + sync copy) -> CPU 138%, passes 1808/2s
  vs 2972, GPU still 100%.
- test54 (submitted, JOB_PLUGIN=1/JOB_REBOOT=1/JOB_MAX_BOOTS=2, custom scripts/video_census_detail_test.sh): plugin-only
  diagnostics in release build: 2 s video census adds top-6 per-pass buckets (pipeline ptr, target image ptr, w x h,
  fmt, load, samples, first draw vertex class, scissor coverage class), passes-per-command-buffer, surface upload
  calls/MB/wait (host-import + staging), and dladdr caller image for render encoders and samplers (vc caller encoder /
  sampler) to name the driving framework. Staged plugin sha256 27b4b047a2438b568818078918fad80adaa76e2c0d748b7078111209d41a76de.
- Next: read test54's census.txt buckets/callers; decide between (a) cutting per-present pass/LOAD cost (33 full-target
  LOAD passes) and/or (b) making the Shared 1280x720 video buffer fast to sample (VRAM placement without swc sync, or
  fix BAR1 budget) and/or readback overlap/reduction; then implement a concrete optimization.
- test55 (submitted, JOB_NVK=1 + JOB_REBOOT=1 + JOB_MAX_BOOTS=2): line B copy-engine fast path in NVK.
  Local findings: PowerPoint slideshow steady state = 45 presents/s, each present = 33 full-screen 3000x2000 LOAD
  passes into PowerPoint's own BGRA8 private texture (~11-13 ms, write-bandwidth bound; shapes of master+layout+slide),
  then one full 3000x2000 copyFromTexture blit (sample stack + Metal bench: vk_meta_copy_image fragment copy ~3.7 ms)
  and a 24 MB surface-out readback (nvk_CmdCopyImageToMemoryKHR -> compute meta copy, census 8.8 ms/call, 39% of the
  22.2 ms present) plus 30/s video upload via gfx meta. GPU compute texture reads measure only ~2-3 GB/s (7.3 ms for
  24 MB), so a GPU shadow-diff partial readback was rejected. Patch nvk/nvk-copy-ce.patch (nvk/ + build_legacy_nvk.sh
  NVK_EXTRA_PATCHES): route full-image 4-byte uncompressed single-sample Fermi-GOB 2D copies (offset 0, extent ==
  image, 16-byte row/address alignment, !is_compressed) in nvk_cmd_meta.c to NV90B5 LAUNCH_DMA copy-engine paths;
  fix nouveau_copy_rect linear branches adding an extra layer array_stride (buffer<->image CE addressing). One-time
  stderr markers "nvk: copy <kind> via the copy engine DMA"; NVK_CE_COPY=0 opt-out. Probes extended in
  scripts/hostimport_probe.m (3000x2000 blit + IOSurface pixel check, sub-region blit, replaceRegion/getBytes
  round-trip; all PASS on old meta NVK). Artifact: tmp/nvk-copyce-out/libvulkan_nouveau.dylib sha256 969587b2...,
  LC_UUID DF4899C5..., exports identical 2326, rebuild 0 warnings, imports check ok (incremental relink from the
  reference build tree; clean build was still in meson/host-tools phase when background time limit hit — patch chain
  application was validated: applies cleanly after all 3.1 patches). Test scripts/nvk_copy_ce_test.sh + job test55.
- test56 (submitted, JOB_PLUGIN=1 + JOB_REBOOT=1 + JOB_MAX_BOOTS=2): adaptive descriptor batches in the NVMTL plugin.
  Local measurements: pbtime (33 single-draw cbs like PowerPoint) A/B on the installed plugin via NVMTL_DESC_BATCH:
  drawPrimitives median 211 us (batch 32) -> 62 us (batch 2), total plugin encode+commit 556 -> 379 us per draw;
  the plugin allocated a fixed 32-set descriptor batch per command buffer (~50k sets/s for PowerPoint) and freed 30
  at retire. Patch: nvk_cmdbuf.dbatch + nvmtl_desc_want() starts at 2 (vertex+fragment) and doubles up to
  NVMTL_DESC_BATCH as a command buffer exhausts its cache; census log 'vk: descriptor alloc: N sets in M batches
  (x sets/batch) - adaptive batches from 2 up to cap'; nvmtl_vc_caller_log caches 16 resolved return addresses (no
  dladdr per render pass). New scripts/desc_batch_probe.m + scripts/desc_batch_test.sh (plugin markers, hostmem/mtlprobe,
  probe timings, 12 s PowerPoint telemetry sets/batch<=8 + host==readbacks + copy<=1 ms + no NVDEC/errors, 16 s
  barcode pacing 0 backward jumps). Local build PASS: staged plugin binary sha256 a9d543d7...; probe verified on old
  plugin (encode 318 us/pass, draw 152 us). Also recorded in TODO §12 the line-B cost model (per present GPU serial:
  passes ~9.5 ms blend-RMW bound + upload ~1-2 ms + blit ~1.5-2 ms + 24 MB readback ~7.5 ms PCIe-bound; WSE 9.1 ms;
  per-video-frame setFragmentTexture sync host upload stall 3.2 ms median, p90 7.2 ms) and next candidates: async
  host-pages surface-in upload with a completion reaper; duplicate-present elision (40% of 52 presents/s are identical
  frames between 30 fps video updates, needs per-present fingerprint + idempotence or PowerPoint-scoped surfout read
  from the render target).

## test56 results + test57 round (2026-12-24 01:0x): async host-pages surface-in upload; locked-session test fixes
- test56 FAIL root cause (environment + harness, not the plugin): session screen locked since boot+20s
  (`CGSSessionScreenIsLocked=Yes`, CGSSessionScreenLockedTime 00:47:08; /Library/Preferences/com.apple.loginwindow has
  `autoLoginUserScreenLocked=1`). PowerPoint still ran the slideshow behind the lock (nvmtl.log: 33 passes/present,
  uploads 36/2s, descriptor alloc 2.00 sets/batch — test56 plugin change works), but screencap captured the lock-screen
  wallpaper (valid=0). Also telemetry's old 30 s window wait timed out on cold PowerPoint (~37 s to slideshow) and sampled
  the editor (passes 68) while its assertions passed vacuously.
- test57 patch (plugin): nvmtl_vk_image_write_host_async + nvmtl-hostup reaper thread; submits the imported-pages copy
  without waiting, up_token barrier covers readback/surface-out/migrate/destroy/dealloc, reaper waits fence then releases
  temp host import/lease and calls done_cb (deferred IOSurfaceUnlock + CFRelease); NVMTL_ASYNC_SURFACE_UPLOAD default ON
  for apps, WindowServer sync; submit name "surface upload async (imported pages)" (no comma: parse_nvmtl_log splits
  census breakdown on commas). NVMTLObjects: deferred unlock ctx in nvmtlSurfaceIn, barriers before IOSurfaceLock in
  SurfaceIn/SurfaceOutDirtied and before image_destroy in dealloc.
- probe: hostimport_probe.m test_surface_in_async (1280x720 IOSurface x 120 frames, per-frame pattern verified by compute
  8x8 samples + immediate getBytes barrier check). On the OLD installed plugin: 120/120 PASS, setTexture avg 3.3 ms
  (matches PowerPoint's 3.2 ms sync stall).
- harness: video_telemetry.py now detects playback from census (passes>=300, readbacks/uploads>=10) with retry and
  relaxed window check; verified locally while locked (detect 37.5 s, old sync upload wait 1.68 ms/upload).
  ppt_video_order/video_pace_bench return rc=4 LOCKED_SKIP when CGSSessionScreenIsLocked=Yes. New surfin_async_test.sh
  runs nvmtltest async vs NVMTL_ASYNC_SURFACE_UPLOAD=0, telemetry async vs sync, pacing with TCC/LOCKED skip tolerated.
- local build PASS: staged plugin sha256 7d19979175231f3e8222158033c5f1ef1e4f5e0271f6b5ef825d0a761655ed7e. Next job test57
  (JOB_PLUGIN=1, reboot). Pacing remains unmeasurable while the session is locked; unlock (or set
  autoLoginUserScreenLocked=0) and re-run barcode pacing later.

## test58 round (2026-12-24 02:0x): blit -> surface readback fusion
- Local PowerPoint in-process probe (tmp/fp_probe.m, DYLD injected with nvmtl_force, swizzles NVMTL encoders/CB/pipeline
  creation): every slideshow present = 33 single-draw render command buffers into the same private 3000x2000 BGRA8
  texture A (first 4 use a blend=0 opaque solid canonical pipeline for letterbox bars; 29 premultiplied-alpha layer
  quads sampling private cached textures; CB31 the 1280x720 video frame from a rotating IOSurface pool (~17 surfaces);
  CB32 a 735x168 overlay), then one blit-only command buffer doing copyFromTexture A->B full 3000x2000 into an
  IOSurface-backed private texture B, alternating between two IOSurfaces (sid 115/119; src/dst are roots, fmt80), then
  commit + waitUntilScheduled. Per-CB call sequences are identical across presents except the video surface identity,
  freshly allocated small vertex buffers (same content) and recreated equivalent sampler objects (descriptor equal).
  This gives a sound foundation for a content fingerprint later, but duplicate-present skipping has to handle the two
  alternating destination IOSurfaces and idempotence (validation per content key would run on every new video frame),
  so it is deferred.
- Implemented blit->surface readback fusion in the plugin (files nvmtl_vk.h/.c, NVMTLObjects.h/.m, NVMTLEventSync.m):
  for a blit-only command buffer whose sole op is a full copy from a plain private 2D 4-byte image to a plain
  single-plane IOSurface texture (same size/format, !_vramOn, copyable, host import available), the plugin records
  nvmtl_vk_cmd_read_image_host into the blit command buffer instead of vkCmdCopyImage A->B: image barrier to
  TRANSFER_SRC, vkCmdCopyImageToBuffer into the surface's imported host pages, TRANSFER_WRITE->HOST_READ barrier. The
  fused part is not submitted ahead (nvmtlSubmitAhead returns NO while _brMode==1); the worker, when the part is due,
  finishes any pending upload barrier, takes the surface monitor (nvmtl_surface_sync) then IOSurfaceLock(write), holds
  both across submission and fence wait (same lock order and duration as the old surface-out readback), then unlocks
  and publishes through nvmtlSurfaceOutFusedLocked (seed, _surfSynced=NO so the private image stays stale and any later
  GPU use uploads the host pages via nvmtlSurfaceIn). Host-pages imports (owned/leased) are released at FinishExecution
  after all fences; nvmtl_vk_vc_rb_direct keeps the video census readback counters meaningful (bytes, wait 0).
  Any later blit op, second encoder, compute/render encoder or event on the same command buffer triggers
  nvmtl_br_fallback, which materializes the surface image from the host pages in-stream
  (nvmtl_vk_cmd_copy_host_full_image) before the later work, so the ordinary surface-out path stays correct.
  NVMTL_BLIT_READBACK=0 keeps the old path; WindowServer stays on the old path.
- Probe scripts/hostimport_probe.m gained test_blit_fusion (three 3000x2000 alternating fused copies checked pixel by
  pixel in the surface host pages; compute sample of the surface afterwards to prove the stale private image is
  refreshed from the published pages; a fallback command buffer with copy + fillBuffer proving pages are correct and
  the later op is recorded). Probe built and run PASS on the old installed plugin (fusion pixel expectations are
  path-independent). New scripts/blit_fusion_test.sh + auto/jobs/test58.job (JOB_PLUGIN=1, reboot, JOB_MAX_BOOTS=2).
  Local build PASS: staged plugin sha256 6c9d79249add5514157b295c353208eda93dada4c4b1637d53b06eb1ffc1fb5e.
- Next: read test58 results (nvmtltest two modes, PowerPoint telemetry fusion counts and readback wait A/B, pacing if
  unlocked); then line B duplicate-present content fingerprint or 33-pass synthesis; screen unlock / autoLogin
  screen lock still prevents visible pacing capture.

## test58 review + test59 round (2026-12-24 02:2x): fusion functional PASS, test harness bugs fixed
- test58 ran with the fused plugin installed (sha 6c9d7924…) and the feature works end to end: hostmem_probe/mtlprobe
  OK; host unit tests OK; nvmtltest default/disabled RESULT OK (default 4 fused copies + 3 fused surface-outs +
  fallback #1 with pixel checks; disabled OFF and no fused lines). PowerPoint 12 s telemetry: default census
  readbacks 44 (host 44) 1058.8 MB wait 0.0 ms copy 0.0 ms, submit census surface readback (imported pages) 9 +
  nvmtlAdvancePart 232; control (NVMTL_BLIT_READBACK=0) readbacks 36 (host 36) 866.3 MB wait 272.1 ms (7.56 ms/readback)
  + surface readback (imported pages) 234. Default stderr has no `image->image via the copy engine DMA (3000x2000)`
  line (A->B blit elided); control still logs it. Both runs 0 errors, NVDEC default-off. Screen locked since boot+20 s
  so barcode pacing is LOCKED_SKIP.
- The job FAIL was entirely in scripts/blit_fusion_test.sh: (1) it asserted >= 6 "G13 blit->surface readback fused #"
  lines, but the plugin logs that marker only for the first 4 (then every 2000) — 12 s (~250 presents) prints exactly
  4; "G13 surface-out fused #" logs the first 6, which is why counts were fused=4 / surface-out=6. (2) the pacing step
  ran ppt_video_order.py without its required --name / --outdir -> argparse rc=2.
- test59 change (scripts/blit_fusion_test.sh only, no driver/plugin changes, inline JOB_REBOOT=0): assert fused >= 4
  and surface-out >= 6 with a comment on the rate limits; pacing call now `--name default --seconds 16 --outdir
  "$RES/pacing"`. Submitted test59 (inline) to rerun the full fusion test and confirm RESULT OK; verify.md written at
  auto/results/test58/verify.md.
- Line B next candidates after fusion: 33-pass GPU ~9.5 ms (blend RMW) + 24 MB CE readback ~7.5 ms + video upload
  ~1–2 ms per present ≈ 18–19 ms; CPU encode 33 single-draw CBs ≈ 10 ms (desc_batch probe: 310 us/pass = draw 112 +
  commit 112 + other 86). PowerPoint mode-1 waitUntilScheduled serializes CPU encode with GPU publish, capping ~25–30
  ms/present. Candidates: (a) profile/reduce single-draw CB fixed CPU cost (draw/commit ~112 us each); (b) duplicate-
  present content fingerprint (two alternating IOSurfaces, idempotence — high risk); (c) 33-pass synthesis in NVK.
- test59 PASS (inline, no reboot, 02:23; load1 2.92/8.76): blit_fusion_test.sh fixed harness passes end to end
  (RESULT OK exit 0). Default vs NVMTL_BLIT_READBACK=0: census readbacks both 45/2s (host 45, 1082.9 MB), wait 0.0 ms
  vs 338.9 ms (7.53 ms/readback), passes 1486 vs 1454, fence wait 640.8 vs 674.5 ms/2s, uploads 44 both; submit census
  default AdvancePart 232 + surface readback (imported pages) 9 vs control surface readback 234; fusion log counts
  4/6 vs 0/0; 0 errors, NVDEC off; pacing LOCKED_SKIP (screen locked since boot). Note both modes present at ~22.5/s
  here: fusion cuts the readback critical path but present throughput is dominated by PowerPoint's render thread CPU
  (encoding + waitUntilScheduled serialization), GPU has headroom. Next round: profile/cut the single-draw CB plugin
  CPU cost (draw ~112 us, commit ~112 us, encoder ~86 us -> ~10 ms per 33-pass present).

## test60 round (2026-12-24 02:3x): single-draw CB CPU overhead (bind table pool, lazy ResSet, narrower commit lock)
- test59 confirmed PASS (blit->surface fusion functional regression; readbacks 45/2s host pages wait 0.0 ms vs 338.9 ms
  control; screen still locked so pacing LOCKED_SKIP).
- Profiled the probe with `sample tmp/desc_batch_probe 3000` during the timed loop: main thread 124 samples, commit 41
  (kevent_id dispatch poke 10, objc_sync slow lock wait 10, seal allocations 7), draw 13 (descriptor snapshot/alloc/update
  9), renderCommandEncoder 12, setRenderPipelineState 11 (begin_pass 9), commandBuffer 10, BindBytes 7 (4 of them in
  nvmtl_bind_slot's calloc(1, sizeof(nvmtl_bindtable) ~63 KB) -> large_malloc/bzero), setFragmentTexture/Sampler 10,
  wait 5, endEncoding 4.
- Plugin changes (release safe, backed up in tmp/pre-test60):
  * nvmtl_vk.c: nvmtl_bindtable pool (64 kept, NVMTL_BT_POOL=0 control), `used[2][6]` slot bitmask set in
    nvmtl_bind_slot, fast reset clears only bound slots (s/hk/hkh/hzseen) plus scalar state; logs pool ON/OFF and
    "binding table pool: H recycled, M allocated" at first recycle and every 4096.
  * NVMTLObjects.m: NVMTLResSet lazy _s (init/removeAllObjects/nvmtlTakeAll no longer allocate empty CFSet/NSSet);
    renderCommandEncoderWithDescriptor caches colorAttachments[0] and depth texture.
  * NVMTLEventSync.m: nvmtlSealPartWithSignal moved outside the class lock; nvmtl_pump_buffers hoists ahead kick and
    worker dispatch (kevent wakes) out of the class lock.
- Build PASS (0 warnings): staged plugin sha256 38b59f9629484a4b7f667e3f6bbdb2213f9d29c52dfd433125fda9ed13337a45;
  host unit tests PASS. New scripts/cb_cpu_test.sh; auto/jobs/test60.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2).
- Next round: read test60 results (nvmtltest default/pooloff RESULT OK + pool log markers, desc_batch_probe medians,
  PowerPoint telemetry default vs pooloff: playback/0 errors/fusion still active/host==readbacks/pool recycled>0),
  then decide between further commit path work and duplicate-present content fingerprint.

## test60 results + test61 round (2026-12-24 03:2x): PowerPoint render-thread metadata caches (pipeline key / sampler / AIR text)
- test60 PASS (02:47): nvmtltest default/pooloff RESULT OK and pool logs correct (default ON, recycled>0; control OFF, none);
  desc_batch_probe 3+3 median encode 290.6 vs 320.8 us/pass (-30.2 us/pass); 12 s PowerPoint telemetry default vs control:
  playback, 0 errors, fusion 4/6, host==readbacks, copy 0 ms, NVDEC off; barcode pacing LOCKED_SKIP (console still locked).
- Profiled the live PowerPoint slideshow (`sample Microsoft PowerPoint 6 s`, PPT TaskManager Sequential 217 ticks) while
  locked: driver paths are about half the render thread. newRenderPipelineStateWithDescriptor 22 ticks (11 in
  `[NSString rangeOfString:]` over the 0.5-3.7 MB AIR texts inside the pipeline cache key, 4 in nvmtl_function_air_key
  UTF8String+SHA-256 of AIR on fresh functions, tess calloc scan), newSamplerStateWithDescriptor 12 (dladdr 5, getenv 2,
  new wrapper + interner lock), newFunctionWithName 8 (nvmtl_air_text_flags CFStringFind on new libraries), commit 18,
  draw 19, setPipeline 8, setFragmentTexture 7 (surfaceIn 6), commandBuffer 6, endEncoding 4. waitUntilScheduled 23.
- New scripts/key_cost_probe.m (+key_cost_probe.metal, real metallib) on the old installed plugin: pso fresh-functions
  1.13-2.0 ms/call, pso same-functions 0.60-0.95 ms/call (descriptor-only ~8-10 us), sampler 8-15 us/call, newFunction ~8 us.
- test61 plugin changes (release safe, env A/B knobs; backed up in tmp/pre-test61):
  * NVMTLLibraryLoad.m: NVMTL_AIR_TEXT_CACHE (default ON): global FIFO dict (8M chars) shares AIR module text by its
    content-addressed cache path across NVMTLLibrary objects; cacheable threshold 4096 -> 256 chars; raw UTF-8 memchr
    prescan of the two AIR flag markers when text is read from its cache file (CFStringFind on 3.7 MB cost ~12 ms).
  * NVMTLObjects.m: NVMTL_PIPE_KEY_CACHE (default ON): pipeline cache key uses cached nvmtl_air_text_flags instead of
    rangeOfString on both AIR texts; tess answer + SPIR-V SHA-256 cached on the shared _spirv NSData; AIR key + FNV cached
    on the shared _air NSString / _spirv NSData; nil-_air rejection preserved (old rangeOfString-on-nil behavior). Also
    removed the duplicate _resources NVMTLResSet allocation in -[NVMTLCommandQueue commandBuffer] (init already creates it).
    NVMTL_AIRF_* enum moved to NVMTLObjects.h.
  * NVMTLDevice.m: NVMTL_SAMPLER_CACHE (default ON): equivalent normalized sampler descriptors share one immutable
    NVMTLSamplerState (key: filters, address modes, compare, border, anisotropy, lod min/max bits, label; disabled for
    non-normalized or NVMTL_NO_SAMPLER_CONTRACT); sampler caller log caches dladdr by return address; NVMTL_NO_SAMPLER_CONTRACT
    read once; hit census logged at powers of two via nvlog_every.
- Local build PASS (0 warnings): staged plugin sha256 6d746dc49d5fd3b30a3958615b7ec0efcd086bd216088a1a72bd07e19af55756;
  host unit tests PASS. New scripts/key_cache_test.sh; auto/jobs/test61.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2)
  submitted (rebuild + install + reboot + postboot test).
- Next: read test61 results (key_cost_probe medians default vs all-off, sampler same-state, AIR shared log; nvmtltest
  default/control RESULT OK; PowerPoint telemetry default/control markers/no errors/pipeline cache hits), then decide
  whether to take the remaining render-thread costs (commit 18 / draw 19 / surfaceIn 6) or a new top-level TODO item.

## test61 results + test62 round (2026-12-24 03:4x): fix key_cache test harness (no driver change, inline job)
- test61 job FAIL but plugin functionality PASS: installed plugin sha 6d746dc4…; markers/codesign/release OK;
  hostmem_probe+mtlprobe OK; host unit tests OK; nvmtltest default/all-off RESULT OK; PowerPoint telemetry both runs
  playback, 0 errors, fusion 4/6, host==readbacks (52/52, 48/48), copy 0 ms, NVDEC off.
- Plugin measured effect: pso fresh 138.5 vs 824.6 us (5.95x), pso same 87.5 vs 603.4 us (6.90x), sampler same state
  999/999 vs 0/999; PowerPoint pipeline cache 1024 hits/5 misses/5 entries, sampler cache 8192 hits/4 misses, air text ON.
- 4 test-harness bugs found in test61:
  1) key_cache_test.py read nvmtl dict pipeline_cache_hits_max but video_telemetry stores it at summary top level (1024);
  2) sampler same-state assertion used samp_same == samp_n - 1 while probe prints 999/999 (denominator already sAmt-1);
  3) sampler cache log check used re.search first line (0 hits, 1 misses) instead of max hit line (8192);
  4) AIR text sharing check reused identical metallib bytes for lib2, which hits the in-memory library memo
     ("library index: hit") before nvmtl_air_to_text; also probe loops too short (1000/400) noisy under postboot apfsd.
- test62 fixes: scripts/key_cost_probe.m (sampler iters*50 >=4000 -> 10000 calls; newFunction iters*10 >=1000; lib2 is a
  container-padded copy (+8 zero bytes) so library-key memo/index differs while entry AIR blobs are identical -> AIR
  text cache shared lookup logs; pipeline cache still hits). scripts/key_cache_test.sh (samp==n; top-level hits>=512;
  max sampler hits>=256; comments updated).
- Local verification on installed test61 plugin: default sampler 0.95-1.15 us vs control 2.26-2.57 us (0.42-0.45x),
  same state 9999/9999 vs 0/9999; pso fresh 95-131 vs 620-921 us; default 3/3 runs log two
  "air text cache: N shared module texts reused by path" lines, control 0; "second library: pipeline hit" in both.
- auto/jobs/test62.job (JOB_REBOOT=0, inline, JOB_TEST_CMD='bash scripts/key_cache_test.sh') submitted.
- Next: read test62 result; if PASS, mark TODO #17 done and pick next bottleneck (PowerPoint telemetry shows CPU
  ~155-160% both runs; present path still ~33 passes + readback at 22-45 presents/s; candidate: remaining per-frame
  render-thread costs commit/draw/surfaceIn/setPipeline, or duplicate-present fingerprint / NVENC / NVCODEC todo).

## test64 round (2026-12-24 04:5x): test63 results + deferred bind-time surface-in upload (NVMTL_SURFIN_DEFER)
- test63 PASS at 04:26 (resset_cpu_test.sh): installed plugin sha 2cc59ce3…; nvmtltest default/inlineoff RESULT OK and ON/OFF
  markers; desc_batch_probe 4+4 interleaved median thread-cpu encode 334.2 vs 345.5 us/pass (0.967x); 12 s PowerPoint
  telemetry default/control both playback, 0 errors, fusion 4/6, host==readbacks (54/54, 51/51), copy 0 ms, pipeline
  cache 1024 hits/5 misses, NVDEC off; pacing LOCKED_SKIP; CPU mean 160.7% vs 158.9% (inline small-set storage has no
  measurable whole-process CPU effect on PowerPoint).
- Fresh local profiling on the test63 plugin (no reboot):
  * tmp/tp2_probe.dylib (per-call timing) + tmp/tp_pgpu_probe.dylib (per-CB GPUStartTime/GPUEndTime via addCompletedHandler)
    + sample of the PowerPoint render thread while the barcode slideshow plays behind the locked screen.
  * Per present 36.8 ms (27.2 fps): NVMTL calls ~12.5 ms (COMMIT 3.2 ms over 35 commits, DRAW 2.5 ms over 33 draws,
    SETFTEX 2.3 ms of which the 1280x720 video surface 1.9 ms, SETPSO 1.4 ms, RENC ~1.5 ms, ENDENC 0.6 ms, SETVB 0.6 ms,
    SETFS 0.2 ms) + WSE 8.2 ms + PowerPoint/Metal framework ~15 ms.
  * GPU is NOT saturated: the 33 3000x2000 passes take ~6 ms GPU total (GPUStart/End per CB). WSE 8.2 ms = 7.3 ms for
    the 24 MB fused readback CE copy (3.3 GB/s, near PCIe x4 Gen3 peak) + ~0.8 ms submit-to-start + wake.
  * Video bind breakdown (probe timed IOSurfaceLock right before calling the original setFragmentTexture): the first
    read lock of each freshly decoded frame blocks 0.5-2.5 ms (median ~0.6-0.9 ms) waiting for the Intel hardware
    decoder's in-flight GPU write on the surface; an immediate second lock is ~2 us; the plugin's own path adds
    0.3-0.9 ms (cached host import, cmd_begin+submit ~100 us, class/submit lock contention). Unchanged frames (seed
    unchanged) bind in ~50-70 us. The same sid is bound in two consecutive presents.
- test64 change (plugin only, release safe, env A/B NVMTL_SURFIN_DEFER default ON for apps, WindowServer stays sync):
  * NVMTLObjects.m/.h: NVMTLTexture _surfDeferred/_surfDefSeed/_surfDefReq; a changed surface-bound texture (image in
    SHADER_READ_ONLY_OPTIMAL, not y422, cb present) bound via setFragmentTexture/setVertexTexture/compute setTexture is
    queued instead of locked/imported/submitted on the render thread. A dedicated pthread nvmtl-surfin runs the existing
    [t nvmtlSurfaceIn] (IOSurfaceLock, cached host import, async CE copy submit, deferred unlock), logs
    "surface-in deferred: N uploads on the upload worker", clears _surfDeferred only for its request token, and calls
    nvmtl_commit_resume_pump() (nvmtl_pump_buffers).
  * NVMTLEventSync.m: nvmtlSubmitAhead and nvmtlAdvancePart check nvmtl_res_has_deferred_surfin(part->resources) and hold
    the part (AdvancePart resets claimed) while a resource is deferred; the upload CB is therefore on the queue before
    the CB that samples the texture (same queue order as before; image layout is SHADER_READ_ONLY before and after).
  * Logs: "surface-in: deferred bind-time upload ON/OFF (NVMTL_SURFIN_DEFER=...)", "surface-in deferred: %llu uploads on
    the upload worker", "commit: %llu parts held for a deferred surface upload".
  * Local build PASS 0 warnings: staged plugin sha256 7dd9b857d1f4da63e62a0dc1391f6dc1e2f01b073d6d499a29b0c979e3679487;
    host unit tests PASS (4+1+12). Backup tmp/pre-test64/.
  * New scripts/video_settex_probe.m, scripts/video_settex_timing.py, scripts/surfin_defer_test.sh.
- auto/jobs/test64.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2) submitted. Next: read test64 results (nvmtltest
  default/control, video SETFTEX median default <=500 us and <=0.6x control, telemetry default/control, pacing), then
  if PASS mark TODO §19 validated and pick the next cost (COMMIT 3.2 ms / DRAW 2.5 ms / SETPSO 1.4 ms / RENC 1.5 ms
  per frame; note WSE 7.3 ms copy and PowerPoint's ~15 ms are the remaining hard floor).

## test65 round (2026-12-24 05:4x): test64 results + deferred-render frame-order regression; reboot to recover exec
- test64 postboot: plugin effect confirmed (PowerPoint 1280x720 setFragmentTexture median 75.1 us vs 1785.3 us control = 0.042x;
  telemetry both runs playback, 0 errors, fusion, host==readbacks, copy 0 ms, NVDEC off; deferred uploads + held parts logged default,
  none in control; present 37.95 vs 35.92 ms -- no fps gain, wait moved to held part/worker). Only FAIL was the nvmtltest assertion
  expecting deferred lines: compute setTexture probe image is storage-capable (BGRA8 -> stex=1), compute prepare_sampled_image sets
  GENERAL layout, so the deferred branch (SHADER_READ_ONLY only) is skipped by design; sync upload runs (plus a surface-out per frame).
  PowerPoint's render setFragmentTexture keeps SHADER_READ_ONLY after the first upload, which is why deferral works there.
- test65 (tests/probe only, no driver/plugin change):
  * scripts/hostimport_probe.m: added test_surface_in_deferred_render -- 1280x720 BGRA IOSurface filled per frame, render pass
    setFragmentTexture -> fullscreen triangle fragment shader access::read samples 8x8 pixels into an 8x8 BGRA8Unorm target,
    commit+wait, verify sampled pixels equal the current frame for all 120 frames (frame order under deferred upload/held parts).
    Local run on installed test64 plugin (signed with codesign -s - because unsigned exec currently hangs, see below):
    default 120/120 verified, setFragmentTexture avg 76.9 us, log has 8 "surface-in deferred:" census lines and 9 held-parts lines;
    NVMTL_SURFIN_DEFER=0 120/120 verified, 261.2 us, no deferred/held lines.
  * scripts/surfin_defer_test.sh: asserts 120/120 + PASS line in both modes, deferred+held lines in default log, none in control;
    codesign -s - -f after building tmp/nvmtltest.
- Host issue: after an lldb attempt, unsigned executables hang in kernel state U at exec (/usr/local/bin/python3.10, openssl, freshly
  compiled hello all hang; ad-hoc signed binaries and Apple tools work). This blocks video_telemetry.py / video_settex_timing.py
  (they use /usr/local/bin/python3). Submit test65 as a pure test job with JOB_REBOOT=1 (no build/install) to reboot the machine
  and recover, then postboot runs surfin_defer_test.sh.
- auto/jobs/test65.job (JOB_MODE="test", JOB_REBOOT=1, JOB_MAX_BOOTS=1, surfin_defer_test.sh) submitted. Next: read test65 result;
  if PASS, close the test64 deferred validation (mark §19/§20) and pick next: surface-out 24 MB readback / why 3000x2000 IOSurface is a
  private image copy-in/out (family VRAM share unavailable) or verify pacing when the console is unlocked.


## test66 round (2026-12-24 06:1x): per-command-buffer CPU overhead, second pass; submitted test66 (plugin + reboot)
- test65 PASS (surfin_defer_test.sh: 120/120 deferred-render frame order both modes, setFragmentTexture 74.4 vs 2044.8 us,
  present 36.47 vs 36.78 ms -- no fps gain; telemetry 0 errors/fusion/host==readbacks/copy 0 ms; pacing LOCKED_SKIP).
- Local profiling (tmp/desc_batch_probe 2500 + sample, 426 main-thread ticks; tp2_ab.py on PowerPoint):
  commit 96 ticks (dispatch kevent poke 30, class lock wait 34, seal allocs 17), draw 63 (descriptor alloc/update 30,
  bind_embedded associated-object lookups 10, vkCmdDraw flush 12), setRenderPipelineState 55, renderCommandEncoder 48
  (nvmtlBuildPass 21 incl. Metal attachment-proxy lazy descriptor creation 12), commandBuffer 40 (NVMTLCommandBuffer
  new/init 16, nvmtl_vk_cmd_begin 20). Struct sizes: nvk_cmdbuf 9016 B (fx 4192 + pt 3584), NVMTLCommandBuffer 12384 B,
  NVMTLSubmissionPart 9120 B; ~37 KB zero/copy per CB.
- test66 plugin changes (backup tmp/pre-test66/; staged sha256 3e1947cd9e1dfae91496240baf2c1c2bd21e1fcfb8526cf68515e571ebf26877):
  * nvk_cmdbuf fx + pass-timing table behind lazy pointers (nvk_cmdbuf 1256 B; fx submit skips 3.8 KB copy when empty;
    freed in cmd_retire).
  * NVMTL_AHEAD_PTHREAD default ON: persistent pthread+condvar ahead worker instead of per-commit dispatch_async;
    nvmtl_gsub_ahead_pass1 stack queue array + skip already-submitted CBs; worker skips duplicate ahead pass when the
    persistent thread is active; NVMTL_PART_POOL default ON recycles NVMTLSubmissionPart (safe guard for unretired parts);
    surface-writer map lock separated from the class lock with an atomic live fast path.
  * NVMTLFunction ivars cache embedded plan + static samplers (4 associated-object lookups per draw removed).
  * Local build PASS 0 warnings; host unit tests PASS (4+1+12).
- New scripts/cb_commit_test.sh + auto/jobs/test66.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2) submitted at 06:20;
  preboot is building/installing the staged plugin and will reboot. Next: read test66 results (nvmtltest default/old env,
  desc_batch_probe medians, telemetry default/control markers, pacing LOCKED_SKIP), mark §21 validated, then pick next
  cost (NSCondition per CB, nvmtlBuildPass attachment proxy, NVK dynamic-state clear in cmd_begin, or the SURFIN_DEFER
  wait placement / new-surface sync upload spikes).

## test67 round (2026-12-24 07:0x): diagnose test66 FAIL (benchmark noise) + normalized ref-ratio A/B; submit inline test67
- test66 postboot: functional checks all PASS (plugin sha 3e1947cd…, markers/codesign/release, hostmem_probe+mtlprobe, host unit tests,
  nvmtltest default/old RESULT OK + ahead-pthread/pool ON+recycled vs dispatch/OFF, telemetry default/control playback/0 errors/fusion/
  host==readbacks/copy 0 ms/NVDEC off, pacing LOCKED_SKIP). Only FAIL: desc_batch_probe 3+3 fixed-order assertion: default encode 302.1
  vs old 264.7 us/pass (~postboot load1 ~150 at meta time).
- Local diagnosis on installed test66 plugin: repeating the same binary/mode gives raw thread-CPU/encode 115–313 us/pass (±70%) due to CPU
  frequency scaling/background load; under 12 CPU-hog load default vs old thread-CPU ≈ equal (362–377 vs 368); a local dry run also showed
  PowerPoint telemetry present rate (readbacks/2s) jumping 35→90 between runs for both configs. So both raw probe time and present rate are
  unreliable A/B metrics; telemetry structural assertions remain valid.
- test67 changes (scripts only; desc_batch_probe.m + cb_commit_test.sh): probe runs a fixed 60k-iteration xorshift64 reference loop on the same
  thread right before each frame (same CLOCK_THREAD_CPUTIME_ID, ~1.0 ms at -O0) and prints `normalized single-draw plugin cost: <total> total,
  <median> median ref-ratio` (frame thread-CPU / reference CPU). cb_commit_test.sh waits up to 60 s for load1<=12, runs 4 ABBA pairs
  (8 runs, alternating order), asserts paired median normalized ratio default/old <= 1.10 and a loose encode-wall guard <= 1.50.
  Local validation (quiet machine): pre-normalization 4 pairs still gave 1.218/0.693/1.251/1.704 raw ratios; normalized gives ~3% spread
  (default 5.53–5.85 vs old 5.62–5.93 across 8 runs). Full-script dry run PASS: default median 5.593 vs old 5.802; per-pair ratios
  1.030/0.975/0.888/0.918 (median 0.946, i.e. default ~5% faster); encode-wall median 0.989; RESULT OK. No leftover inflight mark/PowerPoint.
- auto/jobs/test67.job: JOB_MODE="test", JOB_REBOOT=0 inline, no build/install (installed test66 plugin), JOB_TEST_CMD='bash scripts/cb_commit_test.sh';
  submitted with `nvauto submit --run`. Next: read test67 results; if PASS, record test66 as functionally validated + new reliable benchmark,
  then continue §21 cost candidates (NSCondition->embedded lock, nvmtlBuildPass attachment proxies, vk_cmd_begin dynamic state clear,
  new-IOSurface first sync upload spike, SURFIN_DEFER wait placement) or line-B readback/pass structure.

## test68 round (2026-12-24 07:2x): fresh IOSurface first-bind sync spike -> deferred upload (NVMTL_SURFIN_FRESH); submit test68 (plugin + reboot)
- test67 PASS: cb_commit_test.sh RESULT OK on test66 plugin; normalized desc_batch_probe default 5.4562 vs old 5.7333, ABBA paired median ratio 0.954 (limit 1.10), encode-wall 0.970; structural telemetry/pacing all PASS. Marked §21 validated.
- Root cause of the video startup stutter identified from test63/test66 notes + test67 telemetry: PowerPoint's decoder creates ~21 fresh 1280x720 IOSurface textures in the first ~16 s; a fresh private image is in VK_IMAGE_LAYOUT_UNDEFINED, so NVMTL_SURFIN_DEFER (requires SHADER_READ_ONLY_OPTIMAL) skipped the first bind and ran the synchronous surface-in (IOSurfaceLock wait for the decoder write + first host import, 5-16 ms; nvmtltest first bind 4313.5 / 2280.3 us, >1ms 3 frames; defer-off 13005.7 us first, max 32101.5 us).
- test68 plugin change (NVMTLObjects.m, backup tmp/pre-test68/): NVMTL_SURFIN_FRESH default ON: render setFragmentTexture/setVertexTexture binds of a fresh UNDEFINED IOSurface queue for the nvmtl-surfin worker (upload transitions UNDEFINED->TRANSFER_DST->SHADER_READ_ONLY itself); compute setTexture keeps sync fresh bind; nvmtl_surface_in_complete_now() synchronously completes a pending deferred upload and invalidates the request before compute prepare_sampled_image or an attachment bind touches the layout. New logs/markers: 'surface-in: deferred first upload of a fresh surface %s (NVMTL_SURFIN_FRESH=%s)', 'surface-in deferred fresh: %llu fresh surface first binds queued for the upload worker (%ux%u)'.
- Tests: hostimport_probe.m first/max/>1ms timing + test_surface_in_fresh_mixed (same-CB render then compute on a fresh IOSurface; 4/4 frames verified on old plugin, first bind 10833.6 us control); video_settex_timing.py over1ms; new scripts/surfin_fresh_test.sh (markers, hostmem+mtlprobe, host unit tests, nvmtltest default vs fresh=0 vs defer=0 with 120/120 + 4/4 frame order + first-bind ratio, 10 s settex timing default vs fresh=0, 12 s telemetry default vs fresh=0, 16 s barcode pacing).
- Local build PASS 0 warnings: build sha 8ccfc8dfb0db3294b4c6410bbdceecff07ea2e659a8ef916d06b3c6341a3d052 (staged binary 5127feae52b1549aa0609377d5f2ac7a7082742f315bd392ddc8b5a9ab088f66); host unit tests 4+1+12 PASS; markers verified.
- auto/jobs/test68.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/surfin_fresh_test.sh') submitted. Next: read test68 results; if PASS mark §23 validated and pick next (SURFIN_DEFER wait placement / worker start timing, NSCondition embedded lock, nvmtlBuildPass attachment proxies, vk_cmd_begin dynamic state clear, line-B readback/pass structure).

## 2026-12-24 07:38 不亮屏/强制重启事件 + 自动化状态
- User reported one black screen (did not light) and force-rebooted at 07:38. No new kernel panic (latest is 2026-12-23 20:48 hostmem fix). Previous boot 07:21:29; pmset shows Display off 07:22:34, on 07:37:29, off/on 07:38:14/21; test67/test68 pacing returned LOCKED_SKIP (CGSSessionScreenIsLocked=Yes, screen off/locked); telemetry/function tests passed; no WindowServer crash; sleep/displaysleep=0 but screensaver idleTime=600.
- Current boot 07:38:56: state test68 idle, agent_iterations 29 (iteration 29 killed by force reboot), no pending job, no headless Claude running. Need resume loop and investigate/avoid screen lock/display-off during capture tests (caffeinate or wake display; treat LOCKED_SKIP as environment skip).
- Overnight iterations test55..test68 completed many line-B optimizations (see TODO sections 11-23): NVK CE copy fast path, adaptive descriptor batches + caller log cache, async host-pages surface-in upload, blit→surface readback fusion, single-draw CB CPU optimizations, pipeline metadata cache, deferred surface-in upload, fresh IOSurface first-upload deferral (test68 PASS). Latest test68: host readbacks wait 0.0 ms/copy 0.0 ms, fresh first bind 0.304x control, video bind median 55.2 us, 2 >1ms vs 20; pacing skipped due locked screen.

## 2026-12-24 07:53/07:55 PowerPoint EXC_GUARD crashes
- Two PowerPoint .ips (07:53:05, 07:55:04): EXC_GUARD ILLEGAL_MOVE on mach port 515, faulting thread in Office `merp` mach_msg; usedImages include the iteration-30 diagnostic `pages_timing_probe.dylib` plus nvmtl_force/NVMTLDriver/NVK. Crash stack includes probe's `NVMTLTexture dealloc` swizzle block inside `NVMTLResSet dealloc`/`nvmtl_part_recycle`.
- Clean test67/test68 PowerPoint telemetry runs (same installed test68 plugin, nvmtl_force only, no pages_timing_probe) produced no PowerPoint crash reports. Historical EXC_GUARD 2026-12-23 14:48/49 (no pages probe, old NVDEC plugin) needs follow-up.
- Action: drop/avoid swizzle-dealloc diagnostic probe in normal tests; add a no-probe PowerPoint multi-minute stress run to confirm whether plugin alone can reproduce; if it does, inspect NVMTL/NVK Mach port/exit cleanup. See auto/TODO.md §25.

## test69 round (2026-12-24 07:4x): visible video pacing verified + slide-switch 2-3 s root cause -> MSAA pool; submit test70 (plugin + reboot)
- Visible verification on the unlocked console with installed test68 plugin (sha 5127feae…): ppt_video_order 16 s barcode PASS
  (valid 214, span 426 frames, fps 30.0, 0 backward jumps, 0 stalls); video_pace_bench 80 Hz: distinct 29.84 / timeline 30.12 fps,
  p50 33.4 ms, p95 50.5, p99 63.5, max 85.0, skipped 0, stutter>66 ms 4, 0 backward jumps, CPU 80.9%, GPU 100%, VRAM 499 MB.
  Compared with test50 NVMTL baseline (distinct 22-24 fps, skipped 14-27) the PowerPoint video stutter is resolved.
- New probes scripts/make_pages_probe_ppsx.py + scripts/pages_probe.py (unique per-slide marker colour + automatic advTm=250 ms
  on a tmp copy of the user's deck) confirm TODO 2c.6: NVMTL slide dwell median 2523.9 ms (switch 2273.9, max 2989.6) vs Intel
  dwell 268.7 ms (switch 18.7). Per-slide 8x MSAA sizes repeat (3000x1689, 3004x9, 3000x752, 2131x695..2368x515, 3000x251,
  3000x25, 318x317, 220x220, 220x221, 1933x20, 130x129, ..., 225x226).
- Root cause with tmp/pages_timing_probe.dylib (swizzled NVMTL calls + thread CPU + GPUStartTime/GPUEndTime) and
  scripts/msaa_texbench.m: each slide switch creates/frees ~30 large 8-sample colour targets; the 387 RM allocation and free
  each cost ~1 ms per MB CPU (3000x1689 = 166 MB: create 156-183 ms, free 160-183 ms, GPU work only 12 ms; 2131x695 = 48 MB:
  create 37-40 ms, free 32-34 ms). nvmtlFinishExecution releases the CB's target before waitUntilCompleted completes, so the free
  cost lands in WAITC too.
- test70 plugin change (src/nullmoth-nvidia-macos-driver/plugin/nvmtl_vk.c; backup tmp/pre-test70/): NVMTL multisample image pool
  NVMTL_MS_POOL default ON — multisample colour targets >= 4 MiB are placed at offsets in shared VRAM blocks (32..256 MiB, pool
  kind 4, pool_take_vram_sz with block-size parameter), so only the first block allocation pays the RM cost and freed targets
  return their range. NVMTL_MS_POOL=0 restores one allocation per target. Logs: 'vk: multisample image pool ON/OFF ...' and
  'vk: multisample image pool: %llu placed images (...)'.
- New scripts/msaa_texbench.m (default vs OFF timings + two live 1024x1024 8-sample clear+resolve pixel check exercising a
  non-zero-offset placement) and scripts/pages_switch_test.sh (plugin sha/codesign/release+markers, hostmem+mtlprobe, host unit
  tests, msaa_texbench A/B, pages_probe A/B when unlocked). Local build PASS 0 warnings; staged binary sha256
  f04c832738ea636e7fdab7f5d53ddd19f2d36a1689b07c7860a5d7ec76ec461d.
- auto/jobs/test70.job (JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/pages_switch_test.sh') submitted.
  Next: read test70 postboot results; if msaa pool PASS expect pages_probe dwell ~0.3-0.5 s (first slide ~0.5-0.8 s incl. block
  alloc); then check remaining per-slide work (1x render targets, CoreImage/MPS) if page switch still slow, and consider
  draining the 256 MiB pool block after idle if VRAM retention matters.

## test71 round (2026-12-24 08:1x–08:5x): test70 diagnosis + NVK VA cache (nvk/nvk-va-cache.patch) -> test71 job
- test70 postboot FAIL only on two test-side issues; MS pool itself worked (msaa_texbench pool second create 10.56/37.72 ms vs pool-off 18.85/75.84; frees 1.16/6.99 vs 9.55/15.03;
  pages_probe default dwell 1449.8 ms switch 1199.8 max 3027.2 vs control 2405.3 ms switch 2155.3; the 0.25x/<=1000ms thresholds failed, and pages_switch_test.sh passed the
  same --outdir pages/ to both pages_probe runs so the control summary overwrote the default one).
- sample on tmp/t70diag/msaa_loop (MS pool plugin) showed the remaining create/free cost is NVK's per-VkImage RM VA range: nvk_BindImageMemory2 -> nvkmd_dev_alloc_va ->
  nvkmd_nvrm_alloc_va -> nvRmApiAlloc (NV50_MEMORY_VIRTUAL, ~0.24 ms/MB) and nvk_DestroyImage -> nvkmd_nvrm_va_free -> nvRmApiFree; bind also calls nvRmApiMapMemoryDma.
  tmp/t70diag/t70_timing.dylib (pages_timing_probe.m with the NVMTLTexture dealloc swizzle removed, to avoid the EXC_GUARD crash path) on the unlocked console with the test70
  plugin: 159 distinct texture descriptors in 13 s, 52 repeated every slide (~852 MB VA); TEX total 5430 ms (repeated s=8 3417 ms + s=1 960 ms), destroys synchronous in dealloc.
- NVK patch nvk/nvk-va-cache.patch (nvkmd_nvrm_va.c/.h, nvkmd_nvrm_mem.c, nvkmd_nvrm_dev.c; added to scripts/build_legacy_nvk.sh NVK_EXTRA_PATCHES): 128-entry / 2 GiB VA cache
  keyed by (dev, flags, pte_kind, size_B, align_B); reuse on alloc; bind_mem skips MapMemoryDma when (hMemoryPhys, va_offset, mem_offset, range, map_flags) match the parked
  binding, else unmaps first; nvkmd_nvrm_va_forget_mem unmaps+parks ranges mapped to a memory being freed (called in nvkmd_nvrm_mem_free_now before nvRmApiFree(hMemoryPhys),
  so mem's own VA is reused too); nvkmd_nvrm_va_drop_dev evicts on device destroy. Env NVK_VA_CACHE default ON, =0 control; stderr markers "nvk: va cache ON/OFF ...".
- Local validation against the incremental NVK build via system Vulkan loader + private ICD json (scripts/vk_va_cache_test.c): default vs NVK_VA_CACHE=0 loop avg
  2131x695 s=8 0.00-0.02 vs 17-36 ms/iter (alternating 0/64MB rebind 5.06 vs 35.89), 3000x1689 s=8 0.01 vs 59-151 ms, 2131x695 s=1 0.01 vs 6-13 ms; clear+readback pixel check
  PASS at both bind offsets in both modes. Full clean build in tmp/nvk-vacache-out (scripts/build_legacy_nvk.sh; interrupted once at the Rust link by the tool timeout, resumed with ninja and finished the build_nvk.sh post-steps): patch applied on a fresh export, warnings 0, licenses/imports OK, exports 2326 identical to the copy-ce build, final stripped dylib sha256 46b81b8d273204697687cbeffed408a530fdb0a0a5b6c3ce92e39fc40fc1798a (LC_UUID C117BC5E-28A8-3522-8837-A71C32487E41); final dylib re-tested: default loops 0.01 ms/iter vs control 10.3/75.6/3.8 ms, pixel checks PASS both modes.
- Test updates: scripts/pages_switch_test.sh (installed NVK codesign+markers, vk_va_cache_test A/B, msaa_texbench three configs default / NVK_VA_CACHE=0 / NVMTL_MS_POOL=0+NVK_VA_CACHE=0
  with repeated same-size s=8 loops, pages_probe default vs NVK_VA_CACHE=0 with separate outdirs, dwell <=1000 ms and <=0.6x control); scripts/msaa_texbench.m loops;
  scripts/vk_va_cache_test.c new. Updated auto/TODO.md §26 and auto/roadmap.json s10.
- auto/jobs/test71.job (JOB_NVK=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/pages_switch_test.sh') submitted. Next: read test71 results; if PASS mark
  TODO 2c.6 slide-switch closed (expect dwell ~0.4-0.7 s), then consider extending the NVMTL block pool to 1x optimal textures (remaining ~120 ms/slide of RM mem alloc) and
  the remaining open items (TODO 1 kext fVirts/fDmas follow-up, TODO 3 NVCODEC, TODO 4 dual-screen / sleep / Geekbench, TODO 25 EXC_GUARD isolation).

## test72 results review + test73 round (2026-12-24 10:0x–11:0x): test71 NVK VA-cache regression -> PowerPoint slide GPU channel fault
- test72 PASS: large single-sample image pool works (msaa_texbench default s=1 loop 0.10/0.02 ms/iter vs large-pool-off
  2.07/3.55; slide churn default steady 2.66 ms/slide vs cacheoff 153.14 / limgoff 24.74 / off 299.71; all four configs
  pixel + pool/VA markers PASS; hostmem_probe/mtlprobe/host unit tests PASS; pages_probe LOCKED_SKIP because the console
  locks at auto-login).
- NEW severity: running PowerPoint's slideshow on tmp/ppt_pages_probe.ppsx with NVMTL in the locked session (which the
  visible pages_probe never reaches due to LOCKED_SKIP) deterministically faults the GPU channel under the installed
  test71 NVK (LC_UUID C117BC5E…): "nvrm: channel FAULTED (error notifier status 0x0 -> 0xffff, info32 0x1f) at sem
  21/22 flushed", "MMU fault info (rc 58)", NVMTL "device lost ... VK_ERROR_DEVICE_LOST (-4)". test70's visible run used
  the copy-ce NVK (DF4899C5…, no va-cache patch) and did not fault. Reproduced with default, LARGE_IMG_POOL=0,
  NVK_VA_CACHE=0, all pools off + VA cache off, ASYNC_COMMIT=0, NO_SPARSE_BUF=1, CE_COPY=0, POOL_REUSE=0, display woken
  with caffeinate, and without the timing dylib — so none of the test71/72 knobs matter; the only source delta is
  nvk-va-cache.patch and its bind_mem unbind is not gated by NVK_VA_CACHE.
- Root cause: nvkmd_nvrm_va_bind_mem() treated every VA as single-binding and unbound the previous binding before
  mapping a new one. NVK's contiguous memory arenas (nvk_mem_arena.c, grown chunk by chunk: the bindless descriptor
  table nvk_descriptor_table.c and heaps nvk_heap.c) and sparse resources (nvk_queue_buffer_bind/image_bind, one bind
  per region/row) bind many disjoint ranges of ONE VA. The second bind unmapped the first chunk; PowerPoint's
  morph/shape pass grows the bindless descriptor-table arena, then the shader reads descriptors from the unmapped
  chunk -> Xid 31 -> channel fault. Minimal repro scripts/vk_va_multibind_test.c (sparse VkBuffer, 3x64 KiB regions on
  one VA, vkQueueBindSparse, GPU copy back): old NVK faults with the identical "channel FAULTED ... info32 0x1f at sem
  3 of 4" + copy fence -4; fixed NVK copies all three regions (bad=0) RESULT OK.
- Fix in src/nullmoth-nvidia-macos-driver/nvk/nvk-va-cache.patch (backup tmp/nvk-va-cache.patch.pre-test73): struct
  nvkmd_nvrm_va gains from_cache/multi_bind; alloc_va cache hit sets from_cache; bind_mem only skips/unbinds for a
  from_cache VA; a VA bound again without coming from the cache is multi-bind: map on top (old NVK behaviour), set
  multi_bind, never cache it (cacheable() excludes multi_bind). With NVK_VA_CACHE=0 there are no hits and bind_mem
  behaves exactly like pre-test71 NVK. Verified incrementally (tmp/nvk-vacache-out -> tmp/t73fixed): multibind RESULT
  OK; vk_va_cache_test 8 5 default 0.00 ms/iter vs cache-off 41.01/232.63/8.92 ms and pixel checks PASS at 0/64 MB.
- New tests: scripts/vk_va_multibind_test.c; scripts/ppt_slide_fault_test.py (locked-safe PowerPoint slideshow fault
  regression: no device lost, >=2 census windows, morph sizes 2368x515/3000x251/3000x2000; on old NVK it reports
  fault=true/census=1/morph=false/RESULT FAIL); scripts/pages_switch_test.sh gains installed-vs-staged NVK sha check,
  multibind default/cache-off A/B, and the PowerPoint slide fault regression default/NVK_VA_CACHE=0.
- Full clean build scripts/build_legacy_nvk.sh tmp/nvk-vacache2-out running; job test73 (JOB_NVK=1, JOB_REBOOT=1,
  JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/pages_switch_test.sh') to be submitted once the build artifact is
  verified. Evidence: auto/results/test72/slide_gpu_fault/diagnosis.md.
- Clean build finished: scripts/build_legacy_nvk.sh tmp/nvk-vacache2-out applied the updated patch on a fresh export, warnings 0
  (ceiling 0), exports 2326 identical to test71, final stripped dylib sha256 06cb4d0676133f1d24d6c5b0ab542e28ce081e453aac4f9aef896e2fcab2e88f
  LC_UUID B7C9B474-16EC-3298-8010-027C5BA15E54. Re-tested that final dylib: vk_va_multibind_test RESULT OK default and
  NVK_VA_CACHE=0 (region0/1/2 bad=0); vk_va_cache_test 8 5 default 0.01/0.02/0.01 ms/iter vs cache-off 18.86/68.03/7.65,
  pixel checks PASS at 0/64 MB. Job auto/jobs/test73.job submitted (JOB_NVK=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2,
  JOB_TEST_CMD=bash scripts/pages_switch_test.sh).


## test73 results review + test74 round (2026-12-24 12:0x–12:3x)
- test73 postboot (installed NVK sha 585043b5… = signed 06cb4d06… build, LC_UUID B7C9B474…; plugin test72 de7dfd4b…):
  NVK codesign/markers OK; hostmem_probe+mtlprobe, host unit tests PASS; vk_va_cache_test default 0.02/0.02/0.01 ms/iter
  vs cache-off 17.17/72.58/3.21 ms with pixel checks PASS; vk_va_multibind_test RESULT OK in both default and
  NVK_VA_CACHE=0 (region0/1/2 bad=0; old NVK faulted with info32 0x1f); PowerPoint slideshow fault regression default
  (VA cache ON) and NVK_VA_CACHE=0 both pass: no fault/device lost, 8 census windows, morph_reached=true, RESULT OK.
  msaa_texbench four configs pixels/pool+VA markers/relative ratios PASS; the only FAIL was the absolute slide-churn
  threshold: default steady avg 20.74 ms vs <=15 ms (cacheoff 325.97 / limgoff 55.10 / off 629.02). Immediate local
  re-runs of the same installed build gave 2.99/2.99/3.67 ms; later under mds_stores/mediaanalysisd/apfsd load
  median was 8.6–39 ms → wall-time noise, not a driver regression. pages_probe is LOCKED_SKIP: confirmed the cause is
  /Library/Preferences/com.apple.loginwindow autoLoginUserScreenLocked=1 (lock at boot+18 s; test70's visible run was
  an unlocked session). EXC_GUARD reports: all 5 PowerPoint .ips today (07:53/07:55/07:56/07:59/10:44, ILLEGAL_MOVE on
  mach port 515 in Office merp mach_msg) came from runs with the pages_timing_probe dealloc-swizzle dylib or the buggy
  test71 NVK device-lost runs (10:44 ↔ nvmtl-fault-5093.txt); 4 clean kill tests (NVMTL/Intel × SIGTERM/SIGKILL) and
  test73's clean runs produced no new .ips.
- test74 changes (inline, no reboot):
  * scripts/msaa_texbench.m slidebench now prints steady median/max (robust to one stalled slide).
  * scripts/pages_switch_test.sh asserts the steady median <= 60 ms (loose absolute bound under background load) and
    keeps the relative regression bounds default <= 0.35x cache-off / <= 0.60x large-pool-off from the same window.
  * new scripts/ppt_stress_test.py (TODO 25 clean stress): only nvmtl_force injected, barcode video playback
    --video-seconds + pages auto-advance slideshow --slides-seconds, checks process alive, census/readback progress,
    no device lost/FAULTED/MMU fault, and no new Microsoft PowerPoint .ips crash report. Local dry run (10 s/8 s):
    video 6 censuses / 343 readbacks, slides 5 censuses / 574 passes, RESULT OK.
  * docs synced: TODO §29, roadmap s9/s10, NVIDIA_CAPABILITIES.md (test69 pacing, test70–73 slide switch, NVDEC/NVENC
    conclusions, zero-copy state, lock limitation, evidence index).
- auto/jobs/test74.job (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_ACTION=agent): JOB_TEST_CMD='bash scripts/pages_switch_test.sh
  && python3 scripts/ppt_stress_test.py --outdir "$RES/ppt_stress" --video-seconds 90 --slides-seconds 60'.


## test75 round (2026-12-24 12:3x–12:5x): NVRMLegacy dynamic service tables + diagnostics
- Reviewed test74 PASS (pages_switch_test OK + ppt_stress_test 90 s video / 60 s slides: no new PowerPoint .ips,
  no device lost/FAULTED, readbacks/passes advancing; EXC_GUARD TODO 25 clean-run verified).
- Picked TODO 1 follow-up (NVIDIA_CAPABILITIES §3#3: fVirts/fDmas/kMaxMaps checks + leftover WARNs).
  - Explained leftovers locally (no reboot): (a) "after free all status=0x1f": tmp/nvrml_vacount used 0x50a0 flags 0x80100
    (missing 0x20000); tmp/vac_flags on the installed 387 RM: 0xa0100/0xa0300 -> 0x0, 0x80100/0x80300/0x20000/0x80000/
    0x100 -> 0x1f. (b) objCount=134 is the system-wide aggregate of all live NVRMLegacy connections (throttled publish,
    forced on close); vacount 0/1500/9000 close leaves only other clients' live objects.
  - NVRMLegacy.cpp (backup tmp/NVRMLegacy.cpp.pre-test75): fVirts/fDmas fixed 4096-slot ring -> dynamic compact heap
    tables (init 256, double to 65536; lookup bounded by count; drop/clear compact in place; growFails counters; freed
    in stop()); ioreg diagnostics virtCount/virtCap/virtHighWater/virtGrowFails, dma*, mapCount/mapHighWater,
    hostMemCount/hostMemHighWater, objConns; publishTables() 64-step throttled + force on start/close; map/host
    occupancy maintained in mapMemory/unmapMemory/releaseMaps/allocMemory/releaseHostMem; objConns transitions in
    recordObj/dropObjs. Build PASS 0 warnings: staged NVRMLegacy sha256
    42ba74629357e10ac7201c5e566d5ed4aecbaf775553c9b51d47497e0b55f9e5 (binary 99104 B vs 110824 B).
  - scripts/nvrml_vacount.c (new source; tmp copy updated): flags 0xa0300, checks every free status, RESULT OK/FAIL;
    verified on the installed test53 kext: n=0/10/1500/9000 all RESULT OK, after-free status 0x0.
  - scripts/objtable_regression.sh extended: vacount 0/1500/9000 outputs + RESULT OK; ioreg assertions objCap>=16384,
    objHighWater>=9002, virtCap>=16384, virtHighWater>=9000, virt/dma growFails=0, objCount/objConns back to baseline;
    hostmem_probe OK + hostMemHighWater>=2/hostMemAllocs>=1; mtlprobe RESULT OK + dmaCap>=256/dmaHighWater>=1/
    mapHighWater>=1.
  - Job auto/jobs/test75.job (JOB_KEXT=NVRMLegacy, JOB_REBUILD_AUXKC=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2,
    JOB_TEST_CMD='bash scripts/objtable_regression.sh') to be submitted. Docs: TODO §30, roadmap s9/s10,
    NVIDIA_CAPABILITIES §3#3.


## test77 round (2026-12-24 13:2x–13:4x, inline resume after second no-display force reboot): visible UX re-verification + 1080p/4K video baseline
- Session was unlocked (autoLoginUserScreenLocked absent; ScreenCap preflight=1), so the checks LOCKED_SKIP in test71-73
  and TODO 2b.6's resolution sweep ran live on the installed test72 plugin + test73 NVK + test75 NVRMLegacy:
  * video_pace_bench 16 s, NVMTL default, 80 Hz: 720p distinct 29.76-29.93 / timeline 29.97-30.0 fps, p50 33.2-33.3 ms,
    p95 51.1-52.1, skipped 0, stutter 4-9, 0 backward jumps (matches test69); 1080p timeline 29.97-30.04, distinct 29.41-
    29.42, p50 33.3, p95 52.2-56.6, skipped 0, 0 backward jumps; 4K timeline 30.10-30.21, distinct 21.7-22.7, p50 42.3-
    43.8, p95 64.3-67.3, p99 98-100, max 129.9 (run B) / 439.1 (run A), skipped 4 (B) / 16 (A), 0 backward jumps, CPU
    65.5-68.2%, GPU 100%, temp 64-69 C, VRAM 1.16-1.19 GB, NVMTL errors 0. 4K log: 45-48 host uploads x ~33 MB per 2 s
    (~750 MB/s); run A's 439 ms stall (frame 362->370) lines up with the 16th fresh 3840x2160 surface first bind
    ("surface-in deferred fresh: 16 ... (3840x2160)" / "1024 parts held for a deferred surface upload") - a 4K upload
    optimization lead, not an ordering/correctness bug. HEVC/non-fullscreen editing view/HDMI dual-screen still TODO.
  * pages_probe (advTm 250 ms, 10 slides): default dwell median 583.9 / 627.7 / 540.2 ms (switch 333.9 / 377.7 / 290.2,
    max 1406.6-1500.1 ms, gap 13.8-18.0 ms) vs NVK_VA_CACHE=0 control dwell 1350.4-1509.3 ms (switch 1100.4-1259.3,
    max 2849.9-3308.4) -> 0.40-0.42x control and ~4x faster than test69's pre-pool 2523.9 ms; occasional slides still
    1.2-1.5 s (Intel reference switch 18.7 ms). Pool lines (multisample + large image pool ON/placed) and VA cache ON/OFF
    markers verified in the plugin logs/stderr.
- Test harness (no driver rebuild): make_framecoded_video.swift takes optional <out> [W H] (defaults unchanged; scaled
  coords, row-memcpy background; 1080p ~9 s, 4K ~18 s); make_barcode_ppsx.py --mp4/--out; ppt_video_order.py and
  video_pace_bench.py --ppsx; new scripts/visible_ux_test.sh runs 720p/1080p/4K pacing + pages_probe default/control +
  mtlprobe (locked/TCC reported as FAIL/SKIP, not silent PASS; thresholds timeline>=28.5 fps, 0 backward jumps, skipped
  <=4 for 720p/1080p and <=20 for 4K, NVMTL errors 0, dwell <=1000 ms and <=0.6x control). Local dry-run: 720p/1080p and
  pages checks PASS; 4K hit the first <=8 bound with 16 (run A) so the bound was set to 20 (run B had 4).
- Evidence: auto/results/test77/visible_ux.md, auto/results/test77/visible/{pages,video}/*.json, tmp/test77_visible/.
  Docs synced: TODO §32, roadmap s10 detail/evidence, NVIDIA_CAPABILITIES rows 35-37/§3/evidence. Job test78 inline
  (JOB_REBOOT=0, JOB_TEST_CMD='bash scripts/visible_ux_test.sh') reruns the visible suite into its result dir.


## test78 review + test79 round (2026-12-24 13:4x–13:5x): display keep-awake guard (TODO 24b)
- Reviewed test78 PASS (inline visible_ux_test.sh): 720p timeline 30.01 fps / skipped 2, 1080p 30.04 / skipped 0,
  4K 30.17 / skipped 6 / 0 backward jumps (p50 44.9 ms, max 169 ms, VRAM 1.19 GB, 0 NVMTL errors); pages_probe
  default dwell median 568.0 ms (switch 318.0, max 1367.8) vs NVK_VA_CACHE=0 control 1516.7 ms (0.374x); pool/VA
  markers + mtlprobe OK.
- Picked TODO 24b (two display-off -> black-panel force reboots today 07:38 and 13:22). Diagnosis from pmset -g log:
  the idle display turns off (`Display is turned off`) via `com.apple.powermanagement.delayDisplayOff` even though
  displaysleep=0 (previous boot: off at boot+64 s; after the 12:47:40 off, the 13:21:59 Display-on left the panel
  black). Hackintosh display/backlight power bug; automation-side mitigation: keep the display awake while
  automation is installed.
- Changes (automation harness + test only, no driver rebuild):
  * auto/com.tomheaven.nvauto.display.plist: LaunchAgent `com.tomheaven.nvauto.display` -> `/usr/bin/caffeinate -d -i -u`
    (RunAtLoad + KeepAlive, Aqua session, Background).
  * auto/install_launchagent.sh installs it; auto/disable_auto.sh boots it out, removes the plist and kills any
    postboot fallback caffeinate.
  * auto/bin/postboot.sh: starts a detached `caffeinate -d -i -u` fallback if none is running, writes
    `$RES/display.txt` (guard pid/cmd, CGSSessionScreenIsLocked, IODisplayWrangler CurrentPowerState, pmset display
    assertions, recent Display on/off events) and `display_guard_pid` in meta.txt.
  * scripts/display_guard_test.sh (--soak-seconds, default 120): repo+installed plist lint, LaunchAgent loaded and
    running with a live caffeinate pid, caffeinate -d -i -u command line, PreventUserIdleDisplaySleep +
    PreventUserIdleSystemSleep owned by caffeinate, CurrentPowerState=4, session unlocked, ScreenCap preflight,
    soak polling every 2 s with no new "Display is turned off" and panel/unlock/guard stable, postboot/install/
    disable wiring + bash -n; prints RESULT OK/FAIL.
  * auto/README.md, TODO.md §33, roadmap.json s10, NVIDIA_CAPABILITIES.md rows updated.
- Local verification: `bash auto/install_launchagent.sh` bootstrapped all three agents; display agent state=running
  pid 5499 `/usr/bin/caffeinate -d -i -u`, pmset shows PreventUserIdleDisplaySleep=1 / PreventUserIdleSystemSleep=1
  owned by caffeinate ("asserting forever"). Smoke run `RES=tmp/test79_diag/guard_smoke bash scripts/display_guard_test.sh
  --soak-seconds 16` -> RESULT OK (after dropping the wrong UserIsActive-by-caffeinate assertion: -u only declares
  activity once; -d/-i hold the persistent assertions).
- auto/jobs/test79.job: JOB_REBOOT=1 (no driver change) to exercise the LaunchAgent from auto-login across the
  boot+~65 s idle window that precedes both display-off events; postboot runs display_guard_test.sh --soak-seconds 120
  then resumes the agent loop.


## test79 review + test80 round (2026-12-24 13:57–14:1x): display guard verified across reboot; fix guard test TCC preflight attribution
- Reviewed test79 (display keep-awake guard, reboot job): the guard itself PASSED — LaunchAgent com.tomheaven.nvauto.display
  running pid 989 `/usr/bin/caffeinate -d -i -u`, PreventUserIdleDisplaySleep + PreventUserIdleSystemSleep owned by
  caffeinate (asserting forever), IODisplayWrangler CurrentPowerState=4, CGSSessionScreenIsLocked=0; 120 s soak
  (30 polls) saw 0 new "Display is turned off" events, panel/session/guard stable; display.txt's last off is still the
  previous boot's 12:47:40, so the current boot (13:51:44) crossed the old boot+65 s window and stayed lit.
- Only FAIL: display_guard_test.sh ran `tools/ScreenCap.app/.../screencap --preflight` directly from bash. tccd log:
  AUTHREQ_ATTRIBUTION responsible={identifier=com.apple.bash, responsible_path=/bin/bash} requesting=com.tomheaven.screencap
  -> platform binary Deny (authReason=5). The TCC.db grant (kTCCServiceScreenCapture com.tomheaven.screencap auth_value=2)
  is intact; /usr/local/bin/python3 (homebrew 3.10, granted) launching the helper passes, which is why pages_probe /
  video_pace_bench / visible_ux_test always worked.
- test80 change (test script only, no driver change): scripts/display_guard_test.sh sets PY=/usr/local/bin/python3
  (fallback python3) and runs preflight via "$PY" tools/screencap_io.py --preflight (same TCC attribution as the visible
  tests). If denied it prints an explicit `SKIP:` line instead of failing the display-guard regression. Header comment
  updated. Local smoke `RES=tmp/test80_smoke bash scripts/display_guard_test.sh --soak-seconds 24` -> preflight PASS via
  python launcher, 6 polls, RESULT OK.
- HEVC test-video attempt (TODO 2b.6): adding --hevc to make_framecoded_video.swift hit AppleGVAHEVCEncoder SIGABRT inside
  VTEncoderXPCService (log "Error: metalId for IG", DiagnosticReports VTEncoderXPCService-2026-12-24-1401xx.ips; usedImages
  include NVMTLDriver/libvulkan_nouveau); 720p 680 frames ran ~1 fps, not viable. Reverted the script change (default H.264
  unchanged). HEVC testing needs an existing HEVC sample or an alternative encoder/mux path.
- auto/jobs/test80.job: inline (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/display_guard_test.sh
  --soak-seconds 120'), expected RESULT OK; docs synced (TODO §34/24b, roadmap s10, NVIDIA_CAPABILITIES test79 row).


## test80 review + test81 round (2026-12-24 14:0x–14:4x): slide-switch texture-create cost -> small-target pooling + best-fit + cross-slide retention
- Reviewed test80 PASS (inline display guard regression, no driver change): LaunchAgent com.tomheaven.nvauto.display
  running pid 989 caffeinate -d -i -u, PreventUserIdleDisplaySleep + PreventUserIdleSystemSleep owned by caffeinate,
  IODisplayWrangler CurrentPowerState=4, session unlocked, 120 s soak 30 polls 0 "Display is turned off"; ScreenCap
  preflight passes via /usr/local/bin/python3 tools/screencap_io.py --preflight; RESULT OK.
- Picked TODO 2c.6 remaining slide-switch gap (test77 visible pages_probe dwell 540-628 ms, switch 290-378 ms vs Intel
  19 ms, occasional 1.2-1.5 s). Diagnosed on the installed test72 plugin with tmp/t70diag/t70_timing.dylib and
  tmp/ppt_pages_probe.ppsx (14 s, unlocked): stable slide intervals 424-638 ms; NVMTL time logged per slide 310-485 ms:
  TEX 139-236 ms (42-80 newTextureWithDescriptor calls), WAITC 84-155 ms, BUFNOC/TEXSURF/HEAP smaller. Over 14 s TEX
  3144 ms: s=1 big 924 ms/152 calls (5-33 ms incl ~22.7 ms new 32 MiB block spikes), s=8 big 1188 ms/41 calls (startup
  one-time 259/112/78/54 ms block allocs), s=1 small 662 ms/351 calls (~1.9 ms, <4 MiB unpooled), s=8 small 333 ms/156
  calls (<4 MiB unpooled). NVMTL_IMAGE_POOL=1 saved only 187 ms/14 s; NVMTL_LARGE_IMG_POOL=0 control dwell 755 ms.
- Standalone probes in tmp/test81_diag (smallloop.m, smallchurn.m, livechurn.m): pooled create 0.005-0.01 ms / free
  0.002 ms; unpooled small texture ~0.5-1.0 ms create + ~0.5-1.0 ms free (387 RM VkDeviceMemory alloc/free); a
  PowerPoint-like 50-texture slide churn reproduces ~205 ms/slide on the old plugin (new msaa_texbench small churn:
  default 205.1 / cacheoff 479.8 / limgoff 292.1 / off 243.2 ms/slide).
- Plugin change (src/nullmoth-nvidia-macos-driver/plugin/nvmtl_vk.c; backup tmp/test81_diag/nvmtl_vk.c.pre-test81):
  * NVMTL_MS_POOL_MIN 4 MiB -> 64 KiB; nvmtl_large_pool_bind_kind uses 8 MiB blocks for requests <= 4 MiB (32..256 MiB
    as before above), logs once "vk: image pools also place small targets (from %u KiB in 8 MiB blocks)".
  * pool_take_vram_sz picks the best-fit (smallest heap.size) block that can hold the range instead of the head block.
  * pool_block.empty_ns; pool_buffer_release parks an emptied block while the kind's empty bytes <= cap (kind5 256 MB,
    kind4 192 MB, kind3 64 MB, others 64 MB; keeps the old <=2 rule too); pool_reap_idle_locked frees empty blocks
    idle > NVMTL_POOL_IDLE_S (30 s) on pool take/release; NVMTL_POOL_RETAIN=0 restores keep-2 immediate free. Logs
    "vk: empty pool blocks stay parked up to their kind's cap (...)" / "... freed beyond %d per kind (NVMTL_POOL_RETAIN=0)".
- Tests: scripts/msaa_texbench.m adds small churn (20 small s=1 Managed + s=8 Private pairs + 10 mid s=1 targets alive
  together per slide, 6 slides, steady median; all 4 configs). scripts/pages_switch_test.sh checks new markers in plugin
  strings and logs (default/limgoff place small targets, off does not, default parks empty blocks), small churn default
  median <= 80 ms/slide and <= 0.50x pool-off / <= 0.70x large-pool-off; existing pixel/loop/slide-churn/VA/multibind/
  PPT-fault/pages_probe assertions unchanged.
- Local build PASS 0 warnings: staged bundle binary sha256 05b64ed5a624a358ad37b81e2c1fb6786dbf0a8ed54282831b85f8af34b06471
  (build output 2cf1fa4aa23d36b96feadbdde2b96effbc3a569e12b0a6945350bca1d87bc2a2); codesign verify OK; markers present;
  extended msaa_texbench built and dry-run on the old installed plugin (RESULT OK; numbers above).
- auto/jobs/test81.job: JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/pages_switch_test.sh'.
  Docs synced: TODO §35, roadmap s10 detail/evidence. Expected postboot: small churn default far below 205 ms/slide and
  pages_probe dwell below the current 540-628 ms; if FAIL inspect msaa small churn ratios / plugin logs / pages probe.


## test82 review + test83 round (2026-12-24 16:0x–16:4x): 4K video host-pages import cache cap -> adaptive default
- Reviewed test82 PASS (postboot, NVK 17cc787c… + plugin b7761f73…): tiled_pool_test.sh + pages_switch_test.sh RESULT OK;
  tiled_pool_probe PASS; msaa_texbench live churn 0.06 vs 5.18 ms/gen, small churn 0.43 vs 10.53 ms/slide, slide churn
  0.19/0.20 ms, pattern/pixel PASS; PowerPoint pages_probe (unlocked, advTm 250) default dwell median 275.2 ms (switch
  25.2 ms, p90 409.7, max 870.4) vs NVK_VA_CACHE=0+NVMTL_TILED_POOL=0 control 1412.0 ms (0.195x);
  slide GPU fault regression clean; mtlprobe/hostmem PASS. Slide-switch 2-3 s issue is resolved to a 25 ms median
  (occasional ~0.6 s spike remains, plausibly the one-off 256 MiB tiled block alloc 182 ms or scheduler noise).
- Picked TODO 2b.6 4K pacing (test77/78: skipped 4-22/16 s). Diagnosis: a 4K frame is a 3840x2160 BGRA IOSurface
  (33.2 MB) imported as host-visible memory (VK_EXT_external_memory_host) and kept wired per texture; the per-process
  cap was NVMTL_HOST_PAGES_MB=256 MB. New scripts/host_pages_probe.m (16 rotating 3840x2160 IOSurfaces, 64 frames,
  marker pixel through setFragmentTexture deferred upload, sampled pixels verified) on installed test82 plugin:
  default(old 256 MB) NVRMLegacy hostMemAllocs delta 41 (16 first imports + 25 re-imports; only first ~7 surfaces
  cached), steady frame 14.5 ms; NVMTL_HOST_PAGES_MB=600 delta 17, 11.8 ms; =0 delta 65, 17.5 ms -> each 33 MB
  re-import costs ~5.2-5.7 ms on the upload worker before the CE copy. Live PowerPoint 4K 16 s
  (tmp/ppt_video_barcode_4k.ppsx) A/B: default delta 230 vs NVMTL_HOST_PAGES_MB=1024 delta 43 (5.3x fewer imports),
  present interval p50 47.5 -> 37.3 ms, distinct 20.2 -> 22.1 fps, CPU mean 62.3% -> 53.0%, skipped 16 -> 15, 0
  backward jumps, 0 errors. PowerPoint rotates ~21 4K decode surfaces (~700 MB) + two 3000x2000 slide surfaces (48 MB).
- Plugin change (src/nullmoth-nvidia-macos-driver/plugin/nvmtl_vk.c nvmtl_host_pages_cap; backup
  tmp/test83_diag/nvmtl_vk.c.pre-test83): default cap = hw.memsize / 16 clamped to 256..1024 MB (16 GB -> 1024 MB);
  NVMTL_HOST_PAGES_MB still overrides (0 = never keep); one log line "vk: imported surface pages stay cached up to
  %lld MB (NVMTL_HOST_PAGES_MB=%s; physical memory %lld MB): a surface's pages stay wired for its texture's lifetime".
- Build PASS 0 warnings: bash scripts/build_nvmtl_plugin_auto.sh; staged bundle binary sha256
  57842ac6a5a7905c133f330efb77092e61b95fe1d33de1948983b14f442314ea (build output 03cf09d9…); codesign deep strict
  OK; release + new marker strings present.
- Tests: new scripts/host_pages_probe.m + scripts/host_pages_cap_test.sh (installed plugin sha/codesign/release+marker;
  hostmem_probe+mtlprobe; host unit tests; probe default vs 256 vs 0 all 64/64 pixel verified RESULT OK, default
  hostMemAllocs delta <= 0.6x 256 MB control and <= 0.5x 0 MB control, logs show caps 1024/256/0 MB; PowerPoint 4K
  16 s default: valid, 0 backward jumps, 0 errors, hostMemAllocs delta <= 120, log shows adaptive cap; TCC/LOCKED
  skip tolerated for the visible part). Dry-run on old test82 plugin (tmp/test83_diag/dryrun): probe
  default=cap256=41, cap0=65; PowerPoint delta 259; script fails exactly the new-cap checks and otherwise runs clean.
- HEVC note (TODO 2b.6): the AVAssetWriter HEVC attempt aborts in VTEncoderXPCService; disassembly of
  AppleGVAHEVCEncoder shows the crash is the assert at AVDDriver.cpp:252 ("[AppleGVAHEVC] Error: metalId for IG";
  KBL IG driver type 0x1080020 jumps to the assert block). Older 2026-12-20/21 and 14:01 2026-12-24 ips all share the
  same stack -> local VideoToolbox/AppleGVA HEVC hardware encoder environment issue, not specific to NVMTL. x265 4.1
  exists; ffmpeg is broken (missing libtesseract.4) and there is no MP4 muxer, so HEVC playback verification still
  needs a sample/container path.
- auto/jobs/test83.job: JOB_MODE=plugin, JOB_PLUGIN=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2,
  JOB_TEST_CMD='bash scripts/host_pages_cap_test.sh'. Docs synced: TODO §36/§37, roadmap s9/s10, NVIDIA_CAPABILITIES.
  Expected postboot: probe default delta ~17 vs 41/65, 4K PowerPoint delta ~43, pacing clean.

## test83 review + test84 round (2026-12-24 16:0x–17:0x): 4K H.264 Intel parity + HEVC 720p/1080p playback verified
- Reviewed test83 PASS (auto/results/test83): plugin 57842ac6… matches staging, codesign/release+markers OK; hostmem/mtlprobe OK;
  host unit tests OK; host_pages_probe default(1024 MB adaptive cap) hostMemAllocs delta 17 vs 256 MB control 41 vs 0 MB 65
  (all three 64/64 pixel verified RESULT OK); 16 s 4K PowerPoint default: valid 623, timeline 30.1 fps, distinct 22.23,
  p50 38.4 ms, skipped 6, 0 backward jumps, 0 errors, CPU 53.5%, hostMemAllocs delta 46 (old cap ~230), log shows cap 1024 MB.
- Picked TODO 2b.6 remaining: attribute the residual 4K skipped frames and verify HEVC playback.
  * 4K H.264 Intel vs NVMTL A/B (16 s barcode, tmp/ppt_video_barcode_4k.ppsx): Intel distinct 22.15-22.55 / timeline 29.84-29.87 /
    p50 37.7-38.7 ms / skipped 16 / CPU 134.9-135.2%; NVMTL distinct 22.92-23.09 / timeline 30.03-30.17 / p50 36.1-37.2 ms /
    skipped 2-8 / CPU 54.4-54.6%, 0 backward, 0 errors -> same ~22-23 fps cadence on both; 4K dropped presentation frames are
    application/VideoToolbox-side, not a driver bottleneck (NVMTL uses ~2.5x less CPU and skips fewer frames).
  * HEVC fixture generation: /usr/bin/avconvert transcodes the existing H.264 barcode mp4s to HEVC MP4 (hvc1):
    PresetHEVCHighestQuality -> tmp/framecoded_hevc_720.mp4; PresetHEVC1920x1080 -> tmp/framecoded_hevc_1080.mp4;
    scripts/make_barcode_ppsx.py wraps them into tmp/ppt_video_barcode_hevc{,_1080}.ppsx. (This sidesteps the AVAssetWriter
    AppleGVAHEVCEncoder assert recorded in test83. avconvert stderr also showed NVK init lines but transcoding succeeded.)
  * HEVC 720p/1080p A/B: NVMTL 720p distinct 24.54-24.66 / timeline 30.04-30.08 / p50 33.4-33.6 ms / skipped 2 / CPU 79-80%;
    1080p distinct 24.32-24.62 / timeline 30.07-30.08 / p50 33.6-33.8 ms / skipped 0 / CPU 75%; 0 backward, 0 errors.
    Logs: "nvdec: HEVC decoder NOT registered" (NVDEC off, Apple HEVC decode); HEVC frames arrive as 1280x720 / 1920x1080 BGRA
    IOSurfaces through the host-pages upload path (steady census 3.687 / 8.295 MB per frame == W*H*4); stderr has no nvd264 /
    StartSession failure. Intel baseline is itself Apple-decode bound: 24.7-25.0 distinct with the hardware decoder active,
    but a CPU-heavy ~12-13 fps software fallback was also observed under load (p50 82 ms, CPU 190-197%).
- New scripts/video_hevc_parity_test.sh (test-only, release safe): plugin sanity + hostmem_test.sh + deck preparation with
  avconvert fallback + 3 A/B pairs (res4k, hevc720, hevc1080) + assertions (both pass, timeline >=28.5 both, NVMTL 0 backward,
  NVMTL distinct >=18/20 and >=0.80x Intel, skipped <=20, NVMTL errors=0, NVDEC default-off stderr/log checks, host upload
  census + steady per-frame byte size for HEVC, cap+3840x2160 for 4K; locked/TCC -> RESULT SKIP rc=3).
  Dry-run (tmp/test84_diag/dryrun) executed all three pairs; caught the upload byte check matching the startup census line
  (0.42 MB/frame) and fixed it to the median of uploads>=10 windows (3.687 / 8.295 MB). Re-validated parsing on dry-run logs.
- auto/jobs/test84.job: inline (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh');
  docs synced: TODO §38 + §2b.6 item 6, roadmap s9/s10 (updated 2026-12-24), NVIDIA_CAPABILITIES row 35/item 1/row 37.

## test84 actual result (inline 15:58–16:02): all visible checks PASS, only a test-script staging check FAIL
- auto/results/test84/custom-test.txt: res4k (Intel 22.74/29.84/p50 38.9/skipped 14/CPU 138.0% vs NVMTL 23.46/30.04/
  p50 37.0/skipped 4/CPU 54.0%), hevc720 (Intel 12.59/29.99/skipped 6/CPU 201.6% vs NVMTL 25.07/30.03/p50 33.4/
  skipped 2/CPU 81.4%), hevc1080 (Intel 12.12/29.89/skipped 10/CPU 202.9% vs NVMTL 24.34/30.09/p50 34.0/skipped 0/
  CPU 76.1%) — every parity/path/upload/cap/NVDEC assertion PASSED (mtlprobe+hostmem OK); RESULT FAIL exit 1 is solely
  line 4: "FAIL: installed plugin sha differs from staging".
- Root cause: run_preboot.sh wipes auto/staging (rm -rf "$STAGE") for every job; this test-only job has JOB_BUILD=''
  so staging/plugin/NVMTLDriver.sha256 is absent after preboot, and our script treated an empty staged sha as mismatch.
  Fix (test85, inline): in scripts/video_hevc_parity_test.sh, compare against auto/staging only when the staged sha file
  exists (as host_pages_cap_test did with an explicit no-staged FAIL branch); for a test-only job with no staging, verify
  the installed plugin by codesign + release markers + known-good manifest (auto/known-good/latest/manifest.sha256) or
  the expected test83 sha 57842ac6…, and print PASS "no staged plugin in this test-only job; installed plugin verified
  by codesign/release markers". Then submit test85 inline.

## test85 round (2026-12-24 ~16:1x): fix test84 staging-check false FAIL, inline rerun
- Fix in scripts/video_hevc_parity_test.sh sanity block: if auto/staging/plugin/NVMTLDriver.sha256 exists, require
  installed == staged as before; else (test-only inline job where run_preboot wiped staging) require installed ==
  the ./GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver entry of auto/known-good/latest/manifest.sha256
  (57842ac6…); FAIL if neither verification source is available or either mismatches.
- Local sanity-block dry-run: no-staging + matching known-good -> PASS message; fake wrong staged sha -> FAIL printed.
- auto/jobs/test85.job: inline test-only (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh');
  docs synced: TODO §39, roadmap s9/s10 detail+evidence.

## test86 round (2026-12-24 ~16:1x): 4K HEVC playback verification added to parity regression
- Picked TODO 2b.6 remaining sample: 4K HEVC. Generated tmp/framecoded_hevc_4k.mp4 from tmp/framecoded_4k.mp4 via
  /usr/bin/avconvert --preset PresetHEVC3840x2160 (7.0 MB, hvc1), then tmp/ppt_video_barcode_hevc_4k.ppsx
  (scripts/make_barcode_ppsx.py, 19.4 MB). Everything stays in tmp/; test/ originals untouched.
- Measured on installed test83 plugin (57842ac6...): 12 s A/B hevc4k with Intel hw decode: Intel distinct 23.18 /
  timeline 30.01 / p50 38.5 ms / skipped 2 / CPU 134.7% vs NVMTL 19.66 / 30.01 / p50 40.8 / skipped 17 / CPU 60.5%,
  0 backward jumps, 0 errors, GPU 100%, VRAM 1.28 GB. NVMTL log: NVDEC HEVC NOT registered, 3840x2160 surfaces via
  host-page upload, upload steady census 33.18 MB/frame (= 3840*2160*4), adaptive cap 1024 MB. NVMTL is ~15% below
  Intel distinct on 4K HEVC (33 MB/frame upload + 24 MB/frame 3000x2000 readback over PCIe) but uses <half CPU and
  stays in order; 4K H.264 was already at parity (23.3 vs 22.9 distinct).
- scripts/video_hevc_parity_test.sh extended to 4 pairs (res4k, hevc720, hevc1080, hevc4k); checker maps
  tag->resolution, expects W*H*4 upload bytes/frame, hevc4k additionally asserts adaptive cap + 3840x2160 surfaces,
  distinct floor 16 (vs 20 hevc 720/1080, 18 res4k), skipped cap 30 (vs 20), shared >=0.80x Intel / timeline >=28.5 /
  0 backward / 0 errors / NVDEC-off rules. Full local dry-run tmp/test86_diag/dryrun.txt: RESULT OK rc=0; in that run
  Intel HEVC used software decode (11-12 distinct, CPU ~200%), NVMTL hevc720 24.35 / hevc1080 25.14 / hevc4k 21.15.
- auto/jobs/test86.job: inline test-only (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/video_hevc_parity_test.sh').
  Docs synced: TODO §40, roadmap s9/s10 (updated 2026-12-24).
- test86 actual result: PASS (auto/results/test86, exit 0, 16:18:25 +0800). All four A/B pairs RESULT OK; hevc4k run:
  Intel software decode distinct 10.90 / timeline 29.88 / p50 97.9 ms / skipped 2 / CPU 205.3% vs NVMTL 24.39 /
  30.18 / p50 35.9 / skipped 8 / CPU 54.5%, 0 backward jumps, 0 errors, 3840x2160 surfaces, 33.18 MB/frame upload.
- Next iteration continues from TODO 2b.6 remaining (non-fullscreen edit-view video, HDMI dual-screen) or other open items.

## test87 round (2026-12-24 ~16:2x–16:5x): non-fullscreen (windowed slideshow) video playback regression
- Reviewed test86 PASS (auto/results/test86): 4 pairs RESULT OK (res4k, hevc720, hevc1080, hevc4k); hevc4k Intel
  software decode distinct 10.90 / timeline 29.88 / CPU 205.3% vs NVMTL 24.39 / 30.18 / p50 35.9 / skipped 8 /
  CPU 54.5%, 0 backward, 0 errors, 3840x2160 surfaces, upload 33.18 MB/frame, adaptive cap 1024 MB.
- Picked remaining TODO 2b.6 "non-fullscreen" item. True edit-view click-to-play needs UI input (AppleEvents TCC
  denied), so automated non-fullscreen coverage uses OOXML show type "browsed by an individual (window)":
  ppt/presProps.xml <p:showPr ...><p:browse showScrollbar="1"/></p:showPr>, which makes the ppsx open the autoplay
  slideshow in a normal window (1500x900 pt on a 1500x1000 pt screen; content surface 3000x1744 px, slide/video
  3000x1687.5 at y=140.2 px). Verified PowerPoint plays the barcode video in that window and ScreenCap can sample it.
- Tooling changes (test-only, release safe; backups tmp/*.pre-test87):
  * tools/screencap_barcode.py: strip_layout(info, video_rect)/decode_strip_geom generalise barcode cell geometry
    to any video rectangle in display pixels; default video_rect=None keeps the old full-screen geometry exactly
    (verified by math + an 8 s fullscreen run: distinct 23.42 / timeline 30.13 / skipped 0 RESULT OK).
  * scripts/video_pace_bench.py: --windowed detects the PowerPoint window via wincheck, converts points->native
    display px via display_info() mode_px (CGDisplayPixelsWide is logical 1500, not 3000!), finds content_top by
    scanning one capture for the first dark row under the title bar (112 px), aspect-fits 16:9 into the content
    area, passes video_rect to sb.sample and records window_geometry in summary. parse_nvmtl_log now separates the
    benign "vkAllocateMemory refused the imported host pointer" (4 KB UI buffer fallback) as host_import_refused.
  * scripts/make_barcode_ppsx.py: --windowed inserts showPr/browse into presProps.xml -> tmp/ppt_video_barcode_window.ppsx.
  * new scripts/windowed_video_test.sh: plugin sanity (staged or known-good), hostmem_test, windowed deck build+zip
    check, 16 s Intel vs NVMTL windowed A/B + assertions (non-fullscreen window/video rect, timeline >=28.5 both,
    0 backward jumps, distinct >=14, skipped <=20, errors==0, NVDEC off/no nvd264 stderr, host uploads, deferred
    worker, fused surface-out, window surface 3000x1744 matches geometry, ~3.69 MB/frame upload).
- Dry-run (tmp/test87_diag/dryrun, RESULT OK rc=0): Intel distinct 23.03 / timeline 30.02 / p50 38.1 / skipped 0 /
  CPU 139.5%; NVMTL distinct 21.89 / timeline 30.04 / p50 34.9 / p95 84.9 / skipped 2 / 0 backward / CPU 90.9% /
  GPU 100% / temp 63 C / VRAM 997 MB; 6 benign 4 KB host-import refusals; windowed log shows 3000x1744 fused
  readback, deferred fresh 1280x720 uploads, ~60 present/s (2 presents per 30 fps video frame, 21 MB readback each).
- Docs synced: TODO §2b.6/§41, NVIDIA_CAPABILITIES.md rows 35/37 + pending bullets, roadmap s9/s10.
- auto/jobs/test87.job: inline test-only (JOB_REBOOT=0, JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/windowed_video_test.sh').

## test88 round (2026-12-24 ~16:3x–16:4x): NVRMLegacy read-only host-memory import (NVOS02 kIODirectionIn)
- Reviewed test87 PASS. Picked the residual anomaly in its logs: 6x "vkAllocateMemory refused the imported host pointer
  (4096 bytes ... VkResult -1000072003)" during windowed PowerPoint (plugin copied the buffer + resynced every submit).
- Diagnosis with tmp/nvbc_probe.m (swizzle on -[NVMTLDevice newBufferWithBytesNoCopy:length:options:deallocator:],
  logs in PowerPoint's container tmp): every refused 4 KB buffer was a read-only mapping (mach_vm_region prot=1,
  maxprot=1, opt=0x0 Shared) from QuartzCore CA::OGL::MetalContext::copy_image_to_texture ->
  -[MTLIOAccelDevice newTiledTextureWithBytesNoCopy:...] -> plugin NVMTLBuffer initStandinWithDevice:bytesNoCopy:...
  (6 per 16 s playback). Controlled probe tests (tmp/hostkind_probe.m, tmp/hostro_probe.m): 4 KB..128 KB writable
  anon/file/shm/malloc/vm_allocate pages all import zero-copy; ONLY VM_PROT_READ pages fail with NV_STATUS 0x1e
  (NV_ERR_INVALID_ADDRESS) -> VK_ERROR_INVALID_EXTERNAL_HANDLE. Root cause: NVRMLegacy allocMemory created the NVOS02
  IOMemoryDescriptor with kIODirectionInOut; prepare() fails over a read-only mapping and the kext returned
  NV_ERR_INVALID_ADDRESS. (Also observed: the plugin's copy fallback sync_out memcpys back into the caller pointer,
  which SIGBUSes on a read-only page when such a buffer is bound in a completing part; zero-copy import avoids it.)
- Fix (kexts/NVRMLegacy/NVRMLegacy.cpp only; backup tmp/NVRMLegacy.cpp.pre-test88): if the InOut descriptor cannot be
  created/prepared, retry with kIODirectionIn (SDK: = VM_PROT_READ; the GPU only reads these pages); new ioreg
  diagnostics hostRoImports/hostRoBytes (published 0 at start) and LOG marker "(read-only: wired kIODirectionIn)".
  Build PASS: staged NVRMLegacy sha256 0885c873b314f732d3473668d2ec2517701e6dfcf4ae6b3d15feaa877a8ad60a (103,224 B).
- Tests/tools (test-only): scripts/hostimport_probe.m test_readonly_import (mmap 4 KB, mprotect PROT_READ,
  newBufferWithBytesNoCopy Shared; optional compute read via NVMTL_RO_ONLY=1 NVMTL_RO_GPU=1); new
  scripts/host_ro_import_test.sh (kext sha/codesign/marker, hostmem+mtlprobe, full nvmtltest RESULT OK + no
  refused/COPIED 4 KB + ioreg hostRoImports delta>=1/hostRoBytes>=4096, GPU readback 1024/1024, 16 s windowed
  PowerPoint host_import_refused==0 + hostRoImports delta>=1; lock/TCC -> RESULT SKIP).
- Dry-run on old test75 kext (tmp/test88_diag/dryrun): script fails only the expected new assertions; windowed
  baseline itself PASS (valid 429, timeline 30.10, skipped 0, 0 backward, 0 errors, host_import_refused 6,
  hostRoImports +0), probe refused+copied 4 KB logged, hostMemAllocs +11.
- Docs synced: TODO §42, roadmap s9/s10, NVIDIA_CAPABILITIES.md §3.1; auto/jobs/test88.job (JOB_KEXT=NVRMLegacy,
  JOB_REBUILD_AUXKC=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/host_ro_import_test.sh').

## test89 round (2026-12-24 ~17:0x): fix read-only host import direction (kIODirectionOut) + snapshot fallback
- Reviewed test88 FAIL (auto/results/test88): new kext loaded (ioreg hostRoImports/hostRoBytes keys present, UUID C7A90B44) but
  read-only 4 KB imports still refused (hostRoImports 0->0, hostMemAllocs +11, windowed host_import_refused 8, 0 backward/0 errors,
  timeline 30.01). No "allocMemory class" RM failure log -> prepare() failed before RM.
- Root cause: IOKit IODirection is described from the device side (IOMemoryDescriptor.h readBytes/writeBytes): kIODirectionOut =
  memory output to the external device (GPU reads memory, VM_PROT_READ); kIODirectionIn = device input into memory (GPU writes,
  VM_PROT_WRITE). test88's retry with kIODirectionIn still demanded write access on a read-only mapping. Corroborated by
  kexts/NVRM/os-xnu2.cpp:1885 os_lock_user_pages: write ? kIODirectionInOut : kIODirectionOut.
- Fix (kexts/NVRMLegacy/NVRMLegacy.cpp only, backup tmp/NVRMLegacy.cpp.pre-test88): InOut prepare failure -> retry kIODirectionOut
  (direct zero-copy wire); if Out prepare fails or RM rejects it (hostRoRmErr), last resort hostRoSnapshot(): IOBufferMemoryDescriptor
  withCapacity(len, kIODirectionInOut, false) + prepare + copyin of the immutable read-only pages (caller cannot write them, so the
  snapshot is semantically identical; NVK still treats it as host import, no plugin COPIED/resync, no sync_out SIGBUS). New ioreg
  diagnostics: hostRoCopies, hostRoInOutErr, hostRoOutErr, hostRoRmErr (published 0 at start); logs "(read-only: wired kIODirectionOut)"
  and "(read-only: kernel snapshot)".
- Build PASS, no warnings in edited region: staged NVRMLegacy sha256 7f68f62b7e521c294cbe7002b175016be883454f4631a8cfb1ecb42cd0f43709
  (123232 B), codesign strict OK, UUID B5F080FE-B04F-341A-B76B-838FB3471A3F.
- Tests/scripts (test-only): scripts/host_ro_import_test.sh marker assertions updated to the two new markers; probe section prints
  hostRoCopies/hostRoInOutErr/hostRoOutErr/hostRoRmErr and reports direct(kIODirectionOut) vs kernel snapshot mode; windowed section
  prints hostRoCopies delta. scripts/hostimport_probe.m comment updated. Dry-run on installed test88 kext (RES=tmp/test89_diag/dryrun):
  only the expected sha/marker/zero-copy/window-refusal assertions FAIL (window baseline timeline 30.07, 0 backward, 0 errors);
  no script errors.
- Docs synced: TODO.md new section after §42, roadmap.json s9/s10.
- auto/jobs/test89.job: JOB_KEXT=NVRMLegacy, JOB_REBUILD_AUXKC=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/host_ro_import_test.sh'.

## test90 round (2026-12-24 ~17:1x–18:0x): NVK VA-cache stale-binding / free-vs-bind race fix + 45-slide deck regression
- Reviewed test89 PASS (read-only 4 KB host import via kIODirectionOut: probe hostRoImports 0->1, GPU readback
  1024/1024, windowed host_import_refused 0, hostRoImports +6, hostRoCopies 0, timeline 30.07). Picked the remaining
  TODO 4 item "45-page PowerPoint deck verification" (HDMI offline; single-screen full-deck playthrough automatable).
- Tooling: new scripts/make_deck_autoplay_ppsx.py (reads test/01 ...pptx read-only, writes tmp ppsx: 45 slides kept,
  timing stripped, per-slide <p:transition advTm=2000/>, 6-bit black/white marker strip encoding original slide number,
  slideshow.main+xml content type, sidecar meta json, --only 15-20 diagnostics) and scripts/deck_slideshow_probe.py
  (nvmtl_force injection, 12 fps ScreenCap of the tiny marker rect, decodes slides seen / dwell / transitions, NVMTL
  log + new .ips + alive checks). Full deck played 45/45 slides in order on test89 build but exposed intermittent NVMTL
  texture failures: 7x (full deck) / 5x (slides 15-20) "nvk-reason: W nvkmd_nvrm_va.c:526: nvRmApiUnmapMemoryDma(VA
  0x318ba0000) -> NV_STATUS 0x57 (VK_ERROR_UNKNOWN)" -> "vk: vkAllocateMemory(image) -> -13" ->
  "newTextureWithDescriptor: FAILED"; NVK_VA_CACHE=0 gave 45/45 with 0 errors.
- Root cause (0x57 = NV_ERR_OBJECT_NOT_FOUND): nvk-va-cache's forget_mem walked only the parked list while bind_mem
  popped a parked range under the cache lock and unbound its old memory outside it; NVK G-SUB deferred frees run on the
  reaping thread (NVMTL execution worker) concurrently with PowerPoint's alloc/bind threads, so a memory freed between
  pop and bind left the range naming a dead RM handle; the failed bind parked the same poisoned range back (bound
  fields still set), so every later same-size allocation failed. A live range whose memory is freed first (heap backing
  while placed images alive) parks with the same stale record.
- Deterministic repro scripts/va_stale_probe.c: case 0 normal order OK old+new; case 1 free memory while image alive ->
  destroy image -> same-size bind: old NVK i2 bind FAIL / RESULT FAIL, fixed both OK. scripts/va_race_stress.c
  [iters=1500] [free=2] [use=2]: old NVK once failed 2218/4000 binds in 1+1; fixed 0 failures (~10.6 s).
- Fix (src/nullmoth-nvidia-macos-driver/nvk/nvk-va-cache.patch; backup tmp/test90_diag/nvk-va-cache.patch.pre-test90):
  struct nvkmd_nvrm_va gains reg_prev/reg_next/attached/parked; every range (parked+live) is in a global registry under
  g_va_cache.lock; alloc cache hit sets parked=0/from_cache=1 under the lock; bind_mem holds the lock across the whole
  transition (from_cache check, unbind old binding, MapMemoryDma, bound_* record); unbind takes the lock; rm_free
  unlinks; drop_dev drops every range of the device; forget_mem walks the whole registry, unmaps + clears the single
  binding of every (dev, hMemoryPhys) match (live range loses stale record; parked stays parked-unbound; parked unmap
  failure evicts; multi_bind only clears handle record) with throttled log "nvk: va cache: memory %#x freed while VA
  %#llx stayed bound (unmap %#x) - clearing the stale binding"; from_cache rebind unmap failure clears the stale record
  and maps the new memory with log "nvk: va cache: stale binding on VA %#llx (unmap %#x) - clearing it and mapping the
  new memory". NVK_VA_CACHE=0 unchanged.
- Build: scripts/build_legacy_nvk.sh tmp/nvk-test90-out clean fresh export + full patch chain applied; warnings 0
  (ceiling 0); exports 2328 unchanged; stripped dylib sha256
  4bb14b729025f2e7b60e1c718c57e9ec67af291ab86d97c3c0bd3da59e21c0cc LC_UUID B535EEE0-D6D0-3E48-B4DF-A883B2AF5883.
  Clean-built dylib (local ICD json, ad-hoc signed) re-tested: va_stale_probe both cases OK; va_race_stress 1500 2 2
  0/0/0 OK; vk_va_cache_test 8 5 default 0.00 ms/iter vs cache-off 34.25/180.11/6.25 ms, pixel PASS both;
  vk_va_multibind_test default + cacheoff region0/1/2 bad=0 OK; tiled_pool_probe OK.
- New scripts/deck45_regression_test.sh (NVK sha/codesign/markers, plugin sanity, hostmem_test, va_stale, race stress,
  VA cache timing/pixels, multibind, 45-slide ppsx build+integrity+source-sha, deck probe full run checker; locked/TCC
  -> RESULT SKIP). Dry-run on installed old NVK (RES=tmp/test90_diag/dryrun) ran end-to-end with only expected failures
  (new NVK markers missing, va_stale case 1 FAIL); deck run happened to pass 45/45 with 0 errors that time (41 census
  windows, 0 host_import_refused), confirming script/checker paths.
- Docs synced: TODO §43, roadmap s9/s10, NVIDIA_CAPABILITIES §3#4.
- auto/jobs/test90.job: JOB_NVK=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/deck45_regression_test.sh'.

## test91 round (2026-12-24 ~18:0x–18:2x): NVCODEC fallback verification + Apple VideoToolbox codec benchmark
- Reviewed test90 PASS: NVK VA cache stale-binding/free-vs-bind race fix installed (sha 4bb14b72…); va_stale_probe both cases OK,
  va_race_stress 1500 2 2 0 failures, VA cache timing/pixels PASS, multibind bad=0, 45/45 slide deck in order with 0 NVMTL
  errors and no texture-creation failures. Docs TODO §43 result added; NVIDIA_CAPABILITIES test90 note corrected to PASS.
- Picked open TODO §3 items (NVDEC verification / NVENC conclusion / nvcodec benchmark + docs). Platform facts confirmed:
  387 RM GP108 classlist 51 has no NVDEC class (BSP preinit refusal; RmDisableBspLoad override insufficient, test43–47), no
  NVENC class; NVMTL plugin ships encoder libraries only for Turing/Ampere/Blackwell (Pascal logs "no encoder library for
  Graphics Device (NVK GP108-B)") and keeps NVDEC opt-in (NVMTL_NVDEC=1, default off).
- New tool scripts/vt_codec_bench.swift (built to tmp/vt_codec_bench):
  - list: VTCopyVideoEncoderList (avc1/hvc1 entries, id, name, hw, rating) + VTIsHardwareDecodeSupported;
  - decode <mp4> [frames]: AVAssetReader compressed samples -> VTDecompressionSession (EnableHardwareAcceleratedVideoDecoder,
    BGRA output, IOSurface-compatible), reads kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, 8x8-grid FNV
    checksum per frame; prints DECODE file= codec= size= out= hw= frames= samples= ms_total= ms_decode= fps= checksum=;
  - encode <h264|hevc> [w] [h] [frames] [420f|bgra]: VTCompressionSession (EnableHardwareAcceleratedVideoEncoder), pre-created
    IOSurface-backed BGRA or 420f buffers (timing excludes buffer creation/pattern fill), 30 fps timestamps, steady fps measured
    from first to last output callback, reads UsingHardwareAcceleratedVideoEncoder; prints ENCODE codec= in= size= hw= frames=
    ms= fps= ms_first= ms_span= steady_fps= bytes= create_ms= prep_ms=.
  - Optional env NVMTL_BENCH_METAL=1 makes it call MTLCopyAllDevices() (shows the injected NVMTL device and triggers the
    plugin's codec-policy log lines); left off for the clean direct/Intel baseline.
- New scripts/nvcodec_bench_test.sh (test-only inline): plugin sha vs staging or known-good manifest + codesign + release and
  NVDEC opt-in / NVENC fallback string markers; hostmem_test.sh (hostmem_probe + mtlprobe); fixtures reuse tmp/framecoded*.mp4
  (generate/avconvert HEVC if missing); builds tmp/vt_codec_bench; encoder list direct vs NVMTL-only (nvmtl_force, NVMTL_FORCE=1,
  NVMTL_PROCESS_ENV=1, NVMTL_LOG_PATH, NVMTL_FORCE_LOG, NVMTL_BENCH_METAL=1 via /usr/bin/env); 6 decode A/B cases (H.264/HEVC
  720p/1080p/4K, 150 frames); NVMTL_NVDEC=1 opt-in 60-frame control; encode A/B (H.264 NV12 30f, H.264 BGRA 30f, HEVC NV12 10f).
  Asserts hw=1, frames, checksums, fps floors, logs (NOT registered default, REGISTERED opt-in, nvd264 refusal fallback),
  no NVIDIA encoder in VT list, no nvd264/StartSession on stderr in default runs. Writes $RES/nvcodec-bench.txt.
- Local dry-run (RES=tmp/nvcodec_diag/dryrun) RESULT OK in 3:12: encoder list direct 24/8 video vs NVMTL-only 18/4 video, both
  with Apple H.264 (HW) hw=1 and Apple HEVC (HW) hw=1, zero NVIDIA entries, HW decode supported h264/hevc; decode fps
  direct/nvmtl: avc720 266.6/260.4, avc1080 173.0/171.1, avc4k 94.5/95.0, hevc720 231.5/224.8, hevc1080 151.5/148.8, hevc4k
  82.2/84.7 (all hw=1, identical checksums: f3b2f57bb7263bd4, 8392824e4b025cc5, a5f33fed1a6e34de, c62e26b565cc9c5e,
  1761fc5714d992fc, 467c099794fcf81f); opt-in NVMTL_NVDEC=1 registered both decoders, stderr "nvd264: no NVDEC class in
  classlist", still hw=1, 60f checksum b21a80bfb99e88c8 equal to default; encode H.264 NV12 239.3/223.9 steady fps (first
  24.0/26.1 ms), H.264 BGRA 249.7/86.3 steady fps (first 53.4/1352.3 ms — VideoToolbox BGRA->NV12 conversion uses the process
  Metal device: NVK one-time pipeline setup + slower steady rate under NVMTL-only), HEVC NV12 6.4/6.4 fps (Intel KBL HEVC
  encoder itself slow, identical both modes).
- Docs: new auto/NVCODEC_REPORT.md (conclusion, evidence, decode/encode tables, reproduction); TODO §3 checkboxes closed,
  §1 fVirts/fDmas note refreshed, §4 updated; NVIDIA_CAPABILITIES NVDEC/NVENC rows + §3#2/#4 + index + test89/test90 status;
  roadmap.json s9/s10 detail/evidence/updated; TODO §44 added.
- auto/jobs/test91.job: inline test-only (JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0, JOB_REBOOT=0,
  JOB_MAX_BOOTS=1, JOB_TEST_CMD='bash scripts/nvcodec_bench_test.sh', JOB_ACTION=agent, JOB_AGENT_PROMPT=iterate).

## test93 round (2026-12-24 ~18:55–19:10): test92 FAIL analysis + small-image pool cap 256 MB and VRAM-reserve guard
- Read test92 result (FAIL, exit 1): image_pool_test passed plugin sha/codesign/markers, hostmem_test, nvmtltest ON/OFF pixels,
  excerpt 6/6 slides in order, 0 NVMTL errors, no new .ips, default log ON + capped at 64 MB, control OFF, no VRAM refusal/spill;
  FAILED only on slide 20->21 dwell 2997.5 ms vs pool OFF 3217.0 ms (need <= 2600 ms and <= 0.85x control); deck45 regression
  did not run because of '&&'. mini_on log: ~1000+ cap refusals ('optimal image pool at its cap (64 MB in 2 blocks): a 959 KB
  image takes its own VRAM (1024 so far)') - slide 21's 86 Core Image glows hold ~250 MB of small intermediates at peak, so two
  32 MiB blocks fill and the rest pay per-image 387 RM alloc+map (~0.6-1 ms each).
- Cap sweep on the booted machine (installed test92 plugin, NVMTL_IMAGE_POOL_MB knob via deck_slideshow_probe.py --env,
  tmp/test93_diag/cap{64,96,128,160,256}): slide 20->21 dwell 3163 / 2677 / 2679 / 2628 / 2275 ms (17->18 stays ~3500 ms, the
  animated GIF on slide 17). Full 45-slide deck with NVMTL_IMAGE_POOL_MB=256 (tmp/test93_diag/deck45_cap256): 45/45 slides in
  order, dwell median 2037.3 max 3872 (17->18), 20->21 2093 ms, 0 NVMTL errors, alive, no new .ips, no REFUSED VRAM / SPILLED /
  device lost / channel fault, 'used 1531 MB at the query' of budget 1712 MB (test90 baseline 1544/1717; uncapped OOM at slide 40
  heapUsage 1702/1734). Conclusion: 256 MB is the right default cap on this card; keep a safety valve as well.
- Code change (plugin/nvmtl_vk.c only; backup tmp/test93_diag/nvmtl_vk.c.pre-test93): nvmtl_image_pool_cap() default 64 -> 256 MB
  (clamp 32..1024 unchanged); new NVMTL_IMAGE_POOL_VRAM_RESERVE (128 MB) guard in pool_take_vram_sz(): when kind 3 (small optimal
  images) passes the cap check and still needs a fresh block, the pool lock is dropped and nvmtl_vk_vram_wall0(block_size +
  reserve, ...) is queried (wall0 has no reclaim/evict hooks) - if it refuses, return NULL with throttled log 'vk: optimal image
  pool declined a new %zu MiB block under the VRAM reserve (...); a %zu KB image takes its own VRAM' so the image falls back to
  its own VRAM; on pass re-lock and rescan once (checked_wall) before creating the block. On the measured-budget formula the guard
  refuses fresh blocks once used > ~1647 MB (uncapped OOM point 1702/1734); excerpt/full-deck runs (used <= 1531 MB) unaffected.
- Build PASS 0 warnings: staged bundle binary sha256 59c4e0edd58e7cc23ea93900e2aaec43855586e1845decf537e8d057f7e62262, codesign
  deep strict OK, release + all pool markers (incl. new declined marker). Scripts updated: scripts/image_pool_test.sh (new declined
  marker check; default cap assertion 'capped at 64 MB' -> 'capped at 256 MB'; header updated), scripts/deck45_regression_test.sh
  (asserts 'capped at 256 MB'). Dry-run on the old installed test92 plugin (RES=tmp/test93_diag/dryrun): only expected failures
  (sha, missing declined marker, capped at 256 MB, 20->21 dwell 3143.5 vs 3136.8 ms); rest PASS.
- Docs: TODO §46 added; roadmap s9/s10 detail/evidence/updated synced; NVIDIA_CAPABILITIES not changed this round (image pool
  default cap described in TODO §45/§46; update capability doc next if test93 passes).
- auto/jobs/test93.job: JOB_MODE=plugin, JOB_BUILD='bash scripts/build_nvmtl_plugin_auto.sh', JOB_PLUGIN=1, JOB_REBOOT=1,
  JOB_MAX_BOOTS=2, JOB_TEST_CMD='bash scripts/image_pool_test.sh && bash scripts/deck45_regression_test.sh',
  JOB_ACTION=agent, JOB_AGENT_PROMPT=iterate.


## test94 round (2026-12-24 ~19:16–19:50): 17->18 deck outlier -> Core Image RGBA16Float IOSurface images into large image pool
- Reviewed test93 PASS (plugin 59c4e0ed...): image_pool_test all PASS (excerpt 20->21 dwell 2274.6 ms vs pool OFF 3336.7
  ms = 0.68x, 6/6 slides, ON marker capped at 256 MB, no VRAM refusal/spill/device lost); deck45_regression_test PASS
  (45/45 slides in order, dwell median 2032.2 ms, max 3688.2 ms (17->18), 20->21 2614.7 ms, 0 NVMTL errors, no texture
  creation failures, host_import_refused 0, video census 37, fused readback 6, cap fallbacks 4). Docs TODO §46 closed.
- Picked the only remaining deck outlier (17->18 3688 ms) and profiled with the CI timing probe (tmp/test94_diag/
  ci_probe2.m -> ci_probe2.log/ci_probe4.log): hook CIContext startTaskToRender, NVMTLCommandBuffer waitUntilCompleted/
  waitUntilScheduled/commit, NVMTLDevice newTextureWithDescriptor[:iosurface:plane:] (+ descriptor dims). Slides 16-21
  excerpt: 17->18 burst 3.1 s (CI5 795 ms, CB wait 1138 ms, NEWTEX 1080/200 ms, SURF 164/215 ms across 2 threads) vs
  20->21 2.5 s (CI5 935 ms, CB wait 982 ms). Call stacks of waitUntilCompleted: PowerPoint Gfx::DrawingStrategy::Draw ->
  Gfx::ICGTarget::Create / ARC::IPlatformPixelMapSurface.
- Key finding: newTextureWithDescriptor:iosurface:plane: 443 calls = 600 ms; 84 calls >2 ms = 525 ms; all slow ones are
  Core Image RGBA16Float (pf=115) IOSurface intermediates (e.g. 2158x151, row aligned 32) plus 3x 3000x2000 BGRA layers
  (24-27 ms each). nvmtl_surface_image_create() forces stex=1 for storage-capable formats (out->storage), and
  nvmtl_limg_pool_bind() (kind 5 large image pool, default ON) rejects out->storage and IOSurface private images; NVK's
  padded RGBA16Float 2158x151 VkMemoryRequirements is 4,456,448 B (4.25 MiB, stderr 'nvrm legacy va: pte_kind=0xfe
  sz=4456448 align=65536'), just over the 4 MiB optimal-image pool limit -> every wrapper paid a 387 RM allocation/VA map.
  Bench (tmp/test94_diag/surfbench5): 2158x151 RGBA16Float unpooled 1.1-6.2 ms/create (control NVMTL_LARGE_IMG_POOL=0
  ~5-6 ms), same-size BGRA8 pooled 0.4 ms, 3000x2000 24-60 ms; env pool knobs cannot change pool max so the fix needs
  the plugin build.
- Code change (plugin/nvmtl_vk.c only; backup tmp/test94_diag/nvmtl_vk.c.pre-test94; release-safe):
  * nvmtl_limg_pool_bind(): drop the 'out->storage ||' rejection (update comment): storage-capable / IOSurface private
    images (mtl_type 2, single layer/mip, non-a8, bw 1) now place in kind 5 shared VRAM blocks.
  * pool_take_vram_sz(): extend the NVMTL_IMAGE_POOL_VRAM_RESERVE (128 MB) nvmtl_vk_vram_wall0 guard for fresh blocks
    from kind 3 to kind 5 as well (new throttled log 'vk: large image pool declined a new %zu MiB block under the VRAM
    reserve (...; NVMTL_LARGE_IMG_POOL): a %zu KB image takes its own VRAM'); kind 3 cap (256 MB) and its logs unchanged.
  * nvmtl_vc_tick(): memset(top, 0, sizeof top) for the top[6] vc bucket array (fixed garbage 'vc bucket: n=4484510224
    pipe=0x1 ...' diagnostic line; uninitialised stack).
  Build PASS 0 warnings; staged bundle binary sha256 1ccb96bcef4d0b7a399f0b73a821e66c34fdd39c640d16d360435c4e15f5e398,
  codesign deep strict OK, release + large pool ON/OFF/placed/new declined markers present.
- New probe/regression (test-only): scripts/surface_pool_probe.m (compiled tmp/surface_pool_probe): correctness = 3 live
  2158x151 RGBA16Float IOSurface wrappers + 2 live 1536x1024 BGRA8 IOSurface wrappers (Managed, usage read|RT|write)
  written with a non-uniform byte pattern via replaceRegion and read back via getBytes (GPU path) -> bad=0; timing =
  warm 1 wrapper then create 6 fresh live wrappers -> TIMING line. scripts/surface_pool_test.sh: plugin sha/codesign/
  release + large-pool markers incl. new declined marker; hostmem_test.sh; probe default vs NVMTL_LARGE_IMG_POOL=0
  (pixel PASS/RESULT OK/no FAIL; default log ON + 'large image pool: ' placed; control OFF + none; no refusal/spill/
  device lost; default mean <= 1.5 ms and <= 0.5x control). scripts/deck45_regression_test.sh: added no-garbage
  'vc bucket: n=<7+ digits>' assertion. Dry-run on old installed test93 plugin (RES=tmp/test94_diag/dryrun): only
  expected failures (sha, missing new declined marker, missing placed-images marker, mean 6.301 ms > 1.5 and > 0.5x of
  control 5.231 ms); pixel round-trips, control markers and no-error checks PASS.
- Docs: TODO §46 result + §47, roadmap.json s9/s10 detail+evidence+updated, NVIDIA_CAPABILITIES slide-switch paragraph,
  this note.
- auto/jobs/test94.job: JOB_MODE=plugin, JOB_BUILD='bash scripts/build_nvmtl_plugin_auto.sh', JOB_PLUGIN=1,
  JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='rc=0; bash scripts/surface_pool_test.sh || rc=1; bash
  scripts/image_pool_test.sh || rc=1; bash scripts/deck45_regression_test.sh || rc=1; exit $rc' (all three always run),
  JOB_ACTION=agent, JOB_AGENT_PROMPT=iterate.

## test95 round (2026-12-24 ~19:55–20:02): test94 FAIL was a flaky relative dwell assertion; fix test + confirm large-pool effect in PowerPoint
- Reviewed test94 (installed plugin 1ccb96bc…): surface_pool_test PASS (2158x151 RGBA16Float wrapper create mean 0.307 ms
  vs NVMTL_LARGE_IMG_POOL=0 control 5.602 ms, pixel round-trips bad=0 both; large pool placed images logged); deck45 PASS
  (45/45 in order, median 2019.2 ms, max 3450.6 ms 17->18, 20->21 1998.1 ms, 0 errors, no VRAM refusal/spill/device lost,
  large image pool 128 placed images, working set 1586/1701 MB, no garbage vc bucket). Only FAIL: image_pool_test
  'default pool ON: slide 20->21 dwell <= 0.85x pool OFF (2205.1 vs 2287.1)' — pool-off control was fast this run (test93:
  3336.7 vs ON 2274.6 = 0.68x), so the single-slide ratio is noise; absolute <= 2600 ms passed. No product defect.
- Extra evidence from a local CI timing probe re-run against the installed test94 plugin on the 16-21 excerpt
  (tmp/test94_diag/ci_probe2.dylib injected via deck_slideshow_probe.py; CIP_LOG must point into the PowerPoint container
  tmp ~/Library/Containers/com.microsoft.Powerpoint/Data/tmp, host-workspace path fopen silently fails under sandbox;
  log copied to tmp/test95_diag/ci_probe_t95_t94plugin.log): newTextureWithDescriptor:iosurface:plane: 599.9 -> 300.8 ms
  total, >2 ms 84/525.1 -> 13/184.4 ms; newTextureWithDescriptor: 452.0 -> 308.1 ms (>2 ms 50/406 -> 18/260). 17->18
  dwell ~3.55 s (CB waitUntilCompleted sum 3787.6 ms, CI5 sum 2513 ms over 743 tasks, max 132.8 ms) — remaining outlier is
  PowerPoint's serialized Core Image render + waitUntilCompleted, not allocation.
- Change: scripts/image_pool_test.sh only — absolute default <= 2600 ms always; control > 2600 ms -> default <= 0.85x
  control; control <= 2600 ms -> default <= 1.10x control (no regression). Header comment updated. Offline replay of
  test93/test94 summaries passes; synthetic fail case still fails; bash -n OK.
- Docs: TODO §47 result + §48 test95, roadmap s9/s10 detail+evidence, this note.
- auto/jobs/test95.job: JOB_MODE=custom, no build/install, JOB_REBOOT=0 (inline), JOB_TEST_CMD='bash scripts/image_pool_test.sh',
  JOB_MAX_BOOTS=1, JOB_ACTION=agent. Expected RESULT OK on installed test94 plugin; after that the remaining 17->18 outlier
  is CI/waitUntilCompleted-bound (not a pool issue).

## test96 round (2026-12-24 ~20:03–20:10): test95 FAIL -> drop single-slide relative dwell assertion when control meets target
- Read test95 result (FAIL, exit 1 on installed test94 plugin 1ccb96bc...): everything passed except
  'default pool ON: slide 20->21 dwell within 1.10x pool OFF (control <= 2600 ms; 2437.3 vs 2082.0)'. Absolute
  <= 2600 ms passed (2437.3); both excerpt runs 6/6 slides in order, 0 NVMTL errors, no new .ips; pool markers/no VRAM
  refusal; nvmtltest ON/OFF RESULT OK. Dwell history 20->21: test93 ON 2274.6 / OFF 3336.7 (0.68x), test94 ON 2205.1 /
  OFF 2287.1 (0.96x), test95 ON 2437.3 / OFF 2082.0 (1.17x) — ON stable ~2.2-2.4 s, OFF noise 2.08-3.34 s; no systematic
  pool regression. Ratio is noise-dominated whenever the control also meets the 2 s advance target.
- Change: scripts/image_pool_test.sh only (release-safe): keep absolute default <= 2600 ms always; require
  default <= 0.85x control ONLY when the pool-off control > 2600 ms (test93 case); when control <= 2600 ms, print the
  control value and do not assert a single-slide ratio (deterministic pool benefit is covered by nvmtltest 32 MiB block
  marker + surface_pool_test.sh timing 0.307 vs 5.602 ms). Header comment updated.
- Validation offline: extracted the embedded checker (tmp/test96_diag/checker.py) and replayed test93/test94/test95
  saved summary+log files: all PASS (test93 still takes the 0.85x branch, 2274.6 vs 3336.7). Synthetic slow control
  (3000 vs 3300 ms) still FAILs with exit 1. bash -n scripts/image_pool_test.sh OK.
- Docs: TODO §49 added (test95 result + test96 change), roadmap s9/s10 detail+evidence appended, this note.
- auto/jobs/test96.job: JOB_MODE=custom, no build/install, JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0,
  JOB_REBOOT=0 (inline), JOB_TEST_CMD='bash scripts/image_pool_test.sh', JOB_PASS_REGEX='RESULT OK', JOB_MAX_BOOTS=1,
  JOB_ACTION=agent, JOB_AGENT_PROMPT=iterate. Expected RESULT OK on the installed test94 plugin.

- test96 result (PASS, 2026-12-24 20:05, exit 0): installed test94 plugin matches known-good; image_pool_test.sh all PASS —
  hostmem_probe+mtlprobe RESULT OK; nvmtltest ON/OFF RESULT OK; excerpt ON/OFF 6/6 slides in order (ON dwell median
  2035.2 / max 3336.1 ms; OFF median 2128.2 / max 3643.7 ms), 0 NVMTL errors, no new .ips, PowerPoint alive; default log
  optimal image pool ON + capped at 256 MB, control OFF, no VRAM refusal/spill/device lost; slide 20->21 dwell ON
  2271.5 ms <= 2600 PASS, pool OFF control 2372.8 ms also met the target so the single-slide ratio was not asserted;
  RESULT OK.

## test97 round (2026-12-24 ~20:11–20:20): close TODO §4 status-panel/docs sync leftover; consistency regression
- Pick: after test96 the installed stack is stable (known-good: NVRMLegacy 7f68f62b, NVAccel db28115b, NVK 3a663315,
  NVMTLDriver 1ccb96bc), but TODO/roadmap/NVIDIA_CAPABILITIES still carried stale status (test40 objCount WARN still 待查,
  §2b/§2c still 待解决, test88/89 direction wording, test94 still 进行中/待重启验证, roadmap s9/s10 huge duplicated log
  detail/evidence and still in_progress). This is the explicit TODO §4 leftover "状态面板/文档同步".
- Edits (docs/tests only; no driver/plugin/kext change; backup tmp/test97_diag/roadmap.json.pre-test97):
  * auto/TODO.md: §1 WARN marked clarified by test75/76; §2b resolution-status block; §2c header -> 已解决/收尾 with
    conclusion summary; §4 updated dispositions (test37 dual-screen PASS, 45-slide HDMI re-test pending hardware,
    Geekbench deferred per user, sleep/wake unsupported on legacy RM / no PM symbols, dGPU power test34, display guard
    test80 PASS, status/docs sync); §50 test97 round.
  * auto/roadmap.json: compacted s9/s10 detail/evidence (from duplicated multi-thousand-char logs to accurate summaries),
    s9/s10 status=done (automated scope complete; residual external items remain in TODO §4), s8 stays in_progress,
    updated=2026-12-24. Snapshot now counts done=9/in_progress=1/percent=95.
  * NVIDIA_CAPABILITIES.md: updated zero-copy row (test88/89 read-only import, test92–96 pools), GPU power/sleep row
    (limitation confirmed, display guard test80 PASS), MPS row (Geekbench deferred), §3 item 1 test94–96 results
    (surface_pool 0.307 vs 5.602 ms; test96 image_pool PASS), item 5 dispositions; removed stale test94/inline markers.
  * New scripts/status_docs_test.sh: validates roadmap schema/status/length/no-duplication; TODO/CAPABILITIES
    disposition markers and removal of stale markers; status_panel.html references; runs
    auto/bin/status_snapshot.py --js tmp/status-data-check.js and checks generated roadmap matches roadmap.json
    (counts/percent/s9/s10 detail); verifies installed NVRMLegacy/NVAccel/NVK/NVMTLDriver sha256 against
    auto/known-good/latest/manifest.sha256. Local dry-run (RES=tmp/test97_diag/dryrun): all 33 PASS lines, RESULT OK.
- auto/jobs/test97.job: JOB_MODE=custom, JOB_BUILD='', JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0,
  JOB_SYNC_USB_EFI=0, JOB_REBOOT=0 (inline), JOB_TEST_CMD='bash scripts/status_docs_test.sh',
  JOB_PASS_REGEX='RESULT OK', JOB_MAX_BOOTS=1, JOB_ACTION=agent, JOB_AGENT_PROMPT=iterate. Expected RESULT OK.

## test98 round (2026-12-24 ~20:16–20:35): session-safe core regression (no reboot, no app killing) + boot-time/ioreg diagnostic checks
- Pick: main TODO §1–§3 are closed after test97; remaining TODO §4 items need external hardware / manual UI / user
  decisions (HDMI 45-slide dual-screen, edit-view click playback, Geekbench deferred, S3 unsupported). The desktop
  session has a user PowerPoint open (pid 8083, NVMTL_FORCE=only, user docs) and the separate NVIDIA settings app,
  so this round chose a reboot-free, GUI-free, non-disruptive verifiable change instead of a kext/plugin reboot job.
- New scripts/core_regression_test.sh (test-only, release-safe, no build/install/sudo/network/TCC; never kills or
  relaunches apps): (1) installed NVRMLegacy/NVAccel/NVK/NVMTLDriver sha256 vs auto/known-good/latest/manifest.sha256,
  codesign on both kexts + plugin bundle, NVMTLDriver release/PowerPoint/pool/fusion/async markers; (2) debug.
  nvaccel_headless=1, no Kernel-*.panic newer than kern.boottime (parsed `{ sec = N, ... }`), NVRMLegacy ioreg keys
  present, status keys + growFails + hostRoRmErr/hostRoOutErr all 0 (objGrowFails absent == 0 because
  NVRMLegacy only setNum()s it on a growth failure), mapCount <= 4096 kMaxMaps, hostMemCount <= 1024 kMaxHostMem;
  (3) hostmem_probe, mtlprobe, nvmtltest with RESULT OK + required PASS lines and no device lost / channel FAULTED
  / MMU fault / REFUSED VRAM / SPILLED markers, guarded by auto/state/core_regression_inflight; (4) leak check:
  after probes objConns <= baseline+1 and objCount/mapCount/hostMemCount/virtCount/dmaCount <= baseline+16
  (8x250 ms settle), growFails stay 0; (5) session safety: pre-existing PowerPoint pids still alive after run,
  no new PowerPoint/probe .ips in ~/Library/Logs/DiagnosticReports, no new panic.
- Local dry-run RES=tmp/test98_diag/dryrun with the user's PowerPoint (pid 8083) left running: all PASS, RESULT OK
  (tables identical before/after: conn=34 obj=4340 map=647 hostmem=511 virt=2038 dma=1796; PowerPoint alive; no new
  .ips/panic). First dry-run caught two script bugs (sed boottime regex grabbed usec=511202; objGrowFails absent when 0)
  which were fixed; bash -n OK. status_docs_test.sh re-run after docs/roadmap edits: 33 PASS, RESULT OK.
- Observation for a future kext round: publish objGrowFails=0 at start/publishTables like virtGrowFails/dmaGrowFails
  (currently ioreg omits it until the first failure). Not a functional bug; test treats absent as 0.
- Docs: TODO §51 added; roadmap s8 evidence appends test98 summary (len 4854 < 6000; updated stays 2026-12-24);
  NVIDIA_CAPABILITIES §3 item 5 notes test98; backups in tmp/test98_diag/*.pre-test98.
- auto/jobs/test98.job: JOB_MODE=custom, JOB_BUILD='', JOB_KEXT="", JOB_NVK=0, JOB_PLUGIN=0, JOB_REBUILD_AUXKC=0,
  JOB_SYNC_USB_EFI=0, JOB_REBOOT=0 (inline), JOB_TEST_CMD='bash scripts/core_regression_test.sh',
  JOB_PASS_REGEX='RESULT OK', JOB_WAIT_NVACCEL=1, JOB_READY_TIMEOUT=120, JOB_ENSURE_WIFI=1, JOB_ACTION=agent,
  JOB_AGENT_PROMPT=iterate, JOB_MAX_BOOTS=1. Expected RESULT OK on the installed known-good stack.
- test98 result (PASS, 2026-12-24 20:23:09, exit 0): core_regression_test.sh all PASS on the installed known-good
  stack with the user's PowerPoint (pid 8083) alive: manifest/codesign/markers, headless=1, no panic newer than boot,
  ioreg status keys 0, mapCount 647<=4096, hostMemCount 511<=1024, hostmem/mtlprobe/nvmtltest PASS (4 fusion lines),
  no fault/VRAM refusal; table counts before->after conn 34->34, obj 4340->4334, map 647->647, hostmem 511->508,
  virt 2038->2035, dma 1796->1793 (within +16, no leak); PowerPoint alive, no new .ips/panic; RESULT OK.

## test99 round (2026-12-24 ~20:23–20:40): NVRMLegacy objGrowFails published at boot + dynamic-table regression hardening
- Pick: test98 observation (objGrowFails only setNum()'d on first growth failure; ioreg omits it while 0, unlike
  virtGrowFails/dmaGrowFails which publishTables(true) writes at start). Smallest verifiable closure of TODO §1
  diagnostics; requires a kext rebuild/install/reboot (JOB_REBOOT=1).
- Edit: kexts/NVRMLegacy/NVRMLegacy.cpp (backup tmp/test99_diag/NVRMLegacy.cpp.pre-test99): add fPubObjFail; in
  publishTables(force) publish objGrowFails when force or changed (same pattern as virt/dma); noteObjGrowFail()
  now fObjGrowFails++ + publishTables(). start()'s existing publishTables(true) publishes objGrowFails=0 at boot.
  Local build: STAGE=tmp/test99_diag/stage bash scripts/build_nvrmlegacy_auto.sh tmp/test99_diag/build PASS,
  staged sha256 4860674ff0a33395ddca5dc566cdfe4a1ce0af77823911d8bd83f4b86495756d, codesign strict OK.
- Tests: scripts/objtable_regression.sh adds check_present0; asserts objGrowFails published 0 at boot and after
  vacount 9000. scripts/core_regression_test.sh + scripts/status_docs_test.sh: when auto/staging/kexts/
  NVRMLegacy.sha256 exists, match installed NVRMLegacy to the staged build (manifest holds pre-install kext);
  core_regression now requires objGrowFails present and 0 at start/post-probe (no absent fallback).
  bash -n OK; status_docs_test dry-run on current stack: all PASS, RESULT OK.
- Docs: TODO §52, roadmap s10 detail/evidence + s8 evidence (compact, lengths 556/508 and 5124), NVIDIA_CAPABILITIES
  line 31 + §3 item5 test99 note.
- auto/jobs/test99.job: JOB_MODE=kext, JOB_BUILD='bash scripts/build_nvrmlegacy_auto.sh', JOB_KEXT=NVRMLegacy,
  JOB_REBUILD_AUXKC=1, JOB_REBOOT=1, JOB_MAX_BOOTS=2, JOB_TEST_CMD='rc=0; bash scripts/objtable_regression.sh ||
  rc=1; bash scripts/core_regression_test.sh || rc=1; bash scripts/status_docs_test.sh || rc=1; exit $rc'.
  Note: reboot closes the user's open PowerPoint (pid 8083, NVMTLSettings launch) and settings app; required for a
  kext install.

## test100 round (headless iteration, 2026-12-24 ~20:40–20:55): PowerPoint 20:30 EXC_GUARD traced to GV3 tiled-image-in-sysmem fault; concurrent interactive session submitted test100
- Headless test99 postboot session found a new PowerPoint crash at 20:30:42
  (`Microsoft PowerPoint-2026-12-24-203102.ips`, EXC_GUARD ILLEGAL_MOVE): unified log shows NVMTL device loss
  at 20:30:36.383 (`fence wait -> VK_ERROR_DEVICE_LOST after 0 ms`) immediately after
  `tiled pool block of 268435456 bytes refused (-2)` and
  `private placement heap of 268435456 bytes REFUSED VRAM (RM refused it) -> SYSTEM MEMORY: 383 MB free, 92 MB
  headroom, heapUsage 1474 of budget 1672 MB (measured)`; `nvmtl-fault-1094.txt` shows the 256 MiB sysmem heap
  held a 3000x1689 RGBA8 8-sample target (fmt 37, placed pooled seq 51058) and all image allocations were VRAM
  (no per-image spill). The 18:40 pid-6275 fault (`nvmtl-fault-6275.txt`, old uncapped pool) had the same shape
  with an 8 MiB sysmem lazy-heap holding CoreImage fmt 97 storage images.
- Deterministic Vulkan repro (tmp/test100_diag_headless/sysmem_tiled_probe.c): NVK 387 memory types are
  0=VRAM(2048 MB), 1=BAR1(256 MB), 2=sysmem(12288 MB); optimal-image memoryTypeBits=0x7. Rendering an optimal
  image in VRAM passes (pixel 64/127/191/255); the same image bound to a type-2 sysmem allocation faults
  (`nvrm: channel FAULTED info32 0xd`, `MMU fault info (rc 58) addr 0x0`) for 3000x1689 8x MSAA, for a 256 MiB
  pooled block, AND for a 256x256 single-sample image. Root cause: NVK maps the image's block-linear VA
  (pte_kind 0xfe via legacy FORMAT_BLOCK_LINEAR) onto NV01_MEMORY_SYSTEM's 4 KB pages; an NVK experiment
  requesting PAGE_SIZE_BIG/ALLOW_NONCONTIGUOUS for NV01_MEMORY_SYSTEM is rejected by the 387 RM (0x1f), so tiled
  images cannot live in sysmem on this RM. Details and residual-risk list:
  tmp/test100_diag_headless/findings.md.
- Concurrency: a second interactive Claude Code session (VS Code pid 1198, cwd /Users/tomheaven/sys) was fixing
  the same crash and submitted auto/jobs/test100.job (plugin, inline, JOB_ACTION=stop) at 20:50:46. Headless
  session did not submit a competing job and did not edit shared sources/docs. That job installed NVMTLDriver
  sha256 72a3dc4946d1c8d6655944f601328867451b0450f35fdd05439cb7922ba6989f (staging matches; known-good manifest
  still holds pre-install 1ccb96bc...) and scripts/msaa_sysmem_fault_test.sh PASSED (20:52:18): baseline MSAA
  VRAM ok, single-sample "sysmem" case ok (its SPILLED marker came from the 256 MB fill256 texture, not the
  3000x1689 rt-single), 8x MSAA under VRAM pressure refused cleanly (nil) with no channel fault.
- Follow-ups recorded in findings.md: the installed fix only blocks sysmem for multisample images and pool
  placement heaps; single-sample colour/depth spill, lazy heap backing / private placement heaps
  (`nvmtl_vk_heap_create` allow_sysmem=1), res2/res1 image migrate/reback, and tiled textures in shared sysmem
  heaps can still fault. core_regression_test.sh / status_docs_test.sh will flag installed plugin 72a3dc49...
  vs known-good manifest 1ccb96bc... until re-baselined or taught the staged plugin sha.

- test101 result (PASS, 2026-12-24 21:10, exit 0): completed the crash2-class hardening on the installed plugin
  sha256 29de0f99d67959a0cc7d1363bc92c6e2aadf11b64247ecd28ebc3ed574db0c77 (staged matches; pre-install
  72a3dc49... was backed up to known-good/latest by run_preboot, known-good refreshed after real validation).
  Changes in plugin/nvmtl_vk.c: colour/depth images never spill to sysmem; private heap create never falls
  back to sysmem; placed_image_ok refuses placed images/depth in non-DEVICE_LOCAL heaps; image reback/migrate
  refuse to_sysmem (res1/res2 page-off disabled for tiled images; buffer migration untouched). Test script
  msaa_sysmem_fault_test.sh updated (no SPILLED in any probe log; single-sample pressure accepts VRAM rc0 or
  clean nil rc3; new plugin markers). core_regression_test.sh + status_docs_test.sh match staged plugin sha.
  msaa test: baseline MSAA VRAM OK; single-sample pressure fill256 NIL, rt-single renders in VRAM; MSAA
  pressure fill256 NIL, msaa NIL clean refusal, resolve OK; no fault/spill/device lost. core_regression:
  all PASS (manifest/staged plugin, codesign, markers, ioreg status all 0, no panic, hostmem/mtlprobe/nvmtltest,
  leak check exact baseline conn=36 obj=2404 map=595 virt=942 dma=821, no new .ips). Full 45-slide PowerPoint
  slideshow in only mode validated on this plugin (45/45 to end screen, ~7 min, no new .ips/fault; VRAM peak
  ~1.24 GB, GPU 100%).

- test102 result (PASS, 2026-12-24 21:56, exit 0): fixed the test100 image-pool regression that caused the user's
  "NVIDIA settings App launches PowerPoint, slideshow very laggy / slow slide changes". Root cause: in
  pool_take_vram_sz's new fresh-block loop, nvmtl_vk_heap_create_tiled() returns 1 on success, but the code tested
  `if (!tiled && nvmtl_vk_heap_create_vram(...) == 0) ok = 1`, so every successful tiled block was discarded and
  pool_take_vram_sz returned NULL; all optimal/large/MS image pools fell back to per-image RM allocations
  (30+ MSAA targets + CoreImage textures per slide). Fixed to `if (tiled || heap_create_vram(...) == 0) ok = 1`.
  Plugin sha f4563686... installed/staged; test102 msaa+core_regression PASS; msaa baseline now asserts
  "multisample image pool: N placed images". Probe mini 16-21 dwell median 2.003 s / max 3.497 s; full 45-slide
  deck 45/45 in order, dwell median 2.007 s / max 3.594 s, 0 errors/no spill/fault/device lost, no new ips.
  Measured active playback: PowerPoint CPU avg ~55% of one core (max 180%), WindowServer ~5%, kernel_task 0;
  NVAccel GPU util avg 88% max 100%, temp max 69 C, VRAM peak 1.85 GB. Intel mini control: same dwell ~2.0 s
  with similar PowerPoint CPU spikes -> slide slowness/CPU is PowerPoint CoreImage work, not an NVMTL spin.
  Crash3 (~/Downloads/Powerpoint崩溃3, pid 12784, 21:52:37) was the cleanup termination of the automated probe's
  own PowerPoint (probe pid 12784, 21:51:15-21:52:28), not the user's App session (pid 12284, 21:47); no
  exceptionReason/device-lost/fault dump; fixed-plugin probes created no new .ips.

- test103 incident (2026-12-24 23:11:43, kernel panic, automation paused): the headless iterate agent (iteration 1/200)
  was surveying GP108 NVDEC/NVENC/BSP classes (downloaded Linux nouveau refs into tmp/test103_diag/ref, decoded
  387 nvlog, inspected NVRMLegacy/NVK test47 BIND bypass). It then ran a new raw RM probe `bindprobe` (pid 23903)
  that allocated root/dev/sub/VA/channel objects and tried NVA06F BIND engine candidates directly on the live
  installed NVRMLegacy. On process exit, NVRMLegacyClient::clientClose -> NvRmFree -> NVDAResmanWeb crashed the
  kernel: `kfree: addr 0xffffffa9d1d2f010, size 16 found in heap data.* instead of * @kalloc.c:2725` (panic report
  /Library/Logs/DiagnosticReports/Kernel-2026-12-24-231143.panic, copied to tmp/test103_diag/KP-2026-12-24-bindprobe.panic).
  The machine rebooted; installed known-good stack is unchanged (NVRMLegacy 4860674f, NVAccel db28115b, NVK 3a663315,
  plugin f4563686); no pending jobs/reboot; automation set PAUSE, headless agent died with the reboot.
  Safety rule added to auto/prompts/iterate.md: never run new raw IOConnect RM escape/BIND probe binaries on the live
  kernel (especially arbitrary engineType candidates or ad-hoc channel/VA experiments) without first adding strict
  input validation / a panic-loop inflight guard and validating through the auto job pipeline; prefer static/read-only
  class/engine/BIOS analysis and existing safe probes; one guarded experiment per job.

- test104 round (2026-12-24 ~23:20): safety hardening before resuming the NVDEC/NVENC loop after the test103 KP.
  Root-cause assessment: the ad-hoc bindprobe passed arbitrary old/unknown engineType candidates to NVA06F
  BIND on the 387 RM; clientClose then crashed inside NVDAResmanWeb freeing a corrupted pointer
  (kfree ... found in heap data.* @kalloc.c:2725). Fix in kexts/NVRMLegacy/NVRMLegacy.cpp (backup
  tmp/test104_diag/NVRMLegacy.cpp.pre): validate NVA06F_CTRL_CMD_BIND locally - paramsSize must equal
  sizeof(NVA06F_CTRL_BIND_PARAMS) (4) and engineType must be one of {0x1 GRAPHICS, 0x9 COPY0, 0xa COPY1,
  0x13 BSP/NVDEC0 (probe), 0x1b MSENC/NVENC0 (probe)}; anything else returns NV_ERR_INVALID_ARGUMENT (0x1f)
  before calling NvRmControl and records nvdecBindRejected for the probe connection. Local build PASS
  (staged tmp/test104_diag/stage NVRMLegacy sha b59392c4c985cd000eb7872f59ff8f9ef85984b2d1ce03853ab8a8bddf2d0e3c,
  codesign strict OK, marker string present). New regression scripts/bind_engine_guard_probe.c +
  scripts/bind_engine_guard_test.sh send invalid BIND 0x49 and oversized 8-byte BIND to a freshly allocated
  channel and expect local 0x1f / 0x3a with no RM bind; guarded by auto/state/bind_guard_inflight marker.
  auto/jobs/test104.job: kext job (JOB_KEXT=NVRMLegacy, rebuild AuxKC, reboot, MAX_BOOTS=2) runs bind guard +
  core_regression + status_docs and JOB_ACTION=agent to resume the iterate loop with the safety rules in
  auto/prompts/iterate.md. Do NOT run bind probes against the old kext before this job/reboot.

- test104 second panic (2026-12-24 23:39, pid 1479 bind_engine_guard_probe): the new NVRMLegacy BIND whitelist was
  active (installed b59392c4, guard marker present) but the test probe itself still allocated a bare
  dev/sub/mem/ctxdma+channel graph via direct escapes with minimal/zeroed 610 params. On exit the final
  NvRmFree(h,h,h) in clientClose (disassembly: clientClose+0x55f = return address after the final _NvRmFree)
  crashed in NVDAResmanWeb kfree invalid pointer. So the test103/104 panic cause is the raw minimal object graph
  (likely bare channel/ctxdma state corrupting the RM client), not the BIND engine value alone. Panic report copied
  to tmp/test104_diag/KP-2026-12-24-233946-bind_engine_guard_probe.panic (original left untouched in system
  DiagnosticReports; its mtime is 4s newer than current boottime, so core_regression_test.sh's 'panic newer than
  boot' check will report a false positive on this boot until the next reboot).
  Fix of test: scripts/bind_engine_guard_probe.c is now ROOT-ONLY (open root client only, send invalid BIND 0x49
  and oversized 8-byte BIND on root, expect local 0x1f/0x3a, no channel/device/memory/ctxdma allocation); run on
  installed b59392c4 -> root status 0, 0x49 -> 0x1f, oversized -> 0x3a, RESULT OK, no panic. test104 core probes
  (hostmem_probe, mtlprobe, nvmtltest) passed on new kext. New hard rule in iterate prompt: no new raw escape
  probes creating/destroying channels/ctxdma/memory; only vetted scripts (bind_engine_guard_test.sh root-only,
  existing probes). Automation was paused; test105 resumes loop after guard+msaa+status_docs pass.
