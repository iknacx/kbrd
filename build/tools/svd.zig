const std = @import("std");
const parser = @import("svd/parser.zig");
const emitter = @import("svd/emitter.zig");
const sanitizer = @import("svd/sanitizer.zig");

const adapter = @import("svd/adapters/nrf54.zig");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();

    _ = args.skip();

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

    try adapter.transform(allocator, peripherals);
    try sanitizer.sanitize(allocator, peripherals, interrupts);

    const outf = try std.Io.Dir.cwd().createFile(init.io, out, .{});
    defer outf.close(init.io);

    var buffer: [4096]u8 = undefined;
    var outw = outf.writer(init.io, &buffer);
    const w = &outw.interface;

    try emitter.emit(adapter.AdapterData, w, peripherals, interrupts);
    try w.flush();
}
