const lib = @import("lib");
const pac = @import("pac");

pub export fn _start() linksection(".init") callconv(.naked) noreturn {
    asm volatile (
        \\lui sp, %hi(__stack_start)
        \\addi sp, sp, %lo(__stack_start)
        \\j entry
    );
}

export fn entry() noreturn {
    lib.startup.initMemory();

    main();
    while (true) asm volatile ("wfi");
}

var on: bool = false;
fn main() void {
    pac.p2_s.pin_cnf[0].write(.{ .dir = .output, .input = .disconnect });

    while (true) {
        on = !on;
        if (on)
            pac.p2_s.outset.write(.{ .pin0 = .set })
        else
            pac.p2_s.outclr.write(.{ .pin0 = .clear });

        for (0..2_000_000) |_| asm volatile ("" ::: .{ .memory = true });
    }
}
