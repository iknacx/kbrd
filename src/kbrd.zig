const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");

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

var boot: std.atomic.Value(bool) = .init(false);
var rx_buf: [bp.CHUNK_SIZE + 4]u8 align(4) = undefined;
var memory: [16 * 1024]u8 align(4096) = undefined;

pub fn main() !void {
    // setup button
    const p0 = pac.p0_s;

    p0.pin_cnf[0].write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .s1,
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

    var mem = lib.Memory.init(@intFromPtr(&memory), memory.len);

    // uart echo
    var sync: enum { aa, @"55" } = .aa;
    try uart.startRX(1);
    while (true) {
        asm volatile ("cpsid i" ::: .{ .memory = true });
        defer asm volatile (
            \\cpsie i
            \\isb
            ::: .{ .memory = true });

        if (uart.pending.swap(false, .acq_rel)) {
            const b = uart.buffered()[0];
            switch (sync) {
                .aa => if (b == 0xAA) {
                    sync = .@"55";
                },
                .@"55" => if (b == 0x55) {
                    // re-enable interrupts
                    asm volatile ("cpsie i\nisb" ::: .{ .memory = true });
                    if (handleKctl(&uart, &mem) catch false) break;
                    sync = .aa;
                } else {
                    if (b != 0xAA) sync = .aa;
                },
            }
            try uart.startRX(1);
            continue;
        }

        if (boot.swap(false, .acq_rel)) break;

        asm volatile ("wfi" ::: .{ .memory = true });
    }

    uart.send("\r\n== jumped to slot ==\r\n");
    uart.deinit();
}

fn sendStatus(uart: *Uart21, status: bp.Status) void {
    uart.send(std.mem.asBytes(&bp.Header{
        .id = .status,
        .payload = .{ .status = status },
    }));
}

fn handleKctl(uart: *Uart21, mem: *lib.Memory) !bool {
    var size: usize = 0;
    var slot: ?lib.Memory.Slot = null;

    while (true) {
        const hdr_raw = try uart.recv(@sizeOf(bp.Header));
        const hdr: *const bp.Header = @ptrCast(@alignCast(hdr_raw));

        switch (hdr.id) {
            .alloc => {
                const alloc = hdr.payload.alloc;
                if (alloc.size == 0) {
                    sendStatus(uart, .invalid_state);
                    continue;
                }

                slot = mem.alloc(
                    @fromBackingInt(alloc.slot),
                    @divCeil(alloc.size + 16, lib.Memory.PAGE_SIZE),
                ) catch {
                    sendStatus(uart, .oom);
                    continue;
                };
                size = alloc.size;

                const res = bp.Header{
                    .id = .addr,
                    .payload = .{ .addr = @intFromPtr(slot.?.data.ptr) },
                };
                uart.send(std.mem.asBytes(&res));
            },

            .flash => {
                if (size == 0 or slot == null) {
                    sendStatus(uart, .invalid_state);
                    continue;
                }

                var retries: u8 = bp.MAX_RETRIES;
                while (size != 0) {
                    const raw = try uart.recv(@min(size, bp.CHUNK_SIZE) + 4);
                    const chunk = raw[0 .. raw.len - 4];
                    const crc = std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little);
                    const chk = std.hash.Crc32.hash(chunk);

                    if (crc == chk) {
                        size -= chunk.len;
                        retries = bp.MAX_RETRIES;
                        sendStatus(uart, .ok);
                    } else {
                        sendStatus(uart, .bad_crc);
                        if (retries == 0) return false;
                        retries -= 1;
                    }
                }
                slot = null;
            },

            .cancel => {
                sendStatus(uart, .ok);
                return false;
            },

            .boot => {
                sendStatus(uart, .ok);
                return true;
            },

            else => {
                sendStatus(uart, .bad_cmd);
                return false;
            },
        }
    }
}

fn gpioteHandle() callconv(pac.interrupt) void {
    const gpiote = pac.gpiote30_s;
    gpiote.events_in[0].write(.{ .events_in = .not_generated });

    boot.store(true, .release);
}
