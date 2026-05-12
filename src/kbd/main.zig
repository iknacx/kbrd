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

    vt.setInterrupt(.timer20, &timerHandle);

    break :blk vt;
};

const text = "SAMPLE\r\n";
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
    p1.pin_cnf(4).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(6).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(7).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(11).write(.{ .dir = .output, .input = .disconnect });

    // timer in domain 2X runs at 16MHz
    const timer = nrf54.timer20_s;
    nrf54.Interrupt.enable(.timer20);

    timer.cc(0).write(.{ .cc = 100 });
    timer.cc(1).write(.{ .cc = 1_000 });
    timer.prescaler().write(.{ .prescaler = 4 }); // 2⁶ = 16, 16MHz / 16 = 1µs
    timer.bitmode().write(.{ .bitmode = .@"32bit" });
    timer.shorts().write(.{ .compare1_clear = .enabled });
    timer.intenset().write(.{ .compare0 = .set });
    timer.tasks_start().write(.{ .tasks_start = .trigger });

    timer.publish_compare(1).write(.{ .en = .enabled, .chidx = 0 });

    const uart = nrf54.uarte20_s;
    p1.pin_cnf(9).write(.{ .dir = .output, .input = .disconnect });
    p1.pin_cnf(8).write(.{ .dir = .input, .input = .connect, .pull = .disabled, .drive0 = .s0, .drive1 = .s1, .sense = .disabled });

    uart.psel().txd().write(.{ .port = 1, .pin = 9, .connect = .connected });
    uart.psel().rxd().write(.{ .port = 1, .pin = 8, .connect = .connected });
    uart.baudrate().write(.{ .baudrate = .baud115200 });
    uart.enable().write(.{ .enable = .enabled });

    uart.dma().tx().ptr().write(.{ .ptr = @intFromPtr(&text) });
    uart.dma().tx().maxcnt().write(.{ .maxcnt = @intCast(text.len) });
    uart.subscribe_dma().tx().start().write(.{ .en = .enabled, .chidx = 0 });

    const dppic = nrf54.dppic20_s;
    dppic.chen().write(.{ .ch0 = .enabled });

    while (true) {
        asm volatile (
            \\sev
            \\wfe
            ::: .{ .memory = true });
    }
}

const SelectState = packed struct(u4) {
    s0: bool = false,
    s1: bool = false,
    s2: bool = false,
    s3: bool = false,
};

var sx: SelectState = .{};
fn timerHandle() callconv(.c) void {
    nrf54.timer20_s.events_compare(0).write(.{ .events_compare = .notgenerated });
    const p1 = nrf54.p1_s;

    const n: *u4 = @ptrCast(&sx);
    n.* +%= 1;

    // simulate partial atomic P0 and P1 write
    _, var w = p1.out().snapshot();
    w.pin4 = if (sx.s0) .high else .low;
    w.pin6 = if (sx.s1) .high else .low;
    p1.out().write(w);
    w.pin7 = if (sx.s2) .high else .low;
    w.pin11 = if (sx.s3) .high else .low;
    p1.out().write(w);
}

pub fn panic(_: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    while (true) {
        asm volatile ("wfe");
    }
}
