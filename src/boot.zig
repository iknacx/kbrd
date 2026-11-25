// kbrd bootloader
// * how to flash
//
// in gdb:
// > mon reset halt
// > mon nrf54l_load zig-out/bin/boot_l15
// > mon reset run

const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");
const recovery = @import("boot/recovery.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = @ptrCast(&_start),
    };

    vt.setInterrupt(.timer20, &timerHandle);
    vt.setInterrupt(.gpiote30_0, &gpioteHandle);
    vt.setInterrupt(.serial21, &Uart21.interrupt);
    break :blk vt;
};

var led_on = true;
var rx_buf: [bp.CHUNK_SIZE + 4]u8 align(4) = undefined;
var cancel_recovery: std.atomic.Value(bool) = .init(false);

pub export fn _start(start: u32, limit: u32, reason: u8) callconv(pac.interrupt) noreturn {
    lib.startup.initMemory();
    lib.startup.initHFXO();

    asm volatile ("cpsie i" ::: .{ .memory = true });

    main(start, limit, reason) catch |err| @panic(@errorName(err));
    @panic("main exited");
}

pub fn main(start: u32, limit: u32, reason: u8) !void {
    var mem = lib.Memory.init(start, limit - start);

    // 0xFA: kbrd panic/lockup; 0xDF: explicit DFU request from kbrd.
    if (reason == 0xFA or reason == 0xDF) {
        try recover(&mem);
    }

    if (mem.find(.code, 0)) |slot| {
        jump(@intFromPtr(slot.data.ptr), &mem);
    }

    try recover(&mem);
}

fn jump(base: u32, mem: *const lib.Memory) noreturn {
    // TODO: delete this when jumping to NS
    pac.spu00_s.periph[12].perm.write(.{ .secattr = .secure, .dmasec = .secure });
    if (mem.find(.flpr, 0)) |flpr| {
        pac.vpr00_s.initpc.write(.{ .initpc = @intFromPtr(flpr.data.ptr) });
    }

    asm volatile ("cpsid i" ::: .{ .memory = true });

    pac.power_s.gpregret[1].write(.{ .gpregret = 0xA0 });
    lib.Nvm.invalidateCache();

    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    scb_vtor.* = base;

    const stack: *const volatile u32 = @ptrFromInt(base);
    const reset: *const volatile u32 = @ptrFromInt(base + 4);
    const handler: *const fn () callconv(pac.interrupt) noreturn = @ptrFromInt(reset.*);

    asm volatile (
        \\dsb
        \\msr msp, %[stack_val]
        \\isb
        \\bx %[jump_addr]
        :
        : [stack_val] "r" (stack.*),
          [jump_addr] "r" (handler),
        : .{ .memory = true });

    unreachable;
}

pub fn recover(mem: *lib.Memory) !void {
    const p0 = pac.p0_s;
    const p2 = pac.p2_s;

    p0.pin_cnf[0].write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    p2.pin_cnf[0].write(.{
        .dir = .output,
        .input = .disconnect,
    });

    const gpiote = pac.gpiote30_s;
    gpiote.config[0].write(.{
        .mode = .event,
        .port = 0,
        .psel = 0,
        .polarity = .hi_to_lo,
    });

    // setup interrupt
    pac.Interrupt.enable(.gpiote30_0);
    gpiote.intenset0.write(.{ .in0 = .set });

    const timer = pac.timer20_s;
    timer.cc[0].write(.{ .cc = 500_000 });
    timer.prescaler.write(.{ .prescaler = 4 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

    // setup interrupt and start timer
    pac.Interrupt.enable(.timer20);
    timer.intenset.write(.{ .compare0 = .set });
    timer.tasks_start.write(.{ .tasks_start = .trigger });

    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
        .cancel = &cancel_recovery,
    });
    uart.bind();

    var app_base: u32 = 0;
    try uart.startRX(1);
    while (true) {
        const event: enum { none, uart, cancel } = blk: {
            asm volatile ("cpsid i" ::: .{ .memory = true });
            defer asm volatile ("cpsie i\nisb" ::: .{ .memory = true });

            if (try uart.pollSync(&.{ 0xAA, 0x55 })) break :blk .uart;
            if (cancel_recovery.swap(false, .acq_rel)) break :blk .cancel;

            asm volatile ("wfi" ::: .{ .memory = true });
            break :blk .none;
        };

        sw: switch (event) {
            .none => {},

            .uart => {
                if (handleKctl(&uart, mem) catch |err| switch (err) {
                    error.Canceled => continue :sw .cancel,
                    else => null,
                }) |base| {
                    app_base = base;
                    break;
                }

                try uart.startRX(1);
            },

            .cancel => {
                if (mem.find(.code, 0)) |found| {
                    app_base = @intFromPtr(found.data.ptr);
                    break;
                }

                if (!uart.rx_active.load(.acquire)) try uart.startRX(1);
            },
        }
    }

    uart.deinit();

    // timer: disable interrupts
    timer.intenclr.write(.{ .compare0 = .clear });
    pac.Interrupt.disable(.timer20);

    // timer: stop and clear register
    timer.tasks_stop.write(.{ .tasks_stop = .trigger });
    timer.bitmode.write(.{});
    timer.prescaler.write(.{});
    timer.cc[0].write(.{});
    timer.shorts.write(.{});

    // gpiote: disable interrupts
    gpiote.intenclr0.write(.{ .in0 = .clear });
    pac.Interrupt.disable(.gpiote30_0);

    // gpiote: clear register
    gpiote.config[0].write(.{});
    p0.pin_cnf[0].write(.{});
    p2.pin_cnf[0].write(.{});

    jump(app_base, mem);
}

fn timerHandle() callconv(pac.interrupt) void {
    const p2 = pac.p2_s;
    const timer = pac.timer20_s;

    // clear interrupt
    timer.events_compare[0].write(.{ .events_compare = .not_generated });

    led_on = !led_on;

    if (led_on) {
        p2.outclr.write(.{ .pin0 = .clear });
    } else {
        p2.outset.write(.{ .pin0 = .set });
    }
}

fn gpioteHandle() callconv(pac.interrupt) void {
    const p2 = pac.p2_s;
    const gpiote = pac.gpiote30_s;

    // clear interrupt
    gpiote.events_in[0].write(.{ .events_in = .not_generated });

    // turn led off
    p2.outclr.write(.{ .pin0 = .clear });

    cancel_recovery.store(true, .release);
}

fn handleKctl(uart: *Uart21, mem: *lib.Memory) !?u32 {
    defer cancel_recovery.store(false, .release);

    while (true) {
        const hdr = try recovery.recvHeader(uart);

        switch (hdr.id) {
            .probe => {
                recovery.probe(uart, mem, hdr.payload.probe);
                return null;
            },

            .flash => {
                if (!try recovery.flash(uart, mem, hdr.payload.flash)) return null;
            },

            .cancel => {
                recovery.sendStatus(uart, .ok);
                return null;
            },

            .boot => {
                if (mem.find(.code, 0)) |found| {
                    recovery.sendStatus(uart, .ok);
                    return @intFromPtr(found.data.ptr);
                }
                recovery.sendStatus(uart, .invalid_state);
            },

            else => {
                recovery.sendStatus(uart, .bad_cmd);
                return null;
            },
        }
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
