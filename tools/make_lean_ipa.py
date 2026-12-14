#!/usr/bin/env python3
"""Make a lean Instagram IPA: remove Sparkle, add VeilHidden.dylib.

    python -I make_lean_ipa.py <Sparkle IPA> <VeilHidden.dylib> <out.ipa>

What it does (only this):
  1. Drops Sparkle.dylib, libFLEX.dylib, the spk.*.framework FFmpeg libs and Sparkle.bundle.
  2. Removes the matching load commands from the Instagram binary. They are the last dylib
     commands in the file, so no other library's binding index shifts.
  3. Keeps SPKSideloadFix.dylib (keychain / app-group fix for re-signed installs).
  4. Adds VeilHidden.dylib to Frameworks/ and a weak load command for it.
Signing is left to SideStore / LiveContainer, which re-sign the app anyway.
"""
import struct, sys, zipfile

APP = 'Payload/Instagram.app/'
EXE = APP + 'Instagram'
LC_LOAD_DYLIB, LC_LOAD_WEAK, LC_CODE_SIG = 0xC, 0x80000018, 0x1D
DROP_PREFIXES = (APP + 'Frameworks/Sparkle.dylib', APP + 'Frameworks/libFLEX.dylib', APP + 'Sparkle.bundle/')
DROP_CONTAINS = ('/Frameworks/spk.',)


def is_dropped_file(name):
    return name.startswith(DROP_PREFIXES) or any(s in name for s in DROP_CONTAINS)


def patch_macho(data: bytearray, new_dylib_path: str):
    magic, = struct.unpack_from('<I', data, 0)
    assert magic == 0xFEEDFACF, 'expected a thin arm64 Mach-O'
    ncmds, sizeofcmds = struct.unpack_from('<II', data, 16)
    start, pos = 32, 32
    cmds = []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, pos)
        cmds.append((cmd, bytes(data[pos:pos + size])))
        pos += size
    assert pos - start == sizeofcmds

    kept, removed = [], []
    for cmd, raw in cmds:
        if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK):
            off, = struct.unpack_from('<I', raw, 8)
            name = raw[off:].split(b'\0')[0].decode()
            if name.endswith('/Sparkle.dylib') or '/spk.' in name:
                removed.append(name)
                continue
        kept.append((cmd, raw))
    assert removed, 'no Sparkle load commands found: wrong IPA?'

    # Safety: a removed command must not be followed by a kept dylib command, or binding
    # ordinals of later libraries would shift.
    seen_removed = False
    for cmd, raw in cmds:
        off = struct.unpack_from('<I', raw, 8)[0] if cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK) else None
        is_rm = off is not None and (raw[off:].split(b'\0')[0].decode().endswith('/Sparkle.dylib') or '/spk.' in raw[off:].split(b'\0')[0].decode())
        if is_rm:
            seen_removed = True
        elif seen_removed and cmd in (LC_LOAD_DYLIB, LC_LOAD_WEAK):
            name = raw[off:].split(b'\0')[0].decode()
            if 'SPKSideloadFix' not in name:
                raise SystemExit(f'refusing: {name} loads after a removed library (ordinals would shift)')

    # New weak load command for VeilHidden, placed before the code signature.
    path = new_dylib_path.encode() + b'\0'
    size = (24 + len(path) + 7) & ~7
    new = struct.pack('<IIIIII', LC_LOAD_WEAK, size, 24, 2, 0x10000, 0x10000) + path.ljust(size - 24, b'\0')
    idx = next((i for i, (c, _) in enumerate(kept) if c == LC_CODE_SIG), len(kept))
    kept.insert(idx, (LC_LOAD_WEAK, new))

    blob = b''.join(r for _, r in kept)
    room_end = 32768  # first section begins here in this binary; stay inside the header padding
    assert 32 + len(blob) <= room_end, 'not enough header room'
    data[32:32 + sizeofcmds] = b'\0' * sizeofcmds
    data[32:32 + len(blob)] = blob
    struct.pack_into('<II', data, 16, len(kept), len(blob))
    return removed


def main(src, dylib, out):
    veil = open(dylib, 'rb').read()
    with zipfile.ZipFile(src) as zin, zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
        for info in zin.infolist():
            if is_dropped_file(info.filename):
                continue
            payload = zin.read(info)
            if info.filename == EXE:
                buf = bytearray(payload)
                removed = patch_macho(buf, '@rpath/VeilHidden.dylib')
                print('removed load commands:', *removed, sep='\n  ')
                payload = bytes(buf)
            zi = zipfile.ZipInfo(info.filename, info.date_time)
            zi.external_attr, zi.compress_type = info.external_attr, zipfile.ZIP_DEFLATED
            zout.writestr(zi, payload)
        zi = zipfile.ZipInfo(APP + 'Frameworks/VeilHidden.dylib', (2026, 12, 14, 0, 0, 0))
        zi.external_attr, zi.compress_type = 0o755 << 16, zipfile.ZIP_DEFLATED
        zout.writestr(zi, veil)
    print('wrote', out)


if __name__ == '__main__':
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    main(*sys.argv[1:])
