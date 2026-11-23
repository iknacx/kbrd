const std = @import("std");
const patcher = @import("patcher.zig");

fn encodeHi20(buf: []u8, off: usize, addr: u32) !void {
    if (off + 4 > buf.len) return error.OutOfBoundsRelocation;
    const inst = patcher.readU32(buf, off);
    if ((inst & 0x7F) != 0x37) return error.InvalidRiscvEncoding;
    // Compensate for sign-extended 12-bit LO12 immediate.
    const hi20 = (addr +% 0x800) & 0xFFFF_F000;
    patcher.writeU32(buf, off, (inst & 0x0000_0FFF) | hi20);
}

fn encodeLo12I(buf: []u8, off: usize, addr: u32) !void {
    if (off + 4 > buf.len) return error.OutOfBoundsRelocation;
    const inst = patcher.readU32(buf, off);
    switch (inst & 0x7F) {
        0x03, 0x07, 0x13, 0x67 => {},
        else => return error.InvalidRiscvEncoding,
    }
    const lo12 = (addr & 0xFFF) << 20;
    patcher.writeU32(buf, off, (inst & 0x000F_FFFF) | lo12);
}

fn encodeLo12S(buf: []u8, off: usize, addr: u32) !void {
    if (off + 4 > buf.len) return error.OutOfBoundsRelocation;
    const inst = patcher.readU32(buf, off);
    switch (inst & 0x7F) {
        0x23, 0x27 => {},
        else => return error.InvalidRiscvEncoding,
    }
    const imm12 = addr & 0xFFF;
    const imm_hi = (imm12 & 0xFE0) << 20;
    const imm_lo = (imm12 & 0x01F) << 7;
    patcher.writeU32(buf, off, (inst & 0x01FF_F07F) | imm_hi | imm_lo);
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
    const count = rel_shdr.size / @sizeOf(std.elf.Elf32.Rela);
    if (rel_shdr.size % @sizeOf(std.elf.Elf32.Rela) != 0) return error.InvalidRelocationSection;

    const rels = try patcher.readSectionStructs(std.elf.Elf32.Rela, gpa, buf, rel_shdr.offset, count);
    defer gpa.free(rels);

    for (rels) |rel| {
        const r_type: std.elf.R_RISCV = @fromBackingInt(@intCast(rel.info.type));
        if (rel.info.sym >= syms.len) return error.InvalidSymbolIndex;
        const sym = syms[rel.info.sym];
        const sym_in_xip = patcher.isInXip(sym.value);
        const old_addr = sym.value +% @as(u32, @bitCast(rel.addend));

        switch (r_type) {
            .NONE, .ALIGN, .RELAX => {},

            .@"32", .HI20, .LO12_I, .LO12_S => {
                if (!sym_in_xip) {
                    if (patcher.isInXip(old_addr)) return error.UnexpectedRelocTarget;
                    continue;
                }
                if (!patcher.isInXip(old_addr)) return error.UnexpectedRelocTarget;
                const file_off = try patcher.resolveSectionFileOffset(target_shdr, rel.offset);
                const new_addr = old_addr +% delta;

                switch (r_type) {
                    .@"32" => {
                        if (file_off + 4 > buf.len) return error.OutOfBoundsRelocation;
                        if (patcher.readU32(buf, file_off) != old_addr) return error.UnexpectedRelocTarget;
                        patcher.writeU32(buf, file_off, new_addr);
                    },
                    .HI20 => try encodeHi20(buf, file_off, new_addr),
                    .LO12_I => try encodeLo12I(buf, file_off, new_addr),
                    .LO12_S => try encodeLo12S(buf, file_off, new_addr),
                    else => unreachable,
                }
            },

            .BRANCH,
            .JAL,
            .CALL,
            .CALL_PLT,
            .PCREL_HI20,
            .PCREL_LO12_I,
            .PCREL_LO12_S,
            .RVC_BRANCH,
            .RVC_JUMP,
            .@"32_PCREL",
            => {
                if (target_in_xip != sym_in_xip) return error.CrossRegionRelativeRelocation;
            },

            .GPREL_I, .GPREL_S => {
                if (sym_in_xip) return error.UnsupportedRelocation;
            },

            else => return error.UnsupportedRelocation,
        }
    }
}

fn evalHiLoI(hi_inst: u32, lo_inst: u32) u32 {
    const hi: u32 = hi_inst & 0xFFFF_F000;
    const lo_signed: i32 = @as(i32, @bitCast(lo_inst)) >> 20;
    return hi +% @as(u32, @bitCast(lo_signed));
}

fn evalHiLoS(hi_inst: u32, lo_inst: u32) u32 {
    const hi: u32 = hi_inst & 0xFFFF_F000;
    const imm12: u32 = ((lo_inst >> 20) & 0xFE0) | ((lo_inst >> 7) & 0x1F);
    const lo_signed: i32 = @as(i12, @bitCast(@as(u12, @truncate(imm12))));
    return hi +% @as(u32, @bitCast(lo_signed));
}

test "HI20 + LO12_I/LO12_S handle positive and negative signed 12-bit offsets" {
    const targets = [_]u32{ 0x0017_A318, 0x0017_A7FF, 0x0017_A800, 0x0017_AFFF, 0x0000_0000 };

    for (targets) |addr| {
        // lui a1, 0; addi a1, a1, 0; sw a0, 0(a1)
        var code = [_]u8{
            0xb7, 0x05, 0x00, 0x00,
            0x93, 0x85, 0x05, 0x00,
            0x23, 0xa0, 0xa5, 0x00,
        };

        try encodeHi20(&code, 0, addr);
        try encodeLo12I(&code, 4, addr);
        try encodeLo12S(&code, 8, addr);

        const hi = patcher.readU32(&code, 0);
        const lo_i = patcher.readU32(&code, 4);
        const lo_s = patcher.readU32(&code, 8);

        try std.testing.expectEqual(addr, evalHiLoI(hi, lo_i));
        try std.testing.expectEqual(addr, evalHiLoS(hi, lo_s));
    }
}
