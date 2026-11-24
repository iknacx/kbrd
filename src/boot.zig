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

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

extern const __code_end: u32;
extern const __code_limit: u32;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.timer00, &timerHandle);
    vt.setInterrupt(.gpiote30_0, &gpioteHandle);
    vt.setInterrupt(.serial21, &Uart21.interrupt);
    break :blk vt;
};

/// prevent AP-LOCK so I can debug without ERASEALL (wasting RRAM endurance)
fn enableDebugPort() void {
    const domain = &pac.tampc_s.protect.domain;
    { // enable invasive debug
        const ctrl = &domain.dbgen.ctrl;
        ctrl.write(.{
            .key = .key,
            .writeprotection = .clear,
        });

        ctrl.write(.{
            .key = .key,
            .value = .high,
        });
    }

    { // enable secure invasive debug
        const ctrl = &domain.spiden.ctrl;
        ctrl.write(.{
            .key = .key,
            .writeprotection = .clear,
        });

        ctrl.write(.{
            .key = .key,
            .value = .high,
        });
    }
}

var led_on = true;
var rx_buf: [bp.CHUNK_SIZE + 4]u8 align(4) = undefined;
var button_pressed: std.atomic.Value(bool) = .init(false);

pub export fn _start() noreturn {
    enableDebugPort();

    lib.startup.initMemory();
    lib.startup.initHFXO();

    asm volatile ("cpsie i" ::: .{ .memory = true });

    main() catch {};
    while (true) asm volatile ("wfe");
}

pub fn main() !void {
    const start = @intFromPtr(&__code_end);
    const limit = @intFromPtr(&__code_limit);
    var mem = lib.Memory.init(start, limit - start);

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

    const timer = pac.timer00_s;
    timer.cc[0].write(.{ .cc = 500_000 });
    timer.prescaler.write(.{ .prescaler = 4 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

    // setup interrupt and start timer
    pac.Interrupt.enable(.timer00);
    timer.intenset.write(.{ .compare0 = .set });
    timer.tasks_start.write(.{ .tasks_start = .trigger });

    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
    });
    uart.bind();

    var app_base: u32 = 0;
    try uart.startRX(1);
    while (true) {
        const event: enum { none, uart, button } = blk: {
            asm volatile ("cpsid i" ::: .{ .memory = true });
            defer asm volatile ("cpsie i\nisb" ::: .{ .memory = true });

            if (try uart.pollSync(&.{ 0xAA, 0x55 })) break :blk .uart;
            if (button_pressed.swap(false, .acq_rel)) break :blk .button;

            asm volatile ("wfi" ::: .{ .memory = true });
            break :blk .none;
        };

        switch (event) {
            .none => {},

            .uart => {
                if (handleKctl(&uart, &mem) catch null) |base| {
                    app_base = base;
                    break;
                }

                try uart.startRX(1);
            },

            .button => if (mem.find(.code, 0)) |found| {
                app_base = @intFromPtr(found.data.ptr);
                break;
            },
        }
    }

    uart.deinit();

    // timer: disable interrupts
    timer.intenclr.write(.{ .compare0 = .clear });
    pac.Interrupt.disable(.timer00);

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

    // TODO: delete this when jumping to NS
    pac.spu00_s.periph[12].perm.write(.{ .secattr = .secure, .dmasec = .secure });
    if (mem.find(.flpr, 0)) |flpr| {
        pac.vpr00_s.initpc.write(.{ .initpc = @intFromPtr(flpr.data.ptr) });
    }

    // disable all interrupts
    asm volatile ("cpsid i" ::: .{ .memory = true });

    lib.Nvm.invalidateCache();

    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    scb_vtor.* = app_base;

    const app_stack: *const volatile u32 = @ptrFromInt(app_base);
    const app_reset: *const volatile u32 = @ptrFromInt(app_base + 4);

    const app_handler: *const fn () callconv(pac.interrupt) noreturn = @ptrFromInt(app_reset.*);

    asm volatile (
        \\dsb
        \\msr msp, %[stack_val]
        \\isb
        \\bx %[jump_addr]
        :
        : [stack_val] "r" (app_stack.*),
          [jump_addr] "r" (app_handler),
        : .{ .memory = true });

    unreachable;
}

fn sendStatus(uart: *Uart21, status: bp.Status) void {
    uart.send(std.mem.asBytes(&bp.Header{
        .id = .status,
        .payload = .{ .status = status },
    }));
}

fn timerHandle() callconv(pac.interrupt) void {
    const p2 = pac.p2_s;
    const timer = pac.timer00_s;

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

    button_pressed.store(true, .release);
}

fn allocSlot(mem: *lib.Memory, uart: *Uart21, spec: bp.SlotSpec) ?lib.Memory.Slot {
    return mem.alloc(@fromBackingInt(spec.slot), spec.size) catch |err| {
        sendStatus(uart, switch (err) {
            error.OutOfMemory => .oom,
            else => .invalid_state,
        });
        return null;
    };
}

fn handleKctl(uart: *Uart21, mem: *lib.Memory) !?u32 {
    while (true) {
        const hdr_raw = try uart.recv(@sizeOf(bp.Header));
        const hdr: *const bp.Header = @ptrCast(@alignCast(hdr_raw));

        switch (hdr.id) {
            .probe => {
                const spec = hdr.payload.probe;
                const next = allocSlot(mem, uart, spec) orelse return null;
                const prev = mem.find(@fromBackingInt(spec.slot), 0);

                uart.send(std.mem.asBytes(&bp.Header{
                    .id = .info,
                    .payload = .{ .info = .{
                        .next_addr = @intFromPtr(next.data.ptr),
                        .prev_addr = if (prev) |p| @intFromPtr(p.data.ptr) else 0,
                        .prev_size = if (prev) |p| p.footer.length else 0,
                        .prev_chksum = if (prev) |p| p.footer.chksum else 0,
                    } },
                }));
                return null;
            },

            .flash => {
                const spec = hdr.payload.flash;
                var target_slot = allocSlot(mem, uart, spec) orelse return null;
                sendStatus(uart, .ok);

                const nvm: lib.Nvm = .{
                    .min_addr = @intFromPtr(mem.mem.ptr),
                    .max_addr = @intFromPtr(mem.mem.ptr) + mem.mem.len,
                };

                var size: usize = spec.size;
                var offset: usize = 0;
                var retries: u8 = bp.MAX_RETRIES;
                const flashed = while (size != 0) {
                    const raw = try uart.recv(@min(size, bp.CHUNK_SIZE) + 4);
                    const chunk = raw[0 .. raw.len - 4];
                    const crc = std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little);

                    if (crc != std.hash.Crc32.hash(chunk)) {
                        sendStatus(uart, .bad_crc);
                        if (retries == 0) break false;
                        retries -= 1;
                        continue;
                    }

                    nvm.write(@intFromPtr(target_slot.data.ptr) + offset, chunk) catch {
                        sendStatus(uart, .invalid_state);
                        break false;
                    };

                    if (std.hash.Crc32.hash(target_slot.data[offset .. offset + chunk.len]) != crc) {
                        sendStatus(uart, .bad_crc);
                        if (retries == 0) break false;
                        retries -= 1;
                        continue;
                    }

                    offset += chunk.len;
                    size -= chunk.len;
                    retries = bp.MAX_RETRIES;

                    if (size == 0) {
                        target_slot.commitWith(nvm) catch {
                            sendStatus(uart, .invalid_state);
                            break false;
                        };
                    }

                    sendStatus(uart, .ok);
                } else true;

                if (!flashed) return null;
            },

            .cancel => {
                sendStatus(uart, .ok);
                return null;
            },

            .boot => {
                if (mem.find(.code, 0)) |found| {
                    sendStatus(uart, .ok);
                    return @intFromPtr(found.data.ptr);
                }
                sendStatus(uart, .invalid_state);
            },

            else => {
                sendStatus(uart, .bad_cmd);
                return null;
            },
        }
    }
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
