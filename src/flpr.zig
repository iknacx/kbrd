const lib = @import("lib");
const pac = @import("pac");

export const vector_table align(64) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{};

    vt.setInterrupt(.timer10, &timerHandle);

    break :blk vt;
};

fn trapHandler() align(64) callconv(pac.interrupt) noreturn {
    asm volatile ("ebreak" ::: .{ .memory = true });
    while (true) asm volatile ("wfi");
}

pub export fn _start() linksection(".init") callconv(.naked) noreturn {
    asm volatile (
        \\lui sp, %hi(__stack_start)
        \\addi sp, sp, %lo(__stack_start)
        \\j entry
    );
}

export fn entry() noreturn {
    lib.startup.initMemory();

    const mtvt = "0x307";

    asm volatile ("csrw " ++ mtvt ++ ", %[vt]" ++
            \\
            \\csrw mtvec, %[trap]
            \\csrsi mstatus, 0x8
        :
        : [vt] "r" (&vector_table),
          [trap] "r" (@intFromPtr(&trapHandler) | 0x3),
        : .{ .memory = true });

    main();
    while (true) asm volatile ("wfi");
}

fn main() void {
    pac.p2_s.pin_cnf[0].write(.{ .dir = .output, .input = .disconnect });

    const timer = pac.timer10_s;

    // twice as slow as boot blinking
    timer.cc[0].write(.{ .cc = 1_000_000 });
    timer.prescaler.write(.{ .prescaler = 4 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

    // setup interrupt and start timer
    pac.Interrupt.enable(.timer10);
    timer.intenset.write(.{ .compare0 = .set });
    timer.tasks_start.write(.{ .tasks_start = .trigger });

    // falls into _start loop
}

var led_on = true;
fn timerHandle() callconv(pac.interrupt) void {
    const p2 = pac.p2_s;
    const timer = pac.timer10_s;

    // clear interrupt
    timer.events_compare[0].write(.{ .events_compare = .not_generated });

    led_on = !led_on;

    if (led_on) {
        p2.outclr.write(.{ .pin0 = .clear });
    } else {
        p2.outset.write(.{ .pin0 = .set });
    }
}
