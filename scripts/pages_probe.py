#!/usr/bin/env python3
"""Full-screen PowerPoint slide-switch latency probe (TODO 2c.6).

Launches a slideshow-first copy of the user's deck (tmp/ppt_pages_probe.ppsx, built by
scripts/make_pages_probe_ppsx.py: each slide carries a small uniquely coloured marker rectangle and an automatic
advance timer advTm), captures the marker region through the stable tools/ScreenCap.app helper at a high rate,
maps each frame's marker colour to a slide index and reports per-slide dwell and switch-gap times.

No UI automation / AppleEvents: slide advancement is driven by the deck's own timings. A switch that takes 2-3 s
(early driver builds) shows up as dwell ~= advTm + 2..3 s; a fast switch is dwell ~= advTm + a few tens of ms.

Exit 0 if at least --min-transitions slide changes were observed; rc 3 = TCC_DENIED, rc 4 = LOCKED_SKIP.
"""
import argparse, json, os, shutil, statistics, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import ppt_video_order as pvo
import screencap_io as sc
import screencap_barcode as sb
from make_pages_probe_ppsx import PALETTE, build as build_ppsx, OUT_DEFAULT as PPSX_DEFAULT, SRC_DEFAULT

PPT = pvo.PPT
CONTAINER_TMP = pvo.CONTAINER_TMP

def hex_to_rgb(h):
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))
PAL_RGB = [hex_to_rgb(h) for h in PALETTE]

def marker_rect_pts(info):
    """Screen rect (display points) around the marker rectangle centre on slide coords (0.5in, 0.5in) 1in square."""
    bx, by, bw, bh = info["bounds"]
    pw, ph = info["mode_px"]
    sx, sy = pw / bw if bw else 2.0, ph / bh if bh else 2.0   # pixels per point
    sld_w, sld_h = 12192000.0, 6858000.0
    sw = float(pw)
    sh = sw * sld_h / sld_w
    if sh > ph:
        sh = float(ph); sw = sh * sld_w / sld_h
    top = (ph - sh) / 2.0
    mx = (457200.0 + 914400.0 / 2.0) / sld_w * sw
    my = top + (457200.0 + 914400.0 / 2.0) / sld_h * sh
    half = 16.0   # 32x32 px patch
    return (bx + (mx - half) / sx, by + (my - half) / sy, 2 * half / sx, 2 * half / sy)

def classify_rgb(r, g, b):
    best, bd = -1, 1e9
    for i, (pr, pg, pb) in enumerate(PAL_RGB):
        d = (r - pr) ** 2 + (g - pg) ** 2 + (b - pb) ** 2
        if d < bd:
            bd, best = d, i
    return (best, bd ** 0.5)

def frame_rgb(data, W, H, bpr):
    n = r = g = b = 0
    for y in range(0, H, 2):
        base = y * bpr
        for x in range(0, W, 2):
            p = base + x * 4
            b += data[p]; g += data[p + 1]; r += data[p + 2]
            n += 1
    if not n:
        return 0, 0, 0
    return r / n, g / n, b / n

def run_once(a, outdir):
    os.makedirs(outdir, exist_ok=True)
    pvo.kill_ppt()
    ppsx = a.ppsx
    tag = "nvdiag_pages_%s_%d" % (a.name.replace("/", "_"), os.getpid())
    clog = os.path.join(CONTAINER_TMP, tag + ".nvmtl.log"); cforce = os.path.join(CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try: os.unlink(f)
        except FileNotFoundError: pass
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    if a.inject:
        envs["DYLD_INSERT_LIBRARIES"] = pvo.FORCE_DYLIB
        envs["NVMTL_FORCE"] = "1"
    for kv in a.env:
        k, _, v = kv.partition("="); envs[k] = v
    cmd = ["open", "-na", PPT]
    for k, v in envs.items():
        cmd += ["--env", "%s=%s" % (k, v)]
    cmd += ["--stdout", os.path.join(outdir, "ppt-stdout.txt"), "--stderr", os.path.join(outdir, "ppt-stderr.txt"), ppsx]
    r = pvo.sh(cmd)
    if r.returncode:
        print("open failed:", r.stderr, flush=True)
    time.sleep(0.6)
    pid = None
    for _ in range(25):
        p = pvo.sh(["pgrep", "-x", "Microsoft PowerPoint"]).stdout.strip().split()
        if p: pid = int(p[-1]); break
        time.sleep(0.4)
    wk = pvo.ensure_tools()
    wid = None; wins = []; t0 = time.time()
    while time.time() - t0 < 45.0 and pid:
        wins = pvo.winlist(wk, pid)
        cand = [w for w in wins if int(w.get("onscreen", "0")) == 1 and int(w.get("w", "0")) >= 1000 and int(w.get("h", "0")) >= 700]
        if cand: wid = cand[0]["id"]; break
        time.sleep(0.25)
    if pid and wid:
        pvo.sh(["open", "-a", PPT]); time.sleep(0.15)
    info = sb.display_info()
    rect = marker_rect_pts(info)
    raw = os.path.join(outdir, "capture.raw")
    cap = sc.capture(seconds=a.seconds, fps=a.fps, rect=rect, out=raw, quiet=True)
    if cap["rc"] != 0:
        pvo.kill_ppt()
        return {"rc": cap["rc"], "stderr": cap.get("stderr", ""), "pid": pid, "wid": wid, "tcc_denied": cap["rc"] == 3}
    frames = []
    for fr in sc.iter_raw(raw):
        t_ms = fr["t_ns"] / 1e6
        r_, g_, b_ = frame_rgb(fr["data"], fr["w"], fr["h"], fr["bpr"])
        idx, dist = classify_rgb(r_, g_, b_)
        if dist > 90.0:
            idx = -1
        frames.append((t_ms, idx, round(dist, 1)))
    try: os.unlink(raw)
    except OSError: pass
    pvo.kill_ppt()
    for src, dst in ((clog, os.path.join(outdir, "nvmtl.log")), (cforce, os.path.join(outdir, "nvforce.log"))):
        if os.path.exists(src):
            try: os.replace(src, dst)
            except OSError: pass
    with open(os.path.join(outdir, "frames.tsv"), "w") as f:
        f.write("t_ms\tidx\tdist\n")
        for t, i, d in frames:
            f.write("%.2f\t%d\t%.1f\n" % (t, i, d))
    # Runs of stable valid colours.
    runs = []
    cur = None; start = None; last = None
    for t, idx, _ in frames:
        if idx < 0:
            continue
        if idx != cur:
            if cur is not None:
                runs.append({"idx": cur, "start": start, "end": last})
            cur, start = idx, t
        last = t
    if cur is not None:
        runs.append({"idx": cur, "start": start, "end": last})
    # Collapse repeated runs of the same index separated by invalid frames.
    merged = []
    for rn in runs:
        if merged and merged[-1]["idx"] == rn["idx"]:
            merged[-1]["end"] = rn["end"]
        else:
            merged.append(dict(rn))
    trans = []
    for k in range(1, len(merged)):
        a0, b0 = merged[k - 1], merged[k]
        dwell = b0["start"] - a0["start"]
        gap = b0["start"] - a0["end"]
        trans.append({"from": a0["idx"], "to": b0["idx"], "dwell_ms": round(dwell, 1), "gap_ms": round(gap, 1),
                      "at_ms": round(b0["start"], 1), "blank_ms": round(gap - (a0["end"] - a0["start"]), 1)})
    dwells = [x["dwell_ms"] for x in trans]
    gaps = [x["gap_ms"] for x in trans]
    summary = {
        "name": a.name, "inject": a.inject, "pid": pid, "wid": wid, "seconds": a.seconds, "fps": a.fps,
        "adv_ms": a.adv_ms, "frames": len(frames), "valid_frames": sum(1 for f in frames if f[1] >= 0),
        "slides_seen": [rn["idx"] for rn in merged], "transitions": trans,
        "n_transitions": len(trans),
        "dwell_median_ms": round(statistics.median(dwells), 1) if dwells else None,
        "dwell_p90_ms": round(sorted(dwells)[int(0.9 * (len(dwells) - 1))], 1) if dwells else None,
        "dwell_max_ms": round(max(dwells), 1) if dwells else None,
        "gap_median_ms": round(statistics.median(gaps), 1) if gaps else None,
        "switch_median_ms": round(statistics.median(dwells) - a.adv_ms, 1) if dwells else None,
        "switch_max_ms": round(max(dwells) - a.adv_ms, 1) if dwells else None,
        "stderr_stats": {"lines": sum(1 for _ in open(os.path.join(outdir, "ppt-stderr.txt"), errors="replace"))
                         if os.path.exists(os.path.join(outdir, "ppt-stderr.txt")) else 0},
    }
    with open(os.path.join(outdir, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    return summary

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--seconds", type=float, default=30.0)
    ap.add_argument("--fps", type=float, default=80.0)
    ap.add_argument("--adv-ms", type=int, default=250)
    ap.add_argument("--slides", type=int, default=10)
    ap.add_argument("--ppsx", default=PPSX_DEFAULT)
    ap.add_argument("--no-inject", action="store_true")
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--min-transitions", type=int, default=4)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--settle-timeout", type=float, default=90.0)
    ap.add_argument("--load-threshold", type=float, default=16.0)
    a = ap.parse_args()
    a.inject = not a.no_inject
    os.makedirs(CONTAINER_TMP, exist_ok=True)
    if pvo.screen_locked():
        print("LOCKED_SKIP: the console session's screen is locked (CGSSessionScreenIsLocked=Yes)")
        return 4
    if not sc.preflight():
        print("TCC_SKIP: Screen Recording permission missing for tools/screencap")
        return 3
    os.makedirs(os.path.dirname(os.path.abspath(a.ppsx)) or ".", exist_ok=True)
    if not os.path.exists(a.ppsx) or os.path.getmtime(a.ppsx) < os.path.getmtime(os.path.join(ROOT, "scripts", "make_pages_probe_ppsx.py")):
        build_ppsx(SRC_DEFAULT, a.ppsx, a.slides, a.adv_ms)
    settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
    print("settle:", json.dumps(settle), flush=True)
    final = None; rc = 0
    for n in range(1, max(1, a.attempts) + 1):
        out = os.path.join(a.outdir, "attempt_%d" % n)
        r = run_once(a, out)
        if r.get("tcc_denied"):
            print("TCC_SKIP: Screen Recording permission missing for tools/screencap", flush=True)
            return 3
        if "n_transitions" in r:
            print(json.dumps({k: r[k] for k in ("name", "adv_ms", "slides_seen", "n_transitions", "dwell_median_ms",
                                                 "dwell_p90_ms", "dwell_max_ms", "gap_median_ms",
                                                 "switch_median_ms", "switch_max_ms")}, ensure_ascii=False), flush=True)
            final = r
            if r["n_transitions"] >= a.min_transitions:
                rc = 0; break
            # Not enough transitions: maybe the slideshow had not started yet; retry once.
            rc = 5
        else:
            print("attempt %d failed rc=%s %s" % (n, r.get("rc"), r.get("stderr", "")), flush=True)
            rc = 5
    if final:
        with open(os.path.join(a.outdir, "summary.json"), "w") as f:
            json.dump(final, f, indent=1)
        for t in final.get("transitions", []):
            print("  transition", json.dumps(t), flush=True)
    if rc == 0:
        print("RESULT OK")
    else:
        print("RESULT FAIL rc=%d" % rc)
    return rc

if __name__ == "__main__":
    sys.exit(main())
