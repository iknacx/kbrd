const std = @import("std");
const arm = @import("arm.zig");
const rv32 = @import("rv32.zig");

pub const LINK_BASE: u32 = 0x1000_0000;
pub const MAX_XIP_LEN: u32 = 0x0020_0000;

pub const Arch = enum { arm, rv32 };

const LoadSeg = struct {
    paddr: u32,
    offset: u32,
    filesz: u32,
};

const LoadBounds = struct {
    min_paddr: u32,
    max_paddr: u32,
};

pub fn isInXip(addr: u32) bool {
    return addr >= LINK_BASE and addr - LINK_BASE < MAX_XIP_LEN;
}

pub fn readU16(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

pub fn writeU16(buf: []u8, off: usize, val: u16) void {
    std.mem.writeInt(u16, buf[off..][0..2], val, .little);
}

pub fn readU32(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

pub fn writeU32(buf: []u8, off: usize, val: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], val, .little);
}

pub fn resolveSectionFileOffset(shdr: std.elf.Elf32.Shdr, vaddr: u32) !usize {
    if (vaddr < shdr.addr) return error.OutOfBoundsRelocation;
    const rel_off = vaddr - shdr.addr;
    if (rel_off >= shdr.size) return error.OutOfBoundsRelocation;
    return shdr.offset + rel_off;
}

pub fn readSectionStructs(
    comptime T: type,
    gpa: std.mem.Allocator,
    bytes: []const u8,
    offset: usize,
    count: usize,
) ![]T {
    const out = try gpa.alloc(T, count);
    errdefer gpa.free(out);
    if (offset > bytes.len) return error.UnexpectedEof;
    var r = std.Io.Reader.fixed(bytes[offset..]);
    for (out) |*item| item.* = try r.takeStruct(T, .little);
    return out;
}

fn readElfHeader(elf_bytes: []const u8) !struct { header: std.elf.Header, arch: Arch } {
    var hr = std.Io.Reader.fixed(elf_bytes);
    const header = try std.elf.Header.read(&hr);

    if (header.is_64 or header.endian != .little) return error.UnsupportedElfFormat;
    if (header.type != .EXEC) return error.UnsupportedElfType;

    const arch: Arch = switch (header.machine) {
        .ARM => .arm,
        .RISCV => .rv32,
        else => return error.UnsupportedArchitecture,
    };

    return .{ .header = header, .arch = arch };
}

fn scanLoadSegments(
    gpa: ?std.mem.Allocator,
    elf_bytes: []const u8,
    header: std.elf.Header,
    segs_out: ?*std.ArrayList(LoadSeg),
) !LoadBounds {
    if (header.phoff > elf_bytes.len) return error.UnexpectedEof;
    var pr = std.Io.Reader.fixed(elf_bytes[@intCast(header.phoff)..]);

    var min_paddr: u32 = std.math.maxInt(u32);
    var max_paddr: u32 = 0;
    var count: usize = 0;

    for (0..header.phnum) |_| {
        const p = try pr.takeStruct(std.elf.Elf32.Phdr, .little);
        if (p.type != .LOAD or p.filesz == 0) continue;
        if (!isInXip(p.paddr)) return error.UnexpectedLoadSegment;
        if (p.offset + p.filesz > elf_bytes.len) return error.InvalidSegmentBounds;

        if (segs_out) |segs| {
            try segs.append(gpa.?, .{ .paddr = p.paddr, .offset = p.offset, .filesz = p.filesz });
        }
        min_paddr = @min(min_paddr, p.paddr);
        max_paddr = @max(max_paddr, p.paddr + p.filesz);
        count += 1;
    }

    if (count == 0 or min_paddr != LINK_BASE) return error.MissingXipSegments;
    return .{ .min_paddr = min_paddr, .max_paddr = max_paddr };
}

fn validateRelocTarget(
    shdr: std.elf.Elf32.Shdr,
    shdrs: []const std.elf.Elf32.Shdr,
    segs: []const LoadSeg,
) !?std.elf.Elf32.Shdr {
    if (shdr.info >= shdrs.len) return error.InvalidSectionLink;
    const target = shdrs[shdr.info];
    if (!target.flags.shf.ALLOC) return null;
    if (target.type == .NOBITS) return error.RelocInNoBitsSection;

    var target_loaded = false;
    for (segs) |seg| {
        if (target.offset >= seg.offset and target.offset + target.size <= seg.offset + seg.filesz) {
            target_loaded = true;
            break;
        }
    }
    if (!target_loaded) return error.RelocInUnloadedSection;
    return target;
}

/// Returns the target architecture (`arm` or `rv32`) of a static ELF32 executable.
pub fn elfArch(elf_bytes: []const u8) !Arch {
    return (try readElfHeader(elf_bytes)).arch;
}

/// Returns the flat binary payload size of a static ELF32 executable linked at `LINK_BASE`.
pub fn flatSize(elf_bytes: []const u8) !u32 {
    const info = try readElfHeader(elf_bytes);
    const bounds = try scanLoadSegments(null, elf_bytes, info.header, null);
    return bounds.max_paddr - bounds.min_paddr;
}

/// Patches a static ELF32 executable (ARM or RV32) linked at `LINK_BASE` (`0x1000_0000`) for
/// execution at `slot_addr` and returns the contiguous flat binary covering all `XIP` `PT_LOAD` segments.
pub fn patchElf(gpa: std.mem.Allocator, elf_bytes: []const u8, slot_addr: u32) ![]u8 {
    const info = try readElfHeader(elf_bytes);
    const header = info.header;

    const shdrs = try readSectionStructs(std.elf.Elf32.Shdr, gpa, elf_bytes, @intCast(header.shoff), header.shnum);
    defer gpa.free(shdrs);

    var segs: std.ArrayList(LoadSeg) = .empty;
    defer segs.deinit(gpa);

    const bounds = try scanLoadSegments(gpa, elf_bytes, header, &segs);
    const min_paddr = bounds.min_paddr;
    const max_paddr = bounds.max_paddr;

    const buf = try gpa.dupe(u8, elf_bytes);
    defer gpa.free(buf);

    const delta: u32 = slot_addr -% LINK_BASE;
    var reloc_sections: usize = 0;

    for (shdrs) |s| {
        const expected: std.elf.SHT = switch (info.arch) {
            .arm => .REL,
            .rv32 => .RELA,
        };

        switch (s.type) {
            .REL, .RELA => {
                const target = (try validateRelocTarget(s, shdrs, segs.items)) orelse continue;
                if (s.type != expected) {
                    return if (s.type == .RELA) error.UnsupportedRelaSection else error.UnsupportedRelSection;
                }

                if (s.link >= shdrs.len or shdrs[s.link].type != .SYMTAB) return error.MissingSymtab;
                const sym_shdr = shdrs[s.link];
                const sym_count = sym_shdr.size / @sizeOf(std.elf.Elf32.Sym);
                const syms = try readSectionStructs(std.elf.Elf32.Sym, gpa, buf, sym_shdr.offset, sym_count);
                defer gpa.free(syms);

                switch (info.arch) {
                    .arm => try arm.patchRelocSection(buf, gpa, s, target, syms, isInXip(target.addr), delta),
                    .rv32 => try rv32.patchRelocSection(buf, gpa, s, target, syms, isInXip(target.addr), delta),
                }
                reloc_sections += 1;
            },
            else => {},
        }
    }

    if (reloc_sections == 0) return error.MissingRelocations;

    const total_len = max_paddr - min_paddr;
    const flat = try gpa.alloc(u8, total_len);
    @memset(flat, 0);

    for (segs.items) |seg| {
        const dst_off = seg.paddr - min_paddr;
        @memcpy(flat[dst_off .. dst_off + seg.filesz], buf[seg.offset .. seg.offset + seg.filesz]);
    }

    return flat;
}

test {
    _ = arm;
    _ = rv32;
}
