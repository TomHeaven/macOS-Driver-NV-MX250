#!/usr/bin/env python3
"""Force the GP100 HAL display-fuse query (fuse option 0xff000077) to report display present.

Background (test #11b, 2026-12-22): NVDAResmanWeb's RM answers NvRmAlloc(class 0x73 =
NV04_DISPLAY_COMMON) with NV_ERR_INVALID_CLASS (0x22).  That class is only exposed when the GPU's
display engine is considered present.  In the 387 RM/HAL the display-fuse fuse bit is read by the
GP100 HAL fuse interface:

  * fuse interface slot +0x60 (fuseGetDispState, 0x106ed8) calls slot +0x40 with option 0xff000077
    and returns out = (result == 0)
  * slot +0x40 (0x107534 / 0x107770, all modules 0x37..0x3d) -> 0x106f2c -> 0x106b66
  * 0x106b66 option 0xff000077 -> 0x106d15: esi = 0x21c04, r14d = 1, read via interface +0x210,
    andl (reg & 1), out = that value; register 0x21c04 bit0 = 1 means display fused off
    (NV_FUSE_STATUS_OPT_DISPLAY, BAR0+0x21c04; cf. nouveau's drm-nouveau-bios-specify-correct-
    display-fuse-register and nvdriver's class_db.rs).

Patch (7 bytes at 0x106d15, the option 0xff000077 case only):
    be 04 1c 02 00 eb 0c     movl $0x21c04,%esi ; jmp 0x106d28
    -> 45 31 f6 eb 28 90 90  xorl %r14d,%r14d ; jmp 0x106d42 ; nop ; nop
At 0x106d42 the original code stores r14d to *out (r15), sets ebx=0 and returns 0.  No other fuse
option is affected (options 0xff00006e..0xff000077 share the switch tables at 0x106c50/0x106c6c,
but only entry 9 / 0x106d15 is rewritten).

Restore with --restore (needs the backup made on first apply, <kext>.dispfuse-orig).
"""
import hashlib
import os
import shutil
import struct
import subprocess
import sys

DEFAULT_KEXT = '/Library/Extensions/NVDAGP100HalWeb.kext'
BIN_REL = 'Contents/MacOS/NVDAGP100HalWeb'
BACKUP_SUFFIX = '.dispfuse-orig'

# original GP100 HAL of the 387.10.10.10.40.140 legacyrm kit (ad-hoc signed)
ORIG_SHA = '64ff452cc0b04feee24a082c42988b69ae7816f4acc08db63cde8f6fe6eda1d4'

SITE = 0x106d15
ORIG = bytes.fromhex('be041c0200eb0c')
NEW = bytes.fromhex('4531f6eb289090')  # xorl %r14d,%r14d ; jmp 0x106d42 ; nop ; nop
TARGET = 0x106d42                     # movl %r14d,(%r15)


def die(msg):
    print('STOP:', msg, file=sys.stderr)
    sys.exit(1)


def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def sign(kext):
    r = subprocess.run(['codesign', '--force', '-s', '-', kext], capture_output=True, text=True)
    if r.returncode != 0:
        die('codesign failed: ' + (r.stderr or r.stdout).strip())
    r = subprocess.run(['codesign', '--verify', '--strict', kext], capture_output=True, text=True)
    if r.returncode != 0:
        die('codesign verify failed: ' + (r.stderr or r.stdout).strip())


def restore(kext):
    backup = kext + BACKUP_SUFFIX
    if not os.path.isdir(backup):
        die('no backup at ' + backup)
    if os.path.isdir(kext):
        shutil.rmtree(kext)
    shutil.copytree(backup, kext, symlinks=True)
    print('restored', kext, 'from', backup)


def main():
    args = sys.argv[1:]
    do_restore = '--restore' in args
    pos = [a for a in args if not a.startswith('-')]
    kext = pos[0] if pos else DEFAULT_KEXT
    if not os.path.isdir(kext):
        die('kext not found: ' + kext)
    if do_restore:
        restore(kext)
        print('now rebuild the AuxKC: sudo bash scripts/rebuild_auxkc.sh')
        return

    binary = os.path.join(kext, BIN_REL)
    if not os.path.isfile(binary):
        die('binary not found: ' + binary)
    with open(binary, 'rb') as f:
        d = bytearray(f.read())
    cur_sha = sha256_bytes(bytes(d))
    if cur_sha != ORIG_SHA:
        if bytes(d[SITE:SITE + len(NEW)]) == NEW and cur_sha != ORIG_SHA:
            print('already patched:', binary, cur_sha)
            return
        die('unexpected binary sha256 %s (expected original %s; use --restore if another patch is applied)'
            % (cur_sha, ORIG_SHA))
    if bytes(d[SITE:SITE + len(ORIG)]) != ORIG:
        die('bytes at 0x%x differ from expected original' % SITE)
    # sanity: 0x106d42 must be the store of r14d to (r15)
    if bytes(d[TARGET:TARGET + 3]) != bytes.fromhex('458937'):
        die('unexpected bytes at 0x%x' % TARGET)

    patched = bytearray(d)
    patched[SITE:SITE + len(NEW)] = NEW
    patched_sha = sha256_bytes(bytes(patched))

    backup = kext + BACKUP_SUFFIX
    if not os.path.isdir(backup):
        shutil.copytree(kext, backup, symlinks=True)
        print('backup:', backup)

    with open(binary, 'wb') as f:
        f.write(bytes(patched))
    os.chmod(binary, 0o755)
    sign(kext)
    print('patched:', binary)
    print('  sha256', cur_sha, '->', patched_sha)
    print('  site  ', hex(SITE), ORIG.hex(), '->', NEW.hex())
    print('  vaddr ', hex(SITE), '->', hex(TARGET), '(short jmp from 0x%x, rel8 0x28)' % (SITE + 3))
    print('now rebuild the AuxKC: sudo bash scripts/rebuild_auxkc.sh')


if __name__ == '__main__':
    main()
