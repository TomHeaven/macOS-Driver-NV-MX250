#!/usr/bin/env python3
"""Real-application GPU benchmark: Google Chrome WebGL on Intel iGPU vs NVIDIA (NVMTL/NVK).

Modes:
  intel    Chrome's default ANGLE Metal device (Intel iGPU, the display GPU)
  nvidia   Chrome GPU process forced onto NVMTL by the per-app interposer scripts/nvmtl_force.m
           (via scripts/nvmtl_run.py --gpu-launcher wrapper; exposes only the NVMTL device; needs
           amfi_get_out_of_my_way=1 for the ad-hoc NVMTLDriver plugin under hardened Chrome).
           ANGLE_PREFERRED_DEVICE alone was not honoured by Chrome/ANGLE.
  software --disable-gpu baseline (may report NO_GL on headless Chrome)

This runs Chrome headless, executes scripts/chrome_bench.html synchronously (3 trials of 12 heavy
1024x1024 fill passes, gl.finish() + readPixels timed), checks the WebGL renderer string and writes a JSON report.
"""
import argparse, html, json, os, re, shutil, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nvmtl_run

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
PAGE = os.path.join(ROOT, "scripts", "chrome_bench.html")
TMP = os.path.join(ROOT, "tmp")

def run_mode(mode, timeout):
    prof = os.path.join(TMP, "chrome_bench_profiles", mode)
    shutil.rmtree(prof, ignore_errors=True)
    os.makedirs(prof, exist_ok=True)
    args = [CHROME, "--headless=new", "--no-first-run", "--no-default-browser-check",
            "--disable-gpu-sandbox", "--disable-background-networking", "--disable-sync",
            "--enable-logging=stderr", "--user-data-dir=" + prof]
    if mode == "nvidia":
        wrapper = nvmtl_run.make_gpu_launcher(mode="only")
        args.append("--gpu-launcher=" + wrapper)
    elif mode == "software":
        args.append("--disable-gpu")
    args += ["--dump-dom", "file://" + PAGE]
    t0 = time.time()
    try:
        p = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        rc, dom, err, timed_out = p.returncode, p.stdout, p.stderr, False
    except subprocess.TimeoutExpired as e:
        rc, dom, err, timed_out = -1, (e.stdout or b"").decode("utf-8", "replace") if isinstance(e.stdout, bytes) else (e.stdout or ""), (e.stderr or b"").decode("utf-8", "replace") if isinstance(e.stderr, bytes) else (e.stderr or ""), True
    res = {"mode": mode, "rc": rc, "timed_out": timed_out, "elapsed_s": round(time.time() - t0, 2)}
    m = re.search(r'<pre id="out">(.*?)</pre>', dom, re.S)
    if m:
        txt = html.unescape(m.group(1)).strip()
        try:
            data = json.loads(txt)
        except Exception:
            data = {"ok": False, "error": "bad benchmark JSON", "raw": txt[:300]}
    else:
        data = {"ok": False, "error": "no benchmark output in DOM"}
        # keep a few useful stderr lines when the GPU process failed to start
        hints = [l for l in err.splitlines() if any(k in l.lower() for k in
                 ("gpu process", "library validation", "nvmtl", "failed to launch", "exiting gpu", "fatal"))]
        if hints: data["stderr_hints"] = hints[:8]
    res["result"] = data
    if mode == "nvidia" and data.get("renderer"):
        r = data["renderer"].lower()
        res["nvidia_selected"] = ("nvmtl" in r or "nvk" in r or "nvidia" in r or "geforce" in r) and "intel" not in r
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--modes", default="intel,nvidia")
    ap.add_argument("--timeout", type=int, default=90)
    ap.add_argument("--out", default=os.path.join(ROOT, "auto", "results", "chrome_bench.json"))
    args = ap.parse_args()
    report = {"timestamp": time.strftime("%Y-%m-%d %H:%M:%S"), "results": []}
    for mode in [m.strip() for m in args.modes.split(",") if m.strip()]:
        r = run_mode(mode, args.timeout)
        report["results"].append(r)
        d = r.get("result", {})
        if d.get("ok"):
            print("%-8s %-8s median %8.1f ms  (%s)" % (mode, "OK", d.get("median_ms", 0), d.get("renderer", "")))
        else:
            print("%-8s %-8s %s" % (mode, "FAIL", d.get("error", "unknown")))
            if mode == "nvidia" and "library validation" in " ".join(r.get("result", {}).get("stderr_hints", [])).lower():
                print("  hint: Chrome hardened runtime rejected the ad-hoc NVMTLDriver; Library Validation must allow it")
    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w") as f:
        json.dump(report, f, indent=2, ensure_ascii=False)
    print("written:", args.out)

if __name__ == "__main__":
    main()
