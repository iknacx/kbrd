const std = @import("std");
const pac = @import("pac");

pub const cols_count = 8; // mux steps 0..7
pub const rows_count = 3; // 3 muxes on P1.04..P1.06 (AIN0..AIN2)
pub const keys_count = cols_count * rows_count;

const PCLK_HZ: u32 = 16_000_000;

pub const Config = struct {
    /// SAADC acquisition setting: `t_acq = (tacq + 1) * 125 ns` (`1..319`)
    tacq: u9 = 11,
    /// mux switching + RC settle window before sampling, in nanoseconds
    settle_ns: u16 = 4_000,
    /// headroom after `SAADC` scan completes before next mux column, in nanoseconds
    margin_ns: u16 = 2_000,
    /// full-matrix scan rate in Hz
    scan_hz: u32 = 8_000,
};

var pwm_seq: [cols_count * 4]u16 align(4) = undefined;
export var scanbuf: [2][keys_count]i16 align(4) linksection(".dma.saadc") = undefined;

var active_buf: u1 = 0;
var ready_buf: std.atomic.Value(i8) = .init(-1);
pub var dbg_end_ticks: u32 = 0;

/// configures `PWM20`, `SAADC` (12-bit, internal scan timer, double-buffered), `DPPIC20`, and `TIMER20`
pub fn init(comptime cfg: Config) void {
    const settle_ticks = @divCeil(@as(u32, cfg.settle_ns) * 16, 1_000);
    const margin_ticks = @divCeil(@as(u32, cfg.margin_ns) * 16, 1_000);
    const scan_ticks = rows_count * ((@as(u32, cfg.tacq) + 1) * 2 + 8);
    const step_ticks = settle_ticks + scan_ticks + margin_ticks;
    const pwm_start_ticks = step_ticks - settle_ticks;
    const frame_ticks = if (cfg.scan_hz == 0) 0 else PCLK_HZ / cfg.scan_hz;

    if (cfg.tacq < 1 or cfg.tacq > 319) @compileError("tacq must be in 1..319");
    if (step_ticks < 8 or step_ticks > 2047) @compileError("step_ticks out of SAADC SAMPLERATE.CC range (8..2047)");
    if (settle_ticks >= step_ticks) @compileError("settle_ticks must be < step_ticks");
    if (pwm_start_ticks < 8) @compileError("pwm_start_ticks too small for SAADC START latency");
    if (cfg.scan_hz == 0 or frame_ticks <= pwm_start_ticks + cols_count * step_ticks + 160) {
        @compileError("scan_hz too fast for sweep duration + IRQ headroom");
    }

    const hi: u16 = 0;
    const lo: u16 = @intCast(step_ticks);
    for (0..cols_count) |i| {
        for (0..3) |j| pwm_seq[i * 4 + j] = if ((i & (@as(usize, 1) << @intCast(j))) != 0) hi else lo;
        pwm_seq[i * 4 + 3] = 0;
    }

    const p1 = pac.p1_s;
    const pwm = pac.pwm20_s;

    inline for (.{ 7, 10, 11 }, 0..) |pin, idx| {
        p1.pin_cnf[pin].write(.{ .dir = .output, .input = .disconnect });
        pwm.psel.out[idx].write(.{ .port = 1, .pin = pin, .connect = .connected });
    }

    pwm.mode.write(.{ .updown = .up });
    pwm.countertop.write(.{ .countertop = @intCast(step_ticks) });
    pwm.prescaler.write(.{ .prescaler = .div_1 });
    pwm.decoder.write(.{ .mode = .refresh_count, .load = .individual });
    pwm.loop.write(.{ .cnt = .disabled });
    pwm.idleout.write(.{});
    pwm.seq[0].refresh.write(.{ .cnt = .continuous });
    pwm.seq[0].enddelay.write(.{ .cnt = 0 });
    pwm.shorts.write(.{});

    pwm.dma.seq[0].ptr.write(.{ .ptr = @intFromPtr(&pwm_seq) });
    pwm.dma.seq[0].maxcnt.write(.{ .maxcnt = pwm_seq.len * @sizeOf(u16) });
    pwm.enable.write(.{ .enable = .enabled });

    const saadc = pac.saadc_s;
    saadc.resolution.write(.{ .val = .@"12bit" });
    saadc.samplerate.write(.{ .cc = @intCast(step_ticks), .mode = .timers });
    saadc.result.maxcnt.write(.{ .maxcnt = scanbuf[0].len * @sizeOf(i16) });

    for (0..rows_count) |i| {
        p1.pin_cnf[i + 4].write(.{ .dir = .input, .pull = .pulldown, .input = .disconnect });
        saadc.ch[i].pselp.write(.{ .port = 1, .pin = @truncate(i + 4), .connect = .analog_input });
        saadc.ch[i].pseln.write(.{ .connect = .nc });
        saadc.ch[i].config.write(.{
            .mode = .se,
            .tacq = cfg.tacq,
            .tconv = 0,
            .gain = .gain2_8,
            .refsel = .internal,
        });
    }

    active_buf = 0;
    saadc.shorts.write(.{});
    saadc.enable.write(.{ .enable = .enabled });
    saadc.result.ptr.write(.{ .ptr = @intFromPtr(&scanbuf[0]) });

    pac.Interrupt.enable(.saadc);
    saadc.intenset.write(.{ .end = .set });

    const timer = pac.timer20_s;
    timer.cc[0].write(.{ .cc = frame_ticks });
    timer.cc[1].write(.{ .cc = pwm_start_ticks });
    timer.prescaler.write(.{ .prescaler = 0 });
    timer.bitmode.write(.{ .bitmode = .@"32bit" });
    timer.shorts.write(.{ .compare0_clear = .enabled });

    const dppic = pac.dppic20_s;
    // SAADC SAMPLERATE takes its first sample 12 us after SAMPLE, so we start PWM 8 us in for ~4 us settle
    saadc.publish_started.write(.{ .en = .enabled, .chidx = 0 });
    saadc.subscribe_sample.write(.{ .en = .enabled, .chidx = 0 });

    timer.publish_compare[0].write(.{ .en = .enabled, .chidx = 1 });
    saadc.subscribe_start.write(.{ .en = .enabled, .chidx = 1 });

    saadc.publish_end.write(.{ .en = .enabled, .chidx = 2 });
    pwm.subscribe_stop.write(.{ .en = .enabled, .chidx = 2 });
    saadc.subscribe_stop.write(.{ .en = .enabled, .chidx = 2 });

    timer.publish_compare[1].write(.{ .en = .enabled, .chidx = 3 });
    pwm.subscribe_dma.seq[0].start.write(.{ .en = .enabled, .chidx = 3 });

    dppic.chenset.write(.{ .ch0 = .set, .ch1 = .set, .ch2 = .set, .ch3 = .set });
    timer.tasks_start.write(.{ .tasks_start = .trigger });
}

/// returns the most recently completed `[step * rows_count + mux]` sample buffer if ready
pub fn poll() ?[]const i16 {
    const idx = ready_buf.swap(-1, .acq_rel);
    if (idx < 0) return null;
    return &scanbuf[@intCast(idx)];
}

/// DPPIC ch2` stops `PWM20` & `SAADC` timer
/// stage next buffer for next tick
pub fn saadcIRQ() callconv(pac.interrupt) void {
    const timer = pac.timer20_s;
    timer.tasks_capture[2].write(.{ .tasks_capture = .trigger });
    dbg_end_ticks = timer.cc[2].read().cc;

    const saadc = pac.saadc_s;
    saadc.events_end.write(.{ .events_end = .not_generated });

    const done = active_buf;
    active_buf ^= 1;
    saadc.result.ptr.write(.{ .ptr = @intFromPtr(&scanbuf[active_buf]) });

    ready_buf.store(done, .release);
}
