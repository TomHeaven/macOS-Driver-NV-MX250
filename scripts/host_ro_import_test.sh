#!/bin/bash
# test88: NVRMLegacy read-only host-memory import (NVOS02 OS descriptor).
#
# Root cause (diagnosed 2026-12-24 with tmp/nvbc_probe.m swizzling newBufferWithBytesNoCopy): windowed PowerPoint's
# QuartzCore CA::OGL::MetalContext::copy_image_to_texture wraps read-only image pages (mach_vm_region prot=1,
# maxprot=1, 4 KB each, six per 16 s playback) in newTiledTextureWithBytesNoCopy -> NVMTL newBufferWithBytesNoCopy.
# NVRMLegacy built the NVOS02 IOMemoryDescriptor with kIODirectionInOut; prepare() fails over a VM_PROT_READ mapping
# and the kext returned NV_ERR_INVALID_ADDRESS (0x1e) -> NVK VK_ERROR_INVALID_EXTERNAL_HANDLE -> the plugin COPIED
# the buffer and resynced it at every submission ("vkAllocateMemory refused the imported host pointer (4096 bytes)").
# On top of that, the plugin's completion sync_out writes the copy back with memcpy into the caller's pointer, which
# SIGBUSes on a read-only page if such a buffer is bound in a completing part.
#
# Fix (test88 diagnosis -> test89 correction, kexts/NVRMLegacy/NVRMLegacy.cpp): IOKit's direction is from the
# device's side (IOMemoryDescriptor.h readBytes/writeBytes): kIODirectionOut is memory output to the device (the GPU
# reads these pages, VM_PROT_READ), while kIODirectionIn is device input into memory (VM_PROT_WRITE) -- the test88
# retry with kIODirectionIn still failed prepare() because it asked for write access. When the InOut descriptor
# cannot be prepared, retry with kIODirectionOut; if even that fails, import a kernel snapshot of the immutable
# pages (so the plugin never falls back to its per-submission resyncing COPIED buffer). New ioreg diagnostics
# hostRoImports / hostRoBytes count read-only imports, hostRoCopies counts kernel-snapshot imports, and
# hostRoInOutErr / hostRoOutErr keep the prepare() return codes.
#
# Checks:
#  1) installed NVRMLegacy sanity: sha equals staging (or known-good manifest for a test-only job), codesign,
#     read-only marker string in the binary
#  2) hostmem_probe + mtlprobe regression (scripts/hostmem_test.sh)
#  3) tmp/nvmtltest (scripts/hostimport_probe.m): full host-import probe incl. a read-only page newBufferWithBytesNoCopy
#     -> RESULT OK, plugin log has no "refused the imported host pointer" / "COPIED 4096 bytes", ioreg hostRoImports
#     delta >= 1 and hostRoBytes delta >= 4096 (zero-copy import, no copy fallback)
#  4) NVMTL_RO_ONLY=1 NVMTL_RO_GPU=1 tmp/nvmtltest: compute kernel reads the read-only pages through the imported
#     buffer and the output matches 1024/1024 words (proves the GPU reads the caller's pages; only run after 3 proves
#     the import is zero-copy, because the copy fallback's sync_out cannot write a read-only page)
#  5) 16 s windowed PowerPoint (tmp/ppt_video_barcode_window.ppsx, NVMTL): playback pass, timeline >= 28.5 fps,
#     0 backward jumps, 0 errors, AND host_import_refused == 0 (the six 4 KB refusals of test87), no refused/COPIED
#     4 KB lines in the NVMTL log, ioreg hostRoImports delta >= 1. Locked console / TCC -> RESULT SKIP (rc 3).
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
fail=0
visible_skip=0
mkdir -p "$RES"

num_ioreg() { # $1 file, $2 key
  "$PY" - "$1" "$2" <<'PY'
import re, sys
try: s = open(sys.argv[1], errors="replace").read()
except OSError: s = ""
m = re.search(r'"%s" = (\d+)' % re.escape(sys.argv[2]), s)
print(int(m.group(1)) if m else 0)
PY
}

echo "== installed NVRMLegacy sanity =="
K=/Library/Extensions/NVRMLegacy.kext
inst=$(shasum -a 256 "$K/Contents/MacOS/NVRMLegacy" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/kexts/NVRMLegacy.sha256" 2>/dev/null)
kg=$(awk '$2 == "./Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy" {print $1; exit}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null)
echo "installed sha256: ${inst:-?}"
echo "staged    sha256: ${stg:-?}"
echo "known-good sha256: ${kg:-?}"
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then echo "PASS: installed NVRMLegacy matches the staged build"
  else echo "FAIL: installed NVRMLegacy sha differs from staging ($inst vs $stg)"; fail=1; fi
elif [ -n "$kg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$kg" ]; then echo "PASS: no staged kext in this test-only job; installed NVRMLegacy matches the known-good manifest ($inst)"
  else echo "FAIL: no staged kext and installed sha differs from the known-good manifest ($inst vs $kg)"; fail=1; fi
else
  echo "FAIL: cannot verify installed NVRMLegacy (no staged sha and no known-good manifest)"; fail=1
fi
if codesign --verify --strict "$K"; then echo "PASS: NVRMLegacy codesign"; else echo "FAIL: NVRMLegacy codesign"; fail=1; fi
strings -a "$K/Contents/MacOS/NVRMLegacy" > "$RES/kext-strings.txt" || true
if grep -F "read-only: wired kIODirectionOut" "$RES/kext-strings.txt" >/dev/null &&
   grep -F "read-only: kernel snapshot" "$RES/kext-strings.txt" >/dev/null; then
  echo "PASS: read-only host import markers present in NVRMLegacy"
else
  echo "FAIL: read-only host import markers missing from NVRMLegacy"; fail=1
fi

echo "== hostmem_probe + mtlprobe regression =="
if bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
else
  echo "FAIL: hostmem_test.sh"; tail -20 "$RES/hostmem_test.txt" | sed 's/^/  /'; fail=1
fi

echo "== build hostimport probe (scripts/hostimport_probe.m -> tmp/nvmtltest) =="
PROBE="$ROOT/tmp/nvmtltest"
if xcrun clang -arch x86_64 -fobjc-arc -framework Foundation -framework Metal -framework IOSurface \
     -o "$PROBE" "$ROOT/scripts/hostimport_probe.m" > "$RES/nvmtltest.build.txt" 2>&1; then
  codesign --force -s - "$PROBE" >/dev/null 2>&1 || true
  echo "PASS: tmp/nvmtltest built"
else
  echo "FAIL: nvmtltest build"; tail -10 "$RES/nvmtltest.build.txt" | sed 's/^/  /'; fail=1
fi

echo "== read-only host import probe =="
MARK="$ROOT/auto/state/host_ro_probe_inflight"
if [ -f "$MARK" ]; then
  echo "FAIL: previous host-read-only probe did not finish (kernel panic or hang); skipping probe to avoid a loop"
  cat "$MARK" 2>/dev/null | sed 's/^/  /' || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  fail=1
elif [ -x "$PROBE" ]; then
  echo "attempt $(date '+%F %T') job=${RES##*/}" > "$MARK"
  trap 'rm -f "$MARK" 2>/dev/null || true' EXIT
  ioreg -r -d 1 -c NVRMLegacy -l -w 0 > "$RES/ioreg-probe-before.txt" 2>/dev/null || true
  before_ro=$(num_ioreg "$RES/ioreg-probe-before.txt" hostRoImports)
  before_rob=$(num_ioreg "$RES/ioreg-probe-before.txt" hostRoBytes)
  before_rc=$(num_ioreg "$RES/ioreg-probe-before.txt" hostRoCopies)
  before_hm=$(num_ioreg "$RES/ioreg-probe-before.txt" hostMemAllocs)
  rm -f "$RES/nvmtltest-full.log"
  NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$RES/nvmtltest-full.log" \
    "$RUN_TIMEOUT" 120 "$PROBE" > "$RES/nvmtltest.txt" 2>&1; rc=$?
  if [ "$rc" = 0 ] && grep -q "^RESULT OK" "$RES/nvmtltest.txt"; then
    echo "PASS: nvmtltest full host-import probe RESULT OK"
  else
    echo "FAIL: nvmtltest rc=$rc"; tail -20 "$RES/nvmtltest.txt" | sed 's/^/  /'; fail=1
  fi
  grep -E "readonly import" "$RES/nvmtltest.txt" | sed 's/^/  /' || true
  if grep -q "PASS readonly import: newBufferWithBytesNoCopy accepts read-only pages" "$RES/nvmtltest.txt"; then
    echo "PASS: newBufferWithBytesNoCopy accepts read-only caller pages"
  else
    echo "FAIL: probe did not accept the read-only pages"; fail=1
  fi
  L="$RES/nvmtltest-full.log"
  if [ -f "$L" ]; then
    if grep -q "newBufferWithBytesNoCopy: imports the caller's pages" "$L"; then
      echo "PASS: plugin reports host-pointer import ON"
    else
      echo "FAIL: plugin host-pointer import not enabled in probe log"; fail=1
    fi
    if grep -q "refused the imported host pointer" "$L" || grep -q "COPIED 4096 bytes" "$L"; then
      echo "FAIL: read-only 4 KB host pointer still refused/copied"; grep -E "refused the imported host pointer|COPIED 4096 bytes" "$L" | head -3 | sed 's/^/  /'; fail=1
    else
      echo "PASS: no refused / copied 4 KB host import in the probe log"
    fi
  else
    echo "FAIL: missing probe NVMTL log"; fail=1
  fi
  ioreg -r -d 1 -c NVRMLegacy -l -w 0 > "$RES/ioreg-probe-after.txt" 2>/dev/null || true
  after_ro=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoImports)
  after_rob=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoBytes)
  after_rc=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoCopies)
  after_hm=$(num_ioreg "$RES/ioreg-probe-after.txt" hostMemAllocs)
  inout_err=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoInOutErr)
  out_err=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoOutErr)
  rm_err=$(num_ioreg "$RES/ioreg-probe-after.txt" hostRoRmErr)
  ro_delta=$((after_ro - before_ro)); rob_delta=$((after_rob - before_rob)); rc_delta=$((after_rc - before_rc)); hm_delta=$((after_hm - before_hm))
  echo "  ioreg: hostRoImports $before_ro -> $after_ro (+$ro_delta), hostRoBytes +$rob_delta, hostRoCopies +$rc_delta, hostMemAllocs +$hm_delta (prepare errs: InOut=$inout_err Out=$out_err; RM Out err=$rm_err)"
  if [ "$ro_delta" -ge 1 ] && [ "$rob_delta" -ge 4096 ]; then
    if [ "$rc_delta" = 0 ]; then
      echo "PASS: read-only 4 KB pages imported directly with kIODirectionOut (hostRoImports +$ro_delta, hostRoBytes +$rob_delta, hostRoCopies +0)"
    else
      echo "PASS: read-only 4 KB pages imported via kernel snapshot fallback (hostRoImports +$ro_delta, hostRoBytes +$rob_delta, hostRoCopies +$rc_delta)"
    fi
  else
    echo "FAIL: read-only pages were not imported (hostRoImports +$ro_delta, hostRoBytes +$rob_delta, hostRoCopies +$rc_delta)"; fail=1
  fi
  if [ "$hm_delta" -ge 2 ]; then
    echo "PASS: hostMemAllocs grew by $hm_delta (multiple imports)"
  else
    echo "FAIL: hostMemAllocs delta too small ($hm_delta)"; fail=1
  fi
  if [ "$ro_delta" -ge 1 ]; then
    NVMODE=$([ "$rc_delta" = 0 ] && echo "direct kIODirectionOut" || echo "kernel snapshot")
    echo "== GPU read of read-only pages ($NVMODE import) =="
    NVMTL_PROCESS_ENV=1 NVMTL_RO_ONLY=1 NVMTL_RO_GPU=1 \
      "$RUN_TIMEOUT" 60 "$PROBE" > "$RES/nvmtltest-ro-gpu.txt" 2>&1; grc=$?
    grep -E "readonly import|RESULT" "$RES/nvmtltest-ro-gpu.txt" | sed 's/^/  /' || true
    if [ "$grc" = 0 ] && grep -q "^RESULT OK" "$RES/nvmtltest-ro-gpu.txt" &&
       grep -q "readonly import readback: 1024/1024 words" "$RES/nvmtltest-ro-gpu.txt" &&
       grep -q "PASS readonly import: GPU reads read-only caller pages (zero-copy path)" "$RES/nvmtltest-ro-gpu.txt"; then
      echo "PASS: GPU compute reads the read-only caller pages through the imported buffer (1024/1024 words)"
    else
      echo "FAIL: GPU read of read-only caller pages (rc=$grc)"; fail=1
    fi
  else
    echo "SKIP: GPU read of read-only pages (import was not zero-copy; the copy fallback would SIGBUS on sync_out)"
  fi
  rm -f "$MARK" 2>/dev/null || true
else
  echo "FAIL: nvmtltest missing"; fail=1
fi

echo "== windowed PowerPoint (16 s): 4 KB read-only imports must stay zero-copy =="
WIN_PPSX="$ROOT/tmp/ppt_video_barcode_window.ppsx"
if [ ! -s "$WIN_PPSX" ]; then
  "$PY" "$ROOT/scripts/make_barcode_ppsx.py" --windowed --out "$WIN_PPSX" --force >/dev/null 2>&1 || true
fi
if [ -s "$WIN_PPSX" ]; then
  ioreg -r -d 1 -c NVRMLegacy -l -w 0 > "$RES/ioreg-win-before.txt" 2>/dev/null || true
  w_ro_before=$(num_ioreg "$RES/ioreg-win-before.txt" hostRoImports)
  w_rc_before=$(num_ioreg "$RES/ioreg-win-before.txt" hostRoCopies)
  rm -rf "$RES/windowed"
  env NVMTL_PROCESS_ENV=1 "$PY" "$ROOT/scripts/video_pace_bench.py" --name ro_windowed --outdir "$RES/windowed" \
      --seconds 16 --attempts 2 --settle-timeout 120 --load-threshold 16 \
      --ppsx "$WIN_PPSX" --windowed --config nvmtl:1 > "$RES/windowed-pacing.txt" 2>&1
  rc=$?
  tail -3 "$RES/windowed-pacing.txt" | sed 's/^/  /'
  if [ "$rc" = 3 ] || [ "$rc" = 4 ]; then
    echo "SKIP: windowed visible capture unavailable (rc=$rc LOCKED/TCC; unlocked session + Screen Recording required)"
    visible_skip=1
  elif [ "$rc" != 0 ]; then
    echo "FAIL: video_pace_bench --windowed rc=$rc"; fail=1
  else
    ioreg -r -d 1 -c NVRMLegacy -l -w 0 > "$RES/ioreg-win-after.txt" 2>/dev/null || true
    w_ro_after=$(num_ioreg "$RES/ioreg-win-after.txt" hostRoImports)
    w_rc_after=$(num_ioreg "$RES/ioreg-win-after.txt" hostRoCopies)
    w_ro_delta=$((w_ro_after - w_ro_before))
    w_rc_delta=$((w_rc_after - w_rc_before))
    echo "  windowed ioreg: hostRoImports +$w_ro_delta, hostRoCopies +$w_rc_delta"
    "$PY" - "$RES/windowed/ro_windowed/summary.json" "$w_ro_delta" "$w_rc_delta" <<'PYCHK'
import json, os, re, sys
summary, ro_delta = sys.argv[1], int(sys.argv[2])
copies_delta = int(sys.argv[3]) if len(sys.argv) > 3 else 0
ok = True
def chk(c, msg):
    global ok
    print(("PASS: " if c else "FAIL: ") + msg)
    if not c: ok = False
if not os.path.exists(summary):
    print("FAIL: no summary.json at %s" % summary); sys.exit(1)
s = json.load(open(summary))
cfgs = {c.get("config", {}).get("name"): c for c in (s.get("configs") or [])}
nv = cfgs.get("nvmtl")
if not nv:
    print("FAIL: missing nvmtl config (got %s)" % sorted(cfgs)); sys.exit(1)
print("  [windowed] nvmtl: distinct %.2f timeline %.2f p50 %s p95 %s skipped %s cpu %.1f%% gpu %s%% temp %s C" % (
    nv.get("distinct_fps") or 0, nv.get("timeline_fps") or 0, nv.get("interval_p50_ms"),
    nv.get("interval_p95_ms"), nv.get("skipped_frames"), nv.get("cpu_pct_mean") or 0,
    nv.get("gpu_core_util_max"), nv.get("temp_c_max")))
chk(bool(nv.get("pass")), "windowed NVMTL playback valid and in order (last %s)" % (nv.get("last"),))
chk((nv.get("timeline_fps") or 0) >= 28.5, "NVMTL timeline fps >= 28.5 (%.2f)" % (nv.get("timeline_fps") or 0))
chk(not nv.get("backward_jumps"), "NVMTL has no backward old-frame jumps (%d)" % len(nv.get("backward_jumps") or []))
nvm = nv.get("nvmtl") or {}
chk(nvm.get("errors", 1) == 0, "NVMTL log has no real errors (%s)" % nvm.get("errors"))
chk(nvm.get("host_import_refused", -1) == 0,
    "no refused 4 KB host-pointer imports (%s; test87 baseline was 6)" % nvm.get("host_import_refused"))
att = None
want = int(nv.get("attempt") or 1)
base = os.path.dirname(summary)
for n in [want] + [k for k in range(1, 5) if k != want]:
    d = os.path.join(base, "nvmtl", "attempt_%d" % n)
    if os.path.isdir(d):
        att = d; break
log = ""
if att and os.path.exists(os.path.join(att, "nvmtl.log")):
    log = open(os.path.join(att, "nvmtl.log"), errors="replace").read()
chk("refused the imported host pointer" not in log, "NVMTL log has no 'refused the imported host pointer' line")
chk(not re.search(r"COPIED 4096 bytes at", log), "NVMTL log has no 'COPIED 4096 bytes' fallback line")
chk(ro_delta >= 1, "NVRMLegacy hostRoImports grew during windowed playback (+%d; the six 4 KB CA image sources; hostRoCopies +%d)" % (ro_delta, copies_delta))
sys.exit(0 if ok else 1)
PYCHK
    [ $? = 0 ] || fail=1
  fi
  pkill -x "Microsoft PowerPoint" >/dev/null 2>&1 || true
else
  echo "FAIL: windowed ppsx missing"; fail=1
fi

if [ "$visible_skip" = 1 ] && [ "$fail" = 0 ]; then
  echo "RESULT SKIP"
  exit 3
fi
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
