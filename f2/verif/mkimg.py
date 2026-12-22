#!/usr/bin/env python3
"""mkimg.py <kernel.elf> <arcs.bin> <outdir>

DDR image of a henry Linux boot for the F2 XSIM test, laid out the way the host
driver (and henry_tb) lays it out in sgi_mode:
  - each ELF PT_LOAD segment at its physical address (kseg -> PA), BSS zeroed
  - the ARCS firmware at the PROM, PA 0x1fc00000
  - the kernel entry patched big-endian into the firmware's slot at PA 0x1fc00008
DDR offset = the sgi_mode fold of the PA: IP22 RAM 0x08000000..0x17ffffff stays put,
the PROM window 0x1f000000..0x1fffffff goes to 0x10000000 + PA[23:0].

Writes one hex file per region (32-bit words, little-endian, one per line: byte i
of a 64-byte PCIS beat is bits 8i+7:8i) and manifest.txt with a line per region,
"<ddr_addr> <nwords> <hexfile>" (hex, hex, absolute path).  Regions are padded
with zeros to whole 64-byte beats."""
import os
import struct
import sys


def ddr_of(pa):
    if 0x08000000 <= pa <= 0x17ffffff:
        return pa
    if 0x1f000000 <= pa <= 0x1fffffff:
        return 0x10000000 + (pa & 0xffffff)
    sys.exit(f'mkimg: PA {pa:#x} is outside the sgi_mode fold')


def elf_segments(path):
    d = open(path, 'rb').read()
    if d[:4] != b'\x7fELF' or d[4] != 1 or d[5] != 2:
        sys.exit(f'mkimg: {path} is not a 32-bit big-endian ELF')
    entry, phoff = struct.unpack('>II', d[24:32])
    phentsize, phnum = struct.unpack('>HH', d[42:46])
    segs = []
    for i in range(phnum):
        p = phoff + i * phentsize
        ptype, off, vaddr, paddr, filesz, memsz = struct.unpack('>IIIIII', d[p:p + 24])
        if ptype == 1:
            segs.append((paddr & 0x1fffffff, d[off:off + filesz] + bytes(memsz - filesz)))
    return entry, segs


def main():
    kernel, arcs, out = sys.argv[1], sys.argv[2], os.path.abspath(sys.argv[3])
    os.makedirs(out, exist_ok=True)
    entry, regions = elf_segments(kernel)
    fw = bytearray(open(arcs, 'rb').read())
    fw[8:12] = struct.pack('>I', entry)          # the FSBL's kernel-entry slot
    regions.append((0x1fc00000, bytes(fw)))
    with open(os.path.join(out, 'manifest.txt'), 'w') as man:
        for n, (pa, data) in enumerate(regions):
            ddr = ddr_of(pa)
            if ddr % 64:
                sys.exit(f'mkimg: region at PA {pa:#x} is not 64-byte aligned')
            data = data + bytes(-len(data) % 64)
            hexf = os.path.join(out, f'region{n}.hex')
            with open(hexf, 'w') as h:
                for (w,) in struct.iter_unpack('<I', data):
                    h.write(f'{w:08x}\n')
            man.write(f'{ddr:x} {len(data) // 4:x} {hexf}\n')
            print(f'mkimg: PA {pa:#010x} -> DDR {ddr:#010x}, {len(data)} bytes')
    print(f'mkimg: kernel entry {entry:#010x}')


if __name__ == '__main__':
    main()
