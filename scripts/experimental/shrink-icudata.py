#!/usr/bin/env python3
"""Shrink an ICU 72 CommonData shared library (libicudata.so.72.1) to a minimal subset.

Parses the standard little-endian ICU UDataHeader + CommonData TOC from the
input ELF's `icudt72_dat` symbol (or locates the `CmnD` magic in `.rodata`),
extracts only the requested entries, repacks them with an ASCII-sorted TOC and
16-byte-aligned payloads, verifies every extracted entry by SHA-256 after
re-parsing, and compiles a zero-DT_NEEDED replacement shared object exporting
only `icudt72_dat`.

Run with `--self-test` to validate parsing, repacking, ELF extraction, and
error handling using synthetic in-memory fixtures.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from typing import Iterable, List, Optional, Sequence, Tuple

DEFAULT_ENTRIES: Tuple[str, ...] = (
    "cnvalias.icu",
    "zoneinfo64.res",
    "pool.res",
    "root.res",
    "res_index.res",
)
DEFAULT_SYMBOL = "icudt72_dat"
DEFAULT_SONAME = "libicudata.so.72"

MAGIC1 = 0xDA
MAGIC2 = 0x27
DATA_FORMAT_CMND = b"CmnD"
HEADER_OUT_SIZE = 32
DATA_ALIGN = 16

# ELF64 constants
ELF_MAGIC = b"\x7fELF"
ELFCLASS64 = 2
ELFDATA2LSB = 1
SHT_SYMTAB = 2
SHT_DYNSYM = 11
SHT_NOBITS = 8


@dataclass(frozen=True)
class DatEntry:
    name: bytes
    data: bytes
    data_offset: int  # relative to TOC base


@dataclass(frozen=True)
class CommonData:
    header_size: int
    raw_uinfo: bytes  # bytes [4:24] of MappedData + UDataInfo
    data_version: Tuple[int, int, int, int]
    entries: Tuple[DatEntry, ...]


def _align_up(value: int, alignment: int = DATA_ALIGN) -> int:
    rem = value % alignment
    return value if rem == 0 else value + (alignment - rem)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _validate_header(buf: bytes, offset: int = 0) -> Tuple[int, bytes, Tuple[int, int, int, int]]:
    if len(buf) - offset < 24:
        raise ValueError("buffer too short for ICU UDataHeader")

    header_size, magic1, magic2 = struct.unpack_from("<HBB", buf, offset)
    if magic1 != MAGIC1 or magic2 != MAGIC2:
        raise ValueError(f"invalid ICU magic bytes: 0x{magic1:02x} 0x{magic2:02x}")
    if header_size < 24 or header_size > len(buf) - offset:
        raise ValueError(f"invalid ICU headerSize: {header_size}")

    uinfo_size, _reserved, is_big_endian, charset_family, sizeof_uchar, _res_byte, data_format = (
        struct.unpack_from("<HHBBBB4s", buf, offset + 4)
    )
    if uinfo_size < 20:
        raise ValueError(f"unexpected UDataInfo size: {uinfo_size}")
    if is_big_endian != 0:
        raise ValueError(f"unsupported ICU endianness: isBigEndian={is_big_endian} (expected 0)")
    if charset_family != 0 or sizeof_uchar != 2:
        raise ValueError(
            f"unexpected ICU charset/UChar metadata: charsetFamily={charset_family}, sizeofUChar={sizeof_uchar}"
        )
    if data_format != DATA_FORMAT_CMND:
        raise ValueError(f"unexpected ICU dataFormat: {data_format!r} (expected {DATA_FORMAT_CMND!r})")

    data_version = struct.unpack_from("<BBBB", buf, offset + 20)
    raw_uinfo = bytes(buf[offset + 4 : offset + 24])
    return header_size, raw_uinfo, data_version


def parse_common_data(buf: bytes) -> CommonData:
    """Parse a little-endian ICU CommonData (.dat) blob into header + entries."""
    header_size, raw_uinfo, data_version = _validate_header(buf, 0)
    toc_base = header_size
    toc_limit = len(buf) - toc_base
    if toc_limit < 4:
        raise ValueError("buffer too short for ICU CommonData TOC count")

    (count,) = struct.unpack_from("<I", buf, toc_base)
    table_end = 4 + count * 8
    if table_end > toc_limit:
        raise ValueError(f"ICU TOC entry table out of bounds: count={count}, toc_limit={toc_limit}")

    raw_items: List[Tuple[bytes, int]] = []
    for i in range(count):
        name_off, data_off = struct.unpack_from("<II", buf, toc_base + 4 + i * 8)
        if name_off < table_end or name_off >= toc_limit:
            raise ValueError(f"TOC entry {i} nameOffset out of bounds: {name_off}")
        if data_off < table_end or data_off > toc_limit:
            raise ValueError(f"TOC entry {i} dataOffset out of bounds: {data_off}")

        nul = buf.find(b"\x00", toc_base + name_off)
        if nul < 0 or nul >= len(buf):
            raise ValueError(f"TOC entry {i} name is not NUL-terminated")
        name_bytes = bytes(buf[toc_base + name_off : nul])
        if not name_bytes:
            raise ValueError(f"TOC entry {i} has empty name")
        raw_items.append((name_bytes, data_off))

    # Determine each entry's byte span from ascending dataOffset order.
    unique_offsets = sorted({off for _name, off in raw_items})
    offset_to_end = {}
    for idx, off in enumerate(unique_offsets):
        offset_to_end[off] = unique_offsets[idx + 1] if idx + 1 < len(unique_offsets) else toc_limit

    entries = tuple(
        DatEntry(
            name=name_bytes,
            data=bytes(buf[toc_base + data_off : toc_base + offset_to_end[data_off]]),
            data_offset=data_off,
        )
        for name_bytes, data_off in raw_items
    )
    return CommonData(
        header_size=header_size,
        raw_uinfo=raw_uinfo,
        data_version=data_version,
        entries=entries,
    )


def _detect_common_prefix(entries: Sequence[DatEntry]) -> Optional[str]:
    prefixes = set()
    for entry in entries:
        text = entry.name.decode("ascii", errors="strict")
        if "/" in text:
            prefixes.add(text.split("/", 1)[0])
        else:
            return None
    return next(iter(prefixes)) if len(prefixes) == 1 else None


def select_entries(common: CommonData, requested: Sequence[str]) -> List[DatEntry]:
    """Select requested entries using exact/prefix/suffix rules; fail if any is missing."""
    if not requested:
        raise ValueError("at least one entry name must be requested")

    common_prefix = _detect_common_prefix(common.entries)
    by_name = {entry.name.decode("ascii", errors="strict"): entry for entry in common.entries}

    selected_by_name = {}
    missing: List[str] = []

    for req_raw in requested:
        req = req_raw.strip()
        if not req:
            continue

        matched: Optional[DatEntry] = None
        if req in by_name:
            matched = by_name[req]
        elif "/" in req:
            suffix = "/" + req.lstrip("/")
            candidates = [e for name, e in by_name.items() if name.endswith(suffix)]
            if len(candidates) == 1:
                matched = candidates[0]
            elif len(candidates) > 1:
                names = ", ".join(sorted(c.name.decode("ascii") for c in candidates))
                raise ValueError(f"ambiguous entry pattern '{req}': matched {names}")
        else:
            if common_prefix is not None:
                candidate_key = f"{common_prefix}/{req}"
                if candidate_key in by_name:
                    matched = by_name[candidate_key]
            if matched is None:
                suffix = "/" + req
                candidates = [e for name, e in by_name.items() if name.endswith(suffix)]
                if len(candidates) == 1:
                    matched = candidates[0]
                elif len(candidates) > 1:
                    # Prefer the shallowest path (fewest '/').
                    candidates.sort(key=lambda e: (e.name.count(b"/"), len(e.name), e.name))
                    top_depth = candidates[0].name.count(b"/")
                    shallowest = [c for c in candidates if c.name.count(b"/") == top_depth]
                    if len(shallowest) == 1:
                        matched = shallowest[0]
                    else:
                        names = ", ".join(sorted(c.name.decode("ascii") for c in shallowest))
                        raise ValueError(f"ambiguous entry pattern '{req}': matched {names}")

        if matched is None:
            missing.append(req)
        else:
            selected_by_name[matched.name] = matched

    if missing:
        raise ValueError(f"required ICU data entries not found: {', '.join(missing)}")

    # ICU performs binary search over full entry names in ascending ASCII byte order.
    return sorted(selected_by_name.values(), key=lambda e: e.name)


def repack_common_data(common: CommonData, selected: Sequence[DatEntry]) -> bytes:
    """Repack selected entries into a valid 16B-aligned little-endian ICU .dat blob."""
    if not selected:
        raise ValueError("cannot repack zero ICU data entries")

    ordered = sorted(selected, key=lambda e: e.name)
    names_set = set()
    for entry in ordered:
        if entry.name in names_set:
            raise ValueError(f"duplicate entry name: {entry.name!r}")
        names_set.add(entry.name)

    # Preserve original MappedData magic and UDataInfo in a 32-byte (16B-aligned) header.
    header = bytearray(HEADER_OUT_SIZE)
    struct.pack_into("<HBB", header, 0, HEADER_OUT_SIZE, MAGIC1, MAGIC2)
    header[4:24] = common.raw_uinfo

    count = len(ordered)
    table_size = 4 + count * 8

    # Lay out NUL-terminated names right after the TOC offset table.
    name_offsets: List[int] = []
    name_blob = bytearray()
    for entry in ordered:
        name_offsets.append(table_size + len(name_blob))
        name_blob.extend(entry.name)
        name_blob.append(0)

    # Pad to 16 bytes relative to TOC base before payloads.
    first_data_offset = _align_up(table_size + len(name_blob), DATA_ALIGN)
    toc_pad = first_data_offset - (table_size + len(name_blob))

    # Lay out each entry payload aligned to 16 bytes.
    data_offsets: List[int] = []
    data_blob = bytearray()
    current_offset = first_data_offset
    for entry in ordered:
        aligned = _align_up(current_offset, DATA_ALIGN)
        if aligned > current_offset:
            data_blob.extend(b"\x00" * (aligned - current_offset))
            current_offset = aligned
        data_offsets.append(current_offset)
        data_blob.extend(entry.data)
        current_offset += len(entry.data)

    toc = bytearray(table_size)
    struct.pack_into("<I", toc, 0, count)
    for idx in range(count):
        struct.pack_into("<II", toc, 4 + idx * 8, name_offsets[idx], data_offsets[idx])

    return bytes(header) + bytes(toc) + bytes(name_blob) + (b"\x00" * toc_pad) + bytes(data_blob)


def verify_repacked_data(repacked: bytes, expected: Sequence[DatEntry]) -> CommonData:
    """Re-parse repacked .dat and verify magic, count, sorting, alignment, and SHA-256."""
    parsed = parse_common_data(repacked)
    ordered_expected = sorted(expected, key=lambda e: e.name)

    if parsed.header_size != HEADER_OUT_SIZE or parsed.header_size % DATA_ALIGN != 0:
        raise ValueError(f"unexpected repacked header size: {parsed.header_size}")
    if len(parsed.entries) != len(ordered_expected):
        raise ValueError(
            f"repacked entry count mismatch: got {len(parsed.entries)}, expected {len(ordered_expected)}"
        )

    prev_name: Optional[bytes] = None
    for idx, (got, exp) in enumerate(zip(parsed.entries, ordered_expected)):
        if prev_name is not None and got.name <= prev_name:
            raise ValueError(
                f"repacked TOC is not strictly ASCII-sorted at index {idx}: {prev_name!r} >= {got.name!r}"
            )
        prev_name = got.name

        if got.name != exp.name:
            raise ValueError(f"entry name mismatch at index {idx}: got {got.name!r}, expected {exp.name!r}")
        if got.data_offset % DATA_ALIGN != 0:
            raise ValueError(f"entry {got.name!r} dataOffset is not 16B aligned: {got.data_offset}")
        got_bytes = got.data
        exp_bytes = exp.data
        # The last entry in the repacked file has no trailing entries, so it should
        # match byte-for-byte. Earlier entries may include up to 15 bytes of zero
        # alignment padding only when the original entry length was not 16B-aligned.
        if len(got_bytes) != len(exp_bytes):
            if idx < len(ordered_expected) - 1 and len(got_bytes) > len(exp_bytes):
                pad = got_bytes[len(exp_bytes) :]
                if len(pad) < DATA_ALIGN and all(b == 0 for b in pad):
                    got_bytes = got_bytes[: len(exp_bytes)]
        if _sha256(got_bytes) != _sha256(exp_bytes):
            raise ValueError(
                f"SHA-256 mismatch for {got.name!r}: got {_sha256(got_bytes)}, expected {_sha256(exp_bytes)}"
            )

    return parsed


def _read_cstr(blob: bytes, offset: int) -> bytes:
    if offset < 0 or offset >= len(blob):
        return b""
    nul = blob.find(b"\x00", offset)
    if nul < 0:
        nul = len(blob)
    return blob[offset:nul]


def _extract_dat_from_elf64(elf_bytes: bytes, symbol_name: str) -> bytes:
    """Extract the raw ICU CommonData payload from a 64-bit little-endian ELF."""
    if len(elf_bytes) < 64 or elf_bytes[:4] != ELF_MAGIC:
        raise ValueError("input file is not a valid ELF binary")
    if elf_bytes[4] != ELFCLASS64 or elf_bytes[5] != ELFDATA2LSB:
        raise ValueError("only 64-bit little-endian ELF inputs are supported")

    e_shoff = struct.unpack_from("<Q", elf_bytes, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", elf_bytes, 58)
    if e_shoff == 0 or e_shnum == 0 or e_shentsize < 64:
        raise ValueError("ELF section header table is missing or invalid")
    if e_shoff + e_shentsize * e_shnum > len(elf_bytes):
        raise ValueError("ELF section header table extends past EOF")

    sections = []
    for i in range(e_shnum):
        base = e_shoff + i * e_shentsize
        sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size, sh_link, sh_info, sh_addralign, sh_entsize = (
            struct.unpack_from("<IIQQQQIIQQ", elf_bytes, base)
        )
        sections.append(
            {
                "name_off": sh_name,
                "type": sh_type,
                "flags": sh_flags,
                "addr": sh_addr,
                "offset": sh_offset,
                "size": sh_size,
                "link": sh_link,
                "info": sh_info,
                "entsize": sh_entsize,
            }
        )

    shstr = sections[e_shstrndx]
    shstr_bytes = elf_bytes[shstr["offset"] : shstr["offset"] + shstr["size"]]
    for sec in sections:
        sec["name"] = _read_cstr(shstr_bytes, sec["name_off"]).decode("ascii", errors="ignore")

    target_sym = symbol_name.encode("ascii")
    for sec in sections:
        if sec["type"] not in (SHT_SYMTAB, SHT_DYNSYM):
            continue
        entsize = sec["entsize"]
        if entsize < 24 or sec["link"] >= len(sections):
            continue
        str_sec = sections[sec["link"]]
        str_bytes = elf_bytes[str_sec["offset"] : str_sec["offset"] + str_sec["size"]]
        count = sec["size"] // entsize
        for j in range(count):
            sym_off = sec["offset"] + j * entsize
            st_name, _st_info, _st_other, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", elf_bytes, sym_off)
            if st_shndx == 0 or st_shndx >= len(sections):
                continue
            if _read_cstr(str_bytes, st_name) != target_sym:
                continue
            target_sec = sections[st_shndx]
            if target_sec["type"] == SHT_NOBITS:
                continue
            if st_value >= target_sec["addr"]:
                file_off = target_sec["offset"] + (st_value - target_sec["addr"])
            else:
                file_off = target_sec["offset"]
            sec_end = target_sec["offset"] + target_sec["size"]
            file_end = file_off + st_size if st_size > 0 else sec_end
            if file_end > sec_end or file_end > len(elf_bytes):
                raise ValueError(f"symbol {symbol_name} exceeds section bounds")
            return bytes(elf_bytes[file_off:file_end])

    # Fallback: scan .rodata for a valid ICU CommonData header.
    rodata_sections = [s for s in sections if s["name"] == ".rodata" and s["type"] != SHT_NOBITS]
    for sec in rodata_sections:
        start = sec["offset"]
        end = start + sec["size"]
        pos = start
        while pos + 24 <= end:
            if elf_bytes[pos + 2] == MAGIC1 and elf_bytes[pos + 3] == MAGIC2:
                try:
                    _validate_header(elf_bytes, pos)
                    return bytes(elf_bytes[pos:end])
                except ValueError:
                    pass
            pos += DATA_ALIGN

    raise ValueError(f"could not locate symbol '{symbol_name}' or ICU CommonData magic in .rodata")


def _escape_asm_string(path: str) -> str:
    return path.replace("\\", "\\\\").replace('"', '\\"')


def compile_shared_library(
    dat_bytes: bytes,
    output_path: str,
    symbol_name: str,
    soname: str,
    cc: str,
) -> None:
    """Emit a zero-DT_NEEDED shared object exporting `symbol_name` from `dat_bytes`."""
    compiler = shutil.which(cc)
    if compiler is None:
        raise RuntimeError(f"C compiler not found: {cc}")

    out_abs = os.path.abspath(output_path)
    out_dir = os.path.dirname(out_abs)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="shrink-icudata-") as tmpdir:
        dat_path = os.path.join(tmpdir, "icudata.dat")
        asm_path = os.path.join(tmpdir, "icudata.S")
        with open(dat_path, "wb") as f:
            f.write(dat_bytes)

        asm_source = (
            ".section .rodata\n"
            f".balign {DATA_ALIGN}\n"
            f".globl {symbol_name}\n"
            f".type {symbol_name}, @object\n"
            f"{symbol_name}:\n"
            f'.incbin "{_escape_asm_string(dat_path)}"\n'
            f".size {symbol_name}, .-{symbol_name}\n"
            '.section .note.GNU-stack,"",@progbits\n'
        )
        with open(asm_path, "w", encoding="ascii", newline="\n") as f:
            f.write(asm_source)

        cmd = [
            compiler,
            "-shared",
            "-nostdlib",
            f"-Wl,-soname,{soname},-Bsymbolic,-z,now",
            "-o",
            out_abs,
            asm_path,
        ]
        subprocess.run(cmd, check=True)


def _build_synthetic_dat(
    entries: Sequence[Tuple[str, bytes]],
    header_size: int = 160,
    data_version: Tuple[int, int, int, int] = (72, 1, 0, 0),
) -> bytes:
    """Build a valid synthetic little-endian ICU CommonData blob for unit tests."""
    ordered = sorted(((n.encode("ascii"), d) for n, d in entries), key=lambda item: item[0])
    header = bytearray(header_size)
    struct.pack_into("<HBB", header, 0, header_size, MAGIC1, MAGIC2)
    struct.pack_into(
        "<HHBBBB4s4B4B",
        header,
        4,
        20,  # sizeof(UDataInfo)
        0,   # reservedWord
        0,   # isBigEndian
        0,   # charsetFamily (ASCII)
        2,   # sizeofUChar
        0,   # reservedByte
        DATA_FORMAT_CMND,
        1, 0, 0, 0,
        *data_version,
    )
    if header_size > 32:
        note = b"synthetic-icu-copyright-padding"
        header[24 : 24 + len(note)] = note

    count = len(ordered)
    table_size = 4 + count * 8
    name_offsets: List[int] = []
    name_blob = bytearray()
    for name_bytes, _data in ordered:
        name_offsets.append(table_size + len(name_blob))
        name_blob.extend(name_bytes)
        name_blob.append(0)

    first_data_off = _align_up(table_size + len(name_blob), DATA_ALIGN)
    toc_pad = first_data_off - (table_size + len(name_blob))

    data_offsets: List[int] = []
    data_blob = bytearray()
    cur = first_data_off
    for _name_bytes, payload in ordered:
        aligned = _align_up(cur, DATA_ALIGN)
        data_blob.extend(b"\x00" * (aligned - cur))
        cur = aligned
        data_offsets.append(cur)
        data_blob.extend(payload)
        cur += len(payload)

    toc = bytearray(table_size)
    struct.pack_into("<I", toc, 0, count)
    for idx in range(count):
        struct.pack_into("<II", toc, 4 + idx * 8, name_offsets[idx], data_offsets[idx])

    return bytes(header) + bytes(toc) + bytes(name_blob) + (b"\x00" * toc_pad) + bytes(data_blob)


def _build_synthetic_elf64(rodata_payload: bytes, symbol_name: str) -> bytes:
    """Construct a minimal 64-bit little-endian ELF containing `symbol_name` in `.rodata`."""
    sym_name_bytes = symbol_name.encode("ascii") + b"\x00"
    strtab = b"\x00" + sym_name_bytes
    shstrtab = b"\x00.rodata\x00.symtab\x00.strtab\x00.shstrtab\x00"

    rodata_off = _align_up(64, 16)
    rodata_size = len(rodata_payload)
    symtab_off = _align_up(rodata_off + rodata_size, 8)
    symtab = struct.pack("<IBBHQQ", 0, 0, 0, 0, 0, 0) + struct.pack(
        "<IBBHQQ",
        1,              # st_name -> symbol_name
        (1 << 4) | 1,   # STB_GLOBAL | STT_OBJECT
        0,              # st_other
        1,              # st_shndx -> .rodata
        0x1000,         # st_value
        rodata_size,    # st_size
    )
    strtab_off = symtab_off + len(symtab)
    shstr_off = strtab_off + len(strtab)
    shoff = _align_up(shstr_off + len(shstrtab), 8)

    buf = bytearray(shoff + 5 * 64)
    # ELF header
    buf[0:16] = ELF_MAGIC + bytes([ELFCLASS64, ELFDATA2LSB, 1, 0]) + b"\x00" * 8
    struct.pack_into("<HHIQQQIHHHHHH", buf, 16, 3, 62, 1, 0, 0, shoff, 0, 64, 0, 0, 64, 5, 4)

    buf[rodata_off : rodata_off + rodata_size] = rodata_payload
    buf[symtab_off : symtab_off + len(symtab)] = symtab
    buf[strtab_off : strtab_off + len(strtab)] = strtab
    buf[shstr_off : shstr_off + len(shstrtab)] = shstrtab

    def write_shdr(idx: int, name_off: int, sh_type: int, flags: int, addr: int, off: int, size: int, link: int, info: int, align: int, entsize: int) -> None:
        struct.pack_into("<IIQQQQIIQQ", buf, shoff + idx * 64, name_off, sh_type, flags, addr, off, size, link, info, align, entsize)

    write_shdr(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    write_shdr(1, 1, 1, 2, 0x1000, rodata_off, rodata_size, 0, 0, 16, 0)        # .rodata
    write_shdr(2, 9, SHT_SYMTAB, 0, 0, symtab_off, len(symtab), 3, 1, 8, 24)    # .symtab
    write_shdr(3, 17, 3, 0, 0, strtab_off, len(strtab), 0, 0, 1, 0)             # .strtab
    write_shdr(4, 25, 3, 0, 0, shstr_off, len(shstrtab), 0, 0, 1, 0)            # .shstrtab
    return bytes(buf)


def run_self_test() -> int:
    """Run unit tests for ICU CommonData parsing, selection, repacking, and ELF extraction."""
    # Deliberately supply lengths that are multiples of 16 bytes (realistic aligned
    # resources) plus one unaligned entry to test 16B padding behavior.
    fixture_entries = [
        ("icudt72l/af.res", b"AF_DECOY" * 4),
        ("icudt72l/cnvalias.icu", b"CNVALIAS" * 6),
        ("icudt72l/curr/root.res", b"CURR_ROOT_SHOULD_NOT_MATCH" * 2),
        ("icudt72l/pool.res", b"POOL_RES" * 8),
        ("icudt72l/res_index.res", b"RES_INDEX_DATA!!" * 3),
        ("icudt72l/root.res", b"TOP_ROOT" * 5),
        ("icudt72l/zoneinfo64.res", b"ZONEINFO64_BYTES" * 4 + b"TAIL!"),
        ("icudt72l/zu.res", b"ZU_DECOY" * 2),
    ]
    raw_dat = _build_synthetic_dat(fixture_entries, header_size=160)
    raw_elf = _build_synthetic_elf64(raw_dat, DEFAULT_SYMBOL)

    extracted_dat = _extract_dat_from_elf64(raw_elf, DEFAULT_SYMBOL)
    assert extracted_dat == raw_dat, "ELF symbol extraction did not return exact .dat bytes"

    parsed = parse_common_data(extracted_dat)
    assert len(parsed.entries) == len(fixture_entries)
    assert parsed.data_version == (72, 1, 0, 0)

    # Request in unsorted order to verify repacked TOC sorting.
    req = ["zoneinfo64.res", "root.res", "cnvalias.icu", "res_index.res", "pool.res"]
    selected = select_entries(parsed, req)
    selected_names = [e.name.decode("ascii") for e in selected]
    expected_names = [
        "icudt72l/cnvalias.icu",
        "icudt72l/pool.res",
        "icudt72l/res_index.res",
        "icudt72l/root.res",
        "icudt72l/zoneinfo64.res",
    ]
    assert selected_names == expected_names, f"unexpected selected names: {selected_names}"

    repacked = repack_common_data(parsed, selected)
    assert len(repacked) < len(raw_dat), "repacked .dat should be smaller than fixture"
    reparsed = verify_repacked_data(repacked, selected)
    assert [e.name.decode("ascii") for e in reparsed.entries] == expected_names
    assert reparsed.header_size == HEADER_OUT_SIZE

    # Verify raw payload SHA-256 against the exact original unpadded fixture bytes.
    orig_map = {n: d for n, d in fixture_entries}
    for entry in reparsed.entries:
        name = entry.name.decode("ascii")
        expected_raw = orig_map[name]
        got_raw = entry.data[: len(expected_raw)]
        assert _sha256(got_raw) == _sha256(expected_raw), f"payload mismatch for {name}"
        assert all(b == 0 for b in entry.data[len(expected_raw) :]), f"non-zero pad for {name}"

    # Verify missing entry fails strictly.
    try:
        select_entries(parsed, ["cnvalias.icu", "nonexistent.res"])
    except ValueError as exc:
        assert "nonexistent.res" in str(exc)
    else:
        raise AssertionError("expected ValueError for missing ICU entry")

    # Verify corrupted magic fails strictly.
    bad_dat = bytearray(raw_dat)
    bad_dat[2] = 0x00
    try:
        parse_common_data(bytes(bad_dat))
    except ValueError:
        pass
    else:
        raise AssertionError("expected ValueError for corrupted ICU magic")

    # Verify fallback .rodata scan (when symbol table omits icudt72_dat).
    unnamed_elf = _build_synthetic_elf64(raw_dat, "other_symbol")
    scanned_dat = _extract_dat_from_elf64(unnamed_elf, DEFAULT_SYMBOL)
    assert len(parse_common_data(scanned_dat).entries) == len(fixture_entries)

    print(
        f"shrink-icudata self-test OK: {len(fixture_entries)} -> {len(reparsed.entries)} entries, "
        f"{len(raw_dat)} -> {len(repacked)} bytes"
    )
    return 0


def parse_entries_arg(raw: str) -> List[str]:
    entries = [part.strip() for part in raw.split(",") if part.strip()]
    if not entries:
        raise ValueError("--entries must contain at least one entry name")
    return entries


def main(argv: Optional[Iterable[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Shrink libicudata.so.72.1 to a minimal CommonData subset.")
    parser.add_argument("--input", help="Path to input libicudata.so.72.1")
    parser.add_argument("--output", help="Path to output shrunk libicudata.so.72.1")
    parser.add_argument(
        "--output-dat",
        help="Optional path to also write the intermediate repacked .dat binary",
    )
    parser.add_argument(
        "--entries",
        default=",".join(DEFAULT_ENTRIES),
        help=f"Comma-separated ICU data entries to retain (default: {','.join(DEFAULT_ENTRIES)})",
    )
    parser.add_argument("--symbol", default=DEFAULT_SYMBOL, help=f"Exported data symbol (default: {DEFAULT_SYMBOL})")
    parser.add_argument("--soname", default=DEFAULT_SONAME, help=f"Output ELF SONAME (default: {DEFAULT_SONAME})")
    parser.add_argument("--cc", default="cc", help="C compiler command (default: cc)")
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit tests and exit")
    args = parser.parse_args(list(argv) if argv is not None else None)

    if args.self_test:
        return run_self_test()

    if not args.input or not args.output:
        parser.error("--input and --output are required unless --self-test is set")

    requested = parse_entries_arg(args.entries)

    with open(args.input, "rb") as f:
        elf_bytes = f.read()

    raw_dat = _extract_dat_from_elf64(elf_bytes, args.symbol)
    common = parse_common_data(raw_dat)
    selected = select_entries(common, requested)
    repacked = repack_common_data(common, selected)
    verify_repacked_data(repacked, selected)

    if args.output_dat:
        dat_abs = os.path.abspath(args.output_dat)
        dat_dir = os.path.dirname(dat_abs)
        if dat_dir:
            os.makedirs(dat_dir, exist_ok=True)
        with open(dat_abs, "wb") as f:
            f.write(repacked)

    compile_shared_library(
        dat_bytes=repacked,
        output_path=args.output,
        symbol_name=args.symbol,
        soname=args.soname,
        cc=args.cc,
    )

    out_size = os.path.getsize(args.output)
    kept_summary = ", ".join(e.name.decode("ascii") for e in selected)
    print(
        f"wrote {args.output} ({out_size} bytes, dat={len(repacked)} bytes, "
        f"entries={len(selected)}/{len(common.entries)}: {kept_summary})"
    )
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"error: {exc}", file=sys.stderr)
        raise SystemExit(1)
