#!/usr/bin/env python3
"""
Populate .crypdom_header (crypdom_header_t + crypdom_init_record_t[]) in
m5_rtld_test binary from its ELF symbol table and patch PT_RISCV_CRYPDOM.
"""
import struct
import subprocess
import sys

PT_RISCV_CRYPDOM = 0x70000010
CRYPDOM_MAGIC = 0x4D445243
CRYPDOM_VERSION = 1

OBJ_PC_GOT = 0
OBJ_TLS = 0xFFFFFFFF
TGT_NONE = 0
TGT_RAW = 0xFFFFFFFE
TGT_PC = 0xFFFFFFFF

FID_DATA = 0
FID_DP = 1
FID_CP = 2
FID_GP = 4
REC_RO = 1

def get_symbols(readelf, path):
    out = subprocess.check_output([readelf, "-sW", path], text=True)
    syms = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) >= 8 and parts[0].endswith(":") and parts[0][:-1].isdigit():
            val = int(parts[1], 16)
            name = parts[7]
            syms[name] = val
    return syms

def patch_m5(readelf, path):
    syms = get_symbols(readelf, path)
    with open(path, "rb") as f:
        data = bytearray(f.read())

    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_phentsize = struct.unpack_from("<H", data, 54)[0]
    e_phnum = struct.unpack_from("<H", data, 56)[0]
    e_shentsize = struct.unpack_from("<H", data, 58)[0]
    e_shnum = struct.unpack_from("<H", data, 60)[0]
    e_shstrndx = struct.unpack_from("<H", data, 62)[0]

    shstr_off = e_shoff + e_shstrndx * e_shentsize
    shstr_fileoff = struct.unpack_from("<Q", data, shstr_off + 24)[0]

    hdr_sec = None
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size = struct.unpack_from("<IIQQQQ", data, off)
        end = data.index(b"\x00", shstr_fileoff + sh_name)
        name = data[shstr_fileoff + sh_name:end].decode("ascii", "replace")
        if name == ".crypdom_header":
            hdr_sec = (sh_addr, sh_offset, sh_size)
            break
    assert hdr_sec is not None, ".crypdom_header not found"
    hdr_va, hdr_off, hdr_sz = hdr_sec

    # Logical object IDs:
    #   id 1 = g_target_obj
    #   id 2 = g_mid_obj
    records = [
        # (rel_addr, obj_id, target_id, fid, form_r, flags, count)
        (syms["g_target_obj"] - hdr_va, 1, TGT_NONE, FID_DATA, 0, 0, 1),
        (syms["g_mid_obj"] - hdr_va,    2, 1,        FID_DP,   1, 0, 1),
        (syms["g_root_ptr"] - hdr_va,   OBJ_PC_GOT, 1,      FID_DP, 1, 0, 1),
        (syms["g_mid_ptr"] - hdr_va,    OBJ_PC_GOT, 2,      FID_DP, 1, 0, 1),
        (syms["g_fn_ptr"] - hdr_va,     OBJ_PC_GOT, TGT_PC, FID_CP, 1, 0, 1),
        (syms["g_ro_table"] - hdr_va,   OBJ_PC_GOT, 1,      FID_DP, 1, REC_RO, 4),
        (syms["g_got_slot"] - hdr_va,   OBJ_PC_GOT, 1,      FID_GP, 1, 0, 1),
        (syms["g_raw_ptr"] - hdr_va,    OBJ_PC_GOT, TGT_RAW,FID_DATA, 0, 0, 1),
        # TLS records: ELF st_value of STT_TLS symbols is the exact offset within .tdata!
        (syms["g_tls_secret"], OBJ_TLS, TGT_NONE, FID_DATA, 0, 0, 1),
        (syms["g_tls_ptr"],    OBJ_TLS, 1,        FID_DP,   1, 0, 1),
    ]

    # Header size = 4 + 4 + 5*8 = 48 bytes
    hdr_struct_sz = 48
    struct.pack_into("<IIQQQQQ", data, hdr_off,
                     CRYPDOM_MAGIC, CRYPDOM_VERSION,
                     2,              # id_count = 2
                     0, 0,           # got_offset, got_count
                     hdr_struct_sz,  # record_offset
                     len(records))   # record_count

    for idx, (rel_addr, obj_id, target_id, fid, form_r, flags, count) in enumerate(records):
        rec_off = hdr_off + hdr_struct_sz + idx * 24
        struct.pack_into("<qIIBBHI", data, rec_off,
                         rel_addr, obj_id, target_id, fid, form_r, flags, count)

    # Patch PT_RISCV_CRYPDOM into a replaceable phdr slot
    patched = False
    for i in range(e_phnum):
        poff = e_phoff + i * e_phentsize
        p_type = struct.unpack_from("<I", data, poff)[0]
        if p_type in (0x6474e553, 0x70000003, PT_RISCV_CRYPDOM):
            struct.pack_into("<IIQQQQQQ", data, poff,
                             PT_RISCV_CRYPDOM, 4, hdr_off, hdr_va, hdr_va, hdr_sz, hdr_sz, 8)
            patched = True
            break
    assert patched, "No replaceable phdr slot found"

    with open(path, "wb") as f:
        f.write(data)
    print(f"Patched M5 {path}: hdr_va=0x{hdr_va:x}, {len(records)} init records, TLS offs=({syms['g_tls_secret']}, {syms['g_tls_ptr']})")

if __name__ == "__main__":
    patch_m5(sys.argv[1], sys.argv[2])
