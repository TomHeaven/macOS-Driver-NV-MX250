#!/usr/bin/env python3
"""Build tmp/ppt_pages_probe.ppsx: a slideshow-first copy of the user's deck (never touches the original) with
a small, uniquely coloured marker rectangle on each slide and an automatic slide advance (advTm), so a screen
capture of the marker region yields exact slide-switch times without any UI automation / AppleEvents.

Used by scripts/pages_probe.py to measure full-screen slide-switch latency (TODO 2c.6: PowerPoint page switches
took 2-3 s per page in the early driver builds)."""
import argparse, os, re, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
SRC_DEFAULT = os.path.join(ROOT, "tmp", "ppt_video_barcode.ppsx")
OUT_DEFAULT = os.path.join(TMP, "ppt_pages_probe.ppsx")

# 12 colours far apart in RGB; index = slide number in the rebuilt show.
PALETTE = [
    "FF0000", "00FF00", "0000FF", "FFFF00", "FF00FF", "00FFFF",
    "FF8000", "8000FF", "008000", "800000", "000080", "FF8080",
]

MARKER_SP = (
    '<p:sp><p:nvSpPr><p:cNvPr id="9999" name="nm_marker"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr>'
    '<p:spPr><a:xfrm><a:off x="457200" y="457200"/><a:ext cx="914400" cy="914400"/></a:xfrm>'
    '<a:prstGeom prst="rect"><a:avLst/></a:prstGeom>'
    '<a:solidFill><a:srgbClr val="{color}"/></a:solidFill><a:ln><a:noFill/></a:ln></p:spPr>'
    '<p:txBody><a:bodyPr/><a:lstStyle/><a:p/></p:txBody></p:sp>'
)


def build(src, out, nslides=12, adv_ms=300):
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
    entries_list = re.findall(r'<p:sldId [^>]*/>', m.group(2))
    chosen = []
    for e in entries_list:
        rid = re.search(r'r:id="([^"]+)"', e).group(1)
        fn = target.get(rid)
        if not fn:
            continue
        s = blobs.get("ppt/" + fn, b"").decode("utf-8", "replace")
        if "a:videoFile" in s or "p:video" in s:
            continue   # the embedded video slide
        chosen.append((e, "ppt/" + fn))
        if len(chosen) >= nslides:
            break
    if len(chosen) < 4:
        raise SystemExit("not enough non-video slides in %s" % src)
    new_pres = pres[:m.start(2)] + "".join(e for e, _ in chosen) + pres[m.end(2):]
    modified = {}
    for i, (_, fn) in enumerate(chosen):
        s = blobs[fn].decode("utf-8")
        # Drop slide animations/timings and any existing transition so our auto-advance is the only timer.
        s = re.sub(r'<p:timing>.*?</p:timing>', '', s, flags=re.S)
        s = re.sub(r'<p:transition[^>]*/>', '', s)
        s = re.sub(r'<p:transition[^>]*>.*?</p:transition>', '', s, flags=re.S)
        shape = MARKER_SP.format(color=PALETTE[i % len(PALETTE)])
        if "</p:spTree>" not in s:
            raise SystemExit("%s: no spTree" % fn)
        s = s.replace("</p:spTree>", shape + "</p:spTree>", 1)
        trans = '<p:transition advTm="%d"/>' % adv_ms
        if "</p:clrMapOvr>" in s:
            s = s.replace("</p:clrMapOvr>", "</p:clrMapOvr>" + trans, 1)
        elif "</p:cSld>" in s:
            s = s.replace("</p:cSld>", "</p:cSld>" + trans, 1)
        else:
            raise SystemExit("%s: no cSld" % fn)
        modified[fn] = s.encode("utf-8")
    tmp = out + ".tmp"
    outz = zipfile.ZipFile(tmp, "w")
    for it, data in entries:
        name = it.filename
        if name in modified:
            data = modified[name]
        elif name == "ppt/presentation.xml":
            data = new_pres.encode("utf-8")
        zi = zipfile.ZipInfo(name, date_time=it.date_time)
        zi.compress_type = it.compress_type
        outz.writestr(zi, data, compress_type=it.compress_type)
    outz.close()
    os.replace(tmp, out)
    print("wrote %s (%d slides, advTm=%d ms, %d bytes)" % (out, len(chosen), adv_ms, os.path.getsize(out)))
    return len(chosen)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC_DEFAULT)
    ap.add_argument("--out", default=OUT_DEFAULT)
    ap.add_argument("--slides", type=int, default=12)
    ap.add_argument("--adv-ms", type=int, default=300)
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()
    if a.force or not os.path.exists(a.out):
        build(a.src, a.out, a.slides, a.adv_ms)
    else:
        print("exists", a.out)
