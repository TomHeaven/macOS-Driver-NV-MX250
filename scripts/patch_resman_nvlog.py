#!/usr/bin/env python3
"""Diagnostic patches for NVDAResmanWeb.kext: dump the RM's DBG log to the kernel log on a failure.

Background (test #8, 2026-12-21): NVDAResmanWeb's RM print log (ring buffer enabled through the
NV_RMNvLog NVRAM override) is written as binary records and only ever printed to the kernel log
(base64 lines "nvrm-nvlog: ...") by nvlogDumpToKernelLog() at 0x2c6b3, which in this build is
only reachable from the RMDumpNvLog hook inside doDriverIO (needs a working NVDA user client).
The dump function is therefore called from a small code cave placed over the unused __cstring
string "NvAPI Test Success!" (0x2eeae5, __TEXT is r-x).  The kext is re-signed ad hoc.

Modes:

  (default) rmstart - test #9: dump when NVDA::InsertNode()'s rmStart failure block runs.
    Rewrites the string load at 0x143c ("NVDA::rmStart failed\n") into a call to the cave:

        e8 rel32          call 0x2c6b3      ; nvlogDumpToKernelLog() -> kprintf+IOLog base64
        4c 8d 35 rel32    lea  r14, [msg]   ; "NVDA::rmStart failed\n"
        c3                ret

  --dodriverio - test #11: dump at every exit of NVDA::doDriverIO() (0x1d7c).
    IONDRVFramebuffer::checkDriver() (Sequoia IONDRVSupport 0x14a322f6) calls the virtual
    doDriverIO(0, [this+0x1d8], 0x87, 4); NVDA overrides it at vptr+0xaf0 (0x1d7c).  Test #10's
    "NVDA,Display-X: Not usable" means checkDriver's first doDriverIO returned nonzero (test #11
    crash registers showed 0xffffffed, the RM dispatcher failure code in NVDA::doDriverIO).
    The single function epilogue at 0x2153 is:

        44 89 f0          movl %r14d, %eax     ; r14d = return value (every exit jumps here)
        48 83 c4 58       addq $0x58, %rsp
        5b 41 5c ...      pops / retq

    It is replaced by a jump to the cave (7 bytes -> jmp + 2 nops, no return address pushed, so
    rsp stays 16-byte aligned).  The cave calls the dump directly, restores eax = r14d, does the
    original addq and jumps to the original pops at 0x215a:

        e8 rel32          call 0x2c6b3      ; nvlogDumpToKernelLog()
        44 89 f0          movl %r14d, %eax
        48 83 c4 58       addq $0x58, %rsp
        e9 rel32          jmp  0x215a       ; pop rbx / pop r12..r15 / pop rbp / retq

    (First attempt at test #11 used `call cave` + jump back to 0x2156: that left the call's
    return address on the stack, skipped the addq and jumped into the middle of the rel32 ->
    kernel page fault at doDriverIO+0x3da.)

Usage (needs root to write /Library/Extensions; then rebuild the AuxKC and reboot the USB EFI):
    sudo python3 scripts/patch_resman_nvlog.py [--dodriverio]
    sudo bash scripts/rebuild_auxkc.sh
    sudo python3 scripts/patch_resman_nvlog.py --restore     # undo the binary patch
"""
import hashlib
import os
import shutil
import struct
import subprocess
import sys

DEFAULT_KEXT = '/Library/Extensions/NVDAResmanWeb.kext'
BIN_REL = 'Contents/MacOS/NVDAResmanWeb'
BACKUP_SUFFIX = '.nvlogpatch-orig'

# original binary (NVIDIA 387.10.10.10.40.140, ad-hoc signed by legacyrm_build.sh)
ORIG_SHA = '44c9b457ba0d5c81ce60b5013df67324fe74ee869277626c7ea52106d31d1267'

DUMP_FN = 0x2c6b3           # nvlogDumpToKernelLog wrapper
CAVE_ADDR = 0x2eeae5        # "NvAPI Test Success!\0" (19 bytes, __cstring, __TEXT r-x)
CAVE_ORIG = b'NvAPI Test Success!\x00'

# --- mode rmstart (test #9) ---
CALL_SITE = 0x143c          # leaq r14, [rip+disp32]  ("NVDA::rmStart failed\n")
ORIG_LEAQ = bytes.fromhex('4c8d357bd42d00')
MSG_ADDR = 0x2de8be         # "NVDA::rmStart failed\n"

# --- mode dodriverio (test #11) ---
DOIO_SITE = 0x2153          # movl %r14d,%eax ; addq $0x58,%rsp (7 bytes, doDriverIO epilogue)
DOIO_ORIG = bytes.fromhex('4489f04883c458')
DOIO_RESUME = 0x215a        # original popq %rbx (after addq $0x58,%rsp)


def die(msg):
    print('STOP:', msg, file=sys.stderr)
    sys.exit(1)


def sha256_bytes(b):
    return hashlib.sha256(b).hexdigest()


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def rel32(target, next_insn):
    return struct.pack('<i', target - next_insn)


def build_patch(mode):
    """Return (site_addr, site_orig, site_new, cave_new) for the given mode."""
    if mode == 'rmstart':
        shellcode = (
            b'\xe8' + rel32(DUMP_FN, CAVE_ADDR + 5)
            + b'\x4c\x8d\x35' + rel32(MSG_ADDR, CAVE_ADDR + 12)
            + b'\xc3'
        )
        assert len(shellcode) <= len(CAVE_ORIG), len(shellcode)
        cave_new = shellcode + b'\x00' * (len(CAVE_ORIG) - len(shellcode))
        site_new = b'\xe8' + rel32(CAVE_ADDR, CALL_SITE + 5) + b'\x90\x90'
        assert len(site_new) == len(ORIG_LEAQ)
        return CALL_SITE, ORIG_LEAQ, site_new, cave_new
    if mode == 'dodriverio':
        a = CAVE_ADDR
        shellcode = (
            b'\xe8' + rel32(DUMP_FN, a + 5)              # call nvlogDumpToKernelLog
            + b'\x44\x89\xf0'                            # movl %r14d, %eax
            + b'\x48\x83\xc4\x58'                        # addq $0x58, %rsp
            + b'\xe9' + rel32(DOIO_RESUME, a + 17)       # jmp 0x215a (pops + retq)
        )
        assert len(shellcode) == 17, len(shellcode)
        cave_new = shellcode + b'\x00' * (len(CAVE_ORIG) - len(shellcode))
        site_new = b'\xe9' + rel32(CAVE_ADDR, DOIO_SITE + 5) + b'\x90\x90'
        assert len(site_new) == len(DOIO_ORIG)
        return DOIO_SITE, DOIO_ORIG, site_new, cave_new
    die('unknown mode: ' + mode)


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
    args = [a for a in sys.argv[1:]]
    do_restore = '--restore' in args
    mode = 'dodriverio' if '--dodriverio' in args else 'rmstart'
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
    site_addr, site_orig, site_new, cave_new = build_patch(mode)
    patched = bytearray(d)
    patched[site_addr:site_addr + len(site_new)] = site_new
    patched[CAVE_ADDR:CAVE_ADDR + len(cave_new)] = cave_new
    patched_sha = sha256_bytes(bytes(patched))

    if cur_sha == patched_sha:
        print('already patched (%s):' % mode, binary, cur_sha)
        return
    if cur_sha != ORIG_SHA:
        die('unexpected binary sha256 %s (expected original %s or this mode\'s patch; '
            'run --restore first if another patch is applied)' % (cur_sha, ORIG_SHA))
    if bytes(d[site_addr:site_addr + len(site_orig)]) != site_orig:
        die('bytes at 0x%x differ from expected original' % site_addr)
    if bytes(d[CAVE_ADDR:CAVE_ADDR + len(CAVE_ORIG)]) != CAVE_ORIG:
        die('cave bytes at 0x%x differ from expected string' % CAVE_ADDR)

    # backup the whole original bundle once
    backup = kext + BACKUP_SUFFIX
    if not os.path.isdir(backup):
        shutil.copytree(kext, backup, symlinks=True)
        print('backup:', backup)

    with open(binary, 'wb') as f:
        f.write(bytes(patched))
    os.chmod(binary, 0o755)
    sign(kext)
    print('patched (%s):' % mode, binary)
    print('  sha256', cur_sha, '->', patched_sha)
    print('  cave   ', hex(CAVE_ADDR), cave_new.hex())
    print('  site   ', hex(site_addr), site_new.hex())
    print('now rebuild the AuxKC: sudo bash scripts/rebuild_auxkc.sh')
    print('then reboot the USB EFI (config with NV_RMNvLog = "0xC00008B0")')


if __name__ == '__main__':
    main()
