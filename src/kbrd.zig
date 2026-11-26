const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");
const digital = @import("kbrd/scan/digital.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = @ptrCast(&_start),
    };

    vt.setInterrupt(.timer20, &digital.timerIRQ);
    vt.setInterrupt(.serial21, &Uart21.interrupt);

    break :blk vt;
};

pub export fn _start(start: u32, limit: u32) callconv(pac.interrupt) noreturn {
    lib.startup.initMemory();
    lib.startup.initHFXO();

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    main(start, limit) catch {};
    while (true) asm volatile ("wfe");
}

var rx_buf: [1024]u8 align(4) = undefined;

pub fn main(start: u32, limit: u32) !void {
    _ = start;
    _ = limit;
    // const mem = lib.Memory.init(start, limit - start);
    // if (mem.find(.flpr, 0)) |flpr| {
    //     pac.spu00_s.periph[12].perm.write(.{ .secattr = .secure, .dmasec = .secure });
    //     pac.vpr00_s.initpc.write(.{ .initpc = @intFromPtr(flpr.data.ptr) });
    //     pac.vpr00_s.cpurun.write(.{ .en = .running });
    // }

    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
    });

    uart.bind();
    digital.init();

    uart.send("Hello world, from kbrd!\r\n");

    var prev: u32 = 0;
    var msg_buf: [32]u8 = undefined;
    while (true) {
        const cur = blk: {
            asm volatile ("cpsid i" ::: .{ .memory = true });
            defer asm volatile ("cpsie i\nisb" ::: .{ .memory = true });
            if (digital.poll()) |m| break :blk m;

            asm volatile ("wfi" ::: .{ .memory = true });
            break :blk null;
        } orelse continue;

        const diff = cur ^ prev;
        if (diff == 0) continue;

        for (0..digital.rows.len) |r| {
            for (0..digital.cols.len) |c| {
                const bit = @as(u32, 1) << @intCast(r * digital.cols.len + c);
                if ((diff & bit) != 0) {
                    const msg = std.fmt.bufPrint(
                        &msg_buf,
                        "r{d} c{d} {s}\r\n",
                        .{ r, c, if ((cur & bit) != 0) "down" else "up" },
                    ) catch continue;
                    uart.send(msg);
                }
            }
        }
        prev = cur;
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
