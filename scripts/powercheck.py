#!/usr/bin/env python3
"""Power / thermal / sleep-readiness check for the legacy-RM NVIDIA stack (test34).

Usage: powercheck.py <result_dir> <mtlprobe> <run_timeout.py>

Checks (all non-destructive; does NOT trigger S3 sleep):
  1. NVAccel publishes a valid GPU temperature (TSENS) and is in the normal power state.
  2. No process/driver holds a PreventSystemSleep assertion attributable to the test stack.
  3. Record whether NVAccel / NVRMLegacy define system sleep/resume hooks (expected: none on
     the legacy 387-RM path -> S3 sleep/wake is unsupported and must stay documented).
  4. Idle soak: sample temperature every 2 s; must stay in a sane range.
  5. Run mtlprobe once: must exit rc=0 with RESULT OK; temperature after load stays sane.
  6. Post-load: NVRMLegacy status properties all 0, chanWin >= 1.
  7. Kernel driver log scan (last 15 min): no panic/fault/timeout/FAILED lines.
Prints human-readable lines and ends with "RESULT OK: ..." or "RESULT FAIL: ...".
"""
import os
import re
import subprocess
import sys
import time


def run(cmd, timeout=30, env=None):
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           timeout=timeout, env=env, text=True, errors="replace")
        return p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        out = e.stdout or ""
        if isinstance(out, bytes):
            out = out.decode("utf-8", "replace")
        return 124, out + "\n<timeout>\n"
    except OSError as e:
        return 127, "<exec error: %s>\n" % e


def parse_nvaccel(ioreg_text):
    """Return dict of interesting NVAccel properties."""
    d = {}
    i = ioreg_text.find("+-o NVAccel")
    seg = ioreg_text[i:i + 60000] if i >= 0 else ""
    m = re.search(r'"PerformanceStatistics" = \{([^}]*)\}', seg)
    if m:
        tm = re.search(r'"Temperature\(C\)"=(-?\d+)', m.group(1))
        if tm:
            d["temp"] = int(tm.group(1))
        um = re.search(r'"Device Utilization %"=(-?\d+)', m.group(1))
        if um:
            d["util"] = int(um.group(1))
    for key in ("NVAccelHeadless", "NVAccelEnableCount", "MetalPluginName", "IOProbeScore"):
        km = re.search(r'"%s" = ([^\n}]+)' % re.escape(key), seg)
        if km:
            d[key] = km.group(1).strip().strip('"')
    pm = re.search(r'"IOPowerManagement" = \{([^}]*)\}', seg)
    if pm:
        d["IOPowerManagement"] = pm.group(1)
    return d


def parse_nvrmlegacy_state(ioreg_text):
    st = {}
    for key in ("chanStatus", "tsgStatus", "ctxStatus", "ctxAllocStatus",
                "memStatus", "vaStatus", "chanWin"):
        m = re.search(r'"%s" = (-?\d+)' % key, ioreg_text)
        if m:
            st[key] = int(m.group(1))
    return st


def parse_assertions(text):
    res = {"prevent_system_sleep": None, "offenders": [], "kernel_lines": []}
    m = re.search(r'^\s*PreventSystemSleep\s+(\d+)', text, re.M)
    if m:
        res["prevent_system_sleep"] = int(m.group(1))
    for line in text.splitlines():
        if "pid " in line and re.search(r'nullmoth|nvaccel|nvrmlegacy|mtlprobe|presentprobe',
                                        line, re.I):
            res["offenders"].append(line.strip())
        if line.startswith("Kernel Assertions") or line.strip().startswith("id="):
            res["kernel_lines"].append(line.strip())
    return res


def defined_pm_hooks(path):
    """Count defined (not undefined) sleep/resume/power symbols in a Mach-O kext."""
    if not os.path.isfile(path):
        return None
    rc, out = run(["/usr/bin/nm", "-arch", "x86_64", "-U", path], timeout=20)
    if rc != 0:
        return None
    pat = re.compile(r'systemWillSleep|systemDidWake|setPowerState|registerPowerDriver|'
                     r'IOPMrootDomain|powerStateWillChangeTo|powerStateDidChangeTo')
    return [l.strip() for l in out.splitlines() if pat.search(l)]


def sample_series(ioreg_fn, n, interval, label):
    temps, utils = [], []
    for idx in range(n):
        a = parse_nvaccel(ioreg_fn())
        if "temp" in a:
            temps.append(a["temp"])
        if "util" in a:
            utils.append(a["util"])
        if idx != n - 1:
            time.sleep(interval)
    return temps, utils


def main():
    if len(sys.argv) < 4:
        print("usage: powercheck.py <result_dir> <mtlprobe> <run_timeout.py>")
        return 2
    res = sys.argv[1]
    mtlprobe = sys.argv[2]
    timeout_py = sys.argv[3]
    os.makedirs(res, exist_ok=True)
    fails = []
    out = []

    def P(s):
        print(s)
        sys.stdout.flush()
        out.append(s)

    # --- 0. Environment snapshot -------------------------------------------
    rc, ioreg_accel = run(["/usr/sbin/ioreg", "-r", "-c", "NVAccel", "-w", "0"])
    if rc != 0 or "+-o NVAccel" not in ioreg_accel:
        P("FAIL NVAccel not found in ioreg (rc=%d)" % rc)
        P("RESULT FAIL: NVAccel service missing")
        return 1
    rc2, ioreg_legacy = run(["/usr/sbin/ioreg", "-r", "-c", "NVRMLegacy", "-w", "0"])
    rc3, pmset_assert = run(["/usr/bin/pmset", "-g", "assertions"])
    rc4, pmset_g = run(["/usr/bin/pmset", "-g"])
    with open(os.path.join(res, "power-pmset.txt"), "w") as f:
        f.write("== pmset -g assertions ==\n" + pmset_assert + "\n== pmset -g ==\n" + pmset_g)
    rc5, sysctl_before = run(["/usr/sbin/sysctl", "-a"])
    with open(os.path.join(res, "power-sysctl-before.txt"), "w") as f:
        f.write("\n".join(l for l in sysctl_before.splitlines()
                          if re.match(r'^debug\.(nvaccel|nvrm)', l)) + "\n")

    a0 = parse_nvaccel(ioreg_accel)
    P("NVAccel properties: %s" % a0)
    if "temp" not in a0:
        fails.append("NVAccel did not publish Temperature(C)")

    # --- 1. Sleep-readiness / blockers -------------------------------------
    ass = parse_assertions(pmset_assert)
    P("pmset assertions: PreventSystemSleep=%s kernel=%s" %
      (ass["prevent_system_sleep"], ass["kernel_lines"]))
    if ass["prevent_system_sleep"] is None:
        fails.append("could not parse PreventSystemSleep from pmset assertions")
    elif ass["prevent_system_sleep"] != 0:
        fails.append("a PreventSystemSleep assertion is active (count %d)" %
                     ass["prevent_system_sleep"])
    if ass["offenders"]:
        fails.append("driver/test process holds a power assertion: %s" % ass["offenders"])
    pmset_sleep = []
    for l in pmset_g.splitlines():
        if re.match(r'\s*(sleep|displaysleep|hibernatemode|standby)\s', l):
            pmset_sleep.append(l.strip())
    P("pmset power settings: %s" % pmset_sleep)

    hooks = {}
    for name, p in (
            ("NVAccel", "/Library/Extensions/NVAccel.kext/Contents/MacOS/NVAccel"),
            ("NVRMLegacy", "/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy")):
        h = defined_pm_hooks(p)
        hooks[name] = h
        if h is None:
            P("sleep hooks %s: binary not inspectable" % name)
        else:
            P("sleep hooks %s: %d defined PM symbol(s)%s" %
              (name, len(h), (" -> " + "; ".join(h[:4])) if h else " (none: S3 sleep/resume unsupported on legacy path)"))
    if any(h for h in hooks.values() if h):
        P("NOTE: defined sleep/power hooks found; S3 behavior would need a live test")

    # --- 2. Idle soak -------------------------------------------------------
    idle_t, _ = sample_series(lambda: run(["/usr/sbin/ioreg", "-r", "-c", "NVAccel", "-w", "0"])[1],
                              8, 2.0, "idle")
    if not idle_t:
        fails.append("no idle temperature samples")
    else:
        if min(idle_t) < 15 or max(idle_t) > 95:
            fails.append("idle temperature out of range: %s" % idle_t)
        if max(idle_t) > 90:
            fails.append("idle temperature too high: %d C" % max(idle_t))
        P("idle temperature: min=%d max=%d last=%d C (%d samples over ~14 s)" %
          (min(idle_t), max(idle_t), idle_t[-1], len(idle_t)))

    # --- 3. Load: one mtlprobe run -----------------------------------------
    if not os.path.isfile(mtlprobe):
        fails.append("mtlprobe missing: %s" % mtlprobe)
    else:
        env = dict(os.environ)
        env["NVMTL_PROCESS_ENV"] = "1"
        env["NVMTL_LOG_PATH"] = os.path.join(res, "power-mtlprobe.log")
        rc, outp = run(["/usr/bin/python3", timeout_py, "30", mtlprobe], timeout=45, env=env)
        with open(os.path.join(res, "power-mtlprobe.txt"), "w") as f:
            f.write(outp)
        ok = re.search(r"RESULT OK", outp) is not None
        P("mtlprobe after load: rc=%d RESULT_OK=%s" % (rc, ok))
        if rc != 0:
            fails.append("mtlprobe rc=%d" % rc)
        if not ok:
            fails.append("mtlprobe output lacks RESULT OK")

    load_t, _ = sample_series(lambda: run(["/usr/sbin/ioreg", "-r", "-c", "NVAccel", "-w", "0"])[1],
                              4, 1.0, "post-load")
    if not load_t:
        fails.append("no post-load temperature samples")
    else:
        if min(load_t) < 15 or max(load_t) > 95:
            fails.append("post-load temperature out of range: %s" % load_t)
        P("post-load temperature: min=%d max=%d last=%d C" %
          (min(load_t), max(load_t), load_t[-1]))

    # --- 4. Driver state after load ----------------------------------------
    rc2, ioreg_legacy2 = run(["/usr/sbin/ioreg", "-r", "-c", "NVRMLegacy", "-w", "0"])
    st = parse_nvrmlegacy_state(ioreg_legacy2)
    P("NVRMLegacy state after load: %s" % st)
    for k in ("chanStatus", "tsgStatus", "ctxStatus", "ctxAllocStatus", "memStatus", "vaStatus"):
        if st.get(k, 0) != 0:
            fails.append("NVRMLegacy %s=%s" % (k, st.get(k)))
    if st.get("chanWin", 0) < 1:
        fails.append("NVRMLegacy chanWin=%s" % st.get("chanWin"))

    rc5, sysctl_after = run(["/usr/sbin/sysctl", "-a"])
    with open(os.path.join(res, "power-sysctl-after.txt"), "w") as f:
        f.write("\n".join(l for l in sysctl_after.splitlines()
                          if re.match(r'^debug\.(nvaccel|nvrm)', l)) + "\n")

    # --- 5. Kernel fault scan ----------------------------------------------
    pred = ('process == "kernel" AND (eventMessage CONTAINS[c] "NVAccel" '
            'OR eventMessage CONTAINS[c] "NVRMLegacy")')
    rc, klog = run(["/usr/bin/log", "show", "--last", "15m", "--style", "compact",
                    "--predicate", pred], timeout=60)
    kpath = os.path.join(res, "power-kernel-lines.txt")
    with open(kpath, "w") as f:
        f.write(klog)
    fault_pat = re.compile(r"panic|fault|timed out|timeout|FAILED", re.I)
    fault_lines = [l for l in klog.splitlines() if fault_pat.search(l)]
    P("kernel driver fault scan (last 15m): %d fault line(s), %d driver line(s)" %
      (len(fault_lines), len(klog.splitlines())))
    for l in fault_lines[:8]:
        P("  fault: " + l[:220])
    if fault_lines:
        fails.append("kernel driver fault lines: %d" % len(fault_lines))

    # --- 6. Verdict ---------------------------------------------------------
    if fails:
        P("RESULT FAIL: " + "; ".join(fails))
        return 1
    P("RESULT OK: power/thermal/sleep-readiness checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
