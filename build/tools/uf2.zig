const std = @import("std");

const UF2Block = extern struct {
    const block_size = 256;

    magic_start: u64 = 0x9e5d51570a324655,
    flags: u32 = 0x00002000, // family id
    target_addr: u32,
    block_length: u32 = block_size,
    block_index: u32,
    block_count: u32,
    family_id: u32 = 0xe48bff56, // RP2040 specific
    data: [256]u8 = undefined,
    unused: [220]u8 = undefined,
    magic_end: u32 = 0x0ab16f30,
};

const crc_tab = blk: {
    @setEvalBranchQuota(3000);
    var tab: [256]u32 = undefined;

    for (0..256) |i| {
        var value = i << 24;

        for (0..8) |_| {
            if (value & (1 << 31) != 0) {
                value = (value << 1) ^ 0x4c11db7;
            } else {
                value = value << 1;
            }
        }

        tab[i] = @truncate(value);
    }

    break :blk tab;
};

fn crc32(data: []const u8) u32 {
    var crc: u32 = 0xffffffff;
    for (0..data.len) |i| {
        crc = crc_tab[((crc >> 24) & 0xff) ^ data[i]] ^ (crc << 8);
    }

    return crc;
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();

    // skip program name
    _ = args.skip();

    const in = args.next() orelse return error.NoInput;
    const out = args.next() orelse return error.NoOutput;

    const in_file = try std.Io.Dir.cwd().openFile(init.io, in, .{ .mode = .read_write });
    defer in_file.close(init.io);
    const size = try in_file.length(init.io);

    const aligned = std.mem.alignForward(usize, size, UF2Block.block_size);
    const block_count = aligned / UF2Block.block_size;

    var block = UF2Block{
        .block_index = 0,
        .target_addr = 0x10000000,
        .block_count = @intCast(block_count),
    };

    @memset(&block.data, 0xFF);
    @memset(&block.unused, 0xFF);

    _ = try in_file.readPositionalAll(init.io, &block.data, 0);

    if (!std.mem.eql(u8, block.data[block.data.len - 4 ..], "\xcc\xcc\xcc\xcc")) {
        std.log.err("crc placeholder got corrupted or overwritten", .{});
        return error.NoCRCPlaceHolder;
    }

    const crc = crc32(block.data[0 .. block.data.len - 4]);
    block.data[block.data.len - 4] = @truncate(crc >> 0x00);
    block.data[block.data.len - 3] = @truncate(crc >> 0x08);
    block.data[block.data.len - 2] = @truncate(crc >> 0x10);
    block.data[block.data.len - 1] = @truncate(crc >> 0x18);

    const out_file = try std.Io.Dir.cwd().createFile(init.io, out, .{});
    defer out_file.close(init.io);

    var raw: []const u8 = @ptrCast(&block);
    _ = try out_file.writePositionalAll(init.io, raw, 0);

    var read_offs: usize = 256;
    var write_offs: usize = 512;

    for (1..block_count) |index| {
        block.target_addr += UF2Block.block_size;
        block.block_index = @intCast(index);
        @memset(&block.data, 0xFF);

        _ = try in_file.readPositionalAll(init.io, &block.data, read_offs);

        raw = @ptrCast(&block);
        _ = try out_file.writePositionalAll(init.io, raw, write_offs);

        read_offs += UF2Block.block_size;
        write_offs += @sizeOf(UF2Block);
    }
}
