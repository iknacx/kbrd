// #note: kbrd/uart

const std = @import("std");
const pac = @import("pac");

pub const Options = struct {
    tx_pin: u5,
    rx_pin: u5,
    rx_buf: []align(4) u8,

    cancel: ?*std.atomic.Value(bool) = null,
};

pub fn Uart(peri: anytype, irq: pac.Interrupt) type {
    return struct {
        const Self = @This();

        var bound: ?*Self = null;

        rx_buf: []align(4) u8,
        cancel: ?*std.atomic.Value(bool) = null,

        sync_idx: usize = 0,
        pending: std.atomic.Value(bool) = .init(false),
        rx_active: std.atomic.Value(bool) = .init(false),

        pub fn init(gpio: anytype, port: u3, opts: Options) Self {
            gpio.pin_cnf[opts.tx_pin].write(.{ .dir = .output, .input = .disconnect });
            gpio.pin_cnf[opts.rx_pin].write(.{
                .dir = .input,
                .pull = .pullup,
                .input = .connect,
                .sense = .disabled,
                .drive0 = .s0,
                .drive1 = .h1,
            });

            peri.psel.txd.write(.{
                .port = port,
                .pin = opts.tx_pin,
                .connect = .connected,
            });

            peri.psel.rxd.write(.{
                .port = port,
                .pin = opts.rx_pin,
                .connect = .connected,
            });

            peri.baudrate.write(.{ .baudrate = .baud115200 });

            peri.events_dma.rx.end.write(.{ .end = .not_generated });
            peri.errorsrc.write(.{
                .overrun = true,
                .parity = true,
                .framing = true,
                .@"break" = true,
            });

            peri.enable.write(.{ .enable = .enabled });

            return .{
                // .tx_buf = opts.tx_buf,
                .rx_buf = opts.rx_buf,
                .cancel = opts.cancel,
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.rx_active.load(.acquire)) self.stopRX();
            peri.intenclr.write(.{ .dmarxend = .clear });
            irq.disable();

            peri.enable.write(.{ .enable = .disabled });
            bound = null;
        }

        pub fn bind(self: *Self) void {
            bound = self;
            irq.enable();
            peri.intenset.write(.{ .dmarxend = .set });
        }

        pub fn startRX(self: *Self, rx_len: u16) !void {
            if (rx_len > self.rx_buf.len) return error.BufferTooSmall;

            self.pending.store(false, .release);

            peri.events_dma.rx.end.write(.{ .end = .not_generated });
            peri.dma.rx.ptr.write(.{ .ptr = @intFromPtr(self.rx_buf.ptr) });
            peri.dma.rx.maxcnt.write(.{ .maxcnt = rx_len });

            self.rx_active.store(true, .release);
            peri.tasks_dma.rx.start.write(.{ .start = .trigger });
        }

        pub fn stopRX(self: *Self) void {
            peri.intenclr.write(.{ .dmarxend = .clear });

            if (peri.events_dma.rx.end.read().end != .generated) {
                peri.tasks_dma.rx.stop.write(.{ .stop = .trigger });
                while (peri.events_rxto.read().events_rxto != .generated and
                    peri.events_dma.rx.end.read().end != .generated)
                {}
            }

            peri.events_rxto.write(.{ .events_rxto = .not_generated });
            peri.events_dma.rx.end.write(.{ .end = .not_generated });

            self.pending.store(false, .release);
            self.rx_active.store(false, .release);

            peri.intenset.write(.{ .dmarxend = .set });
        }

        pub fn pollSync(self: *Self, seq: []const u8) !bool {
            if (seq.len == 0) return true;
            if (!self.pending.swap(false, .acq_rel)) return false;

            const b = self.buffered()[0];
            if (b == seq[self.sync_idx]) {
                self.sync_idx += 1;
                if (self.sync_idx == seq.len) {
                    self.sync_idx = 0;
                    return true;
                }
            } else {
                self.sync_idx = if (b == seq[0]) 1 else 0;
            }

            try self.startRX(1);
            return false;
        }

        pub fn send(_: *Self, data: []const u8) void {
            var buf: [128]u8 align(4) = undefined;
            var off: usize = 0;
            while (off < data.len) {
                const n = @min(data.len - off, buf.len);
                @memcpy(buf[0..n], data[off..][0..n]);

                peri.dma.tx.ptr.write(.{ .ptr = @intFromPtr(&buf) });
                peri.dma.tx.maxcnt.write(.{ .maxcnt = @intCast(n) });
                peri.tasks_dma.tx.start.write(.{ .start = .trigger });

                while (peri.events_dma.tx.end.read().end != .generated) {}
                peri.events_dma.tx.end.write(.{ .end = .not_generated });
                off += n;
            }
        }

        pub fn recv(self: *Self, len: u16) ![]const u8 {
            if (len == 0) return self.rx_buf[0..0];
            try self.startRX(len);

            while (true) {
                asm volatile ("cpsid i" ::: .{ .memory = true });
                defer asm volatile (
                    \\cpsie i
                    \\isb
                    ::: .{ .memory = true });

                if (self.pending.swap(false, .acq_rel)) {
                    return self.rx_buf[0..len];
                }

                if (self.cancel) |c| if (c.swap(false, .acq_rel)) {
                    self.stopRX();
                    return error.Canceled;
                };

                asm volatile ("wfi" ::: .{ .memory = true });
            }
        }

        pub fn buffered(self: *Self) []const u8 {
            const len = peri.dma.rx.amount.read().amount;
            return self.rx_buf[0..len];
        }

        pub fn interrupt() callconv(pac.interrupt) void {
            peri.events_dma.rx.end.write(.{ .end = .not_generated });
            if (bound) |self| {
                self.pending.store(true, .release);
                self.rx_active.store(false, .release);
            }
        }
    };
}
