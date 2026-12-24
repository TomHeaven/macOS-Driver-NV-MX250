#!/usr/bin/env python3
"""Capture-free PowerPoint barcode-video telemetry: NVMTL log census + CPU/GPU sampling.

Launches Microsoft PowerPoint on tmp/ppt_video_barcode.ppsx with the nvmtl_force dylib (or without it for the
Intel baseline), foregrounds the slideshow through LaunchServices, waits until the slideshow is actually playing
(a 2 s NVMTL video census reports slideshow-scale passes/readbacks/uploads; this works with a locked screen, where
window on-screen flags and screen capture cannot see the slideshow), samples CPU/GPU for --seconds, kills PowerPoint,
and parses the NVMTL log (pipeline cache hits/misses, video-path census, submit/buffer census, NVDEC lines) and
stderr. A cold PowerPoint start under post-boot load can take 30-60 s, so an attempt that never starts playing is
retried once.

Usage:
    python3 scripts/video_telemetry.py --name nvmtl --seconds 10 --outdir DIR [--env K=V ...] [--no-inject]
Exit 0 when playback was detected and sampled; 1 otherwise (summary.json is written either way).
"""
import argparse, json, os, re, statistics, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ppt_video_order as pvo
import video_pace_bench as vpb

PPSX = os.path.join(ROOT, "tmp", "ppt_video_barcode.ppsx")

def playback_seen(path):
    """True once a 2 s video census reports slideshow-scale work (editor/idle windows have passes < 300)."""
    try:
        txt = open(path, errors="replace").read()
    except OSError:
        return False
    for m in re.finditer(r"video census [0-9.]+s:.*?passes (\d+)\b.*?readbacks (\d+)\b.*?uploads (\d+)\b", txt):
        passes, rb, up = int(m.group(1)), int(m.group(2)), int(m.group(3))
        if passes >= 300 and (rb >= 10 or up >= 10):
            return True
    return False

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="nvmtl")
    ap.add_argument("--seconds", type=float, default=10.0)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--no-inject", action="store_true")
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--playback-timeout", type=float, default=90.0)
    ap.add_argument("--settle-timeout", type=float, default=20.0)
    ap.add_argument("--load-threshold", type=float, default=25.0)
    a = ap.parse_args()
    out = os.path.join(os.path.abspath(a.outdir), a.name); os.makedirs(out, exist_ok=True)
    os.makedirs(pvo.CONTAINER_TMP, exist_ok=True)
    pvo.ensure_tools()
    settle = {"ok": True, "skipped": True}
    if a.settle_timeout > 0:
        settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
        print("settle:", json.dumps(settle), flush=True)
    envs = {"NVMTL_PROCESS_ENV": "1"}
    if not a.no_inject:
        envs["DYLD_INSERT_LIBRARIES"] = pvo.FORCE_DYLIB
        envs["NVMTL_FORCE"] = "1"
    for kv in a.env:
        k, _, v = kv.partition("="); envs[k] = v
    res = {"name": a.name, "seconds": a.seconds, "settle": settle,
           "env": {k: v for k, v in envs.items() if k != "DYLD_INSERT_LIBRARIES"}}
    attempts = []
    ok_attempt = None
    for attempt_n in range(1, max(1, a.attempts) + 1):
        pvo.kill_ppt()
        tag = "nvdiag_tele_%s_a%d_%d" % (a.name.replace("/", "_"), attempt_n, os.getpid())
        clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
        cforce = os.path.join(pvo.CONTAINER_TMP, tag + ".nvforce.log")
        for f in (clog, cforce):
            try: os.unlink(f)
            except FileNotFoundError: pass
        err = os.path.join(out, "ppt-stderr.txt")
        stdout = os.path.join(out, "ppt-stdout.txt")
        e2 = dict(envs); e2["NVMTL_LOG_PATH"] = clog; e2["NVMTL_FORCE_LOG"] = cforce
        cmd = ["open", "-na", pvo.PPT]
        for k, v in e2.items(): cmd += ["--env", "%s=%s" % (k, v)]
        cmd += ["--stderr", err, "--stdout", stdout, PPSX]
        subprocess.run(cmd, capture_output=True, text=True)
        time.sleep(0.8)
        pid = None
        for _ in range(25):
            p = pvo.sh(["pgrep", "-x", "Microsoft PowerPoint"]).stdout.split()
            if p: pid = int(p[-1]); break
            time.sleep(0.4)
        at = {"attempt": attempt_n, "pid": pid, "wid": None, "playback": False, "playback_detect_s": None}
        attempts.append(at)
        if not pid:
            at["error"] = "PowerPoint did not start"
            break
        t0 = time.time(); wid = None; activated = False; detected = None
        while time.time() - t0 < a.playback_timeout:
            if not wid:
                wins = pvo.winlist(pvo.ensure_tools(), pid)
                big = [w for w in wins if int(w.get("w", "0")) >= 1000 and int(w.get("h", "0")) >= 700]
                onscr = [w for w in big if int(w.get("onscreen", "0")) == 1]
                cand = onscr or big
                if cand:
                    wid = cand[0]["id"]; at["wid"] = wid
                    if not activated:
                        pvo.sh(["open", "-a", pvo.PPT]); activated = True
                        time.sleep(0.3)
            if playback_seen(clog):
                detected = round(time.time() - t0, 1)
                break
            time.sleep(0.5)
        at["playback"] = detected is not None
        at["playback_detect_s"] = detected
        if detected is None:
            for src, dst in ((clog, os.path.join(out, "failed_attempt_%d.nvmtl.log" % attempt_n)),
                             (err, os.path.join(out, "failed_attempt_%d-stderr.txt" % attempt_n))):
                if os.path.exists(src):
                    try: os.replace(src, dst)
                    except OSError: pass
            pvo.kill_ppt()
            if attempt_n < a.attempts:
                time.sleep(2.0)
                continue
            break
        ok_attempt = at
        samples = {"cpu_pct": [], "gpu_core_util": [], "device_util": [], "vram_used": [], "temp_c": []}
        stop = threading.Event()
        def sampler():
            cpu_prev = vpb.ps_cpu_time(pid); w_prev = time.time()
            while not stop.is_set():
                time.sleep(0.5)
                if stop.is_set(): break
                cpu = vpb.ps_cpu_time(pid); w = time.time()
                if cpu is not None and cpu_prev is not None and w - w_prev > 0.1:
                    samples["cpu_pct"].append(round(100.0 * (cpu - cpu_prev) / (w - w_prev), 1))
                    cpu_prev = cpu; w_prev = w
                g = vpb.gpu_stats()
                for k in ("gpu_core_util", "device_util", "vram_used", "temp_c"):
                    if k in g: samples[k].append(g[k])
        th = threading.Thread(target=sampler, daemon=True); th.start()
        time.sleep(a.seconds)
        stop.set(); th.join(timeout=2.0)
        pvo.kill_ppt()
        logdst = os.path.join(out, "nvmtl.log")
        for src, dst in ((clog, logdst), (cforce, os.path.join(out, "nvforce.log"))):
            if os.path.exists(src):
                try: os.replace(src, dst)
                except OSError: pass
        res["pid"] = pid; res["wid"] = wid
        res["cpu_pct_mean"] = round(statistics.mean(samples["cpu_pct"]), 1) if samples["cpu_pct"] else None
        res["cpu_pct_max"] = round(max(samples["cpu_pct"]), 1) if samples["cpu_pct"] else None
        for k in ("gpu_core_util", "device_util", "vram_used", "temp_c"):
            res[k + "_max"] = max(samples[k]) if samples[k] else None
        break
    res["attempts"] = attempts
    res["playback"] = ok_attempt is not None
    res["playback_detect_s"] = ok_attempt["playback_detect_s"] if ok_attempt else None
    res["attempt"] = ok_attempt["attempt"] if ok_attempt else (attempts[-1]["attempt"] if attempts else 0)
    if ok_attempt is None:
        res["pid"] = attempts[-1].get("pid") if attempts else None
        res["wid"] = attempts[-1].get("wid") if attempts else None
        res["error"] = "slideshow playback was not detected within %.0f s x %d attempt(s)" % (a.playback_timeout, len(attempts))
        res["nvmtl"] = {}
        with open(os.path.join(out, "summary.json"), "w") as f: json.dump(res, f, indent=1)
        print(json.dumps({k: res.get(k) for k in ("name", "pid", "wid", "seconds", "playback", "attempts", "error")}, ensure_ascii=False))
        return 1
    logdst = os.path.join(out, "nvmtl.log")
    err = os.path.join(out, "ppt-stderr.txt")
    res["nvmtl"] = vpb.parse_nvmtl_log(logdst)
    txt = open(logdst, errors="replace").read() if os.path.exists(logdst) else ""
    res["lines"] = len(txt.splitlines())
    res["pipeline_cache_on"] = "pipeline cache: ON" in txt
    res["pipeline_cache_off"] = "pipeline cache: OFF" in txt
    hits = [int(m.group(1)) for m in re.finditer(r"pipeline cache: (\d+) hits, (\d+) misses", txt)]
    misses = [int(m.group(2)) for m in re.finditer(r"pipeline cache: (\d+) hits, (\d+) misses", txt)]
    entries = [int(m.group(3)) for m in re.finditer(r"pipeline cache: (\d+) hits, (\d+) misses, (\d+) entries", txt)]
    res["pipeline_cache_hits_max"] = max(hits) if hits else 0
    res["pipeline_cache_misses_max"] = max(misses) if misses else 0
    res["pipeline_cache_entries_max"] = max(entries) if entries else 0
    res["pipeline_key_lines"] = sum(1 for l in txt.splitlines() if "pipeline key:" in l)
    vcs = [l.split("NVMTL: ", 1)[-1] for l in txt.splitlines() if "video census " in l]
    res["video_census_lines"] = len(vcs)
    res["video_census_last"] = vcs[-1] if vcs else None
    res["not_registered"] = len(re.findall(r"nvdec: .*decoder NOT registered", txt))
    res["registered"] = len(re.findall(r"nvdec: .*decoder REGISTERED", txt))
    res["errors"] = sum(1 for l in txt.splitlines() if re.search(r"FAILED|REFUSED|DEVICE_LOST|pipeline FAILED", l))
    res["nvd264_stderr"] = 0; res["vt_session_stderr"] = 0; res["perfsub"] = 0
    if os.path.exists(err):
        for l in open(err, errors="replace"):
            if re.search(r"nvd264|nvdhevc|nvdec-vt|no NVDEC class", l): res["nvd264_stderr"] += 1
            if "StartSession" in l or "CreateInstance" in l: res["vt_session_stderr"] += 1
            if l.startswith("PERFSUB"): res["perfsub"] += 1
    with open(os.path.join(out, "summary.json"), "w") as f: json.dump(res, f, indent=1)
    print(json.dumps({k: res.get(k) for k in ("name", "pid", "wid", "seconds", "playback", "playback_detect_s", "attempt",
          "cpu_pct_mean", "cpu_pct_max", "gpu_core_util_max",
          "pipeline_cache_on", "pipeline_cache_off", "pipeline_cache_hits_max", "pipeline_cache_misses_max",
          "pipeline_cache_entries_max", "pipeline_key_lines", "video_census_lines", "lines", "not_registered", "registered",
          "errors", "nvd264_stderr", "vt_session_stderr", "perfsub", "nvmtl")}, ensure_ascii=False))
    if res["video_census_last"]: print("census:", res["video_census_last"])
    return 0

if __name__ == "__main__":
    sys.exit(main())
