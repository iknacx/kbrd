// kbd bootloader
// * how to flash
//
// in openocd:
// > reset halt
// > mww 0x5004B500 1               (enable writable rram)
// > load_image zig-out/bin/boot    (write boot to rram)
// > mww 0x5004B500 0               (disable writable rram)
// > reset run

const std = @import("std");
const pac = @import("pac");
const driver = @import("driver");

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;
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
var rx_done = false;
var button_pressed = false;

const RxState = enum { sync_aa, sync_55, size, payload, done };

var uart = driver.Uart{};
var rx_byte: [1]u8 align(4) = undefined;
var size_buf: [4]u8 align(4) = undefined;
var rx_state: RxState = .sync_aa;

pub export fn _start() noreturn {
    enableDebugPort();

    // copying data from rram to ram
    const data_size: u32 = @intFromPtr(&__data_size);
    const data_ptr: [*]u32 = @ptrCast(&__data_start);
    const data_load_ptr: [*]const u32 = @ptrCast(&__data_load_start);
    for (0..data_size / 4) |i| data_ptr[i] = data_load_ptr[i];

    // clear bss
    const bss_ptr: [*]u32 = @ptrCast(&__bss_start);
    const bss_size: usize = @intFromPtr(&__bss_size);
    for (0..bss_size / 4) |i| bss_ptr[i] = 0;

    // initialize HFXO (crystal oscillator)
    pac.clock_s.tasks_xostart.write(.{ .tasks_xostart = .trigger });
    while (pac.clock_s.events_xostarted.read().events_xostarted != .generated) {}
    pac.clock_s.events_xostarted.write(.{ .events_xostarted = .not_generated });

    const start = @intFromPtr(&__code_end);
    const limit = @intFromPtr(&__code_limit);
    const mem = driver.Memory.init(start, limit - start);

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

    var slot: driver.Memory.Slot = undefined;

    uart.recv(&rx_byte, false);
    while (true) {
        // Temporarily delay interrupts so it doesn't trigger before `wfi`
        asm volatile ("cpsid i" ::: .{ .memory = true });
        if (!@atomicLoad(bool, &rx_done, .acquire) and !@atomicLoad(bool, &button_pressed, .acquire)) {
            asm volatile ("wfi" ::: .{ .memory = true });
        }
        asm volatile ("cpsie i" ::: .{ .memory = true });

        if (@atomicLoad(bool, &button_pressed, .acquire)) break;
        if (@cmpxchgStrong(bool, &rx_done, true, false, .acq_rel, .acquire) == null) {
            uarte.errorsrc.write(.{ .overrun = true, .parity = true, .framing = true, .@"break" = true });

            switch (rx_state) {
                .sync_aa => {
                    if (rx_byte[0] == 0xAA) rx_state = .sync_55;
                    uart.recv(&rx_byte, false);
                },
                .sync_55 => {
                    if (rx_byte[0] == 0x55) {
                        rx_state = .size;
                        uart.recv(&size_buf, false);
                    } else {
                        if (rx_byte[0] != 0xAA) rx_state = .sync_aa;
                        uart.recv(&rx_byte, false);
                    }
                },
                .size => {
                    const len = std.mem.readInt(u32, &size_buf, .little);
                    if (len == 0 or len > 0xFFFF) {
                        rx_state = .sync_aa;
                        uart.recv(&rx_byte, false);
                        continue;
                    }

                    slot = mem.alloc(.code, @divCeil(len + 16, driver.Memory.PAGE_SIZE)) catch {
                        @trap();
                    };

                    rx_state = .payload;
                    const ram: [*]u8 = @ptrFromInt(0x2000_0000);
                    uart.recv(ram[0..len], false);

                    uart.writer.writeInt(u32, @intFromPtr(slot.data.ptr), .little) catch unreachable;
                    uart.writer.flush() catch unreachable;
                },
                .payload => {
                    // TODO: add CRC check
                    rx_state = .done;
                    uart.writer.writeAll("OK") catch unreachable;
                    uart.writer.flush() catch unreachable;
                },
                .done => {},
            }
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

    // disable all interrupts (is it still needed)
    asm volatile ("cpsid i" ::: .{ .memory = true });

    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    const app_base: u32 = 0x20000000;

    scb_vtor.* = app_base;

    const app_stack: *const volatile u32 = @ptrFromInt(app_base);
    const app_reset: *const volatile u32 = @ptrFromInt(app_base + 4);

    const app_handler: *const fn () callconv(.c) noreturn = @ptrFromInt(app_reset.*);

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

fn timerHandle() callconv(.c) void {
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

fn gpioteHandle() callconv(.c) void {
    const p2 = pac.p2_s;
    const gpiote = pac.gpiote30_s;

    // clear interrupt
    gpiote.events_in[0].write(.{ .events_in = .not_generated });

    // turn led off
    p2.outclr.write(.{ .pin0 = .clear });

    @atomicStore(bool, &button_pressed, true, .release);
}

fn uartHandle() callconv(.c) void {
    const uarte = pac.uarte21_s;
    uarte.events_dma.rx.end.write(.{ .end = .not_generated });

    @atomicStore(bool, &rx_done, true, .release);
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
