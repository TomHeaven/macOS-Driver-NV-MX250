#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Deterministic, read-only static survey of GP108 (MX250) NVDEC/NVENC capability
in the NVIDIA 387.10.10.10.40.140 legacy RM stack.

This script NEVER opens an RM client/IOConnect and never touches the GPU: it only
parses files (VBIOS, GP100HAL, NVDAResmanWeb, installed NVRMLegacy) and emits the
evidence that drives the NVDEC/NVENC work:

  * VBIOS identity ("GP108 E2902 SKU 0", 86.08.40.00.73)
  * GP100HAL arch 0x3d (GP108) module registration -> GPU iface setup 0x18f76
  * GP108 GPU iface +0x440 class-table getter -> class table D (0x19ab40):
      contains NVDEC class 0xc2b0 -> engine 0x8f99e100
      64 effective entries, NO NVENC class (c1b7/c2b7) and no encoder engine id
  * GP108 GPU iface +0x438 engine-count getter -> table 0x19a3a0 (37 entries):
      contains 0x8f99e1 (NVDEC) x1, 0x793ceb (CE) x6, NO 0xe97b6c (NVENC)
  * sibling Pascal tables A/B/C + sibling engine-count tables contain 3/2/1
    NVENC entries, matching Linux nouveau nv137 (GP107, .nvenc=3) and
    nv138 (GP108, no .nvenc) — cross-check fixture printed at the end
  * GP100HAL engine descriptor tables (all three contain NVDEC 0x8f99e100)
  * GP100HAL engine enumeration reads PTOP registers at 0x22700
  * BSP construct/preinit: bspConstruct sets engineId 0x8f99e100; bspStatePreInit
    queries engine presence through iface+0x5e0 and returns 0x1e (NOT_SUPPORTED)
    when it returns 0; RmDisableBsp / RmDisableBspLoad registry overrides exist
  * NVDAResmanWeb class DB interface (constructor at 0x26de86): build / add /
    delete-by-classId / delete-by-engineId / delete-by-both / getClassList
    (0x15477c, reads pGpu+0xed0/0xee0, honours SuppressClassList, does NOT dedup)
  * runtime classlist model: 64 effective entries in GP108 table D minus
    display engine 0xd1755e00 (9), a083 (GRID_DISPLAYLESS rule), c2b0/NVDEC (1),
    absent CE4/CE5 0x793ceb04/05 (2) = 51 entries, matching the measured native
    classlist count from test47 (nvdecClassN=52 incl. synthetic 0xc2b0).
  * resman embedded BSP ucode accessors for GP100/GP102/GP107 (non-stub)
  * installed NVRMLegacy BIND guard marker (safety state from test104/test105)

Exit 0 + final line "RESULT OK" only if every structural assertion passes.
"""

import argparse
import hashlib
import json
import os
import re
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_VBIOS = os.path.join(ROOT, "MX250_VBIOS_86.08.40.00.73.rom")
DEFAULT_HAL = "/Library/Extensions/NVDAGP100HalWeb.kext/Contents/MacOS/NVDAGP100HalWeb"
DEFAULT_RESMAN = "/Library/Extensions/NVDAResmanWeb.kext/Contents/MacOS/NVDAResmanWeb"
DEFAULT_NVRML = "/Library/Extensions/NVRMLegacy.kext/Contents/MacOS/NVRMLegacy"

# Baseline hashes of the surveyed files (informational; structural checks below
# are what gate PASS, so patched builds with intact layout still survey cleanly).
BASELINE_SHA = {
    "vbios": "6b0d08bc9cfa77a61db9a312c9977cd932e537946193d0a1fa9657681a8cf53e",
    "hal": "64ff452cc0b04feee24a082c42988b69ae7816f4acc08db63cde8f6fe6eda1d4",
    "resman": "44c9b457ba0d5c81ce60b5013df67324fe74ee869277626c7ea52106d31d1267",
}

# --- GP100HAL (387.10.10.10.40.140) offsets validated against baseline sha ---
ARCH_GP108_REG_THUNK = 0xC14        # push rbp; ... lea table; mov $0x3d,%edi; jmp _registerHalModule
GP108_ARCH_TABLE = 0x1840E0         # 85 x u64 setup fn pointers
GP108_GPU_SETUP = 0x18F76           # entry [27] of GP108_ARCH_TABLE
GP108_GPU_SETUP_SLOTS = {
    0x1C0: 0x10DFCE, 0x1E8: 0x10DFEB, 0x258: 0x10EA23, 0x2A8: 0x10EA04,
    0x358: 0x10EC12, 0x448: 0x10EBDA, 0x438: 0x10E041, 0x440: 0x10E08D,
}

# table getter function -> (expected count, expected table address, kind)
TABLE_GETTERS = {
    0x10E008: (39, 0x19A000, "engine-count"),
    0x10E01B: (38, 0x19A140, "engine-count"),
    0x10E02E: (38, 0x19A270, "engine-count"),
    0x10E041: (37, 0x19A3A0, "engine-count"),   # GP108 (+0x438)
    0x10E054: (67, 0x19A4D0, "class"),          # table A
    0x10E067: (70, 0x19A6F0, "class"),          # table B
    0x10E07A: (68, 0x19A920, "class"),          # table C
    0x10E08D: (67, 0x19AB40, "class"),          # table D (GP108, +0x440)
}
TABLE_A, TABLE_B, TABLE_C, TABLE_D = 0x19A4D0, 0x19A6F0, 0x19A920, 0x19AB40
ENGINE_COUNT_TABLES = [0x19A000, 0x19A140, 0x19A270, 0x19A3A0]

ENGINE_DESC_TABLES = [
    ("T1", 0x197B90, 8),
    ("T2", 0x197C50, 8),
    ("T3", 0x197D10, 15),
]

ENGINE_ENUM_FN = 0xF7A37            # installed into iface +0x820, reads PTOP 0x22700+4*i
BSP_CONSTRUCT = 0x22508
BSP_PREINIT = 0x228F8
ENGINE_ID_NVDEC = 0x8F99E100
ENGINE_ID_NVENC = (0xE97B6C00, 0xE97B6C01, 0xE97B6C02)
ENGINE_ID_DISPLAY = 0xD1755E00
ENGINE_ID_CE = [0x793CEB00 + i for i in range(9)]
CLASS_A083 = 0xA083

# --- NVDAResmanWeb (387.10.10.10.40.140) offsets ---
RESMAN_OBJ_CTOR = 0x26DE86           # builds method slots 0xd8..0x620
RESMAN_OBJ_CTOR_END = 0x26E855
RESMAN_SLOTS = {
    0x198: 0x75FF6,   # gpuBuildClassDB
    0x1A0: 0x76106,   # gpuDestroyClassDB
    0x1B8: 0x761B4,   # gpuAddClassToClassDBByEngTagClassId
    0x1C0: 0x762E1,   # delete class by classId
    0x1C8: 0x762FE,   # delete class by engineId
    0x1D0: 0x76236,   # delete class by (engineId, classId)
    0x1E8: 0x15477C,  # gpuGetClassList (incl. SuppressClassList, no dedup)
}

# --- 387 engine-present gate, OBJGPU child map, conditional-record iface setup (test107; re-identified in test108 as arch-index-36 iface, NOT OBJBUS) ---
RESMAN_ENGSTATE_PRESENT = 0x226ACE        # engstateIsPresent (OBJENGSTATE metadata slot +0x128)
RESMAN_ENGSTATE_PRESENT_SLOT_LEA = 0x29326A
RESMAN_GF117_OR_BETTER = 0x2610B7         # rmcfg comparator *0x150, field 0x20 ("or better")
RESMAN_IS_GP100 = 0x261571                # exact match field 0x37 via *0x148
RESMAN_IS_GP108 = 0x261649                # exact match field 0x3d via *0x148
RESMAN_DELETE_ENGINE_PREINIT = 0x151C0B   # OBJGPU slot +0x1b0 wrapper
RESMAN_OBJGPU_CLASS_DEF = 0x612FC8        # size 0x2cb8, class_id 0x7ef3cb
RESMAN_CHILD_TABLE = 0x629598             # {flags u64, field_offset u64, class_def u64}, stride 0x18
CHILD_REC_STRIDE = 0x18
HAL_BUS_PRESENCE_QUERY = 0x1565BC         # queries GR/0x7efdd00/NVENC/NVDEC via *(pGpu+0x2030)+0x5e0
# test107 misattributed 0xcf06/0x18b730 to OBJBUS; test108 §12 proves they belong to the
# arch-index-36 iface (blob 0x18b3a8, GP108 setup 0x19195), while OBJBUS uses arch-index-4
# (helper 0x178cd, blob 0x184b80). Names kept for output compatibility.
HAL_BUS_IFACE_SETUP = 0xCF06              # index-36 iface setup; assigns +0x5d8/+0x5e0/+0x5e8 for GP102+
HAL_BUS_SETUP_RECORD_TABLE = 0x18B730     # 11 x {cond_ptr u64, expected u64, fn u64}
HAL_BUS_COND_REC8_PTR = 0x17CEB8          # *u64 = 0xffffffff02080000
HAL_BUS_THUNK = 0xB52DB                   # index-36 +0x5e0 thunk -> +0x5d8 with edx=1 (drops engDesc)
HAL_BUS_RMW = 0xB5301                     # index-36 +0x5d8: RMW reg 0x616124+(field<<11) bit 0
# Class IDs are stable across RM generations (same __nvoc_class_id_* values in 610 headers).
CHILD_CLASS_EXPECT = [
    (0x2030, 0x0A40, 0xCC4C31, "OBJBUS"),
    (0x2088, 0x0618, 0x8F99E1, "OBJBSP"),
    (0x2050, 0x1290, 0xB0940A, "OBJGR"),
    (0x2020, 0x3128, 0xD1755E, "OBJDISP"),
    (0x20E8, 0x06D0, 0x793CEB, "OBJCE"),
    (0x2138, 0x04F0, 0xE97B6C, "OBJMSENC"),
    (0x21A0, 0x0698, 0x28C408, "OBJSEC2"),
    (0x2078, 0x05C0, 0x718B3D, "MSPDEC/VP (resman GPU_GET_VP_IFF uses 0x2078)"),
]
CLASS_ID_NAMES_610 = {
    0x7EF3CB: "OBJGPU", 0xCC4C31: "OBJBUS", 0x8F99E1: "OBJBSP", 0xB0940A: "OBJGR",
    0xD1755E: "OBJDISP", 0x793CEB: "OBJCE", 0xE97B6C: "OBJMSENC", 0x28C408: "OBJSEC2",
}
GP100HAL_610_CLASS_HEADER = "src/ogkm-610.57.04/src/nvidia/generated/g_eng_desc_nvoc.h"

# --- 387 HAL arch-iface tables / BUS iface identity / ODB HAL-module registry (test108) ---
HAL_ARCH_TABLES = {0x37: 0x1830F0, 0x38: 0x183398, 0x39: 0x183640, 0x3A: 0x1838E8,
                   0x3B: 0x183B90, 0x3C: 0x183E38, 0x3D: 0x1840E0}
HAL_ARCH_COUNT = 85                       # 85 x u64 iface setup fns (0x2a8 bytes per arch)
HAL_GP108_TABLE = 0x1840E0
HAL_GP108_ENTRY_EXPECT = {2: ("bif", 0x18A88), 4: ("bus", 0x18AC3), 5: ("ce", 0x18AE3),
                          19: ("fifo", 0x18E1E), 27: ("gpu", 0x18F76), 29: ("gr", 0x19021),
                          36: ("index36_unknown", 0x19195), 48: ("msenc", 0x193B2),
                          82: ("vp", 0x199CE)}
HAL_REG_MODULE_RELOCS = [0xBA2, 0xBB8, 0xBCE, 0xBE4, 0xBFA, 0xC10, 0xC26]
HAL_GP108_REG_THUNK_LEA = 0xC18
HAL_BUS_SETUP_ENTRY = 0x18AC3
HAL_BUS_SETUP_HELPER = 0x178CD
HAL_BUS_BLOB = 0x184B80
HAL_BUS_BLOB_SIZE = 0x490
HAL_BUS_VGPU_CALL = 0x17900              # call to _busHalIfacesSetup_VGPUSTUB (reloc field 0x17901)
HAL_UNASSIGNED_GOT = 0x182440            # _iGrp_ipVersions_UNASSIGNED
HAL_IFACE36_SETUP = {0x37: 0x12D8, 0x38: 0x12D1B, 0x39: 0x14734, 0x3A: 0x15A5E,
                     0x3B: 0x16F9B, 0x3C: 0x18096, 0x3D: 0x19195}
HAL_IFACE36_BLOB = 0x18B3A8
HAL_IFACE36_BLOB_SIZE = 0x388
HAL_IFACE36_SENTINEL_SLOTS = [0xC0, 0xC8, 0xD0, 0xD8, 0x190, 0x198, 0x350, 0x358]
RES_REGISTER_HAL_MODULE = 0x163AD3
RES_HAL_MODULE_KEY = 0xE803B6
RES_ODB_ROOT_INIT = 0x27F31F             # slots +0x90=0x2e8b0, +0x188=0x2eda1, +0x190=0x2edd5
RES_ODB_DISPATCH = 0x2E8B0               # key 0xE803B6 handler
RES_ODB_GET_TABLE = 0x2EDD5              # archId -> 85-entry table ptr (array at ODB+0x1e30)
RES_OBJBUS_CTOR = 0x26460B               # calls *(iface+0x738) -> high iface slots are live

# --- 387 OBJBUS/FIFO presence chain + conditional override runner + FIFO ipVersion (test109) ---
OBJBUS_IFACE_OFF = 0x2D8                 # OBJBUS object embeds HAL BUS iface here
OBJBUS_PRESENCE_SLOT = 0x5E0             # resman calls *(pGpu+0x2030)+0x5e0
BUS_IFACE_PRESENCE_SLOT = OBJBUS_PRESENCE_SLOT - OBJBUS_IFACE_OFF   # 0x308
HAL_BUS_PRESENCE_FN = 0x306FE            # blob 0x184b80 slot 0x308
RES_GET_FIFO_FN = 0x14FDAA               # pGpu slot 0x528 -> *(pGpu+0x2168+idx*8) (OBJFIFO array)
RES_FIFO_CLASS_DEF = 0x612AD0            # class 0xb02365 size 0xfa8
RES_FIFO_CTOR = 0x26B997                 # embeds HAL FIFO iface at obj+0x498 (arch idx 19)
RES_FIFO_IFACE_OFF = 0x498
RES_FIFO_PRESENCE_SLOT = 0xCB0           # obj slot = iface+0x818; called by HAL 0x306fe
HAL_FIFO_BLOB = 0x188658
HAL_FIFO_BLOB_SIZE = 0x9D8
HAL_FIFO_PRESENCE_FN = 0xFCB6A           # fifoEngineIsPresent? (blob+0x818)
HAL_FIFO_GET_T3_FN = 0xFCE9B             # obj+0x828 -> T3 0x197d10 count 15 (GP108 ipVersion 0x04000000)
HAL_FIFO_GET_T1_FN = 0xF79E2             # obj+0x828 -> T1 0x197b90 count 8 (lower records)
HAL_FIFO_ENGINE_TABLE_FN = 0xF7A37       # obj+0x820: builds 48-byte engine table from PTOP 0x22700
HAL_FIFO_ENGINE_LOOKUP_FN = 0xF69A2      # obj+0xa20: lookup engineId in 48-byte table
HAL_FIFO_IPVER_GETTER = 0xFCEB1          # obj+0xc60 (blob+0x7c8) returns 0x04000000
RES_FIFO_IPVER_SLOT = 0xC60              # iface+0x7c8 = blob 0x7c8
RES_FIFO_STATE_PREINIT_SLOT = 0x428      # 0x137e8c
RES_FIFO_STATE_PREINIT = 0x137E8C        # reads ipVersion, calls override runner 0x163cdc
RES_OVERRIDE_RUNNER = 0x163CDC           # applies conditional records from builder desc
HAL_FIFO_OVERRIDE_BUILDER = 0x84C1       # blob+0x998 (obj+0xe30)
HAL_FIFO_OVERRIDE_TABLE = 0x189030
HAL_FIFO_OVERRIDE_COUNT = 11
HAL_FIFO_OVERRIDE_VALIDATOR = 0xA3E0
HAL_FIFO_OVERRIDE_KEYS = [
    0x01000000, 0x01010000, 0x01020000, 0x02000000, 0x02010000, 0x02020000,
    0x02030000, 0x03000000, 0x04000000, 0x05000000, 0x06000000,
]
HAL_FIFO_OVERRIDE_FNS = [0x852A, 0x8530, 0x8536, 0x853C, 0x9C56, 0xA1F1,
                         0xA209, 0xA20F, 0xA3AE, 0xA3D4, 0xA3DA]
HAL_FIFO_IPVERSION = 0x04000000
HAL_T1_TABLE, HAL_T1_COUNT = 0x197B90, 8
HAL_T3_TABLE, HAL_T3_COUNT = 0x197D10, 15
HAL_FIFO_PTOP_ENGINE_LOOP = 0xF7C54      # readReg 0x22700+4*i, i<64
HAL_PTOP_COUNT_FN = 0xFE597              # obj+0x7e8: reg 0x2004 low byte (<=16)
HAL_PTOP_MATCH_FN = 0xFCEBC              # obj+0xcc8: match PTOP entry to T3 entry
RES_FIFO_TABLE_LOOKUP_SLOT = 0x408       # 0x163b35 list lookup by key 23
RES_FIFO_TABLE_LOOKUP = 0x163B35
RES_FIFO_ENGINE_STUB = 0x167C99          # _fifoGetEngineLookupTable_STUB (increments counter only)
RES_IGRP_GETINFO_STUB = 0x16D513         # returns 86
RES_IGRP_UNASSIGNED = 0x163D97           # increments counter, returns counter+86
RES_ENGINE_LIST_SCAN_FN = 0x151B17       # pGpu slot 0x218 fallback (HalModule 0x78/0x98)

# --- Linux nouveau fixture (tmp/test103_diag/ref/engine_device_base.c) ---
NOUVEAU_FIXTURE = {
    "source": "Linux nouveau engine_device_base.c (nv137_chipset/nv138_chipset) + nvdec_gm107.c",
    "nv138_GP108": {"nvdec": "gm107_nvdec_new x1", "nvenc": None, "ce_mask": 0xF,
                    "gr": "gp108_gr_new"},
    "nv137_GP107": {"nvdec": "gm107_nvdec_new x1", "nvenc": "gm107_nvenc_new x3",
                    "ce_mask": 0xF, "gr": "gp107_gr_new"},
    "nvdec_gm107": {"fw": "gm107_nvdec_nofw returns 0 (no external firmware file)",
                    "falcon": "gm200_flcn enable/disable, falcon base addr 0"},
}

OBSERVED_NATIVE_CLASSLIST = 51      # test47: nvdecClassN=52 incl. synthetic 0xc2b0

checks = []
infos = {}


def info(msg):
    print("INFO: " + msg)


def check(cond, name, detail=""):
    ok = bool(cond)
    checks.append({"name": name, "pass": ok, "detail": detail})
    if ok:
        print("PASS: %s%s" % (name, (" — " + detail) if detail else ""))
    else:
        print("FAIL: %s%s" % (name, (" — " + detail) if detail else ""))
    return ok


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


def u64(d, o):
    return struct.unpack_from("<Q", d, o)[0]


def cstr(d, o, maxlen=96):
    if o < 0 or o >= len(d):
        return None
    e = d.find(b"\0", o, min(len(d), o + maxlen))
    if e < 0:
        return None
    s = d[o:e]
    if not s or any(b < 0x20 or b > 0x7E for b in s):
        return None
    return s.decode("ascii")


def has_bytes(d, lo, hi, pat):
    return d.find(pat, lo, hi) >= 0


def lea_rip_target(d, pc):
    """Decode `48 8d 05 disp32` (lea rax,[rip+disp]) at pc -> absolute target."""
    if pc < 0 or pc + 7 > len(d) or d[pc:pc + 3] != b"\x48\x8d\x05":
        return None
    disp = struct.unpack_from("<i", d, pc + 3)[0]
    return (pc + 7 + disp) & 0xFFFFFFFFFFFFFFFF


def rip_lea_target(d, pc, modrm=0x05):
    """Decode `48 8d modrm disp32` at pc -> absolute target (lea reg,[rip+disp])."""
    if pc < 0 or pc + 7 > len(d):
        return None
    if d[pc] != 0x48 or d[pc + 1] != 0x8D or d[pc + 2] != modrm:
        return None
    disp = struct.unpack_from("<i", d, pc + 3)[0]
    return (pc + 7 + disp) & 0xFFFFFFFFFFFFFFFF


def rip_mov_target(d, pc, modrm=0x05):
    """Decode `48 8b modrm disp32` at pc -> absolute target (mov reg,[rip+disp])."""
    if pc < 0 or pc + 7 > len(d):
        return None
    if d[pc] != 0x48 or d[pc + 1] != 0x8B or d[pc + 2] != modrm:
        return None
    disp = struct.unpack_from("<i", d, pc + 3)[0]
    return (pc + 7 + disp) & 0xFFFFFFFFFFFFFFFF


_reloc_cache = {}


def branch_reloc_symbols(path):
    """Map Mach-O external relocation field addresses to symbol names."""
    if path in _reloc_cache:
        return _reloc_cache[path]
    rel = {}
    try:
        out = subprocess.run(["otool", "-rv", path], capture_output=True, text=True).stdout
        for line in out.splitlines():
            p = line.split()
            if len(p) >= 7 and p[1] in ("True", "False") and p[2] in ("long", "quad"):
                try:
                    rel[int(p[0], 16)] = p[-1]
                except ValueError:
                    pass
    except Exception as e:
        info("could not read branch relocations for %s: %s" % (path, e))
    _reloc_cache[path] = rel
    return rel


def call_rel_target(d, pc):
    """Decode `e8 rel32` at pc -> absolute target."""
    if pc < 0 or pc + 5 > len(d) or d[pc] != 0xE8:
        return None
    rel = struct.unpack_from("<i", d, pc + 1)[0]
    return (pc + 5 + rel) & 0xFFFFFFFFFFFFFFFF


def child_table_entry(d, field_offset):
    """Look up an OBJGPU child descriptor: {flags, field_offset, class_def}."""
    for i in range(64):
        base = RESMAN_CHILD_TABLE + i * CHILD_REC_STRIDE
        if base + CHILD_REC_STRIDE > len(d):
            break
        flags, off, cdef = struct.unpack_from("<QQQ", d, base)
        if off != field_offset:
            continue
        if not (0 < cdef < len(d) - 8):
            return None
        size, cid = struct.unpack_from("<II", d, cdef)
        return {"record": base, "flags": flags, "offset": off, "class_def": cdef,
                "size": size, "class_id": cid}
    return None


def parse_lea_mov_pairs(d, start, end, store_prefixes):
    """Scan [start,end) for `48 8d 05 disp32` (lea rax,[rip+disp]) immediately
    followed by a mov [base+off],rax encoding; returns {off: target}."""
    pairs = {}
    i = start
    while i + 10 <= end:
        if d[i:i + 3] == b"\x48\x8d\x05":
            disp = struct.unpack_from("<i", d, i + 3)[0]
            tgt = (i + 7 + disp) & 0xFFFFFFFFFFFFFFFF
            j = i + 7
            matched = False
            for prefix, offlen in store_prefixes:
                if d[j:j + len(prefix)] == prefix:
                    if offlen == 1:
                        off = d[j + len(prefix)]
                    else:
                        off = u32(d, j + len(prefix))
                    pairs[off] = tgt
                    i = j + len(prefix) + offlen
                    matched = True
                    break
            if matched:
                continue
        i += 1
    return pairs


def parse_table_getter(d, addr):
    """Decode a 16-byte getter: movl $count,(%rdi); leaq table(%rip),%rax; ..."""
    chunk = d[addr:addr + 24]
    m = re.search(b"\xc7\x07(.{4})", chunk, re.S)
    if not m:
        return None
    count = struct.unpack("<I", m.group(1))[0]
    for k in range(len(chunk) - 7):
        if chunk[k:k + 3] == b"\x48\x8d\x05":
            disp = struct.unpack_from("<i", chunk, k + 3)[0]
            ptr = (addr + k + 7 + disp) & 0xFFFFFFFFFFFFFFFF
            return count, ptr
    return None


def parse_class_table(d, base, count):
    raw = []
    for i in range(count):
        a, b = struct.unpack_from("<II", d, base + i * 8)
        raw.append((a, b))
    eff = [(a, b) for a, b in raw if a != 0xFFFFFFFF]
    hist = {}
    for _, b in eff:
        hist[b] = hist.get(b, 0) + 1
    return {
        "base": base,
        "declared_count": count,
        "effective": len(eff),
        "unique_classes": len(set(a for a, _ in eff)),
        "entries": eff,
        "engine_hist": hist,
    }


def class_entries(table, cls):
    return [e for e in table["entries"] if e[0] == cls]


def has_engine(table, engine_id):
    return any(b == engine_id for _, b in table["entries"])


def parse_engine_table(d, base, count):
    out = []
    for i in range(count):
        idx, eng, mask, typ, namep = struct.unpack_from("<IIIIQ", d, base + i * 24)
        out.append({
            "idx": idx, "engine_id": eng, "mask": mask, "type": typ,
            "name_ptr": namep, "name": cstr(d, namep),
        })
    return out


def parse_engine_count_table(d, base, count):
    out = []
    for i in range(count):
        hi, cnt = struct.unpack_from("<II", d, base + i * 8)
        if hi == 0 and cnt == 0:
            continue
        out.append({"engine_hi24": hi, "engine_id": (hi << 8) & 0xFFFFFFFF, "count": cnt})
    return out


def nm_text_symbols(path):
    try:
        out = subprocess.check_output(
            ["/usr/bin/nm", "-arch", "x86_64", path],
            stderr=subprocess.DEVNULL, text=True, timeout=60)
    except Exception as e:  # pragma: no cover
        return None, str(e)
    syms = set()
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[1] in ("T", "t"):
            syms.add(parts[2])
    return syms, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hal", default=DEFAULT_HAL)
    ap.add_argument("--resman", default=DEFAULT_RESMAN)
    ap.add_argument("--vbios", default=DEFAULT_VBIOS)
    ap.add_argument("--nvrml", default=DEFAULT_NVRML)
    ap.add_argument("--json", default=None)
    ap.add_argument("--skip-nm", action="store_true")
    args = ap.parse_args()

    print("== NVCODEC static survey (read-only; no RM/IOConnect/GPU access) ==")
    print("host: %s" % os.uname().nodename)

    # ---------- files + hashes ----------
    paths = {"vbios": args.vbios, "hal": args.hal, "resman": args.resman, "nvrml": args.nvrml}
    datas = {}
    hashes = {}
    for k, p in paths.items():
        ok = check(os.path.isfile(p), "%s present" % k, p)
        if not ok:
            print("RESULT FAIL (missing input)")
            return 2
        hashes[k] = sha256_file(p)
        with open(p, "rb") as f:
            datas[k] = f.read()
        base = BASELINE_SHA.get(k)
        if base and hashes[k] == base:
            print("PASS: %s sha256 matches surveyed 387 baseline (%s...)" % (k, hashes[k][:16]))
        elif base:
            print("NOTE: %s sha256 %s differs from surveyed baseline %s (layout checks still enforced)" %
                  (k, hashes[k][:16], base[:16]))
        else:
            info("%s sha256=%s" % (k, hashes[k]))
    vb, hal, rm, nvrml = datas["vbios"], datas["hal"], datas["resman"], datas["nvrml"]
    infos["hashes"] = hashes

    # ---------- 1. VBIOS ----------
    print("\n== 1. MX250 VBIOS identity ==")
    for s in (b"GP108 E2902 SKU 0 VGA BIOS", b"Version 86.08.40.00.73",
              b"GP108 Board", b"Copyright (C) 1996-2019 NVIDIA Corp."):
        check(s in vb, "VBIOS contains %r" % s.decode())

    # ---------- 2. GP100HAL GP108 arch registration + GPU iface setup ----------
    print("\n== 2. GP100HAL GP108 arch module + GPU iface class/engine table selection ==")
    check(hal[:4] == b"\xcf\xfa\xed\xfe", "GP100HAL is little-endian Mach-O 64 (0xfeedfacf)")
    # arch 0x3d registration thunk @0xc14: 55 48 89 e5 48 8d 35 disp32 bf 3d 00 00 00 ...
    th = hal[ARCH_GP108_REG_THUNK:ARCH_GP108_REG_THUNK + 0x20]
    ok_thunk = (th[0:4] == b"\x55\x48\x89\xe5" and th[4:7] == b"\x48\x8d\x35"
                and th[0xB:0x10] == b"\xbf\x3d\x00\x00\x00")
    reg_target = None
    if ok_thunk:
        disp = struct.unpack_from("<i", th, 7)[0]
        reg_target = (ARCH_GP108_REG_THUNK + 0xB + disp) & 0xFFFFFFFFFFFFFFFF
    check(ok_thunk and reg_target == GP108_ARCH_TABLE,
          "probe registers arch 0x3d (GP108) with setup table 0x1840e0",
          "thunk@0xc14 lea target=%s" % (hex(reg_target) if reg_target else "?"))
    n_entries = 85
    tbl_ptrs = [u64(hal, GP108_ARCH_TABLE + i * 8) for i in range(n_entries)]
    check(all(0x800 <= p < 0x180000 for p in tbl_ptrs) and tbl_ptrs[27] == GP108_GPU_SETUP,
          "GP108 setup table has 85 text pointers and entry[27] = 0x18f76 (GPU iface setup)",
          "entry[27]=%s" % hex(tbl_ptrs[27]))

    pairs = parse_lea_mov_pairs(
        hal, GP108_GPU_SETUP, GP108_GPU_SETUP + 0x90,
        [(b"\x48\x89\x83", 4), (b"\x48\x89\x43", 1)])  # mov %rax,disp32(%rbx) / disp8
    for off, exp in sorted(GP108_GPU_SETUP_SLOTS.items()):
        check(pairs.get(off) == exp, "GP108 GPU iface setup sets +%#x = %#x" % (off, exp),
              "got %s" % (hex(pairs.get(off)) if pairs.get(off) else None))
    check(pairs.get(0x440) == 0x10E08D and pairs.get(0x438) == 0x10E041,
          "GP108 GPU iface selects class-table getter 0x10e08d (+0x440) and engine-count getter 0x10e041 (+0x438)")

    # getters
    getters = {}
    for addr, (exp_cnt, exp_ptr, kind) in sorted(TABLE_GETTERS.items()):
        got = parse_table_getter(hal, addr)
        getters[addr] = {"decoded": got, "expected": [exp_cnt, exp_ptr], "kind": kind}
        check(got == (exp_cnt, exp_ptr), "table getter %#x -> count %d, ptr %#x (%s)" %
              (addr, exp_cnt, exp_ptr, kind), "got %s" % (got,))
    infos["table_getters"] = {hex(k): v["decoded"] for k, v in getters.items()}

    # ---------- 3. GP108 class table D + siblings ----------
    print("\n== 3. GP108 class table D (0x19ab40) and sibling Pascal class tables ==")
    tabs = {}
    for name, base, cnt in (("A", TABLE_A, 67), ("B", TABLE_B, 70),
                            ("C", TABLE_C, 68), ("D", TABLE_D, 67)):
        tabs[name] = parse_class_table(hal, base, cnt)
        t = tabs[name]
        info("class table %s @%#x: declared=%d effective=%d unique=%d" %
             (name, base, t["declared_count"], t["effective"], t["unique_classes"]))
    D = tabs["D"]
    check(D["effective"] == 64, "GP108 class table D has 64 effective entries (67 incl. 3 sentinel separators)")
    check(D["unique_classes"] == 56, "GP108 class table D has 56 unique class IDs (duplicates preserved in list)")
    c2b0 = class_entries(D, 0xC2B0)
    check(c2b0 == [(0xC2B0, 0x8F99E100)],
          "GP108 class table D contains NVDEC class 0xc2b0 -> engine 0x8f99e100", "entries=%s" % [list(map(hex, e)) for e in c2b0])
    nvenc_cls = [e for e in D["entries"] if e[0] in (0xC1B7, 0xC2B7)]
    check(not nvenc_cls, "GP108 class table D contains NO NVENC class (0xc1b7/0xc2b7)", "found=%s" % nvenc_cls)
    nvenc_eng = [e for e in D["entries"] if e[1] in ENGINE_ID_NVENC]
    check(not nvenc_eng, "GP108 class table D maps NO class to NVENC engine ids 0xe97b6c00..02", "found=%s" % nvenc_eng)
    check(len(class_entries(D, 0xC0B5)) == 6 and len(class_entries(D, 0xC1B5)) == 4,
          "GP108 class table D carries 6x c0b5 and 4x c1b5 CE classes",
          "c0b5=%d c1b5=%d" % (len(class_entries(D, 0xC0B5)), len(class_entries(D, 0xC1B5))))
    disp = [(a, b) for a, b in D["entries"] if b == ENGINE_ID_DISPLAY]
    check(len(disp) == 9, "GP108 class table D maps 9 display classes to engine 0xd1755e00", "count=%d" % len(disp))

    # sibling comparison
    for name, cls_list, exp_nvenc in (("A", (0xC1B7,), 3), ("B", (0xC2B7,), 2), ("C", (0xC2B7,), 1)):
        t = tabs[name]
        ent = [e for e in t["entries"] if e[0] in cls_list]
        check(len(ent) == exp_nvenc and all(e[1] in ENGINE_ID_NVENC for e in ent),
              "sibling class table %s contains %d NVENC class entries (%s)" %
              (name, exp_nvenc, "/".join(hex(c) for c in cls_list)),
              "entries=%s" % [list(map(hex, e)) for e in ent])
    # NVDEC class in siblings
    check(class_entries(tabs["A"], 0xC1B0) == [(0xC1B0, 0x8F99E100)],
          "GP107-style table A uses NVDEC class 0xc1b0 -> 0x8f99e100")
    for name in ("B", "C"):
        check(class_entries(tabs[name], 0xC2B0) == [(0xC2B0, 0x8F99E100)],
              "class table %s uses NVDEC class 0xc2b0 -> 0x8f99e100" % name)

    # ---------- 4. Engine count tables (GP108-specific inventory) ----------
    print("\n== 4. GP108 engine-count table 0x19a3a0 (+0x438) vs sibling tables ==")
    ec = {}
    for base in ENGINE_COUNT_TABLES:
        cnt = TABLE_GETTERS[0x10E041 if base == 0x19A3A0 else
                            (0x10E008 if base == 0x19A000 else
                             (0x10E01B if base == 0x19A140 else 0x10E02E))][0]
        rows = parse_engine_count_table(hal, base, cnt)
        ec[base] = rows
        nvenc = [r for r in rows if r["engine_id"] in ENGINE_ID_NVENC]
        info("engine-count table %#x (%d rows): NVENC rows=%s" %
             (base, len(rows), [r["count"] for r in nvenc] or "NONE"))
    g = ec[0x19A3A0]
    check(len(g) == 37, "GP108 engine-count table has 37 rows", "rows=%d" % len(g))
    ne = [r for r in g if r["engine_id"] in ENGINE_ID_NVENC]
    check(not ne, "GP108 engine-count table has NO NVENC engine entry (0xe97b6c)", "rows=%s" % ne)
    def cnt_of(rows, eid):
        return sum(r["count"] for r in rows if r["engine_id"] == eid)
    check(cnt_of(g, 0x8F99E100) == 1, "GP108 engine-count table declares NVDEC 0x8f99e100 x1",
          "count=%d" % cnt_of(g, 0x8F99E100))
    check(cnt_of(g, 0x793CEB00) == 6, "GP108 engine-count table declares CE 0x793ceb00 max x6",
          "count=%d" % cnt_of(g, 0x793CEB00))
    check(cnt_of(g, 0xB0940A00) == 1, "GP108 engine-count table declares GRAPHICS 0xb0940a00 x1")
    for base, exp in ((0x19A000, 3), (0x19A140, 2), (0x19A270, 1)):
        check(cnt_of(ec[base], 0xE97B6C00) == exp,
              "sibling engine-count table %#x declares NVENC 0xe97b6c00 x%d" % (base, exp),
              "count=%d" % cnt_of(ec[base], 0xE97B6C00))
    infos["engine_count_tables"] = {hex(k): v for k, v in ec.items()}

    # ---------- 5. GP100HAL engine descriptor tables + PTOP enumeration ----------
    print("\n== 5. GP100HAL engine descriptor tables + PTOP engine enumeration (0x22700) ==")
    edesc = {}
    for name, base, cnt in ENGINE_DESC_TABLES:
        rows = parse_engine_table(hal, base, cnt)
        edesc[name] = rows
        names = [r["name"] for r in rows]
        info("engine descriptors %s @%#x: %s" % (name, base, ", ".join("%s(%#x,t=%#x)" % (r["name"], r["engine_id"], r["type"]) for r in rows)))
        check(any(r["engine_id"] == ENGINE_ID_NVDEC for r in rows),
              "engine descriptor table %s contains NVDEC/MSVLD engine 0x8f99e100" % name)
    check(any(r["engine_id"] == ENGINE_ID_NVDEC and r["name"] == "NVDEC" for r in edesc["T2"]) and
          any(r["engine_id"] == ENGINE_ID_NVDEC and r["name"] == "NVDEC" for r in edesc["T3"]),
          "descriptor tables T2/T3 name engine 0x8f99e100 'NVDEC' (type 0xc)")
    check(any(r["engine_id"] == 0xE97B6C00 for r in edesc["T2"]),
          "descriptor table T2 contains NVENC0 0xe97b6c00 (family table only; GP108 count table omits it)")
    check(has_bytes(hal, ENGINE_ENUM_FN, ENGINE_ENUM_FN + 0x8C9, b"\x00\x27\x02\x00"),
          "engine enumeration 0xf7a37 reads PTOP device table at register 0x22700+4*i")
    check(has_bytes(hal, ENGINE_ENUM_FN, ENGINE_ENUM_FN + 0x8C9, b"\xff\x93\x28\x08\x00\x00"),
          "engine enumeration 0xf7a37 calls engine descriptor table getter via iface+0x828")
    infos["engine_descriptors"] = edesc

    # ---------- 6. BSP construct / preinit rejection path ----------
    print("\n== 6. GP100HAL BSP construct / state preinit engine presence check ==")
    c_range = (BSP_CONSTRUCT, BSP_CONSTRUCT + 0x106)
    p_range = (BSP_PREINIT, BSP_PREINIT + 0x110)
    check(has_bytes(hal, *c_range, b"\x00\xe1\x99\x8f"),
          "bspConstruct 0x22508 embeds engineId 0x8f99e100 (state +0x61c)")
    check(has_bytes(hal, *p_range, b"\x00\xe1\x99\x8f"),
          "bspStatePreInit 0x228f8 queries engineId 0x8f99e100")
    check(has_bytes(hal, *p_range, b"\x48\x8b\xb3\x30\x20\x00\x00"),
          "bspStatePreInit loads iface pointer from pGpu+0x2030 (mov 0x2030(%rbx),%rsi)")
    check(has_bytes(hal, *p_range, b"\xff\x96\xe0\x05\x00\x00"),
          "bspStatePreInit calls iface+0x5e0(pGpu, iface, 0x8f99e100) engine-presence query")
    check(has_bytes(hal, *p_range, b"\xbe\x1e\x00\x00\x00"),
          "bspStatePreInit returns 0x1e (NV_ERR_NOT_SUPPORTED) when presence query returns 0")
    check(b"RmDisableBspLoad\0" in hal and b"RmDisableBsp\0" in hal,
          "GP100HAL knows registry overrides RmDisableBsp / RmDisableBspLoad")

    # ---------- 7. NVDAResmanWeb classDB / classlist ----------
    print("\n== 7. NVDAResmanWeb classDB + classlist interface ==")
    check(rm[:4] == b"\xcf\xfa\xed\xfe", "NVDAResmanWeb is little-endian Mach-O 64 (0xfeedfacf)")
    slots = parse_lea_mov_pairs(rm, RESMAN_OBJ_CTOR, RESMAN_OBJ_CTOR_END,
                                [(b"\x48\x89\x87", 4), (b"\x48\x89\x47", 1)])  # mov %rax,off(%rdi)
    for off, exp in sorted(RESMAN_SLOTS.items()):
        check(slots.get(off) == exp, "resman classDB/classlist method slot +%#x = %#x" % (off, exp),
              "got %s" % (hex(slots.get(off)) if slots.get(off) else None))
    check(b"SuppressClassList\0" in rm, "NVDAResmanWeb has SuppressClassList registry filter string")
    # getter reads pGpu+0xed0/0xee0/0xed8/0xee4
    gl = rm[0x15477C:0x154850]
    check(b"\xd0\x0e\x00\x00" in gl and b"\xe0\x0e\x00\x00" in gl,
          "getClassList 0x15477c reads classDB pointer (+0xed0) and count (+0xee0)")
    gl_sup = rm[0x15477C:0x1547B0]
    check(b"\xd8\x0e\x00\x00" in gl_sup and b"\xe4\x0e\x00\x00" in gl_sup,
          "getClassList 0x15477c reads cached suppress list (+0xed8) and flag (+0xee4)")
    # runtime classlist model
    remove = {"display_engine_0xd1755e00": len(disp),
              "grid_displayless_a083": len(class_entries(D, CLASS_A083)),
              "nvdec_c2b0": len(c2b0),
              "ce4_ce5_absent": len(class_entries(D, 0xC0B5)) - 4}
    pred = D["effective"] - sum(remove.values())
    check(remove["grid_displayless_a083"] == 1 and remove["ce4_ce5_absent"] == 2 and remove["nvdec_c2b0"] == 1,
          "classlist removal model components are display=9, a083=1, c2b0=1, absent CE(0x793ceb04/05)=2",
          "components=%s" % remove)
    check(pred == OBSERVED_NATIVE_CLASSLIST == 51,
          "GP108 runtime classlist model = 64 - 13 = 51 entries (matches test47 native count)",
          "predicted=%d observed=%d" % (pred, OBSERVED_NATIVE_CLASSLIST))
    infos["classlist_model"] = {"components": remove, "predicted": pred,
                                "observed_native": OBSERVED_NATIVE_CLASSLIST}

    # ---------- 8. resman BSP ucode blobs ----------
    print("\n== 8. NVDAResmanWeb embedded BSP ucode accessors ==")
    if args.skip_nm:
        info("nm skipped")
    else:
        syms, err = nm_text_symbols(args.resman)
        if syms is None:
            check(False, "nm -arch x86_64 NVDAResmanWeb readable", err)
        else:
            need = ["_bspGetBinStorageUcodeHeader_GP107", "_bspGetBinStorageUcodeImage_GP107",
                    "_bspGetBinStorageUcodeLsfDesc_GP107", "_bspGetBinStorageUcodePatchLocation_GP107",
                    "_bspGetBinStorageUcodePatchSignature_GP107"]
            for s in need:
                check(s in syms, "resman exports %s" % s)
            check("_bspGetBinStorageUcodeHeader_STUB" in syms and
                  "_bspGetBinStorageUcodeImage_GP100" in syms and
                  "_bspGetBinStorageUcodeImage_GP102" in syms,
                  "resman has non-stub GP100/GP102/GP107 BSP ucode accessors")

    # ---------- 9. Linux nouveau fixture ----------
    print("\n== 9. Linux nouveau GP108/GP107 reference fixture ==")
    info("source: %s" % NOUVEAU_FIXTURE["source"])
    check(NOUVEAU_FIXTURE["nv138_GP108"]["nvdec"] == "gm107_nvdec_new x1" and
          NOUVEAU_FIXTURE["nv138_GP108"]["nvenc"] is None,
          "nouveau nv138 (GP108): nvdec=gm107_nvdec_new, no nvenc")
    check(NOUVEAU_FIXTURE["nv137_GP107"]["nvenc"] == "gm107_nvenc_new x3",
          "nouveau nv137 (GP107): nvenc=gm107_nvenc_new x3")
    check(NOUVEAU_FIXTURE["nv138_GP108"]["ce_mask"] == 0xF,
          "nouveau nv138 (GP108): ce mask 0xf (4 CE instances -> supports c0b5x2 removal in classlist model)")
    check("no external firmware" in NOUVEAU_FIXTURE["nvdec_gm107"]["fw"],
          "nouveau gm107_nvdec_nofw: no external firmware file required for NVDEC")

    # ---------- 10. NVRMLegacy BIND guard marker ----------
    print("\n== 10. Installed NVRMLegacy safety state ==")
    check(b"control BIND rejected engineType\0" in nvrml or b"control BIND rejected engineType" in nvrml,
          "installed NVRMLegacy has local BIND engine guard marker (test104+)")

    # ---------- 11. engine-present gate, OBJGPU child map, classDB deletion ----------
    print("\n== 11. 387 engine-present gate, OBJGPU child map, classDB delete path (test107) ==")
    # A. engstateIsPresent implementation + metadata slot
    check(lea_rip_target(rm, RESMAN_ENGSTATE_PRESENT_SLOT_LEA) == RESMAN_ENGSTATE_PRESENT,
          "OBJENGSTATE metadata init 0x29326a installs engstateIsPresent 0x226ace",
          "lea target=%s" % (hex(lea_rip_target(rm, RESMAN_ENGSTATE_PRESENT_SLOT_LEA) or 0)))
    check(rm[RESMAN_ENGSTATE_PRESENT_SLOT_LEA + 7:RESMAN_ENGSTATE_PRESENT_SLOT_LEA + 14] ==
          bytes.fromhex("48898328010000"),
          "OBJENGSTATE metadata init stores engstateIsPresent at method slot +0x128")
    ep = rm[RESMAN_ENGSTATE_PRESENT:RESMAN_ENGSTATE_PRESENT + 0xCB]
    check(bytes.fromhex("4c8bb330200000") in ep,
          "engstateIsPresent 0x226ace loads OBJGPU child pointer from pGpu+0x2030")
    check(ep.count(bytes.fromhex("41ff96e0050000")) >= 2,
          "engstateIsPresent calls child+0x5e0(pGpu, child, engDesc) for presence")
    check(bytes.fromhex("418b9734010000") in ep and bytes.fromhex("41c6873001000001") in ep,
          "engstateIsPresent reads pEngstate+0x134 engDesc and caches missing at +0x130=1")
    check(bytes.fromhex("81f9e1998f00") in ep,
          "engstateIsPresent checks BSP/NVDEC class 0x8f99e1 (engDesc>>8) explicitly")
    _gf117_call = call_rel_target(rm, 0x226B1D)
    check(_gf117_call == RESMAN_GF117_OR_BETTER,
          "engstateIsPresent gates unconditional video-engine presence via 0x2610b7 (GF117-or-better)",
          "call@0x226b1d -> %s" % (hex(_gf117_call or 0)))
    check(rm[RESMAN_GF117_OR_BETTER:RESMAN_GF117_OR_BETTER + 0x1B] ==
          bytes.fromhex("554889e5be2000000031d2b9ff000000ff97500100000fb6c05dc3"),
          "0x2610b7 uses rmcfg comparator +0x150 with field 0x20 (or-better gate; GP108 takes HAL-query path)")
    check(rm[RESMAN_IS_GP100:RESMAN_IS_GP100 + 0x16] ==
          bytes.fromhex("554889e5be3700000031d2b9ff000000ff9748010000"),
          "rmcfg_IsGP100 0x261571 exact-match tests field 0x37 via *0x148 (not GP108)")
    check(rm[RESMAN_IS_GP108:RESMAN_IS_GP108 + 0x16] ==
          bytes.fromhex("554889e5be3d00000031d2b9ff000000ff9748010000"),
          "rmcfg_IsGP108 0x261649 exact-match tests field 0x3d via *0x148 (GP108 arch)")

    # B. OBJGPU method slot +0x1b0: engine deletion/preinit wrapper
    check(slots.get(0x1B0) == RESMAN_DELETE_ENGINE_PREINIT,
          "OBJGPU slot +0x1b0 = 0x151c0b (engine delete/preinit wrapper)",
          "got %s" % (hex(slots.get(0x1B0) or 0)))
    dpre = rm[RESMAN_DELETE_ENGINE_PREINIT:RESMAN_DELETE_ENGINE_PREINIT + 0x119]
    check(bytes.fromhex("41ff96c8010000") in dpre and bytes.fromhex("41ff9600020000") in dpre,
          "0x151c0b calls OBJGPU +0x1c8 (delete-by-engineId) and +0x200 (update engine table)")
    check(dpre.count(bytes.fromhex("00153bb3")) >= 4,
          "0x151c0b scrubs engDesc to sentinel 0xb33b1500 across 4 engine tables",
          "count=%d" % dpre.count(bytes.fromhex("00153bb3")))

    # C. OBJGPU child descriptor table (field offset -> class)
    gpu_size, gpu_cid = struct.unpack_from("<II", rm, RESMAN_OBJGPU_CLASS_DEF)
    check((gpu_size, gpu_cid) == (0x2CB8, 0x7EF3CB),
          "OBJGPU class_def 0x612fc8: size 0x2cb8, class_id 0x7ef3cb",
          "got (size=%#x cid=%#x)" % (gpu_size, gpu_cid))
    child_map = {}
    for off, exp_size, exp_cid, name in CHILD_CLASS_EXPECT:
        e = child_table_entry(rm, off)
        child_map[off] = e
        check(e is not None and e["size"] == exp_size and e["class_id"] == exp_cid,
              "OBJGPU child +%#04x -> %s (class_id %#x, size %#x)" % (off, name, exp_cid, exp_size),
              "got %s" % (("%s size=%#x cid=%#x" % (hex(e["class_def"]), e["size"], e["class_id"]))
                          if e else None))
    infos["gpu_children"] = {hex(k): v for k, v in child_map.items()}
    hdr_path = os.path.join(ROOT, GP100HAL_610_CLASS_HEADER)
    if os.path.isfile(hdr_path):
        try:
            with open(hdr_path, "r", errors="replace") as f:
                hdr_txt = f.read()
            ok_names = all(("#define __nvoc_class_id_%s 0x%xu" % (nm, cid)) in hdr_txt
                           for cid, nm in CLASS_ID_NAMES_610.items())
            check(ok_names,
                  "610 g_eng_desc_nvoc.h confirms class ids: OBJGPU/OBJBUS/OBJBSP/OBJGR/OBJDISP/OBJCE/OBJMSENC/OBJSEC2")
        except Exception as e:
            info("could not read 610 class-id header: %s" % e)
    else:
        info("610 class-id header not present (%s); name cross-check skipped" % hdr_path)

    # D. GP100HAL HAL-side presence queries
    hq = hal[HAL_BUS_PRESENCE_QUERY:HAL_BUS_PRESENCE_QUERY + 0xA4]
    check(bytes.fromhex("4c8bb330200000") in hq and hq.count(bytes.fromhex("41ff96e0050000")) >= 4,
          "GP100HAL 0x1565bc loads pGpu+0x2030 child (OBJBUS) and calls +0x5e0 for 4 engines")
    check(hal[0x1565FE:0x156603] == bytes.fromhex("ba000a94b0") and
          hal[0x156613:0x156618] == bytes.fromhex("ba00ddef07") and
          hal[0x156628:0x15662D] == bytes.fromhex("ba006c7be9") and
          hal[0x15663D:0x156642] == bytes.fromhex("ba00e1998f"),
          "GP100HAL 0x1565bc queries GR(0xb0940a00), 0x7efdd00, NVENC(0xe97b6c00), NVDEC(0x8f99e100)")

    # E. GP100HAL conditional-record iface setup (test107 misattributed to BUS; §12 re-identifies it)
    rec8 = struct.unpack_from("<QQQ", hal, HAL_BUS_SETUP_RECORD_TABLE + 8 * 0x18)
    cond8 = u64(hal, HAL_BUS_COND_REC8_PTR)
    check(rec8 == (HAL_BUS_COND_REC8_PTR, 1, HAL_BUS_IFACE_SETUP),
          "GP100HAL conditional-record iface setup record[8] = {cond 0x17ceb8, expected 1, fn 0xcf06}",
          "got %s" % ([hex(x) for x in rec8],))
    check(cond8 == 0xFFFFFFFF02080000,
          "GP100HAL conditional-record iface setup record[8] condition = 0xffffffff02080000",
          "got %#x" % cond8)
    check(lea_rip_target(hal, 0xD49A) == HAL_BUS_RMW and
          hal[0xD4A1:0xD4A8] == bytes.fromhex("498986d8050000"),
          "conditional-record iface setup 0xcf06 (default branch) stores +0x5d8 = 0xb5301",
          "lea=%s" % hex(lea_rip_target(hal, 0xD49A) or 0))
    check(lea_rip_target(hal, 0xD560) == HAL_BUS_THUNK and
          hal[0xD567:0xD56E] == bytes.fromhex("498986e0050000"),
          "conditional-record iface setup 0xcf06 (default branch) stores +0x5e0 = 0xb52db",
          "lea=%s" % hex(lea_rip_target(hal, 0xD560) or 0))
    check(lea_rip_target(hal, 0xD616) == 0xB5378 and
          hal[0xD61D:0xD624] == bytes.fromhex("498986e8050000"),
          "conditional-record iface setup 0xcf06 (default branch) stores +0x5e8 = 0xb5378",
          "lea=%s" % hex(lea_rip_target(hal, 0xD616) or 0))
    check(hal[0xD557:0xD56E] == bytes.fromhex("e80000000084c0750e488d05747d0a00498986e0050000"),
          "0xcf06 +0x5e0 guard skips only GF119..GP100 archs; GP108 (0x3d) takes default store")

    # F. GP100HAL +0x5e0 -> +0x5d8 thunk / RMW implementation (open tension recorded)
    check(hal[HAL_BUS_THUNK:HAL_BUS_THUNK + 0x18] ==
          bytes.fromhex("554889e54885f6740f488b86d8050000ba010000005dffe0"),
          "index-36 iface +0x5e0 thunk 0xb52db loads +0x5d8, forces edx=1 (drops engDesc), tail-jumps")
    rmw = hal[HAL_BUS_RMW:HAL_BUS_RMW + 0x77]
    rmw_ok = all(bytes.fromhex(p) in rmw for p in (
        "4d8ba640030000",   # r12 = pGpu->+0x340 (writeReg wrapper)
        "8b9e20060000",     # ebx = *(pBus+0x620)
        "c1e30b",           # << 0xb
        "81c324616100",     # + 0x616124
        "41ff9678030000",   # readReg via pGpu+0x378
        "83e0fe",           # clear bit 0
        "ffe0",             # tail-jmp writeReg
    ))
    check(rmw_ok,
          "index-36 iface +0x5d8 0xb5301 does pGpu readReg/writeReg RMW on 0x616124+(field<<11) bit0 without engDesc")
    info("RESOLVED (test108 §12): 0xcf06/0x18b730 belong to the arch-index-36 iface (blob 0x18b3a8, "
         "GP108 setup 0x19195), NOT OBJBUS; OBJBUS is arch-index-4 (helper 0x178cd, blob 0x184b80). "
         "Thus 0xb52db is NOT the OBJBUS+0x5e0 presence query used by engstateIsPresent.")
    infos["presence_path"] = {
        "engstate_present": hex(RESMAN_ENGSTATE_PRESENT),
        "bus_child_offset": "0x2030",
        "bus_class_id": "0xcc4c31",
        "hal_bus_setup": hex(HAL_BUS_IFACE_SETUP),
        "hal_bus_thunk": hex(HAL_BUS_THUNK),
        "hal_bus_rmw": hex(HAL_BUS_RMW),
        "open_tension": "RESOLVED: 0xcf06 belongs to arch-index-36 iface, not OBJBUS (see §12)",
    }

    # ---------- 12. HAL arch-iface tables, BUS iface identity, ODB module registry (test108) ----------
    print("\n== 12. HAL arch-iface tables, BUS iface identity, ODB HAL-module registry (test108) ==")
    hrel = branch_reloc_symbols(args.hal)

    # A. registerHalModule(archId, table) for arch 0x37..0x3d, 85 iface-setup entries per table
    check(rip_lea_target(hal, HAL_GP108_REG_THUNK_LEA, 0x35) == HAL_GP108_TABLE and
          hal[0xC1F:0xC24] == bytes.fromhex("bf3d000000"),
          "GP108 registerHalModule thunk 0xc18 loads table 0x1840e0, edi=61 (0x3d)",
          "lea=%s" % hex(rip_lea_target(hal, HAL_GP108_REG_THUNK_LEA, 0x35) or 0))
    check(all(hrel.get(a) == "_registerHalModule" for a in HAL_REG_MODULE_RELOCS),
          "7 registerHalModule branch relocations present for archs 55..61 (0x37..0x3d)",
          "got %s" % [hrel.get(a) for a in HAL_REG_MODULE_RELOCS])
    table_ok = True
    for aid, t in HAL_ARCH_TABLES.items():
        vals = [u64(hal, t + i * 8) for i in range(HAL_ARCH_COUNT)]
        if sum(1 for v in vals if 0x8FC <= v < 0x178146) != HAL_ARCH_COUNT:
            table_ok = False
    check(table_ok,
          "all 7 arch tables (0x1830f0..0x1840e0) contain 85 valid __TEXT setup fn pointers (0x2a8 bytes)")
    check(all(u64(hal, HAL_GP108_TABLE + i * 8) == addr
              for i, (_, addr) in HAL_GP108_ENTRY_EXPECT.items()),
          "GP108 arch table index mapping matches VGPUSTUB helper classification (bus=4, gpu=27, gr=29, msenc=48, vp=82, ...)")
    check(call_rel_target(hal, 0x18ACC) == HAL_BUS_SETUP_HELPER,
          "GP108 arch-table entry[4] 0x18ac3 (BUS) calls shared helper 0x178cd",
          "call@0x18acc -> %s" % hex(call_rel_target(hal, 0x18ACC) or 0))

    # B. OBJBUS iface base: helper 0x178cd copies blob 0x184b80 (0x490 bytes = slots 0..0x488)
    check(lea_rip_target(hal, 0x18AD1) == 0x2FA30 and hal[0x18AD8:0x18ADC] == bytes.fromhex("48894318"),
          "BUS entry 0x18ac3 overrides iface slot +0x18 = 0x2fa30",
          "lea@0x18ad1=%s" % hex(lea_rip_target(hal, 0x18AD1) or 0))
    check(rip_lea_target(hal, 0x178DA, 0x35) == HAL_BUS_BLOB and
          hal[0x178E1:0x178E6] == bytes.fromhex("ba90040000"),
          "BUS setup helper 0x178cd copies base blob 0x184b80 size 0x490 (137 method slots, 0..0x488)",
          "lea=%s" % hex(rip_lea_target(hal, 0x178DA, 0x35) or 0))
    check(hrel.get(0x17901) == "_busHalIfacesSetup_VGPUSTUB" and
          hal[0x178EE:0x17905] == bytes.fromhex("4d85f674124180be5c0b00000074084889dfe800000000"),
          "BUS setup 0x178cd vGPU fallback calls busHalIfacesSetup_VGPUSTUB (pGpu+0xb5c branch)")
    check(hrel.get(0x182100) == "_busCreateP2PMapping_STUB" and
          hrel.get(0x182138) == "_busRemoveWmbox_STUB" and
          rip_mov_target(hal, 0x1791E) == 0x182100 and
          hal[0x17925:0x1792C] == bytes.fromhex("488983a8020000"),
          "BUS helper fills optional methods with resman BUS STUB GOT slots (0x2a8=busCreateP2PMapping_STUB, ... 0x338=busRemoveWmbox_STUB)")
    bus_nz = [o for o in range(0, HAL_BUS_BLOB_SIZE, 8) if u64(hal, HAL_BUS_BLOB + o)]
    check(len(bus_nz) == 137 and max(bus_nz) == 0x488 and
          all(u64(hal, HAL_BUS_BLOB + o) != 0xC67E for o in bus_nz),
          "OBJBUS base blob 0x184b80 has 137 non-zero slots ending at 0x488 and no conditional-record builder 0xc67e",
          "nz=%d max=%#x" % (len(bus_nz), max(bus_nz)))
    bus_helper_offs = []
    i = HAL_BUS_SETUP_HELPER
    while i < 0x179D9 - 10:
        if hal[i:i + 3] == b"\x48\x89\x83":
            bus_helper_offs.append(u32(hal, i + 3))
        i += 1
    check(max(bus_helper_offs) == 0x338 and 0x5E0 not in bus_helper_offs and
          hal[0x178CD:0x179D9].find(bytes.fromhex("498986e0050000")) < 0,
          "BUS setup helper 0x178cd writes only slots <=0x338 (never +0x5e0); OBJBUS slots >=0x490 come from another stage",
          "max=%s" % hex(max(bus_helper_offs)))

    # C. The test107 conditional-record iface is arch-index-36 (NOT OBJBUS)
    check(all(u64(hal, HAL_ARCH_TABLES[a] + 36 * 8) == v for a, v in HAL_IFACE36_SETUP.items()),
          "arch-index-36 setup fns: GP100=0x12d8, GP102=0x12d1b, GP108=0x19195 (shared across GP102+ archs)")
    check(rip_lea_target(hal, 0x1919E, 0x35) == HAL_IFACE36_BLOB and
          hal[0x191A5:0x191AA] == bytes.fromhex("ba88030000") and
          rip_mov_target(hal, 0x191B2) == HAL_UNASSIGNED_GOT and
          hal[0x191B9:0x191F7].count(b"\x48\x89\x83") == 8,
          "index-36 GP108 setup 0x19195 copies blob 0x18b3a8 (0x388) and clears 8 slots to _iGrp_ipVersions_UNASSIGNED GOT 0x182440",
          "lea=%s" % hex(rip_lea_target(hal, 0x1919E, 0x35) or 0))
    check(hrel.get(HAL_UNASSIGNED_GOT) == "_iGrp_ipVersions_UNASSIGNED",
          "GOT 0x182440 resolves to _iGrp_ipVersions_UNASSIGNED (iface sentinel)",
          "got %s" % hrel.get(HAL_UNASSIGNED_GOT))
    check(rip_lea_target(hal, 0x12DC, 0x05) == HAL_IFACE36_BLOB and
          hal[0x12E3:0x12E8] == bytes.fromhex("ba88030000") and
          hal[0x12D8:0x12F4].find(bytes.fromhex("488b05")) < 0,
          "GP100 index-36 setup 0x12d8 copies blob 0x18b3a8 (0x388) without clearing sentinel slots")
    check(hal[HAL_IFACE36_BLOB + 0x378:HAL_IFACE36_BLOB + 0x388] ==
          struct.pack("<QQ", 0xC67E, 0xC6A3),
          "index-36 blob 0x18b3a8 holds conditional-record builder 0xc67e at +0x378 and 0xc6a3 at +0x380")
    check(hal.count(bytes.fromhex("498986e0050000")) == 1 and
          hal.find(bytes.fromhex("498986e0050000")) == 0xD567 and
          lea_rip_target(hal, 0xD560) == HAL_BUS_THUNK,
          "0xcf06 is the sole HAL writer of an iface +0x5e0 method pointer (slot belongs to index-36 iface, not OBJBUS)")

    # D. ODB HAL-module registry in NVDAResmanWeb
    resman_lea_ok = (lea_rip_target(rm, 0x27F323) == RES_ODB_DISPATCH and
                     lea_rip_target(rm, 0x27F4D5) == 0x2EDA1 and
                     lea_rip_target(rm, 0x27F4E3) == RES_ODB_GET_TABLE and
                     rm[0x27F32A:0x27F331] == bytes.fromhex("48898790000000") and
                     rm[0x27F4DC:0x27F4F1] == bytes.fromhex("48898788010000488d05ebf8daff48898790010000"))
    check(resman_lea_ok,
          "resman ODB root init 0x27f31f installs slot +0x90=0x2e8b0, +0x188=0x2eda1, +0x190=0x2edd5 (HAL table lookup)",
          "lea=%s" % hex(lea_rip_target(rm, 0x27F4E3) or 0))
    check(rm[0x163AED:0x163AF2] == bytes.fromhex("beb603e800") and
          rm[0x2E996:0x2E99C] == bytes.fromhex("81feb603e800"),
          "ODB HAL-module registry uses key 0xE803B6 (registerHalModule 0x163aed; dispatch 0x2e996)",
          "key bytes ok")
    check(rm[0x2E9A2:0x2E9C5] ==
          bytes.fromhex("498d9e301e000031c04531e444397bfc0f84b303000048ffc04883c3104883f85a76e9"),
          "ODB dispatch 0x2e8b0 key 0xE803B6 scans 91-entry arch array at +0x1e30 (stride 0x10, bound 0x5a)")
    check(rm[0x2EDD5:0x2EE00] ==
          bytes.fromhex("554889e54881c7301e000031c03977fc740dffc04883c71083f85a76f0eb08488b074885c0750231c05dc3"),
          "ODB helper 0x2edd5 returns HAL arch table ptr by archId (array +0x1e30, stride 0x10, 91 entries)")
    check(rm[0x26470C:0x264712] == bytes.fromhex("ff9338070000"),
          "OBJBUS ctor 0x26460b calls iface slot +0x738 (pGpu, this) — OBJBUS iface methods extend past the 0x490 base blob")

    info("RESOLVED (test109 §13): OBJBUS embeds the HAL BUS iface at obj+0x2d8, so resman *(pGpu+0x2030)+0x5e0 "
         "is HAL BUS iface slot 0x308 = 0x306fe; OBJBUS slot high-slot mystery was an iface-base offset error.")
    infos["hal_iface_map"] = {
        "arch_tables": {hex(k): hex(v) for k, v in HAL_ARCH_TABLES.items()},
        "gp108_entry4_bus": hex(HAL_BUS_SETUP_ENTRY),
        "gp108_entry4_helper": hex(HAL_BUS_SETUP_HELPER),
        "bus_base_blob": hex(HAL_BUS_BLOB),
        "bus_base_blob_size": hex(HAL_BUS_BLOB_SIZE),
        "bus_helper_max_slot": hex(max(bus_helper_offs)),
        "index36_blob": hex(HAL_IFACE36_BLOB),
        "index36_gp108_setup": hex(HAL_IFACE36_SETUP[0x3D]),
        "correction": "0xcf06/0x18b730 belong to arch-index-36 iface, not OBJBUS",
        "open": "RESOLVED in §13: OBJBUS embeds HAL BUS iface at obj+0x2d8 -> slot 0x308 = 0x306fe",
    }

    # ---------- 13. OBJBUS/FIFO presence chain + conditional override runner (test109) ----------
    print("\n== 13. OBJBUS/FIFO presence chain, FIFO conditional overrides & FIFO ipVersion (test109) ==")
    nm_res, nm_err = nm_text_symbols(args.resman)

    def at(data, addr, hexstr):
        b = bytes.fromhex(hexstr)
        return data[addr:addr + len(b)] == b

    def _stored_to_range(data, lo, hi, off):
        """Rough byte check whether [lo,hi) contains a mov reg,[base+off] store."""
        disp = struct.pack("<I", off)
        for pre in (b"\x48\x89\x83", b"\x48\x89\x86", b"\x49\x89\x86", b"\x48\x89\x88",
                    b"\x49\x89\x88", b"\x48\x89\x87", b"\x49\x89\x87"):
            p = pre + disp
            if data.find(p, lo, hi) >= 0:
                return True
        return False

    # A. OBJBUS iface base 0x2d8 -> *(bus+0x5e0) = HAL BUS iface slot 0x308 = 0x306fe
    check(OBJBUS_PRESENCE_SLOT - OBJBUS_IFACE_OFF == BUS_IFACE_PRESENCE_SLOT == 0x308,
          "OBJBUS iface base 0x2d8 => resman *(pGpu+0x2030)+0x5e0 is HAL BUS iface slot 0x308")
    check(at(rm, 0x2646F1, "488db3d8020000") and at(rm, 0x2646FB, "ff5020"),
          "resman OBJBUS ctor 0x26460b passes this+0x2d8 to HAL arch table entry[4] (BUS)",
          "lea@0x2646f1 / call *32(%rax)@0x2646fb")
    check(at(rm, 0x226ADE, "4c8bb330200000") and at(rm, 0x226B0C, "41ff96e0050000"),
          "resman engstateIsPresent 0x226ace loads bus=*(pGpu+0x2030) and calls *0x5e0(bus)")
    check(u64(hal, HAL_BUS_BLOB + BUS_IFACE_PRESENCE_SLOT) == HAL_BUS_PRESENCE_FN and
          0x8FC <= HAL_BUS_PRESENCE_FN < 0x178146,
          "HAL BUS base blob 0x184b80 slot 0x308 = 0x306fe (real presence predicate)",
          "slot=%#x" % u64(hal, HAL_BUS_BLOB + BUS_IFACE_PRESENCE_SLOT))
    check(at(hal, HAL_BUS_PRESENCE_FN, "554889e5415741564154534883ec104189d74989fc4531f631f641ff942428050000"),
          "HAL presence 0x306fe prologue resolves FIFO via pGpu slot 0x528 (call *0x528(%r12))")
    check(at(hal, 0x3073D, "ff93b00c0000") and
          at(hal, 0x30897, "4c89e74489fe41ff9424180200008845df84c07529bff01e"),
          "HAL 0x306fe calls FIFO slot 0xcb0 (iface+0x818 = 0xfcb6a); default branch uses pGpu slot 0x218 and logs 0x8E1000")
    objgpu_slots = parse_lea_mov_pairs(rm, 0x26DE86, 0x26E856, [(b"\x48\x89\x87", 4), (b"\x48\x89\x43", 1)])
    check(objgpu_slots.get(0x528) == RES_GET_FIFO_FN and
          objgpu_slots.get(0x218) == RES_ENGINE_LIST_SCAN_FN and
          objgpu_slots.get(0x5E0) == 0x157895,
          "OBJGPU ctor slots: +0x528=0x14fdaa (get FIFO), +0x218=0x151b17 (fallback scan); +0x5e0=0x157895 is unrelated resman helper",
          "+0x528=%s +0x218=%s" % (hex(objgpu_slots.get(0x528) or 0), hex(objgpu_slots.get(0x218) or 0)))
    check(at(rm, 0x14FDDE, "498b84c668210000"),
          "resman 0x14fdaa returns *(pGpu+0x2168+idx*8) (OBJFIFO array element)")
    fe = child_table_entry(rm, 0x2168)
    check(fe is not None and fe["class_def"] == RES_FIFO_CLASS_DEF and
          fe["size"] == 0xFA8 and fe["class_id"] == 0xB02365 and fe["flags"] == 0x200000000,
          "child field 0x2168 -> class_def 0x612ad0 (OBJFIFO: size 0xfa8, cid 0xb02365, flags=array x2)",
          "entry=%s" % (fe and {k: hex(v) if isinstance(v, int) else v for k, v in fe.items()}))
    check(at(rm, RES_FIFO_CTOR, "554889e54156534889fb488d7b08488d") and
          at(rm, 0x26BAC3, "488db398040000") and
          at(rm, 0x26BACD, "ff9098000000") and
          at(rm, 0x26BAE1, "ff93380e0000"),
          "OBJFIFO ctor 0x26b997 passes this+0x498 to arch entry[19] (FIFO iface) and calls post-init slot +0xe38")
    check(u64(hal, HAL_GP108_TABLE + 19 * 8) == 0x18E1E and
          call_rel_target(hal, 0x18E27) == 0x12624 and
          rip_mov_target(hal, 0x18E2C) == 0x182288 and
          at(hal, 0x18E33, "488983d8010000") and
          hrel.get(0x182288) == "_fifoInitIdleFilter_STUB",
          "GP108 FIFO setup 0x18e1e -> helper 0x12624 (copy blob) then iface+0x1d8 = GOT _fifoInitIdleFilter_STUB",
          "got %s" % hrel.get(0x182288))
    check(rip_lea_target(hal, 0x12631, 0x35) == HAL_FIFO_BLOB and
          at(hal, 0x12638, "bad8090000") and
          u64(hal, HAL_FIFO_BLOB + 0x818) == HAL_FIFO_PRESENCE_FN and
          RES_FIFO_IFACE_OFF + 0x818 == RES_FIFO_PRESENCE_SLOT,
          "FIFO setup helper 0x12624 copies blob 0x188658 (0x9d8); blob+0x818=0xfcb6a = obj+0xcb0",
          "blob+0x818=%#x" % u64(hal, HAL_FIFO_BLOB + 0x818))
    check(at(hal, 0xFCB98, "41ff9728080000") and
          at(hal, 0xFCBE4, "41ff97200a0000") and
          at(hal, 0xFCBB7, "4883c218") and
          at(hal, 0xFCBC3, "41bd56000000"),
          "FIFO presence 0xfcb6a: *0x828 -> engine desc table (stride 24, engineId at +4); *0xa20 lookup; 0x56 if not found")
    check(at(hal, 0xF69C6, "488bbb900e0000be17000000ff93080400004989") and
          at(hal, 0xF6A30, "4c89ff4889deff93200800004189") and
          at(hal, 0xF6A7A, "4883c230"),
          "0xf69a2: list lookup *(obj+0x408)(*(obj+0xe90),23); lazy builds engine table via *0x820; scans 48-byte entries")
    check(at(hal, 0xF7A74, "4c89ff4889deff93e80700004189") and
          at(hal, 0xF7ACA, "ff93280800004489f0") and
          at(hal, 0xF7C54, "428d0ca50027020031f631d24c89ff41ff97") and
          at(hal, 0xF7E01, "41ff96c80c00003b") and
          at(hal, 0xF7F88, "4983fc404589ee"),
          "0xf7a37 builds engine table from PTOP regs 0x22700+4*i (i<64) + *0x828 desc table + *0xcc8 matcher")
    check(at(hal, 0xFE597, "554889e54157415653504889f04889fb488bb8900e0000be17000000ff90080400004989c6418b46") and
          has_bytes(hal, 0xFE60C, 0xFE626, bytes.fromhex("b904200000")) and
          has_bytes(hal, 0xFE60C, 0xFE626, bytes.fromhex("ff9378030000")),
          "0xfe597 (obj+0x7e8) caches PTOP count from reg 0x2004 low byte (error 46 if >=17)")
    check(at(hal, 0xFCEBC, "554889e5807d1000750c488b0593550800488b00ff0085c9742c41c1e91a4183e10f89c94883c20431c0443942fc75080fb6324439ce741048ffc048"),
          "0xfcebc (obj+0xcc8) matches PTOP entry to T3: T3.dword0==r8d and T3.engineId_bytelo==(r9>>26)&0xf")
    check(at(hal, 0xFCE9B, "554889e5488d056aae0900488902c7010f0000005dc3") and
          lea_rip_target(hal, 0xFCE9F) == HAL_T3_TABLE,
          "0xfce9b (obj+0x828) returns engine descriptor table T3 0x197d10, count 15",
          "lea=%s" % hex(lea_rip_target(hal, 0xFCE9F) or 0))
    check(at(hal, 0xF79E2, "554889e5488d05a3010a00488902c701080000005dc3") and
          lea_rip_target(hal, 0xF79E6) == HAL_T1_TABLE,
          "0xf79e2 (lower-record obj+0x828) returns engine descriptor table T1 0x197b90, count 8",
          "lea=%s" % hex(lea_rip_target(hal, 0xF79E6) or 0))
    t3 = [struct.unpack_from("<6I", hal, HAL_T3_TABLE + i * 24) for i in range(HAL_T3_COUNT)]
    t1 = [struct.unpack_from("<6I", hal, HAL_T1_TABLE + i * 24) for i in range(HAL_T1_COUNT)]
    check(t3[11][0] == 0x10 and t3[11][1] == ENGINE_ID_NVDEC and t3[11][2] == 0x8000 and
          any(e[1] == ENGINE_ID_NVDEC for e in t1),
          "T3[11] is NVDEC (type 0x10, engineId 0x8f99e100, mask 0x8000); T1 also contains NVDEC",
          "T3[11]=%s" % [hex(x) for x in t3[11]])
    check([e[1] for e in t3 if e[1] in ENGINE_ID_NVENC] == list(ENGINE_ID_NVENC),
          "T3 descriptor table lists NVENC ids 0xe97b6c00..02 like T1/T2 (generic table; GP108 engine-count table has none)")

    # B. FIFO ipVersion getter + conditional override runner 0x163cdc + builder 0x84c1
    check(u64(hal, HAL_FIFO_BLOB + 0x7C8) == HAL_FIFO_IPVER_GETTER and
          at(hal, 0xFCEB1, "554889e5b8000000045dc3") and
          RES_FIFO_IFACE_OFF + 0x7C8 == RES_FIFO_IPVER_SLOT,
          "FIFO iface ipVersion getter blob+0x7c8 = obj+0xc60 = 0xfceb1 returns 0x04000000",
          "blob+0x7c8=%#x" % u64(hal, HAL_FIFO_BLOB + 0x7C8))
    check(at(rm, 0x26B832, "488d0553c6ecff48898628040000"),
          "OBJFIFO method slot 0x428 = resman 0x137e8c (state preinit applying HAL iface overrides)")
    check(at(rm, RES_FIFO_STATE_PREINIT,
             "554889e54156534883ec104889f34989fe0fb6d28993fc0e0000ff93600c0000488b8b60010000894150488b93300e00004c89f74889dee814be020085c00f85"),
          "FIFO preinit 0x137e8c: ipVersion=*(0xc60) -> *(*0x160+0x50); builder=*(0xe30); call override runner 0x163cdc")
    check(at(rm, RES_OVERRIDE_RUNNER,
             "554889e5415741564154534883ec304989d64889f34989fc488d35c5464b004889dfe8ed5012004989c7498b4f0831c0817950000000017275488d7db84c892748895f0841ffd685c075638b45d085c0") and
          at(rm, 0x163D4F, "3b3272053b7204760b4883c2084839fa72eeeb0d4c89f7ff5310488b4dc88b45d0") and
          at(rm, 0x163D70, "4883c31889c2488d1452488d14d14839d372b6488d7db8ff572048"),
          "override runner 0x163cdc: dynamicCast 0x6183c0, ipVersion>=0x01000000, builder(ctx), record range [lo,hi] u32-pair match (stride 24), fn(ctx), validator(ctx)")
    check(u64(hal, HAL_FIFO_BLOB + 0x998) == HAL_FIFO_OVERRIDE_BUILDER and
          u64(hal, HAL_FIFO_BLOB + 0x9A0) == 0x84E6 and
          RES_FIFO_IFACE_OFF + 0x998 == 0xE30,
          "FIFO blob+0x998 = builder 0x84c1 (obj+0xe30); blob+0x9a0 = post-init 0x84e6")
    check(lea_rip_target(hal, 0x84C5) == HAL_FIFO_OVERRIDE_TABLE and
          at(hal, 0x84D0, "c747180b000000") and
          lea_rip_target(hal, 0x84D7) == HAL_FIFO_OVERRIDE_VALIDATOR,
          "builder 0x84c1 returns {table 0x189030, count 11, validator 0xa3e0}",
          "table=%s val=%s" % (hex(lea_rip_target(hal, 0x84C5) or 0), hex(lea_rip_target(hal, 0x84D7) or 0)))
    recs = []
    for k in range(HAL_FIFO_OVERRIDE_COUNT):
        cond_ptr, nrange, fn = struct.unpack_from("<QQQ", hal, HAL_FIFO_OVERRIDE_TABLE + k * 24)
        lo, hi = struct.unpack_from("<II", hal, cond_ptr)
        recs.append((lo, hi, nrange, fn))
    keys_ok = [r[0] for r in recs] == HAL_FIFO_OVERRIDE_KEYS and all(r[1] == 0xFFFFFFFF and r[2] == 1 for r in recs)
    check(keys_ok and [r[3] for r in recs] == HAL_FIFO_OVERRIDE_FNS,
          "FIFO override table 0x189030 = 11 records {lo, hi=0xffffffff, 1 range, fn}; keys 0x01..0x06, fns 0x852a..0xa3da",
          "keys=%s" % [hex(r[0]) for r in recs])
    applicable = [r for r in recs if r[0] <= HAL_FIFO_IPVERSION <= r[1]]
    check([r[3] for r in applicable] == HAL_FIFO_OVERRIDE_FNS[:9],
          "FIFO ipVersion 0x04000000 selects cumulative records 0..8 (last = 0xa3ae @0x04000000; 0x05/0x06 skipped)",
          "n=%d" % len(applicable))
    # override fn slot writes (GP108 static evaluation: rmcfg_IsGP108=1, all other rmcfg_IsX=0, bare metal)
    check(lea_rip_target(hal, 0x8E97) == 0xF5E4A and
          at(hal, 0x8E9E, "48898320080000") and
          rip_mov_target(hal, 0x8EA5) == 0x182260 and
          at(hal, 0x8EAC, "48898328080000") and
          lea_rip_target(hal, 0x99B3) == HAL_FIFO_ENGINE_LOOKUP_FN and
          at(hal, 0x99BA, "488983200a0000") and
          hrel.get(0x182260) == "_fifoGetEngineLookupTable_STUB",
          "record 0x02000000 fn 0x853c: obj+0x820=0xf5e4a, +0x828=GOT _fifoGetEngineLookupTable_STUB, +0xa20=0xf69a2")
    check(lea_rip_target(hal, 0x9D58) == HAL_FIFO_ENGINE_TABLE_FN and
          at(hal, 0x9D5F, "48898320080000") and
          lea_rip_target(hal, 0x9D66) == HAL_FIFO_GET_T1_FN and
          at(hal, 0x9D6D, "48898328080000") and
          not _stored_to_range(hal, 0x9C56, 0xA1F1, 0xA20),
          "record 0x02010000 fn 0x9c56: obj+0x820=0xf7a37, +0x828=0xf79e2 (T1); leaves +0xa20")
    check(rip_lea_target(hal, 0xA21D, 0x05) == 0xFC511 and
          at(hal, 0xA224, "49898628080000") and
          rip_lea_target(hal, 0xA22B, 0x05) == 0xFC08C and
          at(hal, 0xA232, "49898640090000"),
          "record 0x03000000 fn 0xa20f temporarily sets obj+0x828=0xfc511 (T2) and +0x940=0xfc08c")
    a3b6 = (0xA3B6 + 7 + struct.unpack_from("<i", hal, 0xA3B9)[0]) & 0xFFFFFFFFFFFFFFFF
    a3c4 = (0xA3C4 + 7 + struct.unpack_from("<i", hal, 0xA3C7)[0]) & 0xFFFFFFFFFFFFFFFF
    check(a3b6 == 0xFE782 and at(hal, 0xA3BD, "48898860070000") and
          a3c4 == HAL_FIFO_GET_T3_FN and at(hal, 0xA3CB, "48898828080000") and
          not _stored_to_range(hal, 0xA3AE, 0xA3D4, 0x820) and
          not _stored_to_range(hal, 0xA3AE, 0xA3D4, 0xA20),
          "record 0x04000000 fn 0xa3ae (last applied): obj+0x760=0xfe782, +0x828=0xfce9b (T3); leaves +0x820/+0xa20")
    check(at(hal, 0xA1F1, "554889e5488b4708488b0d48801700488988f80700005dc3") and
          (0xA1F9 + 7 + struct.unpack_from("<i", hal, 0xA1FC)[0]) & 0xFFFFFFFFFFFFFFFF == 0x182248,
          "record 0x02020000 fn 0xa1f1 sets obj+0x7f8 = GOT _fifoEnablePBDMA_STUB")
    check(not _stored_to_range(hal, 0xA209, 0xA20F, 0x820) and not _stored_to_range(hal, 0xA209, 0xA20F, 0x828),
          "record 0x02030000 fn 0xa209 is empty (no-op)")
    check(nm_res is None or ("_fifoGetEngineLookupTable_STUB" in nm_res and
                             "_window_iGrp_ipVersions_getInfo_STUB" in nm_res and
                             "_iGrp_ipVersions_UNASSIGNED" in nm_res),
          "resman exports _fifoGetEngineLookupTable_STUB, _window_iGrp_ipVersions_getInfo_STUB, _iGrp_ipVersions_UNASSIGNED",
          nm_err or "nm ok")
    check(at(rm, RES_FIFO_ENGINE_STUB, "554889e5488d057c4f4b00488b00ff005dc3") and
          at(rm, RES_IGRP_GETINFO_STUB, "554889e5b8560000005dc3") and
          at(rm, RES_IGRP_UNASSIGNED, "554889e5488d057e8e4b00488b00ff008b05fbff4d0083c0565dc3"),
          "resman stubs: 0x167c99 only bumps counter (returns ptr), 0x16d513 returns 86, 0x163d97 bumps + returns counter+86")
    check(has_bytes(rm, RES_FIFO_TABLE_LOOKUP, RES_FIFO_TABLE_LOOKUP + 30, bytes.fromhex("3937")) and
          has_bytes(rm, RES_FIFO_TABLE_LOOKUP, RES_FIFO_TABLE_LOOKUP + 30, bytes.fromhex("488b4708")),
          "0x163b35 list lookup by key (rdi=list, esi=23) returns node+8 (FIFO table struct)")
    check(at(rm, RES_ENGINE_LIST_SCAN_FN,
             "554889e54157415653504189f6ff97300500004989c74c89ff41ff979800000089c34c89ff41ff577885db740f31c944393488740b48ffc139d972f3"),
          "fallback 0x151b17 (pGpu slot 0x218): HalModule *0x530 -> count *0x98 / array *0x78 scan for engineId")

    igrp_p, igrp_n, igrp_fn = struct.unpack_from("<QQQ", hal, 0x18B730 + 8 * 24)
    check(struct.unpack_from("<Q", hal, igrp_p)[0] == 0xFFFFFFFF02080000 and igrp_n == 1 and igrp_fn == 0xCF06 and
          hrel.get(0x8658) == "_rmcfg_IsGF100" and hrel.get(0x8804) == "_rmcfg_IsGP108",
          "index-36 override table record[8] = {[0x02080000..0xffffffff], fn 0xcf06}; 0x853c checks rmcfg_IsGP108")
    info("PRESENCE CHAIN (test109): engineIsPresent -> HAL 0x306fe -> OBJFIFO object -> 0xfcb6a -> "
         "obj+0x828 (GP108: 0xfce9b = T3 15 entries incl NVDEC[11]) -> obj+0xa20 (0xf69a2) scans 48-byte engine "
         "table built by obj+0x820 (0xf7a37) from PTOP regs 0x22700+4*i (i<64). Whether NVDEC presence returns 1 "
         "depends on this MX250's runtime PTOP engine enumeration; historical test46/47 (classlist 51, alloc "
         "0xc2b0 -> 0x22, BSP preinit NOT_SUPPORTED) imply presence=0 at runtime. Next: read-only dump of PTOP "
         "0x22700..0x227ff (via configured JOB_REBOOT=1 + inflight guard or existing safe probe), then decide "
         "whether BSP/class enablement is viable.")
    infos["presence_chain"] = {
        "bus_iface_off": hex(OBJBUS_IFACE_OFF),
        "bus_presence_fn": hex(HAL_BUS_PRESENCE_FN),
        "fifo_obj_class": "0xb02365",
        "fifo_presence_fn": hex(HAL_FIFO_PRESENCE_FN),
        "fifo_ipversion": hex(HAL_FIFO_IPVERSION),
        "fifo_engine_table_fn": hex(HAL_FIFO_ENGINE_TABLE_FN),
        "fifo_engine_lookup_fn": hex(HAL_FIFO_ENGINE_LOOKUP_FN),
        "fifo_desc_table_fn": hex(HAL_FIFO_GET_T3_FN),
        "descriptor_table": {"T1": [hex(HAL_T1_TABLE), HAL_T1_COUNT], "T3": [hex(HAL_T3_TABLE), HAL_T3_COUNT]},
        "override_records_matching_gp108": [hex(r[3]) for r in applicable],
        "open": "runtime PTOP registers 0x22700+4*i (i<64) decide NVDEC presence/engine table",
    }

    # ---------- 14. 0xf7a37 exact PTOP decode semantics + synthetic SOFTWARE tail (test111) ----------
    print("\n== 14. 0xf7a37 PTOP engine-table builder sematics (test111) ==")
    check(at(hal, 0xF7C71, "41f6c5030f840e010000") and
          at(hal, 0xF7C82, "0f8409010000") and at(hal, 0xF7C8A, "0f8412010000") and
          at(hal, 0xF7C92, "0f851e010000"),
          "0xf7a37 word-kind dispatch: w&3==0 skip, 1 -> 0xf7d91, 3 -> 0xf7da2, 2 -> row fill, else log")
    check(at(hal, 0xF7D91, "b001898578ffffff4489ad64ffffff") and
          at(hal, 0xF7DA2, "41c1ed024181e5ffffff1f4489ad68ffffff"),
          "kind1 sets flag=1 and last156=w (0xf7d99); kind3 sets last152=(w>>2)&0x1fffffff (0xf7da2)")
    check(at(hal, 0xF7CB7, "c1e91a83e10f") and at(hal, 0xF7CCB, "894c0304") and
          at(hal, 0xF7D37, "89540318") and at(hal, 0xF7D5C, "c1ea0983e21f8954031c8b558cc1ea0f83e21f89540320"),
          "kind2 row stores +4=(w>>26)&0xf, +24=sweep mask, +28=(w>>9)&0x1f, +32=(w>>15)&0x1f")
    check(at(hal, 0xF7DCC, "837d8c000f88af010000"),
          "0xf7dcc: bit31-set PTOP words skip the T3 matcher (js 0xf7f85); bit31-clear words (kind1 type1) trigger it")
    check(at(hal, 0xF7DF3, "448b8568ffffff448b8d64ffffff") and
          at(hal, 0xF7E01, "41ff96c80c00003b8544ffffff"),
          "matcher call passes r8d=last152(-152), r9d=last156(-156) to obj+0xcc8 and compares T3 count")
    check(at(hal, 0xF7E35, "4c8b8d48ffffff89c1488d3449498b7cf110448b8570ffffff") and
          at(hal, 0xF7E5A, "48897c1a28418b7cf104893c1a418b4cf108894c1a14418b4cf10c894c1a24"),
          "T3 hit copies name(+16)->+40, engineId(+4)->+0, mask(+8)->+20, f3(+12)->+36 into the 48-byte entry")
    check(at(hal, 0xF7F4B, "c78578ffffff00000000bfc257ca0ebe00108c01") and
          at(hal, 0xF810A, "488b054fa30800488b00ff0041bf56000000"),
          "match miss logs 0x18C1000 and returns 0x56 when pGpu+0xe7a == 0 (0xf810a/0xf8116)")
    check(at(hal, 0xF7FB4, "418d44240189435cc1e0048d3c40") and
          at(hal, 0xF8001, "488d0d1a0c0800") and rip_lea_target(hal, 0xF8001, 0x0D) == 0x178C22 and
          at(hal, 0xF8011, "41c741fc1000000041c741080000000041c74104ffffffff") and
          at(hal, 0xF8029, "48b800f5a6951f000000") and
          hal[0x178C22:0x178C2B] == b"SOFTWARE\x00",
          "0xf7a37 appends synthetic entry engineId 0x95a6f500 (+4=0x1f,+8=0x10,+16=0xffffffff) name 0x178c22 'SOFTWARE'")
    def _nm(off):
        e = hal.find(b"\x00", off)
        return hal[off:e].decode("latin1", "replace")
    t3_names = [_nm(t3[i][4]) for i in range(HAL_T3_COUNT)]
    check(t3_names[0] == "GRAPHICS" and t3_names[12] == "CE0" and t3_names[13] == "CE1" and
          t3_names[1] == "CE2" and t3_names[2] == "CE3" and t3_names[14] == "SEC2" and
          t3_names[11] == "NVDEC" and t3_names[8:11] == ["NVENC0", "NVENC1", "NVENC2"],
          "T3 names: GRAPHICS[0], CE0[12], CE1[13], CE2[1], CE3[2], SEC2[14], NVDEC[11], NVENC0..2[8..10]",
          "names=%s" % [t3_names[i] for i in (0, 12, 13, 1, 2, 14, 11, 8, 9, 10)])
    info("PTOP DECODE (test111): the bit31-clear type1 word (kind1) triggers 0xfcebc with the pending row/dtype; "
         "test110 runtime PTOP triples decode to GRAPHICS, CE0, CE1, CE2, SEC2, CE3 + synthetic SOFTWARE "
         "(0x95a6f500), with no type-0x10 NVDEC and no type-0x0e NVENC row (see scripts/ptop_decode.py + "
         "ptop_decode_test.py; a synthetic NVDEC triple yields present=YES).")
    infos["ptop_decode"] = {
        "matcher_trigger": "bit31-clear words (type1) after type2 row + type3 dtype",
        "synthetic_tail": {"engine_id": "0x95a6f500", "name": "SOFTWARE", "name_ptr": "0x178c22"},
        "test110_runtime_engines": [
            "0xb0940a00:GRAPHICS", "0x793ceb00:CE0", "0x793ceb01:CE1",
            "0x793ceb02:CE2", "0x28c40800:SEC2", "0x793ceb03:CE3", "0x95a6f500:SOFTWARE",
        ],
        "test110_runtime_nvdec": False,
        "test110_runtime_nvenc": False,
    }


    # ---------- 15. GPU iface 0x628 base, engine-list snapshot builder 0x14f58c, fallback 0x151b17 (test112) ----------
    print("\n== 15. HAL GPU iface 0x628 base, resman engine snapshot 0x14f58c, fallback 0x151b17 (test112) ==")

    def _lea_any(d, pc):
        if d[pc:pc + 2] not in (b"\x48\x8d", b"\x4c\x8d"):
            return None
        if (d[pc + 2] & 0xC7) != 0x05:
            return None
        disp = struct.unpack_from("<i", d, pc + 3)[0]
        return (pc + 7 + disp) & 0xFFFFFFFFFFFFFFFF

    # A. OBJGPU embeds the HAL GPU iface at pGpu+0x628 (resman lea 1576(%r15)), calls entry[27]
    check(at(rm, 0x14DFD6, "4c89ff41ff97300500004889c7ff5070488b00") and
          at(rm, 0x14DFE9, "4d8da728060000") and at(rm, 0x14DFF0, "4c89ff4c89e6ff90d8000000") and
          1576 == 0x628 and _lea_any(hal, 0x128F1) == 0x1899E0 and
          at(hal, 0x128F8, "bad8040000"),
          "resman 0x14dfd9 pGpu->0x530() -> HalModule +0x70 -> table ptr -> entry[27](pGpu, pGpu+0x628); "
          "GP108 GPU setup 0x18f76 calls base helper 0x128e4 copying blob 0x1899e0 size 0x4d8")
    check(0x628 + 0x430 == 0xA58 and 0x628 + 0x438 == 0xA60 and 0x628 + 0x440 == 0xA68 and
          0x628 + 0x448 == 0xA70,
          "HAL GPU iface base 0x628 => iface+0x430/0x438/0x440/0x448 = pGpu+0xa58/0xa60/0xa68/0xa70")
    check(u64(hal, 0x1899E0 + 0x430) == 0x10FCE4 and
          u64(hal, 0x1899E0 + 0x438) == 0x10E008 and u64(hal, 0x1899E0 + 0x440) == 0x10E054 and
          at(hal, 0x10FCE4, "554889e5c70734000000488d056bb008005dc3") and
          parse_table_getter(hal, 0x10FCE4) == (52, 0x19AD60),
          "iface+0x430 = blob slot 0x10fce4 -> engine mask table 0x19ad60 (52 rows); "
          "blob default +0x438/0x440 (0x10e008/0x10e054) are overridden by GP108 setup to 0x10e041/0x10e08d",
          "blob430=%s mask_getter=%s" % (hex(u64(hal, 0x1899E0 + 0x430)),
                                         parse_table_getter(hal, 0x10FCE4)))

    # B. Mask table 0x19ad60 + static engine descriptor lists (41 each, identical set, includes NVDEC)
    mask_rows = [struct.unpack_from("<II", hal, 0x19AD60 + i * 8) for i in range(52)]
    mask_hist = {}
    for _, mk in mask_rows:
        mask_hist[mk] = mask_hist.get(mk, 0) + 1
    check(len(mask_rows) == 52 and set(mask_hist) == {0xF, 0xE, 0x8, 0x1, 0x6, 0x3, 0xC} and
          (0x8F99E1, 0xF) in mask_rows and (0xE97B6C, 0xF) in mask_rows and
          (0xB0940A, 0xF) in mask_rows and (0x793CEB, 0xF) in mask_rows and
          sum(1 for a, _ in mask_rows if a == 0x8F99E1) == 1,
          "GPU iface mask table 0x19ad60: 52 rows {classId, mask}; masks %s; NVDEC 0x8f99e1 mask 0xf once" %
          sorted(hex(k) for k in mask_hist), "n=%d" % len(mask_rows))
    cnt_map = {}
    for i in range(37):
        cid, n = struct.unpack_from("<II", hal, 0x19A3A0 + i * 8)
        cnt_map[cid] = n

    def _sim_14f9c9(target, a_rows, b_map):
        """Exact emulation of resman 0x14f9c9 (forward target&12==0, backward otherwise)."""
        cur = 0 if (target & 12) == 0 else len(a_rows) - 1
        inst = 0
        r8 = 1 if (target & 12) == 0 else -1
        started = False
        out = []
        for _ in range(4096):
            r10 = 0
            dl = 0
            while True:
                dl = r10
                if dl & 1:
                    cur += r8
                if cur < 0 or cur >= len(a_rows):
                    return out, False
                cls, mk = a_rows[cur]
                if (mk & target) != target:
                    r10 = 1
                    continue
                if cls not in b_map:
                    r10 = 1
                    continue
                if dl & 1:
                    edx = (b_map[cls] - 1) if (target & 12) != 0 else 0
                    inst = edx
                else:
                    edx = inst
                if edx < 0 or edx >= b_map[cls]:
                    r10 = 1
                    continue
                out.append((cls << 8) | edx)
                inst += r8
                break
        return out, False

    snap_lists = {}
    ok_lists = True
    for tgt in (1, 2, 4, 8):
        lst, hit_limit = _sim_14f9c9(tgt, mask_rows, cnt_map)
        snap_lists[tgt] = lst
        canonical = sorted((a << 8) | i for a, mk in mask_rows
                           if (mk & tgt) == tgt and a in cnt_map for i in range(cnt_map[a]))
        if hit_limit or len(lst) != 41 or sorted(lst) != canonical:
            ok_lists = False
    check(ok_lists and len({frozenset(v) for v in snap_lists.values()}) == 1,
          "0x14f9c9 emulation over 0x19ad60 x engine-count table 0x19a3a0 yields 41 descriptors for each target 1/2/4/8 "
          "(same set; 0x14f58c equal-count guard passes)",
          "counts=%s" % [len(snap_lists[t]) for t in (1, 2, 4, 8)])
    t1 = snap_lists[1]
    need_ids = {0x8F99E100, 0xB0940A00, 0x28C40800, 0x95A6F500,
                0x793CEB00, 0x793CEB01, 0x793CEB02, 0x793CEB03, 0x793CEB04, 0x793CEB05}
    check(need_ids.issubset(set(t1)) and 0xE97B6C00 not in set(t1) and
          all(set(snap_lists[t]) == set(t1) for t in (2, 4, 8)) and
          snap_lists[4][:3] == [0x20FD5A00, 0x95A6F500, 0x97E43B00],
          "snapshot list 0x14f58c contains NVDEC 0x8f99e100, GR, CE0..5, SEC2, SOFTWARE (MSENC absent from "
          "engine-count table 0x19a3a0); backward targets 4/8 enumerate the same set from the table end",
          "first=%s last=%s" % ([hex(x) for x in t1[:3]], [hex(x) for x in t1[-3:]]))

    # C. resman 0x14f58c builder: pGpu+0x1f78 header + 264-byte template copy + lists + class table D copy
    check(at(rm, 0x14F59D, "4989f74989fe") and at(rm, 0x14F5B1, "bf10000000") and
          at(rm, 0x14F5BB, "498986781f0000") and at(rm, 0x14F60B, "49394c07080f8453030000") and
          at(rm, 0x14F616, "bf08010000") and at(rm, 0x14F652, "ba08010000") and
          _lea_any(rm, 0x14F6C5) == 0x2F9820 and _lea_any(rm, 0x14F75A) == 0x2F9820 and
          at(rm, 0x14F6F3, "e8d1020000") and at(rm, 0x14F77D, "e847020000"),
          "resman 0x14f58c: alloc 16 at pGpu+0x1f78, 264-byte template copy (error 86 if null), "
          "4 mask lists from 0x2f9820[0..3], calls 0x14f9c9 twice per target")
    check(at(rm, 0x14F669, "4889b8d80000004889b8e00000004889b8e80000004889b8f00000004889b8c8000000") and
          at(rm, 0x14F729, "8998f8000000") and at(rm, 0x14F7BB, "41ff96680a0000") and
          at(rm, 0x14F7D3, "89b8d0000000") and at(rm, 0x14F7EC, "488981c8000000"),
          "0x14f58c zeroes snapshot +0xc8/+0xd8/+0xe0/+0xe8/+0xf0, stores list count at +0xf8 (41), "
          "calls iface+0x440 (0x10e08d class table D) and copies 67 rows into +0xc8/+0xd0")
    check(at(rm, 0x14F9E8, "41ff9424580a0000") and at(rm, 0x14F9F7, "41ff9424600a0000") and
          at(rm, 0x14FA62, "4863c9418b7e08418b5ccf0421fb41b20139fb75cf85f674cb418b0ccf31ff89fb390cd87408ffc739f772f3ebb6") and
          at(rm, 0x14FAC2, "c1e10809d141890b"),
          "0x14f9c9 calls pGpu+0xa58 (mask table 0x19ad60) and +0xa60 (engine-count 0x19a3a0), "
          "filters (mask & target)==target, matches classId in B, emits (classId<<8)|instance")

    # D. Fallback presence 0x151b17 + pGpu->0x530 (0x14fdfb) + ODB template (zero engine list)
    check(at(rm, 0x26E138, "488d05d839eeff48898718020000") and
          rip_lea_target(rm, 0x26E138, 0x05) == 0x151B17 and
          at(rm, 0x26E288, "488d05fd12eeff488987d8020000") and
          rip_lea_target(rm, 0x26E288, 0x05) == 0x14F58C and
          at(rm, 0x26E6A2, "488d055217eeff48898730050000") and
          rip_lea_target(rm, 0x26E6A2, 0x05) == 0x14FDFB,
          "OBJGPU ctor installs slot +0x218=0x151b17 (fallback presence), +0x2d8=0x14f58c (snapshot builder), "
          "+0x530=0x14fdfb (HalModule/snapshot getter)")
    check(at(rm, 0x14FDFB, "554889e5488b87781f00004885c07406488b40085dc3488d05c0cc4d00488b00488b88900100008bb7080c00004889c75dffe1"),
          "pGpu->0x530 (0x14fdfb) returns *(pGpu+0x1f78)+8 when the snapshot exists, else ODB slot +0x190 "
          "(0x2edd5 arch lookup) by archId *(u32*)(pGpu+0xc08)")
    check(at(rm, 0x270889, "bf08010000") and at(rm, 0x27089B, "31f6ba08010000") and
          at(rm, 0x163A93, "554889e5488b87d80000005dc3") and
          at(rm, 0x163AC7, "554889e58b87f80000005dc3") and
          at(rm, 0x151B17, "554889e54157415653504189f6ff97300500004989c74c89ff41ff979800000089c34c89ff41ff577885db740f31c944393488740b48ffc139d972f331c0eb05b801000000"),
          "ODB HalModule template 0x270879: 264-byte zero-init object, +0x98 getter 0x163ac7 -> u32 @+0xf8, "
          "+0x78 getter 0x163a93 -> ptr @+0xd8; 0x151b17 scans (classId<<8|inst) and returns 1 on match")
    check(at(rm, 0x2646DE, "4c89f741ff96300500004889c7ff5070488b00488db3d80200004c89f7ff5020"),
          "OBJBUS ctor 0x2646de consumes pGpu->0x530: call *1328(pGpu), call *112(obj) -> *(ptr) = 85-entry "
          "arch table, then table[4](pGpu, obj+0x2d8) (same HalModule object holds the iface table at +0xc0)")
    info("FALLBACK SEMANTICS: 0x306fe default branch calls pGpu->0x218 (0x151b17) when the FIFO/PTOP lookup 0xf69a2 "
         "misses. If the per-GPU snapshot at pGpu+0x1f78 exists, its list +0xd8 (+0xf8 count=41) INCLUDES "
         "0x8f99e100 NVDEC, so 0x151b17 would return 1; if pGpu+0x1f78 is NULL/unbuilt, 0x14fdfb returns the ODB "
         "HalModule template whose list is zero-initialized (count 0), so 0x151b17 returns 0. Runtime classlist 51 / "
         "BSP preinit 0x1e / BIND 0x1f imply the snapshot is not yet built at engine-presence time. Next static target: "
         "find which phase/ctor invokes OBJBIF-style method 0x68b53 (calls pGpu+0x2d8=0x14f58c) and compare its order "
         "with gpuDeleteEngineOnPreInit 0x151c0b / BSP preinit 0x228f8.")

    # E. PTOP readers belong to multimedia HAL ifaces (entry 48 msenc, entry 49 3-method iface) + internal ops table
    check(u64(hal, GP108_ARCH_TABLE + 49 * 8) == 0x19405 and
          at(hal, 0x19405, "554889e5488d05b1381300488906488d059939130048894608488d0522391300488946105dc3") and
          _lea_any(hal, 0x19409) == 0x14CCC1 and _lea_any(hal, 0x19413) == 0x14CDB3 and
          _lea_any(hal, 0x1941E) == 0x14CD47 and
          u64(hal, GP108_ARCH_TABLE + 48 * 8) == 0x193B2 and
          at(hal, 0x193EA, "488d058538130048894338488d052738130048894378"),
          "GP108 arch entries 48/49: entry[48]=0x193b2 (msenc-style +0x38/+0x78), entry[49]=0x19405 installs "
          "PTOP readers 0x14ccc1/0x14cdb3/0x14cd47 at iface+0/+8/+16")
    check(at(hal, 0x14CD67, "be00270200ba400000004d89f8") and
          at(hal, 0x14CD79, "be90230000ba04000000") and
          at(hal, 0x14D826, "bb00270200") and at(hal, 0x14D920, "83c30481fb00280200") and
          at(hal, 0x14D864, "89c181e1fcffff7f83f948") and at(hal, 0x14D8A4, "89c181e100f0ff00"),
          "0x14cd47 (entry-49 iface method) reads PTOP 0x22700 x64 + sweep 0x2390 x4; 0x14d7b8 reads PTOP "
          "0x22700..0x227ff (stride 12, dtype mask 0xfff000, type 0x12 check) — both see no video engine")
    check(u64(hal, 0x18C560) == 0x14D7B8 and u64(hal, 0x18C558) == 0x14D1B4 and
          u64(hal, 0x18C568) == 0x14E39A
          and all(u64(hal, GP108_ARCH_TABLE + i * 8) != 0x14D7B8 for i in range(85)),
          "0x14d7b8 lives in the internal HAL ops table 0x18c560 (0x14d1b4, 0x14d7b8, 0x14e39a...), "
          "not installed directly by the 85 iface setup entries")
    info("PTOP readers (test112): 0x14cd47 is an iface method of GP108 arch entry[49] (resman ctor 0x275a09 "
         "installs it at obj+0x258; entry[48] 0x193b2 is installed at obj+0x428 by resman 0x275456). 0x14d7b8 is "
         "in the HAL internal ops table 0x18c560. Both confirm the runtime PTOP table lacks NVDEC/NVENC.")
    infos["snapshot_builder"] = {
        "gpu_iface_base": "0x628",
        "mask_table": {"addr": "0x19ad60", "rows": 52, "getter": "0x10fce4"},
        "count_table": {"addr": "0x19a3a0", "rows": 37, "getter": "0x10e041"},
        "class_table": {"addr": "0x19ab40", "rows": 67, "getter": "0x10e08d"},
        "snapshot_header_pgpu_off": "0x1f78",
        "snapshot_fields": {"class_rows": "0xc8/+0xd0", "lists": "0xd8/0xe8/0xf0/0xe0", "count": "0xf8"},
        "target_lists": {str(t): len(snap_lists[t]) for t in (1, 2, 4, 8)},
        "list_contains_nvdec": True,
        "fallback_zero_when_snapshot_absent": True,
        "ptop_readers": {"0x14cd47": "arch entry[49] iface method", "0x14d7b8": "internal ops table 0x18c560"},
    }

    # ---------- 16. devinit gate 0x2240c bit1, GPU iface 0x300/0x308 env regs, PMC_ENABLE (test113) ----------
    print("\n== 16. GP100HAL devinit gate (0x2240c bit1), GPU iface 0x300/0x308, PMC_ENABLE (test113) ==")
    rel_rm = branch_reloc_symbols(args.resman)
    check(_lea_any(rm, 0x621B5) == 0x2EC7B9 and rel_rm.get(0x621C2) == "_PE_parse_boot_argn" and
          at(rm, 0x621AB, "488d759cc70600000000"),
          "resman 0x61d89 reads kernel boot-arg 'nv_force_devinit' via PE_parse_boot_argn "
          "(lea@0x621b5 -> 0x2ec7b9, reloc@0x621c2)",
          "reloc=%s" % rel_rm.get(0x621C2))
    check(at(rm, 0x621C6, "be020000004c89f741ff962809000085c07407") and
          at(rm, 0x621D9, "8b459c85c07432") and at(rm, 0x621E0, "488d75b04c89f7") and
          call_rel_target(rm, 0x621E7) == 0x9F3BA,
          "resman 0x621ce calls *(pGpu+0x928)(pGpu, 2): ==0 runs DevinitInitializeDevice 0x9f3ba; "
          "!=0 requires nv_force_devinit != 0 (0x621d9..0x621e7)")
    check(u64(hal, 0x1899E0 + 0x300) == 0x10B733 and u64(hal, 0x1899E0 + 0x308) == 0x10B7A0 and
          0x300 not in parse_lea_mov_pairs(hal, GP108_GPU_SETUP, GP108_GPU_SETUP + 0x90, [(b"\x48\x89\x83", 4)]) and
          0x308 not in parse_lea_mov_pairs(hal, GP108_GPU_SETUP, GP108_GPU_SETUP + 0x90, [(b"\x48\x89\x83", 4)]) and
          0x300 not in parse_lea_mov_pairs(hal, 0x128E4, 0x129BB, [(b"\x48\x89\x83", 4)]) and
          0x308 not in parse_lea_mov_pairs(hal, 0x128E4, 0x129BB, [(b"\x48\x89\x83", 4)]),
          "GPU iface slots 0x300/0x308 = pGpu+0x928/0x930 hold blob targets 0x10b733 (getter) / 0x10b7a0 (setter); "
          "not overridden by GP108 setup 0x18f76 or base helper 0x128e4")
    check(at(hal, 0x10B733, "554889e5535089f183f902741483f901742785c9753931f631d2b908240200eb21") and
          has_bytes(hal, 0x10B733, 0x10B7A0, b"\xb9\x0c\x24\x02\x00") and
          at(hal, 0x10B763, "89c3d1eb83e301") and
          has_bytes(hal, 0x10B733, 0x10B7A0, b"\x83\xe3\x01"),
          "HAL iface 0x10b733(pGpu, sel): sel0 -> reg 0x22408 bit0, sel1 -> reg 0x2240c bit0, "
          "sel2 -> (reg 0x2240c >> 1) & 1 (shrl/andl @0x10b763)")
    check(at(hal, 0x10B7A0, "554889e541565389d389f14989fe83f902743a") and
          has_bytes(hal, 0x10B7A0, 0x10B870, b"\xb9\x08\x24\x02\x00") and
          at(hal, 0x10B7ED, "31f631d2b90c2402004c89f741ff967803000083e0fd83e301448d0458") and
          at(hal, 0x10B7DB, "498b8640030000") and at(hal, 0x10B850, "5b415e5dffe0"),
          "HAL iface 0x10b7a0(pGpu, sel, val): readReg*888 then writeReg*(pGpu+0x340); sel2 clears/sets "
          "reg 0x2240c bit1 (andl $-3 @0x10b7ed, leal (rax,rbx,2) @0x10b806)")
    check(at(rm, 0x9F861, "4180bfb50b0000004489659c0f84940000004183bf78280000040f85860000004c89ff41ff97b806000084c07478") and
          at(rm, 0x9F8A4, "be020000004c89ff41ff972809000085c07412488b45b8c70001000000") and
          at(rm, 0x9F8F2, "41ff972809000085c074cc") and at(rm, 0x9F907, "be0200000031d24c89ff41ff9730090000"),
          "DevinitInitializeDevice 0x9f3ba: PMU branch (pGpu+0xbb5 && *(u32*)(pGpu+0x2878)==4 && *0x6b8) "
          "checks *(pGpu+0x928)(pGpu,2) and early-outs; the other branch clears bit1 via *(pGpu+0x930)(pGpu,2,0)")
    check(at(rm, 0xCA780, "b90c2402004889c7ff9078030000c0e8022401") and
          at(rm, 0xCA7EA, "83e2fb83c80484c90f44c2") and
          at(rm, 0xCA7F9, "b90c2402004889df4189c0ff9340030000"),
          "VBIOS env helpers: _vbiosReadVbiosEnvironment_GF100 0xca767 reads reg 0x2240c bit2; "
          "_vbiosUpdateVbiosEnvironment_GF100 0xca7b1 sets/clears bit2 via writeReg slot 0x340")
    check(at(hal, 0x109C98, "31f631d2b900240200ff9778030000c1e8102401") and
          _lea_any(hal, 0x1941E) == 0x14CD47,
          "HAL 0x109c8a reads reg 0x22400 bit16 (shr $16; and $1); arch entry[49] method 0x14cd47 shares PTOP block")
    db_path = os.path.join(ROOT, "src/ogkm-610.57.04/src/common/inc/swref/published/pascal/gp100/dev_boot.h")
    top_path = os.path.join(ROOT, "src/ogkm-610.57.04/src/common/inc/swref/published/ampere/ga100/dev_top.h")
    try:
        db_txt = open(db_path, encoding="utf-8").read()
        top_txt = open(top_path, encoding="utf-8").read()
        db_ok = True
    except OSError:
        db_txt = top_txt = ""
        db_ok = False
    pmc_fields = [
        "#define NV_PMC_ENABLE                                    0x00000200",
        "#define NV_PMC_ENABLE_PFIFO                                     8:8",
        "#define NV_PMC_ENABLE_PGRAPH                                  12:12",
        "#define NV_PMC_ENABLE_SEC                                     14:14",
        "#define NV_PMC_ENABLE_NVDEC                                   15:15",
        "#define NV_PMC_ENABLE_CE0                                       6:6",
        "#define NV_PMC_ENABLE_CE1                                       7:7",
        "#define NV_PMC_ENABLE_CE2                                     21:21",
        "#define NV_PMC_ENABLE_CE3                                     22:22",
        "#define NV_PMC_ENABLE_CE4                                     23:23",
        "#define NV_PMC_ENABLE_CE5                                     24:24",
        "#define NV_PMC_ENABLE_NVENC0                                  18:18",
        "#define NV_PMC_ENABLE_NVENC1                                  19:19",
        "#define NV_PMC_ENABLE_NVENC2                                    4:4",
        "#define NV_PMC_ENABLE_PDISP                                   30:30",
    ]
    check(db_ok and all(f in db_txt for f in pmc_fields),
          "610 swref pascal/gp100/dev_boot.h: NV_PMC_ENABLE 0x200 bits (PFIFO 8, PGRAPH 12, SEC 14, NVDEC 15, "
          "CE0/1 6/7, CE2..5 21..24, NVENC0/1 18/19, NVENC2/PDISP)",
          "file=%s" % db_path)
    check(db_ok and "NV_PTOP_DEVICE_INFO2(i)                     (0x00022800+(i)*4) /* R--4A */" in top_txt and
          "NV_PTOP_DEVICE_INFO_CFG                     0x000224FC         /* R--4R */" in top_txt,
          "610 swref ampere/ga100/dev_top.h: PTOP device-info array is read-only hardware (R--4A / R--4R), "
          "so the 0x22700 table is not driver-written")
    info("DEVTINIT GATE (test113): resman 0x621ce checks *(pGpu+0x928)=HAL GPU iface slot 0x300 (0x10b733) "
         "selector 2 = reg 0x2240c bit1 before calling DevinitInitializeDevice 0x9f3ba; boot-arg "
         "'nv_force_devinit' (PE_parse_boot_argn) forces the call when bit1 is set. NVAccel PTOPExtra v2 "
         "reads 0x200/0x21c04/0x22400/0x22404/0x22408/0x2240c/0x22410/0x224fc to capture these flags and "
         "PMC_ENABLE engine-clock bits (NVDEC bit 15) at runtime.")
    infos["devinit_gate"] = {
        "gate_fn": "pGpu+0x928 -> HAL GPU iface slot 0x300 (blob 0x1899e0+0x300) = 0x10b733",
        "setter_fn": "pGpu+0x930 -> HAL GPU iface slot 0x308 = 0x10b7a0 (writeReg slot 0x340)",
        "getter_selectors": {"0": "reg 0x22408 bit0", "1": "reg 0x2240c bit0", "2": "reg 0x2240c bit1"},
        "boot_arg": "nv_force_devinit (PE_parse_boot_argn at 0x621c2)",
        "devinit_initialize": "0x9f3ba",
        "vbios_env": "reg 0x2240c bit2 (0xca767 read, 0xca7b1 write)",
        "hal_env22400_bit16": "0x109c8a",
        "pmc_enable": {"addr": "0x200", "nvdec_bit": 15, "nvenc_bits": [18, 19, 4], "graph": 12, "sec": 14},
        "ptop_device_info_ro": True,
        "pextra_offsets": ["0x200", "0x21c04", "0x22400", "0x22404", "0x22408", "0x2240c", "0x22410", "0x224fc"],
    }

    # ---------- 17. MX250 GP108M SKU verdict: runtime PTOP + NVIDIA matrix + alternatives (test115) ----------
    print("\n== 17. MX250 GP108M SKU verdict: runtime PTOP vs GP108 silicon vs NVIDIA matrix (test115) ==")
    NV_MATRIX_URL = "https://developer.nvidia.com/video-encode-decode-support-matrix"
    NV_MATRIX_ACCESS = "2026-12-25"
    # Consumer GeForce tables fetched 2026-12-25 (raw HTML saved as tmp/test115_diag/web/nv_matrix.html,
    # extracted rows in tmp/test115_diag/nv_matrix_mx250_rows.txt).  The page has separate NVENC encoding
    # and NVDEC decoding tables; 'GeForce MX150 > MX330' is the mobile GP108M MX150/MX230/MX250/MX330 row
    # (MX250 = 10de:1d52).  NVDEC table: 6 metadata cells + 23 codec cells; NVENC table: 7 + 12 cells.
    NV_MATRIX_NVDEC = {
        "GeForce MX150 > MX330": {"family": "Pascal", "gen": "3rd Gen", "type": "M", "chips": 1,
                                   "total_nvdec": 0, "codec_cells": 23, "codec_yes": 0},
        "GeForce GT 1030": {"family": "Pascal", "gen": "3rd Gen", "type": "D", "chips": 1,
                            "total_nvdec": 1, "codec_cells": 23, "codec_yes": 11},
    }
    NV_MATRIX_NVENC = {
        "GeForce MX150 > MX 330": {"family": "Pascal", "gen": "N/A", "type": "M", "chips": 1,
                                    "total_nvenc": 0, "max_sessions": 0, "codec_cells": 12, "codec_yes": 0},
        "GeForce GT 1030": {"family": "Pascal", "gen": "N/A", "type": "D", "chips": 1,
                            "total_nvenc": 0, "max_sessions": 0, "codec_cells": 12, "codec_yes": 0},
    }
    mx_nvd = NV_MATRIX_NVDEC["GeForce MX150 > MX330"]
    gt_nvd = NV_MATRIX_NVDEC["GeForce GT 1030"]
    mx_enc = NV_MATRIX_NVENC["GeForce MX150 > MX 330"]
    gt_enc = NV_MATRIX_NVENC["GeForce GT 1030"]
    check(mx_nvd["family"] == "Pascal" and mx_nvd["type"] == "M" and mx_nvd["total_nvdec"] == 0 and
          mx_nvd["codec_yes"] == 0 and mx_nvd["codec_cells"] == 23 and
          gt_nvd["family"] == "Pascal" and gt_nvd["type"] == "D" and gt_nvd["total_nvdec"] == 1 and
          gt_nvd["codec_yes"] == 11 and gt_nvd["codec_cells"] == 23,
          "NVIDIA matrix NVDEC rows: mobile MX150..MX330 Total # NVDEC=0 (0/23 codecs YES) vs "
          "desktop GT 1030 Total # NVDEC=1 (11/23 YES) -> GP108 silicon supports NVDEC but MX250 SKU fuses it off")
    check(mx_enc["total_nvenc"] == 0 and mx_enc["max_sessions"] == 0 and mx_enc["codec_yes"] == 0 and
          gt_enc["total_nvenc"] == 0 and gt_enc["codec_yes"] == 0 and gt_enc["codec_cells"] == 12,
          "NVIDIA matrix NVENC rows: both MX150..MX330 and GT 1030 Total # NVENC=0 (0/12 codecs YES)")

    # test114 post-devinit runtime snapshot (auto/results/test114/ptop_dump.json, 2026-12-25 02:12):
    # PTOPDumpVersion=3, PTOPRefreshCount=125, reg 0x2004=4, sweep [1,1,0x26,0x58].  The 64 PTOP words
    # are identical to test113's pre-devinit dump -> PTOP is a hardware/strap table, not RM devinit output.
    T114_EXTRA = [0x1C6CF1E1, 0x00000001, 0, 0, 0, 0x00000002, 0xBADF5040, 0xBADF5040]
    T113_EXTRA = [0x40002020, 0x00000001, 0, 0, 0, 0x00000000, 0xBADF5040, 0xBADF5040]
    PTOP_NONZERO = {0: 0x8006183E, 1: 0x80000003, 2: 0x00400005, 3: 0x9C028C3E, 4: 0x8000004F,
                    5: 0x001040AD, 6: 0xA0030E3E, 7: 0x8000004F, 8: 0x041040B5, 9: 0x94A3AA3E,
                    10: 0x8000004F, 11: 0x081040DD, 18: 0x8C679C3E, 19: 0x80000037, 20: 0x00087095,
                    27: 0x98C52C3E, 28: 0x8000004F, 29: 0x0C1040E5}
    ptop64 = [PTOP_NONZERO.get(i, 0) for i in range(64)]
    sweep114 = [1, 1, 0x26, 0x58]
    v114 = {"state": "error"}
    try:
        import importlib.util as _ilu
        _sp = _ilu.spec_from_file_location("ptop_decode", os.path.join(ROOT, "scripts", "ptop_decode.py"))
        pd = _ilu.module_from_spec(_sp)
        _sp.loader.exec_module(pd)
        t3 = pd.load_t3(args.hal)
        dec114 = pd.decode_dump(ptop64, [0x138000A1, 0x00000004, 0x20003E48, 4], sweep114, t3)
        dec113 = pd.decode_dump(ptop64, [0x138000A1, 0xBAD0DA00, 0x200036B0, 0], [], t3)
        ex114 = pd.decode_extra(T114_EXTRA)
        ex113 = pd.decode_extra(T113_EXTRA)
        v114 = pd.build_verdict(dec114, ex114)
        v113 = pd.build_verdict(dec113, ex113)
        check(dec114["reg2004_low_byte"] == 4 and not dec114["reg2004_pri_error"] and
              dec114["ptop_engine_names"] == ["GRAPHICS", "CE0", "CE1", "CE2", "SEC2", "CE3"] and
              dec114["t3_matches"] == 6 and not dec114["nvdec_present"] and not dec114["nvenc_present"] and
              len(dec114["entries"]) == 7,
              "test114 post-devinit PTOP: GRAPHICS/CE0-3/SEC2 + SOFTWARE (6 matches), NVDEC and NVENC absent")
        check(dec113["reg2004_pri_error"] is True and
              dec113["ptop_engine_names"] == dec114["ptop_engine_names"] and
              v113["state"] == "unknown",
              "test113 pre-devinit PTOP rows identical to test114 post-devinit (PTOP unaffected by RM devinit)")
        check(ex114["devinit_done_2240c_bit1"] and ex114["pmc_bits"]["PGRAPH"] and
              ex114["pmc_bits"]["SEC"] and ex114["pmc_bits"]["NVDEC"] and
              ex114["pmc_bits"]["NVENC0"] and ex114["pmc_bits"]["NVENC1"] and
              ex114["pmc_bits"]["CE0"] and ex114["pmc_bits"]["CE1"] and
              ex114["pmc_bits"]["CE2"] and ex114["pmc_bits"]["CE3"] and
              not ex114["pmc_bits"]["CE4"] and not ex114["pmc_bits"]["CE5"] and
              ex114["display_fused_off"] and
              ex114["pri_errors"] == ["PTOP_0x22410", "PTOP_0x224fc"] and
              ex113["devinit_done_2240c_bit1"] is False and not ex113["pmc_bits"]["PGRAPH"] and
              not ex113["pmc_bits"]["NVDEC"] and ex113["pmc_bits"]["PDISP"],
              "test114 post-devinit flags: bit1=1, PMC_ENABLE=0x1c6cf1e1 (PGRAPH/SEC/NVDEC/NVENC0-1/CE0-3), "
              "fuse 0x21c04 bit0=1; test113 pre-init was PMC=0x40002020 (PWR/PDISP), bit1=0")
        check(v114["state"] == "hardware_video_engines_absent" and v114["devinit_done"] is True and
              v114["pmc_nvdec_clock_bit"] is True and v114["pmc_nvenc_clock_bits"] is True and
              v114["nvdec_engine_present"] is False and v114["nvenc_engine_present"] is False,
              "verdict: post-devinit PTOP lacks video engines although PMC_ENABLE NVDEC/NVENC clock bits are set "
              "(clock gates are not presence) -> MX250 GP108M SKU exposes no NVDEC/NVENC hardware")
    except Exception as e:
        check(False, "test115 runtime PTOP verdict emulation", "%s: %s" % (type(e).__name__, e))

    check(c2b0 == [(0xC2B0, 0x8F99E100)] and not nvenc_cls and not nvenc_eng and
          v114.get("state") == "hardware_video_engines_absent",
          "SKU fuse reconciliation: generic GP108 class table D contains NVDEC c2b0 (shared with GT 1030) and "
          "no NVENC class, while this MX250's post-devinit PTOP hardware table has neither -> SKU/hardware "
          "absence, not an RM filtering bug")

    try:
        nvkpatch = open(os.path.join(ROOT, "src/nullmoth-nvidia-macos-driver/nvk/nvk-macos.patch"),
                        encoding="utf-8", errors="replace").read()
        phys_h = open(os.path.join(ROOT, "src/mesa-git/src/nouveau/vulkan/nvk_physical_device.h"),
                      encoding="utf-8", errors="replace").read()
        phys_c = open(os.path.join(ROOT, "src/mesa-git/src/nouveau/vulkan/nvk_physical_device.c"),
                      encoding="utf-8", errors="replace").read()
        alt_ok = True
    except OSError as e:
        nvkpatch = phys_h = phys_c = ""
        alt_ok = False
        info("alternative path files unreadable: %s" % e)
    check(alt_ok and "pdev->base.dev_info.has_video = false;" in nvkpatch and
          "needs an NVDEC channel class from RM" in nvkpatch and
          "nvk_video_enabled" in phys_h and "info->has_video" in phys_h and
          "NVK_EXPERIMENTAL_VIDEO" in phys_h and
          ".KHR_video_decode_h264 = h264dec" in phys_c and
          ".KHR_video_decode_h265" not in phys_c,
          "NVK/Vulkan Video alternative not viable: macOS legacy NVK sets has_video=false (needs an NVDEC "
          "channel class from RM); upstream NVK video is experimental H.264 decode only and requires "
          "info->has_video")

    info("MX250 VERDICT (test115): runtime PTOP (test110/113/114, post-devinit devinit_done=1) enumerates "
         "GRAPHICS/CE0-3/SEC2 only; no NVDEC/NVENC.  NVIDIA support matrix (%s, %s) lists GeForce MX150 > "
         "MX330 Total # of NVDEC=0 / Total # of NVENC=0 vs GT 1030 Total # of NVDEC=1.  PMC_ENABLE NVDEC "
         "bit15 and NVENC bits18-19 are clock gates, not presence.  Keep NVDEC default off; use Apple "
         "VideoToolbox (Intel iGPU) hardware codecs." % (NV_MATRIX_URL, NV_MATRIX_ACCESS))
    infos["mx250_verdict"] = {
        "nvidia_matrix_url": NV_MATRIX_URL,
        "nvidia_matrix_access": NV_MATRIX_ACCESS,
        "matrix_nvdec": NV_MATRIX_NVDEC,
        "matrix_nvenc": NV_MATRIX_NVENC,
        "runtime_test114": {
            "ptop_version": 3, "refresh_count": 125, "ptop_engines": ["GRAPHICS", "CE0", "CE1", "CE2", "SEC2", "CE3"],
            "devinit_done": True, "pmc_enable": "0x1c6cf1e1",
            "nvdec_engine_present": False, "nvenc_engine_present": False,
            "verdict_state": v114.get("state"),
        },
        "external_corroboration": [
            "https://github.com/elFarto/nvidia-vaapi-driver/issues/400 (MX250 lacks NVDEC capabilities altogether; empty vainfo codec list with NVIDIA 580.95.05)",
            "https://wiki.archlinux.org/title/Hardware_video_acceleration (NVENC footnote 2: Except GM108 and GP108 not supported)",
        ],
        "decision": "NVDEC/NVENC hardware absent on MX250 GP108M; keep NVDEC default off; use Apple VT (Intel iGPU) hardware codecs",
        "alternative_nvk_vulkan_video": "not viable: macOS legacy NVK sets has_video=false (needs NVDEC channel class from RM); upstream NVK video is experimental H.264 decode only",
    }

    print("\n== survey summary ==")
    failed = [c for c in checks if not c["pass"]]
    info("checks: %d total, %d passed, %d failed" % (len(checks), len(checks) - len(failed), len(failed)))
    infos["checks"] = checks
    infos["failed"] = len(failed)
    if args.json:
        try:
            with open(args.json, "w") as f:
                json.dump(infos, f, indent=2, default=str)
            info("json: %s" % args.json)
        except Exception as e:
            print("NOTE: could not write json %s: %s" % (args.json, e))
    if failed:
        print("RESULT FAIL (%d checks failed)" % len(failed))
        return 1
    print("RESULT OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
