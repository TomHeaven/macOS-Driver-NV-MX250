#!/usr/bin/env python3
"""Run a command with a wall-clock timeout; exit 124 on timeout.

Needed because a legacy-RM mtlprobe can print all output and then hang in
kernel exit (uninterruptible process exit); the post-boot script must still
finish collecting results and continue the automation loop.
"""
import subprocess
import sys


def main():
    if len(sys.argv) < 3:
        sys.stderr.write("usage: run_timeout.py <seconds> <command> [args...]\n")
        return 2
    timeout = float(sys.argv[1])
    cmd = sys.argv[2:]
    p = subprocess.Popen(cmd)
    try:
        rc = p.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        sys.stderr.write(f"\n[run_timeout] timed out after {timeout:g}s, killing pid {p.pid}\n")
        try:
            p.terminate()
        except Exception:
            pass
        try:
            p.wait(timeout=3)
        except Exception:
            try:
                p.kill()
            except Exception:
                pass
            # Do not block forever on a child stuck in kernel exit; let the caller continue.
        return 124
    if rc < 0:
        return 128 + (-rc)
    return rc


if __name__ == "__main__":
    sys.exit(main())
