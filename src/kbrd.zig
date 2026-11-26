const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");
const analog = @import("kbrd/scan/analog.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = @ptrCast(&_start),
    };

    vt.setInterrupt(.saadc, &analog.saadcIRQ);
    vt.setInterrupt(.gpiote30_0, &buttonIRQ);
    vt.setInterrupt(.serial21, &Uart21.interrupt);

    break :blk vt;
};

const PRESS_THRESHOLD: i16 = 2000;
var reset_mask: std.atomic.Value(bool) = .init(false);

fn initButton() void {
    pac.p0_s.pin_cnf[0].write(.{ .dir = .input, .pull = .pullup, .input = .connect });
    const gpiote = pac.gpiote30_s;
    gpiote.config[0].write(.{ .mode = .event, .port = 0, .psel = 0, .polarity = .hi_to_lo });
    gpiote.events_in[0].write(.{ .events_in = .not_generated });
    pac.Interrupt.enable(.gpiote30_0);
    gpiote.intenset0.write(.{ .in0 = .set });
}

fn buttonIRQ() callconv(pac.interrupt) void {
    pac.gpiote30_s.events_in[0].write(.{ .events_in = .not_generated });
    reset_mask.store(true, .release);
}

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
    initButton();
    analog.init(.{});

    uart.send("Hello world, from kbrd!\r\n");

    var frames: u32 = 0;
    var seen_mask: u32 = 0;
    var msg_buf: [192]u8 = undefined;
    while (true) {
        var cleared = false;
        const samples = blk: {
            asm volatile ("cpsid i" ::: .{ .memory = true });
            defer asm volatile ("cpsie i\nisb" ::: .{ .memory = true });
            if (reset_mask.swap(false, .acq_rel)) {
                cleared = true;
                break :blk analog.poll();
            }
            if (analog.poll()) |buf| break :blk buf;

            asm volatile ("wfi" ::: .{ .memory = true });
            break :blk null;
        };

        if (cleared) {
            seen_mask = 0;
            uart.send("mask cleared\r\n");
        }
        const s = samples orelse continue;

        var live_mask: u32 = 0;
        for (0..analog.rows_count) |m| {
            for (0..analog.cols_count) |c| {
                if (s[c * analog.rows_count + m] > PRESS_THRESHOLD) {
                    live_mask |= @as(u32, 1) << @intCast(m * analog.cols_count + c);
                }
            }
        }
        seen_mask |= live_mask;

        frames +%= 1;
        if (frames % 2_000 != 0) continue;

        for (0..analog.rows_count) |m| {
            var pos: usize = 0;
            const head = std.fmt.bufPrint(msg_buf[pos..], "m{d}:", .{m}) catch continue;
            pos += head.len;
            for (0..analog.cols_count) |c| {
                const val = std.fmt.bufPrint(msg_buf[pos..], " {d: >4}", .{s[c * analog.rows_count + m]}) catch break;
                pos += val.len;
            }
            if (pos + 2 <= msg_buf.len) {
                msg_buf[pos] = '\r';
                msg_buf[pos + 1] = '\n';
                pos += 2;
            }
            uart.send(msg_buf[0..pos]);
        }

        var pos: usize = 0;
        if (std.fmt.bufPrint(msg_buf[pos..], "live:", .{})) |h| pos += h.len else |_| {}
        pos += formatMask(msg_buf[pos..], live_mask);
        if (std.fmt.bufPrint(msg_buf[pos..], " | seen:", .{})) |h| pos += h.len else |_| {}
        pos += formatMask(msg_buf[pos..], seen_mask);
        const t = analog.dbg_end_ticks;
        if (std.fmt.bufPrint(msg_buf[pos..], " | t={d}.{d}us\r\n", .{ t / 16, (t % 16) * 10 / 16 })) |h| pos += h.len else |_| {}
        uart.send(msg_buf[0..pos]);
    }
}

fn formatMask(buf: []u8, mask: u32) usize {
    var pos: usize = 0;
    for (0..analog.rows_count) |m| {
        if (pos >= buf.len) break;
        buf[pos] = ' ';
        pos += 1;
        for (0..analog.cols_count) |c| {
            if (pos >= buf.len) break;
            const bit = @as(u32, 1) << @intCast(m * analog.cols_count + c);
            buf[pos] = if ((mask & bit) != 0) '1' else '0';
            pos += 1;
        }
    }
    return pos;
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
