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
const mux_len = 9;
const mux_num = 3;

// FIXME: move to dma before using rram since this will be stored in rodata
// WA: EasyDMA actually skips last step, so I'm adding a dummy step
//     that's the "+ 1" in the length
export const pwm_seq: [(mux_len + 1) * 4]u16 align(4) = blk: {
    const hi = 0;
    const lo = 3;

    var arr: [(mux_len + 1) * 4]u16 = undefined;
    for (0..mux_len + 1) |i| {
        // binary count pattern
        // arr[i * 4 + 0] = if (i & 0x1 != 0) hi else lo;
        // arr[i * 4 + 1] = if (i & 0x2 != 0) hi else lo;
        // arr[i * 4 + 2] = if (i & 0x4 != 0) hi else lo;

        // emulated select pattern (no mux yet)
        const step = i % 3;
        arr[i * 4 + 0] = if (step == 0) hi else lo;
        arr[i * 4 + 1] = if (step == 1) hi else lo;
        arr[i * 4 + 2] = if (step == 2) hi else lo;
        arr[i * 4 + 3] = lo;
    }

    break :blk arr;
};

var uart: Uart = .{};

// cpu task flags
var reset_acc: bool = false;
var process_keys: bool = false;

var scanned: [mux_num * mux_len]i16 = undefined;
var scanbuf: [mux_num * mux_len]i16 align(4) linksection(".dma.saadc") = undefined;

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

    // using SEQ1 because SEQ0 doesn't support auto-start short
    pwm.dma().seq(1).ptr().write(.{ .ptr = @intFromPtr(&pwm_seq) });
    pwm.dma().seq(1).maxcnt().write(.{ .maxcnt = pwm_seq.len * @sizeOf(u16) });
    pwm.loop().write(.{ .cnt = @enumFromInt(1) });
    pwm.shorts().write(.{ .loopsdone_dma_seq1_start = .enabled });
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

    saadc.enable().write(.{ .enable = .enabled });

    // setup stopwatch timer
    const stopwatch = nrf54.timer20_s;
    stopwatch.prescaler().write(.{ .prescaler = 0 });
    stopwatch.bitmode().write(.{ .bitmode = .@"32bit" });

    // setup sample counter
    const counter = nrf54.timer21_s;
    counter.cc(0).write(.{ .cc = mux_num });
    counter.mode().write(.{ .mode = .counter });
    counter.bitmode().write(.{ .bitmode = .@"08bit" });
    counter.shorts().write(.{ .compare0_clear = .enabled });
    counter.tasks_start().write(.{ .tasks_start = .trigger });

    // FIXME: maybe use timer instead, for mux settle delay when I setup muxes
    //        if tacq is not enough, this could solve sample trigger too
    //
    // this is used to be able to trigger saadc sample from
    // two different dppi channels (ch0 and ch1)
    // needed because the very first sample can't trigger pwm's nextstep
    const egu = nrf54.egu20_s;

    // when saadc starts or when counter reaches cc0 (egu event 0)..
    // - start saadc sample
    saadc.publish_started().write(.{ .en = .enabled, .chidx = 0 });
    egu.publish_triggered(0).write(.{ .en = .enabled, .chidx = 0 });
    saadc.subscribe_sample().write(.{ .en = .enabled, .chidx = 0 });

    // when counter reaches cc0 (full sample finished)..
    // - trigger pwm next step
    // - start new sample (egu event 0)
    counter.publish_compare(0).write(.{ .en = .enabled, .chidx = 1 });
    pwm.subscribe_nextstep().write(.{ .en = .enabled, .chidx = 1 });
    egu.subscribe_trigger(0).write(.{ .en = .enabled, .chidx = 1 });

    // if saadc finished sampling one channel
    // - increment count
    saadc.publish_resultdone().write(.{ .en = .enabled, .chidx = 2 });
    counter.subscribe_count().write(.{ .en = .enabled, .chidx = 2 });

    // after saadc ends (full key scan, scanbuf filled)
    // - trigger interrupt to process scanned data
    // - capture, clear and stop the stopwatch
    nrf54.Interrupt.saadc.enable();
    saadc.intenset().write(.{ .end = .set });
    saadc.publish_end().write(.{ .en = .enabled, .chidx = 3 });
    stopwatch.subscribe_stop().write(.{ .en = .enabled, .chidx = 3 });
    stopwatch.subscribe_clear().write(.{ .en = .enabled, .chidx = 3 });
    stopwatch.subscribe_capture(0).write(.{ .en = .enabled, .chidx = 3 });

    const dppic20 = nrf54.dppic20_s;
    dppic20.chenset().write(.{ .ch0 = .set, .ch1 = .set, .ch2 = .set, .ch3 = .set });

    // start pwm sequence loop
    pwm.tasks_dma().seq(1).start().write(.{ .start = .trigger });

    // start hardware loop + stopwatch
    saadc.tasks_start().write(.{ .tasks_start = .trigger });
    stopwatch.tasks_start().write(.{ .tasks_start = .trigger });

    var acc: u32 = 0;
    var count: u32 = 0;
    var prev_keys: u32 = 0;
    while (true) {
        asm volatile ("wfe" ::: .{ .memory = true });

        if (@atomicRmw(bool, &reset_acc, .Xchg, false, .acq_rel)) acc = 0;

        // TODO: move to a separate function
        if (@atomicRmw(bool, &process_keys, .Xchg, false, .acq_rel)) {
            const took_us = stopwatch.cc(0).read().cc / 16;

            // 2-dimension packed bit array (cols x rows)
            var keys: u32 = 0;
            inline for (scanned, 0..) |voltage, i| {
                if (voltage > 1500) {
                    const col = i / mux_num;
                    const row = i % mux_num;

                    // invert the column within its hardware group
                    const mapped_col = (col / mux_num) * mux_num + ((mux_num - 1) - (col % mux_num));

                    // rebuild the correct physical index
                    const index = (mapped_col * mux_num) + row;

                    keys |= (@as(u32, 1) << @truncate(index));
                }
            }

            // force print first (pressing) and last (releasing) read
            if (keys != prev_keys) count = 0;
            prev_keys = keys;

            // if keys were not pressed, skip
            if (keys == 0) continue;

            // accumulate keys to see any unintented presses (ghosting)
            acc |= keys;

            if (count % 1000 == 0) {
                uart.print("\r\n[took {d: >3}µs] ", .{took_us});

                for (0..mux_len) |col| {
                    uart.print("c{d}:[", .{col});

                    for (0..mux_num) |row| {
                        const index = (col * mux_num) + row;

                        const is_pressed: u1 = @intFromBool((keys & (@as(u32, 1) << @truncate(index))) != 0);
                        uart.print("{d}{s}", .{ is_pressed, if (row < mux_num - 1) " " else "" });
                    }
                    uart.print("]  ", .{});
                }

                uart.print("raw: {b:0>27} acc: {b:0>27}", .{ keys, acc });
                uart.flush();
                uart.wait();
            }

            count +%= 1;
        }
    }
}

pub fn saadcHandler() callconv(.c) void {
    const saadc = nrf54.saadc_s;
    saadc.events_end().write(.{ .events_end = .notgenerated });

    @memcpy(&scanned, &scanbuf);
    saadc.tasks_start().write(.{ .tasks_start = .trigger });

    const stopwatch = nrf54.timer20_s;
    stopwatch.tasks_start().write(.{ .tasks_start = .trigger });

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
