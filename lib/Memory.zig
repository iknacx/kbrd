const std = @import("std");

/// The hardware memory boundary.
/// A single page perfectly fits a 128-bit wordline footer at its absolute end.
pub const PAGE_SIZE: u32 = 0x1000;

const Memory = @This();

const empty = Memory{ .mem = &.{}, .pages = 0 };

/// aligned memory ready to use
mem: []u8,

/// total number of hardware pages that fit in 'mem'
pages: usize,

pub const Slot = struct {
    pub const Kind = enum(u16) {
        code = 0xC0DE, // main program (arm)
        flpr = 0xF192, // flpr program (rv32)
        data = 0xDA7A, // key layer + misc data
        call = 0xCA11, // key actions callback
        boot = 0xB007, // bootloader
        _, // prevent errors by corrupted slots
    };

    /// pointer to slot bytes, excluding footer
    data: []u8,

    /// pointer to the slot footer
    footer: *Footer,
    staged: ?Footer = null,

    /// Returns the number of hardware pages required to store `byte_len` bytes plus a footer.
    pub fn pageCount(byte_len: u32) usize {
        const span = std.math.add(u64, byte_len, @sizeOf(Footer)) catch unreachable;
        return @intCast(std.math.divCeil(u64, span, PAGE_SIZE) catch unreachable);
    }

    fn getDataSlice(footer: *Footer, byte_len: u32) []u8 {
        const span = pageCount(byte_len) * PAGE_SIZE - @sizeOf(Footer);
        const addr = @intFromPtr(footer) - span;
        const ptr: [*]u8 = @ptrFromInt(addr);
        return ptr[0..byte_len];
    }

    /// creates a new slot with footer in ram before it is commited
    pub fn init(footer: *Footer, staged: Footer) Slot {
        return Slot{
            .data = getDataSlice(footer, staged.length),
            .footer = footer,
            .staged = staged,
        };
    }

    /// loads the slot from the footer pointer
    pub fn load(footer: *Footer) Slot {
        return Slot{
            .data = getDataSlice(footer, footer.length),
            .footer = footer,
        };
    }

    /// Returns true if the footer magic is valid and the CRC-32 of `data` matches `footer.chksum`.
    pub fn check(slot: Slot) bool {
        return slot.footer.magic == Footer.MAGIC and
            slot.footer.chksum == std.hash.Crc32.hash(slot.data);
    }

    /// Computes the payload CRC-32, writes the staged footer directly, and verifies the slot.
    /// Intended for RAM/host-test buffers; NVM callers must use `commitWith`.
    pub fn commit(slot: *Slot) !void {
        const RamWriter = struct {
            fn write(_: @This(), dst_addr: usize, src: []const u8) !void {
                const dst: [*]u8 = @ptrFromInt(dst_addr);
                @memcpy(dst[0..src.len], src);
            }
        };
        return slot.commitWith(RamWriter{});
    }

    /// Computes the payload CRC-32, writes the staged footer via `writer`, and verifies the slot.
    pub fn commitWith(slot: *Slot, writer: anytype) !void {
        if (slot.staged) |staged| {
            var final = staged;
            final.chksum = std.hash.Crc32.hash(slot.data);
            try writer.write(@intFromPtr(slot.footer), std.mem.asBytes(&final));
            slot.staged = null;
            if (!slot.check()) return error.CorruptSlot;
        } else {
            return error.AlreadyCommitted;
        }
    }

    pub fn format(self: Slot, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const ptr: usize = @intFromPtr(self.data.ptr);

        const f = self.staged orelse self.footer.*;

        try writer.print("Slot @ 0x{x}: (kind: {t}, index: {d}, length: {d} bytes, checksum: 0x{x}, fptr: 0x{x}) ", .{
            ptr,      f.kind,   f.index,
            f.length, f.chksum, @intFromPtr(self.footer),
        });
    }
};

/// slot signature written at the absolute end of the slot
///
/// it is 128-bit long because current RRAM wordline is 128 bits
const Footer = bitpack struct(u128) {
    const MAGIC = 0xF007;

    magic: u16,
    kind: Slot.Kind,

    // current slot's index, last slot gets loaded
    index: u32 = 0,

    // logical payload size in bytes
    length: u32 = 0,

    // CRC-32/ISO-HDLC over `slot.data` (exact used bytes).
    chksum: u32 = 0,
};

/// initialize memory controller
/// converts the passed address and size
/// to a perfect aligned slice of bytes
pub fn init(address: usize, size: usize) Memory {
    const aligned_start = std.mem.alignForward(usize, address, PAGE_SIZE);
    const aligned_end = std.mem.alignBackward(usize, address + size, PAGE_SIZE);

    if (aligned_start >= aligned_end) return .empty;
    const aligned_len = aligned_end - aligned_start;

    const aligned_ptr: [*]u8 = @ptrFromInt(aligned_start);

    return Memory{
        .mem = aligned_ptr[0..aligned_len],
        .pages = aligned_len / PAGE_SIZE,
    };
}

/// converts the physical address of the slot
/// into an index [0..mem.len], where 0 is the very end
/// and then calculate the page offset with that index
fn getOffset(self: Memory, slot: Slot) usize {
    const mptr = @intFromPtr(self.mem.ptr);
    const fptr = @intFromPtr(slot.footer);

    const idx = fptr - mptr;
    return (self.mem.len - idx - @sizeOf(Footer)) / PAGE_SIZE;
}

// converts from page offset [0..pages] to index [0..mem.len] (reversed)
fn getIndex(self: Memory, page_offset: usize) usize {
    return self.mem.len - page_offset * PAGE_SIZE - @sizeOf(Footer);
}

fn pagesForBytes(self: Memory, byte_len: u32) ?usize {
    if (byte_len == 0) return null;
    if (byte_len > self.mem.len -| @sizeOf(Footer)) return null;
    return Slot.pageCount(byte_len);
}

/// looks for the latest slot (according to footer 'index')
/// each kind of slot has their independent footer 'index'
///
/// the search is done backwards
pub fn find(self: Memory, kind: Slot.Kind, start_page: usize) ?Slot {
    var length: usize = 0;
    var offset: usize = start_page;
    var last: ?*Footer = null;
    for (0..self.pages) |_| {
        offset += length;
        if (offset >= self.pages) offset = 0;

        const idx = self.getIndex(offset);
        const footer: *Footer = @ptrCast(@alignCast(&self.mem[idx]));

        const pages = if (footer.magic == Footer.MAGIC) self.pagesForBytes(footer.length) else null;
        const step = pages orelse {
            length = 1;
            continue;
        };
        if (offset + step > self.pages) {
            length = 1;
            continue;
        }
        length = step;

        if (footer.kind != kind) continue;

        const slot = Slot.load(footer);
        if (!slot.check()) {
            length = 1;
            continue;
        }

        if (last) |l| {
            const diff = footer.index -% l.index;
            if (diff >= 0x8000_0000) break;
        }

        last = footer;
    }

    if (last) |l| return Slot.load(l);
    return null;
}

/// determines where to place next 'kind' slot storing `byte_len` payload bytes
/// avoids collisions with other slot types and wraps around the memory
pub fn alloc(self: Memory, kind: Slot.Kind, byte_len: u32) !Slot {
    if (byte_len == 0) return error.ZeroSize;
    const page_count = self.pagesForBytes(byte_len) orelse return error.OutOfMemory;

    // fallback values
    var index: u32 = 0;
    var offset: usize = 0;

    // find an existing slot, and update the fallback values
    if (self.find(kind, 0)) |slot| {
        const self_offset = self.getOffset(slot);
        const slot_pages = self.pagesForBytes(slot.footer.length) orelse return error.InvalidFooter;

        offset = self_offset + slot_pages;
        if (offset >= self.pages) offset -= self.pages;

        index = slot.footer.index +% 1;
    }

    // temporal struct to save protected slot page offset range
    const Region = struct { start: usize, end: usize };

    const protect = switch (kind) {
        .code => [_]Slot.Kind{ .flpr, .data, .call, .boot },
        .flpr => [_]Slot.Kind{ .code, .data, .call, .boot },
        .data => [_]Slot.Kind{ .flpr, .code, .call, .boot },
        .call => [_]Slot.Kind{ .flpr, .code, .data, .boot },
        .boot => [_]Slot.Kind{ .flpr, .code, .data, .call },
        else => return error.InvalidFooter,
    };

    var regions: [protect.len]?Region = @splat(null);

    for (protect, 0..) |k, i| if (self.find(k, 0)) |slot| {
        const r_start = self.getOffset(slot);
        const r_pages = self.pagesForBytes(slot.footer.length) orelse continue;
        const r_end = r_start + r_pages - 1;
        regions[i] = .{ .start = r_start, .end = r_end };
    };

    var attempts: usize = 0;
    search: while (attempts <= self.pages) : (attempts += 1) {
        if (offset + page_count > self.pages) offset = 0;
        const offset_end = offset + page_count - 1;

        for (regions) |ro| if (ro) |r| {
            if (offset <= r.end and offset_end >= r.start) {
                offset = r.end + 1;
                if (offset >= self.pages) offset -= self.pages;
                continue :search;
            }
        };

        break;
    } else return error.OutOfMemory;

    const idx = self.getIndex(offset);
    const footer: *Footer = @ptrCast(@alignCast(&self.mem[idx]));
    return Slot.init(footer, Footer{
        .magic = Footer.MAGIC,
        .kind = kind,
        .index = index,
        .length = byte_len,
        .chksum = 0,
    });
}

// --- tests ---
const testing = std.testing;

fn testBytes(page_count: usize) u32 {
    return @intCast(page_count * PAGE_SIZE - @sizeOf(Footer));
}

fn expectPhysicalAddress(mem: Memory, slot: Memory.Slot, offset: usize, page_count: usize) !void {
    // calculate the address of slot payload with offset and page count
    const expected_addr = @intFromPtr(mem.mem.ptr) + mem.mem.len - (offset + page_count) * PAGE_SIZE;

    // compare it to the payload slice stored in slot
    try testing.expectEqual(expected_addr, @intFromPtr(slot.data.ptr));

    const span_end = &slot.data.ptr[page_count * PAGE_SIZE - @sizeOf(Footer)];
    try testing.expectEqual(@intFromPtr(slot.footer), @intFromPtr(span_end));
}

test "fix misaligned buffer at init" {
    // intentionally pass a misaligned buffer
    var raw: [16 * PAGE_SIZE + 100]u8 align(1) = undefined;
    const mem = Memory.init(@intFromPtr(&raw) + 15, raw.len - 15);

    // it should fix the buffer by aligning the start forwards and end backwards
    // possibly decreasing the page capacity
    try testing.expect(mem.pages > 0);
    try testing.expect(mem.pages <= 16);
    try testing.expect(mem.mem.len % PAGE_SIZE == 0);
}

test "fail when allocating a 0-length slot" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    try testing.expectError(error.ZeroSize, mem.alloc(.code, 0));
}

test "basic sequential alloc" {
    var raw: [8 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    var s1 = try mem.alloc(.code, testBytes(1));
    try s1.commit();
    try testing.expectEqual(@as(u32, 0), s1.footer.index);
    try testing.expectEqual(@as(usize, 0), mem.getOffset(s1));
    try expectPhysicalAddress(mem, s1, 0, 1);

    var s2 = try mem.alloc(.code, testBytes(2));
    try s2.commit();
    try testing.expectEqual(@as(u32, 1), s2.footer.index);
    try testing.expectEqual(@as(usize, 1), mem.getOffset(s2));
    try expectPhysicalAddress(mem, s2, 1, 2);

    // check if found one is the latest
    const found = mem.find(.code, 0).?;
    try testing.expectEqual(@as(u32, 1), found.footer.index);
}

test "correct wrap around" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    { // occupy 3/4 of memory
        var tmp = try mem.alloc(.code, testBytes(3));
        try tmp.commit();
    }

    // try to allocate a smaller slot but enough to cause wrap around
    var wrap = try mem.alloc(.code, testBytes(2));
    try wrap.commit();

    // it should have wrapped back to offset 0
    try testing.expectEqual(@as(usize, 0), mem.getOffset(wrap));
    try testing.expectEqual(testBytes(2), wrap.footer.length);
}

test "wrap around skipping active slot at 0" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    { // allocate call fixed at 0
        var tmp = try mem.alloc(.call, testBytes(1));
        try tmp.commit();
    }

    { // leave only one page left at the end
        var tmp = try mem.alloc(.code, testBytes(2));
        try tmp.commit();
    }

    // extra: trying to allocate another slot type should fail
    try testing.expectError(error.OutOfMemory, mem.alloc(.data, testBytes(2)));

    // allocate a bigger slot that doesn't fit at the end
    var wrap = try mem.alloc(.code, testBytes(2));
    try wrap.commit();

    // it should wrap around and jump the call slot, being placed at index 1
    try testing.expectEqual(@as(usize, 1), mem.getOffset(wrap));
    try testing.expectEqual(testBytes(2), wrap.footer.length);
    try expectPhysicalAddress(mem, wrap, 1, 2);
}

test "allocate slot in the middle" {
    var raw: [8 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    { // create first code slot
        var tmp = try mem.alloc(.code, testBytes(2));
        try tmp.commit();
    }

    // allocate call slot 4 times, last one is active
    // leaves a gap of length 3 pages
    for (0..4) |_| {
        var tmp = try mem.alloc(.call, testBytes(1));
        try tmp.commit();
    }

    // since after the last code slot there's a gap
    // allocating a slot of length 3 should fit in there
    var code = try mem.alloc(.code, testBytes(3));
    try code.commit();

    try testing.expectEqual(@as(usize, 2), mem.getOffset(code));

    // ensure call slot is ok
    const call = mem.find(.call, 0).?;
    try testing.expectEqual(@as(usize, 5), mem.getOffset(call));
    try expectPhysicalAddress(mem, call, 5, 1);
}

test "overwrite itself" {
    var raw: [16 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    // fill the entire memory with code slot
    var s1 = try mem.alloc(.code, testBytes(16));
    try s1.commit();
    try testing.expectEqual(@as(usize, 0), mem.getOffset(s1));

    // allocating another type of slot should fail
    try testing.expectError(error.OutOfMemory, mem.alloc(.data, testBytes(1)));

    // but trying to allocate the same type of slot is allowed
    var s2 = try mem.alloc(.code, testBytes(1));
    try s2.commit();
    try testing.expectEqual(@as(usize, 0), mem.getOffset(s2));
}

test "reuse old slots" {
    var raw: [6 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    // simulate history of rewrites
    for (0..2) |_| {
        var tmp_code = try mem.alloc(.code, testBytes(1));
        try tmp_code.commit();

        var tmp_data = try mem.alloc(.data, testBytes(1));
        try tmp_data.commit();
    }

    // latest slots
    var active_code = try mem.alloc(.code, testBytes(1));
    try active_code.commit();

    var active_data = try mem.alloc(.data, testBytes(1));
    try active_data.commit();

    // checking correct index
    try testing.expectEqual(@as(usize, 4), mem.getOffset(active_code));
    try testing.expectEqual(@as(usize, 5), mem.getOffset(active_data));

    // here is the end of memory, this allocation should be placed
    // at the start of memory, and safely overwrite unused (old) slots
    var big_code = try mem.alloc(.code, testBytes(3));
    try big_code.commit();

    try testing.expectEqual(@as(usize, 0), mem.getOffset(big_code));
}

test "skip small gap and protected (active) slot" {
    var raw: [8 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    {
        var tmp = try mem.alloc(.code, testBytes(2));
        try tmp.commit();
    }

    // allocate data slot 3 times, leaving 2 obsolete, and last one active
    // generating a gap of 2 pages
    for (0..3) |_| {
        var tmp = try mem.alloc(.data, testBytes(1));
        try tmp.commit();
    }

    // allocate a new code slot, but with length of 3
    var next_code = try mem.alloc(.code, testBytes(3));
    try next_code.commit();

    // the new code should not fit between the code and data gap (2)
    // so it must jump the gap and the data slot to index 5
    try testing.expectEqual(@as(usize, 5), mem.getOffset(next_code));
    try expectPhysicalAddress(mem, next_code, 5, 3);
}

test "complex case" {
    var raw: [16 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    { // first code slot
        var code = try mem.alloc(.code, testBytes(1));
        try code.commit();
        try testing.expectEqual(0, mem.getOffset(code));
    }

    for (0..3) |i| { // leave 2 gaps behind + active data slot
        var data = try mem.alloc(.data, testBytes(1));
        try data.commit();
        try testing.expectEqual(i + 1, mem.getOffset(data));
    }

    // fill the gaps by data, needed because allocator will
    // optimize space, and won't let us have gaps because call slot is new
    for (0..2) |i| {
        var tmp = try mem.alloc(.call, testBytes(1));
        try tmp.commit();
        try testing.expectEqual(i + 1, mem.getOffset(tmp));
    }

    for (0..4) |i| { // leave 3 gaps behind + active call slot
        var call = try mem.alloc(.call, testBytes(1));
        try call.commit();
        try testing.expectEqual(i + 4, mem.getOffset(call));
    }

    // now code needs 4 pages
    // it does not fit in any of the gaps, so it must be placed after active call slot
    {
        var code = try mem.alloc(.code, testBytes(4));
        try code.commit();
        try testing.expectEqual(8, mem.getOffset(code));
        try expectPhysicalAddress(mem, code, 8, 4);
    }

    {
        // let's advance code one more time so it ends up at the end of mem
        var code = try mem.alloc(.code, testBytes(1));
        try code.commit();
        try testing.expectEqual(12, mem.getOffset(code));

        // also move call slot to increase the gap, it will use a code gap
        var call = try mem.alloc(.call, testBytes(1));
        try call.commit();
        try testing.expectEqual(8, mem.getOffset(call));
    }

    {
        // now there are 3 pages empty at the end but code needs 4
        // it must wrap around, but it also doesn't fit between start and active data
        // so it skips that gap and ends up living in between data and call
        var code = try mem.alloc(.code, testBytes(4));
        try code.commit();
        try testing.expectEqual(4, mem.getOffset(code));
        try expectPhysicalAddress(mem, code, 4, 4);
    }
}

test "ignore corrupted slot" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    var s1 = try mem.alloc(.code, testBytes(1));
    try s1.commit();
    try testing.expectEqual(@as(u32, 0), s1.footer.index);

    // simulate corruption
    s1.footer.magic = 0xDEAD;

    // should overwrite corrupted slot
    var s2 = try mem.alloc(.code, testBytes(1));
    try s2.commit();
    try testing.expectEqual(@as(usize, 0), mem.getOffset(s2));

    // since it overwrote corrupted one, it should have the same index
    try testing.expectEqual(@as(u32, 0), s2.footer.index);
}

test "OOM when memory is full" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    var s1 = try mem.alloc(.code, testBytes(4));
    try s1.commit();

    try testing.expectError(error.OutOfMemory, mem.alloc(.data, testBytes(1)));
}

test "reaching index overflow" {
    var raw: [8 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    var s1 = try mem.alloc(.code, testBytes(1));
    try s1.commit();
    s1.footer.index = std.math.maxInt(u32);

    var s2 = try mem.alloc(.code, testBytes(1));
    try s2.commit();
    try testing.expectEqual(@as(u32, 0), s2.footer.index);

    const found = mem.find(.code, 0).?;
    try testing.expectEqual(@as(u32, 0), found.footer.index);
    try expectPhysicalAddress(mem, found, 1, 1);
}

test "full emulation + update rollback" {
    var raw: [16 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;

    const code_payload = "hello, world!";
    const bad_payload = "bad slot";

    const data_payload = "foo bar baz, persistent data";

    const call_payload1 = "1 + 1 = 11";
    const call_payload2 = "2 * 2 = 4";

    { // first boot, flashing fw
        const mem = Memory.init(@intFromPtr(&raw), raw.len);
        var code = try mem.alloc(.code, testBytes(2));
        @memcpy(code.data[0..code_payload.len], code_payload);
        try code.commit();

        var call = try mem.alloc(.call, testBytes(1));
        @memcpy(call.data[0..call_payload1.len], call_payload1);
        try call.commit();

        var data = try mem.alloc(.data, testBytes(3));
        @memcpy(data.data[0..data_payload.len], data_payload);
        try data.commit();
    }

    { // reset/reboot, loading fw
        const mem = Memory.init(@intFromPtr(&raw), raw.len);
        const code = mem.find(.code, 0).?;
        const data = mem.find(.data, 0).?;
        const call = mem.find(.call, 0).?;

        try testing.expectEqual(@as(usize, 0), mem.getOffset(code));
        try testing.expectEqual(testBytes(2), code.footer.length);

        try testing.expectEqual(@as(usize, 2), mem.getOffset(call));
        try testing.expectEqual(testBytes(1), call.footer.length);

        try testing.expectEqual(@as(usize, 3), mem.getOffset(data));
        try testing.expectEqual(testBytes(3), data.footer.length);

        const code_read = code.data[0..code_payload.len];
        try testing.expectEqualStrings(code_payload, code_read);

        const call_read = call.data[0..call_payload1.len];
        try testing.expectEqualStrings(call_payload1, call_read);

        const data_read = data.data[0..data_payload.len];
        try testing.expectEqualStrings(data_payload, data_read);
    }

    { // uploaded call and code, but only code fails
        const mem = Memory.init(@intFromPtr(&raw), raw.len);

        var call = try mem.alloc(.call, testBytes(2));
        @memcpy(call.data[0..call_payload2.len], call_payload2);
        try call.commit();

        var code = try mem.alloc(.code, testBytes(3));
        @memcpy(code.data[0..bad_payload.len], bad_payload);

        try code.commit();

        const found_call = mem.find(.call, 0).?;
        try testing.expectEqual(@as(usize, 6), mem.getOffset(found_call));
        try testing.expectEqual(testBytes(2), found_call.footer.length);
        try expectPhysicalAddress(mem, found_call, 6, 2);

        const read_call = found_call.data[0..call_payload2.len];
        try testing.expectEqualStrings(call_payload2, read_call);

        const found_code = mem.find(.code, 0).?;
        try testing.expectEqual(@as(usize, 8), mem.getOffset(found_code));
        try testing.expectEqual(testBytes(3), found_code.footer.length);
        try expectPhysicalAddress(mem, found_code, 8, 3);

        const read = found_code.data[0..bad_payload.len];
        try testing.expectEqualStrings(bad_payload, read);

        // simulating memory corruption
        code.footer.magic = 0xFFFF;
    }

    { // reboot after failure, should rollback to first code slot
        const mem = Memory.init(@intFromPtr(&raw), raw.len);
        const code = mem.find(.code, 0).?;
        const data = mem.find(.data, 0).?;
        const call = mem.find(.call, 0).?;

        try testing.expectEqual(@as(usize, 0), mem.getOffset(code));
        try testing.expectEqual(testBytes(2), code.footer.length);

        try testing.expectEqual(@as(usize, 3), mem.getOffset(data));
        try testing.expectEqual(testBytes(3), data.footer.length);

        try testing.expectEqual(@as(usize, 6), mem.getOffset(call));
        try testing.expectEqual(testBytes(2), call.footer.length);

        const read_code = code.data[0..code_payload.len];
        try testing.expectEqualStrings(code_payload, read_code);

        const read_data = data.data[0..data_payload.len];
        try testing.expectEqualStrings(data_payload, read_data);

        const read_call = call.data[0..call_payload2.len];
        try testing.expectEqualStrings(call_payload2, read_call);
    }
}

test "corrupted payload CRC rejects latest slot and falls back to previous" {
    var raw: [10 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    @memset(&raw, 0xFF);

    const p1 = "valid firmware v1";
    const p2 = "corrupted firmware v2";

    {
        const mem = Memory.init(@intFromPtr(&raw), raw.len);

        var s1 = try mem.alloc(.code, testBytes(2));
        @memcpy(s1.data[0..p1.len], p1);
        try s1.commit();
        try testing.expect(s1.check());

        var s2 = try mem.alloc(.code, testBytes(2));
        @memcpy(s2.data[0..p2.len], p2);
        try s2.commit();
        try testing.expect(s2.check());

        // Flip a single bit in the latest slot's payload after commit.
        s2.data[0] ^= 0x01;
        try testing.expect(!s2.check());
    }

    const mem = Memory.init(@intFromPtr(&raw), raw.len);
    const found = mem.find(.code, 0).?;
    try testing.expectEqual(@as(usize, 0), mem.getOffset(found));
    try testing.expectEqualStrings(p1, found.data[0..p1.len]);
}

test "exact byte length ignores trailing residual bytes in checksum" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    @memset(&raw, 0xAA);

    const payload = "hello, world!";
    const mem = Memory.init(@intFromPtr(&raw), raw.len);

    var s1 = try mem.alloc(.code, payload.len);
    @memcpy(s1.data, payload);
    try s1.commit();

    try testing.expectEqual(@as(u32, payload.len), s1.footer.length);
    try testing.expectEqual(payload.len, s1.data.len);
    try testing.expectEqual(std.hash.Crc32.hash(payload), s1.footer.chksum);

    // Mutate unused tail bytes between payload end and footer; slot remains valid.
    raw[3 * PAGE_SIZE + payload.len + 5] ^= 0x55;

    const found = mem.find(.code, 0).?;
    try testing.expectEqualStrings(payload, found.data);
    try testing.expectEqual(std.hash.Crc32.hash(payload), found.footer.chksum);

    // Boundary: one byte over 1 page (PAGE_SIZE - 16 + 1) spans 2 pages cleanly.
    var s2 = try mem.alloc(.data, PAGE_SIZE - @sizeOf(Footer) + 1);
    @memset(s2.data, 0x42);
    try s2.commit();
    try expectPhysicalAddress(mem, s2, 1, 2);
}

test "corrupted oversized footer length does not overflow" {
    var raw: [4 * PAGE_SIZE]u8 align(PAGE_SIZE) = undefined;
    @memset(&raw, 0xFF);

    const mem = Memory.init(@intFromPtr(&raw), raw.len);
    var s1 = try mem.alloc(.code, 16);
    @memset(s1.data, 0x11);
    try s1.commit();

    s1.footer.length = std.math.maxInt(u32);
    try testing.expect(mem.find(.code, 0) == null);
}
