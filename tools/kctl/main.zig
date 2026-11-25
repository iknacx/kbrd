const std = @import("std");
const bp = @import("bootprotocol");

const Memory = @import("Memory");
const patcher = @import("patcher.zig");

const FlashOpts = struct {
    boot: bool = false,
    force: bool = false,
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();

    const cmd = args.next() orelse return usage();
    if (std.mem.eql(u8, cmd, "patch")) {
        const elf_path = args.next() orelse return usage();
        const addr_str = args.next() orelse return usage();
        const out_path = args.next() orelse return usage();

        const slot_addr = try std.fmt.parseInt(u32, addr_str, 0);
        const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, elf_path, init.gpa, .unlimited);
        defer init.gpa.free(elf_bytes);

        const flat = try patcher.patchElf(init.gpa, elf_bytes, slot_addr);
        defer init.gpa.free(flat);

        const out = try std.Io.Dir.cwd().createFile(init.io, out_path, .{});
        defer out.close(init.io);
        try out.writeStreamingAll(init.io, flat);

        std.log.info("patched {s} -> {s} ({d} bytes @ 0x{x:0>8})", .{ elf_path, out_path, flat.len, slot_addr });
        return;
    }

    if (std.mem.eql(u8, cmd, "boot")) {
        const device = args.next() orelse return usage();
        if (args.next() != null) return usage();
        try bootSerial(init.io, device);
        return;
    }

    if (std.mem.eql(u8, cmd, "flash")) {
        const device = args.next() orelse return usage();
        const slot_name = args.next() orelse return usage();
        const kind = parseSlotKind(slot_name) catch return usage();
        const bin_path = args.next() orelse return usage();
        var opts: FlashOpts = .{};

        while (args.next()) |arg| {
            if (std.mem.eql(u8, arg, "--boot")) {
                opts.boot = true;
            } else if (std.mem.eql(u8, arg, "--force") or std.mem.eql(u8, arg, "-f")) {
                opts.force = true;
            } else {
                return usage();
            }
        }

        try flashSerial(init.io, init.gpa, device, kind, bin_path, opts);
        return;
    }

    return usage();
}

fn parseSlotKind(name: []const u8) !Memory.Slot.Kind {
    if (std.mem.eql(u8, name, "boot")) return .boot;
    if (std.mem.eql(u8, name, "code") or std.mem.eql(u8, name, "kbrd")) return .code;
    if (std.mem.eql(u8, name, "flpr")) return .flpr;
    if (std.mem.eql(u8, name, "data")) return .data;
    if (std.mem.eql(u8, name, "call")) return .call;
    return error.InvalidArgs;
}

fn usage() error{InvalidArgs} {
    std.log.err(
        \\usage:
        \\  kctl patch <elf> <slot_addr> <out.bin>
        \\  kctl flash <device> <slot> <file> [--boot] [--force]
        \\    slots: boot, code (kbrd), flpr, data, call
        \\  kctl boot <device>
    , .{});
    return error.InvalidArgs;
}

fn setupSerial(handle: std.Io.File.Handle, speed: std.posix.speed_t) !void {
    var state = try std.posix.tcgetattr(handle);
    state.iflag = .{};
    state.oflag = .{};
    state.lflag = .{};

    state.cflag.CSIZE = .CS8;
    state.cflag.CREAD = true;
    state.cflag.CLOCAL = true;
    state.cflag.PARENB = false;
    state.cflag.CSTOPB = false;
    state.cflag.CRTSCTS = false;

    var cflag: u32 = @backingInt(state.cflag);
    cflag = (cflag & ~@as(u32, 0x100f)) | @backingInt(speed);
    state.cflag = @fromBackingInt(cflag);

    state.cc[@backingInt(std.os.linux.V.MIN)] = 0;
    state.cc[@backingInt(std.os.linux.V.TIME)] = 100;

    try std.posix.tcsetattr(handle, .FLUSH, state);
    _ = std.os.linux.ioctl(handle, std.os.linux.T.CFLSH, 2); // TCIOFLUSH
}

fn openSerial(io: std.Io, device: []const u8) !std.Io.File {
    const serial = try std.Io.Dir.openFileAbsolute(io, device, .{ .mode = .read_write });
    errdefer serial.close(io);
    try setupSerial(serial.handle, .B115200);
    return serial;
}

fn expectStatus(reader: *std.Io.Reader) !void {
    const res = try reader.takeStruct(bp.Header, .little);
    if (res.id != .status) return error.CorruptedHeader;
    if (res.payload.status != .ok) {
        std.log.err("command failed with status: {t}", .{res.payload.status});
        return error.CommandFailed;
    }
}

fn confirm(io: std.Io) !bool {
    var out_buf: [64]u8 = undefined;
    var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    try out_w.interface.writeAll("continue? [y/N] ");
    try out_w.interface.flush();

    var in_buf: [64]u8 = undefined;
    var in_r = std.Io.File.stdin().readerStreaming(io, &in_buf);
    const line = (in_r.interface.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return false,
        else => return err,
    }) orelse return false;

    const trimmed = std.mem.trim(u8, line, " \t\r");
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

fn sendCommand(writer: *std.Io.Writer, hdr: bp.Header) !void {
    try writer.writeStruct(hdr, .little);
    try writer.flush();
}

fn bootSerial(io: std.Io, device: []const u8) !void {
    const serial = try openSerial(io, device);
    defer serial.close(io);

    var rbuf: [256]u8 = undefined;
    var __r = serial.readerStreaming(io, &rbuf);
    const reader = &__r.interface;

    var wbuf: [256]u8 = undefined;
    var __w = serial.writerStreaming(io, &wbuf);
    const writer = &__w.interface;

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try sendCommand(writer, .{ .id = .boot, .payload = .{ .boot = {} } });
    try expectStatus(reader);
    std.log.info("Booting...", .{});
}

fn expectedArch(kind: Memory.Slot.Kind) ?patcher.Arch {
    return switch (kind) {
        .boot, .code => .arm,
        .flpr => .rv32,
        .data, .call => null,
        _ => null,
    };
}

fn flashSerial(io: std.Io, allocator: std.mem.Allocator, device: []const u8, kind: Memory.Slot.Kind, path: []const u8, opts: FlashOpts) !void {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
    defer allocator.free(raw);

    const payload_len: u32 = if (expectedArch(kind)) |want| blk: {
        const arch = try patcher.elfArch(raw);
        if (arch != want) {
            std.log.err("slot {t} expects {t} ELF, got {t}", .{ kind, want, arch });
            return error.ArchMismatch;
        }
        break :blk try patcher.flatSize(raw);
    } else blk: {
        if (raw.len == 0) return error.EmptyPayload;
        break :blk std.math.cast(u32, raw.len) orelse return error.PayloadTooLarge;
    };

    const serial = try openSerial(io, device);
    defer serial.close(io);

    var rbuf: [1024]u8 = undefined;
    var __r = serial.readerStreaming(io, &rbuf);
    const reader = &__r.interface;

    var wbuf: [1024]u8 = undefined;
    var __w = serial.writerStreaming(io, &wbuf);
    const writer = &__w.interface;

    const spec: bp.SlotSpec = .{
        .size = payload_len,
        .slot = @backingInt(kind),
    };

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try sendCommand(writer, .{
        .id = .probe,
        .payload = .{ .probe = spec },
    });

    var res: bp.Header = try reader.takeStruct(bp.Header, .little);
    const info = switch (res.id) {
        .info => res.payload.info,
        .status => {
            std.log.err("probe failed with status: {t}", .{res.payload.status});
            return error.NoAddr;
        },
        else => return error.CorruptedHeader,
    };

    if (!opts.force and info.prev_addr != 0 and info.prev_size == payload_len) {
        const prev_bytes = if (expectedArch(kind) != null)
            try patcher.patchElf(allocator, raw, info.prev_addr)
        else
            raw;
        defer if (expectedArch(kind) != null) allocator.free(prev_bytes);

        if (std.hash.Crc32.hash(prev_bytes) == info.prev_chksum) {
            std.log.info("Slot({t}) @ 0x{x} already up to date ({d} bytes), skipping flash", .{
                kind, info.prev_addr, payload_len,
            });
            if (opts.boot) {
                try writer.writeAll(&.{ 0xAA, 0x55 });
                try sendCommand(writer, .{ .id = .boot, .payload = .{ .boot = {} } });
                try expectStatus(reader);
            }
            return;
        }
    }

    const patched = if (expectedArch(kind) != null)
        try patcher.patchElf(allocator, raw, info.next_addr)
    else
        raw;
    defer if (expectedArch(kind) != null) allocator.free(patched);

    std.log.info("Slot({t}) @ 0x{x}, flashing {d} bytes", .{ kind, info.next_addr, payload_len });
    if (!try confirm(io)) {
        std.log.info("Aborted", .{});
        return;
    }

    try writer.writeAll(&.{ 0xAA, 0x55 });
    try sendCommand(writer, .{
        .id = .flash,
        .payload = .{ .flash = spec },
    });
    try expectStatus(reader);

    var offset: u32 = 0;
    var retries: u8 = bp.MAX_RETRIES;
    var counter: u32 = 0;
    while (offset != payload_len) {
        const size = @min(bp.CHUNK_SIZE, patched.len - offset);
        const chunk = patched[offset .. offset + size];
        const crc = std.hash.Crc32.hash(chunk);

        try writer.writeAll(chunk);
        try writer.writeInt(u32, crc, .little);
        try writer.flush();

        res = try reader.takeStruct(bp.Header, .little);
        if (res.id != .status) return error.CorruptedHeader;
        switch (res.payload.status) {
            .ok => {
                std.log.info("Wrote {d} bytes (chunk {d})", .{ size, counter });
                offset += size;
                counter += 1;
                retries = bp.MAX_RETRIES;
            },
            .bad_crc => {
                if (retries == 0) return error.CRCFailed;
                std.log.err("CRC mismatch, retrying... ({d} tries left)", .{retries});
                retries -= 1;
            },
            else => |s| {
                std.log.err("flash failed with status: {t}", .{s});
                return error.CommandFailed;
            },
        }
    }

    if (opts.boot) {
        try sendCommand(writer, .{ .id = .boot, .payload = .{ .boot = {} } });
    } else {
        try sendCommand(writer, .{ .id = .cancel, .payload = .{ .cancel = {} } });
    }
    try expectStatus(reader);

    std.log.info("Flashing finished successfully", .{});
}
