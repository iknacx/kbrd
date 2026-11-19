const std = @import("std");
const parser = @import("parser.zig");
const emitter = @import("emitter.zig");
const sanitizer = @import("sanitizer.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();

    _ = args.skip();

    const arch_str = args.next() orelse return error.NoArch;
    const arch = std.meta.stringToEnum(emitter.Arch, arch_str) orelse return error.InvalidArch;
    const in = args.next() orelse return error.NoInput;
    const out = args.next() orelse return error.NoOutput;

    const inf = try std.Io.Dir.cwd().openFile(init.io, in, .{ .mode = .read_only });
    defer inf.close(init.io);

    const size = try inf.length(init.io);

    var mmap = try inf.createMemoryMap(init.io, .{
        .len = size,
        .protection = .{ .read = true },
    });

    defer mmap.destroy(init.io);

    const allocator = init.arena.allocator();

    const peripherals, const interrupts = try parser.parse(allocator, mmap.memory);

    try sanitizer.sanitize(allocator, peripherals, interrupts);

    const outf = try std.Io.Dir.cwd().createFile(init.io, out, .{});
    defer outf.close(init.io);

    var buffer: [4096]u8 = undefined;
    var outw = outf.writer(init.io, &buffer);
    const w = &outw.interface;

    try emitter.emit(w, arch, peripherals, interrupts);
    try w.flush();
}
