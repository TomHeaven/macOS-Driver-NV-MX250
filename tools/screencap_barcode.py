#!/usr/bin/env python3
"""Barcode strip sampler built on the stable tools/screencap helper.

Replaces the temporary C tools tmp/vidcap and tmp/vidpace (which triggered new Screen Recording prompts every
time they were recompiled). Captures only a thin horizontal strip through the 16 barcode cell centres via
tools/screencap, decodes the 16-bit frame counter in Python, and writes a TSV compatible with
scripts/ppt_video_order.py and scripts/video_pace_bench.py:
    t_ms  idx  cap_ms  w  h  margin  minm  maxm
(idx is -1 when the strip is not a valid barcode frame).

Usage (CLI, optional):
    python3 tools/screencap_barcode.py --seconds 16 --fps 15 --tsv out.tsv [--dumpdir DIR]

Python:
    import screencap_barcode as sb
    r = sb.sample(seconds=16, fps=15, tsv="tmp/v.tsv")
    print(r)  # {"rc":0,"samples":...,"valid":...,"last":...}
"""
import argparse, glob, os, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import screencap_io as sc

REF_W, REF_H = 3000.0, 2000.0
VID_W, VID_H = 1280.0, 720.0
CELL_PITCH, CELL_X0, CELL_CENTER_Y = 72.0, 36.0, 92.0

# strip geometry in full-display pixels (same as the old vidpace tool)
VIDEO_H = REF_W * 9.0 / 16.0
TOP = (REF_H - VIDEO_H) / 2.0
CY_FULL = TOP + CELL_CENTER_Y * (VIDEO_H / VID_H)
OX_FULL = (CELL_X0 - 24.0) * (REF_W / VID_W)
X1_FULL = (CELL_X0 + 15.0 * CELL_PITCH + 60.0 + 24.0) * (REF_W / VID_W)
OY_FULL = CY_FULL - 8.0
H_FULL = 16.0


def display_info():
    """Return dict for main display from `screencap --list`."""
    lines = sc.list_displays()
    best = None
    for ln in lines:
        p = ln.split()
        if len(p) < 3 or p[0] != "display":
            continue
        d = {"id": int(p[1].rstrip(":"))}
        i = 2
        while i < len(p):
            tok = p[i]
            if tok.startswith("bounds_pts="):
                xy = tok.split("=", 1)[1].split(",")
                if i + 1 < len(p) and "x" in p[i + 1]:
                    wh = p[i + 1].split("x")
                    try:
                        d["bounds"] = (float(xy[0]), float(xy[1]), float(wh[0]), float(wh[1]))
                    except (ValueError, IndexError):
                        pass
                i += 2
                continue
            if "=" in tok:
                k, v = tok.split("=", 1)
                if k in ("pixels", "mode_pts", "mode_px"):
                    try:
                        a, b = v.split("x"); d[k] = (int(a), int(b))
                    except ValueError:
                        pass
                elif k == "main":
                    try: d["main"] = int(v)
                    except ValueError: pass
            i += 1
        if d.get("main") == 1:
            best = d
            break
        if best is None:
            best = d
    if not best or "bounds" not in best:
        raise RuntimeError("cannot parse screencap --list output: %r" % (lines,))
    if "mode_px" not in best:
        best["mode_px"] = best.get("pixels", (int(REF_W), int(REF_H)))
    return best


def video_rect_fullscreen():
    """Video rectangle (x, y, w, h) in display pixels for the full-screen 16:9 slideshow on this display."""
    return (0.0, (REF_H - VIDEO_H) / 2.0, REF_W, VIDEO_H)


def strip_layout(info, video_rect=None):
    """Geometry for sampling the 16 barcode cells drawn in a 1280x720 video rendered into the display-pixel
    rectangle `video_rect` (x, y, w, h; default = full-screen slideshow). Returns (rect_pts, geom): rect_pts is the
    capture rectangle in display points, geom holds the cell centres in captured-image pixels and averaging radii.
    A non-fullscreen window (e.g. PowerPoint "browsed by an individual" slideshow window) renders the same slide
    scaled into the window, so the cell positions are a pure linear map of the video rectangle."""
    if video_rect is None:
        video_rect = video_rect_fullscreen()
    vx, vy, vw, vh = [float(v) for v in video_rect]
    bx, by, bw, bh = info["bounds"]
    pw, ph = info["mode_px"]
    sx = pw / bw if bw else 1.0
    sy = ph / bh if bh else 1.0
    tx = vw / VID_W
    ty = vh / VID_H
    x0 = vx + (CELL_X0 - 24.0) * tx
    x1 = vx + (CELL_X0 + 15.0 * CELL_PITCH + 60.0 + 24.0) * tx
    cy = vy + CELL_CENTER_Y * ty
    scale = vw / REF_W if vw else 1.0
    half = max(4.0, 8.0 * scale)
    y0 = cy - half
    h = 2.0 * half
    rect_pts = (bx + x0 / sx, by + y0 / sy, (x1 - x0) / sx, h / sy)
    geom = {
        "cx": [vx + (CELL_X0 + i * CELL_PITCH + 30.0) * tx - x0 for i in range(16)],
        "cy": cy - y0,
        "rx": max(2, int(round(8.0 * scale))),
        "ry": max(2, int(round(6.0 * scale))),
    }
    return rect_pts, geom


def strip_rect_pts(info):
    """Capture rectangle (display points) for the default full-screen slideshow barcode strip."""
    return strip_layout(info, None)[0]


def decode_strip_geom(b, W, H, bpr, geom):
    """Decode the 16-bit barcode with an explicit cell geometry (from strip_layout)."""
    good, val, mg, mn, mx = 1, 0, 999.0, 999.0, -1.0
    cy = int(round(geom["cy"]))
    r, ry = int(geom["rx"]), int(geom["ry"])
    if not b:
        return -1, 999.0, 999.0, -1.0
    for i in range(16):
        cx = int(round(geom["cx"][i]))
        if cx - r < 0 or cx + r >= W or cy - ry < 0 or cy + ry >= H:
            good = 0
            continue
        tot, cnt = 0, 0
        for y in range(cy - ry, cy + ry, 2):
            base = y * bpr
            for x in range(cx - r, cx + r, 2):
                p = base + x * 4
                tot += b[p] + b[p + 1] + b[p + 2]
                cnt += 3
        mean = tot / cnt if cnt else 0.0
        m = mean - 128.0 if mean > 128 else 128.0 - mean
        if m < mg: mg = m
        if mean < mn: mn = mean
        if mean > mx: mx = mean
        if not (mean < 90 or mean > 165):
            good = 0
        if mean > 128:
            val |= (1 << i)
    if not good or mg < 80 or val < 0 or val >= 65535:
        return -1, mg, mn, mx
    return val, mg, mn, mx


def _default_geom():
    return strip_layout({"bounds": (0.0, 0.0, REF_W, REF_H), "mode_px": (int(REF_W), int(REF_H))}, None)[1]


def decode_strip(b, W, H, bpr):
    """Decode 16-bit barcode from a strip image (default full-screen geometry); returns (idx, margin, minm, maxm)."""
    return decode_strip_geom(b, W, H, bpr, _default_geom())


def dump_strip_ppm(path, b, W, H, bpr):
    try:
        with open(path, "wb") as o:
            o.write(("P6\n%d %d\n255\n" % (W, H)).encode())
            row = bytearray(W * 3)
            for y in range(H):
                base = y * bpr
                for x in range(W):
                    p = base + x * 4
                    row[x * 3 + 0] = b[p + 2]
                    row[x * 3 + 1] = b[p + 1]
                    row[x * 3 + 2] = b[p + 0]
                o.write(row)
    except OSError:
        pass


def sample(seconds=16.0, fps=15.0, tsv="vidcap.tsv", dumpdir=None, allow_prompt=False, keep_raw=None,
           video_rect=None):
    """Capture barcode strip for `seconds` at `fps` Hz and write TSV.
    video_rect=(x, y, w, h) in display pixels selects a non-fullscreen video rectangle (e.g. a slideshow window);
    default None = the full-screen slideshow layout.
    Returns {"rc":0, "samples":N, "valid":N, "avg_cap_ms":..., "max_cap_ms":..., "last":idx} or rc=3 TCC_DENIED."""
    info = display_info()
    rect, geom = strip_layout(info, video_rect)
    raw = keep_raw or os.path.join(os.path.dirname(os.path.abspath(tsv)) or ".", "_screencap_strip.raw")
    os.makedirs(os.path.dirname(os.path.abspath(raw)) or ".", exist_ok=True)
    r = sc.capture(seconds=seconds, fps=fps, rect=rect, out=raw, allow_prompt=allow_prompt, quiet=True)
    if r["rc"] != 0:
        try: os.unlink(raw)
        except OSError: pass
        return {"rc": r["rc"], "stderr": r["stderr"], "stdout": r["stdout"], "samples": 0, "valid": 0,
                "avg_cap_ms": 0.0, "max_cap_ms": 0.0, "last": -1, "tcc_denied": r["rc"] == 3}
    if dumpdir:
        os.makedirs(dumpdir, exist_ok=True)
    samples = valid = 0
    sumcap = maxcap = 0.0
    prev = -1
    novalid_dumps = 0
    with open(tsv, "w") as f:
        f.write("t_ms\tidx\tcap_ms\tw\th\tmargin\tminm\tmaxm\n")
        try:
            for fr in sc.iter_raw(raw):
                t_ms = fr["t_ns"] / 1e6
                cap_ms = fr["cap_ns"] / 1e6
                idx, mg, mn, mx = decode_strip_geom(fr["data"], fr["w"], fr["h"], fr["bpr"], geom)
                if idx >= 0:
                    valid += 1
                f.write("%.2f\t%d\t%.2f\t%d\t%d\t%.1f\t%.1f\t%.1f\n" %
                        (t_ms, idx, cap_ms, fr["w"], fr["h"], mg, mn, mx))
                if dumpdir and idx >= 0 and prev >= 0 and idx < prev - 2:
                    dump_strip_ppm(os.path.join(dumpdir, "jump_%03d_%03d_%d.ppm" % (prev, idx, int(t_ms))),
                                   fr["data"], fr["w"], fr["h"], fr["bpr"])
                if dumpdir and idx < 0 and novalid_dumps < 2 and (t_ms > 2500.0 and (novalid_dumps == 0 or t_ms > 9000.0)):
                    dump_strip_ppm(os.path.join(dumpdir, "noframe_%d.ppm" % int(t_ms)),
                                   fr["data"], fr["w"], fr["h"], fr["bpr"])
                    novalid_dumps += 1
                sumcap += cap_ms
                if cap_ms > maxcap: maxcap = cap_ms
                samples += 1
                prev = idx
        finally:
            pass
    if not keep_raw:
        try: os.unlink(raw)
        except OSError: pass
    return {"rc": 0, "samples": samples, "valid": valid,
            "avg_cap_ms": round(sumcap / samples, 2) if samples else 0.0,
            "max_cap_ms": round(maxcap, 2), "last": prev, "tcc_denied": False,
            "stdout": "samples=%d valid=%d avg_cap_ms=%.2f max_cap_ms=%.2f last=%d" %
                      (samples, valid, (sumcap / samples if samples else 0.0), maxcap, prev)}


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=16.0)
    ap.add_argument("--fps", type=float, default=15.0)
    ap.add_argument("--tsv", default="vidcap.tsv")
    ap.add_argument("--dumpdir", default=None)
    ap.add_argument("--allow-prompt", action="store_true")
    ap.add_argument("--keep-raw", default=None)
    a = ap.parse_args()
    r = sample(seconds=a.seconds, fps=a.fps, tsv=a.tsv, dumpdir=a.dumpdir, allow_prompt=a.allow_prompt,
               keep_raw=a.keep_raw)
    if r["rc"] == 3:
        print("TCC_DENIED: " + r.get("stderr", ""), file=sys.stderr)
        sys.exit(3)
    if r["rc"] != 0:
        print("screencap error rc=%d: %s" % (r["rc"], r.get("stderr", "")), file=sys.stderr)
        sys.exit(r["rc"])
    print(r["stdout"])
