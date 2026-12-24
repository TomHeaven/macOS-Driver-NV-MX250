#!/usr/bin/env python3
"""Windowed (non-headless) Chrome GPU test: verify NVMTL/NVK renders a real Chrome window and that the
WindowServer/Intel desktop actually shows the rendered colour.

Runs Chrome with a temporary profile, loads a local page whose full-window WebGL2 canvas clears to
RGBA(1.0, 0.0, 0.5, 1.0) (magenta), reports the ANGLE renderer to the local server, then checks:
  * WebGL renderer/vendor and pixel readback;
  * the Chrome window is on-screen and its WindowServer capture centre pixel is the rendered magenta.

Usage:
  python3 scripts/chrome_gui_test.py --mode nvidia
  python3 scripts/chrome_gui_test.py --mode intel
"""
import argparse, http.server, json, os, shutil, signal, subprocess, sys, threading, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import nvmtl_run

TMP = os.path.join(ROOT, "tmp")
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
WINCHECK_SRC = os.path.join(ROOT, "scripts", "wincheck.m")
WINCHECK_BIN = os.path.join(TMP, "wincheck")

PAGE = b"""<!doctype html><html><head><meta charset="utf-8"><title>nvmtl-gui-test</title>
<style>html,body{margin:0;height:100%;overflow:hidden;background:#000}canvas{display:block;width:100vw;height:100vh}</style>
</head><body><canvas id="c" width="800" height="600"></canvas><script>
const c=document.getElementById('c');
const gl=c.getContext('webgl2')||c.getContext('webgl');
let msg={ok:false,renderer:'NO_GL'};
if(gl){
  const d=gl.getExtension('WEBGL_debug_renderer_info');
  msg.vendor=d?gl.getParameter(d.UNMASKED_VENDOR_WEBGL):'';
  msg.renderer=d?gl.getParameter(d.UNMASKED_RENDERER_WEBGL):'';
  msg.version=gl.getParameter(gl.VERSION);
  gl.viewport(0,0,c.width,c.height);
  gl.clearColor(1.0,0.0,0.5,1.0);
  gl.clear(gl.COLOR_BUFFER_BIT);
  gl.finish();
  const px=new Uint8Array(4);
  gl.readPixels(c.width/2,c.height/2,1,1,gl.RGBA,gl.UNSIGNED_BYTE,px);
  msg.pixel=Array.from(px);
  msg.ok=true;
  let frames=0;
  function loop(){ gl.clear(gl.COLOR_BUFFER_BIT); frames++; msg.frames=frames; requestAnimationFrame(loop); }
  requestAnimationFrame(loop);
}
fetch('/report',{method:'POST',body:JSON.stringify(msg)});
</script></body></html>"""

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(PAGE))); self.end_headers(); self.wfile.write(PAGE)
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        try: REPORT.append(json.loads(body))
        except Exception: REPORT.append({"ok": False, "raw": body[:200].decode("utf-8", "replace")})
        self.send_response(204); self.end_headers()

REPORT = []
def ensure_wincheck():
    if not os.path.exists(WINCHECK_BIN) or os.path.getmtime(WINCHECK_BIN) < os.path.getmtime(WINCHECK_SRC):
        subprocess.run(["xcrun", "clang", "-arch", "x86_64", "-fobjc-arc",
                        "-framework", "Foundation", "-framework", "CoreGraphics",
                        "-o", WINCHECK_BIN, WINCHECK_SRC], check=True)
    return WINCHECK_BIN

def find_windows(pid):
    out = subprocess.run([ensure_wincheck(), str(pid)], capture_output=True, text=True, timeout=5).stdout
    ws = []; screen = None
    for line in out.splitlines():
        d = {}
        for tok in line.split():
            if "=" in tok:
                k, v = tok.split("=", 1); d[k] = v
        if line.startswith("screen "):
            try:
                screen = {k: float(d[k]) for k in ("w", "h", "pxw", "pxh") if k in d}
            except Exception:
                pass
            continue
        try:
            ws.append({"id": int(d["id"]), "onscreen": int(d.get("onscreen", 0)),
                       "layer": int(d.get("layer", 0)), "owner": d.get("owner", ""),
                       "x": int(d.get("x", 0)), "y": int(d.get("y", 0)),
                       "w": int(d.get("w", 0)), "h": int(d.get("h", 0))})
        except Exception:
            pass
    return ws, screen

def sample_image_center(path):
    try:
        from PIL import Image
        im = Image.open(path).convert("RGBA")
        w, h = im.size
        # average a small patch at the centre to tolerate scaling/antialiasing
        px = []
        for dy in (-2, 0, 2):
            for dx in (-2, 0, 2):
                px.append(im.getpixel((w // 2 + dx, h // 2 + dy)))
        r = sum(p[0] for p in px) // len(px); g = sum(p[1] for p in px) // len(px)
        b = sum(p[2] for p in px) // len(px); a = sum(p[3] for p in px) // len(px)
        return {"size": [w, h], "rgba": [r, g, b, a]}
    except Exception as e:
        return {"error": str(e)}

def run(mode, timeout, out_path):
    prof = os.path.join(TMP, "chrome_gui_profiles", "%s_%d" % (mode, int(time.time())))
    shutil.rmtree(prof, ignore_errors=True); os.makedirs(prof, exist_ok=True)
    REPORT.clear()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    url = "http://127.0.0.1:%d/" % port
    chrome_args = ["--user-data-dir=" + prof, "--no-first-run", "--no-default-browser-check",
                   "--disable-gpu-sandbox", "--disable-background-networking", "--disable-sync",
                   "--disable-features=Translate", "--window-size=800,600", "--window-position=80,80",
                   "--new-window", url]
    env = dict(os.environ)
    if mode == "nvidia":
        wrapper = nvmtl_run.make_gpu_launcher(mode="only")
        chrome_args = ["--gpu-launcher=" + wrapper] + chrome_args
        env["NVMTL_FORCE"] = "1"
    cmd = [CHROME] + chrome_args
    errpath = os.path.join(TMP, "chrome_gui_%s.err" % mode)
    ferr = open(errpath, "wb")
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=ferr, env=env, start_new_session=True)
    t0 = time.time()
    while time.time() - t0 < timeout and p.poll() is None:
        if REPORT and REPORT[-1].get("frames", 0) >= 3:
            break
        time.sleep(0.2)
    took = round(time.time() - t0, 2)
    report = REPORT[-1] if REPORT else {"ok": False, "error": "timeout waiting for page report"}
    time.sleep(1.0)
    alive = p.poll() is None
    windows, screen = find_windows(p.pid) if alive else ([], None)
    chosen = None
    for w in windows:
        if w["onscreen"] and w["w"] >= 200 and w["h"] >= 200 and (chosen is None or w["w"] * w["h"] > chosen["w"] * chosen["h"]):
            chosen = w
    shot = os.path.join(TMP, "chrome_gui_%s.png" % mode)
    try: os.remove(shot)
    except FileNotFoundError: pass
    pixel = None; cap_info = {"method": None, "error": None}
    if chosen:
        sys.path.insert(0, os.path.join(ROOT, "tools"))
        import screencap_io as screencap
        if not screencap.preflight():
            cap_info["method"] = "skipped-tcc"
            cap_info["error"] = "Screen Recording permission missing for tools/screencap"
        else:
            for attempt in range(4):
                capdir = os.path.join(TMP, "chrome_cap_%s" % mode)
                shutil.rmtree(capdir, ignore_errors=True)
                os.makedirs(capdir, exist_ok=True)
                r = screencap.capture(count=1, rect=(chosen["x"], chosen["y"], chosen["w"], chosen["h"]),
                                      ppm_dir=capdir)
                if r["rc"] == 0:
                    ppm = os.path.join(capdir, "frame_000000.ppm")
                    if os.path.exists(ppm):
                        pixel = sample_image_center(ppm); cap_info["method"] = "helper-window"
                        if pixel and "rgba" in pixel and pixel["rgba"][0] >= 200 and pixel["rgba"][1] <= 80 and 70 <= pixel["rgba"][2] <= 190:
                            break
                    else:
                        cap_info["error"] = "helper produced no PPM"
                    time.sleep(0.7)
                    continue
                cap_info["error"] = (r.get("stderr") or r.get("stdout") or "")[:300]
                if r["rc"] == 3:
                    cap_info["method"] = "skipped-tcc"
                    break
                time.sleep(0.7)
    # clean up our Chrome process group
    exited_cleanly = False
    try:
        os.killpg(p.pid, signal.SIGTERM)
    except Exception:
        pass
    try:
        p.wait(timeout=5); exited_cleanly = True
    except Exception:
        try: os.killpg(p.pid, signal.SIGKILL)
        except Exception: pass
        try: p.wait(timeout=5)
        except Exception: pass
    ferr.close()
    try: srv.shutdown()
    except Exception: pass
    res = {
        "mode": mode, "elapsed_s": took, "chrome_pid": p.pid, "windows": windows,
        "chosen_window": chosen, "report": report,
        "window_center": pixel, "capture": cap_info, "screen": screen,
        "exited_cleanly": exited_cleanly,
        "magenta_ok": bool(pixel and "rgba" in pixel and
                           pixel["rgba"][0] >= 200 and pixel["rgba"][1] <= 80 and
                           70 <= pixel["rgba"][2] <= 190 and pixel["rgba"][3] >= 240),
        "renderer_is_nvidia": ("NVMTL" in str(report.get("renderer", "")) or "NVIDIA" in str(report.get("renderer", ""))) and "Intel" not in str(report.get("renderer", "")),
        "stderr_path": errpath,
    }
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with open(out_path, "w") as f: json.dump(res, f, indent=2, ensure_ascii=False)
    return res

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["intel", "nvidia"], default="nvidia")
    ap.add_argument("--timeout", type=int, default=30)
    ap.add_argument("--out", default=None)
    args = ap.parse_args()
    out = args.out or os.path.join(ROOT, "auto", "results", "chrome_gui_%s.json" % args.mode)
    r = run(args.mode, args.timeout, out)
    rep = r["report"]
    print("%s: report_ok=%s renderer=%s window=%s center=%s magenta_ok=%s exited_cleanly=%s" % (
        args.mode, rep.get("ok"), rep.get("renderer"), r["chosen_window"], r["window_center"],
        r["magenta_ok"], r["exited_cleanly"]))
    print("written:", out)
    ok = bool(rep.get("ok")) and r["magenta_ok"] and r["exited_cleanly"] and \
         (r["renderer_is_nvidia"] if args.mode == "nvidia" else True)
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
