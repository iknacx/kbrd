// kbd bootloader
// * how to flash
//
// in openocd:
// > reset halt
// > mww 0x5004B500 1               (enable writable rram)
// > load_image zig-out/bin/boot    (write boot to rram)
// > mww 0x5004B500 0               (disable writable rram)
// > reset run

const nrf54 = @import("nrf54l");

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;
extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = nrf54.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.timer00, &timerHandle);
    vt.setInterrupt(.gpiote30_0, &gpioteHandle);
    break :blk vt;
};

/// prevent AP-LOCK so I can debug without ERASEALL (wasting RRAM endurance)
fn enableDebugPort() void {
    const domain = nrf54.tampc_s.protect().domain();
    { // enable invasive debug
        const ctrl = domain.dbgen().ctrl();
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
        const ctrl = domain.spiden().ctrl();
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
var button_pressed = false;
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

    const p0 = nrf54.p0_s;
    const p2 = nrf54.p2_s;

    p0.pin_cnf(0).write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    p2.pin_cnf(0).write(.{
        .dir = .output,
        .input = .disconnect,
    });

    const gpiote = nrf54.gpiote30_s;
    gpiote.config(0).write(.{
        .mode = .event,
        .port = 0,
        .psel = 0,
        .polarity = .hitolo,
    });

    // setup interrupt
    nrf54.Interrupt.enable(.gpiote30_0);
    gpiote.intenset0().write(.{ .in0 = .set });

    const timer = nrf54.timer00_s;
    timer.cc(0).write(.{ .cc = 500_000 });
    timer.prescaler().write(.{ .prescaler = 4 });
    timer.bitmode().write(.{ .bitmode = .@"32bit" });
    timer.shorts().write(.{ .compare0_clear = .enabled });

    // setup interrupt and start timer
    nrf54.Interrupt.enable(.timer00);
    timer.intenset().write(.{ .compare0 = .set });
    timer.tasks_start().write(.{ .tasks_start = .trigger });

    while (!button_pressed) asm volatile ("wfi" ::: .{ .memory = true });

    // timer: disable interrupts
    timer.intenclr().write(.{ .compare0 = .clear });
    nrf54.Interrupt.disable(.timer00);

    // timer: stop and clear register
    timer.tasks_stop().write(.{ .tasks_stop = .trigger });
    timer.bitmode().write(.{});
    timer.prescaler().write(.{});
    timer.cc(0).write(.{});
    timer.shorts().write(.{});

    // gpiote: disable interrupts
    gpiote.intenclr0().write(.{ .in0 = .clear });
    nrf54.Interrupt.disable(.gpiote30_0);

    // gpiote: clear register
    gpiote.config(0).write(.{});
    p0.pin_cnf(0).write(.{});
    p2.pin_cnf(0).write(.{});

    // disable all interrupts (is it still needed)
    asm volatile ("cpsid i" ::: .{ .memory = true });

    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    const app_base: u32 = 0x20000000;

    scb_vtor.* = app_base;

    const app_stack: *const volatile u32 = @ptrFromInt(app_base);
    const app_reset: *const volatile u32 = @ptrFromInt(app_base + 4);

    const app_handler: *const fn () callconv(.c) noreturn = @ptrFromInt(app_reset.*);

    asm volatile (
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
    const p2 = nrf54.p2_s;
    const timer = nrf54.timer00_s;

    // clear interrupt
    timer.events_compare(0).write(.{ .events_compare = .notgenerated });

    led_on = !led_on;

    if (led_on) {
        p2.outclr().write(.{ .pin0 = .clear });
    } else {
        p2.outset().write(.{ .pin0 = .set });
    }
}

fn gpioteHandle() callconv(.c) void {
    const p2 = nrf54.p2_s;
    const gpiote = nrf54.gpiote30_s;

    // clear interrupt
    gpiote.events_in(0).write(.{ .events_in = .notgenerated });

    // turn led off
    p2.outclr().write(.{ .pin0 = .clear });

    button_pressed = true;
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
