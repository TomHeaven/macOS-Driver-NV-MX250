#!/usr/bin/env python3
"""Decode the RM nvlog dump ("nvrm-nvlog: <base64>") from a kernel log.

The dump is produced by the patched nvlogDumpToKernelLog call (scripts/patch_resman_nvlog.py).  The
binary blob (16800 bytes for the 8 KiB NV_RMNvLog config) is printed as several base64 streams, each
terminated by '=' padding, interleaved with the kprintf/IOLog prefix of every line.

Layout of the blob:
  * header area, then buffers identified by the 4-byte tag b"1prt" / b"2prt"
  * buffer struct at tag offset O: tag[4], flags u32 (0xB0 = ring, 0xB2 = ...), pos u32 (bytes of
    records written at the start of the ring), 8 zero bytes, one 8-byte pointer value (the first
    record's first arg pair), then records start at O + 0x14.
  * record: [n args u32][ts_hi u32][ts_lo u32][desc1 u32][desc2 u32]
      n      = number of args, also encoded in desc2 bits 18..29
      desc1  = 0xA0000000 | (module/file id & 0xffffff)
      desc2  = 0xC0000000 | (n << 18) | (line id & 0x3ffff)
    size = (n + 4) * 4 bytes.

Usage:
  python3 scripts/decode_nvlog.py <kernel_log.txt> [--all] [--raw out.bin] [--max N]
"""
import base64
import re
import struct
import sys

B64 = re.compile(r'[A-Za-z0-9+/=]+')


def extract_blob(text):
    """Collect the base64 of all nvrm-nvlog lines and decode the '='-padded chunks."""
    chunks = []
    cur = []
    for line in text.splitlines():
        if 'nvrm-nvlog' not in line:
            continue
        payload = line.rsplit('nvrm-nvlog', 1)[1]
        m = re.search(r'[A-Za-z0-9+/=]+', payload)
        if not m:
            # the base64 may be on the same line after the colon, possibly with spaces stripped
            m = re.search(r'[A-Za-z0-9+/=]+', payload.replace(':', ' '))
        if not m:
            continue
        token = ''.join(B64.findall(payload))
        # a token may contain multiple '='-terminated streams if logger merged lines
        for part in token.split('='):
            if not part:
                continue
            cur.append(part)
            # cannot know if '=' belonged here unless token had '='; fall through
        # simpler: rebuild the raw base64 stream and re-split globally below
        chunks.append(token)
    stream = ''.join(chunks)
    out = bytearray()
    seg = []
    for ch in stream:
        if ch == '=':
            if seg:
                s = ''.join(seg)
                # pad to multiple of 4
                s += '=' * ((4 - len(s) % 4) % 4)
                out += base64.b64decode(s)
                seg = []
        else:
            seg.append(ch)
    if seg:
        s = ''.join(seg)
        s += '=' * ((4 - len(s) % 4) % 4)
        out += base64.b64decode(s)
    return bytes(out)


def parse_records(d, start, pos):
    recs = []
    off = start
    end = start + pos
    while off + 16 <= end:
        found = None
        for n in range(0, 32):
            if off + (n + 4) * 4 > end:
                break
            ts_hi, ts_lo, desc1, desc2 = struct.unpack_from('<IIII', d, off + n * 4)
            if (desc1 >> 28) == 0xA and (desc2 >> 30) == 3 and ((desc2 >> 18) & 0xfff) == n:
                args = list(struct.unpack_from('<%dI' % n, d, off))
                found = (n, ts_hi, ts_lo, desc1 & 0xffffff, desc2 & 0x3ffff, args)
                break
        if not found:
            recs.append(('?', off, d[off:off + 32].hex()))
            break
        recs.append(found)
        off += (found[0] + 4) * 4
    return recs, off


HEADER_MAGIC = b'\x0b\x00\x00\x00\x00\x04\x08\x00\x08\x01\x04\x02'


def split_dumps(blob):
    """One doDriverIO call = one dump = a 352-byte header starting with HEADER_MAGIC,
    followed by the tagged buffers.  Split concatenated dumps on the header magic."""
    starts = []
    i = 0
    while True:
        j = blob.find(HEADER_MAGIC, i)
        if j < 0:
            break
        starts.append(j)
        i = j + 1
    if not starts:
        return [blob]
    if starts[0] != 0:
        starts[0] = 0
    dumps = []
    for k, s in enumerate(starts):
        e = starts[k + 1] if k + 1 < len(starts) else len(blob)
        dumps.append(blob[s:e])
    return dumps


def dump_buffer(blob, tag, label, show_all, seen, maxn):
    O = blob.find(tag)
    if O < 0:
        print('%s: buffer %s not found' % (label, tag.decode()))
        return
    flags, pos = struct.unpack_from('<II', blob, O + 4)
    print('== %s %s at %#x flags %#x pos %#x (%d bytes of records)' % (label, tag.decode(), O, flags, pos, pos))
    recs, used = parse_records(blob, O + 0x14, pos)
    print('   records: %d, consumed %d of %d' % (len(recs), used - (O + 0x14), pos))
    key = blob[O + 0x14:O + 0x14 + pos]
    if not show_all and key in seen:
        print('   (same record content as a previous buffer, skipped)')
        return
    seen.add(key)
    n = 0
    for r in recs:
        if r[0] == '?':
            print('  [%2d] undecoded at %#x: %s' % (n, r[1], r[2]))
            n += 1
            continue
        cnt, ts_hi, ts_lo, fid, lid, a = r
        print('  [%3d] %06x:%-5x n=%d ts=%08x:%08x args=%s' % (
            n, fid, lid, cnt, ts_hi, ts_lo, ' '.join('%08x' % x for x in a)))
        n += 1
        if maxn and n >= maxn:
            break


def main():
    args = sys.argv[1:]
    if not args:
        print(__doc__)
        sys.exit(1)
    path = args[0]
    show_all = '--all' in args
    maxn = None
    raw_out = None
    if '--max' in args:
        maxn = int(args[args.index('--max') + 1])
    if '--raw' in args:
        raw_out = args[args.index('--raw') + 1]
    text = open(path, 'r', errors='replace').read()
    blob = extract_blob(text)
    print('decoded blob: %d bytes' % len(blob))
    if raw_out:
        open(raw_out, 'wb').write(blob)
    dumps = split_dumps(blob)
    print('dumps found: %d' % len(dumps))
    seen = set()
    for di, d in enumerate(dumps):
        label = 'dump#%d' % di
        for tag in (b'1prt', b'2prt'):
            dump_buffer(d, tag, label, show_all, seen, maxn)


if __name__ == '__main__':
    main()
