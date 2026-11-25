const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");
const recovery = @import("boot/recovery.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

extern const __code_end: u32;
extern const __code_limit: u32;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.timer20, &timerHandle);
    vt.setInterrupt(.gpiote30_0, &gpioteHandle);
    vt.setInterrupt(.serial21, &Uart21.interrupt);
    break :blk vt;
};

/// Prevent AP-LOCK so debugging works without ERASEALL.
fn enableDebugPort() void {
    const domain = &pac.tampc_s.protect.domain;
    inline for (.{ &domain.dbgen.ctrl, &domain.spiden.ctrl }) |ctrl| {
        ctrl.write(.{ .key = .key, .writeprotection = .clear });
        ctrl.write(.{ .key = .key, .value = .high });
    }
}

pub export fn _start() noreturn {
    enableDebugPort();

    lib.startup.initMemory();
    lib.startup.initHFXO();

    main() catch {};
    while (true) asm volatile ("wfe");
}

pub fn main() !void {
    const start = @intFromPtr(&__code_end);
    const limit = @intFromPtr(&__code_limit);
    var mem = lib.Memory.init(start, limit - start);

    const reason = pac.power_s.gpregret[0].read().gpregret;
    const stage = pac.power_s.gpregret[1].read().gpregret;
    const reas = pac.reset_s.resetreas.read();
    pac.power_s.gpregret[0].write(.{});
    pac.power_s.gpregret[1].write(.{});
    pac.reset_s.resetreas.write(.{ .sreq = .detected, .lockup = .detected });

    // 0xFA + sreq: explicit boot panic/fault; 0xB0 + lockup: fatal lockup inside boot.
    const is_boot = stage == 0xB0;
    const boot_fault = is_boot and reason == 0xFA and reas.sreq == .detected;
    const boot_lockup = is_boot and reas.lockup == .detected;
    if (boot_fault or boot_lockup) {
        try recover(&mem);
    }

    const is_app = stage == 0xA0;
    const app_reason: u8 = if (is_app and reas.lockup == .detected)
        0xFA
    else if (is_app and reas.sreq == .detected)
        reason
    else
        0;

    // jump straight into boot slot
    if (mem.find(.boot, 0)) |slot| {
        jump(@intFromPtr(slot.data.ptr), &mem, app_reason);
    }

    try recover(&mem);
}

fn jump(base: u32, mem: *const lib.Memory, app_reason: u8) noreturn {
    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    scb_vtor.* = base;

    pac.power_s.gpregret[1].write(.{ .gpregret = 0xB0 });

    const stack: *const volatile u32 = @ptrFromInt(base);
    const reset: *const volatile u32 = @ptrFromInt(base + 4);
    const handler: *const fn () callconv(pac.interrupt) noreturn = @ptrFromInt(reset.*);

    const start = @intFromPtr(mem.mem.ptr);
    const limit = start + mem.mem.len;

    asm volatile (
        \\dsb
        \\msr msp, %[stack_val]
        \\isb
        \\bx %[jump_addr]
        :
        : [stack_val] "r" (stack.*),
          [jump_addr] "r" (handler),
          [start] "{r0}" (start),
          [limit] "{r1}" (limit),
          [reason] "{r2}" (@as(u32, app_reason)),
        : .{ .memory = true });

    unreachable;
}

var rx_buf: [bp.CHUNK_SIZE + 4]u8 align(4) = undefined;
var cancel_recovery: std.atomic.Value(bool) = .init(false);
var led_phase: u3 = 0;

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

    p2.outset.write(.{ .pin0 = .set });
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

    led_phase = 0;
    const timer = pac.timer20_s;
    timer.cc[0].write(.{ .cc = 125_000 });
    timer.prescaler.write(.{ .prescaler = 4 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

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

    var base: u32 = 0;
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
                }) |b| {
                    base = b;
                    break;
                }

                try uart.startRX(1);
            },

            .cancel => {
                if (mem.find(.boot, 0)) |found| {
                    base = @intFromPtr(found.data.ptr);
                    break;
                }

                if (!uart.rx_active.load(.acquire)) try uart.startRX(1);
            },
        }
    }

    uart.deinit();

    // timer: disable interrupts and clear registers
    timer.intenclr.write(.{ .compare0 = .clear });
    pac.Interrupt.disable(.timer20);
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
    p2.outset.write(.{ .pin0 = .set });
    p2.pin_cnf[0].write(.{});

    // disable all interrupts
    asm volatile ("cpsid i" ::: .{ .memory = true });

    lib.Nvm.invalidateCache();

    jump(base, mem, 0);
}

fn timerHandle() callconv(pac.interrupt) void {
    pac.timer20_s.events_compare[0].write(.{ .events_compare = .not_generated });

    // 125ms per step: on, off, on, 625ms pause (active-low LED).
    const on = (@as(u8, 0b0000_0101) >> led_phase) & 1 != 0;
    if (on) {
        pac.p2_s.outclr.write(.{ .pin0 = .clear });
    } else {
        pac.p2_s.outset.write(.{ .pin0 = .set });
    }
    led_phase +%= 1;
}

fn gpioteHandle() callconv(pac.interrupt) void {
    const gpiote = pac.gpiote30_s;

    gpiote.events_in[0].write(.{ .events_in = .not_generated });
    pac.p2_s.outset.write(.{ .pin0 = .set });
    cancel_recovery.store(true, .release);
}

fn handleKctl(uart: *Uart21, mem: *lib.Memory) !?u32 {
    defer cancel_recovery.store(false, .release);

    while (true) {
        const hdr = try recovery.recvHeader(uart);

        switch (hdr.id) {
            .probe => {
                const spec = hdr.payload.probe;
                if (@as(lib.Memory.Slot.Kind, @fromBackingInt(spec.slot)) != .boot) {
                    recovery.sendStatus(uart, .invalid_state);
                    return null;
                }
                recovery.probe(uart, mem, spec);
                return null;
            },

            .flash => {
                const spec = hdr.payload.flash;
                if (@as(lib.Memory.Slot.Kind, @fromBackingInt(spec.slot)) != .boot) {
                    recovery.sendStatus(uart, .invalid_state);
                    return null;
                }
                if (!try recovery.flash(uart, mem, spec)) return null;
            },

            .cancel => {
                recovery.sendStatus(uart, .ok);
                return null;
            },

            .boot => {
                if (mem.find(.boot, 0)) |found| {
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

pub fn panic(msg: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    asm volatile ("bkpt #0"
        :
        : [ptr] "{r0}" (msg.ptr),
          [len] "{r1}" (msg.len),
        : .{ .memory = true });
    while (true) {
        asm volatile ("wfe");
    }
}
