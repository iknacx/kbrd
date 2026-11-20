const std = @import("std");
const parser = @import("parser.zig");

pub fn emitInterrupts(w: *std.Io.Writer, interrupts: []const parser.Interrupt) !void {
    var max: usize = 0;
    try w.writeAll("pub const Interrupt = enum(u32) {\n");
    for (interrupts) |interrupt| {
        try w.print("    {s} = {d},\n", .{ interrupt.name, interrupt.number });
        max = interrupt.number;
    }

    try w.print(
        \\    _,
        \\
        \\    // enables the interrupt by setting CLICINT.IE
        \\    pub inline fn enable(self: Interrupt) void {{
        \\        const val = @intFromEnum(self);
        \\        const clicint: [*]volatile u32 = @ptrFromInt(0xF0001000);
        \\        clicint[val] |= @as(u32, 1) << 8;
        \\    }}
        \\
        \\    // disables the interrupt by clearing CLICINT.IE
        \\    pub inline fn disable(self: Interrupt) void {{
        \\        const val = @intFromEnum(self);
        \\        const clicint: [*]volatile u32 = @ptrFromInt(0xF0001000);
        \\        clicint[val] &= ~(@as(u32, 1) << 8);
        \\    }}
        \\}};
        \\
        \\pub const interrupt: @import("std").lang.CallingConvention = .{{ .riscv32_interrupt = .{{ .mode = .machine }} }};
        \\
        \\pub const ExceptionHandler = *const fn () callconv(interrupt) noreturn;
        \\pub const InterruptHandler = *const fn () callconv(interrupt) void;
        \\
        \\fn unhandledException() callconv(interrupt) noreturn {{
        \\    asm volatile ("ebreak" ::: .{{ .memory = true }});
        \\    while (true) asm volatile ("wfi" ::: .{{ .memory = true }});
        \\}}
        \\
        \\fn unhandledInterrupt() callconv(interrupt) void {{
        \\    asm volatile ("ebreak" ::: .{{ .memory = true }});
        \\    while (true) asm volatile ("wfi" ::: .{{ .memory = true }});
        \\}}
        \\
        \\pub const VectorTable = extern struct {{
        \\    reserved: [16]InterruptHandler = @splat(&unhandledInterrupt),
        \\    irq: [{0d}]InterruptHandler = @splat(&unhandledInterrupt),
        \\
        \\    pub inline fn setInterrupt(self: *VectorTable, int: Interrupt, handler: InterruptHandler) void {{
        \\        self.irq[@intFromEnum(int)] = handler;
        \\    }}
        \\}};
        \\
    , .{max + 1});
}
