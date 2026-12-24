#!/usr/bin/env python3
"""Python side of tools/ScreenCap.app (stable Screen Recording helper).

Usage:
  import screencap_io as sc
  if not sc.preflight(): print("grant Screen Recording to tools/ScreenCap.app")
  r = sc.capture(seconds=16, fps=15, out="tmp/cap.raw")
  for f in sc.iter_raw("tmp/cap.raw"):
      # f = {"t_ns","cap_ns","w","h","bpr","data"} ; data is BGRA8 bytes (bytes_per_row stride)
      ...
"""
import os, struct, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
HELPER = os.path.join(HERE, "ScreenCap.app", "Contents", "MacOS", "screencap")
HDR = struct.Struct("<8sIIII")
REC = struct.Struct("<QQIIII")
MAGIC = b"SCAP1\x00\x00\x00"


def run(args, check=False):
    p = subprocess.run([HELPER] + [str(a) for a in args], capture_output=True, text=True)
    if check and p.returncode != 0:
        raise RuntimeError("screencap failed (%d): %s" % (p.returncode, (p.stderr or p.stdout).strip()))
    return p


def preflight():
    """True if Screen Recording is granted; returns False without showing a prompt."""
    return run(["--preflight"]).returncode == 0


def request_permission():
    """Ask macOS to show the Screen Recording prompt / open the matching Settings pane."""
    return run(["--request-permission"]).returncode == 0


def list_displays():
    return run(["--list"], check=True).stdout.strip().splitlines()


def capture(seconds=None, fps=10, count=None, rect=None, out=None, ppm_dir=None, tsv=None,
            display=None, allow_prompt=False, quiet=True):
    """Run the helper. rect is (x, y, w, h) in display points.
    Returns {"rc", "stdout", "stderr"}; rc 3 means TCC permission missing (no prompt unless allow_prompt)."""
    args = []
    if seconds is not None:
        args += ["--seconds", seconds]
    if count is not None:
        args += ["--count", count]
    args += ["--fps", fps]
    if rect is not None:
        args += ["--rect", "%g,%g,%g,%g" % tuple(rect)]
    if display is not None:
        args += ["--display", display]
    if out:
        args += ["--out", out]
    if ppm_dir:
        args += ["--ppm-dir", ppm_dir]
    if tsv:
        args += ["--tsv", tsv]
    if allow_prompt:
        args += ["--allow-prompt"]
    if quiet:
        args += ["--quiet"]
    p = run(args)
    return {"rc": p.returncode, "stdout": p.stdout.strip(), "stderr": p.stderr.strip()}


def iter_raw(path):
    """Yield frames from a SCAP1 raw stream."""
    with open(path, "rb") as f:
        head = f.read(HDR.size)
        if len(head) != HDR.size:
            raise ValueError("truncated SCAP1 header")
        magic, version, fmt, hsize, _ = HDR.unpack(head)
        if magic != MAGIC or version != 1 or fmt != 0:
            raise ValueError("not a SCAP1 v1 BGRA stream")
        if hsize > HDR.size:
            f.read(hsize - HDR.size)
        while True:
            rh = f.read(REC.size)
            if not rh:
                return
            if len(rh) != REC.size:
                raise ValueError("truncated record header")
            t_ns, cap_ns, w, h, bpr, dlen = REC.unpack(rh)
            data = f.read(dlen)
            if len(data) != dlen:
                raise ValueError("truncated frame data")
            yield {"t_ns": t_ns, "cap_ns": cap_ns, "w": w, "h": h, "bpr": bpr, "data": data}


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--preflight":
        print("SCREENCAP_PERMISSION=%d" % (1 if preflight() else 0)); sys.exit(0 if preflight() else 3)
    p = run(sys.argv[1:])
    sys.stdout.write(p.stdout); sys.stderr.write(p.stderr); sys.exit(p.returncode)
