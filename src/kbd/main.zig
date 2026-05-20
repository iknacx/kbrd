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
    var vt = nrf54.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.saadc, &saadcHandler);

    break :blk vt;
};

const Uart = struct {
    const uart20 = nrf54.uarte20_s;
    len: u16 = 0,

    pub var tx_buf: [512]u8 align(4) linksection(".dma.uart") = undefined;
    pub var rx_buf: [512]u8 align(4) linksection(".dma.uart") = undefined;

    pub fn init(_: Uart) void {
        const p1 = nrf54.p1_s;
        p1.pin_cnf(9).write(.{ .dir = .output, .input = .disconnect });
        p1.pin_cnf(8).write(.{
            .dir = .input,
            .pull = .pullup,
            .input = .connect,
            .sense = .disabled,
            .drive0 = .s0,
            .drive1 = .h1,
        });

        uart20.psel().txd().write(.{ .port = 1, .pin = 9, .connect = .connected });
        uart20.psel().rxd().write(.{ .port = 1, .pin = 8, .connect = .connected });
        uart20.baudrate().write(.{ .baudrate = .baud115200 });
        uart20.enable().write(.{ .enable = .enabled });
    }

    pub fn print(self: *Uart, comptime format: []const u8, args: anytype) void {
        self.len += @intCast((@import("std").fmt.bufPrint(&tx_buf, format, args) catch return).len);
    }

    pub fn write(_: Uart, text: []const u8) void {
        uart20.dma().tx().ptr().write(.{ .ptr = @intFromPtr(text.ptr) });
        uart20.dma().tx().maxcnt().write(.{ .maxcnt = @intCast(text.len) });
        uart20.tasks_dma().tx().start().write(.{ .start = .trigger });
    }

    pub fn wait(_: Uart) void {
        while (uart20.events_dma().tx().end().read().end != .generated) {}
        uart20.events_dma().tx().end().write(.{ .end = .notgenerated });
    }

    pub fn flush(self: *Uart) void {
        if (self.len == 0) return;
        uart20.dma().tx().ptr().write(.{ .ptr = @intFromPtr(&tx_buf) });
        uart20.dma().tx().maxcnt().write(.{ .maxcnt = self.len });
        uart20.tasks_dma().tx().start().write(.{ .start = .trigger });

        self.len = 0;
    }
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

var uart: Uart = .{};

export var saadc_buf: [2][24]i16 align(4) linksection(".dma.saadc") = undefined;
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

    uart.init();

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
    saadc.result().ptr().write(.{ .ptr = @intFromPtr(&saadc_buf[0]) });
    saadc.result().maxcnt().write(.{ .maxcnt = saadc_buf[0].len * @sizeOf(u16) });

    // minimum stable number is 20
    const tacq = 20;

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

    // mux settle delay timer (16MHz)
    const timer20 = nrf54.timer20_s;
    timer20.cc(0).write(.{ .cc = 4 }); // 4µs
    timer20.prescaler().write(.{ .prescaler = 4 }); // 2⁶ = 16, 16MHz / 16 = 1µs
    timer20.bitmode().write(.{ .bitmode = .@"32bit" });
    timer20.shorts().write(.{ .compare0_stop = .enabled, .compare0_clear = .enabled });

    // measure timer (16MHz)
    const timer21 = nrf54.timer21_s;
    timer21.prescaler().write(.{ .prescaler = 4 });
    timer21.bitmode().write(.{ .bitmode = .@"32bit" });

    // cpu stopwatch (16MHz)
    const timer22 = nrf54.timer22_s;
    timer22.prescaler().write(.{ .prescaler = 0 });
    timer22.bitmode().write(.{ .bitmode = .@"32bit" });

    // when sample finished:
    // * setup mux settle delay
    // * update mux address
    saadc.publish_resultdone().write(.{ .en = .enabled, .chidx = 0 });
    timer20.subscribe_start().write(.{ .en = .enabled, .chidx = 0 });
    pwm.subscribe_nextstep().write(.{ .en = .enabled, .chidx = 0 });

    // start new sampling task when:
    // * new scan is started
    // * mux settle delay fired
    saadc.publish_started().write(.{ .en = .enabled, .chidx = 1 });
    timer20.publish_compare(0).write(.{ .en = .enabled, .chidx = 1 });
    saadc.subscribe_sample().write(.{ .en = .enabled, .chidx = 1 });

    // --- Automatic scan process ---
    // saadc.shorts().write(.{ .end_start = .enabled });
    saadc.publish_end().write(.{ .en = .enabled, .chidx = 2 });
    saadc.subscribe_stop().write(.{ .en = .enabled, .chidx = 2 });
    timer21.subscribe_stop().write(.{ .en = .enabled, .chidx = 2 });
    timer21.subscribe_capture(0).write(.{ .en = .enabled, .chidx = 2 });
    timer22.subscribe_clear().write(.{ .en = .enabled, .chidx = 2 });
    timer22.subscribe_start().write(.{ .en = .enabled, .chidx = 2 });

    saadc.intenset().write(.{ .end = .set });
    nrf54.Interrupt.saadc.enable();

    const dppic20 = nrf54.dppic20_s;
    dppic20.chen().write(.{ .ch0 = .enabled, .ch1 = .enabled, .ch2 = .enabled, .ch3 = .enabled });

    // start first scan manually
    saadc.tasks_start().write(.{ .tasks_start = .trigger });
    timer21.tasks_start().write(.{ .tasks_start = .trigger });

    while (true) {
        asm volatile (
            \\sev
            \\wfe
            ::: .{ .memory = true });
    }
}

var count: u32 = 0;
var buffer_selected: u1 = 0;
pub fn saadcHandler() callconv(.c) void {
    const saadc = nrf54.saadc_s;
    const timer21 = nrf54.timer21_s;
    const timer22 = nrf54.timer22_s;
    saadc.events_end().write(.{ .events_end = .notgenerated });

    const scan_us = timer21.cc(0).read().cc;

    buffer_selected ^= 1;
    saadc.result().ptr().write(.{ .ptr = @intFromPtr(&saadc_buf[buffer_selected]) });

    timer21.tasks_clear().write(.{ .tasks_clear = .trigger });
    timer21.tasks_start().write(.{ .tasks_start = .trigger });
    saadc.tasks_start().write(.{ .tasks_start = .trigger });

    var keys: u32 = 0;
    inline for (saadc_buf[buffer_selected ^ 1], 0..) |v, i| {
        if (v > 1500) {
            keys |= (1 << i);
        }
    }

    count +%= 1;
    if (count % 1000 == 0) {
        timer22.tasks_stop().write(.{ .tasks_stop = .trigger });
        timer22.tasks_capture(0).write(.{ .tasks_capture = .trigger });
        const cpu_us = timer22.cc(0).read().cc;
        uart.print("\r\nSAADC RESULT (scan: {d}µs, cpu: {d}µs): {b}", .{ scan_us, cpu_us / 16, keys });
        uart.flush();
    }
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
