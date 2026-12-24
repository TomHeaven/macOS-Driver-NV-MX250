#!/bin/bash
# test91: NVCODEC fallback verification + benchmark (TODO §3).
#
# Platform facts this regression pins down (test43-47 / NVIDIA_CAPABILITIES.md):
#   - the 387 legacy RM on GP108 has no NVDEC class/engine (GP100HAL BSP preinit refuses and removes 0xc2b0),
#     so the NVMTL plugin keeps its NVIDIA H.264/HEVC decoders opt-in (NVMTL_NVDEC=1, default off);
#   - the NVMTL plugin ships NVENC encoder libraries only for Turing/Ampere/Blackwell; GP108 has no NVENC class,
#     so the plugin logs "no encoder library for Graphics Device (NVK GP108-B)" and every encode uses Apple's
#     VideoToolbox encoder.
#
# This test benchmarks the paths that actually exist on this machine, with and without NVMTL forced as the process's
# only Metal device (the per-app injection mode), using scripts/vt_codec_bench.swift (built to tmp/vt_codec_bench):
#  1) plugin signature / release markers / NVDEC opt-in + NVENC fallback strings;
#  2) hostmem_probe + mtlprobe regression;
#  3) VideoToolbox encoder list: Apple H.264 (HW) + Apple HEVC (HW) present, no NVIDIA encoder registered in either mode;
#  4) decode-only (AVAssetReader + VTDecompressionSession, BGRA output): H.264 720p/1080p/4K and HEVC 720p/1080p/4K,
#     Intel/default vs NVMTL-only: hw=1 (Apple hardware decoder), frames/checksum identical, fps thresholds, NVMTL log
#     shows H.264/HEVC decoders NOT registered and NVENC fallback, no nvd264/StartSession errors;
#  5) NVMTL_NVDEC=1 opt-in control: plugin registers the NVIDIA decoders (rating 1000), VideoToolbox tries nvd264
#     ("no NVDEC class in classlist"), falls back to Apple's hardware decoder and still returns the identical frame
#     checksum (opt-in stays safe but is pointless on 387 RM);
#  6) encode-only (VTCompressionSession): H.264 1280x720 30 frames from NV12 (420f) and from BGRA, Intel vs NVMTL-only.
#     NV12 input is the native encoder path and is unaffected by the process Metal device (~200 fps steady both ways).
#     BGRA input makes VideoToolbox convert via the process Metal device: with NVMTL-only the conversion runs through
#     NVK (slower steady rate + one-time NVK pipeline setup for the first frame); direct/default keeps Intel and is
#     fast. HEVC 1280x720 420f 10 frames is recorded as well: Apple's KBL HEVC hardware encoder is slow (~6-7 fps
#     steady) and on this host AppleGVAHEVCEncoder intermittently aborts in VTEncoderXPCService with
#     "[AppleGVAHEVC] Error: metalId for IG" (AVDDriver.cpp:252; KBL IG renderer 0x1080020 hits the assert when
#     VideoToolbox passes the IG's MetalRegistryID), after which VT falls back to Apple HEVC (SW) (hw=-1, ~4 fps,
#     deterministic 4525-byte stream). The abort can also race VideoToolbox's callback thread and segfault the
#     bench (figXPCMessageCopyCFDictionary, rc=139), so the HEVC case retries once on rc=139 and accepts either
#     hw=1 (>= 2 fps) or the recorded SW fallback (hw=-1/0, bytes > 0, identical bytes across modes).
# TCC/lock state is irrelevant (no screen capture, no UI automation).
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
PY=/usr/local/bin/python3; [ -x "$PY" ] || PY=python3
ROOT="${ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
RES="${RES:-$ROOT/auto/results/current}"
RUN_TIMEOUT="$ROOT/auto/bin/run_timeout.py"
BENCH="$ROOT/tmp/vt_codec_bench"
FORCE_DYLIB="$ROOT/tmp/nvmtl-force/libnvmtl_force.dylib"
PLUG=/Library/GPUBundles/NVMTLDriver.bundle
PBIN="$PLUG/Contents/MacOS/NVMTLDriver"
fail=0
mkdir -p "$RES"

pass() { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; fail=1; }

field() {  # field <key> <file>
  sed -n "s/.* $1=\([^ ]*\).*/\1/p" "$2" | tail -1
}
fps_ge() {  # fps_ge <value> <min>
  awk -v v="$1" -v m="$2" 'BEGIN { exit !(v != "" && v + 0 >= m + 0) }'
}

echo "== installed NVMTL plugin =="
shasum -a 256 "$PBIN" || fail=1
inst=$(shasum -a 256 "$PBIN" 2>/dev/null | awk '{print $1}')
stg=$(awk '{print $1}' "$ROOT/auto/staging/plugin/NVMTLDriver.sha256" 2>/dev/null)
if [ -n "$stg" ]; then
  if [ -n "$inst" ] && [ "$inst" = "$stg" ]; then pass "installed plugin matches the staged build"; else bad "installed plugin sha differs from staging ($inst vs $stg)"; fi
else
  kg=$(awk '/\.\/GPUBundles\/NVMTLDriver\.bundle\/Contents\/MacOS\/NVMTLDriver$/ {print $1}' "$ROOT/auto/known-good/latest/manifest.sha256" 2>/dev/null | head -1)
  if [ -n "$kg" ] && [ "$inst" = "$kg" ]; then pass "test-only job: installed plugin matches the known-good manifest ($kg)";
  else bad "installed plugin sha $inst matches neither staging nor known-good ($kg)"; fi
fi
if codesign --verify --deep --strict "$PLUG" 2>/dev/null; then pass "plugin codesign"; else bad "plugin codesign"; fi
strings -a "$PBIN" > "$RES/plugin-strings.txt" || true
for pat in \
  "nvdec: H.264 decoder NOT registered in %s (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
  "nvdec: HEVC decoder NOT registered in %s (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
  "nvdec: H.264 decoder %s in %s (VTRegisterVideoDecoderWithInfo -> %d, rating 1000, %s)" \
  "nvdec: HEVC decoder %s in %s (VTRegisterVideoDecoderWithInfo -> %d, rating 1000, %s)" \
  "nvenc: no encoder library for %s - H.264 encode stays on Apple's encoder" \
  "nvenc: no HEVC encoder library for %s - HEVC encode stays on Apple's encoder" \
  "NVMTL_NVDEC=1 opts in"; do
  if grep -F -q -- "$pat" "$RES/plugin-strings.txt"; then pass "plugin marker: $pat"; else bad "plugin marker missing: $pat"; fi
done
if grep -q "NVMTL_FLAVOR=release" "$RES/plugin-strings.txt" && ! grep -q "nvmtl-passtime-request" "$RES/plugin-strings.txt"; then
  pass "release build markers"
else bad "release build markers"; fi
if [ ! -f "$FORCE_DYLIB" ]; then
  "$PY" "$ROOT/scripts/nvmtl_run.py" --self-test >/dev/null 2>&1 || bad "cannot build tmp/nvmtl-force/libnvmtl_force.dylib"
fi
[ -f "$FORCE_DYLIB" ] || bad "missing $FORCE_DYLIB"

echo "== hostmem_probe + mtlprobe regression =="
if ROOT="$ROOT" RES="$RES" bash "$ROOT/scripts/hostmem_test.sh" > "$RES/hostmem_test.txt" 2>&1; then
  grep -E "^hostmem_probe: RESULT OK|^mtlprobe: RESULT OK|RESULT OK" "$RES/hostmem_test.txt" | tail -3 | sed 's/^/  /'
  pass "hostmem_test.sh"
else
  bad "hostmem_test.sh"; tail -15 "$RES/hostmem_test.txt" | sed 's/^/  /'
fi

echo "== VideoToolbox codec benchmark build =="
if [ ! -x "$BENCH" ] || [ "$ROOT/scripts/vt_codec_bench.swift" -nt "$BENCH" ]; then
  if swiftc -O -o "$BENCH" "$ROOT/scripts/vt_codec_bench.swift" > "$RES/vt_codec_bench.build.txt" 2>&1; then
    pass "built tmp/vt_codec_bench"
  else
    bad "swiftc vt_codec_bench.swift"; tail -20 "$RES/vt_codec_bench.build.txt" | sed 's/^/  /'
  fi
else
  pass "tmp/vt_codec_bench up to date"
fi
[ -x "$BENCH" ] || { echo "RESULT FAIL"; exit 1; }

echo "== fixtures =="
need_mp4() {  # need_mp4 <out.mp4> <W> <H> [<src_720p>]
  local out="$1" w="$2" h="$3"
  [ -s "$out" ] && return 0
  local bin="$ROOT/tmp/make_framecoded_video"
  if [ ! -x "$bin" ] || [ "$ROOT/scripts/make_framecoded_video.swift" -nt "$bin" ]; then
    swiftc -O -o "$bin" "$ROOT/scripts/make_framecoded_video.swift" || return 1
  fi
  "$bin" "$out" "$w" "$h" >/dev/null 2>&1 || return 1
}
is_hevc() { grep -a -q -e "hvc1" -e "hev1" "$1" 2>/dev/null; }
ensure_hevc() {  # ensure_hevc <tag> <src.mp4> <W> <H> <preset> <out.mp4>
  local tag="$1" src="$2" w="$3" h="$4" preset="$5" out="$6"
  if [ -s "$out" ] && is_hevc "$out"; then pass "$tag fixture ready ($(basename "$out"))"; return 0; fi
  [ -s "$src" ] || need_mp4 "$src" "$w" "$h" || { bad "$tag: cannot build source $src"; return 1; }
  rm -f "$out"
  "$PY" - "$src" "$out" "$preset" "$RES/avconvert-$tag.log" <<'PYAV'
import subprocess, sys
src, out, preset, logp = sys.argv[1:5]
try:
    r = subprocess.run(["/usr/bin/avconvert", "--source", src, "--preset", preset, "--output", out, "--replace"],
                       capture_output=True, text=True, timeout=300)
    open(logp, "w").write(r.stdout[-3000:] + "\n--- stderr ---\n" + r.stderr[-3000:])
    sys.exit(0 if r.returncode == 0 else 1)
except subprocess.TimeoutExpired:
    open(logp, "w").write("avconvert timed out after 300 s\n")
    sys.exit(2)
PYAV
  if [ $? = 0 ] && is_hevc "$out"; then pass "$tag fixture generated ($(basename "$out"))"; else bad "$tag: avconvert $preset failed"; return 1; fi
}
need_mp4 "$ROOT/tmp/framecoded.mp4" 1280 720 && pass "avc720 fixture ready" || bad "avc720 fixture"
need_mp4 "$ROOT/tmp/framecoded_1080.mp4" 1920 1080 && pass "avc1080 fixture ready" || bad "avc1080 fixture"
need_mp4 "$ROOT/tmp/framecoded_4k.mp4" 3840 2160 && pass "avc4k fixture ready" || bad "avc4k fixture"
ensure_hevc hevc720  "$ROOT/tmp/framecoded.mp4"      1280 720  PresetHEVCHighestQuality "$ROOT/tmp/framecoded_hevc_720.mp4"
ensure_hevc hevc1080 "$ROOT/tmp/framecoded_1080.mp4" 1920 1080 PresetHEVC1920x1080     "$ROOT/tmp/framecoded_hevc_1080.mp4"
ensure_hevc hevc4k   "$ROOT/tmp/framecoded_4k.mp4"   3840 2160 PresetHEVC3840x2160     "$ROOT/tmp/framecoded_hevc_4k.mp4"

BENCHLOG="$RES/nvcodec-bench.txt"
: > "$BENCHLOG"
record() { tee -a "$BENCHLOG"; }

# Run the benchmark directly (Intel/default Metal device; no NVMTL injection).
run_direct() {  # run_direct <outbase> <timeout> <args...>
  local out="$1" to="$2"; shift 2
  "$RUN_TIMEOUT" "$to" "$BENCH" "$@" > "$out" 2> "$out.stderr"
}
# Run with NVMTL forced as this process's only Metal device (the per-app injection mode) and its plugin log captured.
run_nvmtl() {  # run_nvmtl <tag> <outbase> <timeout> <extra env K=V...> -- <args...>
  local tag="$1" out="$2" to="$3"; shift 3
  local extra=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  local log="$RES/nvmtl-$tag.log" flog="$RES/force-$tag.log"
  rm -f "$log" "$flog"
  "$RUN_TIMEOUT" "$to" /usr/bin/env NVMTL_PROCESS_ENV=1 NVMTL_FORCE=1 NVMTL_BENCH_METAL=1 \
      NVMTL_LOG_PATH="$log" NVMTL_FORCE_LOG="$flog" DYLD_INSERT_LIBRARIES="$FORCE_DYLIB" \
      ${extra[@]+"${extra[@]}"} "$BENCH" "$@" > "$out" 2> "$out.stderr"
}
check_nvmtl_log_absent_codecs() {  # <tag> <outbase>
  local tag="$1"
  local out="$2"
  local log="$RES/nvmtl-$tag.log"
  for pat in \
    "nvdec: H.264 decoder NOT registered in vt_codec_bench (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
    "nvdec: HEVC decoder NOT registered in vt_codec_bench (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
    "nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder" \
    "nvenc: no HEVC encoder library for Graphics Device (NVK GP108-B) - HEVC encode stays on Apple's encoder"; do
    if grep -F -q -- "$pat" "$log"; then pass "$tag: log: $pat"; else bad "$tag: log missing: $pat"; fi
  done
  if grep -qE "decoder REGISTERED|encoder REGISTERED" "$log"; then bad "$tag: a codec was registered without NVMTL_NVDEC=1"; else pass "$tag: no NVIDIA codec registered (default)"; fi
  if grep -qF "METAL devices=1 [Graphics Device (NVMTL over" "$out"; then pass "$tag: NVMTL-only Metal device visible"; else bad "$tag: NVMTL device not the only Metal device"; fi
  if grep -Eq "nvd264|nvdhevc|nvdec-vt|StartSession" "$out.stderr"; then bad "$tag: NVIDIA decoder failure lines in stderr"; else pass "$tag: no NVDEC failure lines in stderr"; fi
}

echo "== VideoToolbox encoder list (Intel/default vs NVMTL-only) =="
run_direct "$RES/list-intel.txt" 60 list || bad "list (direct) rc=$?"
record < "$RES/list-intel.txt"
run_nvmtl list "$RES/list-nvmtl.txt" 60 -- list || bad "list (NVMTL) rc=$?"
record < "$RES/list-nvmtl.txt"
check_list() {  # <tag> <out>
  local tag="$1" out="$2"
  local n; n=$(sed -n 's/^ENCODERS_WITH_VIDEO //p' "$out" | tail -1)
  if [ -n "$n" ] && [ "$n" -ge 4 ]; then pass "$tag: $n video encoders listed"; else bad "$tag: ENCODERS_WITH_VIDEO missing/small ($n)"; fi
  if grep -qE '^ENCODER codec=avc1 .*name="Apple H\.264 \(HW\)".*hw=1' "$out"; then pass "$tag: Apple H.264 (HW) present"; else bad "$tag: Apple H.264 (HW) missing"; fi
  if grep -qE '^ENCODER codec=hvc1 .*name="Apple HEVC \(HW\)".*hw=1' "$out"; then pass "$tag: Apple HEVC (HW) present"; else bad "$tag: Apple HEVC (HW) missing"; fi
  if grep -qiE '^ENCODER .*(nvidia|nvenc|nvmtl|nvdec)' "$out"; then bad "$tag: an NVIDIA encoder is listed"; else pass "$tag: no NVIDIA encoder listed"; fi
  if grep -q '^HW_DECODE_SUPPORTED h264=1 hevc=1' "$out"; then pass "$tag: VideoToolbox reports HW decode support for H.264 and HEVC"; else bad "$tag: HW decode support missing"; fi
}
check_list "intel" "$RES/list-intel.txt"
check_list "NVMTL" "$RES/list-nvmtl.txt"
check_nvmtl_log_absent_codecs list "$RES/list-nvmtl.txt"

echo "== decode-only benchmark (AVAssetReader + VTDecompressionSession, BGRA output) =="
DECODE_OK=1
for spec in \
  "avc720:framecoded.mp4:avc1:1280x720:150:60" \
  "avc1080:framecoded_1080.mp4:avc1:1920x1080:150:50" \
  "avc4k:framecoded_4k.mp4:avc1:3840x2160:150:25" \
  "hevc720:framecoded_hevc_720.mp4:hvc1:1280x720:150:60" \
  "hevc1080:framecoded_hevc_1080.mp4:hvc1:1920x1080:150:50" \
  "hevc4k:framecoded_hevc_4k.mp4:hvc1:3840x2160:150:25"; do
  IFS=: read -r tag fname codec size nf minfps <<< "$spec"
  f="$ROOT/tmp/${fname}"
  if [ ! -s "$f" ]; then bad "decode $tag: fixture missing ($f)"; DECODE_OK=0; continue; fi
  di="$RES/dec-$tag-intel.txt"; dn="$RES/dec-$tag-nvmtl.txt"
  run_direct "$di" 120 decode "$f" "$nf"; ri=$?
  run_nvmtl "dec-$tag" "$dn" 120 -- decode "$f" "$nf"; rn=$?
  li=$(grep '^DECODE ' "$di" | tail -1); ln=$(grep '^DECODE ' "$dn" | tail -1)
  echo "  $tag intel: $li" | record
  echo "  $tag nvmtl: $ln" | record
  if [ "$ri" != 0 ]; then bad "decode $tag intel rc=$ri"; DECODE_OK=0; fi
  if [ "$rn" != 0 ]; then bad "decode $tag nvmtl rc=$rn"; DECODE_OK=0; fi
  rx="^DECODE file=$fname codec=$codec size=$size out=BGRA hw=1 frames=$nf "
  if printf '%s\n' "$li" | grep -qE "$rx"; then :; else bad "decode $tag intel line mismatch (hw/format/frames)"; DECODE_OK=0; fi
  if printf '%s\n' "$ln" | grep -qE "$rx"; then :; else bad "decode $tag nvmtl line mismatch (hw/format/frames)"; DECODE_OK=0; fi
  fpi=$(field fps "$di"); fpn=$(field fps "$dn")
  if fps_ge "$fpi" "$minfps"; then pass "decode $tag intel ${fpi} fps >= ${minfps} (hw decoder)"; else bad "decode $tag intel fps $fpi < $minfps"; DECODE_OK=0; fi
  if fps_ge "$fpn" "$minfps"; then pass "decode $tag nvmtl ${fpn} fps >= ${minfps} (hw decoder)"; else bad "decode $tag nvmtl fps $fpn < $minfps"; DECODE_OK=0; fi
  ci=$(field checksum "$di"); cn=$(field checksum "$dn")
  if [ -n "$ci" ] && [ "$ci" = "$cn" ]; then pass "decode $tag frame checksum identical ($ci)"; else bad "decode $tag checksum differs intel=$ci nvmtl=$cn"; DECODE_OK=0; fi
  if grep -Eq "nvd264|nvdhevc|nvdec-vt|StartSession" "$di.stderr" "$dn.stderr"; then bad "decode $tag NVIDIA decoder failure lines in stderr"; DECODE_OK=0; fi
  log="$RES/nvmtl-dec-$tag.log"
  for pat in \
    "nvdec: H.264 decoder NOT registered in vt_codec_bench (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
    "nvdec: HEVC decoder NOT registered in vt_codec_bench (NVMTL_NVDEC=1 opts in: the 387 RM has no NVDEC class/engine)" \
    "nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder" \
    "nvenc: no HEVC encoder library for Graphics Device (NVK GP108-B) - HEVC encode stays on Apple's encoder"; do
    if grep -F -q -- "$pat" "$log"; then :; else bad "decode $tag: NVMTL log missing: $pat"; DECODE_OK=0; fi
  done
  if grep -qF "METAL devices=1 [Graphics Device (NVMTL over" "$dn"; then :; else bad "decode $tag: NVMTL device not the only Metal device"; DECODE_OK=0; fi
done
[ "$DECODE_OK" = 1 ] && pass "all decode cases: Apple HW decoder, identical frames, default NVDEC/NVENC fallback"

echo "== NVMTL_NVDEC=1 opt-in control (registers, tries nvd264, falls back to Apple HW decoder) =="
if [ -s "$ROOT/tmp/framecoded.mp4" ]; then
  run_direct "$RES/dec-opt-default.txt" 90 decode "$ROOT/tmp/framecoded.mp4" 60
  cdef=$(field checksum "$RES/dec-opt-default.txt")
  run_nvmtl opt-in "$RES/dec-opt-nvmtl.txt" 120 NVMTL_NVDEC=1 -- decode "$ROOT/tmp/framecoded.mp4" 60; rco=$?
  echo "  opt-in nvmtl: $(grep '^DECODE ' "$RES/dec-opt-nvmtl.txt" | tail -1)" | record
  if [ "$rco" = 0 ]; then pass "opt-in decode completed (rc=0)"; else bad "opt-in decode rc=$rco"; fi
  if grep -qE "^DECODE file=framecoded\.mp4 codec=avc1 size=1280x720 out=BGRA hw=1 frames=60 " "$RES/dec-opt-nvmtl.txt"; then pass "opt-in decode used Apple HW decoder (hw=1, 60 frames)"; else bad "opt-in decode line mismatch"; fi
  copt=$(field checksum "$RES/dec-opt-nvmtl.txt")
  if [ -n "$cdef" ] && [ "$cdef" = "$copt" ]; then pass "opt-in fallback decoded identical frames ($cdef)"; else bad "opt-in checksum differs default=$cdef opt-in=$copt"; fi
  if grep -qF "nvdec: H.264 decoder REGISTERED in vt_codec_bench" "$RES/nvmtl-opt-in.log"; then pass "opt-in log: H.264 decoder REGISTERED"; else bad "opt-in log: H.264 decoder not REGISTERED"; fi
  if grep -qF "nvdec: HEVC decoder REGISTERED in vt_codec_bench" "$RES/nvmtl-opt-in.log"; then pass "opt-in log: HEVC decoder REGISTERED"; else bad "opt-in log: HEVC decoder not REGISTERED"; fi
  if grep -qE "nvd264: no NVDEC class in classlist|StartSession: engine open failed" "$RES/dec-opt-nvmtl.txt.stderr"; then pass "opt-in tried NVDEC and was refused by the 387 RM (falls back to Apple)"; else bad "opt-in: expected nvd264 refusal diagnostic on stderr"; fi
else
  bad "opt-in control: framecoded.mp4 missing"
fi

echo "== encode-only benchmark (VTCompressionSession, Apple encoders) =="
ENC_OK=1
check_encode_line() {  # check_encode_line <tag> <out> <codec> <in> <size> <frames> <min_steady>
  local tag="$1" out="$2" codec="$3" inp="$4" size="$5" nf="$6" minst="$7"
  local line; line=$(grep '^ENCODE ' "$out" | tail -1)
  if printf '%s\n' "$line" | grep -qE "^ENCODE codec=$codec in=$inp size=$size hw=1 frames=$nf "; then :; else bad "$tag: line mismatch ($line)"; ENC_OK=0; return 1; fi
  local sf; sf=$(field steady_fps "$out")
  if fps_ge "$sf" "$minst"; then pass "$tag: steady ${sf} fps >= ${minst} (hw encoder)"; else bad "$tag: steady fps $sf < $minst"; ENC_OK=0; fi
  local bytes; bytes=$(field bytes "$out")
  if [ -n "$bytes" ] && [ "$bytes" -gt 0 ]; then :; else bad "$tag: no encoded bytes"; ENC_OK=0; fi
  return 0
}
# H.264 from NV12 (native encoder input): must be fast in both modes.
run_direct "$RES/enc-h264-nv12-intel.txt" 180 encode h264 1280 720 30 420f; r1=$?
run_nvmtl enc-h264-nv12 "$RES/enc-h264-nv12-nvmtl.txt" 180 -- encode h264 1280 720 30 420f; r2=$?
echo "  h264 nv12 intel: $(grep '^ENCODE ' "$RES/enc-h264-nv12-intel.txt" | tail -1)" | record
echo "  h264 nv12 nvmtl: $(grep '^ENCODE ' "$RES/enc-h264-nv12-nvmtl.txt" | tail -1)" | record
[ "$r1" = 0 ] || { bad "encode h264/nv12 intel rc=$r1"; ENC_OK=0; }
[ "$r2" = 0 ] || { bad "encode h264/nv12 nvmtl rc=$r2"; ENC_OK=0; }
check_encode_line "encode h264/nv12 intel" "$RES/enc-h264-nv12-intel.txt" h264 420f 1280x720 30 100
check_encode_line "encode h264/nv12 nvmtl" "$RES/enc-h264-nv12-nvmtl.txt" h264 420f 1280x720 30 100
si=$(field steady_fps "$RES/enc-h264-nv12-intel.txt"); sn=$(field steady_fps "$RES/enc-h264-nv12-nvmtl.txt")
if awk -v a="$sn" -v b="$si" 'BEGIN { exit !(b > 0 && a >= 0.5 * b) }'; then pass "encode h264/nv12: NVMTL-only steady >= 0.5x intel ($sn vs $si)"; else bad "encode h264/nv12: NVMTL-only steady $sn < 0.5x intel $si"; ENC_OK=0; fi
for pat in "nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder" \
           "nvenc: no HEVC encoder library for Graphics Device (NVK GP108-B) - HEVC encode stays on Apple's encoder"; do
  if grep -F -q -- "$pat" "$RES/nvmtl-enc-h264-nv12.log"; then :; else bad "encode h264/nv12: NVMTL log missing: $pat"; ENC_OK=0; fi
done
if grep -qF "nvenc: H.264 encoder REGISTERED" "$RES/nvmtl-enc-h264-nv12.log"; then bad "encode h264/nv12: NVENC was registered"; ENC_OK=0; else pass "encode h264/nv12: no NVENC registered (Apple encoder used)"; fi

# H.264 from BGRA: VideoToolbox converts via the process Metal device. Direct/default keeps Intel (fast); with
# NVMTL-only the conversion runs through NVK: one-time NVK pipeline setup on the first frame + slower steady rate.
# Still hardware-encoded and realtime-capable for 720p; recorded rather than required to match Intel.
run_direct "$RES/enc-h264-bgra-intel.txt" 180 encode h264 1280 720 30 bgra; r3=$?
run_nvmtl enc-h264-bgra "$RES/enc-h264-bgra-nvmtl.txt" 180 -- encode h264 1280 720 30 bgra; r4=$?
echo "  h264 bgra intel: $(grep '^ENCODE ' "$RES/enc-h264-bgra-intel.txt" | tail -1)" | record
echo "  h264 bgra nvmtl: $(grep '^ENCODE ' "$RES/enc-h264-bgra-nvmtl.txt" | tail -1)" | record
[ "$r3" = 0 ] || { bad "encode h264/bgra intel rc=$r3"; ENC_OK=0; }
[ "$r4" = 0 ] || { bad "encode h264/bgra nvmtl rc=$r4"; ENC_OK=0; }
check_encode_line "encode h264/bgra intel" "$RES/enc-h264-bgra-intel.txt" h264 bgra 1280x720 30 80
check_encode_line "encode h264/bgra nvmtl" "$RES/enc-h264-bgra-nvmtl.txt" h264 bgra 1280x720 30 20
f1=$(field ms_first "$RES/enc-h264-bgra-intel.txt"); f2=$(field ms_first "$RES/enc-h264-bgra-nvmtl.txt")
echo "  note: BGRA encode first-frame ms: intel=$f1 nvmtl=$f2 (VideoToolbox BGRA->NV12 conversion uses the process Metal device; feed NV12 or keep Intel visible to avoid NVK conversion)" | record
if grep -F -q "nvenc: no encoder library for Graphics Device (NVK GP108-B) - H.264 encode stays on Apple's encoder" "$RES/nvmtl-enc-h264-bgra.log"; then :; else bad "encode h264/bgra: NVMTL log missing NVENC fallback marker"; ENC_OK=0; fi

# HEVC 1280x720 from NV12: Apple's KBL HEVC hardware encoder is slow (~6-7 fps steady) when available, but on this
# host AppleGVAHEVCEncoder intermittently aborts in VTEncoderXPCService with "[AppleGVAHEVC] Error: metalId for IG"
# (AVDDriver.cpp:252: KBL IG renderer 0x1080020 hits the assert when VideoToolbox passes the IG's MetalRegistryID);
# VT then falls back to Apple HEVC (SW) (hw=-1, ~4 fps, deterministic 4525-byte stream). While the XPC service aborts
# mid-create, VideoToolbox's callback thread can also segfault the client (figXPCMessageCopyCFDictionary, rc=139).
# So this case is recorded: hw=1 must reach >= 2 fps, and hw=-1/0 is accepted only as a completed software fallback
# (10 frames, bytes > 0), with identical bytes when both modes use the same encoder. NVENC involvement is forbidden
# in every mode.
run_hevc_case() {  # <intel|nvmtl> <outbase>
  local tag="$1" out="$2" attempt rc line
  for attempt in 1 2; do
    if [ "$tag" = intel ]; then
      run_direct "$out" 180 encode hevc 1280 720 10 420f; rc=$?
    else
      run_nvmtl enc-hevc-nv12 "$out" 180 -- encode hevc 1280 720 10 420f; rc=$?
    fi
    line=$(grep '^ENCODE ' "$out" 2>/dev/null | tail -1)
    if [ "$rc" = 0 ] && [ -n "$line" ]; then return 0; fi
    if [ "$rc" = 139 ] && [ "$attempt" = 1 ]; then
      echo "  note: encode hevc/$tag: vt_codec_bench crashed (rc=139, VideoToolbox XPC abort race) - retrying once" | record
      continue
    fi
    echo "  note: encode hevc/$tag: rc=$rc line='${line}'" | record
    return 1
  done
  return 1
}
check_hevc_line() {  # <tag> <out>; sets HEVC_HW and HEVC_BYTES
  local tag="$1" out="$2" line hw sf bytes
  HEVC_HW=bad; HEVC_BYTES=0
  line=$(grep '^ENCODE ' "$out" 2>/dev/null | tail -1)
  if ! printf '%s\n' "$line" | grep -qE '^ENCODE codec=hevc in=420f size=1280x720 hw=(-1|0|1) frames=10 '; then
    bad "$tag: line mismatch ($line)"; ENC_OK=0; return 1
  fi
  hw=$(printf '%s\n' "$line" | sed -E -n 's/.* hw=(-1|0|1) .*/\1/p')
  bytes=$(field bytes "$out"); sf=$(field steady_fps "$out")
  HEVC_HW="$hw"; HEVC_BYTES="${bytes:-0}"
  if [ -n "$bytes" ] && [ "$bytes" -gt 0 ]; then :; else bad "$tag: no encoded bytes"; ENC_OK=0; fi
  if [ "$hw" = 1 ]; then
    if fps_ge "$sf" 2; then pass "$tag: steady ${sf} fps >= 2 (Apple HEVC HW encoder)"; else bad "$tag: steady fps $sf < 2"; ENC_OK=0; fi
  else
    pass "$tag: AppleGVAHEVC HW encoder unavailable on this host - VT fell back to Apple HEVC (SW) (hw=$hw, steady ${sf} fps, bytes=$bytes; known metalId-for-IG host issue)"
  fi
  return 0
}
if run_hevc_case intel "$RES/enc-hevc-nv12-intel.txt"; then :; else bad "encode hevc/nv12 intel failed (rc/crash)"; ENC_OK=0; fi
if run_hevc_case nvmtl "$RES/enc-hevc-nv12-nvmtl.txt"; then :; else bad "encode hevc/nv12 nvmtl failed (rc/crash)"; ENC_OK=0; fi
echo "  hevc nv12 intel: $(grep '^ENCODE ' "$RES/enc-hevc-nv12-intel.txt" 2>/dev/null | tail -1)" | record
echo "  hevc nv12 nvmtl: $(grep '^ENCODE ' "$RES/enc-hevc-nv12-nvmtl.txt" 2>/dev/null | tail -1)" | record
HEVC_HWI=bad; HEVC_BYTESI=0; HEVC_HWN=bad; HEVC_BYTESN=0
if [ -s "$RES/enc-hevc-nv12-intel.txt" ]; then
  if check_hevc_line "encode hevc/nv12 intel" "$RES/enc-hevc-nv12-intel.txt"; then HEVC_HWI="$HEVC_HW"; HEVC_BYTESI="$HEVC_BYTES"; fi
fi
if [ -s "$RES/enc-hevc-nv12-nvmtl.txt" ]; then
  if check_hevc_line "encode hevc/nv12 nvmtl" "$RES/enc-hevc-nv12-nvmtl.txt"; then HEVC_HWN="$HEVC_HW"; HEVC_BYTESN="$HEVC_BYTES"; fi
fi
if [ "$HEVC_HWI" != bad ] && [ "$HEVC_HWN" != bad ]; then
  if [ "$HEVC_HWI" = "$HEVC_HWN" ]; then
    if [ "$HEVC_BYTESI" = "$HEVC_BYTESN" ]; then
      pass "encode hevc/nv12: identical output bytes across modes (hw=$HEVC_HWI, $HEVC_BYTESI bytes)"
    else
      bad "encode hevc/nv12: bytes differ intel=$HEVC_BYTESI nvmtl=$HEVC_BYTESN (hw=$HEVC_HWI)"; ENC_OK=0
    fi
  else
    echo "  note: encode hevc/nv12: mode hardware differs (intel hw=$HEVC_HWI vs nvmtl hw=$HEVC_HWN); host encoder availability varies per session - recorded" | record
  fi
fi
if grep -F -q "nvenc: no HEVC encoder library for Graphics Device (NVK GP108-B) - HEVC encode stays on Apple's encoder" "$RES/nvmtl-enc-hevc-nv12.log"; then :; else bad "encode hevc/nv12: NVMTL log missing HEVC NVENC fallback marker"; ENC_OK=0; fi
if grep -qF "nvenc: HEVC encoder REGISTERED" "$RES/nvmtl-enc-hevc-nv12.log"; then bad "encode hevc/nv12: NVENC was registered"; ENC_OK=0; else pass "encode hevc/nv12: no NVENC registered (Apple encoder used)"; fi
[ "$ENC_OK" = 1 ] && pass "all encode cases: Apple encoders used (H.264 HW; HEVC HW or recorded host SW fallback), no NVIDIA encoder registered"

echo "== summary =="
echo "decode: Apple hardware decoder (VTDecompressionSession hw=1): H.264/HEVC 720p/1080p/4K bit-identical with and without NVMTL; NVDEC opt-in registers but the 387 RM refuses it and VT falls back. See $BENCHLOG"
echo "encode: Apple encoders (VTCompressionSession): H.264 HW hw=1 both modes (NV12 ~same with NVMTL; BGRA conversion pays NVK cost when NVMTL is the only Metal device); HEVC is Apple HEVC (HW) ~6-7 fps when available, else the host AppleGVAHEVC metalId-for-IG assert makes VT fall back to Apple HEVC (SW) ~4 fps (hw=-1); no NVENC library on GP108."
if [ "$fail" = 0 ]; then echo "RESULT OK"; exit 0; fi
echo "RESULT FAIL"; exit 1
