const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.serial21, &Uart21.interrupt);
    vt.setInterrupt(.gpiote30_0, &gpioteHandle);

    break :blk vt;
};

pub export fn _start() noreturn {
    lib.startup.initMemory();
    lib.startup.initHFXO();

    // enable interrupts
    asm volatile ("cpsie i" ::: .{ .memory = true });

    main() catch {};
    while (true) asm volatile ("wfe");
}

var pressed: std.atomic.Value(bool) = .init(false);

pub fn main() !void {
    const p0 = pac.p0_s;

    p0.pin_cnf[0].write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    const gpiote = pac.gpiote30_s;
    gpiote.config[0].write(.{
        .mode = .event,
        .port = 0,
        .psel = 0,
        .polarity = .hi_to_lo,
    });

    pac.Interrupt.enable(.gpiote30_0);
    gpiote.intenset0.write(.{ .in0 = .set });

    var rx_buf: [8 * 1024]u8 align(4) = undefined;
    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
    });

    uart.bind();
    uart.send("Hello, world!\r\n");

    if (pac.vpr00_s.initpc.read().initpc != 0) {
        pac.vpr00_s.cpurun.write(.{ .en = .running });
    }

    // uart echo
    try uart.startRX(4);
    while (true) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
        defer asm volatile (
            \\cpsie i
            \\isb
            ::: .{ .memory = true });

        if (pressed.swap(false, .acq_rel)) {
            uart.send("\r\nbutton pressed\r\n");
        }

        if (uart.pending.swap(false, .acq_rel)) {
            const buffered = uart.buffered();
            uart.send(buffered);

            if (std.mem.eql(u8, buffered, "quit")) break;

            try uart.startRX(4);
            continue;
        }

        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

fn gpioteHandle() callconv(pac.interrupt) void {
    const gpiote = pac.gpiote30_s;
    gpiote.events_in[0].write(.{ .events_in = .not_generated });

    pressed.store(true, .release);
}
