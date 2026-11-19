const pac = @import("pac");

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;

pub fn initMemory() void {
    // copying data from rram to ram
    const data_words = @intFromPtr(&__data_size) / 4;
    @memcpy(
        @as([*]u32, @ptrCast(&__data_start))[0..data_words],
        @as([*]const u32, @ptrCast(&__data_load_start))[0..data_words],
    );

    // clear bss
    @memset(@as([*]u32, @ptrCast(&__bss_start))[0 .. @intFromPtr(&__bss_size) / 4], 0);
}

pub fn initHFXO() void {
    // initialize HFXO (crystal oscillator)
    pac.clock_s.tasks_xostart.write(.{ .tasks_xostart = .trigger });
    while (pac.clock_s.events_xostarted.read().events_xostarted != .generated) {}
    pac.clock_s.events_xostarted.write(.{ .events_xostarted = .not_generated });
}
