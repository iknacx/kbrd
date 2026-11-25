import os
import struct
import zlib
import gdb

PAGE_SIZE = 0x1000
LINK_BASE = 0x1000_0000
FOOTER_MAGIC = 0xF007

TARGETS = {
    0x00054B15: ("l15", 0x0017D000),
    0x00054B10: ("l15", 0x0017D000),
    0x00054B05: ("l15", 0x0017D000),
    0x054BC20A: ("lm20", 0x001FD000),
    0x054BC20B: ("lm20", 0x001FD000),
}
SLOT_BINS = {0xB007: "boot", 0xC0DE: "kbrd"}

_loaded = {}


def _read_u32(inf, addr):
    return struct.unpack("<I", inf.read_memory(addr, 4))[0]


def _page_count(byte_len):
    return (byte_len + 16 + PAGE_SIZE - 1) // PAGE_SIZE


def _detect_target(inf):
    part = _read_u32(inf, 0x00FFC31C)
    if part not in TARGETS:
        raise gdb.GdbError(f"unsupported FICR.INFO.PART: 0x{part:08x}")
    return TARGETS[part]


def _xip_sections(elf_path, slot_addr):
    with open(elf_path, "rb") as f:
        data = f.read()

    e_shoff = struct.unpack_from("<I", data, 32)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 46)
    shs = [struct.unpack_from("<10I", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
    str_off = shs[e_shstrndx][4]

    secs = []
    for sh_name, sh_type, sh_flags, sh_addr, _, sh_size, *_ in shs:
        if (sh_flags & 0x2) and sh_type != 8 and sh_size > 0 and LINK_BASE <= sh_addr < LINK_BASE + 0x200000:
            end = data.find(b"\x00", str_off + sh_name)
            name = data[str_off + sh_name : end].decode()
            secs.append((name, sh_addr - LINK_BASE + slot_addr))
    return secs


def _elf_flat_size(elf_path):
    with open(elf_path, "rb") as f:
        data = f.read()

    e_phoff = struct.unpack_from("<I", data, 28)[0]
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 42)
    hi = 0
    for i in range(e_phnum):
        p_type, _, _, p_paddr, p_filesz, *_ = struct.unpack_from("<8I", data, e_phoff + i * e_phentsize)
        if p_type == 1 and p_filesz > 0:
            hi = max(hi, p_paddr + p_filesz)
    return hi - LINK_BASE if hi >= LINK_BASE else hi


def _stub_end(stub_path):
    # stub builds stripped in ReleaseSmall, so __code_end comes from PT_LOAD bounds.
    hi = _elf_flat_size(stub_path)
    return (hi + PAGE_SIZE - 1) & ~(PAGE_SIZE - 1)


def _load_elf_at(elf_path, slot_addr):
    secs = _xip_sections(elf_path, slot_addr)
    text_addr = next((a for n, a in secs if n == ".text"), slot_addr)
    args = " ".join(f"-s {n} 0x{a:x}" for n, a in secs)

    confirm = gdb.parameter("confirm")
    gdb.execute("set confirm off")
    try:
        if elf_path in _loaded:
            try:
                # Address-based removal avoids relative/realpath mismatches in GDB.
                gdb.execute(f"remove-symbol-file -a 0x{_loaded[elf_path][1]:x}", to_string=True)
            except gdb.error:
                pass
        gdb.execute(f"add-symbol-file {elf_path} {args}")
        _loaded[elf_path] = (slot_addr, text_addr)
    finally:
        gdb.execute(f"set confirm {'on' if confirm else 'off'}")


def _scan_slots(inf, mem_start, mem_end):
    pages = (mem_end - mem_start) // PAGE_SIZE
    best = {}
    offset = 0
    step = 0

    for _ in range(pages):
        offset = (offset + step) % pages
        footer_addr = mem_end - offset * PAGE_SIZE - 16
        raw = bytes(inf.read_memory(footer_addr, 16))
        magic, kind, index, length, chksum = struct.unpack("<HHIII", raw)

        if magic != FOOTER_MAGIC or length == 0 or length > (pages * PAGE_SIZE - 16):
            step = 1
            continue

        n_pages = _page_count(length)
        if offset + n_pages > pages:
            step = 1
            continue

        step = n_pages
        if kind not in SLOT_BINS:
            continue

        slot_addr = footer_addr - (n_pages * PAGE_SIZE - 16)
        payload = bytes(inf.read_memory(slot_addr, length))
        if (zlib.crc32(payload) & 0xFFFFFFFF) != chksum:
            continue

        prev = best.get(kind)
        if prev is None or ((index - prev[0]) & 0xFFFFFFFF) < 0x8000_0000:
            best[kind] = (index, slot_addr)

    return {k: addr for k, (_, addr) in best.items()}


def _try_vtor_fast(inf, suffix):
    vtor = _read_u32(inf, 0xE000ED08)
    if vtor == 0 or any(addr == vtor for addr, _ in _loaded.values()):
        return True

    for kind, prefix in SLOT_BINS.items():
        elf = f"zig-out/bin/{prefix}_{suffix}"
        if not os.path.exists(elf):
            continue
        length = _elf_flat_size(elf)
        footer_addr = vtor + _page_count(length) * PAGE_SIZE - 16
        try:
            magic, f_kind, _, f_len, _ = struct.unpack("<HHIII", bytes(inf.read_memory(footer_addr, 16)))
        except gdb.MemoryError:
            continue
        if magic == FOOTER_MAGIC and f_kind == kind and f_len == length:
            _load_elf_at(elf, vtor)
            return True
    return False


class SyncSyms(gdb.Command):
    """Scan Memory.zig RRAM slots and reload relocated boot/kbrd symbols."""

    def __init__(self):
        super().__init__("sync-syms", gdb.COMMAND_USER)

    def invoke(self, arg, from_tty):
        inf = gdb.selected_inferior()
        suffix, mem_end = _detect_target(inf)
        mem_start = _stub_end(f"zig-out/bin/stub_{suffix}")
        found = _scan_slots(inf, mem_start, mem_end)

        for kind, addr in found.items():
            elf = f"zig-out/bin/{SLOT_BINS[kind]}_{suffix}"
            if os.path.exists(elf):
                _load_elf_at(elf, addr)


def _on_stop(event):
    try:
        inf = gdb.selected_inferior()
        if inf.pid == 0:
            return
        suffix, _ = _detect_target(inf)
        _try_vtor_fast(inf, suffix)
    except Exception:
        pass


SyncSyms()
gdb.events.stop.connect(_on_stop)
