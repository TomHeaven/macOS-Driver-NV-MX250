#!/usr/bin/env python3
"""Per-call render-thread timing of PowerPoint's slideshow under NVMTL (video texture bind + present period).

Injects tmp/video_settex_probe.dylib (built from scripts/video_settex_probe.m) into PowerPoint with nvmtl_force and
parses the probe log: the 1280x720 video setFragmentTexture duration (the call NVMTL_SURFIN_DEFER moves off the
render thread) and the waitUntilScheduled-to-waitUntilScheduled present period. LOCKED console is fine: playback is
detected from the NVMTL video census (slideshow-scale passes/readbacks/uploads), as in video_telemetry.py.

Usage: video_settex_timing.py --name default --outdir DIR [--env NVMTL_SURFIN_DEFER=0] [--seconds 10]
Exit 0 when playback was observed and >= 20 video binds were measured.
"""
import argparse, json, os, re, statistics, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ppt_video_order as pvo

PPSX = os.path.join(ROOT, "tmp", "ppt_video_barcode.ppsx")
PROBE_SRC = os.path.join(ROOT, "scripts", "video_settex_probe.m")
PROBE_DYLIB = os.path.join(ROOT, "tmp", "video_settex_probe.dylib")

def ensure_probe():
    if (not os.path.exists(PROBE_DYLIB) or os.path.getmtime(PROBE_DYLIB) < os.path.getmtime(PROBE_SRC)):
        subprocess.run(["xcrun", "clang", "-arch", "x86_64", "-dynamiclib", "-fobjc-arc", "-fblocks",
                        "-framework", "Foundation", "-framework", "Metal", "-o", PROBE_DYLIB, PROBE_SRC], check=True)
        subprocess.run(["codesign", "--force", "-s", "-", PROBE_DYLIB], check=True)
        subprocess.run(["codesign", "-v", "--strict", PROBE_DYLIB], check=True)
    if not os.path.exists(pvo.FORCE_DYLIB):
        raise SystemExit("nvmtl_force dylib missing: %s" % pvo.FORCE_DYLIB)
    return PROBE_DYLIB

def playback_seen(path):
    try:
        txt = open(path, errors="replace").read()
    except OSError:
        return False
    for m in re.finditer(r"video census [0-9.]+s:.*?passes (\d+)\b.*?readbacks (\d+)\b.*?uploads (\d+)\b", txt):
        if int(m.group(1)) >= 300 and (int(m.group(2)) >= 10 or int(m.group(3)) >= 10):
            return True
    return False

def parse_log(path):
    recs = []
    try:
        for l in open(path, errors="replace"):
            q = l.split()
            if len(q) < 2: continue
            try: t = int(q[0])
            except ValueError: continue
            recs.append((t, q[1], q[2:]))
    except OSError:
        return None
    if not recs: return None
    arm = next((r[0] for r in recs if r[1] == "ARM"), recs[0][0])
    # skip the first 2 s after arming (startup passes and the first video frame's initial upload)
    sel = [r for r in recs if r[0] >= arm + 2 * 10**9]
    if len(sel) < 20: sel = recs
    vid, oth, wse = [], [], []
    for t, k, a in sel:
        if k == "SETFTEX" and len(a) >= 3:
            try: dur = float(a[-1])
            except ValueError: continue
            (vid if a[1] == "1280x720" else oth).append(dur)
        elif k == "WSE" and len(a) >= 2:
            wse.append(t)
    def stats(v):
        if not v: return {"n": 0}
        s = sorted(v)
        return {"n": len(v), "median_us": round(statistics.median(v), 1),
                "p90_us": round(s[int(0.9 * (len(s) - 1))], 1), "max_us": round(s[-1], 1),
                "over1ms": sum(1 for x in v if x > 1000.0)}
    per = [(wse[i + 1] - wse[i]) / 1e6 for i in range(len(wse) - 1) if wse[i + 1] > wse[i]]
    out = {"video_1280x720": stats(vid), "other": stats(oth),
           "present": {"n": len(per), "period_median_ms": round(statistics.median(per), 2) if per else None,
                       "fps": round(1000.0 / statistics.median(per), 2) if per else None,
                       "period_p90_ms": round(sorted(per)[int(0.9 * (len(per) - 1))], 2) if per else None}}
    return out

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="default")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--seconds", type=float, default=10.0)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--playback-timeout", type=float, default=100.0)
    ap.add_argument("--settle-timeout", type=float, default=20.0)
    ap.add_argument("--load-threshold", type=float, default=25.0)
    a = ap.parse_args()
    out = os.path.join(os.path.abspath(a.outdir), a.name); os.makedirs(out, exist_ok=True)
    os.makedirs(pvo.CONTAINER_TMP, exist_ok=True)
    pvo.ensure_tools()
    probe = ensure_probe()
    settle = {"ok": True, "skipped": True}
    if a.settle_timeout > 0:
        settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
        print("settle:", json.dumps(settle), flush=True)
    base = {"NVMTL_PROCESS_ENV": "1", "NVMTL_FORCE": "1"}
    for kv in a.env:
        k, _, v = kv.partition("="); base[k] = v
    res = {"name": a.name, "seconds": a.seconds, "settle": settle,
           "env": {k: v for k, v in base.items() if k != "DYLD_INSERT_LIBRARIES"}}
    attempts = []
    ok = None
    for attempt_n in range(1, max(1, a.attempts) + 1):
        pvo.kill_ppt()
        tag = "vst_%s_a%d_%d" % (a.name, attempt_n, os.getpid())
        fp = os.path.join(pvo.CONTAINER_TMP, tag + ".probe.log")
        clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
        for f in (fp, clog):
            try: os.unlink(f)
            except FileNotFoundError: pass
        e2 = dict(base)
        e2["DYLD_INSERT_LIBRARIES"] = pvo.FORCE_DYLIB + ":" + probe
        e2["FP_LOG"] = fp; e2["NVMTL_LOG_PATH"] = clog
        err = os.path.join(out, "ppt-stderr.txt"); stdout = os.path.join(out, "ppt-stdout.txt")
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
        at = {"attempt": attempt_n, "pid": pid, "playback": False, "playback_detect_s": None}
        attempts.append(at)
        if not pid: break
        t0 = time.time(); detected = None
        while time.time() - t0 < a.playback_timeout:
            if playback_seen(clog) and os.path.exists(fp) and os.path.getsize(fp) > 0:
                detected = round(time.time() - t0, 1); break
            time.sleep(0.5)
        at["playback"] = detected is not None; at["playback_detect_s"] = detected
        if detected is None:
            for src, dst in ((clog, os.path.join(out, "failed_attempt_%d.nvmtl.log" % attempt_n)),
                             (fp, os.path.join(out, "failed_attempt_%d.probe.log" % attempt_n))):
                if os.path.exists(src):
                    try: os.replace(src, dst)
                    except OSError: pass
            pvo.kill_ppt()
            if attempt_n < a.attempts:
                time.sleep(2.0); continue
            break
        ok = at
        time.sleep(2.0)
        time.sleep(a.seconds)
        pvo.kill_ppt()
        for src, dst in ((fp, os.path.join(out, "probe.log")), (clog, os.path.join(out, "nvmtl.log"))):
            if os.path.exists(src):
                try: os.replace(src, dst)
                except OSError: pass
        res.update(parse_log(os.path.join(out, "probe.log")) or {})
        res["pid"] = pid
        break
    res["attempts"] = attempts
    res["playback"] = ok is not None
    res["playback_detect_s"] = ok["playback_detect_s"] if ok else None
    with open(os.path.join(out, "summary.json"), "w") as f: json.dump(res, f, indent=1)
    print(json.dumps({k: res.get(k) for k in ("name", "playback", "playback_detect_s", "video_1280x720", "other", "present")}, ensure_ascii=False))
    return 0 if ok is not None and res.get("video_1280x720", {}).get("n", 0) >= 20 else 1

if __name__ == "__main__":
    sys.exit(main())
