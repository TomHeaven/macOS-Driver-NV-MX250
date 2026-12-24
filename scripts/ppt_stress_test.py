#!/usr/bin/env python3
"""Clean, no-probe PowerPoint stability stress (TODO 25: EXC_GUARD crashes / exit cleanup).

Runs two PowerPoint slideshows under NVMTL with ONLY the nvmtl_force device selector injected (no swizzling timing
probes, no dealloc swizzles) and checks, capture-free (works on the locked console):
  A) tmp/ppt_video_barcode.ppsx video playback for --video-seconds,
  B) tmp/ppt_pages_probe.ppsx auto-advancing slideshow (10 slides, advTm=250) for --slides-seconds,
that (1) PowerPoint keeps running for the whole window, (2) the slideshow keeps rendering (NVMTL video census lines
advance and, for video, surface readbacks keep coming), (3) no NVK/NVMTL GPU fault appears (device lost / channel
FAULTED / MMU fault), and (4) no new Microsoft PowerPoint crash report (.ips) shows up in DiagnosticReports.
Historical EXC_GUARD reports (ILLEGAL_MOVE on mach port 515, faulting thread in Office's merp mach_msg) appeared in
runs that injected the pages_timing_probe dealloc-swizzle dylib or that drove the slideshow under the buggy test71
NVK (device lost); this test checks the clean installed configuration.

Exit 0 + "RESULT OK" on success; 5 when a phase never started (retried); 1 on fault/crash.
"""
import argparse, glob, json, os, re, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import ppt_video_order as pvo
import make_barcode_ppsx as mbp
from make_pages_probe_ppsx import build as build_pages_ppsx, OUT_DEFAULT as PAGES_PPSX, SRC_DEFAULT as PAGES_SRC

VIDEO_PPSX = mbp.PPSX
REPORT_DIRS = [os.path.expanduser("~/Library/Logs/DiagnosticReports"),
               os.path.expanduser("~/Library/Logs/DiagnosticReports/Retired")]

def read(path):
    try:
        return open(path, errors="replace").read()
    except OSError:
        return ""

def crash_reports():
    out = {}
    for d in REPORT_DIRS:
        for pat in ("*PowerPoint*.ips", "*PowerPoint*.crash"):
            for p in glob.glob(os.path.join(d, pat)):
                try:
                    st = os.stat(p)
                    out[os.path.relpath(p, REPORT_DIRS[0])] = (st.st_size, st.st_mtime_ns)
                except OSError:
                    pass
    return out

def describe_crash(p):
    try:
        lines = open(p, errors="replace").read().splitlines()
        j = json.loads("\n".join(lines[1:]))
        ex = j.get("exception") or {}
        return {"type": ex.get("type"), "signal": ex.get("signal"), "subtype": ex.get("subtype"),
                "message": (ex.get("message") or "").strip()[:120], "capture": j.get("captureTime")}
    except Exception as e:
        return {"parse_error": str(e)[:120]}

def faulted(nvlog, stderr):
    return ("device lost" in nvlog) or ("channel FAULTED" in stderr) or ("MMU fault" in stderr)

def censuses(nvlog):
    out = []
    for m in re.finditer(r"video census ([0-9.]+)s: submits (\d+) .*?passes (\d+).*?readbacks (\d+) .*?uploads (\d+)",
                         nvlog):
        out.append({"secs": float(m.group(1)), "submits": int(m.group(2)), "passes": int(m.group(3)),
                    "readbacks": int(m.group(4)), "uploads": int(m.group(5))})
    return out

def phase_started(mode, nvlog):
    if mode == "video":
        for c in censuses(nvlog):
            if c["passes"] >= 300 and (c["readbacks"] >= 10 or c["uploads"] >= 10):
                return True
        return False
    # slideshow: the slide render targets are created and the first census follows; require a rendered census
    # before declaring the phase started so we never count only the editor start-up.
    if "G14 census: render target" not in nvlog and "image_create:" not in nvlog:
        return False
    cs = censuses(nvlog)
    return any(c["passes"] >= 20 for c in cs) or "G14 census: render target" in nvlog

def run_phase(a, mode, ppsx, outdir, n):
    os.makedirs(outdir, exist_ok=True)
    os.makedirs(pvo.CONTAINER_TMP, exist_ok=True)
    pvo.kill_ppt()
    tag = "nvdiag_stress_%s_a%d_%d" % (mode, n, os.getpid())
    clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
    cforce = os.path.join(pvo.CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try: os.unlink(f)
        except OSError: pass
    err = os.path.join(outdir, "ppt-stderr.txt")
    stdout = os.path.join(outdir, "ppt-stdout.txt")
    # Only the selector dylib is injected: no timing / dealloc / swizzle probes.
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_FORCE": "1", "DYLD_INSERT_LIBRARIES": pvo.FORCE_DYLIB,
            "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    cmd = ["open", "-na", pvo.PPT]
    for k, v in envs.items(): cmd += ["--env", "%s=%s" % (k, v)]
    cmd += ["--stdout", stdout, "--stderr", err, ppsx]
    t0 = time.time()
    subprocess.run(cmd, capture_output=True, text=True)
    res = {"mode": mode, "attempt": n, "seconds": a.video_seconds if mode == "video" else a.slides_seconds,
           "fault": False, "started": False, "died": False, "elapsed_s": 0.0, "census_count": 0,
           "census_in_window": 0, "readbacks_in_window": 0, "passes_in_window": 0, "last_census": None,
           "errors": 0}
    started = None
    deadline = t0 + a.start_timeout
    while time.time() < deadline:
        time.sleep(0.5)
        nv = read(clog); se = read(err)
        if faulted(nv, se):
            res["fault"] = True; break
        if subprocess.run(["pgrep", "-x", "Microsoft PowerPoint"], capture_output=True).returncode != 0:
            break
        if phase_started(mode, nv):
            started = time.time(); break
    if started is None:
        pvo.kill_ppt()
        res["started"] = False
        res["elapsed_s"] = round(time.time() - t0, 1)
        res["fault"] = faulted(read(clog), read(err))
        _save_logs(clog, cforce, outdir)
        return res
    res["started"] = True
    base = len(censuses(read(clog)))
    window = a.video_seconds if mode == "video" else a.slides_seconds
    end = started + window
    while time.time() < end:
        time.sleep(0.5)
        nv = read(clog); se = read(err)
        if faulted(nv, se):
            res["fault"] = True; break
        if subprocess.run(["pgrep", "-x", "Microsoft PowerPoint"], capture_output=True).returncode != 0:
            res["died"] = True; break
    alive_at_end = subprocess.run(["pgrep", "-x", "Microsoft PowerPoint"], capture_output=True).returncode == 0
    if not alive_at_end and not res["fault"] and not res["died"]:
        res["died"] = True
    pvo.kill_ppt()
    nv = read(clog); se = read(err)
    res["fault"] = res["fault"] or faulted(nv, se)
    cs_all = censuses(nv)
    win = cs_all[base:]
    res["census_count"] = len(cs_all)
    res["census_in_window"] = len(win)
    res["readbacks_in_window"] = sum(c["readbacks"] for c in win)
    res["passes_in_window"] = sum(c["passes"] for c in win)
    res["last_census"] = win[-1] if win else None
    res["errors"] = sum(1 for l in (nv + "\n" + se).splitlines()
                        if re.search(r"FAILED|REFUSED|DEVICE_LOST|channel FAULTED|MMU fault", l))
    res["nvk_va_cache_on"] = "nvk: va cache ON" in se
    res["nvdec_registered"] = len(re.findall(r"nvdec: .*decoder REGISTERED", nv))
    res["elapsed_s"] = round(time.time() - t0, 1)
    _save_logs(clog, cforce, outdir)
    return res

def _save_logs(clog, cforce, outdir):
    for src, dst in ((clog, os.path.join(outdir, "nvmtl.log")), (cforce, os.path.join(outdir, "nvforce.log"))):
        if os.path.exists(src):
            try: os.replace(src, dst)
            except OSError: pass

def phase_pass(r, mode):
    if not r["started"] or r["fault"] or r["died"]:
        return False
    if mode == "video":
        return r["census_in_window"] >= 2 and r["readbacks_in_window"] > 0
    return r["census_in_window"] >= 1 and r["passes_in_window"] >= 20

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="stress")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--video-seconds", type=float, default=90.0)
    ap.add_argument("--slides-seconds", type=float, default=60.0)
    ap.add_argument("--start-timeout", type=float, default=90.0)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--settle-timeout", type=float, default=60.0)
    ap.add_argument("--load-threshold", type=float, default=25.0)
    ap.add_argument("--crash-wait", type=float, default=5.0)
    a = ap.parse_args()
    out = os.path.abspath(a.outdir); os.makedirs(out, exist_ok=True)
    pvo.ensure_tools()
    if not os.path.exists(VIDEO_PPSX):
        mbp.build(mbp.SRC_DEFAULT)
    if not os.path.exists(PAGES_PPSX) or os.path.getmtime(PAGES_PPSX) < os.path.getmtime(
            os.path.join(ROOT, "scripts", "make_pages_probe_ppsx.py")):
        build_pages_ppsx(PAGES_SRC, PAGES_PPSX, 10, 250)
    if a.settle_timeout > 0:
        settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
        print("settle:", json.dumps(settle), flush=True)
    crashes_before = crash_reports()
    phases = []
    rc = 0
    for mode, ppsx in (("video", VIDEO_PPSX), ("slides", PAGES_PPSX)):
        final = None
        for n in range(1, max(1, a.attempts) + 1):
            r = run_phase(a, mode, ppsx, os.path.join(out, "%s_attempt_%d" % (mode, n)), n)
            final = r
            r["pass"] = phase_pass(r, mode)
            print(json.dumps({k: r.get(k) for k in ("mode", "attempt", "pass", "started", "fault", "died",
                  "seconds", "census_count", "census_in_window", "readbacks_in_window", "passes_in_window",
                  "last_census", "errors", "nvk_va_cache_on", "nvdec_registered", "elapsed_s")},
                  ensure_ascii=False), flush=True)
            if r["pass"] or r["fault"] or r["died"] or r["started"]:
                break
        phases.append(final)
        if final is None or not final["pass"]:
            rc = 1
    if a.crash_wait > 0:
        time.sleep(a.crash_wait)
    crashes_after = crash_reports()
    new_crashes = sorted(set(crashes_after) - set(crashes_before))
    crash_info = []
    for rel in new_crashes:
        p = os.path.join(REPORT_DIRS[0], rel)
        info = describe_crash(p); info["file"] = rel
        crash_info.append(info)
        print("NEW CRASH REPORT:", json.dumps(info, ensure_ascii=False), flush=True)
    ok = (rc == 0) and all(r and r.get("pass") for r in phases) and not new_crashes
    summary = {"name": a.name, "pass": bool(ok), "video_seconds": a.video_seconds, "slides_seconds": a.slides_seconds,
               "phases": phases, "new_crashes": crash_info, "crash_reports_before": len(crashes_before)}
    with open(os.path.join(out, "summary.json"), "w") as f:
        json.dump(summary, f, indent=1)
    if ok:
        print("RESULT OK")
        return 0
    print("RESULT FAIL rc=%d" % (rc or 1))
    return rc or 1

if __name__ == "__main__":
    sys.exit(main())
