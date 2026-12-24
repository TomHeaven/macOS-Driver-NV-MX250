#!/usr/bin/env python3
"""High-rate PowerPoint video frame-pacing benchmark (line B-1 observability).

Measures the real on-screen video frame cadence using tools/screencap (small-region barcode strip, ~80 Hz via tools/screencap_barcode.py)
on tmp/ppt_video_barcode.ppsx (copy of the user's deck; never touches the original) and, per configuration,
records:
  - frame pacing: distinct frames/s, timeline fps, presentation-interval P50/P95/P99, skipped frames,
    intervals > 2 frame periods (stutter events), backward old-frame jumps;
  - PowerPoint CPU% (delta of process CPU time) sampled during playback;
  - NVAccel PerformanceStatistics: GPU Core/Device Utilization %, VRAM, temperature (max over samples);
  - NVMTL log census: submissions, submit-ahead parts, pipeline-state frees, pipeline key lines,
    tex uploads, image reads, surface-in/out counts and times.

Configurations are launched exactly like scripts/ppt_video_order.py (open -na PowerPoint with NVMTL_* env and the
nvmtl_force dylib for NVMTL runs; no inject for the Intel baseline). A configuration with no playback is retried
(load can still be high after a fresh boot) and the failed attempt is kept for diagnosis.

Exit 0 if every requested config produced a valid in-order playback sample (no backward jumps).
"""
import argparse, json, os, re, shutil, statistics, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import ppt_video_order as pvo
import screencap_barcode as sb
import screencap_io as sc

PPSX = os.path.join(TMP, "ppt_video_barcode.ppsx")
WINDOWED = False
NF = 680

DEFAULT_CONFIGS = [
    # name, injected, extra env
    ("nvmtl",       True,  {}),
    ("intel",       False, {}),
]

def ensure_tools():
    # Screen capture is unified on the stable tools/screencap helper (no per-test recompiled capture binaries).
    return pvo.ensure_tools()

def ps_cpu_time(pid):
    r = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True)
    s = r.stdout.strip()
    if not s: return None
    try:
        parts = s.replace("-", ":").split(":")
        if len(parts) == 3:
            return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])
        if len(parts) == 2:
            return int(parts[0]) * 60 + float(parts[1])
        return float(parts[0])
    except ValueError:
        return None

def gpu_stats():
    r = subprocess.run(["ioreg", "-r", "-c", "NVAccel", "-l", "-w", "0"], capture_output=True, text=True)
    out = {}
    for line in r.stdout.splitlines():
        if "PerformanceStatistics" not in line or "PerformanceStatisticsAccum" in line: continue
        for key, rx in (("gpu_core_util", r'"GPU Core Utilization %"=(\d+)'),
                        ("device_util", r'"Device Utilization %"=(\d+)'),
                        ("vram_used", r'"vramUsedBytes"=(\d+)'),
                        ("temp_c", r'"Temperature\(C\)"=(\d+)')):
            m = re.search(rx, line)
            if m:
                v = int(m.group(1))
                if v > out.get(key, -1): out[key] = v
        if out: break
    return out

def analyze_tsv(path):
    rows = []
    with open(path) as f:
        next(f)
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) < 6: continue
            rows.append((float(p[0]), int(p[1]), float(p[2])))
    valid = [(t / 1000.0, idx) for (t, idx, cap) in rows if 0 <= idx < NF]
    trans = []   # (t, idx) each time the displayed barcode changes to a new frame index
    prev = None
    for t, idx in valid:
        if idx != prev:
            trans.append((t, idx))
            prev = idx
    res = {"samples": len(rows), "valid": len(valid), "transitions": len(trans),
           "avg_cap_ms": round(statistics.mean([c for (_, _, c) in rows]), 2) if rows else 0.0,
           "max_cap_ms": round(max([c for (_, _, c) in rows]), 2) if rows else 0.0,
           "first": None, "last": None, "distinct_fps": 0.0, "timeline_fps": 0.0,
           "interval_p50_ms": None, "interval_p95_ms": None, "interval_p99_ms": None, "interval_max_ms": None,
           "skipped_frames": 0, "stutter_gt66ms": 0, "backward_jumps": [], "stalls": []}
    if len(trans) < 10:
        return res
    t0, i0 = trans[0]; t1, i1 = trans[-1]
    dur = t1 - t0
    res.update({"first": [round(t0, 3), i0], "last": [round(t1, 3), i1]})
    if dur > 0:
        res["distinct_fps"] = round((len(trans) - 1) / dur, 2)
        res["timeline_fps"] = round((i1 - i0) / dur, 2)
    dts = []; skips = 0; stut = 0
    for k in range(1, len(trans)):
        dt = trans[k][0] - trans[k - 1][0]; di = trans[k][1] - trans[k - 1][1]
        if di < -2:
            res["backward_jumps"].append({"t": round(trans[k][0], 3), "from": trans[k - 1][1],
                                          "to": trans[k][1], "dt": round(dt, 3)})
        elif di > 0:
            dts.append(dt * 1000.0)
            exp = 30.0 * dt
            if di > exp + 1.5:
                skips += int(round(di - exp))
            if dt > 0.066:
                stut += 1
            if di == 0 and dt > 0.4 and trans[k][1] < NF - 1:
                res["stalls"].append({"t": round(trans[k][0], 3), "idx": trans[k][1], "dt": round(dt, 3)})
    if dts:
        dts_sorted = sorted(dts)
        def pct(p):
            k = min(len(dts_sorted) - 1, max(0, int(round((len(dts_sorted) - 1) * p))))
            return round(dts_sorted[k], 1)
        res.update({"interval_p50_ms": pct(0.50), "interval_p95_ms": pct(0.95), "interval_p99_ms": pct(0.99),
                    "interval_max_ms": round(dts_sorted[-1], 1), "skipped_frames": skips, "stutter_gt66ms": stut})
    return res

# A private buffer of >= 1 MiB that cannot get VRAM may fall back to system memory under a STABLE GPU address
# through the sparse-bind path (res3). Linear buffers are safe there and the path is designed for exactly this;
# only tiled/optimal images in system memory fault the GPU. Keep this fallback out of the error count (and report
# it separately); image spills/refusals and every other buffer/heap refusal remain errors.
NVMTL_RES3_SYSMEM_RE = re.compile(
    r"vk: private buffer of \d+ bytes REFUSED VRAM .*-> system memory under a stable address \(res3\):")

def nvmtl_spill_or_refusal_lines(log):
    """Lines in an NVMTL log showing a real VRAM refusal or spill (the benign res3 buffer fallback is excluded)."""
    out = []
    for l in log.splitlines():
        if NVMTL_RES3_SYSMEM_RE.search(l):
            continue
        if re.search(r"REFUSED VRAM|SPILLED to system memory|system-memory spill REFUSED|soft VRAM gate", l):
            out.append(l)
    return out

def parse_nvmtl_log(path):
    res = {}
    if not os.path.exists(path): return res
    try:
        lines = open(path, errors="replace").read().splitlines()
    except OSError:
        return res
    res["lines"] = len(lines)
    res["pipeline_key_lines"] = sum(1 for l in lines if "pipeline key:" in l)
    res["surface_in"] = sum(1 for l in lines if "G13 surface-in #" in l)
    res["surface_out"] = sum(1 for l in lines if "G13 surface-out #" in l)
    out_ms = [float(m.group(1)) for l in lines for m in [re.search(r"surface-out #[^:]*: .*?, ([0-9.]+) ms", l)] if m]
    res["surface_out_total_ms"] = round(sum(out_ms), 2); res["surface_out_max_ms"] = round(max(out_ms), 2) if out_ms else 0.0
    census = [l for l in lines if "submit census over" in l]
    if census:
        m = re.search(r"submit census over (\d+) submissions - (.*)", census[-1])
        if m:
            res["submissions"] = int(m.group(1))
            res["submission_breakdown"] = {}
            for k, v in re.findall(r"([^=,]+)=(\d+)", m.group(2)):
                res["submission_breakdown"][k.strip()] = int(v)
            res["census_count"] = len(census)
    gs = [int(m.group(1)) for l in lines for m in [re.search(r"G-SUB (\d+) parts submitted ahead", l)] if m]
    res["gsub_ahead_max_logged"] = max(gs) if gs else 0
    pf = [int(m.group(1)) for l in lines for m in [re.search(r"psofree: (\d+) pipeline", l)] if m]
    res["psofree_max_logged"] = max(pf) if pf else 0
    res["nvk_submits"] = max([int(m.group(1)) for l in lines for m in [re.search(r"NVK async submits (\d+)", l)] if m] or [0])
    # A refused 4 KB host-pointer import is a benign fallback to the copied path (seen with PowerPoint's windowed
    # slideshow UI); keep it out of the error count but report it separately.
    benign = "vkAllocateMemory refused the imported host pointer"
    res["host_import_refused"] = sum(1 for l in lines if benign in l)
    res["private_buf_sysmem_res3"] = sum(1 for l in lines if NVMTL_RES3_SYSMEM_RE.search(l))
    res["errors"] = sum(1 for l in lines if re.search(r"FAILED|refused|REFUSED|DEVICE_LOST|SPILLED", l)
                         and benign not in l and not NVMTL_RES3_SYSMEM_RE.search(l))
    return res

def window_info(pid):
    """Parse tmp/wincheck output into (screen, windows). Bounds are in display points, pixels in display pixels."""
    r = subprocess.run([os.path.join(TMP, "wincheck"), str(pid)], capture_output=True, text=True)
    screen = {}; wins = []
    for line in r.stdout.splitlines():
        if line.startswith("screen "):
            for tok in line.split():
                if "=" in tok:
                    k, _, v = tok.partition("=")
                    try: screen[k] = float(v)
                    except ValueError: pass
        elif line.startswith("window id="):
            d = {}
            for tok in line.split():
                if "=" in tok:
                    k, _, v = tok.partition("="); d[k] = v
            wins.append(d)
    return screen, wins


def windowed_video_rect(pid, wid, probe_raw):
    """Derive the slideshow window's video rectangle (in display pixels) for a non-fullscreen ("browsed by an
    individual", windowed) PowerPoint show. The slide is aspect-fitted inside the window content area below the
    title bar; the video is full-bleed on the slide. Returns (video_rect, diagnostics) or (None, diag)."""
    screen, wins = window_info(pid)
    w = next((x for x in wins if x.get("id") == str(wid)), None)
    if w is None or not screen:
        return None, {"error": "window not found", "wins": len(wins)}
    # CGWindowBounds / wincheck are in display points; screencap raw frames are in native display pixels (HiDPI 2x).
    # wincheck's pxw/pxh come from CGDisplayPixelsWide (logical width), so take the true pixel mode from screencap.
    info = sb.display_info()
    bx0, by0, bw0, bh0 = info["bounds"]
    pw, ph = info["mode_px"]
    sx = pw / bw0 if bw0 else 1.0
    sy = ph / bh0 if bh0 else 1.0
    try:
        wx = (float(w["x"]) - bx0) * sx; wy = (float(w["y"]) - by0) * sy
        ww = float(w["w"]) * sx; wh = float(w["h"]) * sy
    except (KeyError, ValueError):
        return None, {"error": "bad window bounds", "win": w}
    # One full-display frame locates where the light window chrome (title bar) ends: the first row whose median
    # brightness across the window width is dark is the start of the content area (black letterbox or slide).
    content_top = wy + 56.0  # fallback: 28 pt title bar at 2x
    r = sc.capture(count=1, out=probe_raw, quiet=True)
    if r.get("rc") == 0 and os.path.exists(probe_raw):
        try:
            fr = next(sc.iter_raw(probe_raw))
            W, H, bpr, d = fr["w"], fr["h"], fr["bpr"], fr["data"]
            xs = [int(round(x)) for x in (wx + ww * (i / 24.0) for i in range(4, 21))]
            y0 = max(0, int(round(wy)) + 1); y1 = min(H - 1, int(round(wy + wh)) - 1)
            for y in range(y0, y1 + 1):
                vals = []
                for x in xs:
                    if 0 <= x < W:
                        p = y * bpr + x * 4
                        vals.append((d[p] + d[p + 1] + d[p + 2]) / 3.0)
                if len(vals) >= 8:
                    vals.sort()
                    if vals[len(vals) // 2] < 190.0:
                        content_top = float(y); break
        except Exception:
            pass
    bottom = wy + wh
    cw = max(1.0, ww); ch = max(1.0, bottom - content_top)
    if cw / ch >= 16.0 / 9.0:
        vh = ch; vw = vh * 16.0 / 9.0; vx = wx + (cw - vw) / 2.0; vy = content_top
    else:
        vw = cw; vh = vw * 9.0 / 16.0; vx = wx; vy = content_top + (ch - vh) / 2.0
    diag = {"window_pts": [float(w["x"]), float(w["y"]), float(w["w"]), float(w["h"])],
            "screen_pts": [bw0, bh0], "screen_px": [pw, ph],
            "content_top_px": content_top, "video_rect_px": [round(vx, 1), round(vy, 1), round(vw, 1), round(vh, 1)],
            "scale": [round(sx, 3), round(sy, 3)]}
    return (vx, vy, vw, vh), diag


def run_attempt(cfg, seconds, outroot, attempt_n):
    name, inject, env = cfg
    attempt_dir = os.path.join(outroot, name, "attempt_%d" % attempt_n)
    os.makedirs(attempt_dir, exist_ok=True)
    pvo.kill_ppt()
    tag = "nvdiag_pace_%s_a%d_%d" % (name.replace("/", "_"), attempt_n, os.getpid())
    clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
    cforce = os.path.join(pvo.CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try: os.unlink(f)
        except FileNotFoundError: pass
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    if inject:
        envs["DYLD_INSERT_LIBRARIES"] = pvo.FORCE_DYLIB
        envs["NVMTL_FORCE"] = "1"
    envs.update(env)
    stderr_path = os.path.join(attempt_dir, "ppt-stderr.txt")
    cmd = ["open", "-na", pvo.PPT]
    for k, v in envs.items(): cmd += ["--env", "%s=%s" % (k, v)]
    cmd += ["--stderr", stderr_path, "--stdout", os.path.join(attempt_dir, "ppt-stdout.txt"), PPSX]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode: print("open failed:", r.stderr, flush=True)
    time.sleep(0.8)
    pid = None
    for _ in range(25):
        ps = subprocess.run(["pgrep", "-x", "Microsoft PowerPoint"], capture_output=True, text=True).stdout.split()
        if ps: pid = int(ps[-1]); break
        time.sleep(0.4)
    res = {"name": name, "attempt": attempt_n, "inject": inject, "env": env, "pid": pid, "pass": False}
    if not pid:
        res["error"] = "PowerPoint did not start"
        return res
    t_start = time.time()
    # Wait for the slideshow window (like ppt_video_order.run_attempt)
    wid = None
    while time.time() - t_start < 30.0:
        wins = pvo.winlist(pvo.WK, pid) if hasattr(pvo, "WK") else []
        if not wins:
            rr = subprocess.run([os.path.join(TMP, "wincheck"), str(pid)], capture_output=True, text=True)
            wins = []
            for line in rr.stdout.splitlines():
                if line.startswith("window id="):
                    d = {}
                    for tok in line.split():
                        if "=" in tok:
                            k, _, v = tok.partition("="); d[k] = v
                    wins.append(d)
        cand = [w for w in wins if int(w.get("onscreen", "0")) == 1 and int(w.get("w", "0")) >= 1000 and int(w.get("h", "0")) >= 700]
        if cand: wid = cand[0]["id"]; break
        time.sleep(0.4)
    res["wid"] = wid
    # Foreground the slideshow (LaunchServices activation, no AppleEvents): the capture reads the visible display.
    if wid: subprocess.run(["open", "-a", pvo.PPT], capture_output=True); time.sleep(0.4)
    video_rect = None
    if WINDOWED and wid:
        for _ in range(10):
            video_rect, diag = windowed_video_rect(pid, wid, os.path.join(attempt_dir, "winprobe.raw"))
            res["window_geometry"] = diag
            if video_rect: break
            time.sleep(0.3)
        if not video_rect:
            res["error"] = "windowed slideshow video rect not found"
            print("FAIL: %s" % res["error"], flush=True)
    # Sample CPU/GPU while tools/screencap_barcode captures the barcode panel.
    tsv = os.path.join(attempt_dir, "vidpace.tsv")
    dumpdir = os.path.join(attempt_dir, "jumps"); os.makedirs(dumpdir, exist_ok=True)
    samples = {"cpu_pct": [], "gpu_core_util": [], "device_util": [], "vram_used": [], "temp_c": []}
    stop = threading.Event()
    def sampler():
        cpu_prev = ps_cpu_time(pid); w_prev = time.time()
        while not stop.is_set():
            time.sleep(0.5)
            if stop.is_set(): break
            cpu = ps_cpu_time(pid); w = time.time()
            if cpu is not None and cpu_prev is not None and w - w_prev > 0.1:
                samples["cpu_pct"].append(round(100.0 * (cpu - cpu_prev) / (w - w_prev), 1))
                cpu_prev = cpu; w_prev = w
            g = gpu_stats()
            for k, dst in (("gpu_core_util", "gpu_core_util"), ("device_util", "device_util"),
                           ("vram_used", "vram_used"), ("temp_c", "temp_c")):
                if k in g: samples[dst].append(g[k])
    th = threading.Thread(target=sampler, daemon=True); th.start()
    vp = sb.sample(seconds=seconds, fps=80.0, tsv=tsv, dumpdir=dumpdir, video_rect=video_rect)
    stop.set(); th.join(timeout=2.0)
    res["vidpace"] = vp.get("stdout", "")
    if vp.get("rc") == 3:
        res["tcc_denied"] = True
        res["error"] = "TCC_DENIED: Screen Recording permission missing for tools/screencap"
        print("TCC_SKIP: " + res["error"], flush=True)
    pacing = analyze_tsv(tsv) if os.path.exists(tsv) else {}
    res.update(pacing)
    res["cpu_pct_mean"] = round(statistics.mean(samples["cpu_pct"]), 1) if samples["cpu_pct"] else None
    res["cpu_pct_max"] = round(max(samples["cpu_pct"]), 1) if samples["cpu_pct"] else None
    for k in ("gpu_core_util", "device_util", "vram_used", "temp_c"):
        res[k + "_max"] = max(samples[k]) if samples[k] else None
    pvo.kill_ppt()
    for src, dst in ((clog, os.path.join(attempt_dir, "nvmtl.log")), (cforce, os.path.join(attempt_dir, "nvforce.log"))):
        if os.path.exists(src):
            try: os.replace(src, dst)
            except OSError: pass
    res["nvmtl"] = parse_nvmtl_log(os.path.join(attempt_dir, "nvmtl.log")) if inject else {}
    res["stderr_nvdec"] = 0
    res["stderr_nvdec_registered"] = 0
    res["perfsub_count"] = 0
    res["perfsub_max_gap_ms"] = None
    if os.path.exists(stderr_path):
        try:
            gaps = []
            for l in open(stderr_path, errors="replace"):
                if re.search(r"nvd264|nvdec-vt", l): res["stderr_nvdec"] += 1
                if re.search(r"NVMTL: nvdec: .*decoder REGISTERED|NVMTL: nvdec: .*registered", l): res["stderr_nvdec_registered"] += 1
                m = re.search(r"^PERFSUB .*? gap ([0-9.]+)", l)
                if m:
                    res["perfsub_count"] += 1
                    g = float(m.group(1))
                    if g < 1e9: gaps.append(g)
            if gaps: res["perfsub_max_gap_ms"] = round(max(gaps) / 1000.0, 1)
        except OSError:
            pass
    res["pass"] = (not res.get("tcc_denied") and res.get("backward_jumps") == [] and res.get("transitions", 0) >= 10 and
                   res.get("last") is not None and res["last"][1] >= 150)
    return res

def main():
    global PPSX
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="pace")
    ap.add_argument("--seconds", type=float, default=16.0)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--settle-timeout", type=float, default=120.0)
    ap.add_argument("--load-threshold", type=float, default=16.0)
    ap.add_argument("--config", action="append", default=[], help="name:inject(0/1):K=V,K=V (repeatable; default nvmtl/intel)")
    ap.add_argument("--no-settle", action="store_true")
    ap.add_argument("--ppsx", default=PPSX, help="barcode slideshow to launch (default tmp/ppt_video_barcode.ppsx)")
    ap.add_argument("--windowed", action="store_true",
                    help="the deck opens in a non-fullscreen slideshow window (browsed by an individual); locate the "
                         "window and sample the barcode through the window's video rectangle instead of fullscreen")
    a = ap.parse_args()
    global WINDOWED
    WINDOWED = bool(a.windowed)
    PPSX = a.ppsx
    if not os.path.exists(PPSX):
        print("FAIL: ppsx not found: %s" % PPSX, flush=True); return 6
    os.makedirs(pvo.CONTAINER_TMP, exist_ok=True)
    ensure_tools()
    cfgs = []
    for spec in a.config:
        parts = spec.split(":", 2)
        name = parts[0]; inject = parts[1] != "0" if len(parts) > 1 else True
        env = {}
        if len(parts) > 2 and parts[2]:
            for kv in parts[2].split(","):
                k, _, v = kv.partition("="); env[k] = v
        cfgs.append((name, inject, env))
    if not cfgs:
        cfgs = list(DEFAULT_CONFIGS)
    out = os.path.join(a.outdir, a.name); os.makedirs(out, exist_ok=True)
    if pvo.screen_locked():
        print("LOCKED_SKIP: the console session's screen is locked (CGSSessionScreenIsLocked=Yes); on-screen barcode capture cannot see the slideshow", flush=True)
        with open(os.path.join(out, "summary.json"), "w") as f:
            json.dump({"name": a.name, "seconds": a.seconds, "locked": True, "configs": []}, f, indent=1)
        return 4
    settle = {"ok": True, "skipped": True}
    if not a.no_settle:
        settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
        print("settle:", json.dumps(settle), flush=True)
    summary = {"name": a.name, "seconds": a.seconds, "settle": settle, "configs": []}
    all_ok = True
    for cfg in cfgs:
        attempts = []
        final = None
        for n in range(1, max(1, a.attempts) + 1):
            r = run_attempt(cfg, a.seconds, out, n)
            attempts.append({k: r.get(k) for k in ("attempt", "pass", "transitions", "distinct_fps", "timeline_fps",
                                                    "interval_p95_ms", "backward_jumps", "last")})
            print(json.dumps({k: r.get(k) for k in ("name", "attempt", "pass", "valid", "transitions", "distinct_fps",
                                                    "timeline_fps", "interval_p50_ms", "interval_p95_ms", "interval_p99_ms",
                                                    "interval_max_ms", "skipped_frames", "stutter_gt66ms", "backward_jumps",
                                                    "cpu_pct_mean", "cpu_pct_max", "gpu_core_util_max", "temp_c_max",
                                                    "vram_used_max", "first", "last", "stderr_nvdec", "stderr_nvdec_registered",
                                                    "perfsub_count", "perfsub_max_gap_ms")}, ensure_ascii=False), flush=True)
            final = r
            if r.get("pass") or r.get("tcc_denied") or n == a.attempts: break
            time.sleep(3.0)
            if not a.no_settle:
                pvo.wait_for_settle(min(30.0, a.settle_timeout), a.load_threshold)
        final["attempts"] = attempts
        final["config"] = {"name": cfg[0], "inject": cfg[1], "env": cfg[2]}
        summary["configs"].append(final)
        if not final.get("pass"): all_ok = False
    with open(os.path.join(out, "summary.json"), "w") as f: json.dump(summary, f, indent=1)
    if any(c.get("tcc_denied") for c in summary["configs"]):
        print("TCC_SKIP: one or more configurations could not capture (grant Screen Recording to tools/screencap)", flush=True)
        print("RESULT SKIP", flush=True)
        return 3
    print("RESULT %s" % ("OK" if all_ok else "FAIL"), flush=True)
    return 0 if all_ok else 1

if __name__ == "__main__":
    sys.exit(main())
