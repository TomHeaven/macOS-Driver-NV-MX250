#!/bin/bash
# test97: docs / roadmap / status-panel / installed-artifact consistency regression.
# Release-safe, test-only (no build/install/reboot, no TCC, no network, no sudo):
#   1) auto/roadmap.json: valid JSON, current optimization roadmap 6 stages s1..s6, valid statuses,
#      s1..s6 done, excluded scope explicitly lists PowerPoint/HDMI and Settings
#      App/real-app coverage out of scope, concise non-duplicated detail/evidence (<= 6000 chars each).
#   2) auto/TODO.md: test97 section present; §2b/§2c marked resolved/closed; §4 leftovers carry the
#      current dispositions (HDMI 45-slide pending hardware, Geekbench deferred per user, sleep/wake
#      unsupported on legacy RM, display guard closed, status/docs sync); stale test40 objCount "待查"
#      warning gone.
#   3) NVIDIA_CAPABILITIES.md: no stale "test94 进行中 / 待重启验证 / inline 复跑中" markers; current
#      test91/93/96/97, image-pool, sleep and Geekbench dispositions present.
#   4) auto/status_panel.html exists and loads status-data.js.
#   5) status_snapshot.py --js tmp/status-data-check.js produces window.STATUS_DATA whose roadmap
#      matches auto/roadmap.json (same stages/statuses/details/updated; counts total=6, done=6, in_progress=0, pending=0, percent=100).
#   6) Installed NVRMLegacy / NVAccel / NVK / NVMTLDriver binaries match auto/known-good/latest manifest
#      (when the current job staged a new NVRMLegacy, NVK or plugin build, the installed binary is
#      matched against auto/staging/kexts/NVRMLegacy.sha256, auto/staging/nvmtl/libvulkan_nouveau.dylib
#      or auto/staging/plugin/NVMTLDriver.sha256 instead - the manifest still holds the pre-install binary).
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
TMP_DIR="$ROOT/tmp"
mkdir -p "$RES" "$TMP_DIR"

echo "== roadmap / TODO / capabilities / status snapshot / installed manifest consistency =="
STATUS_JS="$TMP_DIR/status-data-check.js"
rm -f "$STATUS_JS"

/usr/bin/python3 - "$ROOT" "$STATUS_JS" <<'PY'
import hashlib, json, os, re, subprocess, sys

root, status_js = sys.argv[1], sys.argv[2]
fail = 0

def ok(msg):
    print("PASS: " + msg, flush=True)

def bad(msg):
    global fail
    print("FAIL: " + msg, flush=True)
    fail = 1

def read(rel):
    p = os.path.join(root, rel)
    try:
        return open(p, encoding="utf-8", errors="replace").read()
    except OSError as e:
        bad("cannot read %s: %s" % (rel, e))
        return ""

# 1) roadmap.json
rm_text = read("auto/roadmap.json")
rm = {}
try:
    rm = json.loads(rm_text)
    ok("roadmap.json parses as JSON")
except Exception as e:
    bad("roadmap.json invalid JSON: %s" % e)

stages = rm.get("stages") if isinstance(rm, dict) else []
ids = [s.get("id") for s in stages if isinstance(s, dict)]
if ids == ["s%d" % i for i in range(1, 7)]:
    ok("roadmap stages are s1..s6 (6-stage optimization roadmap)")
else:
    bad("roadmap stages unexpected: %r" % (ids,))
valid_status = {"done", "in_progress", "pending"}
by = {s.get("id"): s for s in stages if isinstance(s, dict)}
for sid, s in by.items():
    st = s.get("status")
    if st not in valid_status:
        bad("stage %s invalid status %r" % (sid, st))
    for k in ("title", "detail", "evidence"):
        v = s.get(k)
        if not isinstance(v, str) or not v.strip():
            bad("stage %s missing/empty %s" % (sid, k))
    d = s.get("detail") or ""
    e = s.get("evidence") or ""
    if len(d) > 6000:
        bad("stage %s detail too long (%d > 6000)" % (sid, len(d)))
    if len(e) > 6000:
        bad("stage %s evidence too long (%d > 6000)" % (sid, len(e)))
    if d == e and len(d) > 0:
        bad("stage %s detail identical to evidence" % sid)
ok("roadmap detail/evidence lengths within bounds and not duplicated")
if by.get("s1", {}).get("status") == "done":
    ok("roadmap s1 benchmark baseline marked done")
else:
    bad("roadmap s1 status = %r (expected done)" % by.get("s1", {}).get("status"))
if by.get("s2", {}).get("status") == "done" and "编译/管线/翻译开销" in (by.get("s2", {}).get("title") or ""):
    ok("roadmap s2 generality-first compile/pipeline overhead marked done")
else:
    bad("roadmap s2 status/title = %r/%r (expected done compile/pipeline overhead)" % (by.get("s2", {}).get("status"), by.get("s2", {}).get("title")))
if by.get("s3", {}).get("status") == "done" and "特性兼容性" in (by.get("s3", {}).get("title") or ""):
    ok("roadmap s3 feature compatibility marked done")
else:
    bad("roadmap s3 status/title = %r/%r (expected done feature compatibility)" % (by.get("s3", {}).get("status"), by.get("s3", {}).get("title")))
if by.get("s4", {}).get("status") == "done" and "资源管理" in (by.get("s4", {}).get("title") or ""):
    ok("roadmap s4 resource management/stability marked done")
else:
    bad("roadmap s4 status/title = %r/%r (expected done resource management)" % (by.get("s4", {}).get("status"), by.get("s4", {}).get("title")))
if by.get("s5", {}).get("status") == "done" and "剩余高通用" in (by.get("s5", {}).get("title") or ""):
    ok("roadmap s5 remaining high-generality NAK/Translator codegen marked done")
else:
    bad("roadmap s5 status/title = %r/%r (expected done remaining high-generality NAK/Translator codegen)" % (by.get("s5", {}).get("status"), by.get("s5", {}).get("title")))
if by.get("s6", {}).get("status") == "done" and "启动延迟" in (by.get("s6", {}).get("title") or ""):
    ok("roadmap s6 startup latency/power/build efficiency marked done")
else:
    bad("roadmap s6 status/title = %r/%r (expected done startup latency)" % (by.get("s6", {}).get("status"), by.get("s6", {}).get("title")))
excluded = rm.get("excluded") or []
excluded_text = " ".join(str(x) for x in excluded) if isinstance(excluded, list) else str(excluded)
if "PowerPoint/HDMI" in excluded_text and "设置 App" in excluded_text:
    ok("roadmap explicitly excludes PowerPoint/HDMI and Settings App/real-app scope")
else:
    bad("roadmap excluded scope missing PowerPoint/HDMI or Settings App: %r" % (excluded,))
upd = str(rm.get("updated") or "")
if re.match(r"^\d{4}-\d{2}-\d{2}$", upd) and upd >= "2026-12-26":
    ok("roadmap updated = %s" % upd)
else:
    bad("roadmap updated unexpected: %r" % upd)
goal = rm.get("goal") or ""
if isinstance(goal, str) and len(goal) > 20:
    ok("roadmap goal present")
else:
    bad("roadmap goal missing/too short")

# 2) TODO.md
todo = read("auto/TODO.md")
lines = todo.splitlines()
def header_has(prefix, needle):
    return any(l.startswith(prefix) and needle in l for l in lines)
if header_has("### 2b.", "定论") or header_has("### 2b.", "已解决"):
    ok("TODO §2b marked resolved/concluded")
else:
    bad("TODO §2b header not marked resolved/concluded")
if header_has("### 2c.", "已解决") or header_has("### 2c.", "收尾"):
    ok("TODO §2c header marked resolved/closed")
else:
    bad("TODO §2c header not marked resolved/closed")
checks_todo = [
    ("TODO test97 section present", "## 50. test97" in todo),
    ("TODO §4 Geekbench Face Detection fixed (test119)", "Geekbench 4 Face Detection：0 分问题已修复（test119" in todo),
    ("TODO §4 sleep/wake unsupported disposition", "legacy 387 RM 路径无 PM 实现" in todo),
    ("TODO §4 display guard closed", "test79/80 显示防呆已关闭" in todo),
    ("TODO §4 status panel/docs sync noted", "状态面板/文档同步" in todo),
    ("TODO §4 HDMI 45-slide retest pending hardware", "45 页文件在 HDMI 重连后的双屏放映仍待外接屏在线" in todo),
    ("TODO stale test40 objCount 待查 warning removed",
     "遗留 WARN：关闭连接后 objCount=134（预期 0，旧对象未全部 drop？待查）" not in todo),
]
for label, okv in checks_todo:
    if okv:
        ok(label)
    else:
        bad(label)

# 3) NVIDIA_CAPABILITIES.md
cap = read("NVIDIA_CAPABILITIES.md")
stale = ["test94（进行中）", "test94 待重启验证", "inline 复跑中"]
for s in stale:
    if s in cap:
        bad("NVIDIA_CAPABILITIES.md still contains stale marker: %s" % s)
ok("NVIDIA_CAPABILITIES.md has no stale test94/inline markers")
cap_checks = [
    ("capabilities reference test91/93/96/97", all(x in cap for x in ("test91", "test93", "test96", "test97"))),
    ("capabilities reference NVCODEC_REPORT.md", "NVCODEC_REPORT.md" in cap),
    ("capabilities Geekbench Face Detection fixed noted", "Geekbench 4 Metal Face Detection（workload 309）已修复" in cap and "test119" in cap),
    ("capabilities sleep limitation noted", "S3 睡眠/唤醒不支持" in cap and "PM 符号 0" in cap),
    ("capabilities display guard closed", "显示防呆" in cap and "已关闭" in cap),
    ("capabilities image pools/read-only import documented", "kIODirectionOut" in cap and "test92–96" in cap),
]
for label, okv in cap_checks:
    if okv:
        ok(label)
    else:
        bad(label)

# 3b) automation README regression tiers documentation
readme = read("auto/README.md")
tier_checks = [
    ("README documents regression tiers runner",
     "regression_tiers_test.sh" in readme and "--tier full" in readme),
    ("README documents fast/full/power/perf tiers",
     all(x in readme for x in ("| `fast` |", "| `full` |", "| `power` |", "| `perf` |"))),
    ("README documents benchmark gpu_temp_c snapshot",
     "gpu_temp_c" in readme and "Temperature(C)" in readme),
]
for label, okv in tier_checks:
    if okv:
        ok(label)
    else:
        bad(label)

# 4) status panel html
panel = read("auto/status_panel.html")
if panel and "status-data.js" in panel and "stageGrid" in panel:
    ok("status_panel.html loads status-data.js and renders stageGrid")
else:
    bad("status_panel.html missing status-data.js/stageGrid")

# 5) status_snapshot.py -> tmp/status-data-check.js
try:
    os.unlink(status_js)
except OSError:
    pass
r = subprocess.run(["/usr/bin/python3", os.path.join(root, "auto/bin/status_snapshot.py"), "--js", status_js],
                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=40, text=True, errors="replace")
if r.returncode != 0:
    bad("status_snapshot.py rc=%d: %s" % (r.returncode, (r.stdout or "")[-300:]))
else:
    js = open(status_js, encoding="utf-8", errors="replace").read()
    pre = "window.STATUS_DATA = "
    if not js.startswith(pre):
        bad("status-data-check.js missing window.STATUS_DATA prefix")
        data = {}
    else:
        body = js[len(pre):].strip()
        if body.endswith(";"):
            body = body[:-1]
        try:
            data = json.loads(body)
            ok("status_snapshot.py generated parseable STATUS_DATA")
        except Exception as e:
            bad("status-data-check.js invalid JSON: %s" % e)
            data = {}
    srm = data.get("roadmap") or {}
    if srm.get("updated") == upd and (srm.get("goal") or "") == goal:
        ok("status snapshot roadmap goal/updated match roadmap.json")
    else:
        bad("status snapshot roadmap goal/updated mismatch")
    counts = srm.get("counts") or {}
    if counts.get("total") == 6 and counts.get("in_progress") == 0 and counts.get("pending") == 0 and counts.get("done") == 6 and srm.get("percent") == 100:
        ok("status snapshot roadmap counts: %r percent=%r" % (counts, srm.get("percent")))
    else:
        bad("status snapshot roadmap counts unexpected: %r percent=%r" % (counts, srm.get("percent")))
    sstages = {s.get("id"): s for s in (srm.get("stages") or []) if isinstance(s, dict)}
    mismatch = []
    for sid in ("s%d" % i for i in range(1, 7)):
        a, b = by.get(sid, {}), sstages.get(sid, {})
        if a.get("status") != b.get("status") or a.get("detail") != b.get("detail") or a.get("evidence") != b.get("evidence"):
            mismatch.append(sid)
    if not mismatch:
        ok("status snapshot s1..s6 status/detail/evidence match roadmap.json")
    else:
        bad("status snapshot stages mismatch roadmap.json: %s" % ",".join(mismatch))
    if data.get("generated_at"):
        ok("status snapshot generated_at=%s" % data.get("generated_at"))
    else:
        bad("status snapshot missing generated_at")

# 6) installed binaries vs known-good/latest/manifest.sha256
man = read("auto/known-good/latest/manifest.sha256")
want = {}
for line in man.splitlines():
    m = re.match(r"^([0-9a-f]{64})\s+\*?(\S+)$", line.strip())
    if m:
        want[m.group(2).lstrip("./")] = m.group(1)
items = [
    ("Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy", "/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy"),
    ("Extensions/NVAccel.kext/Contents/MacOS/NVAccel", "/Library/Extensions/NVAccel.kext/Contents/MacOS/NVAccel"),
    ("GPUBundles/nvmtl/libvulkan_nouveau.dylib", "/Library/GPUBundles/nvmtl/libvulkan_nouveau.dylib"),
    ("GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver", "/Library/GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver"),
]
staged = ""
try:
    staged = open(os.path.join(root, "auto/staging/kexts/NVRMLegacy.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged = ""
if not re.match(r"^[0-9a-f]{64}$", staged or ""):
    staged = ""
staged_plugin = ""
try:
    staged_plugin = open(os.path.join(root, "auto/staging/plugin/NVMTLDriver.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged_plugin = ""
if not re.match(r"^[0-9a-f]{64}$", staged_plugin or ""):
    staged_plugin = ""
staged_accel = ""
try:
    staged_accel = open(os.path.join(root, "auto/staging/kexts/NVAccel.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged_accel = ""
if not re.match(r"^[0-9a-f]{64}$", staged_accel or ""):
    staged_accel = ""
staged_nvk = ""
try:
    staged_nvk = hashlib.sha256(open(os.path.join(root, "auto/staging/nvmtl/libvulkan_nouveau.dylib"), "rb").read()).hexdigest()
except OSError:
    staged_nvk = ""
for rel, path in items:
    exp = want.get(rel)
    src = "known-good manifest"
    if rel == "Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy" and staged:
        exp = staged; src = "staged kext build"
    elif rel == "Extensions/NVAccel.kext/Contents/MacOS/NVAccel" and staged_accel:
        exp = staged_accel; src = "staged kext build"
    elif rel == "GPUBundles/nvmtl/libvulkan_nouveau.dylib" and staged_nvk:
        exp = staged_nvk; src = "staged NVK build"
    elif rel == "GPUBundles/NVMTLDriver.bundle/Contents/MacOS/NVMTLDriver" and staged_plugin:
        exp = staged_plugin; src = "staged plugin build"
    if not exp:
        bad("manifest missing %s" % rel)
        continue
    try:
        h = hashlib.sha256(open(path, "rb").read()).hexdigest()
    except OSError as e:
        bad("cannot hash installed %s: %s" % (path, e))
        continue
    if h == exp:
        ok("installed %s matches %s (%s...)" % (os.path.basename(path), src, h[:12]))
    else:
        bad("installed %s sha %s != %s %s" % (os.path.basename(path), h[:12], src, exp[:12]))

sys.exit(1 if fail else 0)
PY
rc=$?
if [ "$rc" -ne 0 ]; then echo "RESULT FAIL (consistency checker rc=$rc)"; exit 1; fi
echo "RESULT OK"
exit 0
