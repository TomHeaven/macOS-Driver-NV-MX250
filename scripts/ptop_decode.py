#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Decode the PTOP device-info table exactly the way GP100HAL FIFO 0xf7a37 does.

Read-only / offline: this script only parses a PTOP register dump (IORegistry
PTOPDump/PTOPDumpMeta/PTOPSweep or a JSON dump) and the static GP100HAL T3 engine
descriptor table.  It never opens an RM client/IOConnect and never touches the GPU.

Facts from the 387.10.10.10.40.140 GP100HAL disassembly (see
tmp/test109_diag/PRESENCE_CHAIN.md and tmp/test111_diag/PTOP_DECODE.md):
  * 0xf7a37(pGpu, fifoIface) reads 64 PTOP words 0x22700+4*i (i<64) and, when the
    low byte of register 0x2004 is < 17, reads sweep[0..count-1] at 0x2390+4*i.
  * Per word w, kind = w & 3:
      kind 0: not an entry word (skipped)
      kind 1: flag = 1; last156 = w
      kind 3: last152 = (w >> 2) & 0x1fffffff
      kind 2: fills the current 48-byte entry row from w:
          +4  = (w >> 26) & 0xf          (row "instance" field)
          +12 = (w >> 21) & 0xf          (sweep bit index)
          +24 = sweep mask: bit j set iff (sweep[j] & (1 << floor)) == 0, j < count
          +28 = (w >> 9) & 0x1f
          +32 = (w >> 15) & 0x1f
  * After the kind handling, if w has bit31 set the word is NOT matched to T3
    (0xf7dcc: cmpl $0,-116(%rbp); js skip).  Otherwise 0xfcebc(pGpu, iface, T3, 15,
    last152, last156, flag) scans T3 in order and returns the first index with
    T3[i].dword0 == last152 and (T3[i].engineId & 0xff) == ((last156 >> 26) & 0xf)
    (or 15 when none).  A hit copies T3[i] engineId/+4, mask/+8, f3/+12 and the
    name pointer/+16 into the current entry's +0/+20/+36/+40 and commits it.
    A miss takes the HAL error path (log 0x18C1000; returns 0x56 when pGpu+0xe7a==0)
    and commits nothing.
  * After the loop 0xf7a37 appends a synthetic entry {engineId 0x95a6f500, +4=0x1f,
    +8=0x10, +16=0xffffffff, +20=0, name="SOFTWARE"} (0x178c22) and installs
    entryCount+1 entries.

The runtime dump is therefore a sequence of three-word triples
[type2 row (bit31), type3 dtype (bit31), type1 instance (bit31 clear)] in which the
type1 word triggers the T3 match for the pending row.  In the test110 dump the six
triples decode to GRAPHICS, CE0, CE1, CE2, SEC2, CE3 (plus synthetic SOFTWARE), with
no NVDEC (0x8f99e100) and no NVENC (0xe97b6c00..02) entry.
"""

import argparse
import json
import os
import re
import struct
import sys

HAL_T3_TABLE = 0x197D10
HAL_T3_COUNT = 15

ENGINE_ID_SOFTWARE = 0x95A6F500
ENGINE_ID_NVDEC = 0x8F99E100
ENGINE_ID_NVENC = (0xE97B6C00, 0xE97B6C01, 0xE97B6C02)
SYNTHETIC_NAME_PTR = 0x178C22

# test114: GPU register reads return 0xbad in the upper three nibbles when the
# privileged-register interface reports an error (610 g_gpu_nvoc.h
# GPU_READ_PRI_ERROR_MASK 0xfff00000 / GPU_READ_PRI_ERROR_CODE 0x0bad0000). The
# test113 pre-devinit dump saw reg 0x2004 = 0xbad0da00 and extra 0x22410/0x224fc =
# 0xbadf5040; such words are not valid register values and must not be decoded.
PRI_ERROR_MASK = 0xFFF00000
PRI_ERROR_CODE = 0xBAD00000


def is_pri_error(word):
    return (word & PRI_ERROR_MASK) == PRI_ERROR_CODE

# test113: companion registers NVAccel publishes as PTOPExtra (v2), in this order.
EXTRA_NAMES = [
    "PMC_ENABLE_0x00200", "FUSE_0x21c04", "PTOP_0x22400", "PTOP_0x22404",
    "PTOP_0x22408", "PTOP_0x2240c", "PTOP_0x22410", "PTOP_0x224fc",
]
EXTRA_OFFSETS = [0x00200, 0x21C04, 0x22400, 0x22404, 0x22408, 0x2240C, 0x22410, 0x224FC]
# NV_PMC_ENABLE bit fields from 610 swref pascal/gp100/dev_boot.h (GP100/GP102).
# NVENC2 aliases bit 4 with PMEDIA in that header, so pmc_enable_nvenc uses NVENC0/1 only.
PMC_BITS = {
    "PMEDIA": 4, "NVENC2": 4, "CE0": 6, "CE1": 7, "PFIFO": 8, "PGRAPH": 12, "PWR": 13,
    "SEC": 14, "NVDEC": 15, "NVENC0": 18, "NVENC1": 19, "CE2": 21, "CE3": 22,
    "CE4": 23, "CE5": 24, "PDISP": 30,
}

# Fallback T3 table (GP100HAL 0x197d10, 15 x 24 bytes) used only if the HAL binary
# is not available for parsing.  Fields: (dword0/type, engineId, mask, f3, name).
T3_FALLBACK = [
    (0x00, 0xB0940A00, 0x00000001, 3, "GRAPHICS"),
    (0x13, 0x793CEB02, 0x00000010, 20, "CE2"),
    (0x13, 0x793CEB03, 0x00020000, 21, "CE3"),
    (0x13, 0x793CEB04, 0x00040000, 22, "CE4"),
    (0x13, 0x793CEB05, 0x00080000, 23, "CE5"),
    (0x13, 0x793CEB06, 0x00080000, 24, "CE6"),
    (0x13, 0x793CEB07, 0x00080000, 25, "CE7"),
    (0x13, 0x793CEB08, 0x00080000, 26, "CE8"),
    (0x0E, 0xE97B6C00, 0x00002000, 31, "NVENC0"),
    (0x0E, 0xE97B6C01, 0x00010000, 32, "NVENC1"),
    (0x0E, 0xE97B6C02, 0x00100000, 33, "NVENC2"),
    (0x10, 0x8F99E100, 0x00008000, 12, "NVDEC"),
    (0x13, 0x793CEB00, 0x00000004, 18, "CE0"),
    (0x13, 0x793CEB01, 0x00000008, 19, "CE1"),
    (0x0D, 0x28C40800, 0x00004000, 39, "SEC2"),
]


def _cstr(data, off, limit=64):
    if off < 0 or off >= len(data):
        return None
    end = data.find(b"\0", off, min(len(data), off + limit))
    if end < 0:
        end = min(len(data), off + limit)
    try:
        return data[off:end].decode("ascii")
    except UnicodeDecodeError:
        return None


def load_t3(hal_path=None):
    """Load the 15-entry GP100HAL T3 descriptor table (falls back to embedded copy)."""
    if hal_path and os.path.exists(hal_path):
        try:
            data = open(hal_path, "rb").read()
            if HAL_T3_TABLE + HAL_T3_COUNT * 24 <= len(data):
                out = []
                for i in range(HAL_T3_COUNT):
                    dtype, eid, mask, f3, name_ptr, _ = struct.unpack_from(
                        "<6I", data, HAL_T3_TABLE + i * 24)
                    name = _cstr(data, name_ptr) or ("T3[%d]" % i)
                    out.append({"index": i, "type": dtype, "engine_id": eid, "mask": mask,
                                "f3": f3, "name_ptr": name_ptr, "name": name})
                return out
        except OSError:
            pass
    return [{"index": i, "type": t, "engine_id": e, "mask": m, "f3": f, "name": n}
            for i, (t, e, m, f, n) in enumerate(T3_FALLBACK)]


def _prop_data(txt, name):
    i = txt.find('"%s" = <' % name)
    if i < 0:
        return None
    j = txt.find(">", i)
    if j < 0:
        return None
    hx = re.sub(r"[^0-9a-fA-F]", "", txt[i + len(name) + 6:j])
    if len(hx) % 2:
        return None
    try:
        return bytes.fromhex(hx)
    except ValueError:
        return None


def _prop_num(txt, name):
    m = re.search(r'"%s"\s*=\s*(0x[0-9a-fA-F]+|-?[0-9]+)' % re.escape(name), txt)
    return int(m.group(1), 0) if m else None


def extract_from_ioreg(txt):
    """Extract PTOPDump/PTOPDumpMeta/PTOPSweep/PTOPExtra (+Temperature) from ioreg text."""
    raw = _prop_data(txt, "PTOPDump")
    meta_raw = _prop_data(txt, "PTOPDumpMeta")
    sweep_raw = _prop_data(txt, "PTOPSweep")
    extra_raw = _prop_data(txt, "PTOPExtra")
    res = {"source": "ioreg", "raw_ok": raw is not None, "meta_ok": meta_raw is not None,
           "sweep_ok": sweep_raw is not None, "extra_ok": extra_raw is not None}
    res["ptop"] = list(struct.unpack("<%dI" % (len(raw) // 4), raw[:len(raw) // 4 * 4])) if raw else []
    res["meta"] = list(struct.unpack("<%dI" % (len(meta_raw) // 4), meta_raw[:len(meta_raw) // 4 * 4])) if meta_raw else []
    res["sweep_full"] = list(struct.unpack("<%dI" % (len(sweep_raw) // 4), sweep_raw[:len(sweep_raw) // 4 * 4])) if sweep_raw else []
    res["extra"] = list(struct.unpack("<%dI" % (len(extra_raw) // 4), extra_raw[:len(extra_raw) // 4 * 4])) if extra_raw else []
    res["ptop_dump_version"] = _prop_num(txt, "PTOPDumpVersion")
    res["refresh_count"] = _prop_num(txt, "PTOPRefreshCount")
    res["temperature_c"] = _prop_num(txt, "Temperature(C)")
    return res


def extract_from_json(obj):
    """Extract PTOP words/sweep/meta/extra from a ptop_dump.json-style dict."""
    def word_list(v):
        out = []
        for w in v or []:
            out.append(int(w, 0) if isinstance(w, str) else int(w))
        return out
    ptop = word_list(obj.get("ptop_words"))
    sweep = word_list(obj.get("sweep"))
    extra = word_list(obj.get("extra_words"))
    sweep_n = obj.get("reg2004_low_byte", obj.get("sweep_n", len(sweep)))
    meta = []
    for key in ("pmc_boot0", "reg2004", "tsens"):
        if key in obj:
            meta.append(int(obj[key], 0) if isinstance(obj[key], str) else int(obj[key]))
    if "sweep_n" in obj:
        meta.append(int(obj["sweep_n"]))
    return {"source": "json", "raw_ok": len(ptop) == 64, "meta_ok": len(meta) >= 3,
            "sweep_ok": len(sweep) >= int(sweep_n or 0), "ptop": ptop, "meta": meta,
            "sweep_full": sweep, "sweep_n": int(sweep_n or 0), "extra": extra,
            "extra_ok": len(extra) >= len(EXTRA_OFFSETS),
            "refresh_count": obj.get("refresh_count"),
            "temperature_c": obj.get("temperature_c")}


def decode_extra(words):
    """Decode NVAccel PTOPExtra words (test113): PMC_ENABLE, fuse 0x21c04, PTOP env flags."""
    d = {"present": False, "raw": {}, "offsets": [hex(o) for o in EXTRA_OFFSETS]}
    if len(words) < len(EXTRA_OFFSETS):
        return d
    d["present"] = True
    for i, name in enumerate(EXTRA_NAMES):
        d["raw"][name] = "0x%08x" % words[i]
    pmc = words[0]
    d["pmc_enable"] = "0x%08x" % pmc
    d["pmc_bits"] = {k: bool(pmc & (1 << b)) for k, b in PMC_BITS.items()}
    d["pmc_enable_nvdec"] = d["pmc_bits"]["NVDEC"]
    d["pmc_enable_nvenc"] = d["pmc_bits"]["NVENC0"] or d["pmc_bits"]["NVENC1"]
    fuse = words[1]
    d["fuse_21c04"] = "0x%08x" % fuse
    d["display_fused_off"] = bool(fuse & 1)
    d["env22400_bit16"] = bool(words[2] & (1 << 16))
    d["env22408_bit0"] = bool(words[4] & 1)
    d["env2240c"] = "0x%08x" % words[5]
    d["env2240c_bit0"] = bool(words[5] & 1)
    d["devinit_done_2240c_bit1"] = bool(words[5] & 2)
    d["vbios_env_2240c_bit2"] = bool(words[5] & 4)
    d["ptop_224fc"] = "0x%08x" % words[7]
    # test114: flag GPU PRI-error words (0xbadxxxxx) so a pre-devinit/stale read or an
    # unimplemented register is never mistaken for a real value (0x22410/0x224fc are
    # unimplemented on GP108 and read 0xbadf5040 even after init).
    d["pri_error_mask"] = "0x%08x" % PRI_ERROR_MASK
    d["pri_error_code"] = "0x%08x" % PRI_ERROR_CODE
    d["pri_errors"] = [EXTRA_NAMES[i] for i, w in enumerate(words) if is_pri_error(w)]
    d["any_pri_error"] = bool(d["pri_errors"])
    d["pmc_pri_error"] = is_pri_error(words[0])
    d["env2240c_pri_error"] = is_pri_error(words[5])
    return d


def print_extra_report(ex):
    if not ex.get("present"):
        print("INFO: PTOPExtra absent (pre-test113 dump or incomplete read)")
        return
    b = ex["pmc_bits"]
    print("INFO: PTOPExtra raw: " + " ".join("%s=%s" % (k, v) for k, v in ex["raw"].items()))
    print("INFO: PMC_ENABLE %s: PGRAPH=%d SEC=%d NVDEC=%d PFIFO=%d PWR=%d PMEDIA=%d "
          "CE0=%d CE1=%d CE2=%d CE3=%d CE4=%d CE5=%d NVENC0=%d NVENC1=%d NVENC2=%d PDISP=%d" % (
              ex["pmc_enable"], b["PGRAPH"], b["SEC"], b["NVDEC"], b["PFIFO"], b["PWR"],
              b["PMEDIA"], b["CE0"], b["CE1"], b["CE2"], b["CE3"], b["CE4"], b["CE5"],
              b["NVENC0"], b["NVENC1"], b["NVENC2"], b["PDISP"]))
    print("INFO: PTOP env: 0x22400.bit16=%d 0x22408.bit0=%d 0x2240c.bit0=%d bit1(devinit_done)=%d "
          "bit2(vbios_env)=%d; fuse 0x21c04=%s display_fused_off=%d; 0x224fc=%s" % (
              ex["env22400_bit16"], ex["env22408_bit0"], ex["env2240c_bit0"],
              ex["devinit_done_2240c_bit1"], ex["vbios_env_2240c_bit2"], ex["fuse_21c04"],
              ex["display_fused_off"], ex["ptop_224fc"]))
    if ex.get("pri_errors"):
        print("INFO: PTOPExtra PRI errors (0xbadxxxxx, not valid register values): %s" %
              ", ".join(ex["pri_errors"]))
    print("ANSWER: devinit_done(0x2240c bit1)=%s vbios_env(0x2240c bit2)=%s "
          "NVDEC_PMC_ENABLE=%s NVENC_PMC_ENABLE=%s" % (
              "YES" if ex["devinit_done_2240c_bit1"] else "NO",
              "YES" if ex["vbios_env_2240c_bit2"] else "NO",
              "ENABLED" if ex["pmc_enable_nvdec"] else "DISABLED",
              "ENABLED" if ex["pmc_enable_nvenc"] else "DISABLED"))


def build_verdict(decoded, extra):
    """test115: combine the decoded PTOP engine list with the post-devinit flags.

    The PTOP device-info table is a read-only hardware table (GP100HAL 0xf7a37
    reads 0x22700+4*i; 610 swref ga100 marks DEVICE_INFO2 R--4A).  When it
    enumerates no dtype 0x10 (NVDEC) / 0x0e (NVENC) row after devinit completed,
    the hardware exposes no video engine.  PMC_ENABLE clock bits are NOT
    presence evidence: a post-devinit GP108 snapshot can have NVDEC bit15 and
    NVENC0/1 bits18/19 set while PTOP still lists neither engine.
    """
    ptop_engines = list(decoded.get("ptop_engine_names") or [])
    nvdec_present = bool(decoded.get("nvdec_present"))
    nvenc_present = bool(decoded.get("nvenc_present"))
    ex_present = bool(extra.get("present"))
    pmc = extra.get("pmc_bits", {}) if ex_present else {}
    devinit_done = bool(extra.get("devinit_done_2240c_bit1")) if ex_present else None
    valid = not decoded.get("reg2004_pri_error") and ex_present and not extra.get("pmc_pri_error") \
        and not extra.get("env2240c_pri_error")
    if not valid:
        state = "unknown"
    elif nvdec_present or nvenc_present:
        state = "video_engine_present"
    elif devinit_done:
        state = "hardware_video_engines_absent"
    else:
        state = "pre_devinit"
    return {
        "state": state,
        "ptop_engines": ptop_engines,
        "nvdec_engine_present": nvdec_present,
        "nvenc_engine_present": nvenc_present,
        "devinit_done": devinit_done,
        "pmc_nvdec_clock_bit": bool(pmc.get("NVDEC")) if ex_present else None,
        "pmc_nvenc_clock_bits": bool(pmc.get("NVENC0") or pmc.get("NVENC1")) if ex_present else None,
    }


def print_verdict(v):
    print("VERDICT: state=%s engines=%s NVDEC_ENGINE=%s NVENC_ENGINE=%s devinit_done=%s "
          "pmc_clock_bits(nvdec=%s,nvenc=%s)" % (
              v["state"], ",".join(v["ptop_engines"]) or "none",
              "PRESENT" if v["nvdec_engine_present"] else "ABSENT",
              "PRESENT" if v["nvenc_engine_present"] else "ABSENT",
              {True: "YES", False: "NO", None: "UNKNOWN"}[v["devinit_done"]],
              {True: "1", False: "0", None: "?"}[v["pmc_nvdec_clock_bit"]],
              {True: "1", False: "0", None: "?"}[v["pmc_nvenc_clock_bits"]]))
    if v["state"] == "hardware_video_engines_absent":
        print("VERDICT: PTOP hardware table enumerates no NVDEC/NVENC engine after devinit. "
              "On this MX250 (GP108M, 10de:1d52) NVIDIA's Video Encode/Decode Support Matrix lists "
              "GeForce MX150 > MX330 with Total # of NVDEC = 0 and Total # of NVENC = 0 "
              "(desktop GT 1030 GP108: Total # of NVDEC = 1); PMC_ENABLE clock bits (NVDEC bit15 / "
              "NVENC bits18-19) are clock gates, not engine presence. Keep NVDEC default off and "
              "use Apple VideoToolbox (Intel iGPU) hardware codecs; see auto/NVCODEC_REPORT.md.")


def emulate_fifo_engine_table(ptop, sweep, sweep_count, t3):
    """Emulate GP100HAL 0xf7a37/0xfcebc over a 64-word PTOP dump.

    Returns (entries, unmatched, notes).  Entries include the trailing synthetic
    SOFTWARE entry appended by 0xf7a37.  The row fields (instance/floor/sweep mask/
    f9/f15) come from the most recent kind-2 word; the identity (engineId/name)
    comes from the first T3 entry matching (last152, (last156>>26)&0xf).
    """
    entries = []
    unmatched = []
    row = {"instance": 0, "floor": 0, "sweep_mask": 0, "field9": 0, "field15": 0,
           "row_word_index": None}
    last152 = 0
    last156 = 0
    flag = 0
    count = max(0, min(int(sweep_count or 0), 16))
    for i, w in enumerate(ptop):
        kind = w & 3
        if kind == 0:
            continue
        if kind == 1:
            flag = 1
            last156 = w
        elif kind == 3:
            last152 = (w >> 2) & 0x1FFFFFFF
        elif kind == 2:
            floor = (w >> 21) & 0xF
            mask = 0
            if count > 0:
                bit = 1 << floor
                for j in range(count):
                    sj = sweep[j] if j < len(sweep) else 0
                    if (sj & bit) == 0:
                        mask |= 1 << j
            row = {"instance": (w >> 26) & 0xF, "floor": floor, "sweep_mask": mask,
                   "field9": (w >> 9) & 0x1F, "field15": (w >> 15) & 0x1F,
                   "row_word_index": i}
        else:
            continue
        if w & 0x80000000:
            continue
        instance = (last156 >> 26) & 0xF
        hit = None
        for idx, e in enumerate(t3):
            if e["type"] == last152 and (e["engine_id"] & 0xFF) == instance:
                hit = idx
                break
        if hit is None:
            unmatched.append({"word_index": i, "word": w, "dtype": last152,
                              "instance": instance, "flag": flag})
            continue
        t = t3[hit]
        entries.append({
            "index": len(entries),
            "engine_id": t["engine_id"],
            "engine_id_hex": "0x%08x" % t["engine_id"],
            "name": t["name"],
            "t3_index": hit,
            "t3_type": t["type"],
            "t3_mask": t["mask"],
            "t3_f3": t["f3"],
            "match_word_index": i,
            "row_word_index": row["row_word_index"],
            "instance": row["instance"],
            "floor": row["floor"],
            "sweep_mask": row["sweep_mask"],
            "field9": row["field9"],
            "field15": row["field15"],
            "synthetic": False,
        })
    entries.append({
        "index": len(entries),
        "engine_id": ENGINE_ID_SOFTWARE,
        "engine_id_hex": "0x%08x" % ENGINE_ID_SOFTWARE,
        "name": "SOFTWARE",
        "t3_index": None,
        "t3_type": None,
        "t3_mask": 0,
        "t3_f3": None,
        "match_word_index": None,
        "row_word_index": None,
        "instance": 0x1F,
        "floor": None,
        "sweep_mask": 0,
        "field9": 0x10,
        "field15": None,
        "synthetic": True,
    })
    notes = {
        "error_56_if_no_e7a": bool(unmatched),
        "entry_count_before_synthetic": len(entries) - 1,
        "entry_count_installed": len(entries),
    }
    return entries, unmatched, notes


def decode_dump(ptop, meta, sweep_full, t3, sweep_n=None):
    count_word = meta[1] if len(meta) > 1 else None
    reg2004_pri_error = count_word is not None and is_pri_error(count_word)
    count_byte = (count_word & 0xFF) if count_word is not None else None
    if count_byte is not None and count_byte >= 17:
        count = 16
    else:
        count = count_byte if count_byte is not None else int(sweep_n or len(sweep_full))
    sweep = sweep_full[:min(count or 0, len(sweep_full))]
    entries, unmatched, notes = emulate_fifo_engine_table(ptop, sweep, count or 0, t3)
    ids = [e["engine_id"] for e in entries if not e.get("synthetic")]
    nvdec = ENGINE_ID_NVDEC in ids
    nvenc = any(x in ids for x in ENGINE_ID_NVENC)
    return {
        "reg2004_low_byte": count_byte,
        "reg2004_pri_error": reg2004_pri_error,
        "sweep_count": count,
        "sweep": ["0x%08x" % w for w in sweep],
        "entries": entries,
        "ptop_engine_ids": ["0x%08x" % x for x in ids],
        "ptop_engine_names": [e["name"] for e in entries if not e.get("synthetic")],
        "installed_engine_ids": ["0x%08x" % e["engine_id"] for e in entries],
        "unmatched": unmatched,
        "notes": notes,
        "t3_matches": len(ids),
        "nvdec_present": nvdec,
        "nvenc_present": nvenc,
        "software_present": True,
    }


def print_report(ptop, decoded):
    if decoded.get("reg2004_pri_error"):
        print("INFO: reg 0x2004 read is a GPU PRI error (0xbadxxxxx): pre-devinit/stale snapshot")
    print("INFO: PTOP raw words (index:word):")
    for row in range(0, min(len(ptop), 64), 8):
        print("INFO:   %02d: %s" % (row, " ".join("%08x" % w for w in ptop[row:row + 8])))
    print("INFO: decoded FIFO engine table (0xf7a37 48-byte entries; %d PTOP + synthetic SOFTWARE):" % decoded["t3_matches"])
    for e in decoded["entries"]:
        if e.get("synthetic"):
            print("INFO:   [%d] engineId=%s name=%s (synthetic 0xf7a37 tail)" % (
                e["index"], e["engine_id_hex"], e["name"]))
        else:
            print("INFO:   [%d] engineId=%s name=%s t3=%d type=0x%02x inst=%d floor=%d "
                  "sweepMask=0x%x f9=%d f15=%d matchWord=%d rowWord=%s" % (
                      e["index"], e["engine_id_hex"], e["name"], e["t3_index"], e["t3_type"],
                      e["instance"], e["floor"], e["sweep_mask"], e["field9"], e["field15"],
                      e["match_word_index"], e["row_word_index"]))
    if decoded["unmatched"]:
        print("INFO: unmatched non-bit31 PTOP words: %s (HAL 0xf7a37 error path: log 0x18C1000, "
              "return 0x56 when pGpu+0xe7a==0)" % json.dumps(decoded["unmatched"]))
    else:
        print("INFO: unmatched non-bit31 PTOP words: 0 (HAL error-56 path not taken)")
    print("ANSWER: engines=%s (NVDEC present=%s, NVENC present=%s)" % (
        ",".join("%s:%s" % (e["engine_id_hex"], e["name"]) for e in decoded["entries"] if not e.get("synthetic")) or "none",
        "YES" if decoded["nvdec_present"] else "NO",
        "YES" if decoded["nvenc_present"] else "NO"))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--ioreg", help="ioreg -r -c NVAccel -l -w 0 output file")
    src.add_argument("--json", help="ptop_dump.json-style dump file")
    ap.add_argument("--hal", default="/Library/Extensions/NVDAGP100HalWeb.kext/Contents/MacOS/NVDAGP100HalWeb")
    ap.add_argument("--out", help="write normalized decode JSON here")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    if args.ioreg:
        try:
            txt = open(args.ioreg, encoding="utf-8", errors="replace").read()
        except OSError as e:
            print("ERROR: cannot read ioreg file: %s" % e, file=sys.stderr)
            return 2
        ext = extract_from_ioreg(txt)
        sweep_n = ext["meta"][3] if len(ext["meta"]) > 3 else len(ext["sweep_full"])
        meta = ext["meta"]
        sweep_full = ext["sweep_full"]
        temp_c = ext["temperature_c"]
        version = ext.get("ptop_dump_version")
        refresh_count = ext.get("refresh_count")
    else:
        try:
            obj = json.load(open(args.json, encoding="utf-8"))
        except (OSError, ValueError) as e:
            print("ERROR: cannot read json file: %s" % e, file=sys.stderr)
            return 2
        ext = extract_from_json(obj)
        sweep_n = ext.get("sweep_n", len(ext["sweep_full"]))
        meta = ext["meta"]
        sweep_full = ext["sweep_full"]
        temp_c = ext.get("temperature_c")
        version = obj.get("ptop_dump_version")
        refresh_count = obj.get("refresh_count")
    ptop = ext["ptop"]
    if len(ptop) != 64:
        print("ERROR: PTOPDump has %d words, expected 64" % len(ptop), file=sys.stderr)
        return 2
    t3 = load_t3(args.hal)
    decoded = decode_dump(ptop, meta, sweep_full, t3, sweep_n=sweep_n)
    extra_words = ext.get("extra", [])
    extra_dec = decode_extra(extra_words)
    verdict = build_verdict(decoded, extra_dec)
    if not args.quiet:
        print_report(ptop, decoded)
        print_extra_report(extra_dec)
        print_verdict(verdict)
    out = {
        "time": __import__("time").strftime("%Y-%m-%d %H:%M:%S"),
        "pmc_boot0": "0x%08x" % meta[0] if len(meta) > 0 else None,
        "reg2004": "0x%08x" % meta[1] if len(meta) > 1 else None,
        "reg2004_low_byte": decoded["reg2004_low_byte"],
        "reg2004_pri_error": decoded["reg2004_pri_error"],
        "tsens": "0x%08x" % meta[2] if len(meta) > 2 else None,
        "temperature_c": temp_c,
        "sweep_n": len(decoded["sweep"]) if decoded["sweep"] else (meta[3] if len(meta) > 3 else 0),
        "sweep": decoded["sweep"],
        "ptop_words": ["0x%08x" % w for w in ptop],
        "entries": decoded["entries"],
        "ptop_engine_ids": decoded["ptop_engine_ids"],
        "ptop_engine_names": decoded["ptop_engine_names"],
        "installed_engine_ids": decoded["installed_engine_ids"],
        "matched_engine_ids": decoded["ptop_engine_ids"],
        "unmatched": decoded["unmatched"],
        "notes": decoded["notes"],
        "t3_matches": decoded["t3_matches"],
        "nvdec_present": decoded["nvdec_present"],
        "nvenc_present": decoded["nvenc_present"],
        "software_present": True,
        "ptop_dump_version": version,
        "refresh_count": refresh_count,
        "extra_words": ["0x%08x" % w for w in extra_words],
        "extra": extra_dec,
        "devinit_done": extra_dec.get("devinit_done_2240c_bit1"),
        "vbios_env": extra_dec.get("vbios_env_2240c_bit2"),
        "pmc_enable_nvdec": extra_dec.get("pmc_enable_nvdec"),
        "pmc_enable_nvenc": extra_dec.get("pmc_enable_nvenc"),
        "verdict": verdict,
    }
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            json.dump(out, f, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
