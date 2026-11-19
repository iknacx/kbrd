const std = @import("std");
const Memory = @import("Memory");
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
    try flashSerial(init, first, bin_path);
}

fn usage() error{InvalidArgs} {
    std.log.err(
        \\usage:
        \\  flasher patch <elf> <slot_addr> <out.bin>
        \\  flasher <device> <elf>
    , .{});
    return error.InvalidArgs;
}

fn setupSerial(handle: std.Io.File.Handle, speed: std.posix.speed_t) !void {
    var state = try std.posix.tcgetattr(handle);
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
    cflag = (cflag & ~@as(u32, 0x100f)) | @backingInt(speed);
    state.cflag = @fromBackingInt(cflag);

    state.cc[@backingInt(std.os.linux.V.MIN)] = 0;
    state.cc[@backingInt(std.os.linux.V.TIME)] = 100;

    try std.posix.tcsetattr(handle, .FLUSH, state);
    _ = std.os.linux.ioctl(handle, std.os.linux.T.CFLSH, 2); // TCIOFLUSH
}

fn flashSerial(init: std.process.Init, device: []const u8, path: []const u8) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .unlimited);
    defer init.gpa.free(raw);

    const arch = try patcher.elfArch(raw);

    const kind: Memory.Slot.Kind = switch (arch) {
        .arm => .code,
        .rv32 => .flpr,
    };

    const payload_len = try patcher.flatSize(raw);

    const serial = try std.Io.Dir.openFileAbsolute(init.io, device, .{ .mode = .read_write });
    defer serial.close(init.io);
    try setupSerial(serial.handle, .B115200);

    var rbuf: [1024]u8 = undefined;
    var __r = serial.readerStreaming(init.io, &rbuf);
    const reader = &__r.interface;

    var wbuf: [1024]u8 = undefined;
    var __w = serial.writerStreaming(init.io, &wbuf);
    const writer = &__w.interface;

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try writer.writeInt(u32, payload_len, .little);
    try writer.writeInt(u16, @backingInt(kind), .little);
    try writer.flush();

    const addr = try reader.takeInt(u32, .little);
    if (addr == 0) return error.SlotAllocFailed;
    std.log.info("Slot({t}) address: 0x{x}, patching ELF..", .{ kind, addr });

    const patched = try patcher.patchElf(init.gpa, raw, addr);
    defer init.gpa.free(patched);
    std.log.info("ELF patched successfully, flashing 0x{x} bytes..", .{payload_len});

    const crc = std.hash.Crc32.hash(patched);

    try writer.writeAll(patched);
    try writer.writeInt(u32, crc, .little);
    try writer.flush();
    while (std.os.linux.errno(std.os.linux.tcdrain(serial.handle)) == .INTR) {}

    const ack = try reader.take(2);
    if (!std.mem.eql(u8, ack, "OK")) return error.PayloadACKFailed;
    std.log.info("Flashing at 0x{x} finished", .{addr});
}
