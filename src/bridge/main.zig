const rp2040 = @import("rp2040");

extern var __data_start: u32;
extern const __data_size: u32;
extern const __data_load_start: u32;

extern var __bss_start: u32;
extern const __bss_size: u32;
extern const __stack_start: anyopaque;

pub export fn _start() linksection(".boot2") callconv(.c) noreturn {
    rp2040.ssi.ssienr().write(.{ .ssi_en = false });
    rp2040.ssi.baudr().write(.{ .sckdv = 2 });

    rp2040.ssi.ctrlr0().write(.{
        .spi_frf = .std,
        .tmod = .eeprom_read,
        .dfs_32 = 32 - 1,
    });

    rp2040.ssi.ctrlr1().write(.{ .ndf = 0 });

    rp2040.ssi.spi_ctrlr0().write(.{
        .xip_cmd = 0x03,
        .addr_l = 24 / 4,
        .inst_l = .@"8b",
        .trans_type = .@"1c1a",
    });

    rp2040.ssi.ssienr().write(.{ .ssi_en = true });

    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    scb_vtor.* = @intFromPtr(&vector_table);

    asm volatile (
        \\msr msp, %[stack_val]
        \\isb
        \\bx %[jump_addr]
        :
        : [stack_val] "r" (@intFromPtr(vector_table.sp)),
          [jump_addr] "r" (vector_table.reset),
        : .{ .memory = true });

    unreachable;
}

export const vector_table align(256) linksection(".vectors") = blk: {
    const vt = rp2040.VectorTable{
        .sp = &__stack_start,
        .reset = &main,
    };

    break :blk vt;
};

pub fn main() callconv(.c) noreturn {
    const LED_PIN = 9;

    // TODO: add _set _clr _xor peripheral variants and use resets_clr
    _, var rst = rp2040.resets.reset().snapshot();
    rst.io_bank0 = false;
    rst.pads_bank0 = false;
    rp2040.resets.reset().write(rst);

    var rstdn = rp2040.resets.reset_done().read();
    while (!rstdn.io_bank0 or !rstdn.pads_bank0) {
        rstdn = rp2040.resets.reset_done().read();
    }

    rp2040.io_bank0.gpio9_ctrl().write(.{
        .funcsel = .sio_9,
    });

    rp2040.sio.gpio_oe_set().write(.{ .gpio_oe_set = 1 << LED_PIN });

    while (true) {
        rp2040.sio.gpio_out_xor().write(.{ .gpio_out_xor = 1 << LED_PIN });

        var delay: u32 = 2_000_000;
        while (delay > 0) : (delay -= 1) {
            asm volatile ("nop");
        }
    }
}
