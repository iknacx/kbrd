const pac = @import("pac");
const lib = @import("lib");

const Uart = lib.Uart;

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    const vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    break :blk vt;
};

var uart: Uart = .{};

pub export fn _start() noreturn {
    lib.startup.initMemory();

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    main() catch {};
    while (true) asm volatile ("wfe");
}

pub fn main() !void {
    lib.startup.initHFXO();

    // init uart in port 1, tx: 9, rx: 8
    uart.init(1, 9, 8);

    try uart.writer.print("\r\nKBD v0.0.1 - Main Firmware", .{});
    try uart.writer.print("\r\nSend the payload or type help", .{});
    try uart.writer.print("\r\nTesting flasher in another slot", .{});
    try uart.writer.print("\r\n>", .{});
    try uart.writer.flush();

    if (pac.vpr00_s.initpc.read().initpc != 0) {
        pac.vpr00_s.cpurun.write(.{ .en = .running });
    }

    // var buf: [2]u8 = undefined;
    while (true) {
        // try uart.reader.readSliceAll(&buf);
        // try uart.writer.writeAll(&buf);
        // try uart.reader.streamExact(&uart.writer, 1);
        uart.size = 3;
        const b = try uart.reader.take(3);
        try uart.writer.writeAll(b);
        try uart.writer.flush();
    }

    while (true) asm volatile ("wfe");
}
