#!/usr/bin/env python3
"""PowerPoint video frame-order probe used by the automated regression.

Launches Microsoft PowerPoint on tmp/ppt_video_barcode.ppsx (a copy of the user's deck whose embedded H.264 video has a
16-bit frame-index barcode), injects NVMTL with the nvmtl_force dylib, samples the display through the stable tools/screencap helper (barcode strip at 15 Hz),
and reports out-of-order frames (a frame index earlier than one already shown) and stalls.

A freshly booted machine can be extremely busy (load average in the hundreds) and PowerPoint's slideshow may not start
playback in time, so the probe waits for the load to settle and retries on "no playback" (never on a real backward jump).

Exit 0 = video advanced to >= 300 frames with zero backward old-frame jumps.
"""
import argparse, json, os, re, shutil, subprocess, sys, time, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "tools"))
import screencap_barcode as sb
PPT = "/Applications/Microsoft PowerPoint.app"
FORCE_DYLIB = os.path.join(TMP, "nvmtl-force", "libnvmtl_force.dylib")
CONTAINER_TMP = os.path.expanduser("~/Library/Containers/com.microsoft.Powerpoint/Data/tmp")
PPSX = os.path.join(TMP, "ppt_video_barcode.ppsx")
NVDEC_PROBE = os.path.join(TMP, "nvdec_probe")
NF = 680

def sh(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)

def screen_locked():
    """True when the console session's screen is locked (CGSSessionScreenIsLocked=Yes in the root IORegistry).
    On a locked session screen capture only sees the lock-screen wallpaper, so on-screen barcode sampling cannot work;
    PowerPoint can still run the slideshow behind the lock (the NVMTL census and telemetry still measure it)."""
    r = sh(["ioreg", "-n", "Root", "-d1", "-w0"])
    return '"CGSSessionScreenIsLocked"=Yes' in r.stdout

def kill_ppt():
    subprocess.run(["pkill", "-x", "Microsoft PowerPoint"], capture_output=True)
    for _ in range(10):
        if sh(["pgrep", "-x", "Microsoft PowerPoint"]).returncode != 0:
            break
        time.sleep(0.2)
    subprocess.run(["pkill", "-9", "-x", "Microsoft PowerPoint"], capture_output=True)
    time.sleep(0.4)

def wait_for_settle(timeout, threshold):
    """Wait until the login session is up (Dock/Finder alive) and the 1-min load has settled."""
    t0 = time.time()
    la = -1.0; dock = False; finder = False
    while time.time() - t0 < timeout:
        try:
            la = os.getloadavg()[0]
        except OSError:
            la = 0.0
        dock = sh(["pgrep", "-x", "Dock"]).returncode == 0
        finder = sh(["pgrep", "-x", "Finder"]).returncode == 0
        if dock and finder and la < threshold:
            return {"ok": True, "waited_s": round(time.time() - t0, 1), "load1": round(la, 2),
                    "dock": dock, "finder": finder}
        time.sleep(2.0)
    return {"ok": False, "waited_s": round(time.time() - t0, 1), "load1": round(la, 2),
            "dock": dock, "finder": finder}

def ensure_tools():
    os.makedirs(TMP, exist_ok=True)
    if not os.path.exists(FORCE_DYLIB):
        subprocess.run(["python3", os.path.join(ROOT, "scripts", "nvmtl_run.py"), "--self-test"], check=True)
    if not os.path.exists(NVDEC_PROBE) or os.path.getmtime(NVDEC_PROBE) < os.path.getmtime(os.path.join(ROOT, "scripts", "nvdec_probe.c")):
        subprocess.run(["xcrun", "clang", "-O2", "-arch", "x86_64", "-framework", "IOKit", "-framework", "CoreFoundation",
                        "-o", NVDEC_PROBE, os.path.join(ROOT, "scripts", "nvdec_probe.c")], check=True)
    bad = not os.path.exists(PPSX)
    if not bad:
        try:
            z = zipfile.ZipFile(PPSX); bad = z.testzip() is not None or "ppt/slides/slide2.xml" not in z.namelist(); z.close()
        except Exception:
            bad = True
    if bad:
        subprocess.run(["python3", os.path.join(ROOT, "scripts", "make_barcode_ppsx.py"), "--force"], check=True)
    wk = os.path.join(TMP, "wincheck")
    if not os.path.exists(wk):
        subprocess.run(["xcrun", "clang", "-arch", "x86_64", "-fobjc-arc", "-framework", "Foundation", "-framework", "CoreGraphics",
                        "-o", wk, os.path.join(ROOT, "scripts", "wincheck.m")], check=False)
    return wk

def winlist(wk, pid):
    r = sh([wk, str(pid)])
    out = []
    for line in r.stdout.splitlines():
        if line.startswith("window id="):
            d = {}
            for tok in line.split():
                if "=" in tok:
                    k, _, v = tok.partition("="); d[k] = v
            out.append(d)
    return out

def analyze(tsv):
    rows = []
    with open(tsv) as f:
        next(f)
        for line in f:
            p = line.rstrip("\n").split("\t")
            if len(p) < 8: continue
            rows.append({"t": float(p[0]), "idx": int(p[1]), "cap": float(p[2]), "w": int(p[3]), "h": int(p[4]),
                         "margin": float(p[5]), "minm": float(p[6]), "maxm": float(p[7])})
    valid = [(r["t"] / 1000.0, r["idx"]) for r in rows if 0 <= r["idx"] <= NF - 1]
    # video start: first sample followed within 0.6 s by an advancing video sample (~30 fps)
    start = None
    for k in range(len(valid) - 1):
        dt = valid[k + 1][0] - valid[k][0]; di = valid[k + 1][1] - valid[k][1]
        if 0 < dt <= 0.6 and 1 <= di <= 45 * dt + 5:
            start = k; break
    seq = valid[start:] if start is not None else []
    jumps = []; stalls = []
    for k in range(1, len(seq)):
        dt = seq[k][0] - seq[k - 1][0]; di = seq[k][1] - seq[k - 1][1]
        if di < -2:
            jumps.append({"t": round(seq[k][0], 3), "from": seq[k - 1][1], "to": seq[k][1], "dt": round(dt, 3)})
        if di == 0 and dt > 0.4 and seq[k][1] < NF - 1:
            stalls.append({"t": round(seq[k][0], 3), "idx": seq[k][1], "dt": round(dt, 3)})
    return {"samples": len(rows), "valid": len(valid), "video_start": round(seq[0][0], 3) if seq else None,
            "first": seq[0] if seq else None, "last": seq[-1] if seq else None,
            "span": (seq[-1][1] - seq[0][1]) if seq else 0,
            "fps": round((seq[-1][1] - seq[0][1]) / (seq[-1][0] - seq[0][0]), 1) if seq and seq[-1][0] > seq[0][0] else 0,
            "backward_jumps": jumps, "stalls": stalls, "seq": seq}

def run_attempt(a, tmpdir, attempt_n, wk, min_frames):
    os.makedirs(tmpdir, exist_ok=True)
    kill_ppt()
    tag = "nvdiag_%s_a%d_%d" % (a.name.replace("/", "_"), attempt_n, os.getpid())
    clog = os.path.join(CONTAINER_TMP, tag + ".nvmtl.log"); cforce = os.path.join(CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try: os.unlink(f)
        except FileNotFoundError: pass
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    if not a.no_inject:
        envs["DYLD_INSERT_LIBRARIES"] = FORCE_DYLIB
        envs["NVMTL_FORCE"] = "1"
    for kv in a.env:
        k, _, v = kv.partition("="); envs[k] = v
    probe = getattr(a, "nvdec_probe", False)
    if probe:
        envs.setdefault("NVDEC_VT_VERBOSE", "1")
        envs.setdefault("NVD264_VERBOSE", "1")
    cmd = ["open", "-na", PPT]
    for k, v in envs.items(): cmd += ["--env", "%s=%s" % (k, v)]
    # Always capture stderr: it carries the nvdec/VideoToolbox diagnostics and the NVMTL PERFSUB timing lines.
    cmd += ["--stdout", os.path.join(tmpdir, "ppt-stdout.txt"), "--stderr", os.path.join(tmpdir, "ppt-stderr.txt")]
    cmd += [getattr(a, "ppsx", PPSX)]
    r = sh(cmd)
    if r.returncode: print("open failed:", r.stderr)
    time.sleep(0.8)
    pid = None
    for _ in range(25):
        p = sh(["pgrep", "-x", "Microsoft PowerPoint"]).stdout.strip().split()
        if p: pid = int(p[-1]); break
        time.sleep(0.4)
    probe_res = None
    if probe and pid:
        pr = sh([NVDEC_PROBE, str(pid)])
        probe_res = {"rc": pr.returncode, "out": (pr.stdout + pr.stderr).strip()}
        print("nvdec probe:", json.dumps(probe_res), flush=True)
    wid = None; wins = []; t0 = time.time()
    while time.time() - t0 < 30.0 and pid:
        wins = winlist(wk, pid)
        cand = [w for w in wins if int(w.get("onscreen", "0")) == 1 and int(w.get("w", "0")) >= 1000 and int(w.get("h", "0")) >= 700]
        if cand: wid = cand[0]["id"]; break
        time.sleep(0.4)
    # Bring the slideshow to the front of the display it is on: the screen capture samples the visible screen, and a
    # terminal/editor window left in front would hide the video (looks like "no playback"). LaunchServices activation
    # (open -a) needs no AppleEvents permission.
    if pid and wid: sh(["open", "-a", PPT]); time.sleep(0.4)
    tsv = os.path.join(tmpdir, "vidcap.tsv"); jdir = os.path.join(tmpdir, "jumps")
    os.makedirs(jdir, exist_ok=True)
    vc_res = sb.sample(seconds=a.seconds, fps=15.0, tsv=tsv, dumpdir=jdir)
    if not os.path.exists(tsv):
        with open(tsv, "w") as _f:
            _f.write("t_ms\tidx\tcap_ms\tw\th\tmargin\tminm\tmaxm\n")
    res = analyze(tsv)
    if vc_res.get("rc") == 3:
        res["tcc_denied"] = True
        print("TCC_SKIP: Screen Recording permission missing for tools/screencap", flush=True)
    kill_ppt()
    for src, dst in ((clog, os.path.join(tmpdir, "nvmtl.log")), (cforce, os.path.join(tmpdir, "nvforce.log"))):
        if os.path.exists(src):
            try: os.replace(src, dst)
            except OSError: pass
    # ppt-stderr.txt / ppt-stdout.txt were written directly into tmpdir by open --stderr/--stdout.
    serr = os.path.join(tmpdir, "ppt-stderr.txt")
    st = {"lines": 0, "nvdec": 0, "vt_session": 0, "perfsub": 0, "perfsub_max_gap_ms": None}
    if os.path.exists(serr):
        gaps = []
        for ln in open(serr, errors="replace"):
            st["lines"] += 1
            if re.search(r"nvd264|nvdhevc|nvdec-vt|NVMTL: nvdec:", ln): st["nvdec"] += 1
            if "StartSession" in ln or "CreateInstance" in ln: st["vt_session"] += 1
            m = re.search(r"^PERFSUB .*? gap ([0-9.]+)", ln)
            if m:
                st["perfsub"] += 1
                g = float(m.group(1))
                if g < 1e9: gaps.append(g)   # ignore the unsigned underflow sentinel (~1.8e13)
        if gaps: st["perfsub_max_gap_ms"] = round(max(gaps) / 1000.0, 1)
    ok = (not res.get("tcc_denied") and res["last"] is not None and res["last"][1] >= min_frames and len(res["backward_jumps"]) == 0 and res["span"] >= min_frames - 60)
    summary = {"name": a.name, "attempt": attempt_n, "pid": pid, "wid": wid, "env": envs, "vidcap": vc_res.get("stdout", ""),
               "tcc_denied": bool(res.get("tcc_denied")), "nvdec_probe": probe_res, "stderr_stats": st,
               "windows": [{k: w.get(k) for k in ("id", "w", "h", "layer", "name")} for w in wins[:4]], "pass": ok}
    summary.update({k: v for k, v in res.items() if k != "seq"})
    with open(os.path.join(tmpdir, "summary.json"), "w") as f: json.dump(summary, f, indent=1)
    return summary, res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--seconds", type=float, default=16.0)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--no-inject", action="store_true")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--min-frames", type=int, default=300)
    ap.add_argument("--keep-jumps", action="store_true")
    ap.add_argument("--attempts", type=int, default=3)
    ap.add_argument("--settle-timeout", type=float, default=120.0)
    ap.add_argument("--load-threshold", type=float, default=16.0)
    ap.add_argument("--nvdec-probe", action="store_true", help="arm the NVRMLegacy NVDEC probe for PowerPoint's pid and capture stderr")
    ap.add_argument("--ppsx", default=PPSX, help="barcode slideshow to launch (default tmp/ppt_video_barcode.ppsx)")
    a = ap.parse_args()
    if not os.path.exists(a.ppsx):
        print("FAIL: ppsx not found: %s" % a.ppsx, flush=True); return 6
    os.makedirs(CONTAINER_TMP, exist_ok=True)
    wk = ensure_tools()
    if screen_locked():
        print("LOCKED_SKIP: the console session's screen is locked (CGSSessionScreenIsLocked=Yes); on-screen barcode capture cannot see the slideshow", flush=True)
        return 4
    out = os.path.join(a.outdir, a.name); os.makedirs(out, exist_ok=True)
    settle = wait_for_settle(a.settle_timeout, a.load_threshold)
    print("settle:", json.dumps(settle), flush=True)
    attempt_log = []
    final = None
    for n in range(1, max(1, a.attempts) + 1):
        tmpdir = os.path.join(out, "_attempt")
        shutil.rmtree(tmpdir, ignore_errors=True)
        summary, res = run_attempt(a, tmpdir, n, wk, a.min_frames)
        tcc_denied = bool(summary.get("tcc_denied"))
        retryable = (not tcc_denied) and (res["last"] is None or res["valid"] < 10 or res["video_start"] is None)
        attempt_log.append({"attempt": n, "pass": summary["pass"], "valid": summary["valid"],
                            "last": summary["last"], "video_start": summary["video_start"],
                            "tcc_denied": tcc_denied,
                            "backward_jumps": len(summary["backward_jumps"]), "retryable": retryable and not summary["pass"]})
        print(json.dumps({k: summary[k] for k in ("name", "attempt", "pass", "samples", "valid", "video_start", "first", "last",
                                                 "span", "fps", "backward_jumps", "stalls")}, ensure_ascii=False), flush=True)
        final = summary
        if summary["pass"] or not retryable or n == a.attempts:
            # Move this attempt's artifacts to `out` (final attempt keeps the canonical file names).
            if os.path.isdir(tmpdir):
                for fn in os.listdir(tmpdir):
                    src = os.path.join(tmpdir, fn); dst = os.path.join(out, fn)
                    if os.path.isdir(dst): shutil.rmtree(dst, ignore_errors=True)
                    shutil.move(src, dst)
                shutil.rmtree(tmpdir, ignore_errors=True)
            break
        # Keep the failed "no playback" attempt for diagnosis and try again after settling.
        fail_dir = os.path.join(out, "failed_attempt_%d" % n)
        shutil.rmtree(fail_dir, ignore_errors=True)
        shutil.move(tmpdir, fail_dir)
        time.sleep(3.0)
        wait_for_settle(min(30.0, a.settle_timeout), a.load_threshold)
    final["settle"] = settle
    final["attempts"] = attempt_log
    with open(os.path.join(out, "summary.json"), "w") as f: json.dump(final, f, indent=1)
    print(json.dumps({k: final[k] for k in ("name", "pass", "samples", "valid", "video_start", "first", "last", "span", "fps",
                                            "backward_jumps", "stalls", "attempts")}, ensure_ascii=False))
    if final.get("tcc_denied"):
        print("TCC_SKIP: cannot verify on-screen frame order without Screen Recording permission for tools/screencap")
        return 3
    return 0 if final["pass"] else 1

if __name__ == "__main__":
    sys.exit(main())
