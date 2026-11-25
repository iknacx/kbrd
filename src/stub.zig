const std = @import("std");
const pac = @import("pac");
const lib = @import("lib");
const bp = @import("boot/protocol.zig");

const Uart21 = lib.uart.Uart(pac.uarte21_s, .serial21);

extern const __stack_start: anyopaque;

extern const __code_end: u32;
extern const __code_limit: u32;

export const vector_table align(4) linksection(".vectors") = blk: {
    var vt = pac.VectorTable{
        .sp = &__stack_start,
        .reset = &_start,
    };

    vt.setInterrupt(.gpiote30_0, &gpioteHandle);
    vt.setInterrupt(.serial21, &Uart21.interrupt);
    break :blk vt;
};

/// prevent AP-LOCK so I can debug without ERASEALL (wasting RRAM endurance)
fn enableDebugPort() void {
    const domain = &pac.tampc_s.protect.domain;
    { // enable invasive debug
        const ctrl = &domain.dbgen.ctrl;
        ctrl.write(.{
            .key = .key,
            .writeprotection = .clear,
        });

        ctrl.write(.{
            .key = .key,
            .value = .high,
        });
    }

    { // enable secure invasive debug
        const ctrl = &domain.spiden.ctrl;
        ctrl.write(.{
            .key = .key,
            .writeprotection = .clear,
        });

        ctrl.write(.{
            .key = .key,
            .value = .high,
        });
    }
}

pub export fn _start() noreturn {
    enableDebugPort();

    lib.startup.initMemory();
    lib.startup.initHFXO();

    main() catch {};
    while (true) asm volatile ("wfe");
}

pub fn main() !void {
    const start = @intFromPtr(&__code_end);
    const limit = @intFromPtr(&__code_limit);
    var mem = lib.Memory.init(start, limit - start);

    const reason = pac.power_s.gpregret[0].read().gpregret;
    const stage = pac.power_s.gpregret[1].read().gpregret;
    const reas = pac.reset_s.resetreas.read();
    pac.power_s.gpregret[0].write(.{});
    pac.power_s.gpregret[1].write(.{});
    pac.reset_s.resetreas.write(.{ .sreq = .detected, .lockup = .detected });

    // 0xFA + sreq: explicit boot panic/fault; 0xB0 + lockup: fatal lockup inside boot.
    const is_boot = stage == 0xB0;
    const boot_fault = is_boot and reason == 0xFA and reas.sreq == .detected;
    const boot_lockup = is_boot and reas.lockup == .detected;
    if (boot_fault or boot_lockup) {
        try recover(&mem);
    }

    // jump straight into boot slot
    if (mem.find(.boot, 0)) |slot| {
        jump(@intFromPtr(slot.data.ptr), &mem);
    }

    try recover(&mem);
}

fn jump(base: u32, mem: *const lib.Memory) noreturn {
    const scb_vtor: *volatile u32 = @ptrFromInt(0xE000ED08);
    scb_vtor.* = base;

    pac.power_s.gpregret[1].write(.{ .gpregret = 0xB0 });

    const stack: *const volatile u32 = @ptrFromInt(base);
    const reset: *const volatile u32 = @ptrFromInt(base + 4);
    const handler: *const fn () callconv(pac.interrupt) noreturn = @ptrFromInt(reset.*);

    const start = @intFromPtr(mem.mem.ptr);
    const limit = start + mem.mem.len;

    asm volatile (
        \\dsb
        \\msr msp, %[stack_val]
        \\isb
        \\bx %[jump_addr]
        :
        : [stack_val] "r" (stack.*),
          [jump_addr] "r" (handler),
          [start] "{r0}" (start),
          [limit] "{r1}" (limit),
        : .{ .memory = true });

    unreachable;
}

var rx_buf: [bp.CHUNK_SIZE + 4]u8 align(4) = undefined;
var cancel_recover: std.atomic.Value(bool) = .init(false);

pub fn recover(mem: *lib.Memory) !void {
    const p0 = pac.p0_s;

    p0.pin_cnf[0].write(.{
        .dir = .input,
        .pull = .pullup,
        .input = .connect,
        .sense = .disabled,
        .drive0 = .s0,
        .drive1 = .h1,
    });

    const gpiote = pac.gpiote30_s;
    gpiote.config[0].write(.{
        .mode = .event,
        .port = 0,
        .psel = 0,
        .polarity = .hi_to_lo,
    });

    // setup interrupt
    pac.Interrupt.enable(.gpiote30_0);
    gpiote.intenset0.write(.{ .in0 = .set });

    var uart = Uart21.init(pac.p1_s, 1, .{
        .tx_pin = 9,
        .rx_pin = 8,
        .rx_buf = &rx_buf,
        .cancel = &cancel_recover,
    });
    uart.bind();

    var base: u32 = 0;
    try uart.startRX(1);
    while (true) {
        const event: enum { none, uart, cancel } = blk: {
            asm volatile ("cpsid i" ::: .{ .memory = true });
            defer asm volatile ("cpsie i\nisb" ::: .{ .memory = true });

            if (try uart.pollSync(&.{ 0xAA, 0x55 })) break :blk .uart;
            if (cancel_recover.swap(false, .acq_rel)) break :blk .cancel;

            asm volatile ("wfi" ::: .{ .memory = true });
            break :blk .none;
        };

        sw: switch (event) {
            .none => {},

            .uart => {
                if (handleKctl(&uart, mem) catch |err| switch (err) {
                    error.Canceled => continue :sw .cancel,
                    else => null,
                }) |b| {
                    base = b;
                    break;
                }

                try uart.startRX(1);
            },

            .cancel => {
                if (mem.find(.boot, 0)) |found| {
                    base = @intFromPtr(found.data.ptr);
                    break;
                }

                if (!uart.rx_active.load(.acquire)) try uart.startRX(1);
            },
        }
    }

    uart.deinit();

    // gpiote: disable interrupts
    gpiote.intenclr0.write(.{ .in0 = .clear });
    pac.Interrupt.disable(.gpiote30_0);

    // gpiote: clear register
    gpiote.config[0].write(.{});
    p0.pin_cnf[0].write(.{});

    // disable all interrupts
    asm volatile ("cpsid i" ::: .{ .memory = true });

    lib.Nvm.invalidateCache();

    jump(base, mem);
}

fn sendStatus(uart: *Uart21, status: bp.Status) void {
    uart.send(std.mem.asBytes(&bp.Header{
        .id = .status,
        .payload = .{ .status = status },
    }));
}

fn gpioteHandle() callconv(pac.interrupt) void {
    const gpiote = pac.gpiote30_s;

    gpiote.events_in[0].write(.{ .events_in = .not_generated });
    cancel_recover.store(true, .release);
}

fn allocSlot(mem: *lib.Memory, uart: *Uart21, spec: bp.SlotSpec) ?lib.Memory.Slot {
    const slot: lib.Memory.Slot.Kind = @fromBackingInt(spec.slot);
    if (slot != .boot) {
        sendStatus(uart, .invalid_state);
        return null;
    }

    return mem.alloc(@fromBackingInt(spec.slot), spec.size) catch |err| {
        sendStatus(uart, switch (err) {
            error.OutOfMemory => .oom,
            else => .invalid_state,
        });
        return null;
    };
}

fn handleKctl(uart: *Uart21, mem: *lib.Memory) !?u32 {
    defer cancel_recover.store(false, .release);

    while (true) {
        const hdr_raw = try uart.recv(@sizeOf(bp.Header));
        const hdr: *const bp.Header = @ptrCast(@alignCast(hdr_raw));

        switch (hdr.id) {
            .probe => {
                const spec = hdr.payload.probe;

                const next = allocSlot(mem, uart, spec) orelse return null;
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

                return null;
            },

            .flash => {
                const spec = hdr.payload.flash;
                var target_slot = allocSlot(mem, uart, spec) orelse return null;
                sendStatus(uart, .ok);

                const nvm: lib.Nvm = .{
                    .min_addr = @intFromPtr(mem.mem.ptr),
                    .max_addr = @intFromPtr(mem.mem.ptr) + mem.mem.len,
                };

                var size: usize = spec.size;
                var offset: usize = 0;
                var retries: u8 = bp.MAX_RETRIES;
                const flashed = while (size != 0) {
                    const raw = try uart.recv(@min(size, bp.CHUNK_SIZE) + 4);
                    const chunk = raw[0 .. raw.len - 4];
                    const crc = std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little);

                    if (crc != std.hash.Crc32.hash(chunk)) {
                        sendStatus(uart, .bad_crc);
                        if (retries == 0) break false;
                        retries -= 1;
                        continue;
                    }

                    nvm.write(@intFromPtr(target_slot.data.ptr) + offset, chunk) catch {
                        sendStatus(uart, .invalid_state);
                        break false;
                    };

                    if (std.hash.Crc32.hash(target_slot.data[offset .. offset + chunk.len]) != crc) {
                        sendStatus(uart, .bad_crc);
                        if (retries == 0) break false;
                        retries -= 1;
                        continue;
                    }

                    offset += chunk.len;
                    size -= chunk.len;
                    retries = bp.MAX_RETRIES;

                    if (size == 0) {
                        target_slot.commitWith(nvm) catch {
                            sendStatus(uart, .invalid_state);
                            break false;
                        };
                    }

                    sendStatus(uart, .ok);
                } else true;

                if (!flashed) return null;
            },

            .cancel => {
                sendStatus(uart, .ok);
                return null;
            },

            .boot => {
                if (mem.find(.boot, 0)) |found| {
                    sendStatus(uart, .ok);
                    return @intFromPtr(found.data.ptr);
                }
                sendStatus(uart, .invalid_state);
            },

            else => {
                sendStatus(uart, .bad_cmd);
                return null;
            },
        }
    }
}

pub fn panic(msg: []const u8, _: ?*@import("std").builtin.StackTrace, _: ?usize) noreturn {
    asm volatile ("bkpt #0"
        :
        : [ptr] "{r0}" (msg.ptr),
          [len] "{r1}" (msg.len),
        : .{ .memory = true });
    while (true) {
        asm volatile ("wfe");
    }
}
