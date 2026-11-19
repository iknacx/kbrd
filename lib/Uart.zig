const std = @import("std");
const pac = @import("pac");

const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

const Uart = @This();

pub const peri = pac.uarte21_s;

pub var tx_buf: [4]u8 align(4) linksection(".dma.uart") = undefined;
pub var rx_buf: [4]u8 align(4) linksection(".dma.uart") = undefined;

reader: Reader = .{
    .buffer = &rx_buf,
    .end = 0,
    .seek = 0,
    .vtable = &.{
        .stream = &stream,
        .readVec = &readVec,
    },
},

writer: Writer = .{
    .buffer = &tx_buf,
    .end = 0,
    .vtable = &.{ .drain = &drain },
},

size: usize = 0,

pub fn init(_: Uart, port: usize, tx: usize, rx: usize) void {
    const p = switch (port) {
        0 => pac.p0_s,
        1 => pac.p1_s,
        2 => pac.p2_s,
        else => unreachable,
    };

    p.pin_cnf[tx].write(.{ .dir = .output, .input = .disconnect });
    p.pin_cnf[rx].write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    peri.psel.txd.write(.{ .port = @intCast(port), .pin = @intCast(tx), .connect = .connected });
    peri.psel.rxd.write(.{ .port = @intCast(port), .pin = @intCast(rx), .connect = .connected });
    peri.baudrate.write(.{ .baudrate = .baud115200 });
    peri.errorsrc.write(.{ .overrun = true, .parity = true, .framing = true, .@"break" = true });
    peri.events_dma.rx.end.write(.{ .end = .not_generated });
    peri.enable.write(.{ .enable = .enabled });
}

fn readVec(r: *Reader, data: [][]u8) Reader.Error!usize {
    const uart: *Uart = @alignCast(@fieldParentPtr("reader", r));
    var total_read: usize = 0;

    for (data) |slice| {
        if (slice.len == 0) {
            if (r.end < r.buffer.len) {
                // fallback to per byte read
                const inc = if (uart.size > 0) uart.size else 1;
                uart.recv(r.buffer[r.end .. r.end + inc], true);
                r.end += inc;
                uart.size = 0;
            }
            continue;
        }

        var offset: usize = 0;
        while (offset < slice.len) {
            const chunk = @min(slice.len - offset, rx_buf.len);
            uart.recv(rx_buf[0..chunk], true);
            @memcpy(slice[offset .. offset + chunk], rx_buf[0..chunk]);
            offset += chunk;
            total_read += chunk;
        }
    }

    return total_read;
}

fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
    const uart: *Uart = @alignCast(@fieldParentPtr("reader", r));

    if (r.end > r.seek) {
        const written = try w.write(r.buffer[r.seek..r.end]);
        r.seek += written;
        return written;
    }

    const fetch = switch (limit) {
        .unlimited => rx_buf.len,
        else => limit.minInt(rx_buf.len),
    };

    if (fetch == 0) return 0;

    r.seek = 0;
    uart.recv(r.buffer[0..fetch], true);
    r.end = fetch;

    const written = try w.write(r.buffer[0..fetch]);
    r.seek += written;
    return written;
}

fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const uart: *Uart = @alignCast(@fieldParentPtr("writer", w));

    if (w.end > 0) {
        uart.send(w.buffer[0..w.end]);
        w.end = 0;
    }

    var consumed: usize = 0;
    if (data.len > 0) {
        for (data[0..data.len]) |slice| {
            var offset: usize = 0;
            while (offset < slice.len) {
                const size = @min(slice.len - offset, tx_buf.len);
                @memcpy(tx_buf[0..size], slice[offset .. offset + size]);

                uart.send(tx_buf[0..size]);
                offset += size;
            }

            consumed += slice.len;
        }

        const last = data[data.len - 1];
        for (1..splat) |_| {
            var offset: usize = 0;
            while (offset < last.len) {
                const size = @min(last.len - offset, tx_buf.len);
                @memcpy(tx_buf[0..size], last[offset .. offset + size]);

                uart.send(tx_buf[0..size]);
                offset += size;
            }
        }

        consumed += last.len;
    }

    return consumed;
}

pub fn send(_: *Uart, payload: []const u8) void {
    if (payload.len == 0) return;

    peri.dma.tx.ptr.write(.{ .ptr = @intFromPtr(payload.ptr) });
    peri.dma.tx.maxcnt.write(.{ .maxcnt = @intCast(payload.len) });
    peri.tasks_dma.tx.start.write(.{ .start = .trigger });

    while (peri.events_dma.tx.end.read().end != .generated) {}
    peri.events_dma.tx.end.write(.{ .end = .not_generated });
}

pub fn recv(_: *Uart, payload: []u8, wait: bool) void {
    peri.dma.rx.ptr.write(.{ .ptr = @intFromPtr(payload.ptr) });
    peri.dma.rx.maxcnt.write(.{ .maxcnt = @truncate(payload.len) });
    peri.tasks_dma.rx.start.write(.{ .start = .trigger });

    if (wait) {
        while (peri.events_dma.rx.end.read().end != .generated) {}
        peri.events_dma.rx.end.write(.{ .end = .not_generated });
        asm volatile ("" ::: .{ .memory = true });
    }
}
