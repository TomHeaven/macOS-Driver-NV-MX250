#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Offline self-tests for scripts/ptop_decode.py (test111).

Verifies the GP100HAL 0xf7a37/0xfcebc emulation against:
  * the real test110 PTOP dump (6 PTOP engines GRAPHICS/CE0-3/SEC2 + SOFTWARE,
    NVDEC and NVENC absent);
  * synthetic PTOP triples carrying an NVDEC (type 0x10) and an NVENC (type 0x0e)
    entry, proving the decoder reports present=YES when such rows exist;
  * bit31 skip semantics, dtype masking, T3 first-match order, row field
    extraction, synthetic SOFTWARE tail and the unmatched -> error-56 note;
  * ioreg property extraction.
No RM/IOConnect/GPU access; pure file parsing.
"""

import importlib.util
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_PATH = os.path.join(ROOT, "scripts", "ptop_decode.py")

spec = importlib.util.spec_from_file_location("ptop_decode", PY_PATH)
pd = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pd)

fail = 0


def ok(cond, msg, detail=""):
    global fail
    print(("PASS: " if cond else "FAIL: ") + msg + ((" — " + detail) if detail else ""))
    if not cond:
        fail = 1


T3 = pd.load_t3()

# --- 0. T3 table sanity (GP100HAL 0x197d10 / embedded fallback) ---------------
ok(len(T3) == 15 and T3[0]["name"] == "GRAPHICS" and T3[0]["engine_id"] == 0xB0940A00,
   "T3[0] = GRAPHICS 0xb0940a00")
ok(T3[11]["type"] == 0x10 and T3[11]["engine_id"] == pd.ENGINE_ID_NVDEC and T3[11]["name"] == "NVDEC",
   "T3[11] = NVDEC type 0x10 engineId 0x8f99e100")
ok([T3[i]["engine_id"] for i in (8, 9, 10)] == list(pd.ENGINE_ID_NVENC) and
   T3[8]["type"] == 0x0E and T3[8]["name"] == "NVENC0",
   "T3[8..10] = NVENC0..2 type 0x0e")
ok(T3[12]["engine_id"] == 0x793CEB00 and T3[13]["engine_id"] == 0x793CEB01 and
   T3[1]["engine_id"] == 0x793CEB02 and T3[2]["engine_id"] == 0x793CEB03 and
   T3[14]["engine_id"] == 0x28C40800 and T3[14]["name"] == "SEC2",
   "T3 CE0/CE1/CE2/CE3/SEC2 entries match the GP108 device table")
ok(all(a["type"] == b[0] and a["engine_id"] == b[1] and a["mask"] == b[2] and a["f3"] == b[3]
       and a["name"] == b[4] for a, b in zip(T3, pd.T3_FALLBACK)),
   "HAL/fallback T3 tables agree")

# --- 1. Real test110 dump -----------------------------------------------------
REAL = [
    0x8006183E, 0x80000003, 0x00400005, 0x9C028C3E, 0x8000004F, 0x001040AD,
    0xA0030E3E, 0x8000004F, 0x041040B5, 0x94A3AA3E, 0x8000004F, 0x081040DD,
    0, 0, 0, 0, 0, 0,
    0x8C679C3E, 0x80000037, 0x00087095,
    0, 0, 0, 0, 0, 0,
    0x98C52C3E, 0x8000004F, 0x0C1040E5,
] + [0] * 34
REAL_SWEEP = [1, 1, 0x26, 0x58]
REAL_META = [0x138000A1, 0x00000004, 0x20003638, 4]

ok(len(REAL) == 64, "fixture has 64 PTOP words")
dec = pd.decode_dump(REAL, REAL_META, REAL_SWEEP, T3)
ids = [e["engine_id"] for e in dec["entries"] if not e["synthetic"]]
names = [e["name"] for e in dec["entries"] if not e["synthetic"]]
ok(ids == [0xB0940A00, 0x793CEB00, 0x793CEB01, 0x793CEB02, 0x28C40800, 0x793CEB03],
   "real test110 dump decodes to GRAPHICS, CE0, CE1, CE2, SEC2, CE3 (order + ids)",
   "ids=%s" % [hex(x) for x in ids])
ok(names == ["GRAPHICS", "CE0", "CE1", "CE2", "SEC2", "CE3"],
   "real test110 dump engine names", "names=%s" % names)
ok([e["match_word_index"] for e in dec["entries"] if not e["synthetic"]] == [2, 5, 8, 11, 20, 29],
   "matches are triggered by the bit31-clear type1 words (i=2,5,8,11,20,29), not by type2 rows")
ok([e["t3_index"] for e in dec["entries"] if not e["synthetic"]] == [0, 12, 13, 1, 14, 2],
   "T3 first-match indices: GRAPHICS=0, CE0=12, CE1=13, CE2=1, SEC2=14, CE3=2")
ok(dec["entries"][0]["t3_type"] == 0 and dec["entries"][0]["instance"] == 0 and
   dec["entries"][0]["floor"] == 0 and dec["entries"][0]["sweep_mask"] == 0xC and
   dec["entries"][0]["field9"] == 12 and dec["entries"][0]["field15"] == 12,
   "GRAPHICS row fields from word0 0x8006183e: inst=0 floor=0 sweepMask=0xc f9=12 f15=12")
ok(dec["entries"][3]["instance"] == 5 and dec["entries"][3]["floor"] == 5 and
   dec["entries"][3]["sweep_mask"] == 0xB and dec["entries"][3]["field9"] == 21 and
   dec["entries"][3]["field15"] == 7,
   "CE2 row fields from word9 0x94a3aa3e: inst=5 floor=5 sweepMask=0xb f9=21 f15=7")
ok(dec["entries"][-1]["synthetic"] and dec["entries"][-1]["engine_id"] == pd.ENGINE_ID_SOFTWARE and
   dec["entries"][-1]["name"] == "SOFTWARE" and len(dec["entries"]) == 7,
   "0xf7a37 appends the synthetic SOFTWARE entry 0x95a6f500 after the 6 PTOP engines")
ok(dec["nvdec_present"] is False and dec["nvenc_present"] is False and
   dec["unmatched"] == [] and dec["notes"]["error_56_if_no_e7a"] is False,
   "real test110 dump: NVDEC absent, NVENC absent, all 6 matches valid (no error-56 path)")
ok(dec["sweep_count"] == 4 and dec["sweep"] == ["0x00000001", "0x00000001", "0x00000026", "0x00000058"],
   "sweep count/values from reg 0x2004 low byte (4) and 0x2390..0x239c")

# --- 2. Synthetic NVDEC / NVENC rows -----------------------------------------
def with_triple(slot, row, dtype_word, type1_word):
    w = list(REAL)
    base = slot * 3
    w[base:base + 3] = [row, dtype_word, type1_word]
    return w

# kind2 row 0x8000003e (bit31 set, floor 0 -> sweepMask 0xc); kind3 dtype 0x10 = (0x10<<2)|3 = 0x43
NVDEC_W = 0x80000000 | (0x10 << 2) | 3
NVENC_W = 0x80000000 | (0x0E << 2) | 3
ok(NVDEC_W == 0x80000043 and NVENC_W == 0x8000003B, "synthetic dtype words encode 0x10/0x0e with kind 3")
dec_nvdec = pd.decode_dump(with_triple(4, 0x8000003E, NVDEC_W, 0x00000001), REAL_META, REAL_SWEEP, T3)
ok(dec_nvdec["nvdec_present"] is True and dec_nvdec["t3_matches"] == 7 and
   any(e["engine_id"] == 0x8F99E100 and e["name"] == "NVDEC" for e in dec_nvdec["entries"]),
   "synthetic NVDEC triple (dtype 0x10, type1 inst 0) is decoded as NVDEC 0x8f99e100 present=YES")
dec_nvenc = pd.decode_dump(with_triple(4, 0x8000003E, NVENC_W, 0x00000001), REAL_META, REAL_SWEEP, T3)
ok(dec_nvenc["nvenc_present"] is True and dec_nvenc["nvdec_present"] is False and
   any(e["engine_id"] == 0xE97B6C00 and e["name"] == "NVENC0" for e in dec_nvenc["entries"]),
   "synthetic NVENC triple (dtype 0x0e, type1 inst 0) is decoded as NVENC0 0xe97b6c00 present=YES")
# instance 1 selects NVENC1 (0xe97b6c01) because T3[9] byte0==1
dec_nvenc1 = pd.decode_dump(with_triple(4, 0x8000003E, NVENC_W, 0x04000001), REAL_META, REAL_SWEEP, T3)
ok(any(e["engine_id"] == 0xE97B6C01 for e in dec_nvenc1["entries"]),
   "type1 bits[29:26]=1 selects NVENC1 0xe97b6c01 (matcher instance rule)")
# bit31 on the type1 word suppresses matching (0xf7dcc js skip)
dec_nvdec_b31 = pd.decode_dump(with_triple(4, 0x8000003E, NVDEC_W, 0x80000001), REAL_META, REAL_SWEEP, T3)
ok(dec_nvdec_b31["nvdec_present"] is False and dec_nvdec_b31["t3_matches"] == 6 and
   dec_nvdec_b31["unmatched"] == [],
   "type1 word with bit31 set is skipped by 0xf7dcc (no NVDEC match, no error)")
# dtype is masked with 0x1fffffff: 0x8000004f must be dtype 0x13 (not 0x20000013)
dec_mask = pd.decode_dump(with_triple(4, 0x8000003E, 0x8000004F, 0x00000001), REAL_META, REAL_SWEEP, T3)
ok(dec_mask["unmatched"] == [] and
   any(e["t3_type"] == 0x13 for e in dec_mask["entries"] if e["match_word_index"] == 14),
   "type3 dtype masks (w>>2)&0x1fffffff (0x8000004f -> 0x13, not 0x20000013)")

# --- 3. Edge cases ------------------------------------------------------------
# unmatched non-bit31 type1 word with no T3 row -> error-56 note, nothing committed
lone = [0] * 64
lone[0] = 0x04000001                # kind1, instance 1: T3 dtype 0 only has byte0 0
dec_bad = pd.decode_dump(lone, REAL_META, REAL_SWEEP, T3)
ok(len(dec_bad["unmatched"]) == 1 and dec_bad["unmatched"][0]["word_index"] == 0 and
   dec_bad["notes"]["error_56_if_no_e7a"] is True and dec_bad["t3_matches"] == 0,
   "unmatched bit31-clear word records the HAL error path (error 0x56 if pGpu+0xe7a==0)")
# kind2 row with bit31 clear DOES trigger the matcher itself (as the HAL does after row fill)
row_live = [0] * 64
row_live[0] = 0x80000043            # kind3, dtype 0x10 (bit31 set -> no match yet)
row_live[1] = 0x0000003E            # kind2, bit31 clear -> row fill then match NVDEC (last156=0, inst 0)
dec_row = pd.decode_dump(row_live, REAL_META, REAL_SWEEP, T3)
ok(dec_row["unmatched"] == [] and len(dec_row["ptop_engine_ids"]) == 1 and
   dec_row["ptop_engine_ids"][0] == "0x8f99e100",
   "a bit31-clear kind2 word is matched after filling its row (matches T3[11] NVDEC)")
# T3 first-match order for CE duplicates: dtype 0x13 instance 0..3 -> T3[12],T3[13],T3[1],T3[2]
def ce_slot(inst):
    w = [0] * 64
    w[0] = 0x8000003E
    w[1] = 0x8000004F
    w[2] = 0x00000001 | ((inst & 0xF) << 26)
    return w
ce_ids = [pd.decode_dump(ce_slot(k), REAL_META, REAL_SWEEP, T3)["ptop_engine_ids"] for k in range(4)]
ok(ce_ids == [["0x793ceb00"], ["0x793ceb01"], ["0x793ceb02"], ["0x793ceb03"]],
   "CE dtype 0x13 instances 0..3 map to CE0/CE1/CE2/CE3 via T3 first-match order", str(ce_ids))
# reg 0x2004 >= 17 -> HAL returns error 46 before reading words; decoder clamps sweep to 16
big_meta = [0x138000A1, 0x00000011, 0x20003638, 17]
dec_big = pd.decode_dump([0] * 64, big_meta, [0] * 16, T3)
ok(dec_big["reg2004_low_byte"] == 17 and dec_big["sweep_count"] == 16 and dec_big["t3_matches"] == 0,
   "sweep count clamps to 16 words (reg 0x2004 low byte 17 is HAL error 46)")

# --- 4. ioreg extraction ------------------------------------------------------
import struct as _s
raw = _s.pack("<64I", *REAL)
meta = _s.pack("<4I", *REAL_META)
sweep = _s.pack("<16I", *(REAL_SWEEP + [0] * 12))
fake = ('  |   "PTOPDump" = <%s>\n  |   "PTOPDumpMeta" = <%s>\n  |   "PTOPSweep" = <%s>\n'
        '  |   "Temperature(C)"=61\n' % (raw.hex(), meta.hex(), sweep.hex()))
ext = pd.extract_from_ioreg(fake)
ok(ext["raw_ok"] and ext["meta_ok"] and ext["sweep_ok"] and ext["ptop"] == REAL and
   ext["meta"] == REAL_META and ext["sweep_full"][:4] == REAL_SWEEP and ext["temperature_c"] == 61,
   "ioreg PTOPDump/PTOPDumpMeta/PTOPSweep/Temperature parsing")
ok(ext["extra"] == [] and ext["extra_ok"] is False,
   "pre-test113 ioreg (no PTOPExtra) parses with empty extra list")

# --- 5. PTOPExtra (test113 companion registers) -------------------------------
ok(pd.EXTRA_OFFSETS == [0x200, 0x21C04, 0x22400, 0x22404, 0x22408, 0x2240C, 0x22410, 0x224FC] and
   len(pd.EXTRA_NAMES) == len(pd.EXTRA_OFFSETS) == 8,
   "PTOPExtra layout matches NVAccel kNvPtopExtraOffsets order (8 words)")
PMC = (1 << 12) | (1 << 14) | (1 << 15) | (1 << 6) | (1 << 7) | (1 << 21) | (1 << 22) | \
      (1 << 18) | (1 << 8) | (1 << 13) | (1 << 4) | (1 << 30)
EXTRA = [PMC, 1, 1 << 16, 0, 1, 0x7, 0, 0x1234]
ex = pd.decode_extra(EXTRA)
ok(ex["present"] and ex["pmc_bits"]["NVDEC"] and ex["pmc_bits"]["PGRAPH"] and ex["pmc_bits"]["SEC"] and
   ex["pmc_bits"]["CE0"] and ex["pmc_bits"]["CE1"] and ex["pmc_bits"]["CE2"] and ex["pmc_bits"]["CE3"] and
   ex["pmc_bits"]["NVENC0"] and ex["pmc_bits"]["PFIFO"] and ex["pmc_bits"]["PWR"] and
   ex["pmc_bits"]["PMEDIA"] and ex["pmc_bits"]["PDISP"] and ex["pmc_bits"]["NVENC2"] and
   not ex["pmc_bits"]["CE4"] and not ex["pmc_bits"]["CE5"] and not ex["pmc_bits"]["NVENC1"],
   "decode_extra PMC_ENABLE bits: PGRAPH/SEC/NVDEC/CE0-3/NVENC0/PFIFO/PWR/PMEDIA(bit4=NVENC2)/PDISP set, CE4/5/NVENC1 clear")
ok(ex["pmc_enable_nvdec"] is True and ex["pmc_enable_nvenc"] is True and
   ex["display_fused_off"] is True and ex["env22400_bit16"] is True and
   ex["env22408_bit0"] is True and ex["env2240c_bit0"] is True and
   ex["devinit_done_2240c_bit1"] is True and ex["vbios_env_2240c_bit2"] is True and
   ex["ptop_224fc"] == "0x00001234",
   "decode_extra env flags: 0x2240c bits 0/1/2 (devinit_done, vbios_env), 0x22408.bit0, 0x22400.bit16, fuse bit0")
ex_off = pd.decode_extra([PMC & ~((1 << 15) | (1 << 18)), 0, 0, 0, 0, 0, 0, 0])
ok(ex_off["present"] and ex_off["pmc_enable_nvdec"] is False and ex_off["pmc_enable_nvenc"] is False and
   ex_off["devinit_done_2240c_bit1"] is False and ex_off["vbios_env_2240c_bit2"] is False and
   ex_off["display_fused_off"] is False,
   "decode_extra clear bits: NVDEC/NVENC/devinit_done/vbios_env/display_fused all False")
ok(pd.decode_extra([1, 2, 3])["present"] is False,
   "decode_extra rejects a short PTOPExtra array (< 8 words)")

# ioreg with PTOPExtra + version 2
raw_ex = _s.pack("<8I", *EXTRA)
fake2 = (fake + '  |   "PTOPExtra" = <%s>\n  |   "PTOPDumpVersion" = 2\n' % raw_ex.hex())
ext2 = pd.extract_from_ioreg(fake2)
ok(ext2["extra_ok"] and ext2["extra"] == EXTRA and ext2["ptop_dump_version"] == 2 and
   pd.decode_extra(ext2["extra"])["devinit_done_2240c_bit1"] is True,
   "ioreg PTOPExtra + PTOPDumpVersion=2 extraction and decode")
# JSON round-trip
extj = pd.extract_from_json({"ptop_words": ["0x%08x" % w for w in REAL], "sweep": ["0x%08x" % w for w in REAL_SWEEP],
                             "pmc_boot0": "0x138000a1", "reg2004": "0x00000004", "tsens": "0x20003638",
                             "reg2004_low_byte": 4, "extra_words": ["0x%08x" % w for w in EXTRA]})
ok(extj["extra_ok"] and extj["extra"] == EXTRA and
   pd.decode_extra(extj["extra"])["pmc_enable_nvdec"] is True,
   "json extra_words round-trip")

# --- 6. test114: GPU PRI-error detection, refresh count, pre-init snapshot ----
ok(pd.PRI_ERROR_MASK == 0xFFF00000 and pd.PRI_ERROR_CODE == 0xBAD00000 and
   pd.is_pri_error(0xBAD0DA00) and pd.is_pri_error(0xBADF5040) and
   pd.is_pri_error(0xBAD00000) and not pd.is_pri_error(0x40002020) and
   not pd.is_pri_error(0x00000004) and not pd.is_pri_error(0x138000A1),
   "PRI error helper: 0xbadxxxxx (upper 3 nibbles 0xbad) flagged, real values not")
# the actual test113 pre-devinit snapshot: reg 0x2004 = 0xbad0da00, extra[6]/[7] = 0xbadf5040
pre_meta = [0x138000A1, 0xBAD0DA00, 0x200036B0, 0]
dec_pre = pd.decode_dump(REAL, pre_meta, [], T3)
ok(dec_pre["reg2004_pri_error"] is True and dec_pre["reg2004_low_byte"] == 0 and
   dec_pre["sweep_count"] == 0,
   "pre-init reg 0x2004=0xbad0da00 decoded as PRI error (not as a real sweep count 0)")
ok(dec["reg2004_pri_error"] is False,
   "valid test110 reg 0x2004=4 is not flagged as PRI error")
PRE_EXTRA = [0x40002020, 1, 0, 0, 0, 0, 0xBADF5040, 0xBADF5040]
ex_pre = pd.decode_extra(PRE_EXTRA)
ok(ex_pre["present"] and ex_pre["any_pri_error"] is True and
   ex_pre["pri_errors"] == ["PTOP_0x22410", "PTOP_0x224fc"] and
   ex_pre["pmc_pri_error"] is False and ex_pre["env2240c_pri_error"] is False and
   ex_pre["pmc_enable_nvdec"] is False and ex_pre["devinit_done_2240c_bit1"] is False,
   "test113 pre-init PTOPExtra flags PRI errors on 0x22410/0x224fc, not on PMC/env2240c")
ok(ex["any_pri_error"] is False and ex["pmc_pri_error"] is False and ex["env2240c_pri_error"] is False,
   "clean PTOPExtra has no PRI-error flags")
ex_badpmc = pd.decode_extra([0xBAD00001] + EXTRA[1:])
ok(ex_badpmc["pmc_pri_error"] is True and ex_badpmc["any_pri_error"] is True,
   "decode_extra marks a PRI-error PMC_ENABLE word")
# ioreg extraction: PTOPRefreshCount + PTOPDumpVersion 3 (test114)
fake3 = (fake2.rsplit('"PTOPDumpVersion" = 2\n', 1)[0] +
         '"PTOPDumpVersion" = 3\n  |   "PTOPRefreshCount" = 7\n')
ext3 = pd.extract_from_ioreg(fake3)
ok(ext3["extra_ok"] and ext3["ptop_dump_version"] == 3 and ext3["refresh_count"] == 7,
   "ioreg PTOPDumpVersion=3 + PTOPRefreshCount extraction")
extj3 = pd.extract_from_json({"ptop_words": ["0x%08x" % w for w in REAL],
                              "sweep": ["0x%08x" % w for w in REAL_SWEEP],
                              "pmc_boot0": "0x138000a1", "reg2004": "0x00000004",
                              "tsens": "0x20003638", "reg2004_low_byte": 4,
                              "extra_words": ["0x%08x" % w for w in EXTRA],
                              "ptop_dump_version": 3, "refresh_count": 7})
ok(extj3["refresh_count"] == 7, "json refresh_count round-trip")

# --- 7. test115: test114 post-devinit snapshot verdict -------------------------
# Values copied from auto/results/test114/ptop_dump.json (2026-12-25 02:12):
# PTOPDumpVersion=3, PTOPRefreshCount=125, same 64 PTOP words as test110/test113,
# reg 0x2004=4, sweep [1,1,0x26,0x58], extra [0x1c6cf1e1,1,0,0,0,2,0xbadf5040,0xbadf5040].
T114_EXTRA = [0x1C6CF1E1, 0x00000001, 0, 0, 0, 0x00000002, 0xBADF5040, 0xBADF5040]
T114_META = [0x138000A1, 0x00000004, 0x20003E48, 4]
ex114 = pd.decode_extra(T114_EXTRA)
b114 = ex114["pmc_bits"]
ok(ex114["present"] and ex114["devinit_done_2240c_bit1"] and ex114["pmc_enable_nvdec"] and
   ex114["pmc_enable_nvenc"] and b114["PGRAPH"] and b114["SEC"] and b114["CE0"] and b114["CE1"] and
   b114["CE2"] and b114["CE3"] and not b114["CE4"] and not b114["CE5"] and
   ex114["display_fused_off"] and ex114["env2240c"] == "0x00000002" and
   ex114["pri_errors"] == ["PTOP_0x22410", "PTOP_0x224fc"] and ex114["any_pri_error"] and
   not ex114["pmc_pri_error"] and not ex114["env2240c_pri_error"],
   "test114 post-devinit PTOPExtra: devinit_done=1, PMC_ENABLE=0x1c6cf1e1 "
   "(PGRAPH/SEC/NVDEC/NVENC0-1/CE0-3 set, CE4-5 clear), fuse bit0=1, PRI errors only 0x22410/0x224fc")
dec114 = pd.decode_dump(REAL, T114_META, REAL_SWEEP, T3)
ok(dec114["reg2004_low_byte"] == 4 and dec114["reg2004_pri_error"] is False and
   dec114["ptop_engine_names"] == ["GRAPHICS", "CE0", "CE1", "CE2", "SEC2", "CE3"] and
   dec114["t3_matches"] == 6 and dec114["nvdec_present"] is False and
   dec114["nvenc_present"] is False and len(dec114["entries"]) == 7,
   "test114 post-devinit dump: 6 PTOP engines + SOFTWARE, NVDEC/NVENC absent (same as test110)")
v114 = pd.build_verdict(dec114, ex114)
ok(v114["state"] == "hardware_video_engines_absent" and
   v114["nvdec_engine_present"] is False and v114["nvenc_engine_present"] is False and
   v114["devinit_done"] is True and v114["pmc_nvdec_clock_bit"] is True and
   v114["pmc_nvenc_clock_bits"] is True and
   v114["ptop_engines"] == ["GRAPHICS", "CE0", "CE1", "CE2", "SEC2", "CE3"],
   "verdict: post-devinit PTOP without video rows => hardware_video_engines_absent "
   "(PMC clock bits 15/18/19 are clock gates, not presence)")
dec_pre2 = pd.decode_dump(REAL, [0x138000A1, 0xBAD0DA00, 0x200036B0, 0], [], T3)
ok(dec_pre2["reg2004_pri_error"] is True and
   dec_pre2["ptop_engine_names"] == dec114["ptop_engine_names"] and
   pd.build_verdict(dec_pre2, pd.decode_extra(PRE_EXTRA))["state"] == "unknown",
   "test113 pre-devinit dump already had the same 6 PTOP rows; PRI-error snapshot verdict is unknown")
ok(pd.build_verdict(dec114, pd.decode_extra(PRE_EXTRA))["state"] == "pre_devinit" and
   pd.build_verdict(dec_pre2, ex114)["state"] == "unknown",
   "verdict needs both a valid 0x2004 read and devinit_done=1 (pre-devinit / PRI error are not SKU verdicts)")
dec_nvdec_v = pd.decode_dump(with_triple(4, 0x8000003E, NVDEC_W, 0x00000001), T114_META, REAL_SWEEP, T3)
v_nvdec = pd.build_verdict(dec_nvdec_v, ex114)
ok(v_nvdec["state"] == "video_engine_present" and v_nvdec["nvdec_engine_present"] is True,
   "verdict flips to video_engine_present when a dtype 0x10 NVDEC triple exists (decoder sensitivity)")

print("RESULT OK" if fail == 0 else "RESULT FAIL")
sys.exit(fail)
