// kbd bootloader
// * how to flash
//
// in gdb:
// > mon reset halt
// > mon nrf54l_load zig-out/bin/boot_l15
// > mon reset run

const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");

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
    vt.setInterrupt(.serial21, &uartHandle);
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
var rx_done: std.atomic.Value(bool) = .init(false);
var button_pressed: std.atomic.Value(bool) = .init(false);

const RxState = union(enum) {
    const Payload = struct { slot: lib.Memory.Slot, len: u32 };
    sync_aa,
    sync_55,
    meta,
    payload: Payload,
    crc_check: Payload,
};

var uart = lib.Uart{};
var rx_byte: [1]u8 align(4) = undefined;
var crc_buf: [4]u8 align(4) = undefined;
var meta_buf: [6]u8 align(4) = undefined;
var rx_state: RxState = .sync_aa;

pub export fn _start() noreturn {
    enableDebugPort();

    lib.startup.initMemory();
    lib.startup.initHFXO();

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

    // UART SETUP
    uart.init(1, 9, 8);

    const uarte = pac.uarte21_s;
    uarte.intenset.write(.{ .dmarxend = .set });
    pac.Interrupt.enable(.serial21);

    var app_base: u32 = 0;

    uart.recv(&rx_byte, false);
    while (true) {
        // Temporarily delay interrupts so it doesn't trigger before `wfi`
        asm volatile ("cpsid i" ::: .{ .memory = true });
        if (!rx_done.load(.acquire) and !button_pressed.load(.acquire)) {
            asm volatile ("wfi" ::: .{ .memory = true });
        }
        asm volatile ("cpsie i" ::: .{ .memory = true });

        if (button_pressed.swap(false, .acq_rel)) {
            if (mem.find(.code, 0)) |found| {
                app_base = @intFromPtr(found.data.ptr);
                break;
            }
        }

        if (rx_done.swap(false, .acq_rel)) {
            uarte.errorsrc.write(.{ .overrun = true, .parity = true, .framing = true, .@"break" = true });
            processUpdate(&mem);
        }
    }

    pac.uarte21_s.intenclr.write(.{ .dmarxend = .clear });
    pac.Interrupt.disable(.serial21);
    pac.uarte21_s.tasks_dma.rx.stop.write(.{ .stop = .trigger });
    pac.uarte21_s.events_dma.rx.end.write(.{ .end = .not_generated });
    pac.uarte21_s.enable.write(.{ .enable = .disabled });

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

    if (mem.find(.flpr, 0)) |flpr| {
        pac.spu00_s.periph[12].perm.write(.{ .secattr = .secure, .dmasec = .secure });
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

fn uartHandle() callconv(pac.interrupt) void {
    const uarte = pac.uarte21_s;
    uarte.events_dma.rx.end.write(.{ .end = .not_generated });

    rx_done.store(true, .release);
}

fn processUpdate(mem: *lib.Memory) void {
    switch (rx_state) {
        .sync_aa => {
            if (rx_byte[0] == 0xAA) rx_state = .sync_55;
            uart.recv(&rx_byte, false);
        },
        .sync_55 => {
            if (rx_byte[0] == 0x55) {
                rx_state = .meta;
                uart.recv(&meta_buf, false);
            } else {
                if (rx_byte[0] != 0xAA) rx_state = .sync_aa;
                uart.recv(&rx_byte, false);
            }
        },
        .meta => {
            const len = std.mem.readInt(u32, meta_buf[0..4], .little);
            if (len == 0 or len > 0xFFFF) {
                rx_state = .sync_aa;
                uart.recv(&rx_byte, false);
                return;
            }

            // SAFETY: mem.alloc already checks if it's the right value
            const raw = std.mem.readInt(u16, meta_buf[4..6], .little);
            const kind: lib.Memory.Slot.Kind = @fromBackingInt(raw);

            const slot = mem.alloc(kind, @divCeil(len + 16, lib.Memory.PAGE_SIZE)) catch {
                uart.writer.writeInt(u32, 0, .little) catch unreachable;
                uart.writer.flush() catch unreachable;

                rx_state = .sync_aa;
                uart.recv(&rx_byte, false);
                return;
            };

            rx_state = .{ .payload = .{ .slot = slot, .len = len } };
            const ram: [*]u8 = @ptrFromInt(0x2000_0000);
            uart.recv(ram[0..len], false);

            uart.writer.writeInt(u32, @intFromPtr(slot.data.ptr), .little) catch unreachable;
            uart.writer.flush() catch unreachable;
        },
        .payload => |p| {
            uart.recv(&crc_buf, false);
            rx_state = .{ .crc_check = p };
        },

        .crc_check => |*p| {
            const flasher_crc = std.mem.readInt(u32, &crc_buf, .little);

            const ram: [*]const u8 = @ptrFromInt(0x2000_0000);
            const ram_crc = std.hash.Crc32.hash(ram[0..p.len]);

            const committed = blk: {
                const nvm: lib.Nvm = .{
                    .min_addr = @intFromPtr(mem.mem.ptr),
                    .max_addr = @intFromPtr(mem.mem.ptr) + mem.mem.len,
                };

                if (flasher_crc != ram_crc) break :blk false;
                if (p.len > p.slot.data.len) break :blk false;
                nvm.write(@intFromPtr(p.slot.data.ptr), ram[0..p.len]) catch break :blk false;
                if (std.hash.Crc32.hash(p.slot.data[0..p.len]) != flasher_crc) break :blk false;
                p.slot.commitWith(nvm) catch break :blk false;
                break :blk true;
            };

            if (!committed) {
                uart.writer.writeAll("ER") catch unreachable;
                uart.writer.flush() catch unreachable;

                rx_state = .sync_aa;
                uart.recv(&rx_byte, false);
                return;
            }

            uart.writer.writeAll("OK") catch unreachable;
            uart.writer.flush() catch unreachable;

            uart.recv(&rx_byte, false);
            rx_state = .sync_aa;
        },
    }
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
