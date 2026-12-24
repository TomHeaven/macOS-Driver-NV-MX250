#!/usr/bin/env python3
"""Full-deck PowerPoint slideshow probe (all 45 slides of the user's deck under NVMTL/NVK).

Plays a copy built by scripts/make_deck_autoplay_ppsx.py (every slide carries an auto-advance timer and a small
6-bit slide-number marker strip at the top-left) with the nvmtl_force dylib injected, captures the tiny marker
rectangle through the stable tools/ScreenCap.app helper, decodes the marker bits per frame, and reports which
slides were displayed, in what order, the dwell/switch times, NVMTL log health, and new PowerPoint crash reports.

No UI automation / AppleEvents: slide advancement comes from the deck's own advTm timers.
Exit 0 = every slide 1..N was seen in order, NVMTL log has no real errors, no new PowerPoint .ips, process alive.
rc 3 = TCC_DENIED, rc 4 = LOCKED_SKIP, rc 5 = probe failed.
"""
import argparse, glob, json, os, statistics, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import ppt_video_order as pvo
import screencap_io as sc
import screencap_barcode as sb
import video_pace_bench as vpb

CONTAINER_TMP = pvo.CONTAINER_TMP
IPS_DIR = os.path.expanduser("~/Library/Logs/DiagnosticReports")


def board_rect_pts(info, meta):
    """Display-points capture rectangle covering the marker board on a full-screen 16:9 slide fit."""
    bx, by, bw, bh = info["bounds"]
    pw, ph = info["mode_px"]
    sx, sy = pw / bw if bw else 2.0, ph / bh if bh else 2.0
    sw = float(pw)
    sh = sw * float(meta["slide_h_emu"]) / float(meta["slide_w_emu"])
    if sh > ph:
        sh = float(ph)
        sw = sh * float(meta["slide_w_emu"]) / float(meta["slide_h_emu"])
    left = (pw - sw) / 2.0
    top = (ph - sh) / 2.0
    inch_px = sw / (float(meta["slide_w_emu"]) / 914400.0)
    b = meta["board"]
    rx = left + b[0] * inch_px
    ry = top + b[1] * inch_px
    rw = b[2] * inch_px
    rh = b[3] * inch_px
    return (bx + rx / sx, by + ry / sy, rw / sx, rh / sy)


def _gray_patch(data, w, h, bpr, fx, fy, r):
    cx = int(round(fx * (w - 1)))
    cy = int(round(fy * (h - 1)))
    x0 = max(0, cx - r); x1 = min(w, cx + r + 1)
    y0 = max(0, cy - r); y1 = min(h, cy + r + 1)
    if x1 <= x0 or y1 <= y0:
        return None
    tot = 0; n = 0
    for y in range(y0, y1):
        base = y * bpr
        for x in range(x0, x1):
            p = base + x * 4
            tot += data[p] + data[p + 1] + data[p + 2]
            n += 1
    return tot / (3.0 * n) if n else None


def decode_frame(fr, meta):
    """Return the 1-based slide code in the marker strip, or None when the frame is not a clean marker view."""
    w, h, bpr, data = fr["w"], fr["h"], fr["bpr"], fr["data"]
    if w < 20 or h < 8:
        return None
    b = meta["board"]; c = meta["cells"]
    r = max(1, min(4, int(round(w * (c["w"] / b[2]) * 0.20))))
    # The board margins are black; if they are not, we are not looking at the slideshow marker.
    left_m = _gray_patch(data, w, h, bpr, 0.02 / b[2], 0.5, max(1, r // 2))
    right_m = _gray_patch(data, w, h, bpr, (b[2] - 0.045) / b[2], 0.5, max(1, r // 2))
    if left_m is None or right_m is None or left_m > 80.0 or right_m > 80.0:
        return None
    code = 0
    yfrac = (c["y"] + c["h"] / 2.0 - b[1]) / b[3]
    for k in range(int(meta.get("bits", 6))):
        ax = c["x0"] + k * c["pitch"] + c["w"] / 2.0
        xfrac = (ax - b[0]) / b[2]
        g = _gray_patch(data, w, h, bpr, xfrac, yfrac, r)
        if g is None:
            return None
        if g >= 150.0:
            code |= (1 << k)
        elif g > 100.0:
            return None
    exp = meta.get("expected") or list(range(1, int(meta["slides"]) + 1))
    return code if code in set(exp) else None


def list_ips():
    return set(os.path.basename(p) for p in glob.glob(os.path.join(IPS_DIR, "Microsoft PowerPoint*.ips")))


def run_once(a, meta, outdir, attempt):
    os.makedirs(outdir, exist_ok=True)
    pvo.kill_ppt()
    tag = "nvdiag_deck_%d_%d" % (os.getpid(), attempt)
    clog = os.path.join(CONTAINER_TMP, tag + ".nvmtl.log")
    cforce = os.path.join(CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try:
            os.unlink(f)
        except FileNotFoundError:
            pass
    ips_before = list_ips()
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    if a.inject:
        envs["DYLD_INSERT_LIBRARIES"] = pvo.FORCE_DYLIB
        envs["NVMTL_FORCE"] = "1"
    for kv in a.env:
        k, _, v = kv.partition("=")
        envs[k] = v
    cmd = ["open", "-na", pvo.PPT]
    for k, v in envs.items():
        cmd += ["--env", "%s=%s" % (k, v)]
    cmd += ["--stdout", os.path.join(outdir, "ppt-stdout.txt"),
            "--stderr", os.path.join(outdir, "ppt-stderr.txt"), a.ppsx]
    r = pvo.sh(cmd)
    if r.returncode:
        print("open failed:", r.stderr, flush=True)
    time.sleep(0.6)
    pid = None
    for _ in range(25):
        p = pvo.sh(["pgrep", "-x", "Microsoft PowerPoint"]).stdout.strip().split()
        if p:
            pid = int(p[-1]); break
        time.sleep(0.4)
    wk = pvo.ensure_tools()
    wid = None; wins = []; t0 = time.time()
    while time.time() - t0 < 60.0 and pid:
        wins = pvo.winlist(wk, pid)
        cand = [w for w in wins if int(w.get("onscreen", "0")) == 1 and int(w.get("w", "0")) >= 1200 and int(w.get("h", "0")) >= 800]
        if cand:
            wid = cand[0]["id"]; break
        time.sleep(0.25)
    if pid and wid:
        pvo.sh(["open", "-a", pvo.PPT])
        time.sleep(0.15)
    info = sb.display_info()
    rect = board_rect_pts(info, meta)
    raw = os.path.join(outdir, "capture.raw")
    cap_start_epoch_ms = time.time() * 1000.0
    cap = sc.capture(seconds=a.seconds, fps=a.fps, rect=rect, out=raw, quiet=True)
    cap_end_epoch_ms = time.time() * 1000.0
    if cap["rc"] != 0:
        pvo.kill_ppt()
        return {"rc": cap["rc"], "stderr": cap.get("stderr", ""), "pid": pid, "wid": wid, "tcc_denied": cap["rc"] == 3}
    frames = []
    for fr in sc.iter_raw(raw):
        t_ms = fr["t_ns"] / 1e6
        frames.append((t_ms, decode_frame(fr, meta)))
    try:
        os.unlink(raw)
    except OSError:
        pass
    alive = pvo.sh(["pgrep", "-x", "Microsoft PowerPoint"]).returncode == 0
    pvo.kill_ppt()
    for src, dst in ((clog, os.path.join(outdir, "nvmtl.log")), (cforce, os.path.join(outdir, "nvforce.log"))):
        if os.path.exists(src):
            try:
                os.replace(src, dst)
            except OSError:
                pass
    ips_after = list_ips()
    new_ips = sorted(ips_after - ips_before)
    with open(os.path.join(outdir, "frames.tsv"), "w") as f:
        f.write("t_ms\tslide\n")
        for t, c in frames:
            f.write("%.2f\t%s\n" % (t, "" if c is None else str(c)))
    runs = []; cur = None; start = None; last = None
    for t, code in frames:
        if code is None:
            continue
        if code != cur:
            if cur is not None:
                runs.append({"slide": cur, "start": start, "end": last})
            cur, start = code, t
        last = t
    if cur is not None:
        runs.append({"slide": cur, "start": start, "end": last})
    merged = []
    for rn in runs:
        if merged and merged[-1]["slide"] == rn["slide"]:
            merged[-1]["end"] = rn["end"]
        else:
            merged.append(dict(rn))
    trans = []
    for k in range(1, len(merged)):
        p0, p1 = merged[k - 1], merged[k]
        trans.append({"from": p0["slide"], "to": p1["slide"],
                      "dwell_ms": round(p1["start"] - p0["start"], 1),
                      "gap_ms": round(p1["start"] - p0["end"], 1),
                      "at_ms": round(p1["start"], 1)})
    dwells = [x["dwell_ms"] for x in trans]
    gaps = [x["gap_ms"] for x in trans]
    slides_seen = [rn["slide"] for rn in merged]
    expected = list(meta.get("expected") or range(1, int(meta["slides"]) + 1))
    n = len(expected)
    seen_set = set(slides_seen)
    missing = [s for s in expected if s not in seen_set]
    dupes = sorted(s for s in seen_set if slides_seen.count(s) > 1)
    logp = os.path.join(outdir, "nvmtl.log")
    log = open(logp, errors="replace").read() if os.path.exists(logp) else ""
    lines = log.splitlines()
    nv = vpb.parse_nvmtl_log(logp)
    nv["video_census_lines"] = sum(1 for l in lines if "video census 2.0s" in l)
    nv["fused_readback_log"] = sum(1 for l in lines if "G13 surface-out fused" in l)
    nv["deferred_fresh_log"] = sum(1 for l in lines if "surface-in deferred fresh" in l)
    nv["nvdec_not_registered"] = sum(1 for l in lines if "decoder NOT registered" in l)
    errp = os.path.join(outdir, "ppt-stderr.txt")
    err = open(errp, errors="replace").read() if os.path.exists(errp) else ""
    stderr_stats = {
        "lines": len(err.splitlines()),
        "nvd264": err.count("nvd264:"),
        "start_session_fail": err.count("StartSession: engine open failed"),
    }
    summary = {
        "ppsx": a.ppsx, "inject": a.inject, "pid": pid, "wid": wid, "seconds": a.seconds, "fps": a.fps,
        "adv_ms": meta["adv_ms"], "slides_expected": n, "frames": len(frames),
        "valid_frames": sum(1 for f in frames if f[1] is not None),
        "slides_seen": slides_seen, "missing_slides": missing, "duplicate_slides": dupes,
        "in_order": slides_seen == expected,
        "transitions": trans, "n_transitions": len(trans),
        "dwell_median_ms": round(statistics.median(dwells), 1) if dwells else None,
        "dwell_p90_ms": round(sorted(dwells)[int(0.9 * (len(dwells) - 1))], 1) if dwells else None,
        "dwell_max_ms": round(max(dwells), 1) if dwells else None,
        "gap_median_ms": round(statistics.median(gaps), 1) if gaps else None,
        "alive_after_capture": alive, "new_ips": new_ips, "nvmtl": nv, "stderr_stats": stderr_stats,
        "window_geometry": {"rect_pts": [round(v, 2) for v in rect], "mode_px": list(info.get("mode_px", ())),
                            "bounds_pts": list(info.get("bounds", ()))},
        "capture_start_epoch_ms": round(cap_start_epoch_ms, 1),
        "capture_end_epoch_ms": round(cap_end_epoch_ms, 1),
    }
    with open(os.path.join(outdir, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    return summary


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ppsx", required=True)
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--meta", default=None)
    ap.add_argument("--fps", type=float, default=12.0)
    ap.add_argument("--seconds", type=float, default=0.0)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--settle-timeout", type=float, default=120.0)
    ap.add_argument("--load-threshold", type=float, default=16.0)
    ap.add_argument("--no-inject", action="store_true")
    ap.add_argument("--env", action="append", default=[])
    a = ap.parse_args()
    a.inject = not a.no_inject
    meta_path = a.meta or (a.ppsx + ".meta.json")
    if not os.path.exists(meta_path):
        print("FAIL: missing meta sidecar %s" % meta_path)
        return 5
    meta = json.load(open(meta_path))
    if a.seconds <= 0:
        a.seconds = meta["slides"] * meta["adv_ms"] / 1000.0 + 35.0
    os.makedirs(CONTAINER_TMP, exist_ok=True)
    if pvo.screen_locked():
        print("LOCKED_SKIP: the console session's screen is locked (CGSSessionScreenIsLocked=Yes)")
        return 4
    if not sc.preflight():
        print("TCC_SKIP: Screen Recording permission missing for tools/ScreenCap.app")
        return 3
    settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
    print("settle:", json.dumps(settle), flush=True)
    final = None; rc = 5
    for n in range(1, max(1, a.attempts) + 1):
        out = os.path.join(a.outdir, "attempt_%d" % n)
        r = run_once(a, meta, out, n)
        if r.get("tcc_denied"):
            print("TCC_SKIP: Screen Recording permission missing for tools/ScreenCap.app", flush=True)
            return 3
        if "slides_seen" not in r:
            print("attempt %d failed rc=%s %s" % (n, r.get("rc"), r.get("stderr", "")), flush=True)
            continue
        print("attempt %d: seen %d/%d slides (in_order=%s missing=%s dupes=%s) dwell median %s max %s ms, nvmtl errors %s (benign res3 buffer fallbacks %s), new_ips %s, alive %s" % (
            n, len(set(r["slides_seen"])), r["slides_expected"], r["in_order"], r["missing_slides"],
            r["duplicate_slides"], r["dwell_median_ms"], r["dwell_max_ms"], r["nvmtl"].get("errors"),
            r["nvmtl"].get("private_buf_sysmem_res3", 0), r["new_ips"], r["alive_after_capture"]), flush=True)
        final = r
        if r["in_order"] and r["nvmtl"].get("errors", 1) == 0 and not r["new_ips"] and \
           r["stderr_stats"]["nvd264"] == 0 and r["stderr_stats"]["start_session_fail"] == 0:
            rc = 0
            break
    if final is not None:
        with open(os.path.join(a.outdir, "summary.json"), "w") as f:
            json.dump(final, f, indent=1)
    if rc == 0:
        print("RESULT OK")
    else:
        print("RESULT FAIL rc=%d" % rc)
    return rc


if __name__ == "__main__":
    sys.exit(main())
