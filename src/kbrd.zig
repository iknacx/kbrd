const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.serial21, &Uart21.interrupt);

    break :blk vt;
};

pub export fn _start() noreturn {
    lib.startup.initMemory();
    lib.startup.initHFXO();

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    main() catch {};
    while (true) asm volatile ("wfe");
}

var rx_buf: [1024]u8 align(4) = undefined;

pub fn main() !void {
    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
    });

    uart.bind();
    uart.send("Hello world, from kbrd!\r\n");

    if (pac.vpr00_s.initpc.read().initpc != 0) {
        pac.vpr00_s.cpurun.write(.{ .en = .running });
    }
}

pub noinline fn panic(msg: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    asm volatile ("cpsid i"
        :
        : [ptr] "{r0}" (msg.ptr),
          [len] "{r1}" (msg.len),
        : .{ .memory = true });
    pac.power_s.gpregret[0].write(.{ .gpregret = 0xFA });
    @as(*volatile u32, @ptrFromInt(0xE000ED0C)).* = 0x05FA0004;
    asm volatile ("dsb" ::: .{ .memory = true });
    while (true) {}
}
