const std = @import("std");
const pac = @import("pac");

// == corne pinout ==
// cols A3/F4 .. 14/B3
// rows 4/D4 .. 7/E6
//
// COL2ROW: col --[sw]->|-- row

// == xiao pinout ==
// cols -> P1 domain
// rows -> P2 domain
pub const cols = [_]u5{ 4, 5, 6, 7, 10, 11 };
pub const rows = [_]u5{ 2, 4, 1, 7 };

const SCAN_PERIOD_TICKS: u32 = 2_000; // 16 MHz / 2000 = 8 kHz (125 us)
const DEBOUNCE_SCANS: u8 = 40; // 40 * 125 us = 5 ms

var debounced: u32 = 0;
var lock_mask: u32 = 0;
var cooldown: [rows.len * cols.len]u8 = @splat(0);

var latest_matrix: std.atomic.Value(u32) = .init(0);
var dirty: std.atomic.Value(bool) = .init(false);

fn waitTicks(ticks: u32) void {
    const timer = pac.timer20_s;
    timer.tasks_capture[1].write(.{ .tasks_capture = .trigger });
    const start = timer.cc[1].read().cc;
    while (true) {
        timer.tasks_capture[1].write(.{ .tasks_capture = .trigger });
        const now = timer.cc[1].read().cc;
        const elapsed = if (now >= start) now - start else now + SCAN_PERIOD_TICKS - start;
        if (elapsed >= ticks) break;
    }
}

/// Configures matrix GPIOs (`P1` cols pull-up, `P2` rows open-drain) and starts `TIMER20` at 8 kHz.
pub fn init() void {
    const p1 = pac.p1_s;
    const p2 = pac.p2_s;

    for (cols) |pin| {
        p1.pin_cnf[pin].write(.{
            .dir = .input,
            .pull = .pullup,
            .input = .connect,
        });
    }

    for (rows) |pin| {
        p2.pin_cnf[pin].write(.{
            .dir = .output,
            .input = .disconnect,
            .drive0 = .s0,
            .drive1 = .d1,
        });
        p2.outset.raw = @as(u32, 1) << pin;
    }

    const timer = pac.timer20_s;
    timer.cc[0].write(.{ .cc = SCAN_PERIOD_TICKS });
    timer.prescaler.write(.{ .prescaler = 0 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

    pac.Interrupt.enable(.timer20);
    timer.intenset.write(.{ .compare0 = .set });
    timer.tasks_start.write(.{ .tasks_start = .trigger });
}

/// Performs one full active-low 4x6 matrix sweep, returning bit `r * cols.len + c` set for pressed keys.
pub fn scan() u32 {
    const p1 = pac.p1_s;
    const p2 = pac.p2_s;
    var state: u32 = 0;

    for (rows, 0..) |row, r| {
        p2.outclr.raw = @as(u32, 1) << row;
        waitTicks(16); // 1 us settle
        const in = p1.in.raw;
        p2.outset.raw = @as(u32, 1) << row;

        const base: u5 = @intCast(r * cols.len);
        for (cols, 0..) |col, c| {
            if ((in & (@as(u32, 1) << col)) == 0) {
                state |= @as(u32, 1) << (base + @as(u5, @intCast(c)));
            }
        }

        if (r + 1 < rows.len) waitTicks(32); // 2 us pull-up recovery before next row
    }
    return state;
}

/// Returns the latest debounced matrix bitmask if `timerIRQ` recorded a change since the last call.
pub fn poll() ?u32 {
    if (!dirty.swap(false, .acq_rel)) return null;
    return latest_matrix.load(.acquire);
}

/// `TIMER20` interrupt handler: scans the matrix, applies 5 ms eager debounce, and flags changes.
pub fn timerIRQ() callconv(pac.interrupt) void {
    pac.timer20_s.events_compare[0].write(.{ .events_compare = .not_generated });

    const raw = scan();

    var locked = lock_mask;
    while (locked != 0) {
        const i: u5 = @intCast(@ctz(locked));
        const bit = @as(u32, 1) << i;
        locked &= locked - 1;
        cooldown[i] -= 1;
        if (cooldown[i] == 0) lock_mask &= ~bit;
    }

    var changed = (raw ^ debounced) & ~lock_mask;
    if (changed != 0) {
        debounced ^= changed;
        lock_mask |= changed;
        while (changed != 0) {
            const i: u5 = @intCast(@ctz(changed));
            changed &= changed - 1;
            cooldown[i] = DEBOUNCE_SCANS;
        }
        latest_matrix.store(debounced, .release);
        dirty.store(true, .release);
    }
}
