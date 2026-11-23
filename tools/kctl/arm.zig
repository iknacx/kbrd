const std = @import("std");
const patcher = @import("patcher.zig");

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

const MovwSaved = struct {
    rd: u4,
    imm: u16,
};

fn decodeMov(buf: []const u8, off: usize, kind: MovKind) !struct { imm: u16, rd: u4 } {
    if (off + 4 > buf.len) return error.OutOfBoundsRelocation;
    const hw1 = patcher.readU16(buf, off);
    const hw2 = patcher.readU16(buf, off + 2);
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

    const hw1 = (patcher.readU16(buf, off) & ~@as(u16, 0x040F)) | (i << 10) | imm4;
    const hw2 = (patcher.readU16(buf, off + 2) & ~@as(u16, 0x70FF)) | (imm3 << 12) | imm8;

    patcher.writeU16(buf, off, hw1);
    patcher.writeU16(buf, off + 2, hw2);
}

fn findPairedMovwLo(
    buf: []const u8,
    rels: []const std.elf.Elf32.Rel,
    movt_idx: usize,
    target_shdr: std.elf.Elf32.Shdr,
    sym_idx: u24,
    rd: u4,
) !u16 {
    var i = movt_idx;
    while (i > 0) {
        i -= 1;
        const r = rels[i];
        if (@as(R_ARM, @fromBackingInt(@intCast(r.info.type))) != .thm_movw_abs_nc) continue;
        if (r.info.sym != sym_idx) continue;
        const off = try patcher.resolveSectionFileOffset(target_shdr, r.offset);
        const d = try decodeMov(buf, off, .movw);
        if (d.rd == rd) return d.imm;
    }

    for (rels[movt_idx + 1 ..]) |r| {
        if (@as(R_ARM, @fromBackingInt(@intCast(r.info.type))) != .thm_movw_abs_nc) continue;
        if (r.info.sym != sym_idx) continue;
        const off = try patcher.resolveSectionFileOffset(target_shdr, r.offset);
        const d = try decodeMov(buf, off, .movw);
        if (d.rd == rd) return d.imm;
    }

    return error.UnpairedMovt;
}

pub fn patchRelocSection(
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

    const rels = try patcher.readSectionStructs(std.elf.Elf32.Rel, gpa, buf, rel_shdr.offset, count);
    defer gpa.free(rels);

    // Save pre-patch MOVW (rd, imm16) so MOVT pairing sees the original low16 for carry.
    const orig_lo = try gpa.alloc(?MovwSaved, count);
    defer gpa.free(orig_lo);
    @memset(orig_lo, null);

    for (rels, 0..) |rel, idx| {
        const r_type: R_ARM = @fromBackingInt(@intCast(rel.info.type));
        if (rel.info.sym >= syms.len) return error.InvalidSymbolIndex;
        const sym = syms[rel.info.sym];
        const sym_in_xip = patcher.isInXip(sym.value);

        switch (r_type) {
            .none, .v4bx => {},

            .abs32, .target1 => {
                const file_off = try patcher.resolveSectionFileOffset(target_shdr, rel.offset);
                if (file_off + 4 > buf.len) return error.OutOfBoundsRelocation;
                const old = patcher.readU32(buf, file_off);
                if (!sym_in_xip) {
                    if (patcher.isInXip(old)) return error.UnexpectedRelocTarget;
                    continue;
                }
                if (!patcher.isInXip(old)) return error.UnexpectedRelocTarget;
                patcher.writeU32(buf, file_off, old +% delta);
            },

            .thm_movw_abs_nc => {
                if (!sym_in_xip) continue;
                const file_off = try patcher.resolveSectionFileOffset(target_shdr, rel.offset);
                const d = try decodeMov(buf, file_off, .movw);
                orig_lo[idx] = .{ .rd = d.rd, .imm = d.imm };
                encodeMov(buf, file_off, @truncate(d.imm +% delta));
            },

            .thm_movt_abs => {
                const file_off = try patcher.resolveSectionFileOffset(target_shdr, rel.offset);
                const d = try decodeMov(buf, file_off, .movt);
                if (!sym_in_xip) {
                    if (patcher.isInXip(@as(u32, d.imm) << 16)) return error.UnexpectedRelocTarget;
                    continue;
                }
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
                if (!patcher.isInXip(old_32)) return error.UnexpectedRelocTarget;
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

test "MOVW/MOVT encode and decode roundtrip with 64KB carry" {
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

    const delta: u32 = 0x0000_F000 -% patcher.LINK_BASE;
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
