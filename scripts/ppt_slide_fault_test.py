#!/usr/bin/env python3
"""Locked-session regression for PowerPoint's slideshow shape path under NVMTL/NVK (GPU channel fault).

test71's NVK VA-cache patch unbound a VA's previous binding before mapping a new one. NVK's contiguous memory arenas
(descriptor tables / heaps) and sparse resources bind many disjoint ranges of ONE VA range; the extra unbind unmapped
every earlier chunk, and PowerPoint's slideshow faulted its GPU channel (Xid 31, "channel FAULTED ... info32 0x1f")
as soon as the morph/shape pass used the grown bindless descriptor table. The visible pages_probe returns LOCKED_SKIP
when the console is locked, so this test drives the same PowerPoint slideshow (tmp/ppt_pages_probe.ppsx, auto-advance)
and checks the NVMTL log without needing the screen: no device loss, the slideshow kept running (several 2 s census
windows) and it got past the shape set that used to fault (2368x515 / 3000x251 targets, or a 3000x2000 slide surface).

Exit 0 + "RESULT OK" on success. A run that never starts the slideshow is retried; a GPU fault is not.
"""
import argparse, json, os, re, shutil, subprocess, sys, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import ppt_video_order as pvo
from make_pages_probe_ppsx import build as build_ppsx, OUT_DEFAULT as PPSX_DEFAULT, SRC_DEFAULT

def read(path, mode="r"):
    try:
        return open(path, mode, errors="replace").read()
    except OSError:
        return "" if mode == "r" else b""

def faulted(nvlog, stderr):
    return ("device lost" in nvlog) or ("channel FAULTED" in stderr) or ("MMU fault" in stderr)

def analyze(nvlog, stderr):
    bad_lines = [l for l in nvlog.splitlines() if "fault context" in l or "died at" in l or "dead buffer" in l]
    good = "\n".join(l for l in nvlog.splitlines() if l not in bad_lines)
    census = re.findall(r"video census ([0-9.]+)s: submits (\d+) .*?passes (\d+) ", nvlog)
    morph = bool(re.search(r"\b(2368x515|3000x251|3000x2000)\b", good))
    return {
        "fault": faulted(nvlog, stderr),
        "census_count": len(census),
        "last_census": ("%.1f" % float(census[-1][0]), int(census[-1][1]), int(census[-1][2])) if census else None,
        "morph_reached": morph,
        "va_cache_on": "nvk: va cache ON" in stderr,
        "va_cache_off": "nvk: va cache OFF" in stderr,
    }

def run_once(a, outdir, n):
    os.makedirs(outdir, exist_ok=True)
    os.makedirs(pvo.CONTAINER_TMP, exist_ok=True)
    pvo.kill_ppt()
    tag = "nvdiag_slidefault_%s_a%d_%d" % (a.name.replace("/", "_"), n, os.getpid())
    clog = os.path.join(pvo.CONTAINER_TMP, tag + ".nvmtl.log")
    cforce = os.path.join(pvo.CONTAINER_TMP, tag + ".nvforce.log")
    for f in (clog, cforce):
        try: os.unlink(f)
        except FileNotFoundError: pass
    err = os.path.join(outdir, "ppt-stderr.txt")
    stdout = os.path.join(outdir, "ppt-stdout.txt")
    envs = {"NVMTL_PROCESS_ENV": "1", "NVMTL_FORCE": "1", "DYLD_INSERT_LIBRARIES": pvo.FORCE_DYLIB,
            "NVMTL_LOG_PATH": clog, "NVMTL_FORCE_LOG": cforce}
    for kv in a.env:
        k, _, v = kv.partition("="); envs[k] = v
    cmd = ["open", "-na", pvo.PPT]
    for k, v in envs.items(): cmd += ["--env", "%s=%s" % (k, v)]
    cmd += ["--stdout", stdout, "--stderr", err, a.ppsx]
    t0 = time.time()
    subprocess.run(cmd, capture_output=True, text=True)
    started = None; stop = False
    deadline = t0 + a.start_timeout
    while time.time() < deadline and not stop:
        time.sleep(0.3)
        nv = read(clog); se = read(err)
        if faulted(nv, se):
            stop = True; break
        if "video census " in nv or "G14 census:" in nv or "image_create:" in nv:
            started = time.time(); break
    if started is not None:
        end = started + a.seconds
        while time.time() < end:
            time.sleep(0.4)
            if faulted(read(clog), read(err)):
                break
            if subprocess.run(["pgrep", "-x", "Microsoft PowerPoint"], capture_output=True).returncode != 0:
                break
    pvo.kill_ppt()
    nv = read(clog)
    se = read(err)
    for src, dst in ((clog, os.path.join(outdir, "nvmtl.log")), (cforce, os.path.join(outdir, "nvforce.log"))):
        if os.path.exists(src):
            try: os.replace(src, dst)
            except OSError: pass
    res = analyze(nv, se)
    res.update({"name": a.name, "attempt": n, "seconds": a.seconds, "started": started is not None,
                "elapsed_s": round(time.time() - t0, 1), "env": {k: v for k, v in envs.items()
                if k not in ("DYLD_INSERT_LIBRARIES", "NVMTL_LOG_PATH", "NVMTL_FORCE_LOG")}})
    res["pass"] = (not res["fault"]) and res["started"] and res["census_count"] >= a.min_census and res["morph_reached"]
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", default="slides")
    ap.add_argument("--outdir", required=True)
    ap.add_argument("--seconds", type=float, default=14.0)
    ap.add_argument("--start-timeout", type=float, default=45.0)
    ap.add_argument("--attempts", type=int, default=2)
    ap.add_argument("--min-census", type=int, default=2)
    ap.add_argument("--ppsx", default=PPSX_DEFAULT)
    ap.add_argument("--env", action="append", default=[])
    ap.add_argument("--settle-timeout", type=float, default=60.0)
    ap.add_argument("--load-threshold", type=float, default=25.0)
    a = ap.parse_args()
    out = os.path.abspath(a.outdir); os.makedirs(out, exist_ok=True)
    pvo.ensure_tools()
    if not os.path.exists(a.ppsx) or os.path.getmtime(a.ppsx) < os.path.getmtime(os.path.join(ROOT, "scripts", "make_pages_probe_ppsx.py")):
        build_ppsx(SRC_DEFAULT, a.ppsx, 10, 250)
    if a.settle_timeout > 0:
        settle = pvo.wait_for_settle(a.settle_timeout, a.load_threshold)
        print("settle:", json.dumps(settle), flush=True)
    final = None; rc = 1
    for n in range(1, max(1, a.attempts) + 1):
        r = run_once(a, os.path.join(out, "attempt_%d" % n), n)
        final = r
        print(json.dumps({k: r[k] for k in ("name", "attempt", "pass", "fault", "started", "census_count",
                                            "last_census", "morph_reached", "va_cache_on", "va_cache_off",
                                            "elapsed_s")}, ensure_ascii=False), flush=True)
        if r["pass"]:
            rc = 0; break
        if r["fault"] or r["started"]:
            rc = 1; break     # a real fault or a started-but-incomplete show is not retried
        rc = 5               # never started: retry
    if final is not None:
        with open(os.path.join(out, "summary.json"), "w") as f:
            json.dump(final, f, indent=1)
    if rc == 0:
        print("RESULT OK")
    else:
        print("RESULT FAIL rc=%d" % rc)
    return rc

if __name__ == "__main__":
    sys.exit(main())
