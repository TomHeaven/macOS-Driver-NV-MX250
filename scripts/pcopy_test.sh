#!/bin/bash
# Parallel host copy/zero regression (normal Metal API only, no root).
# The plugin splits large (>= 1 MiB) host copies and zero fills (texture uploads, Managed/Shared buffer bytes and
# zeroing, readbacks) across 2-4 dispatch_apply workers; NVMTL_PAR_COPY=0 restores single-threaded copies (control).
# Checks (each mode runs PC_RUNS=3 times; timing use the median, so a single noisy run cannot fail or pass):
#   1) default: log marker "copy: parallel host copy ON (NVMTL_PAR_COPY=unset)", all functional checks pass
#      (Managed/Shared newBufferWithBytes verified on CPU and through a GPU blit, Managed/Shared zero fill, 16 MiB
#      private texture upload+getBytes round trip, pitched sub-region upload/readback, eight 16 MiB uploads), no
#      driver fault; the median 64 MiB texture upload CPU copy (warm pooled staging buffer, pure row copy + submit)
#      is <= 0.80x the control's.
#   2) control (NVMTL_PAR_COPY=0): "OFF (NVMTL_PAR_COPY=0)" marker, functional checks pass.
#   3) quiet (no NVMTL_PROCESS_ENV/log, what an ordinary app sees): parallel copy is still on, checks pass, median
#      timing is <= 0.85x the control's.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/tmp/pcopy_test"
SRC="$ROOT/scripts/pcopy_probe.m"
BIN="$WORK/pcopy_probe"
RUNS="${PC_RUNS:-3}"
mkdir -p "$WORK"
FAIL=0
bad() { echo "FAIL: $*"; FAIL=1; }
[ -f "$SRC" ] || { echo "FAIL: missing $SRC"; exit 1; }
SDK="$(xcrun --show-sdk-path)"
xcrun clang -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" -O2 -fobjc-arc -framework Foundation -framework Metal \
    -o "$BIN" "$SRC" 2>"$WORK/build.err" || { echo "FAIL: probe build failed"; cat "$WORK/build.err"; exit 1; }
check_out() { # tag out err rc log
    local tag=$1 out=$2 err=$3 rc=$4 log=${5:-}
    echo "== $tag (rc $rc) =="
    cat "$out"
    [ "$rc" = 0 ] || bad "$tag probe exited $rc"
    grep -q '^RESULT OK$' "$out" || bad "$tag RESULT OK missing"
    for p in managed-buffer-bytes shared-buffer-bytes zero-fill-buffers texture-full-upload-readback texture-partial-pitched tex8-uploads; do
        grep -q "^PASS $p\$" "$out" || bad "$tag $p did not pass"
    done
    if grep -aqE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" $log 2>/dev/null; then
        bad "$tag driver failure in log"; grep -aE 'VK_ERROR_DEVICE_LOST|device lost|channel FAULTED|MMU fault|fault context' "$err" $log 2>/dev/null | head -5
    fi
}
run_mode() { # tag extra_env...
    local tag=$1; shift
    for i in $(seq 1 "$RUNS"); do
        local log="$WORK/${tag}_r$i.log" out="$WORK/${tag}_r$i.out" err="$WORK/${tag}_r$i.err"
        rm -f "$log" "$out" "$err"
        env NVMTL_PROCESS_ENV=1 NVMTL_LOG_PATH="$log" "$@" "$BIN" > "$out" 2> "$err"
        check_out "$tag" "$out" "$err" "$?" "$log"
    done
}
run_quiet() {
    local tag=quiet
    for i in $(seq 1 "$RUNS"); do
        local out="$WORK/${tag}_r$i.out" err="$WORK/${tag}_r$i.err"
        rm -f "$out" "$err"
        env -u NVMTL_PROCESS_ENV -u NVMTL_LOG_PATH "$BIN" > "$out" 2> "$err"
        check_out "$tag" "$out" "$err" "$?" ""
    done
}
run_mode default
for i in $(seq 1 "$RUNS"); do
    L="$WORK/default_r$i.log"
    grep -q "copy: parallel host copy ON (NVMTL_PAR_COPY=unset)" "$L" \
        || bad "default run $i log missing parallel host copy ON (unset) marker"
    if grep -aq "copy: parallel host copy OFF" "$L"; then bad "default run $i log says parallel copy OFF"; fi
done
run_mode control NVMTL_PAR_COPY=0
for i in $(seq 1 "$RUNS"); do
    L="$WORK/control_r$i.log"
    grep -q "copy: parallel host copy OFF (NVMTL_PAR_COPY=0)" "$L" \
        || bad "control run $i log missing parallel host copy OFF marker"
done
run_quiet
python3 - "$WORK" "$RUNS" <<'PY' || bad "parallel copy timing assertions failed"
import re, statistics, sys
work, runs = sys.argv[1], int(sys.argv[2])
def vals(tag):
    out = []
    for i in range(1, runs + 1):
        p = "%s/%s_r%d.out" % (work, tag, i)
        try:
            t = open(p, errors="replace").read()
        except OSError:
            return None
        m = re.search(r"PCOPY shared32_ms=([0-9.]+) managed32_ms=([0-9.]+) tex8_ms=([0-9.]+) texcpu_ms=([0-9.]+)", t)
        if not m:
            return None
        out.append(tuple(float(x) for x in m.groups()))
    return out
D, C, Q = vals("default"), vals("control"), vals("quiet")
if not D or not C or not Q:
    print("FAIL: missing PCOPY timings across %d run(s)" % runs); raise SystemExit(1)
du = [x[3] for x in D]; cu = [x[3] for x in C]; qu = [x[3] for x in Q]
dm = statistics.median(du); cm = statistics.median(cu); qm = statistics.median(qu)
print("TIMING texcpu default=%s med=%.2f ms; control=%s med=%.2f ms; quiet=%s med=%.2f ms (ratio %.2fx, quiet %.2fx)"
      % (["%.2f" % x for x in du], dm, ["%.2f" % x for x in cu], cm, ["%.2f" % x for x in qu], qm,
         dm / cm if cm > 0 else 0, qm / cm if cm > 0 else 0))
print("TIMING shared32 med default=%.1f control=%.1f quiet=%.1f; managed32 med default=%.1f control=%.1f quiet=%.1f"
      % (statistics.median([x[0] for x in D]), statistics.median([x[0] for x in C]), statistics.median([x[0] for x in Q]),
         statistics.median([x[1] for x in D]), statistics.median([x[1] for x in C]), statistics.median([x[1] for x in Q])))
if not (dm > 0 and cm > 0 and qm > 0):
    print("FAIL: missing PCOPY timings"); raise SystemExit(1)
if not (dm <= 0.80 * cm):
    print("FAIL: median default 64 MiB texture upload CPU copy not <=0.80x control median"); raise SystemExit(1)
if not (qm <= 0.85 * cm):
    print("FAIL: median quiet (ordinary app) 64 MiB texture upload CPU copy not <=0.85x control median"); raise SystemExit(1)
PY
if [ "$FAIL" = 0 ]; then echo "RESULT OK"; exit 0; else echo "RESULT FAIL"; exit 1; fi
