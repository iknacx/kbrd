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

// the generated sequence looks like this:
// [(Step 0) * 3, (Step 1) * 3, ..., (Step 7) * 3, Dummy (0 0 0 0)]
// Step 0 to 7 act as a 3-bit binary counter
//
// "Dummy" exists because pwm skips last step
//
// Each step is triplicated because I'm reading 3 analog multiplexers,
// SAADC fires a "resultdone" event per sample, since "resultdone" event triggers
// PWM's "nextstep" task, triplicating the step makes sure the mux address
// pins stay stable while all 3 channels are sampled.
const pwm_seq: [25 * 4]u16 align(4) = blk: {
    const hi = 0;
    const lo = 3;

    var arr: [25 * 4]u16 = undefined;
    for (0..25) |i| {
        const state = if (i < 24) i / 3 else 0;
        arr[i * 4 + 0] = if (state & 0x1 != 0) hi else lo;
        arr[i * 4 + 1] = if (state & 0x2 != 0) hi else lo;
        arr[i * 4 + 2] = if (state & 0x4 != 0) hi else lo;
        arr[i * 4 + 3] = lo; // unused
    }

    break :blk arr;
};

// using export to watch this var from gdb
export var saadc_buf: [24]i16 align(4) = undefined;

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

    const p0 = nrf54.p0_s;
    p0.pin_cnf(0).write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    const gpiote = nrf54.gpiote30_s;
    gpiote.config(0).write(.{
        .mode = .event,
        .port = 0,
        .psel = 0,
        .polarity = .hitolo,
    });

    const p1 = nrf54.p1_s;
    p1.pin_cnf(7).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(10).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(11).write(.{ .dir = .output, .input = .disconnect });

    const pwm = nrf54.pwm20_s;
    pwm.psel().out(0).write(.{ .port = 1, .pin = 7, .connect = .connected });
    pwm.psel().out(1).write(.{ .port = 1, .pin = 10, .connect = .connected });
    pwm.psel().out(2).write(.{ .port = 1, .pin = 11, .connect = .connected });

    pwm.countertop().write(.{ .countertop = 3 });
    pwm.decoder().write(.{ .mode = .nextstep, .load = .individual });

    pwm.dma().seq(1).ptr().write(.{ .ptr = @intFromPtr(&pwm_seq) });
    pwm.dma().seq(1).maxcnt().write(.{ .maxcnt = pwm_seq.len * @sizeOf(u16) });

    pwm.loop().write(.{ .cnt = @enumFromInt(1) });
    pwm.shorts().write(.{ .loopsdone_dma_seq1_start = .enabled });

    pwm.enable().write(.{ .enable = .enabled });
    pwm.tasks_dma().seq(1).start().write(.{ .start = .trigger });

    const saadc = nrf54.saadc_s;
    saadc.resolution().write(.{ .val = .@"12bit" });
    saadc.result().ptr().write(.{ .ptr = @intFromPtr(&saadc_buf) });
    saadc.result().maxcnt().write(.{ .maxcnt = saadc_buf.len * @sizeOf(u16) });

    const tacq = 23;

    saadc.ch(0).pselp().write(.{ .port = 1, .pin = 4, .connect = .analoginput });
    saadc.ch(0).pseln().write(.{ .connect = .nc });
    saadc.ch(0).config().write(.{
        .mode = .se,
        .tacq = tacq, // (23 + 1) * 125ns =   3µs
        .tconv = 0, //  (0 + 1) * 250ns = 250ns
        .gain = .gain2_8,
        .burst = .disabled,
        .refsel = .internal,
    });

    saadc.ch(1).pselp().write(.{ .port = 1, .pin = 5, .connect = .analoginput });
    saadc.ch(1).pseln().write(.{ .connect = .nc });
    saadc.ch(1).config().write(.{
        .mode = .se,
        .tacq = tacq, // (23 + 1) * 125ns =   3µs
        .tconv = 0, //  (0 + 1) * 250ns = 250ns
        .gain = .gain2_8,
        .burst = .disabled,
        .refsel = .internal,
    });
    saadc.ch(2).pselp().write(.{ .port = 1, .pin = 6, .connect = .analoginput });
    saadc.ch(2).pseln().write(.{ .connect = .nc });
    saadc.ch(2).config().write(.{
        .mode = .se,
        .tacq = tacq, // (23 + 1) * 125ns =   3µs
        .tconv = 0, //  (0 + 1) * 250ns = 250ns
        .gain = .gain2_8,
        .burst = .disabled,
        .refsel = .internal,
    });

    saadc.enable().write(.{ .enable = .enabled });

    // timer in domain 2X runs at 16MHz
    const timer = nrf54.timer20_s;
    timer.cc(0).write(.{ .cc = 4 }); // 4µs
    timer.prescaler().write(.{ .prescaler = 4 }); // 2⁶ = 16, 16MHz / 16 = 1µs
    timer.bitmode().write(.{ .bitmode = .@"32bit" });
    timer.shorts().write(.{ .compare0_stop = .enabled, .compare0_clear = .enabled });

    // when sample finished:
    // * setup mux settle delay
    // * update mux address
    saadc.publish_resultdone().write(.{ .en = .enabled, .chidx = 0 });
    timer.subscribe_start().write(.{ .en = .enabled, .chidx = 0 });
    pwm.subscribe_nextstep().write(.{ .en = .enabled, .chidx = 0 });

    // start new sampling task when:
    // * new scan is started
    // * mux settle delay fired
    saadc.publish_started().write(.{ .en = .enabled, .chidx = 1 });
    timer.publish_compare(0).write(.{ .en = .enabled, .chidx = 1 });
    saadc.subscribe_sample().write(.{ .en = .enabled, .chidx = 1 });

    // --- Automatic scan process ---
    // saadc.shorts().write(.{ .end_start = .enabled });

    // --- Manual (stepped by button) scan process ---
    saadc.publish_end().write(.{ .en = .enabled, .chidx = 2 });
    saadc.subscribe_stop().write(.{ .en = .enabled, .chidx = 2 });

    // publish button event and send it to domain 20
    const ppib30 = nrf54.ppib30_s;
    gpiote.publish_in(0).write(.{ .en = .enabled, .chidx = 0 });
    ppib30.subscribe_send(0).write(.{ .en = .enabled, .chidx = 0 });

    // receive button event from domain 30, and subscribe saadc start to it
    const ppib22 = nrf54.ppib22_s;
    ppib22.publish_receive(0).write(.{ .en = .enabled, .chidx = 3 });
    saadc.subscribe_start().write(.{ .en = .enabled, .chidx = 3 });

    // setup dppic in both domains
    const dppic30 = nrf54.dppic30_s;
    dppic30.chen().write(.{ .ch0 = .enabled });
    const dppic20 = nrf54.dppic20_s;
    dppic20.chen().write(.{ .ch0 = .enabled, .ch1 = .enabled, .ch2 = .enabled, .ch3 = .enabled });

    // start first scan manually
    saadc.tasks_start().write(.{ .tasks_start = .trigger });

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
