#!/usr/bin/env python3
"""Build a slideshow-first auto-advancing copy of a PPTX deck (never touches the original).

Every slide keeps its real content (all shapes, pictures, media placeholders, layouts, masters) but:
  * slide animations/timings and any existing transition are removed, and an automatic advance
    `<p:transition advTm="..."/>` is added so PowerPoint steps through the whole deck without any UI input;
  * a small 6-bit marker strip (black board + 6 black/white cells, LSB first) encoding the 1-based slide number
    is appended on top of the slide's shape tree, so scripts/deck_slideshow_probe.py can identify every displayed
    slide from a tiny screen-capture rectangle;
  * the package content type is switched from presentation.main+xml to slideshow.main+xml (so PowerPoint opens
    it directly in full-screen slideshow mode, like a .ppsx).

A sidecar <out>.meta.json records the slide count, advance interval and marker geometry for the probe.

Used by scripts/pptx45_regression_test.sh to play the user's 45-slide deck end to end under NVMTL/NVK."""
import argparse, json, os, re, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
SRC_DEFAULT = os.path.join(ROOT, "test", "01 数据结构与算法绪论_02.pptx")
OUT_DEFAULT = os.path.join(TMP, "ppt_deck45_autoplay.ppsx")

SLIDE_W_EMU = 12192000
SLIDE_H_EMU = 6858000
# Marker geometry in slide inches (top-left corner of a 16:9 slide).
BOARD_X, BOARD_Y, BOARD_W, BOARD_H = 0.30, 0.26, 0.72, 0.20
CELL_X0, CELL_PITCH, CELL_W, CELL_Y, CELL_H = 0.34, 0.10, 0.09, 0.315, 0.09
BITS = 6   # supports up to 63 slides

SHAPE_SP = (
    '<p:sp><p:nvSpPr><p:cNvPr id="{id}" name="{name}"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>'
    '<p:spPr><a:xfrm><a:off x="{x}" y="{y}"/><a:ext cx="{cx}" cy="{cy}"/></a:xfrm>'
    '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>'
    '<a:solidFill><a:srgbClr val="{color}"/></a:solidFill><a:ln><a:noFill/></a:ln></p:spPr>'
    '<p:txBody><a:bodyPr/><a:lstStyle/><a:p/></p:txBody></p:sp>'
)


def _emu(inches):
    return int(round(inches * 914400))


def marker_shapes(code):
    """Black board + 6 cells; bit k of code = (code >> k) & 1, white for 1, black for 0."""
    out = [SHAPE_SP.format(id=61001, name="nm_board", x=_emu(BOARD_X), y=_emu(BOARD_Y),
                           cx=_emu(BOARD_W), cy=_emu(BOARD_H), color="000000")]
    for k in range(BITS):
        color = "FFFFFF" if ((code >> k) & 1) else "000000"
        out.append(SHAPE_SP.format(id=61002 + k, name="nm_bit%d" % k,
                                   x=_emu(CELL_X0 + k * CELL_PITCH), y=_emu(CELL_Y),
                                   cx=_emu(CELL_W), cy=_emu(CELL_H), color=color))
    return "".join(out)


def parse_only(spec, total):
    """'15-20,25' -> sorted 1-based slide numbers within 1..total."""
    out = []
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a, b = part.split("-", 1)
            out.extend(range(int(a), int(b) + 1))
        else:
            out.append(int(part))
    out = [n for n in out if 1 <= n <= total]
    if not out:
        raise SystemExit("--only selected no slides")
    return out


def build(src, out, adv_ms=2000, only=None):
    if not os.path.isfile(src):
        raise SystemExit("source deck missing: %s" % src)
    z = zipfile.ZipFile(src)
    entries = [(it, z.read(it.filename)) for it in z.infolist()]
    z.close()
    blobs = {it.filename: data for it, data in entries}
    rels = blobs["ppt/_rels/presentation.xml.rels"].decode("utf-8")
    target = dict(re.findall(r'Id="([^"]+)"[^>]*Target="(slides/[^"]+)"', rels))
    pres = blobs["ppt/presentation.xml"].decode("utf-8")
    m = re.search(r'(<p:sldIdLst>)(.*?)(</p:sldIdLst>)', pres, re.S)
    if not m:
        raise SystemExit("presentation.xml: no sldIdLst")
    sld_ids = re.findall(r'<p:sldId [^>]*/>', m.group(2))
    all_slides = []
    for e in sld_ids:
        rid = re.search(r'r:id="([^"]+)"', e).group(1)
        fn = target.get(rid)
        if not fn or ("ppt/" + fn) not in blobs:
            raise SystemExit("cannot resolve slide target for %s" % rid)
        all_slides.append((e, "ppt/" + fn))
    total = len(all_slides)
    if total < 1:
        raise SystemExit("no slides in %s" % src)
    if total > (1 << BITS) - 1:
        raise SystemExit("deck has %d slides; marker supports at most %d" % (total, (1 << BITS) - 1))
    if only:
        wanted = set(parse_only(only, total))
        chosen = [(e, fn) for i, (e, fn) in enumerate(all_slides, 1) if i in wanted]
        expected = [i for i in range(1, total + 1) if i in wanted]
        new_pres = pres[:m.start(2)] + "".join(e for e, _ in chosen) + pres[m.end(2):]
    else:
        chosen = all_slides
        expected = list(range(1, total + 1))
        new_pres = None
    n = len(chosen)

    modified = {}
    for i, (_, fn) in enumerate(chosen):
        code = expected[i]   # marker keeps the original 1-based slide number
        s = blobs[fn].decode("utf-8")
        # Remove animations/timings and existing transitions so our auto-advance is the only timer.
        s = re.sub(r'<p:timing>.*?</p:timing>', '', s, flags=re.S)
        s = re.sub(r'<p:transition[^>]*/>', '', s)
        s = re.sub(r'<p:transition[^>]*>.*?</p:transition>', '', s, flags=re.S)
        if s.count("</p:spTree>") != 1:
            raise SystemExit("%s: expected exactly one </p:spTree>" % fn)
        s = s.replace("</p:spTree>", marker_shapes(code) + "</p:spTree>", 1)
        trans = '<p:transition advTm="%d"/>' % adv_ms
        if "</p:clrMapOvr>" in s:
            s = s.replace("</p:clrMapOvr>", "</p:clrMapOvr>" + trans, 1)
        elif "</p:cSld>" in s:
            s = s.replace("</p:cSld>", "</p:cSld>" + trans, 1)
        else:
            raise SystemExit("%s: neither clrMapOvr nor cSld found" % fn)
        modified[fn] = s.encode("utf-8")
    if new_pres is not None:
        modified["ppt/presentation.xml"] = new_pres.encode("utf-8")

    ct = blobs["[Content_Types].xml"].decode("utf-8")
    old_ct = "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"
    new_ct = "application/vnd.openxmlformats-officedocument.presentationml.slideshow.main+xml"
    if old_ct in ct:
        ct = ct.replace(old_ct, new_ct)
        modified["[Content_Types].xml"] = ct.encode("utf-8")
    elif new_ct not in ct:
        raise SystemExit("[Content_Types].xml: presentation main content type not found")

    tmp = out + ".tmp"
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    outz = zipfile.ZipFile(tmp, "w")
    for it, data in entries:
        name = it.filename
        if name in modified:
            data = modified[name]
        zi = zipfile.ZipInfo(name, date_time=it.date_time)
        zi.compress_type = it.compress_type
        outz.writestr(zi, data, compress_type=it.compress_type)
    outz.close()
    os.replace(tmp, out)
    meta = {
        "src": os.path.abspath(src), "out": os.path.abspath(out), "slides": n, "adv_ms": adv_ms,
        "expected": expected, "all_slides": total,
        "slide_w_emu": SLIDE_W_EMU, "slide_h_emu": SLIDE_H_EMU, "bits": BITS,
        "board": [BOARD_X, BOARD_Y, BOARD_W, BOARD_H],
        "cells": {"x0": CELL_X0, "pitch": CELL_PITCH, "w": CELL_W, "y": CELL_Y, "h": CELL_H},
    }
    with open(out + ".meta.json", "w") as f:
        json.dump(meta, f, indent=1)
    print("wrote %s (%d slides%s, advTm=%d ms, %d bytes)" % (out, n, " of %d" % total if n != total else "", adv_ms, os.path.getsize(out)))
    return meta


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC_DEFAULT)
    ap.add_argument("--out", default=OUT_DEFAULT)
    ap.add_argument("--adv-ms", type=int, default=2000)
    ap.add_argument("--only", default=None, help="comma/range list of 1-based slides (diagnostics)")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()
    if a.force or not os.path.exists(a.out):
        build(a.src, a.out, a.adv_ms, a.only)
    else:
        print("exists", a.out)
