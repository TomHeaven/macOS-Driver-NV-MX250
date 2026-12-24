#!/usr/bin/env python3
"""Build tmp/ppt_video_barcode.ppsx: a slideshow-first copy of the user's PPTX whose embedded media1.mp4 is the
frame-barcoded test video (never touches the original file)."""
import argparse, os, re, subprocess, sys, zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP = os.path.join(ROOT, "tmp")
SRC_DEFAULT = os.path.join(ROOT, "test", "01 数据结构与算法绪论_02.pptx")
MP4 = os.path.join(TMP, "framecoded.mp4")
PPSX = os.path.join(TMP, "ppt_video_barcode.ppsx")
SWIFT_SRC = os.path.join(ROOT, "scripts", "make_framecoded_video.swift")
SWIFT_BIN = os.path.join(TMP, "make_framecoded_video")

def ensure_mp4():
    if not os.path.exists(SWIFT_BIN) or os.path.getmtime(SWIFT_BIN) < os.path.getmtime(SWIFT_SRC):
        subprocess.run(["swiftc", "-O", "-o", SWIFT_BIN, SWIFT_SRC], check=True)
    if not os.path.exists(MP4):
        subprocess.run([SWIFT_BIN, MP4], check=True)

SHOWPR_BROWSE = ('<p:showPr loop="0" showNarration="0" showAnimation="1" useTimings="1" showScrollbar="1">'
                 '<p:browse showScrollbar="1"/></p:showPr>')


def build(src_pptx, mp4=None, out=None, windowed=False):
    mp4 = mp4 or MP4
    out = out or PPSX
    if mp4 == MP4:
        ensure_mp4()
    elif not os.path.exists(mp4):
        raise SystemExit("mp4 not found: %s" % mp4)
    z = zipfile.ZipFile(src_pptx)
    entries = [(it, z.read(it.filename)) for it in z.infolist()]
    z.close()
    rels = None
    for it, data in entries:
        if it.filename == "ppt/_rels/presentation.xml.rels":
            rels = data.decode("utf-8")
    if rels is None:
        raise SystemExit("no presentation rels in %s" % src_pptx)
    m = re.search(r'Id="([^"]+)"[^>]*Target="slides/slide2\.xml"', rels)
    if not m:
        raise SystemExit("slide2 relationship not found")
    rId2 = m.group(1)
    tmp = out + ".tmp"
    zout = zipfile.ZipFile(tmp, "w")
    for it, data in entries:
        name = it.filename
        if name == "[Content_Types].xml":
            s = data.decode("utf-8")
            s = s.replace("presentationml.presentation.main+xml", "presentationml.slideshow.main+xml")
            data = s.encode("utf-8")
        elif name == "ppt/presentation.xml":
            s = data.decode("utf-8")
            ml = re.search(r'(<p:sldIdLst>)(.*?)(</p:sldIdLst>)', s, re.S)
            es = re.findall(r'<p:sldId [^>]*/>', ml.group(2))
            vid = [e for e in es if ('r:id="%s"' % rId2) in e]
            if len(vid) != 1:
                raise SystemExit("slide2 sldId for %s not found" % rId2)
            es.remove(vid[0]); es.insert(0, vid[0])
            s = s[:ml.start()] + ml.group(1) + "".join(es) + ml.group(3) + s[ml.end():]
            data = s.encode("utf-8")
        elif name == "ppt/slides/slide2.xml":
            s = data.decode("utf-8")
            if s.count('delay="indefinite"') < 1:
                raise SystemExit("slide2.xml: no delay=indefinite found")
            s = s.replace('delay="indefinite"', 'delay="0"')
            data = s.encode("utf-8")
        elif name == "ppt/media/media1.mp4":
            data = open(mp4, "rb").read()
            zi = zipfile.ZipInfo(name, date_time=it.date_time)
            zout.writestr(zi, data, compress_type=zipfile.ZIP_STORED)
            continue
        elif windowed and name == "ppt/presProps.xml":
            s = data.decode("utf-8")
            if "<p:showPr" not in s:
                # "Browsed by an individual (window)" slideshow: opens in a normal non-fullscreen window instead of
                # filling the display, so the same autoplay deck exercises the windowed (non-fullscreen) frame path.
                for anchor in ("<p:clrMru", "<p:extLst", "</p:presentationPr>"):
                    if anchor in s:
                        i = s.index(anchor)
                        s = s[:i] + SHOWPR_BROWSE + s[i:]
                        break
            data = s.encode("utf-8")
        zi = zipfile.ZipInfo(name, date_time=it.date_time)
        zi.compress_type = it.compress_type
        zout.writestr(zi, data, compress_type=it.compress_type)
    zout.close()
    os.replace(tmp, out)
    print("wrote %s (%d bytes)" % (out, os.path.getsize(out)))

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", default=SRC_DEFAULT)
    ap.add_argument("--mp4", default=MP4, help="embedded video to swap in (default tmp/framecoded.mp4)")
    ap.add_argument("--out", default=PPSX, help="output ppsx (default tmp/ppt_video_barcode.ppsx)")
    ap.add_argument("--windowed", action="store_true",
                    help="use the 'browsed by an individual (window)' show type so the deck opens in a non-fullscreen window")
    ap.add_argument("--force", action="store_true")
    a = ap.parse_args()
    if a.force or a.out != PPSX or not os.path.exists(a.out):
        build(a.src, a.mp4, a.out, windowed=a.windowed)
    else:
        print("exists", a.out)
