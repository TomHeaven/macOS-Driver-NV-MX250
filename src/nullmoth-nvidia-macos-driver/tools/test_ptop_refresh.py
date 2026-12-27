#!/usr/bin/env python3
"""PTOP snapshot refresh policy (test172).

NVAccel's read-only PTOP dump used to compare PTOPDumpMeta including TSENS, which changes every
second; the unchanged snapshot was therefore republished (~4 OSData allocations + 4 setProperty
calls + 2 log lines) and logged ~1/s for the first 10 minutes of every boot. TSENS stays in the
published meta but is excluded from the change key, and scanning keeps its own ~10 minute budget
(kPtopScanMax reads at kPtopRefreshTicks temperature ticks each, 250 ms per tick).

Checks the NVAccel source invariants and simulates the refresh cadence on the real two-state boot
transition (pre-devinit PRI error -> post-devinit table, then TSENS-only changes for 15 minutes)."""
import re
import sys
from pathlib import Path

root = Path(__file__).resolve().parents[1]
accel = (root / "kexts/NVRM/accel/nvrm-accel.cpp").read_text(encoding="utf-8")
failures = []


def arm(name, ok):
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)


arm("scan window has its own 10-minute budget",
    re.search(r"kPtopScanMax\s*=\s*600", accel) is not None)
arm("scan counter bounds refreshPtopRegisters and publish cap is kept",
    "UInt32              fPtopScans   = 0;" in accel and
    "if (fPtopScans >= kPtopScanMax || fPtopRefresh >= kPtopRefreshMax) return;" in accel)
arm("scan counter advances once per register read",
    "if (fPtopScans > 0 && (fPtopTick++ % kPtopRefreshTicks) != 0) return;" in accel and
    "fPtopScans++;" in accel)
arm("change key is boot0/countWord/sweepN without TSENS",
    "const UInt32 metaKey[3] = { meta[0], meta[1], meta[3] };   // without TSENS (moves every second)" in accel and
    "const UInt32 metaLastKey[3] = { fPtopMetaLast[0], fPtopMetaLast[1], fPtopMetaLast[3] };" in accel)
arm("dedupe compares the TSENS-free key",
    "memcmp(metaKey, metaLastKey, sizeof metaKey) == 0" in accel and
    "memcmp(meta, fPtopMetaLast, sizeof meta) == 0" not in accel)
arm("published PTOPDumpMeta still carries TSENS (4 words)",
    "const UInt32 meta[4] = { boot0, countWord, tsens, sweepN };" in accel and
    "OSData *m = OSData::withBytes(meta, sizeof meta);" in accel)


# Simulation of refreshPtopRegisters(): one temperature tick = 250 ms.
scans = 0
tick = 0
publishes = 0
last = None


def call(at_250ms, ptop, boot0, count, sweep_n, tsens):
    """Returns True when this call publishes a snapshot."""
    global scans, tick, publishes, last
    if scans >= 600 or publishes >= 600:
        return False
    if scans > 0 and (tick % 4) != 0:
        tick += 1
        return False
    if scans > 0:
        tick += 1
    scans += 1
    key = (ptop, boot0, count, sweep_n)  # TSENS deliberately absent, as in the source
    if publishes > 0 and key == last:
        return False
    publishes += 1
    last = key
    return True


events = []
# 15 minutes of ticks at 250 ms. Tick 1 is pre-devinit; every later tick is the post-devinit
# table with a new TSENS reading (the exact shape seen on hardware: #1 0xbad0da00, #2 0x4).
for i in range(15 * 60 * 4):
    if i == 0:
        new = call(i, "pre", 0x138000A1, 0xBAD0DA00, 0, 0x20003438)
    else:
        new = call(i, "post", 0x138000A1, 0x00000004, 4, 0x20003438 + i * 8)
    if new:
        events.append(i)
arm("pre-devinit then post-devinit with changing TSENS publishes exactly twice",
    publishes == 2 and events == [0, 1])
arm("no TSENS-only republish over 15 minutes", publishes == 2)
arm("register scanning stops at the 10-minute budget (600 scans)",
    scans == 600)

# A real PTOP change inside the window is still captured.
scans = 0
tick = 0
publishes = 0
last = None
for i in range(5):
    call(i, "a", 1, 2, 0, 0x100 + i)
call(5, "b", 1, 2, 0, 0x200)
arm("a real PTOP word change still publishes", publishes == 2 and last == ("b", 1, 2, 0))

if failures:
    print("FAILED:", ", ".join(failures))
    sys.exit(1)
print("PASS")
