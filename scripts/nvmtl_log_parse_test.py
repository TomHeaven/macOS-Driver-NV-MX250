#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Offline self-tests for the NVMTL log classifier in scripts/video_pace_bench.py (test118).

Regression context: the test117 45-slide deck run (auto/results/test117/) played 45/45 slides in order with
healthy dwell (median 2051 ms, max 3462 ms), no new .ips and no device loss, but the private-buffer res3 path
fell back to system memory under a stable GPU address for 3 buffers when VRAM was full (heapUsage 1693 of
budget 1694 MB). That is the designed, safe linear-buffer fallback (only tiled/optimal images in system memory
fault the GPU), so it must not be counted as a real error; image spills/refusals and every other buffer/heap
refusal must still fail the deck regression.

No RM/IOConnect/GPU access; pure string classification.
"""

import importlib.util
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_PATH = os.path.join(ROOT, "scripts", "video_pace_bench.py")

sys.path.insert(0, os.path.join(ROOT, "scripts"))
sys.path.insert(0, os.path.join(ROOT, "tools"))
spec = importlib.util.spec_from_file_location("video_pace_bench", PY_PATH)
vpb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vpb)

fail = 0


def ok(cond, msg, detail=""):
    global fail
    print(("PASS: " if cond else "FAIL: ") + msg + ((" — " + detail) if detail else ""))
    if not cond:
        fail = 1


TMP_LOG = os.path.join(ROOT, "tmp", "nvmtl_log_parse_test_%d.log" % os.getpid())


def parse_lines(lines):
    with open(TMP_LOG, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    try:
        return vpb.parse_nvmtl_log(TMP_LOG)
    finally:
        try:
            os.unlink(TMP_LOG)
        except OSError:
            pass


PREFIX = "pid 10416 NVMTL: "
RES3_A = PREFIX + ("vk: private buffer of 1777664 bytes REFUSED VRAM (our soft gate) -> system memory under a "
                   "stable address (res3): 189 MB free, heapUsage 1693 of budget 1694 MB, 1 refused so far")
RES3_B = PREFIX + ("vk: private buffer of 24064000 bytes REFUSED VRAM (RM refused it) -> system memory under a "
                   "stable address (res3): 204 MB free, heapUsage 1675 of budget 1692 MB, 3 refused so far")
HOST_IMPORT = PREFIX + "vkAllocateMemory refused the imported host pointer (4096 B) - copied instead"
NONRES3_BUF = PREFIX + ("vk: private buffer of 24064000 bytes REFUSED VRAM (our soft gate) -> -13: 204 MB free, "
                        "64 MB headroom, heapUsage 1675 of budget 1692 MB (measured), 300 buffers live, 1 refused "
                        "so far - the caller places it in system memory")
HEAP_REFUSED = PREFIX + ("vk: private placement heap of 268435456 bytes REFUSED VRAM (our soft gate) -> SYSTEM "
                         "MEMORY: 204 MB free, 64 MB headroom, heapUsage 1675 of budget 1692 MB (measured), 1 heaps "
                         "refused so far")
IMAGE_SPILLED = PREFIX + ("vk: optimal image SPILLED to system memory (our soft gate): images hold 1500 MB VRAM + "
                          "16 MB system, heapUsage 1693 MB, 189 MB free, 1 spilled so far")
IMAGE_REFUSED = PREFIX + ("vk: optimal image: VRAM full -> system-memory spill REFUSED (189 MB free, budget 1694 MB, "
                          "used 1693 MB; optimal/tiled images in system memory fault the GPU)")
IMAGE_SOFT_SYS = PREFIX + ("vk: soft VRAM gate: 189 MB free on the card, this optimal image wants 4 MB + 94 MB "
                           "headroom -> SYSTEM MEMORY (heapUsage 1693 of budget 1694 MB, measured)")
RES3_FAILED = PREFIX + ("residency (res3): a 1777664-byte stable-address buffer was refused (alloc -2) - the old path")
NEWTEX_FAILED = PREFIX + "newTextureWithDescriptor: FAILED (error -13)"
DEVICE_LOST = PREFIX + "vk: submit failed: VK_ERROR_DEVICE_LOST"
CENSUS = PREFIX + "submit census over 20480 submissions - nvmtl_vk_heap_zero=13, nvmtlSubmitAhead=15855"
UNMAP = "pid 10416 NVMTL: nvk-reason: W nvkmd_nvrm_va.c:526: nvRmApiUnmapMemoryDma(VA 0x200000000) -> NV_STATUS 0x57"
MEM_OOM = PREFIX + ("nvk-reason: W nvkmd_nvrm_mem.c:307: nvRmApiAlloc(NV01_MEMORY_LOCAL_USER, 1777664 B, align 4096) "
                    "-> NV_STATUS 0x51 (VK_ERROR_OUT_OF_DEVICE_MEMORY)")

# 1. clean log
r = parse_lines([CENSUS, UNMAP])
ok(r.get("errors") == 0 and r.get("host_import_refused") == 0 and r.get("private_buf_sysmem_res3") == 0,
   "clean log: 0 errors, 0 host-import refusals, 0 res3 buffer fallbacks", repr(r))
ok(r.get("submissions") == 20480 and r.get("lines") == 2, "clean log: census/lines still parsed")
ok(vpb.nvmtl_spill_or_refusal_lines("\n".join([CENSUS, UNMAP])) == [],
   "clean log: no refusal/spill lines")

# 2. the test117 shape: res3 private-buffer sysmem fallback is benign
r = parse_lines([MEM_OOM, RES3_A, RES3_B, UNMAP])
ok(r.get("errors") == 0 and r.get("private_buf_sysmem_res3") == 2,
   "res3 private-buffer sysmem fallback (2 buffers) is benign and counted separately", repr(r))
ok(vpb.nvmtl_spill_or_refusal_lines("\n".join([MEM_OOM, RES3_A, RES3_B, UNMAP])) == [],
   "res3 private-buffer sysmem fallback: no real refusal/spill lines")

# 3. a refused 4 KB host-pointer import stays benign
r = parse_lines([HOST_IMPORT])
ok(r.get("errors") == 0 and r.get("host_import_refused") == 1 and r.get("private_buf_sysmem_res3") == 0,
   "host-pointer import refusal remains a separate benign counter", repr(r))

# 4. non-res3 buffer refusal (the caller places it in system memory) is still an error
r = parse_lines([NONRES3_BUF])
ok(r.get("errors") == 1 and r.get("private_buf_sysmem_res3") == 0,
   "non-res3 private buffer refusal is still an error", repr(r))
ok(len(vpb.nvmtl_spill_or_refusal_lines(NONRES3_BUF)) == 1,
   "non-res3 private buffer refusal is flagged by the refusal/spill line filter")

# 5. private placement heap refusal is still an error
r = parse_lines([HEAP_REFUSED])
ok(r.get("errors") == 1 and len(vpb.nvmtl_spill_or_refusal_lines(HEAP_REFUSED)) == 1,
   "private placement heap refusal is still an error and flagged", repr(r))

# 6. image spill to system memory (the crash2 shape) is still an error
r = parse_lines([IMAGE_SPILLED])
ok(r.get("errors") == 1 and len(vpb.nvmtl_spill_or_refusal_lines(IMAGE_SPILLED)) == 1,
   "optimal/tiled image SPILLED to system memory is still an error and flagged", repr(r))

# 7. image spill refusal is still an error
r = parse_lines([IMAGE_REFUSED])
ok(r.get("errors") == 1 and len(vpb.nvmtl_spill_or_refusal_lines(IMAGE_REFUSED)) == 1,
   "image system-memory spill REFUSED is still an error and flagged", repr(r))

# 8. an image soft-gate decision that sends the image to system memory is flagged
r = parse_lines([IMAGE_SOFT_SYS])
ok(len(vpb.nvmtl_spill_or_refusal_lines(IMAGE_SOFT_SYS)) == 1,
   "soft VRAM gate sending an image to SYSTEM MEMORY is still flagged by the deck filter", repr(r))

# 9. a res3 fallback that itself failed (fell back to the old path) is still an error
r = parse_lines([RES3_FAILED])
ok(r.get("errors") == 1 and r.get("private_buf_sysmem_res3") == 0,
   "failed res3 stable-address allocation is still an error", repr(r))

# 10. other real failures stay errors
r = parse_lines([NEWTEX_FAILED, DEVICE_LOST])
ok(r.get("errors") == 2, "newTextureWithDescriptor FAILED and device lost stay errors", repr(r))

# 11. mixed log: benign res3 fallback does not mask a real error
r = parse_lines([RES3_A, IMAGE_SPILLED, RES3_B, NEWTEX_FAILED])
ok(r.get("errors") == 2 and r.get("private_buf_sysmem_res3") == 2,
   "mixed log: benign res3 fallbacks excluded while real errors remain (2)", repr(r))
ok(len(vpb.nvmtl_spill_or_refusal_lines("\n".join([RES3_A, IMAGE_SPILLED, RES3_B, NEWTEX_FAILED]))) == 1,
   "mixed log: only the real image spill is flagged by the deck filter")

# 12. real test117 deck log, when present: exactly the 3 benign res3 fallback lines, no real errors
real = os.path.join(ROOT, "auto", "results", "test117", "deck45", "attempt_1", "nvmtl.log")
if os.path.exists(real):
    r = vpb.parse_nvmtl_log(real)
    log_text = open(real, errors="replace").read()
    ok(r.get("errors") == 0 and r.get("private_buf_sysmem_res3") == 3 and
       vpb.nvmtl_spill_or_refusal_lines(log_text) == [],
       "test117 real deck log: 3 benign res3 buffer fallbacks, 0 real errors, no refusal/spill lines",
       "errors=%s res3=%s" % (r.get("errors"), r.get("private_buf_sysmem_res3")))
else:
    print("SKIP: %s not present (real-log check optional)" % real)

print("RESULT OK" if fail == 0 else "RESULT FAIL")
sys.exit(fail)
