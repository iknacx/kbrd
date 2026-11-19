const std = @import("std");
const pac = @import("pac");

const Nvm = @This();

const WORDLINE_BYTES = 16;

/// Inclusive lower bound and exclusive upper bound enforced before enabling RRAM writes.
min_addr: usize,
max_addr: usize,

/// Writes `src` bytes to RRAM starting at `dst_addr` using 16-byte wordline buffering,
/// read-before-write comparison to avoid redundant wear, and cache invalidation.
pub fn write(self: Nvm, dst_addr: usize, src: []const u8) !void {
    if (src.len == 0) return;
    if (self.min_addr >= self.max_addr) return error.InvalidBounds;
    if (dst_addr < self.min_addr or dst_addr > self.max_addr) return error.OutOfBounds;
    if (src.len > self.max_addr - dst_addr) return error.OutOfBounds;
    if (dst_addr % WORDLINE_BYTES != 0) return error.UnalignedAddress;

    const rramc = pac.rramc_s;
    while (rramc.ready.read().ready != .ready) {}

    rramc.config.write(.{
        .wen = .enabled,
        .writebufsize = @fromBackingInt(@intCast(1)),
    });
    defer {
        if (rramc.bufstatus.writebufempty.read().empty != .empty) {
            rramc.tasks_commitwritebuf.write(.{ .tasks_commitwritebuf = .trigger });
        }
        while (rramc.ready.read().ready != .ready) {}
        rramc.config.write(.{
            .wen = .disabled,
            .writebufsize = .unbuffered,
        });
        invalidateCache();
    }

    var off: usize = 0;
    while (off < src.len) : (off += WORDLINE_BYTES) {
        const dst_words: *volatile [4]u32 = @ptrFromInt(dst_addr + off);

        var cur: [4]u32 = undefined;
        for (&cur, 0..) |*w, i| w.* = dst_words[i];

        var next = cur;
        const take = @min(WORDLINE_BYTES, src.len - off);
        @memcpy(std.mem.asBytes(&next)[0..take], src[off..][0..take]);

        if (std.mem.eql(u32, &cur, &next)) continue;

        while (rramc.readynext.read().readynext != .ready) {}
        for (next, 0..) |w, i| dst_words[i] = w;
        if (rramc.bufstatus.writebufempty.read().empty != .empty) {
            rramc.tasks_commitwritebuf.write(.{ .tasks_commitwritebuf = .trigger });
        }
        while (rramc.ready.read().ready != .ready) {}
    }
}

/// Invalidates the instruction cache and serializes execution before reading or executing updated RRAM.
pub fn invalidateCache() void {
    pac.icache_s.tasks_invalidatecache.write(.{ .tasks_invalidatecache = .trigger });
    while (pac.icache_s.status.read().ready == .busy) {}
    asm volatile (
        \\dsb
        \\isb
        ::: .{ .memory = true });
}
