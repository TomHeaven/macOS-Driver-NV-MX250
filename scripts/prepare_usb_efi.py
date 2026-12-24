#!/usr/bin/env python3
"""Prepare a USB-test OpenCore EFI folder for the NVIDIA legacy-RM (Maxwell/Pascal) kernel test.

Reads a source EFI (default: ~/sys/EFI_USB_new/EFI, the verified working Sequoia USB EFI), copies it to
<dest>/EFI and applies ONLY the changes needed for the dGPU legacy-RM test:

  * ACPI: disable SSDT-dGPU-Off.aml (so the dGPU is not powered off on Darwin)
  * DeviceProperties: remove 'disable-external-gpu' from the iGPU (PciRoot(0x0)/Pci(0x2,0x0))
  * NVRAM boot-args: append 'nvda_drv_vrl=1 gfxrst=4 keepsyms=1 debug=0x100'
  * NVRAM csr-active-config: 0x0A43 (NullMoth's tested value for unsigned kexts)
  * Kernel -> Add: the 5 NVIDIA legacy-RM kexts (staged with NVDARequiredOS = "");
    default (test #5): only NVDAStartupWeb is enabled. NVDAResmanWeb (and therefore the HALs /
    NVRMLegacy) cannot be linked by OpenCore's Boot-KC prelink linker: its dependencies
    IOGraphicsFamily, IONDRVSupport and AppleGraphicsDeviceControl live in
    SystemKernelExtensions.kc, which OpenCore never sees (test #3 DEBUG log: 'Dependency ... was
    not found' -> 'Vtable patching failed' -> Invalid Parameter).
    --auxkc (test #6, AuxKC / method B): ALL 5 NVIDIA entries are disabled; the kexts are loaded
    from the auxiliary kernel collection (install-legacyrm-15.sh) instead.
  * Misc -> Debug: Target 0x41 (file log only, RELEASE OpenCore records WARN/ERROR only) and
    LogModules +OC,OCAK,OCMCO; the source EFI's fast release OpenCore.efi is kept (NOT the DEBUG one)
  * copies the 5 kexts into OC/Kexts

Nothing in the source EFI or the running system is modified. AirportItlwm.kext stays enabled (WiFi).
"""
import os, shutil, plistlib, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
AUXKC_MODE = '--auxkc' in sys.argv
POS_ARGS = [a for a in sys.argv[1:] if not a.startswith('--')]
SRC_EFI = os.environ.get('SRC_EFI', os.path.expanduser('~/sys/EFI_USB_new/EFI'))
DST_EFI = POS_ARGS[0] if len(POS_ARGS) > 0 else os.path.join(ROOT, 'dist', 'USB_EFI_Nvidia_test', 'EFI')
KEXTS_SRC = POS_ARGS[1] if len(POS_ARGS) > 1 else os.path.join(ROOT, 'dist', 'usb-efi', 'Kexts')
KEXTS = ['NVDAStartupWeb', 'NVDAResmanWeb', 'NVDAGM100HalWeb', 'NVDAGP100HalWeb', 'NVRMLegacy']
# Only NVDAStartupWeb links in OpenCore's Boot-KC prelink view (its deps IOPCIFamily etc. are in Boot KC).
# NVDAResmanWeb needs SystemKernelExtensions.kc kexts (IOGraphicsFamily/IONDRVSupport/AppleGraphicsDeviceControl)
# and fails with "Vtable patching failed" -> Invalid Parameter; the HALs and NVRMLegacy depend on it.
# --auxkc: kexts are loaded from the AuxKC instead, so inject none of them via OpenCore.
ENABLED_KEXTS = set() if AUXKC_MODE else {'NVDAStartupWeb'}
ADD_BOOT_ARGS = ['nvda_drv_vrl=1', 'gfxrst=4', 'keepsyms=1', 'debug=0x100']
CSR = bytes([0x43, 0x0A, 0x00, 0x00])  # 0x0A43
GUID = '7C436110-AB2A-4BBB-A880-FE41995C9F82'
# OpenCore debug logging: 0x01 logging + 0x40 file (ESP). RELEASE OpenCore only writes WARN/ERROR,
# so a normal boot stays fast and no "OCAK:" INFO lines are produced.
DEBUG_TARGET = 0x41

if os.path.exists(DST_EFI):
    shutil.rmtree(DST_EFI)
os.makedirs(os.path.dirname(DST_EFI), exist_ok=True)
shutil.copytree(SRC_EFI, DST_EFI, symlinks=True)

# copy kexts
for k in KEXTS:
    src = os.path.join(KEXTS_SRC, k + '.kext')
    dst = os.path.join(DST_EFI, 'OC', 'Kexts', k + '.kext')
    if os.path.exists(dst):
        shutil.rmtree(dst)
    shutil.copytree(src, dst, symlinks=True)

cfg_path = os.path.join(DST_EFI, 'OC', 'config.plist')
with open(cfg_path, 'rb') as f:
    cfg = plistlib.load(f)

# 1) ACPI: disable SSDT-dGPU-Off
found = False
for a in cfg['ACPI']['Add']:
    if a.get('Path') == 'SSDT-dGPU-Off.aml':
        a['Enabled'] = False
        a['Comment'] = (a.get('Comment') or '') + ' [disabled for NVIDIA dGPU test]'
        found = True
assert found, 'SSDT-dGPU-Off.aml entry not found'

# 2) DeviceProperties: remove disable-external-gpu on iGPU
igpu = cfg['DeviceProperties']['Add'].get('PciRoot(0x0)/Pci(0x2,0x0)')
assert igpu is not None, 'iGPU DeviceProperties not found'
igpu.pop('disable-external-gpu', None)

# 2b) dGPU VBIOS as the Mac "NVDA,BMP" property (test #10). On real Macs Apple's EFI provides the GPU VBIOS
# to the driver in a device property named "NVDA,BMP"; NVDAResmanWeb's RM osInit (0x61c4f) reads it with
# osReadRegistryBinary and hands it to the VBIOS init (0x96ddd). Test #9's RM nvlog showed that without it
# all VBIOS sources fail (registry "vbios" helpers are stubs returning 0x56, BAR0+0x300000 ROM read is not a
# valid signature, phys 0xc0000 map returns NULL) -> rmStart fails. Passing the extracted MX250 VBIOS here
# makes 0x96ddd take its external-buffer branch (memcpy) instead of reading ROM.
# Path: RP05 @ 1c0000 (PCI dev 0x1c func 0) -> PXSX @ 0.0.
DGPU_PATH = 'PciRoot(0x0)/Pci(0x1c,0x0)/Pci(0x0,0x0)'
VBIOS_PATH = os.environ.get('VBIOS_ROM', os.path.join(ROOT, 'MX250_VBIOS_86.08.40.00.73.rom'))
INJECT_VBIOS = os.environ.get('NO_VBIOS', '') == ''
if INJECT_VBIOS:
    if not os.path.isfile(VBIOS_PATH):
        raise SystemExit('VBIOS file not found: ' + VBIOS_PATH)
    with open(VBIOS_PATH, 'rb') as f:
        vbios = f.read()
    dgpu = cfg['DeviceProperties']['Add'].setdefault(DGPU_PATH, {})
    dgpu['NVDA,BMP'] = vbios

# 3) boot-args and csr-active-config
nv = cfg['NVRAM']['Add'][GUID]
args = (nv.get('boot-args') or '').split()
for a in ADD_BOOT_ARGS:
    if a not in args:
        args.append(a)
nv['boot-args'] = ' '.join(args)
nv['csr-active-config'] = CSR
# Web-driver enable flag as NVRAM data <31> ("1"), second path besides nvda_drv_vrl boot-arg
nv['nvda_drv'] = bytes([0x31])
# NVIDIA RM NV_ override: enable the RM's own DBG print log to the kernel log (NVDAResmanWeb reads
# NV_<name> from IODeviceTree:/options via the NV_ override helper). NV_RMNvLog bit layout (nvlog_defs.h):
# bit31 INITED=1, bits30:29 timestamp=2 (64-bit), bits28:25 runtime level=0 (all modules),
# bits23:8 buffer size in KiB=8 (macOS default; small enough to paste the base64 dump),
# bits7:0 buffer flags=0xB0 (RING|NONPAGED|LOCKING_STATE|OCA).
# Value is an ASCII hex string; the RM prints "NVRM: Override 'NV_RMNvLog' active: 0xc00008b0".
nv['NV_RMNvLog'] = b'0xC00008B0'
if 'NV_RMNvLog' not in cfg['NVRAM']['Delete'][GUID]:
    cfg['NVRAM']['Delete'][GUID].append('NV_RMNvLog')
assert 'boot-args' in cfg['NVRAM']['Delete'][GUID], 'boot-args should stay in NVRAM Delete'
assert 'csr-active-config' in cfg['NVRAM']['Delete'][GUID], 'csr-active-config should stay in NVRAM Delete'
if 'nvda_drv' not in cfg['NVRAM']['Delete'][GUID]:
    cfg['NVRAM']['Delete'][GUID].append('nvda_drv')

# OpenCore debug log so injection failures are visible (Data Hub via ioreg + file on ESP)
cfg['Misc']['Debug']['Target'] = DEBUG_TARGET
# keep the 256 KiB log buffer from filling up before the kext injection stage (warnings/errors are never filtered)
cfg['Misc']['Debug']['LogModules'] = '+OC,OCAK,OCMCO'

# 4) Kernel -> Add entries
existing = {e.get('BundlePath') for e in cfg['Kernel']['Add']}
for k in KEXTS:
    bp = k + '.kext'
    if bp in existing:
        continue
    cfg['Kernel']['Add'].append({
        'Arch': 'Any',
        'BundlePath': bp,
        'Comment': 'NVIDIA legacy RM (10.13 Web Driver 387.10.10.10.40.140) + NVRMLegacy - Pascal/Maxwell test'
                   + ('' if k in ENABLED_KEXTS else
                      (' [loaded via AuxKC; do not inject via OpenCore]' if AUXKC_MODE
                       else ' [needs System KC deps; OpenCore prelink cannot link]')),
        'Enabled': k in ENABLED_KEXTS,
        'ExecutablePath': 'Contents/MacOS/' + k,
        'MaxKernel': '',
        'MinKernel': '',
        'PlistPath': 'Contents/Info.plist',
    })

# sanity: no block on IONDRVSupport (NVDAResmanWeb needs it)
for b in cfg['Kernel'].get('Block', []):
    assert b.get('Identifier') != 'com.apple.iokit.IONDRVSupport' or not b.get('Enabled'), \
        'IONDRVSupport is blocked but NVDAResmanWeb depends on it'

with open(cfg_path, 'wb') as f:
    plistlib.dump(cfg, f, sort_keys=False)
print('prepared:', DST_EFI)
print('boot-args:', nv['boot-args'])
print('csr-active-config:', nv['csr-active-config'].hex())
print('dGPU-Off entry enabled:', [a['Enabled'] for a in cfg['ACPI']['Add'] if a.get('Path') == 'SSDT-dGPU-Off.aml'])
if INJECT_VBIOS:
    print('dGPU NVDA,BMP:', DGPU_PATH, len(vbios), 'bytes from', VBIOS_PATH)
else:
    print('dGPU NVDA,BMP: NOT injected (NO_VBIOS set)')
