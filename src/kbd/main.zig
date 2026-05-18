// kbd program
// * how to flash
//
// in openocd:
// > load_image zig-out/bin/kbd     (write program to ram0)
//
// then press user button

const nrf54 = @import("nrf54l");

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;
extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    const vt = nrf54.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    break :blk vt;
};

const pwm_seq: [68]u16 align(4) = blk: {
    const hi = 0;
    const lo = 100;

    var arr: [68]u16 = undefined;
    for (0..17) |i| {
        const state = i % 16;
        arr[i * 4 + 0] = if (state & 0x1 != 0) hi else lo;
        arr[i * 4 + 1] = if (state & 0x2 != 0) hi else lo;
        arr[i * 4 + 2] = if (state & 0x4 != 0) hi else lo;
        arr[i * 4 + 3] = if (state & 0x8 != 0) hi else lo;
    }

    break :blk arr;
};

pub export fn _start() noreturn {
    // copying data from rram to ram (for now rram and ram are the same)
    const data_size: u32 = @intFromPtr(&__data_size);
    const data_ptr: [*]u32 = @ptrCast(&__data_start);
    const data_load_ptr: [*]const u32 = @ptrCast(&__data_load_start);
    for (0..data_size / 4) |i| data_ptr[i] = data_load_ptr[i];

    // clear bss
    const bss_ptr: [*]u32 = @ptrCast(&__bss_start);
    const bss_size: usize = @intFromPtr(&__bss_size);
    for (0..bss_size / 4) |i| bss_ptr[i] = 0;

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    const p1 = nrf54.p1_s;
    p1.pin_cnf(6).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(7).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(10).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(11).write(.{ .dir = .output, .input = .disconnect });

    // timer in domain 2X runs at 16MHz
    const timer = nrf54.timer20_s;
    timer.cc(0).write(.{ .cc = 500_000 });
    timer.prescaler().write(.{ .prescaler = 4 }); // 2⁶ = 16, 16MHz / 16 = 1µs
    timer.bitmode().write(.{ .bitmode = .@"32bit" });
    timer.shorts().write(.{ .compare0_clear = .enabled });

    const pwm = nrf54.pwm20_s;
    pwm.psel().out(0).write(.{ .port = 1, .pin = 6, .connect = .connected });
    pwm.psel().out(1).write(.{ .port = 1, .pin = 7, .connect = .connected });
    pwm.psel().out(2).write(.{ .port = 1, .pin = 10, .connect = .connected });
    pwm.psel().out(3).write(.{ .port = 1, .pin = 11, .connect = .connected });

    pwm.countertop().write(.{ .countertop = 100 });
    pwm.decoder().write(.{ .mode = .nextstep, .load = .individual });

    pwm.dma().seq(1).ptr().write(.{ .ptr = @intFromPtr(&pwm_seq) });
    pwm.dma().seq(1).maxcnt().write(.{ .maxcnt = pwm_seq.len * @sizeOf(u16) });

    pwm.loop().write(.{ .cnt = @enumFromInt(1) });
    pwm.shorts().write(.{ .loopsdone_dma_seq1_start = .enabled });

    pwm.enable().write(.{ .enable = .enabled });
    pwm.tasks_dma().seq(1).start().write(.{ .start = .trigger });

    const dppic = nrf54.dppic20_s;
    timer.publish_compare(0).write(.{ .en = .enabled, .chidx = 0 });
    pwm.subscribe_nextstep().write(.{ .en = .enabled, .chidx = 0 });
    dppic.chen().write(.{ .ch0 = .enabled });

    timer.tasks_start().write(.{ .tasks_start = .trigger });

    while (true) {
        asm volatile (
            \\sev
            \\wfe
            ::: .{ .memory = true });
    }
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
