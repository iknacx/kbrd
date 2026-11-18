const std = @import("std");
const patcher = @import("patcher.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();

    const first = args.next() orelse return usage();
    if (std.mem.eql(u8, first, "patch")) {
        const elf_path = args.next() orelse return usage();
        const addr_str = args.next() orelse return usage();
        const out_path = args.next() orelse return usage();

        const slot_addr = try std.fmt.parseInt(u32, addr_str, 0);
        const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, elf_path, init.gpa, .unlimited);
        defer init.gpa.free(elf_bytes);

        const flat = try patcher.patchElf(init.gpa, elf_bytes, slot_addr);
        defer init.gpa.free(flat);

        const out = try std.Io.Dir.cwd().createFile(init.io, out_path, .{});
        defer out.close(init.io);
        try out.writeStreamingAll(init.io, flat);

        std.log.info("patched {s} -> {s} ({d} bytes @ 0x{x:0>8})", .{ elf_path, out_path, flat.len, slot_addr });
        return;
    }

    const bin_path = args.next() orelse return usage();
    const slot_arg = args.next();
    try flashSerial(init, first, bin_path, slot_arg);
}

fn usage() error{InvalidArgs} {
    std.log.err(
        \\usage:
        \\  flasher patch <elf> <slot_addr> <out.bin>
        \\  flasher <device> <elf_or_bin> [slot_addr]
    , .{});
    return error.InvalidArgs;
}

fn flashSerial(init: std.process.Init, device: []const u8, path: []const u8, slot_arg: ?[]const u8) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .unlimited);
    defer init.gpa.free(raw);

    var patched: ?[]u8 = null;
    defer if (patched) |p| init.gpa.free(p);

    const payload = if (raw.len >= 4 and std.mem.eql(u8, raw[0..4], std.elf.MAGIC)) blk: {
        const addr_str = slot_arg orelse return error.MissingSlotAddress;
        const slot_addr = try std.fmt.parseInt(u32, addr_str, 0);
        patched = try patcher.patchElf(init.gpa, raw, slot_addr);
        break :blk patched.?;
    } else raw;

    const serial = try std.Io.Dir.openFileAbsolute(init.io, device, .{ .mode = .read_write });
    defer serial.close(init.io);

    var rbuf: [1024]u8 = undefined;
    var __r = serial.readerStreaming(init.io, &rbuf);
    const reader = &__r.interface;

    var wbuf: [1024]u8 = undefined;
    var __w = serial.writerStreaming(init.io, &wbuf);
    const writer = &__w.interface;

    var state = try std.posix.tcgetattr(serial.handle);
    state.iflag = .{};
    state.oflag = .{};
    state.lflag = .{};

    state.cflag.CSIZE = .CS8;
    state.cflag.CREAD = true;
    state.cflag.CLOCAL = true;
    state.cflag.PARENB = false;
    state.cflag.CSTOPB = false;
    state.cflag.CRTSCTS = false;

    var cflag: u32 = @backingInt(state.cflag);
    cflag = (cflag & ~@as(u32, 0x100f)) | @backingInt(std.os.linux.speed_t.B115200);
    state.cflag = @fromBackingInt(cflag);

    state.cc[@backingInt(std.os.linux.V.MIN)] = 0;
    state.cc[@backingInt(std.os.linux.V.TIME)] = 10;

    try std.posix.tcsetattr(serial.handle, .FLUSH, state);
    _ = std.os.linux.ioctl(serial.handle, std.os.linux.T.CFLSH, 2); // TCIOFLUSH

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try writer.writeInt(u32, @intCast(payload.len), .little);
    try writer.flush();

    var ack = try reader.take(2);
    if (!std.mem.eql(u8, ack, "OK")) return error.HeaderACKFailed;

    try writer.writeAll(payload);
    try writer.flush();

    ack = try reader.take(2);
    if (!std.mem.eql(u8, ack, "OK")) return error.PayloadACKFailed;
}
