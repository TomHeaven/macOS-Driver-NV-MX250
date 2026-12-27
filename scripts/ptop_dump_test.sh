#!/bin/bash
# test110/test111/test113/test114: read-only runtime PTOP register dump from NVAccel and NVDEC/NVENC presence analysis.
#
# NVAccel reads the PTOP device-info registers the 387 GP100HAL FIFO uses to build its
# engine table (0x22700..0x227fc, 64 words; floor-sweep array at 0x2390 with count in the
# low byte of 0x2004) through its existing BAR0 map (the same map as TSENS) and publishes
# them as IORegistry OSData properties: PTOPDump / PTOPDumpMeta / PTOPSweep.
# test113 adds PTOPExtra (v2): 8 companion read-only words — NV_PMC_ENABLE 0x200, display
# fuse 0x21c04, PTOP env 0x22400/0x22404/0x22408/0x2240c/0x22410/0x224fc — which the
# 387 GP100HAL/resman use for the devinit-done gate (0x2240c bit1) and VBIOS environment
# flags. No RM call, escape or IOConnect is involved.
# test114: the first 5 s read in test113 raced ahead of NVDAResmanWeb's GPU init (NVRMLegacy
# starts ~5 s earlier), so reg 0x2004 read a GPU PRI error (0xbad0da00), PMC_ENABLE had no
# engine clock bits and 0x2240c bit1 was still 0. NVAccel now refreshes the read-only snapshot
# every ~1 s (PTOPDumpVersion=3, PTOPRefreshCount, logs "ptop dump: #N" / "ptop extra: #N")
# and republishes only on change. This script waits for a post-devinit snapshot (0x2004 not a
# PRI error, PGRAPH clock or devinit_done bit set) before decoding.
# test172: the change check excludes TSENS (it moves every second), so the idle snapshot stays
# put instead of republishing/logging at ~1 Hz; section 3c checks PTOPRefreshCount is small
# (boot/devinit transition only) and unchanged across 3 s of idle.
#
# This script verifies the installed NVAccel matches the staged build, waits for the dump,
# validates its sanity (BAR0 mapping consistency) and decodes it with scripts/ptop_decode.py,
# which emulates the GP100HAL 0xf7a37/0xfcebc FIFO engine-table builder against the GP108 T3
# engine descriptor table (test111: matcher fires on the bit31-clear type1 word, dtype masks
# with 0x1fffffff, 0xf7a37 appends synthetic SOFTWARE) and flags GPU PRI-error words
# (0xbadxxxxx).  test115 adds the VERDICT line: a post-devinit PTOP table without
# NVDEC/NVENC rows means the MX250 GP108M SKU exposes no video engines (PMC_ENABLE clock
# bits are clock gates, not presence; NVIDIA support matrix: MX150>MX330 Total # NVDEC=0,
# Total # NVENC=0; GT 1030 Total # NVDEC=1).  The verdict stays informational; PASS means
# the dump and decode are valid.
set -uo pipefail
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
mkdir -p "$RES"
fail=0
chk() { if [ "$1" = 0 ]; then echo "PASS: $2"; else echo "FAIL: $2"; fail=1; fi; }

echo "== 1) installed NVAccel =="
/usr/bin/python3 - "$ROOT" <<'PY'
import hashlib, os, re, sys
root = sys.argv[1]
man = open(os.path.join(root, "auto/known-good/latest/manifest.sha256"), encoding="utf-8").read()
want = {}
for line in man.splitlines():
    m = re.match(r"^([0-9a-f]{64})\s+\*?(\S+)$", line.strip())
    if m:
        want[m.group(2).lstrip("./")] = m.group(1)
rel = "Extensions/NVAccel.kext/Contents/MacOS/NVAccel"
staged = ""
try:
    staged = open(os.path.join(root, "auto/staging/kexts/NVAccel.sha256"), encoding="utf-8").read().split()[0]
except (OSError, IndexError):
    staged = ""
if not re.match(r"^[0-9a-f]{64}$", staged or ""):
    staged = ""
exp = staged or want.get(rel)
src = "staged build" if staged else "known-good manifest"
if not exp:
    print("FAIL: no expected NVAccel sha (staging or manifest)"); sys.exit(1)
h = hashlib.sha256(open("/Library/Extensions/NVAccel.kext/Contents/MacOS/NVAccel", "rb").read()).hexdigest()
if h != exp:
    print("FAIL: installed NVAccel sha %s != %s %s" % (h[:12], src, exp[:12])); sys.exit(1)
print("PASS: installed NVAccel matches %s (%s...)" % (src, h[:12]))
PY
chk $? "installed NVAccel matches staged/known-good sha"

if codesign --verify --strict /Library/Extensions/NVAccel.kext >/dev/null 2>&1; then
  echo "PASS: codesign NVAccel.kext"
else
  chk 1 "codesign NVAccel.kext"
fi

PSTR=$(strings -a /Library/Extensions/NVAccel.kext/Contents/MacOS/NVAccel 2>/dev/null)
miss=""
for pat in "ptop dump:" "ptop extra:" "PTOPDump" "PTOPDumpMeta" "PTOPSweep" "PTOPExtra" "PTOPRefreshCount"; do
  case "$PSTR" in *"$pat"*) : ;; *) miss="$miss [$pat]";; esac
done
if [ -z "$miss" ]; then chk 0 "NVAccel carries the PTOP diagnostic markers"; else chk 1 "NVAccel markers missing:$miss"; fi

echo "== 2) boot panic check =="
BOOT=$(sysctl -n kern.boottime 2>/dev/null | sed -E 's/^\{ sec = ([0-9]+),.*/\1/')
if [ -n "$BOOT" ]; then
  newpanic=0
  for f in /Library/Logs/DiagnosticReports/Kernel-*.panic; do
    [ -e "$f" ] || continue
    m=$(stat -f %m "$f" 2>/dev/null || echo 0)
    if [ "$m" -gt "$BOOT" ]; then newpanic=1; echo "  panic newer than boot: $f"; fi
  done
  chk "$newpanic" "no Kernel-*.panic report newer than the current boot"
else
  chk 1 "cannot read kern.boottime"
fi

echo "== 3) wait for NVAccel PTOP dump =="
MARK="$ROOT/auto/state/ptop_dump_inflight"
if [ -f "$MARK" ]; then
  echo "FAIL: previous ptop_dump attempt did not complete (panic?); skipping to avoid a loop"
  cat "$MARK" 2>/dev/null || true
  mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || true
  echo "RESULT FAIL"
  exit 1
fi
echo "attempt $(date '+%F %T')" > "$MARK"

IORE="$RES/ptop_ioreg.txt"
: > "$IORE"
for i in $(seq 1 30); do
  ioreg -r -c NVAccel -l -w 0 > "$IORE" 2>/dev/null || true
  if grep -q '"PTOPDump" = <' "$IORE" && grep -q '"PTOPDumpMeta" = <' "$IORE" && \
     grep -q '"PTOPExtra" = <' "$IORE"; then break; fi
  sleep 1
done
if grep -q '"PTOPDump" = <' "$IORE"; then
  chk 0 "NVAccel published PTOPDump"
else
  chk 1 "NVAccel PTOPDump property not found in ioreg after 30 s"
fi
if grep -q '"PTOPExtra" = <' "$IORE"; then
  chk 0 "NVAccel published PTOPExtra (v2 companion registers)"
else
  chk 1 "NVAccel PTOPExtra property not found in ioreg after 30 s"
fi

echo "== 3b) wait for post-devinit snapshot (test114, PTOPDumpVersion=3) =="
POST_STATE="stale"
POST_OK=0
for i in $(seq 1 20); do
  ioreg -r -c NVAccel -l -w 0 > "$IORE" 2>/dev/null || true
  POST_STATE=$(/usr/bin/python3 - "$IORE" <<'PY'
import re, struct, sys
txt = open(sys.argv[1], encoding="utf-8", errors="replace").read()

def prop_data(name):
    i = txt.find('"%s" = <' % name)
    if i < 0:
        return None
    j = txt.find(">", i + len(name) + 6)
    if j < 0:
        return None
    hx = re.sub(r"[^0-9a-fA-F]", "", txt[i + len(name) + 6:j])
    if len(hx) % 2:
        return None
    try:
        return bytes.fromhex(hx)
    except ValueError:
        return None

meta = prop_data("PTOPDumpMeta")
extra = prop_data("PTOPExtra")
ver = re.search(r'"PTOPDumpVersion"\s*=\s*(\d+)', txt)
rc = re.search(r'"PTOPRefreshCount"\s*=\s*(\d+)', txt)
if not meta or len(meta) < 8 or not extra or len(extra) < 32 or not ver or not rc:
    print("stale"); sys.exit()
if int(ver.group(1)) < 3:
    print("stale"); sys.exit()
count = struct.unpack("<I", meta[4:8])[0]
pmc = struct.unpack("<I", extra[0:4])[0]
env = struct.unpack("<I", extra[20:24])[0]
pri = lambda w: (w & 0xFFF00000) == 0xBAD00000
if pri(count) or pri(pmc) or pri(env):
    print("pre"); sys.exit()
if ((pmc >> 12) & 1) == 0 and ((env >> 1) & 1) == 0:
    print("pre"); sys.exit()
print("post")
PY
)
  if [ "$POST_STATE" = "post" ]; then POST_OK=1; break; fi
  [ "$i" = 1 ] && echo "  waiting for a post-devinit snapshot (state=$POST_STATE)"
  sleep 1
done
if [ "$POST_OK" = 1 ]; then
  chk 0 "post-devinit PTOP snapshot captured (PTOPDumpVersion=3, 0x2004 valid, PGRAPH/devinit flag set)"
else
  chk 1 "post-devinit PTOP snapshot not observed within 20 s (state=$POST_STATE)"
fi

echo "== 3c) idle snapshot stable (test172: no per-second republish) =="
refresh_count() {
  ioreg -r -c NVAccel -l -w 0 2>/dev/null | sed -n 's/.*"PTOPRefreshCount" = \{0,1\}\([0-9][0-9]*\).*/\1/p' | head -1
}
RC1=$(refresh_count)
sleep 3
RC2=$(refresh_count)
if [ -n "$RC1" ] && [ "$RC1" = "$RC2" ]; then
  chk 0 "PTOPRefreshCount stable across 3 s idle ($RC1 == $RC2; TSENS no longer republishes the snapshot)"
else
  chk 1 "PTOPRefreshCount changed across 3 s idle ($RC1 -> $RC2; 1 Hz republish still active)"
fi
case "$RC1" in
  ''|*[!0-9]*) chk 1 "PTOPRefreshCount unreadable ($RC1)";;
  *) if [ "$RC1" -le 8 ]; then
       chk 0 "idle PTOP refresh count bounded (${RC1} <= 8; boot/devinit transition only)"
     else
       chk 1 "PTOPRefreshCount too high at idle ($RC1 > 8; expected <= 8)"
     fi;;
esac

echo "== 4) validate dump and decode (0xf7a37 emulation) =="
HAL_PATH="/Library/Extensions/NVDAGP100HalWeb.kext/Contents/MacOS/NVDAGP100HalWeb"
/usr/bin/python3 - "$IORE" <<'PY'
import re, struct, sys
txt = open(sys.argv[1], encoding="utf-8", errors="replace").read()
fail = 0

def ok(msg):
    print("PASS: " + msg)

def bad(msg):
    global fail
    fail = 1
    print("FAIL: " + msg)

def info(msg):
    print("INFO: " + msg)

def prop_data(name):
    i = txt.find('"%s" = <' % name)
    if i < 0:
        return None
    j = txt.find(">", i)
    if j < 0:
        return None
    hx = re.sub(r"[^0-9a-fA-F]", "", txt[i + len(name) + 6:j])
    if len(hx) % 2:
        return None
    try:
        return bytes.fromhex(hx)
    except ValueError:
        return None

raw = prop_data("PTOPDump")
meta_raw = prop_data("PTOPDumpMeta")
sweep_raw = prop_data("PTOPSweep")
extra_raw = prop_data("PTOPExtra")
if raw is None:
    bad("PTOPDump property missing/unparseable"); raw = b""
if meta_raw is None:
    bad("PTOPDumpMeta property missing/unparseable"); meta_raw = b""
if sweep_raw is None:
    bad("PTOPSweep property missing/unparseable"); sweep_raw = b""
if extra_raw is None:
    bad("PTOPExtra property missing/unparseable"); extra_raw = b""

ptop = list(struct.unpack("<%dI" % (len(raw) // 4), raw[:len(raw) // 4 * 4])) if raw else []
meta = list(struct.unpack("<%dI" % (len(meta_raw) // 4), meta_raw[:len(meta_raw) // 4 * 4])) if meta_raw else []
sweep = list(struct.unpack("<%dI" % (len(sweep_raw) // 4), sweep_raw[:len(sweep_raw) // 4 * 4])) if sweep_raw else []
extra = list(struct.unpack("<%dI" % (len(extra_raw) // 4), extra_raw[:len(extra_raw) // 4 * 4])) if extra_raw else []

if len(ptop) == 64:
    ok("PTOPDump has 64 words (0x22700..0x227fc)")
else:
    bad("PTOPDump length %d words != 64" % len(ptop))
if len(meta) == 4:
    ok("PTOPDumpMeta has 4 words (boot0, reg2004, tsens, sweepN)")
else:
    bad("PTOPDumpMeta length %d words != 4" % len(meta))
if len(sweep) == 16:
    ok("PTOPSweep has 16 words (0x2390..0x23cc)")
else:
    bad("PTOPSweep length %d words != 16" % len(sweep))
if len(extra) == 8:
    ok("PTOPExtra has 8 words (0x200, 0x21c04, 0x22400..0x2240c, 0x22410, 0x224fc)")
else:
    bad("PTOPExtra length %d words != 8" % len(extra))

boot0 = meta[0] if len(meta) > 0 else 0
count_word = meta[1] if len(meta) > 1 else 0
tsens = meta[2] if len(meta) > 2 else 0
sweep_n = meta[3] if len(meta) > 3 else 0
raw_count = count_word & 0xff
info("PMC_BOOT_0 (0x00000) = 0x%08x" % boot0)
info("reg 0x2004 = 0x%08x (low byte %u)" % (count_word, raw_count))
info("TSENS 0x20460 = 0x%08x (value %u C)" % (tsens, (tsens & 0x1fff8) >> 8))
info("sweepN = %u; sweep = %s" % (sweep_n, " ".join("%08x" % w for w in sweep[:sweep_n])))

if boot0 != 0 and boot0 != 0xffffffff:
    ok("PMC_BOOT_0 readable (0x%08x)" % boot0)
else:
    bad("PMC_BOOT_0 reads 0x%08x (BAR0 mapping suspicious)" % boot0)
PRI_MASK, PRI_CODE = 0xFFF00000, 0xBAD00000
def pri(w):
    return (w & PRI_MASK) == PRI_CODE
if pri(count_word):
    bad("reg 0x2004 = 0x%08x is a GPU PRI error (0xbadxxxxx): snapshot is pre-devinit/stale" % count_word)
else:
    ok("reg 0x2004 is a valid register value, not a GPU PRI error (0x%08x)" % count_word)
if raw_count <= 16:
    ok("reg 0x2004 low byte %u <= 16 (RM's 0xf7a37 precondition)" % raw_count)
else:
    bad("reg 0x2004 low byte %u > 16 (RM 0xf7a37 would fail with 0x2e)" % raw_count)
if sweep_n == min(raw_count, 16):
    ok("sweepN matches reg 0x2004 low byte")
else:
    bad("sweepN %u does not match min(rawcount,16)" % sweep_n)
tval = (tsens & 0x1fff8) >> 8
m = re.search(r'"Temperature\(C\)"\s*=\s*(-?\d+)', txt)
temp_c = int(m.group(1)) if m else None
if (tsens != 0xffffffff and 1 <= tval <= 125) or temp_c is not None:
    ok("TSENS plausible (raw 0x%08x, published Temperature(C)=%s)" % (tsens, temp_c))
else:
    bad("TSENS implausible (raw 0x%08x) and no published Temperature(C)" % tsens)

nz = [(i, w) for i, w in enumerate(ptop) if w not in (0, 0xffffffff)]
if 0 < len(nz) < 64:
    ok("PTOP array is partially populated (%d non-zero words)" % len(nz))
else:
    bad("PTOP array looks unread (%d non-zero words)" % len(nz))
if len(extra) == 8:
    pmc, fuse, e00, e04, e08, e0c, e10, e224fc = extra
    info("PTOPExtra raw: PMC_ENABLE=0x%08x FUSE21c04=0x%08x ENV22400=0x%08x ENV22404=0x%08x "
         "ENV22408=0x%08x ENV2240C=0x%08x ENV22410=0x%08x PTOP224FC=0x%08x" % (
             pmc, fuse, e00, e04, e08, e0c, e10, e224fc))
    if pri(pmc):
        bad("PMC_ENABLE 0x200 reads 0x%08x (GPU PRI error): snapshot is pre-devinit/stale" % pmc)
    elif pmc not in (0, 0xffffffff):
        ok("PMC_ENABLE 0x200 readable: PGRAPH=%d SEC=%d NVDEC=%d CE0..3=%d%d%d%d CE4/5=%d%d "
           "NVENC0/1=%d%d PDISP=%d" % (
               (pmc >> 12) & 1, (pmc >> 14) & 1, (pmc >> 15) & 1,
               (pmc >> 6) & 1, (pmc >> 7) & 1, (pmc >> 21) & 1, (pmc >> 22) & 1,
               (pmc >> 23) & 1, (pmc >> 24) & 1, (pmc >> 18) & 1, (pmc >> 19) & 1,
               (pmc >> 30) & 1))
    else:
        bad("PMC_ENABLE 0x200 reads 0x%08x (BAR0 mapping suspicious)" % pmc)
    pri_names = [n for n, w in zip(("PMC_ENABLE", "FUSE21c04", "ENV22400", "ENV22404",
                                     "ENV22408", "ENV2240C", "ENV22410", "PTOP224FC"), extra)
                 if pri(w)]
    if pri_names:
        info("PTOPExtra PRI-error words (0xbadxxxxx, e.g. unimplemented regs): %s" % ",".join(pri_names))
    if pri(e0c) or pri(e00):
        bad("PTOP env registers contain a PRI error (0x22400=0x%08x 0x2240c=0x%08x)" % (e00, e0c))
    elif e0c != 0xffffffff and e00 != 0xffffffff:
        ok("PTOP env registers readable: 0x22400.bit16=%d 0x22408.bit0=%d 0x2240c bits0/1/2=%d%d%d "
           "(bit1=devinit_done, bit2=vbios_env); fuse 0x21c04 bit0(display_fused_off)=%d" % (
               (e00 >> 16) & 1, e08 & 1, e0c & 1, (e0c >> 1) & 1, (e0c >> 2) & 1, fuse & 1))
        info("ANSWER: devinit_done(0x2240c bit1)=%s vbios_env(0x2240c bit2)=%s "
             "NVDEC_PMC_ENABLE=%s NVENC_PMC_ENABLE=%s" % (
                 "YES" if (e0c >> 1) & 1 else "NO",
                 "YES" if (e0c >> 2) & 1 else "NO",
                 "ENABLED" if (pmc >> 15) & 1 else "DISABLED",
                 "ENABLED" if ((pmc >> 18) & 1) or ((pmc >> 19) & 1) else "DISABLED"))
    else:
        bad("PTOP env registers read 0xffffffff (0x22400=0x%08x 0x2240c=0x%08x)" % (e00, e0c))
sys.exit(1 if fail else 0)
PY
rc=$?
if [ "$rc" -eq 0 ]; then
  chk 0 "PTOP dump sanity"
else
  chk 1 "PTOP dump sanity (rc=$rc)"
fi

/usr/bin/python3 "$ROOT/scripts/ptop_decode.py" --ioreg "$IORE" --hal "$HAL_PATH" --out "$RES/ptop_dump.json"
rc=$?
if [ "$rc" -eq 0 ] && [ -s "$RES/ptop_dump.json" ]; then
  chk 0 "PTOP decoded with scripts/ptop_decode.py (0xf7a37/0xfcebc emulation)"
else
  chk 1 "PTOP decode failed (rc=$rc)"
fi
if [ -f "$RES/ptop_dump.json" ]; then
  /usr/bin/python3 - "$RES/ptop_dump.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
print("INFO: decoded PTOP engines=%s; installed table=%s" % (
    ",".join(d.get("ptop_engine_names", [])) or "none",
    ",".join(d.get("installed_engine_ids", [])) or "none"))
print("ANSWER: NVDEC present=%s, NVENC present=%s (engines=%s, unmatched=%d)" % (
    "YES" if d.get("nvdec_present") else "NO",
    "YES" if d.get("nvenc_present") else "NO",
    ",".join(d.get("ptop_engine_names", [])) or "none",
    len(d.get("unmatched", []))))
ex = d.get("extra") or {}
if not ex.get("present"):
    print("FAIL: decoded json lacks PTOPExtra v2 data")
    sys.exit(1)
print("INFO: PTOPDumpVersion=%s PTOPRefreshCount=%s reg2004_pri_error=%s extra_pri_errors=%s" % (
    d.get("ptop_dump_version"), d.get("refresh_count"), d.get("reg2004_pri_error"),
    ",".join(ex.get("pri_errors") or []) or "none"))
if d.get("reg2004_pri_error") or ex.get("pmc_pri_error") or ex.get("env2240c_pri_error"):
    print("FAIL: decoded snapshot contains GPU PRI-error words (0xbadxxxxx): stale/pre-devinit read")
    sys.exit(1)
b = ex.get("pmc_bits", {})
print("ANSWER: devinit_done(0x2240c bit1)=%s vbios_env(0x2240c bit2)=%s "
      "NVDEC_PMC_ENABLE=%s NVENC_PMC_ENABLE=%s PGRAPH_PMC_ENABLE=%s SEC_PMC_ENABLE=%s "
      "CE0_3_PMC_ENABLE=%s" % (
          "YES" if ex.get("devinit_done_2240c_bit1") else "NO",
          "YES" if ex.get("vbios_env_2240c_bit2") else "NO",
          "ENABLED" if ex.get("pmc_enable_nvdec") else "DISABLED",
          "ENABLED" if ex.get("pmc_enable_nvenc") else "DISABLED",
          "ENABLED" if b.get("PGRAPH") else "DISABLED",
          "ENABLED" if b.get("SEC") else "DISABLED",
          "ENABLED" if (b.get("CE0") and b.get("CE1") and b.get("CE2") and b.get("CE3")) else "DISABLED"))
v = d.get("verdict") or {}
print("VERDICT: state=%s engines=%s NVDEC_ENGINE=%s NVENC_ENGINE=%s devinit_done=%s "
      "pmc_clock_bits(nvdec=%s,nvenc=%s)" % (
          v.get("state", "missing"), ",".join(v.get("ptop_engines") or []) or "none",
          "PRESENT" if v.get("nvdec_engine_present") else "ABSENT",
          "PRESENT" if v.get("nvenc_engine_present") else "ABSENT",
          {True: "YES", False: "NO", None: "UNKNOWN"}.get(v.get("devinit_done")),
          {True: "1", False: "0", None: "?"}.get(v.get("pmc_nvdec_clock_bit")),
          {True: "1", False: "0", None: "?"}.get(v.get("pmc_nvenc_clock_bits"))))
if v.get("state") == "hardware_video_engines_absent":
    print("VERDICT: post-devinit PTOP hardware table enumerates no NVDEC/NVENC engine. "
          "MX250 GP108M (10de:1d52) SKU: NVIDIA Video Encode/Decode Support Matrix lists "
          "GeForce MX150 > MX330 with Total # of NVDEC = 0 and Total # of NVENC = 0 "
          "(desktop GT 1030 GP108: Total # of NVDEC = 1). PMC_ENABLE NVDEC bit15 / NVENC "
          "bits18-19 are clock gates, not presence. Keep NVDEC default off; use Apple "
          "VideoToolbox (Intel iGPU) hardware codecs (auto/NVCODEC_REPORT.md).")
if not d.get("software_present") or not any(
        e.get("synthetic") and e.get("engine_id") == 0x95A6F500 for e in d.get("entries", [])):
    print("FAIL: synthetic SOFTWARE entry missing from decoded table")
    sys.exit(1)
PY
  rcd=$?
  if [ "$rcd" -eq 0 ]; then chk 0 "decoded table carries the synthetic SOFTWARE tail"; else chk 1 "decoded table malformed"; fi
fi

echo "== 5) NVAccel live state =="
HL=$(sysctl -n debug.nvaccel_headless 2>/dev/null || echo "")
if [ "$HL" = "1" ]; then chk 0 "debug.nvaccel_headless=1"; else chk 1 "debug.nvaccel_headless=${HL:-missing}"; fi
if grep -q '"Temperature(C)"=' "$IORE"; then
  chk 0 "NVAccel still publishes Temperature(C)"
else
  chk 1 "NVAccel Temperature(C) missing"
fi

if [ "$fail" = 0 ]; then
  mv "$MARK" "$MARK.done_$(date +%s)" 2>/dev/null || rm -f "$MARK"
  echo "RESULT OK"
  exit 0
fi
mv "$MARK" "$MARK.failed_$(date +%s)" 2>/dev/null || rm -f "$MARK"
echo "RESULT FAIL"
exit 1
