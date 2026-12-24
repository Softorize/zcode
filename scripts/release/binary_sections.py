#!/usr/bin/env python3
"""Print the section names of an ELF64 or Mach-O 64-bit executable.

Used by audit_release_artifacts.sh to decide whether a release binary still
carries debug info. It reads the container's own section table, so the answer
does not depend on which host tools exist (readelf is Linux-only, otool is
macOS-only, and the release audit runs on both) and cannot be fooled by the
literal string ".debug_info" that Zig's stack-trace code embeds as data.

One line per section:
  ELF:    <section name>                 e.g. ".debug_info"
  Mach-O: <segment>,<section>            e.g. "__DWARF,__debug_info"

Exit status: 0 on success, 2 when the file is neither format (the caller
treats that as "not a binary I can inspect").

Standard library only, so CI needs nothing beyond python3.
"""

import struct
import sys


def elf_sections(data):
    if data[4] != 2:  # ELFCLASS64 only; every zcode target is 64-bit
        raise ValueError("not ELF64")
    endian = "<" if data[5] == 1 else ">"
    (e_shoff,) = struct.unpack_from(endian + "Q", data, 0x28)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(endian + "HHH", data, 0x3A)
    if e_shoff == 0 or e_shnum == 0:
        return []
    names = []
    str_hdr = e_shoff + e_shstrndx * e_shentsize
    (str_off,) = struct.unpack_from(endian + "Q", data, str_hdr + 0x18)
    for i in range(e_shnum):
        hdr = e_shoff + i * e_shentsize
        (name_off,) = struct.unpack_from(endian + "I", data, hdr)
        start = str_off + name_off
        end = data.index(b"\0", start)
        names.append(data[start:end].decode("latin-1"))
    return names


def macho_sections(data):
    (magic,) = struct.unpack_from("<I", data, 0)
    if magic != 0xFEEDFACF:  # MH_MAGIC_64, little-endian (x86_64 and arm64)
        raise ValueError("not a thin 64-bit Mach-O")
    (ncmds,) = struct.unpack_from("<I", data, 16)
    off = 32  # sizeof(mach_header_64)
    names = []
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            segname = data[off + 8 : off + 24].rstrip(b"\0").decode("latin-1")
            (nsects,) = struct.unpack_from("<I", data, off + 64)
            sect = off + 72
            if nsects == 0:
                names.append(segname + ",")
            for _ in range(nsects):
                sectname = data[sect : sect + 16].rstrip(b"\0").decode("latin-1")
                names.append(segname + "," + sectname)
                sect += 80
        off += cmdsize
    return names


def main(argv):
    if len(argv) != 2:
        print("usage: binary_sections.py <binary>", file=sys.stderr)
        return 2
    with open(argv[1], "rb") as f:
        data = f.read()
    try:
        if data[:4] == b"\x7fELF":
            names = elf_sections(data)
        elif data[:4] == b"\xcf\xfa\xed\xfe":
            names = macho_sections(data)
        else:
            return 2
    except (ValueError, struct.error, IndexError) as err:
        print("binary_sections.py: %s: %s" % (argv[1], err), file=sys.stderr)
        return 2
    for name in names:
        print(name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
