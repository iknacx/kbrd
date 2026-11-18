const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();

    const device = args.next() orelse {
        std.log.err("usage: flasher <device> <binary>", .{});
        return error.NoDevice;
    };

    const binpath = args.next() orelse {
        std.log.err("usage: flasher <device> <binary>", .{});
        return error.NoBinary;
    };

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

    const payload = try std.Io.Dir.cwd().openFile(init.io, binpath, .{});
    defer payload.close(init.io);

    const size = try payload.length(init.io);
    var mmap = try payload.createMemoryMap(init.io, .{
        .len = size,
        .protection = .{ .read = true, .write = false },
    });
    defer mmap.destroy(init.io);

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try writer.writeInt(u32, @intCast(size), .little);
    try writer.flush();

    var ack = try reader.take(2);
    if (!std.mem.eql(u8, ack, "OK")) return error.HeaderACKFailed;

    try writer.writeAll(mmap.memory);
    try writer.flush();

    ack = try reader.take(2);
    if (!std.mem.eql(u8, ack, "OK")) return error.PayloadACKFailed;
}
