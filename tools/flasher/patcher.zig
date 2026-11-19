const std = @import("std");

pub const LINK_BASE: u32 = 0x1000_0000;
pub const MAX_XIP_LEN: u32 = 0x0020_0000;

pub const R_ARM = enum(u8) {
    none = 0,
    abs32 = 2,
    rel32 = 3,
    thm_call = 10,
    thm_jump24 = 30,
    target1 = 38,
    v4bx = 40,
    prel31 = 42,
    thm_movw_abs_nc = 47,
    thm_movt_abs = 48,
    thm_movw_prel_nc = 49,
    thm_movt_prel = 50,
    thm_jump19 = 51,
    thm_pc8 = 53,
    thm_pc12 = 54,
    thm_alu_prel_11_0 = 55,
    thm_jump11 = 102,
    thm_jump8 = 103,
    _,
};

const MovKind = enum { movw, movt };

const LoadSeg = struct {
    paddr: u32,
    offset: u32,
    filesz: u32,
};

fn isInXip(addr: u32) bool {
    return addr >= LINK_BASE and addr - LINK_BASE < MAX_XIP_LEN;
}

fn readU16(buf: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, buf[off..][0..2], .little);
}

fn writeU16(buf: []u8, off: usize, val: u16) void {
    std.mem.writeInt(u16, buf[off..][0..2], val, .little);
}

fn readU32(buf: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, buf[off..][0..4], .little);
}

fn writeU32(buf: []u8, off: usize, val: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], val, .little);
}

fn decodeMov(buf: []const u8, off: usize, kind: MovKind) !struct { imm: u16, rd: u4 } {
    if (off + 4 > buf.len) return error.OutOfBoundsRelocation;
    const hw1 = readU16(buf, off);
    const hw2 = readU16(buf, off + 2);
    const expected_op: u16 = switch (kind) {
        .movw => 0xF240,
        .movt => 0xF2C0,
    };
    if ((hw1 & 0xFBF0) != expected_op or (hw2 & 0x8000) != 0) {
        return error.InvalidMovEncoding;
    }

    const imm4: u16 = hw1 & 0x000F;
    const i: u16 = (hw1 >> 10) & 0x1;
    const imm3: u16 = (hw2 >> 12) & 0x7;
    const imm8: u16 = hw2 & 0x00FF;
    const rd: u4 = @truncate((hw2 >> 8) & 0xF);

    return .{
        .imm = (imm4 << 12) | (i << 11) | (imm3 << 8) | imm8,
        .rd = rd,
    };
}

fn encodeMov(buf: []u8, off: usize, imm: u16) void {
    const imm4: u16 = (imm >> 12) & 0xF;
    const i: u16 = (imm >> 11) & 0x1;
    const imm3: u16 = (imm >> 8) & 0x7;
    const imm8: u16 = imm & 0xFF;

    const hw1 = (readU16(buf, off) & ~@as(u16, 0x040F)) | (i << 10) | imm4;
    const hw2 = (readU16(buf, off + 2) & ~@as(u16, 0x70FF)) | (imm3 << 12) | imm8;

    writeU16(buf, off, hw1);
    writeU16(buf, off + 2, hw2);
}

fn resolveSectionFileOffset(shdr: std.elf.Elf32.Shdr, vaddr: u32) !usize {
    if (vaddr < shdr.addr) return error.OutOfBoundsRelocation;
    const rel_off = vaddr - shdr.addr;
    if (rel_off >= shdr.size) return error.OutOfBoundsRelocation;
    return shdr.offset + rel_off;
}

fn readSectionStructs(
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

fn findPairedMovwLo(
    buf: []const u8,
    rels: []const std.elf.Elf32.Rel,
    movt_idx: usize,
    target_shdr: std.elf.Elf32.Shdr,
    sym_idx: u24,
    rd: u4,
) !u16 {
    // Match the closest MOVW targeting the same (sym_idx, rd) so 16->32 bit carry is exact
    // even when LLVM interleaves instructions or adds an inline offset to a section symbol.
    var i = movt_idx;
    while (i > 0) {
        i -= 1;
        const r = rels[i];
        if (@as(R_ARM, @fromBackingInt(@intCast(r.info.type))) != .thm_movw_abs_nc) continue;
        if (r.info.sym != sym_idx) continue;
        const off = try resolveSectionFileOffset(target_shdr, r.offset);
        const d = try decodeMov(buf, off, .movw);
        if (d.rd == rd) return d.imm;
    }

    for (rels[movt_idx + 1 ..]) |r| {
        if (@as(R_ARM, @fromBackingInt(@intCast(r.info.type))) != .thm_movw_abs_nc) continue;
        if (r.info.sym != sym_idx) continue;
        const off = try resolveSectionFileOffset(target_shdr, r.offset);
        const d = try decodeMov(buf, off, .movw);
        if (d.rd == rd) return d.imm;
    }

    return error.UnpairedMovt;
}

const MovwSaved = struct {
    rd: u4,
    imm: u16,
};

fn patchArmRelocSection(
    buf: []u8,
    gpa: std.mem.Allocator,
    rel_shdr: std.elf.Elf32.Shdr,
    target_shdr: std.elf.Elf32.Shdr,
    syms: []const std.elf.Elf32.Sym,
    target_in_xip: bool,
    delta: u32,
) !void {
    const count = rel_shdr.size / @sizeOf(std.elf.Elf32.Rel);
    if (rel_shdr.size % @sizeOf(std.elf.Elf32.Rel) != 0) return error.InvalidRelocationSection;

    const rels = try readSectionStructs(std.elf.Elf32.Rel, gpa, buf, rel_shdr.offset, count);
    defer gpa.free(rels);

    // Save original MOVW (rd, imm16) before mutating buf so MOVT pairing sees pre-patch low16.
    const orig_lo = try gpa.alloc(?MovwSaved, count);
    defer gpa.free(orig_lo);
    @memset(orig_lo, null);

    for (rels, 0..) |rel, idx| {
        const r_type: R_ARM = @fromBackingInt(@intCast(rel.info.type));
        if (rel.info.sym >= syms.len) return error.InvalidSymbolIndex;
        const sym = syms[rel.info.sym];
        const sym_in_xip = isInXip(sym.value);

        switch (r_type) {
            .none, .v4bx => {},

            .abs32, .target1 => {
                if (!sym_in_xip) continue;
                const file_off = try resolveSectionFileOffset(target_shdr, rel.offset);
                if (file_off + 4 > buf.len) return error.OutOfBoundsRelocation;
                const old = readU32(buf, file_off);
                if (!isInXip(old)) return error.UnexpectedRelocTarget;
                writeU32(buf, file_off, old +% delta);
            },

            .thm_movw_abs_nc => {
                if (!sym_in_xip) continue;
                const file_off = try resolveSectionFileOffset(target_shdr, rel.offset);
                const d = try decodeMov(buf, file_off, .movw);
                orig_lo[idx] = .{ .rd = d.rd, .imm = d.imm };
                const new_lo: u16 = @truncate(d.imm +% delta);
                encodeMov(buf, file_off, new_lo);
            },

            .thm_movt_abs => {
                if (!sym_in_xip) continue;
                const file_off = try resolveSectionFileOffset(target_shdr, rel.offset);
                const d = try decodeMov(buf, file_off, .movt);
                const lo = blk: {
                    var j = idx;
                    while (j > 0) {
                        j -= 1;
                        if (orig_lo[j]) |saved| {
                            if (rels[j].info.sym == rel.info.sym and saved.rd == d.rd) {
                                break :blk saved.imm;
                            }
                        }
                    }
                    break :blk try findPairedMovwLo(buf, rels, idx, target_shdr, rel.info.sym, d.rd);
                };

                const old_32: u32 = (@as(u32, d.imm) << 16) | lo;
                if (!isInXip(old_32)) return error.UnexpectedRelocTarget;
                const new_32 = old_32 +% delta;
                encodeMov(buf, file_off, @truncate(new_32 >> 16));
            },

            .thm_call,
            .thm_jump24,
            .thm_jump19,
            .thm_jump11,
            .thm_jump8,
            .thm_pc8,
            .thm_pc12,
            .thm_alu_prel_11_0,
            .thm_movw_prel_nc,
            .thm_movt_prel,
            .rel32,
            .prel31,
            => {
                if (target_in_xip != sym_in_xip) return error.CrossRegionRelativeRelocation;
            },

            else => return error.UnsupportedRelocation,
        }
    }
}

const LoadBounds = struct {
    min_paddr: u32,
    max_paddr: u32,
};

fn readElfHeader(elf_bytes: []const u8) !std.elf.Header {
    var hr = std.Io.Reader.fixed(elf_bytes);
    const header = try std.elf.Header.read(&hr);

    if (header.is_64 or header.endian != .little) return error.UnsupportedElfFormat;
    if (header.type != .EXEC) return error.UnsupportedElfType;
    if (header.machine != .ARM) return error.UnsupportedArchitecture;
    return header;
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

/// Returns the flat binary payload size of a static ELF32 executable linked at `LINK_BASE`.
pub fn flatSize(elf_bytes: []const u8) !u32 {
    const header = try readElfHeader(elf_bytes);
    const bounds = try scanLoadSegments(null, elf_bytes, header, null);
    return bounds.max_paddr - bounds.min_paddr;
}

/// Patches a static ELF32 executable linked at `LINK_BASE` (`0x1000_0000`) for execution
/// at `slot_addr` and returns the contiguous flat binary payload covering all `XIP` `PT_LOAD` segments.
pub fn patchElf(gpa: std.mem.Allocator, elf_bytes: []const u8, slot_addr: u32) ![]u8 {
    const header = try readElfHeader(elf_bytes);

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

    for (shdrs) |s| {
        switch (s.type) {
            .REL => {
                if (s.info >= shdrs.len) return error.InvalidSectionLink;
                const target = shdrs[s.info];
                if (!target.flags.shf.ALLOC) continue;
                if (target.type == .NOBITS) return error.RelocInNoBitsSection;

                var target_loaded = false;
                for (segs.items) |seg| {
                    if (target.offset >= seg.offset and target.offset + target.size <= seg.offset + seg.filesz) {
                        target_loaded = true;
                        break;
                    }
                }
                if (!target_loaded) return error.RelocInUnloadedSection;

                if (s.link >= shdrs.len or shdrs[s.link].type != .SYMTAB) return error.MissingSymtab;
                const sym_shdr = shdrs[s.link];
                const sym_count = sym_shdr.size / @sizeOf(std.elf.Elf32.Sym);
                const syms = try readSectionStructs(std.elf.Elf32.Sym, gpa, buf, sym_shdr.offset, sym_count);
                defer gpa.free(syms);

                try patchArmRelocSection(buf, gpa, s, target, syms, isInXip(target.addr), delta);
            },
            .RELA => {
                if (s.info >= shdrs.len) return error.InvalidSectionLink;
                if (shdrs[s.info].flags.shf.ALLOC) return error.UnsupportedRelaSection;
            },
            else => {},
        }
    }

    const total_len = max_paddr - min_paddr;
    const flat = try gpa.alloc(u8, total_len);
    @memset(flat, 0);

    for (segs.items) |seg| {
        const dst_off = seg.paddr - min_paddr;
        @memcpy(flat[dst_off .. dst_off + seg.filesz], buf[seg.offset .. seg.offset + seg.filesz]);
    }

    return flat;
}

test "MOVW/MOVT encode and decode roundtrip with 64KB carry" {
    // 0x1000054e / 0x1000055e from kbd_l15: movw r1, #0x2004 / movt r1, #0x1000
    var code = [_]u8{
        0x42, 0xf2, 0x04, 0x01, // movw r1, #0x2004
        0xc1, 0xf2, 0x00, 0x01, // movt r1, #0x1000
    };

    const lo_dec = try decodeMov(&code, 0, .movw);
    const hi_dec = try decodeMov(&code, 4, .movt);
    try std.testing.expectEqual(@as(u16, 0x2004), lo_dec.imm);
    try std.testing.expectEqual(@as(u4, 1), lo_dec.rd);
    try std.testing.expectEqual(@as(u16, 0x1000), hi_dec.imm);
    try std.testing.expectEqual(@as(u4, 1), hi_dec.rd);

    // Move 0x1000_2004 -> slot 0x0000_F000 => 0x0001_1004 (carry into high 16 bits)
    const delta: u32 = 0x0000_F000 -% LINK_BASE;
    const old_32: u32 = (@as(u32, hi_dec.imm) << 16) | lo_dec.imm;
    const new_32 = old_32 +% delta;
    try std.testing.expectEqual(@as(u32, 0x0001_1004), new_32);

    encodeMov(&code, 0, @truncate(new_32));
    encodeMov(&code, 4, @truncate(new_32 >> 16));

    const lo_after = try decodeMov(&code, 0, .movw);
    const hi_after = try decodeMov(&code, 4, .movt);
    try std.testing.expectEqual(@as(u16, 0x1004), lo_after.imm);
    try std.testing.expectEqual(@as(u16, 0x0001), hi_after.imm);
    try std.testing.expectEqual(@as(u4, 1), lo_after.rd);
    try std.testing.expectEqual(@as(u4, 1), hi_after.rd);
}
