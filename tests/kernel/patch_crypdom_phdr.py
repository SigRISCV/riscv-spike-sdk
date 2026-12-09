#!/usr/bin/env python3
"""
Add a PT_RISCV_CRYPDOM (0x70000010) program header pointing to .crypdom_header
in an existing ELF64 RISC-V binary (reusing a PT_NOTE or GNU_STACK? Better:
convert a PT_NULL / linker-script PHDR slot cleanly!).
"""
import struct
import sys

PT_RISCV_CRYPDOM = 0x70000010

def patch_elf(path):
    with open(path, "rb") as f:
        data = bytearray(f.read())

    # ELF64 header
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_phentsize = struct.unpack_from("<H", data, 54)[0]
    e_phnum = struct.unpack_from("<H", data, 56)[0]
    e_shentsize = struct.unpack_from("<H", data, 58)[0]
    e_shnum = struct.unpack_from("<H", data, 60)[0]
    e_shstrndx = struct.unpack_from("<H", data, 62)[0]

    # Locate shstrtab
    shstr_off = e_shoff + e_shstrndx * e_shentsize
    shstr_fileoff = struct.unpack_from("<Q", data, shstr_off + 24)[0]

    target = None
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size = struct.unpack_from("<IIQQQQ", data, off)
        end = data.index(b"\x00", shstr_fileoff + sh_name)
        name = data[shstr_fileoff + sh_name:end].decode("ascii", "replace")
        if name == ".crypdom_header":
            target = (sh_addr, sh_offset, sh_size)
            break

    if target is None:
        raise RuntimeError(".crypdom_header section not found")

    sh_addr, sh_offset, sh_size = target
    # Find PT_NULL or PT_RISCV_ATTRIBUTES phdr slot? Better: patch PT_NULL slot created by linker script,
    # or convert PT_GNU_EH_FRAME/PT_RISCV_ATTRIBUTES? No, linker script PHDRS or replace PT_RISCV_CRYPDOM!
    patched = False
    for i in range(e_phnum):
        poff = e_phoff + i * e_phentsize
        p_type = struct.unpack_from("<I", data, poff)[0]
        if p_type in (0x6474e553, 0x70000003, PT_RISCV_CRYPDOM):  # PT_GNU_PROPERTY / PT_RISCV_ATTRIBUTES
            # Elf64_Phdr: p_type(I), p_flags(I), p_offset(Q), p_vaddr(Q), p_paddr(Q), p_filesz(Q), p_memsz(Q), p_align(Q)
            struct.pack_into("<IIQQQQQQ", data, poff,
                             PT_RISCV_CRYPDOM, 4, sh_offset, sh_addr, sh_addr, sh_size, sh_size, 8)
            patched = True
            break

    if not patched:
        raise RuntimeError("No replaceable phdr slot found; inspect readelf -l")

    with open(path, "wb") as f:
        f.write(data)
    print(f"Patched {path}: PT_RISCV_CRYPDOM -> vaddr=0x{sh_addr:x} off=0x{sh_offset:x} sz={sh_size}")

if __name__ == "__main__":
    patch_elf(sys.argv[1])
