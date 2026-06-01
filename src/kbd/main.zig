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
    vt.setInterrupt(.gpiote30_0, &gpiote30Handler);

    break :blk vt;
};

// TODO: rewrite this and move somewhere else
const Uart = struct {
    const peri = nrf54.uarte21_s;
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

        peri.psel().txd().write(.{ .port = 1, .pin = 9, .connect = .connected });
        peri.psel().rxd().write(.{ .port = 1, .pin = 8, .connect = .connected });
        peri.baudrate().write(.{ .baudrate = .baud115200 });
        peri.enable().write(.{ .enable = .enabled });
    }

    pub fn print(self: *Uart, comptime format: []const u8, args: anytype) void {
        const dest = tx_buf[self.len..];
        const written = @import("std").fmt.bufPrint(dest, format, args) catch return;
        self.len += @intCast(written.len);
    }

    pub fn write(_: Uart, text: []const u8) void {
        peri.dma().tx().ptr().write(.{ .ptr = @intFromPtr(text.ptr) });
        peri.dma().tx().maxcnt().write(.{ .maxcnt = @intCast(text.len) });
        peri.tasks_dma().tx().start().write(.{ .start = .trigger });
    }

    pub fn wait(_: Uart) void {
        while (peri.events_dma().tx().end().read().end != .generated) {}
        peri.events_dma().tx().end().write(.{ .end = .notgenerated });
    }

    pub fn flush(self: *Uart) void {
        if (self.len == 0) return;
        peri.dma().tx().ptr().write(.{ .ptr = @intFromPtr(&tx_buf) });
        peri.dma().tx().maxcnt().write(.{ .maxcnt = self.len });
        peri.tasks_dma().tx().start().write(.{ .start = .trigger });

        self.len = 0;
    }
};

// TODO: revert to 8 when finally start using muxes
const cols_count = 9;
const rows_count = 3;
const keys_count = cols_count * rows_count;

// FIXME: move to dma before using rram since this will be stored in rodata
export const pwm_seq: [cols_count * 4]u16 align(4) = blk: {
    const hi = 0;
    const lo = 3;

    var arr: [cols_count * 4]u16 = undefined;
    for (0..cols_count) |i| {
        // emulated select pattern
        for (0..3) |j| arr[i * 4 + j] = if (i % 3 == j) hi else lo;

        // binary count pattern
        // for (0..3) |j| arr[i * 4 + j] = if (i & (1 << j) != 0) hi else lo;

        // set unused pin to low
        arr[i * 4 + 3] = lo;
    }

    break :blk arr;
};

var uart: Uart = .{};

// cpu task flags
var reset_acc: bool = false;
var process_keys: bool = false;

export var acc: u32 = 0;
export var keys: u32 = 0;
export var took: u32 = 1;
var scanned: [keys_count]i16 = undefined;
export var scanbuf: [keys_count]i16 align(4) linksection(".dma.saadc") = undefined;

pub export fn _start() noreturn {
    // copy data section flash->ram
    const data_size: u32 = @intFromPtr(&__data_size);
    const data_ptr: [*]u32 = @ptrCast(&__data_start);
    const data_load_ptr: [*]const u32 = @ptrCast(&__data_load_start);
    for (0..data_size / 4) |i| data_ptr[i] = data_load_ptr[i];

    // initialize bss section
    const bss_ptr: [*]u32 = @ptrCast(&__bss_start);
    const bss_size: usize = @intFromPtr(&__bss_size);
    for (0..bss_size / 4) |i| bss_ptr[i] = 0;

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    // initialize HFXO (crystal oscillator)
    nrf54.clock_s.tasks_xostart().write(.{ .tasks_xostart = .trigger });
    while (nrf54.clock_s.events_xostarted().read().events_xostarted != .generated) {}
    nrf54.clock_s.events_xostarted().write(.{ .events_xostarted = .notgenerated });

    uart.init();

    // setup on-board button to clear accumulated keys
    // using pullup and hitolo because of how button is wired (active-low)
    const p0 = nrf54.p0_s;
    const gpiote = nrf54.gpiote30_s;
    p0.pin_cnf(0).write(.{ .dir = .input, .input = .connect, .pull = .pullup, .drive0 = .s0, .drive1 = .s1 });
    gpiote.config(0).write(.{ .mode = .event, .port = 0, .psel = 0, .polarity = .hitolo });

    nrf54.Interrupt.gpiote30_0.enable();
    gpiote.intenset0().write(.{ .in0 = .set });

    // setup pwm pins
    const p1 = nrf54.p1_s;
    const pwm = nrf54.pwm20_s;
    inline for (.{ 7, 10, 11 }, 0..) |pin, idx| {
        p1.pin_cnf(pin).write(.{ .dir = .output, .input = .disconnect });
        pwm.psel().out(idx).write(.{ .port = 1, .pin = pin, .connect = .connected });
    }

    // using minimum countertop value to minimize compare delay
    pwm.countertop().write(.{ .countertop = 3 });
    pwm.prescaler().write(.{ .prescaler = .div_1 }); // 16MHz
    pwm.decoder().write(.{ .mode = .nextstep, .load = .individual });

    pwm.dma().seq(0).ptr().write(.{ .ptr = @intFromPtr(&pwm_seq) });
    pwm.dma().seq(0).maxcnt().write(.{ .maxcnt = pwm_seq.len * @sizeOf(u16) });
    pwm.enable().write(.{ .enable = .enabled });

    const saadc = nrf54.saadc_s;
    saadc.resolution().write(.{ .val = .@"14bit" });
    saadc.result().ptr().write(.{ .ptr = @intFromPtr(&scanbuf) });
    saadc.result().maxcnt().write(.{ .maxcnt = scanbuf.len * @sizeOf(i16) });

    for (0..3) |i| {
        p1.pin_cnf(i + 4).write(.{ .dir = .input, .pull = .pulldown, .input = .disconnect });
        saadc.ch(i).pselp().write(.{ .port = 1, .pin = @truncate(i + 4), .connect = .analoginput });
        saadc.ch(i).pseln().write(.{ .connect = .nc });
        saadc.ch(i).config().write(.{
            .mode = .se,
            .tacq = 20,
            .tconv = 0,
            .gain = .gain2_8,
            .burst = .disabled,
            .refsel = .internal,
        });
    }

    saadc.shorts().write(.{ .end_start = .enabled });
    saadc.enable().write(.{ .enable = .enabled });
    saadc.tasks_start().write(.{ .tasks_start = .trigger });

    const counter = nrf54.timer20_s;
    counter.cc(0).write(.{ .cc = rows_count });
    counter.mode().write(.{ .mode = .counter });
    counter.bitmode().write(.{ .bitmode = .@"08bit" });
    counter.shorts().write(.{ .compare0_clear = .enabled });
    counter.tasks_start().write(.{ .tasks_start = .trigger });

    const stopwatch = nrf54.timer21_s;
    stopwatch.prescaler().write(.{ .prescaler = 0 });
    stopwatch.bitmode().write(.{ .bitmode = .@"32bit" });

    const dppic = nrf54.dppic20_s;
    dppic.chg(0).write(.{ .ch0 = .included });
    pwm.publish_pwmperiodend().write(.{ .en = .enabled, .chidx = 0 });
    saadc.subscribe_sample().write(.{ .en = .enabled, .chidx = 0 });

    saadc.publish_done().write(.{ .en = .enabled, .chidx = 1 });
    counter.subscribe_count().write(.{ .en = .enabled, .chidx = 1 });

    counter.publish_compare(0).write(.{ .en = .enabled, .chidx = 2 });
    pwm.subscribe_nextstep().write(.{ .en = .enabled, .chidx = 2 });

    pwm.publish_seqend(0).write(.{ .en = .enabled, .chidx = 3 });
    dppic.subscribe_chg(0).dis().write(.{ .en = .enabled, .chidx = 3 });

    dppic.chenset().write(.{ .ch0 = .set, .ch1 = .set, .ch2 = .set, .ch3 = .set });

    nrf54.Interrupt.saadc.enable();
    saadc.intenset().write(.{ .end = .set });

    pwm.tasks_dma().seq(0).start().write(.{ .start = .trigger });
    stopwatch.tasks_start().write(.{ .tasks_start = .trigger });

    var count: u6 = 0;
    while (true) {
        asm volatile ("wfe" ::: .{ .memory = true });

        if (@atomicRmw(bool, &reset_acc, .Xchg, false, .acq_rel)) {
            acc = 0;
        }

        if (@atomicRmw(bool, &process_keys, .Xchg, false, .acq_rel)) {
            keys = 0;

            if (count == 0) {
                inline for (scanned, 0..) |voltage, i| {
                    if (voltage > 1500) {
                        const col = i / rows_count;
                        const row = i % rows_count;

                        const index = (col * rows_count) + row;

                        keys |= (@as(u32, 1) << @truncate(index));
                    }
                }

                acc |= keys;

                for (0..keys_count) |i| {
                    const idx: u5 = @truncate(i);
                    const a: u1 = @truncate(acc >> idx);
                    const k: u1 = @truncate(keys >> idx);

                    Uart.tx_buf[i] = if (k == 1) '1' else '0';
                    Uart.tx_buf[i + keys_count + 1] = if (a == 1) '1' else '0';
                }
                Uart.tx_buf[keys_count] = ' ';
                Uart.tx_buf[keys_count * 2 + 0] = '\r';
                Uart.tx_buf[keys_count * 2 + 1] = '\n';

                uart.len += keys_count * 2 + 2;
                uart.flush();
            }

            count +%= 1;

            stopwatch.tasks_capture(0).write(.{ .tasks_capture = .trigger });
            took = stopwatch.cc(0).read().cc / 16;

            dppic.tasks_chg(0).en().write(.{ .en = .trigger });
            pwm.tasks_dma().seq(0).start().write(.{ .start = .trigger });
            stopwatch.tasks_clear().write(.{ .tasks_clear = .trigger });
        }
    }
}

pub fn saadcHandler() callconv(.c) void {
    const saadc = nrf54.saadc_s;
    saadc.events_end().write(.{ .events_end = .notgenerated });

    @memcpy(&scanned, &scanbuf);
    @atomicStore(bool, &process_keys, true, .release);
}

pub fn gpiote30Handler() callconv(.c) void {
    const gpiote = nrf54.gpiote30_s;
    gpiote.events_in(0).write(.{ .events_in = .notgenerated });

    @atomicStore(bool, &reset_acc, true, .release);
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
