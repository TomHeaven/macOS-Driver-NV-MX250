#!/usr/bin/env python3
"""Per-application NVIDIA Metal (NVMTL/NVK) launcher / wrapper.

Builds and signs scripts/nvmtl_force.m (an env-gated Metal device selector) into
tmp/nvmtl-force/libnvmtl_force.dylib, then launches a chosen application with NVMTL as its
default/enumerated Metal device.  Only that process (and its children) is affected.

Usage:
  nvmtl_run.py [--mode only|default] [--log PATH] -- COMMAND [ARGS...]
  nvmtl_run.py [--mode only|default] [--log PATH] --chrome [CHROME_ARGS...]
  nvmtl_run.py [--mode only|default] [--log PATH] --app /path/App.app [--args ARGS...]
  nvmtl_run.py [--mode only|default] [--log PATH] --make-wrapper
  nvmtl_run.py --self-test

Modes:
  only     (default) MTLCreateSystemDefaultDevice() returns NVMTL; MTLCopyAllDevices() exposes ONLY NVMTL
  default  MTLCreateSystemDefaultDevice() returns NVMTL; MTLCopyAllDevices() lists NVMTL first plus Intel
"""
import argparse, os, shlex, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
BUILD_DIR = os.path.join(TMP, "nvmtl-force")
SRC = os.path.join(ROOT, "scripts", "nvmtl_force.m")
DYLIB = os.path.join(BUILD_DIR, "libnvmtl_force.dylib")
WRAPPER = os.path.join(BUILD_DIR, "gpu-launcher.sh")
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

def ensure_dylib(rebuild=False):
    os.makedirs(BUILD_DIR, exist_ok=True)
    if rebuild or not os.path.exists(DYLIB) or os.path.getmtime(DYLIB) < os.path.getmtime(SRC):
        tmp = DYLIB + ".new"
        cmd = ["xcrun", "clang", "-arch", "x86_64", "-dynamiclib", "-fblocks",
               "-framework", "Foundation", "-framework", "Metal", "-o", tmp, SRC]
        subprocess.run(cmd, check=True)
        subprocess.run(["codesign", "-f", "-s", "-", tmp], check=True)
        subprocess.run(["codesign", "-v", "--strict", tmp], check=True)
        os.replace(tmp, DYLIB)
    return DYLIB

def _norm_mode(mode):
    if mode in ("1", "only", "all"):
        return "1"
    if mode == "default":
        return "default"
    raise SystemExit("invalid --mode %r (use only or default)" % mode)

def make_gpu_launcher(mode="only", log_path=None, rebuild=False):
    """Write the --gpu-launcher wrapper used for Chromium/Chrome GPU processes."""
    ensure_dylib(rebuild=rebuild)
    mode = _norm_mode(mode)
    lines = ["#!/bin/bash",
             "export NVMTL_FORCE=%s" % shlex.quote(mode),
             "export DYLD_INSERT_LIBRARIES=%s%s" % (
                 shlex.quote(DYLIB),
                 '${DYLD_INSERT_LIBRARIES:+:$DYLD_INSERT_LIBRARIES}')]
    if log_path:
        lines.append("export NVMTL_FORCE_LOG=%s" % shlex.quote(os.path.abspath(log_path)))
    lines.append('exec "$@"')
    with open(WRAPPER, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(WRAPPER, 0o755)
    return WRAPPER

def _dyld_path_env():
    existing = os.environ.get("DYLD_INSERT_LIBRARIES", "")
    parts = [p for p in existing.split(":") if p]
    if DYLIB not in parts:
        parts.insert(0, DYLIB)
    return ":".join(parts)

def run_direct(argv, mode="only", log_path=None, rebuild=False):
    ensure_dylib(rebuild=rebuild)
    env = dict(os.environ)
    env["NVMTL_FORCE"] = _norm_mode(mode)
    env["DYLD_INSERT_LIBRARIES"] = _dyld_path_env()
    if log_path:
        env["NVMTL_FORCE_LOG"] = os.path.abspath(log_path)
    os.execvpe(argv[0], argv, env)

def run_chrome(chrome_args, mode="only", log_path=None, rebuild=False):
    wrapper = make_gpu_launcher(mode=mode, log_path=log_path, rebuild=rebuild)
    env = dict(os.environ)
    env["NVMTL_FORCE"] = _norm_mode(mode)
    if log_path:
        env["NVMTL_FORCE_LOG"] = os.path.abspath(log_path)
    # --gpu-launcher is consumed by Chrome and is not forwarded to the GPU helper.
    argv = [CHROME, "--gpu-launcher=" + wrapper] + list(chrome_args)
    os.execvpe(argv[0], argv, env)

def run_app(app, app_args, mode="only", log_path=None, rebuild=False):
    ensure_dylib(rebuild=rebuild)
    env = dict(os.environ)
    env["NVMTL_FORCE"] = _norm_mode(mode)
    env["DYLD_INSERT_LIBRARIES"] = _dyld_path_env()
    if log_path:
        env["NVMTL_FORCE_LOG"] = os.path.abspath(log_path)
    # open(1) --env sets the environment for the launched application (and its children).
    argv = ["open", "-na", app]
    argv += ["--env", "NVMTL_FORCE=" + env["NVMTL_FORCE"]]
    argv += ["--env", "DYLD_INSERT_LIBRARIES=" + env["DYLD_INSERT_LIBRARIES"]]
    if log_path:
        argv += ["--env", "NVMTL_FORCE_LOG=" + env["NVMTL_FORCE_LOG"]]
    if app_args:
        argv += ["--args"] + list(app_args)
    os.execvpe(argv[0], argv, env)

def self_test():
    ensure_dylib(rebuild=True)
    test_src = os.path.join(TMP, "nvmtl_force_selftest.m")
    test_bin = os.path.join(BUILD_DIR, "nvmtl_force_selftest")
    with open(test_src, "w") as f:
        f.write('''#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
int main(void) {
  @autoreleasepool {
    id def = MTLCreateSystemDefaultDevice();
    NSArray *all = MTLCopyAllDevices();
    printf("def=%s all=%lu first=%s\\n", def ? [[def name] UTF8String] : "(nil)",
           (unsigned long)all.count, all.count ? [[all[0] name] UTF8String] : "(nil)");
  }
  return 0;
}
''')
    subprocess.run(["xcrun", "clang", "-arch", "x86_64", "-fobjc-arc",
                    "-framework", "Foundation", "-framework", "Metal",
                    "-o", test_bin, test_src], check=True)
    def run(env_extra):
        env = dict(os.environ); env.pop("NVMTL_FORCE", None)
        env.update(env_extra)
        env["DYLD_INSERT_LIBRARIES"] = DYLIB
        p = subprocess.run([test_bin], env=env, capture_output=True, text=True, timeout=30)
        return p.returncode, (p.stdout.strip().splitlines() or [""])[-1]
    off = run({})
    only = run({"NVMTL_FORCE": "1"})
    default = run({"NVMTL_FORCE": "default"})
    print("pass-through:", off)
    print("only        :", only)
    print("default     :", default)
    ok = ("all=2" in off[1] and "def=Intel" in off[1] and
          "all=1" in only[1] and "NVMTL" in only[1] and
          "all=2" in default[1] and "first=Graphics Device (NVMTL" in default[1] and
          "def=Graphics Device (NVMTL" in default[1])
    print("SELF-TEST", "OK" if ok else "FAIL")
    return 0 if ok else 1

def main():
    argv = sys.argv[1:]
    mode = "only"; log_path = None; rebuild = False
    while argv:
        if argv[0] == "--mode":
            if len(argv) < 2: raise SystemExit("--mode needs a value")
            mode = argv[1]; argv = argv[2:]
        elif argv[0] == "--log":
            if len(argv) < 2: raise SystemExit("--log needs a path")
            log_path = argv[1]; argv = argv[2:]
        elif argv[0] == "--rebuild":
            rebuild = True; argv = argv[1:]
        elif argv[0] in ("-h", "--help"):
            print(__doc__); return 0
        else:
            break
    if not argv:
        print(__doc__); return 2
    if argv[0] == "--self-test":
        return self_test()
    if argv[0] == "--make-wrapper":
        print(make_gpu_launcher(mode=mode, log_path=log_path, rebuild=rebuild)); return 0
    if argv[0] == "--chrome":
        run_chrome(argv[1:], mode=mode, log_path=log_path, rebuild=rebuild); return 0
    if argv[0] == "--app":
        if len(argv) < 2: raise SystemExit("--app needs an application path")
        app = argv[1]; rest = argv[2:]
        if rest and rest[0] == "--args": rest = rest[1:]
        run_app(app, rest, mode=mode, log_path=log_path, rebuild=rebuild); return 0
    if argv[0] == "--":
        argv = argv[1:]
    if not argv:
        raise SystemExit("missing command")
    run_direct(argv, mode=mode, log_path=log_path, rebuild=rebuild)
    return 0

if __name__ == "__main__":
    sys.exit(main())
