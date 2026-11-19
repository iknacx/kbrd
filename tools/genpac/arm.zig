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
        \\    // enables the interrupt by writing to NVIC_ISER
        \\    pub inline fn enable(self: Interrupt) void {{
        \\        const val = @intFromEnum(self);
        \\        const nvic: [*]volatile u32 = @ptrFromInt(0xE000E100);
        \\        nvic[val / 32] = @as(u32, 1) << @intCast(val % 32);
        \\    }}
        \\
        \\    // disables the interrupt by writing to NVIC_ICER
        \\    pub inline fn disable(self: Interrupt) void {{
        \\        const val = @intFromEnum(self);
        \\        const nvic: [*]volatile u32 = @ptrFromInt(0xE000E180);
        \\        nvic[val / 32] = @as(u32, 1) << @intCast(val % 32);
        \\    }}
        \\}};
        \\
        \\pub const interrupt: @import("std").lang.CallingConvention = .c;
        \\pub const exception: @import("std").lang.CallingConvention = .c;
        \\
        \\pub const ExceptionHandler = *const fn () callconv(exception) noreturn;
        \\pub const InterruptHandler = *const fn () callconv(interrupt) void;
        \\
        \\fn unhandledException() callconv(exception) noreturn {{
        \\    asm volatile ("bkpt #0" ::: .{{ .memory = true }});
        \\    while (true) asm volatile ("wfi" ::: .{{ .memory = true }});
        \\}}
        \\
        \\fn unhandledInterrupt() callconv(interrupt) void {{
        \\    asm volatile ("bkpt #0" ::: .{{ .memory = true }});
        \\    while (true) asm volatile ("wfi" ::: .{{ .memory = true }});
        \\}}
        \\
        \\pub const VectorTable = extern struct {{
        \\    sp: *const anyopaque,
        \\    reset: ExceptionHandler,
        \\    nmi: ExceptionHandler = unhandledException,
        \\    hardFault: ExceptionHandler = unhandledException,
        \\    memManage: ExceptionHandler = unhandledException,
        \\    busFault: ExceptionHandler = unhandledException,
        \\    usageFault: ExceptionHandler = unhandledException,
        \\    secureFault: ExceptionHandler = unhandledException,
        \\    ___e08: u32 = 0,
        \\    ___e09: u32 = 0,
        \\    ___e10: u32 = 0,
        \\    svCall: ExceptionHandler = unhandledException,
        \\    debugMonitor: ExceptionHandler = unhandledException,
        \\    ___e13: u32 = 0,
        \\    pendSV: ExceptionHandler = unhandledException,
        \\    sysTick: ExceptionHandler = unhandledException,
        \\
        \\    irq: [{0d}]InterruptHandler = blk: {{
        \\        var arr: [{0d}]InterruptHandler = undefined;
        \\        for (0..{0d}) |i| arr[i] = &unhandledInterrupt;
        \\        break :blk arr;
        \\    }},
        \\
        \\    pub inline fn setInterrupt(self: *VectorTable, int: Interrupt, handler: InterruptHandler) void {{
        \\        self.irq[@intFromEnum(int)] = handler;
        \\    }}
        \\}};
        \\
    , .{max + 1});
}
