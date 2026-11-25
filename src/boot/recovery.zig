const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("protocol.zig");

pub const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

pub fn recvHeader(uart: *Uart21) !bp.Header {
    const raw = try uart.recv(@sizeOf(bp.Header));
    const hdr: *const bp.Header = @ptrCast(@alignCast(raw));
    return hdr.*;
}

pub fn sendStatus(uart: *Uart21, status: bp.Status) void {
    uart.send(std.mem.asBytes(&bp.Header{
        .id = .status,
        .payload = .{ .status = status },
    }));
}

pub fn allocSlot(mem: *lib.Memory, uart: *Uart21, spec: bp.SlotSpec) ?lib.Memory.Slot {
    return mem.alloc(@fromBackingInt(spec.slot), spec.size) catch |err| {
        sendStatus(uart, switch (err) {
            error.OutOfMemory => .oom,
            else => .invalid_state,
        });
        return null;
    };
}

pub fn probe(uart: *Uart21, mem: *lib.Memory, spec: bp.SlotSpec) void {
    const next = allocSlot(mem, uart, spec) orelse return;
    const prev = mem.find(@fromBackingInt(spec.slot), 0);

    uart.send(std.mem.asBytes(&bp.Header{
        .id = .info,
        .payload = .{ .info = .{
            .next_addr = @intFromPtr(next.data.ptr),
            .prev_addr = if (prev) |p| @intFromPtr(p.data.ptr) else 0,
            .prev_size = if (prev) |p| p.footer.length else 0,
            .prev_chksum = if (prev) |p| p.footer.chksum else 0,
        } },
    }));
}

pub fn flash(uart: *Uart21, mem: *lib.Memory, spec: bp.SlotSpec) !bool {
    var target_slot = allocSlot(mem, uart, spec) orelse return false;
    sendStatus(uart, .ok);

    const nvm: lib.Nvm = .{
        .min_addr = @intFromPtr(mem.mem.ptr),
        .max_addr = @intFromPtr(mem.mem.ptr) + mem.mem.len,
    };

    var size: usize = spec.size;
    var offset: usize = 0;
    var retries: u8 = bp.MAX_RETRIES;
    while (size != 0) {
        const raw = try uart.recv(@min(size, bp.CHUNK_SIZE) + 4);
        const chunk = raw[0 .. raw.len - 4];
        const crc = std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little);

        if (crc != std.hash.Crc32.hash(chunk)) {
            sendStatus(uart, .bad_crc);
            if (retries == 0) return false;
            retries -= 1;
            continue;
        }

        nvm.write(@intFromPtr(target_slot.data.ptr) + offset, chunk) catch {
            sendStatus(uart, .invalid_state);
            return false;
        };

        if (std.hash.Crc32.hash(target_slot.data[offset .. offset + chunk.len]) != crc) {
            sendStatus(uart, .bad_crc);
            if (retries == 0) return false;
            retries -= 1;
            continue;
        }

        offset += chunk.len;
        size -= chunk.len;
        retries = bp.MAX_RETRIES;

        if (size == 0) {
            target_slot.commitWith(nvm) catch {
                sendStatus(uart, .invalid_state);
                return false;
            };
        }

        sendStatus(uart, .ok);
    }

    return true;
}
