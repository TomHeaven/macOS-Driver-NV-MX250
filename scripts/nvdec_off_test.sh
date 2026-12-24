#!/bin/bash
# Post-boot regression for the NVMTL plugin NVDEC default-off change:
#  1) installed NVMTLDriver.bundle signature; opt-in message + PowerPoint schedule rule present
#  2) default 16 s barcode-video playback: PASS and no NVDEC registration, no "no NVDEC class in classlist",
#     no "StartSession: engine open failed" in stderr or in the NVMTL log
#  3) NVMTL_NVDEC=1 opt-in still registers the H.264 decoder in PowerPoint
#  4) line-B pacing snapshot (non-fatal) + mtlprobe sanity on NVRMLegacy/NVK/NVMTL
set -uo pipefail
# /usr/local/bin/python3 keeps TCC responsibility for tools/ScreenCap.app in the postboot LaunchAgent context
# (the platform /usr/bin/python3 resets it and gets TCC_DENIED).
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
PLUG=/Library/GPUBundles/NVMTLDriver.bundle
BIN="$PLUG/Contents/MacOS/NVMTLDriver"
fail=0
mkdir -p "$RES"

echo "== installed NVMTLDriver =="
shasum -a 256 "$BIN" || fail=1
if codesign --verify --deep --strict "$PLUG"; then echo "codesign: ok"; else echo "FAIL: codesign verify"; fail=1; fi
# NOTE: no `grep -q` on the left of a pipe under `pipefail`: grep exits early, strings dies of SIGPIPE (141).
strings -a "$BIN" > "$RES/plugin-strings.txt" 2>/dev/null || true
if grep -F "NVMTL_NVDEC=1 opts in" "$RES/plugin-strings.txt" >/dev/null; then
  echo "nvdec policy: opt-in message present"
else
  echo "FAIL: installed plugin lacks the NVDEC opt-in policy"; fail=1
fi
if grep -F "Microsoft PowerPoint" "$RES/plugin-strings.txt" >/dev/null; then
  echo "schedule policy: Microsoft PowerPoint rule present"
else
  echo "FAIL: installed plugin lacks the PowerPoint schedule policy rule"; fail=1
fi

echo "== default barcode video playback (16 s) =="
OUT="$RES/video_order"
mkdir -p "$OUT"
VIDEO_RC=0
python3 "$ROOT/scripts/ppt_video_order.py" --name default --seconds 16 --outdir "$OUT" || VIDEO_RC=$?
if [ "$VIDEO_RC" = 0 ]; then
  echo "video order: PASS (no backward old-frame jumps)"
elif [ "$VIDEO_RC" = 3 ]; then
  echo "video order: TCC_SKIP (Screen Recording denied in this context; checking plugin log below)"
else
  echo "FAIL: video order test (backward old-frame jumps or no playback)"; fail=1
fi
DEF="$OUT/default"
if python3 - "$DEF/summary.json" "$DEF/ppt-stderr.txt" "$DEF/nvmtl.log" <<'PY'
import json, os, re, sys
summ_p, err_p, log_p = sys.argv[1], sys.argv[2], sys.argv[3]
ok = True
summ = {}
if os.path.exists(summ_p):
    try: summ = json.load(open(summ_p))
    except Exception as e: print("summary unreadable:", e); ok = False
else:
    print("missing summary.json"); ok = False
st = summ.get("stderr_stats") or {}
print("summary pass=%s stderr_stats=%s" % (summ.get("pass"), json.dumps(st)))
tcc_skip = bool(summ.get("tcc_denied"))
if tcc_skip:
    print("TCC_SKIP: screenshot capture denied in this context; validating plugin log/registration only")
elif not summ.get("pass"):
    ok = False
if st.get("nvdec"): print("FAIL: decode stderr still mentions NVDEC (%s lines)" % st.get("nvdec")); ok = False
if st.get("vt_session"): print("FAIL: VideoToolbox CreateInstance/StartSession still logged (%s lines)" % st.get("vt_session")); ok = False
err_txt = open(err_p, errors="replace").read() if os.path.exists(err_p) else ""
bad = [l for l in err_txt.splitlines() if re.search(r"nvd264|nvdhevc|nvdec-vt|no NVDEC class|StartSession", l)]
print("stderr nvdec lines: %d" % len(bad))
for l in bad[:5]: print("  ", l)
if bad: ok = False
log_txt = open(log_p, errors="replace").read() if os.path.exists(log_p) else ""
h264_off = "nvdec: H.264 decoder NOT registered" in log_txt
hevc_off = "nvdec: HEVC decoder NOT registered" in log_txt
registered = bool(re.search(r"nvdec: .*decoder REGISTERED in", log_txt))
print("nvmtl log: h264_off=%s hevc_off=%s registered=%s" % (h264_off, hevc_off, registered))
if not (h264_off and hevc_off):
    print("FAIL: plugin did not log the default-off NVDEC decision"); ok = False
if registered:
    print("FAIL: a decoder was registered without NVMTL_NVDEC=1"); ok = False
sys.exit(0 if ok else 1)
PY
then
  echo "nvdec default-off: PASS (no registration, no NVDEC probe errors)"
else
  echo "FAIL: NVDEC is still registered or failing in the default run"; fail=1
fi

echo "== NVMTL_NVDEC=1 opt-in registration =="
OPT="$OUT/optin"
mkdir -p "$OPT"
python3 - "$ROOT" "$OPT" <<'PY'
import os, sys, time, subprocess
ROOT, out = sys.argv[1], sys.argv[2]
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ppt_video_order as pvo
pvo.ensure_tools()
pvo.kill_ppt()
tag = "nvdiag_nvdecoptin_%d" % os.getpid()
clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
cforce = os.path.join(pvo.CONTAINER_TMP, tag + ".nvforce.log")
for f in (clog, cforce):
    try: os.unlink(f)
    except FileNotFoundError: pass
err = os.path.join(out, "ppt-stderr.txt")
envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce,
        "DYLD_INSERT_LIBRARIES": pvo.FORCE_DYLIB, "NVMTL_FORCE": "1", "NVMTL_NVDEC": "1",
        "NVDEC_VT_VERBOSE": "1", "NVD264_VERBOSE": "1"}
cmd = ["open", "-na", pvo.PPT]
for k, v in envs.items(): cmd += ["--env", "%s=%s" % (k, v)]
cmd += ["--stdout", os.path.join(out, "ppt-stdout.txt"), "--stderr", err, pvo.PPSX]
subprocess.run(cmd, capture_output=True, text=True)
time.sleep(0.8)
pid = None
for _ in range(25):
    p = pvo.sh(["pgrep", "-x", "Microsoft PowerPoint"]).stdout.split()
    if p: pid = int(p[-1]); break
    time.sleep(0.4)
seen = False
t0 = time.time()
while pid and time.time() - t0 < 25.0:
    txt = open(clog, errors="replace").read() if os.path.exists(clog) else ""
    if "decoder REGISTERED in" in txt:
        seen = True; break
    time.sleep(0.5)
time.sleep(1.0)
pvo.kill_ppt()
for src, dst in ((clog, os.path.join(out, "nvmtl.log")), (cforce, os.path.join(out, "nvforce.log"))):
    if os.path.exists(src):
        try: os.replace(src, dst)
        except OSError: pass
print("optin pid=%s registered_seen=%s waited=%.1fs" % (pid, seen, time.time() - t0))
PY
if python3 - "$OPT/nvmtl.log" "$OPT/ppt-stderr.txt" <<'PY'
import os, re, sys
log_p, err_p = sys.argv[1], sys.argv[2]
log_txt = open(log_p, errors="replace").read() if os.path.exists(log_p) else ""
err_txt = open(err_p, errors="replace").read() if os.path.exists(err_p) else ""
reg = re.findall(r"nvdec: .*decoder REGISTERED in [^\n]+", log_txt)
probe = [l for l in err_txt.splitlines() if re.search(r"nvd264|nvdec-vt|no NVDEC class|StartSession", l)]
print("opt-in registered lines:", len(reg))
for l in reg[:4]: print("  ", l)
print("opt-in probe stderr lines:", len(probe))
for l in probe[:4]: print("  ", l)
sys.exit(0 if reg else 1)
PY
then
  echo "nvdec opt-in: PASS (NVMTL_NVDEC=1 registers the decoder)"
else
  echo "FAIL: NVMTL_NVDEC=1 did not restore the NVDEC registration"; fail=1
fi

echo "== line-B pacing snapshot (NVMTL, 12 s; non-fatal) =="
PACE="$RES/pace"
mkdir -p "$PACE"
if python3 "$ROOT/scripts/video_pace_bench.py" --name nvmtl --seconds 12 --attempts 1 --outdir "$PACE" \
     --config "nvmtl:1:" > "$RES/pace.txt" 2>&1; then
  echo "pace benchmark: PASS"
else
  echo "pace benchmark: WARN (non-fatal; see pace.txt)"
fi
grep -E '^\{"name"' "$RES/pace.txt" | tail -2 || true

echo "== mtlprobe sanity on installed plugin/NVK/NVRMLegacy =="
if [ -x "$ROOT/tmp/mtlprobe" ]; then
  rm -f "$RES/nvmtl-probe.log"
  NVMTL_PROCESS_ENV=1 NVRM_XNU_TRACE=1 NVMTL_LOG_PATH="$RES/nvmtl-probe.log" \
    "$ROOT/auto/bin/run_timeout.py" 90 "$ROOT/tmp/mtlprobe" > "$RES/mtlprobe.txt" 2>&1 || { echo "FAIL: mtlprobe rc=$?"; fail=1; }
  if grep -q "RESULT OK" "$RES/mtlprobe.txt"; then echo "mtlprobe: RESULT OK"; else echo "FAIL: mtlprobe no RESULT OK"; tail -20 "$RES/mtlprobe.txt"; fail=1; fi
else
  echo "FAIL: tmp/mtlprobe missing"; fail=1
fi

if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
