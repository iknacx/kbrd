const pac = @import("pac");
const driver = @import("driver");

const Uart = driver.Uart;

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;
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
    // copy data section flash->ram
    const data_size: u32 = @intFromPtr(&__data_size);
    const data_ptr: [*]u32 = @ptrCast(&__data_start);
    const data_load_ptr: [*]const u32 = @ptrCast(&__data_load_start);
    for (0..data_size / 4) |i| data_ptr[i] = data_load_ptr[i];

    // initialize bss section
    const bss_ptr: [*]u32 = @ptrCast(&__bss_start);
    const bss_size: usize = @intFromPtr(&__bss_size);
    for (0..bss_size / 4) |i| bss_ptr[i] = 0;

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    main() catch {};
    while (true) asm volatile ("wfe");
}

pub fn main() !void {
    // initialize HFXO (crystal oscillator)
    pac.clock_s.tasks_xostart.write(.{ .tasks_xostart = .trigger });
    while (pac.clock_s.events_xostarted.read().events_xostarted != .generated) {}
    pac.clock_s.events_xostarted.write(.{ .events_xostarted = .not_generated });

    // init uart in port 1, tx: 9, rx: 8
    uart.init(1, 9, 8);

    try uart.writer.print("\r\nKBD v0.0.1 - Main Firmware", .{});
    try uart.writer.print("\r\nSend the payload or type help", .{});
    try uart.writer.print("\r\nTesting flasher in another slot", .{});
    try uart.writer.print("\r\n>", .{});
    try uart.writer.flush();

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
