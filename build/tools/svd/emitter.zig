const std = @import("std");
const parser = @import("parser.zig");

pub const Node = union(enum) {
    peripheral: *const parser.Peripheral,
    cluster: *const parser.Cluster,
    register: *const parser.Register,
    field: *const parser.Field,
    value: *const parser.Value,
};

fn Emitter(comptime AdapterData: type) type {
    return struct {
        const Self = @This();

        w: *std.Io.Writer,
        indent: usize = 0,

        fn definePeripheral(e: *Self, peripheral: *const parser.Peripheral) !void {
            // TODO: deep copy inherited with current in case of override/extension
            if (peripheral.inherit != null) return;

            const ad: *const AdapterData = if (peripheral.adapter_data) |raw|
                @ptrCast(@alignCast(raw))
            else
                &.{};

            if (ad.override) |override|
                return override(ad, e.w, Node{ .peripheral = peripheral });

            if (peripheral.description) |desc| e.emitDescription(desc);
            e.print("pub const {s} = extern struct {{\n", .{peripheral.name});
            e.indent += 1;

            for (peripheral.children) |child| switch (child) {
                .cluster => |*c| try e.defineCluster(c),
                .register => |*r| try e.defineRegister(r),
            };

            var offset: u32 = 0;
            for (peripheral.children) |child| switch (child) {
                .cluster => |*c| offset = try e.declareCluster(c, offset),
                .register => |*r| offset = try e.declareRegister(r, offset),
            };

            e.indent -= 1;
            e.line("};");
        }

        fn declarePeripheral(e: *Self, peripheral: *const parser.Peripheral) !void {
            const typ = if (peripheral.inherit) |inherit| inherit else peripheral.name;
            e.print("pub const {s}: *volatile {s} = @ptrFromInt(0x{x:0>8});\n", .{ peripheral.snake_name, typ, peripheral.base });
        }

        fn defineCluster(e: *Self, cluster: *const parser.Cluster) !void {
            const ad: *const AdapterData = if (cluster.adapter_data) |raw|
                @ptrCast(@alignCast(raw))
            else
                &.{};

            if (ad.override) |override|
                return override(ad, e.w, Node{ .cluster = cluster });

            if (cluster.description) |desc| e.emitDescription(desc);

            e.print("pub const {s} = extern struct {{\n", .{cluster.name});
            e.indent += 1;

            for (cluster.children) |child| switch (child) {
                .cluster => |*c| try e.defineCluster(c),
                .register => |*r| try e.defineRegister(r),
            };

            var offset: u32 = 0;
            for (cluster.children) |child| switch (child) {
                .cluster => |*c| offset = try e.declareCluster(c, offset),
                .register => |*r| offset = try e.declareRegister(r, offset),
            };

            const len = if (cluster.length == 0) 1 else cluster.length;
            if (len > 1 and cluster.stride > offset) {
                const pad_size = cluster.stride - offset;
                e.print("    __pad_end: [{d}]u8,\n", .{pad_size});
            }
            e.indent -= 1;
            e.line("};");
        }

        fn declareCluster(e: *Self, cluster: *const parser.Cluster, offset: u32) !u32 {
            if (cluster.offset > offset) {
                const pad_size = cluster.offset - offset;
                e.print("__pad_0x{x}: [{d}]u8,\n", .{ offset, pad_size });
            } else if (cluster.offset < offset) {
                std.debug.panic("collision detected while emitting: {s}", .{cluster.chainname});
            }

            if (cluster.length > 1) {
                e.print("{s}: [{d}]{s}, // @ 0x{x}\n", .{ cluster.snake_name, cluster.length, cluster.chainname, cluster.offset });
            } else {
                e.print("{s}: {s}, // @ 0x{x}\n", .{ cluster.snake_name, cluster.chainname, cluster.offset });
            }

            return cluster.offset + trueSize(.{ .cluster = cluster.* });
        }

        fn defineRegister(e: *Self, register: *const parser.Register) !void {
            const ad: *const AdapterData = if (register.adapter_data) |raw|
                @ptrCast(@alignCast(raw))
            else
                &.{};

            if (ad.override) |override|
                return override(ad, e.w, Node{ .register = register });

            if (register.description) |desc| e.emitDescription(desc);

            e.print("pub const {s} = extern struct {{\n", .{register.name});
            e.indent += 1;

            e.line("raw: u32,");

            if (register.length > 1 and register.stride > 4) {
                const pad_size = register.stride - 4;
                e.print("    __pad_end: [{d}]u8,\n", .{pad_size});
            }

            for (register.fields) |*field| try e.emitField(field);

            if (register.readable) {
                e.line("pub const R = packed struct(u32) {");
                e.indent += 1;

                var current_bit: u32 = 0;
                for (register.fields) |field| {
                    if (!field.readable) continue;

                    if (field.offset > current_bit) {
                        const gap = field.offset - current_bit;
                        e.print("__{d}: u{d},\n", .{ current_bit, gap });
                    }

                    current_bit = field.offset + field.width;

                    if (field.description) |desc| e.emitDescription(desc);
                    if (field.rw_values.len > 0) {
                        e.print("{s}: {s}ValueRW,\n", .{ field.snake_name, field.name });
                    } else if (field.ro_values.len > 0) {
                        e.print("{s}: {s}ValueRO,\n", .{ field.snake_name, field.name });
                    } else {
                        if (field.width == 1) {
                            e.print("{s}: bool,\n", .{field.snake_name});
                        } else {
                            e.print("{s}: u{d},\n", .{ field.snake_name, field.width });
                        }
                    }
                }

                if (current_bit < 32) {
                    e.print("__{d}: u{d},\n", .{ current_bit, 32 - current_bit });
                }

                e.indent -= 1;
                e.line("};");

                e.line("pub inline fn read(self: *volatile @This()) R {");
                e.line("    return @bitCast(self.raw);");
                e.line("}");
            }
            if (register.writable) {
                e.line("pub const W = packed struct(u32) {");
                e.indent += 1;
                var current_bit: u32 = 0;
                for (register.fields) |field| {
                    if (!field.writable) continue;

                    if (field.offset > current_bit) {
                        const gap, const reset = calculatePadding(field.offset, field.reset, current_bit);
                        e.print("__{d}: u{d} = 0x{x},\n", .{ current_bit, gap, reset });
                    }

                    current_bit = field.offset + field.width;

                    if (field.description) |desc| e.emitDescription(desc);
                    if (field.rw_values.len > 0) {
                        e.print("{s}: {s}ValueRW = @enumFromInt(0x{x}),\n", .{ field.snake_name, field.name, field.reset });
                    } else if (field.wo_values.len > 0) {
                        e.print("{s}: {s}ValueWO = @enumFromInt(0x{x}),\n", .{ field.snake_name, field.name, field.reset });
                    } else {
                        if (field.width == 1) {
                            e.print("{s}: bool = {any},\n", .{ field.snake_name, field.reset != 0 });
                        } else {
                            e.print("{s}: u{d} = 0x{x},\n", .{ field.snake_name, field.width, field.reset });
                        }
                    }
                }

                if (current_bit < 32) {
                    const gap, const reset = calculatePadding(32, register.reset, current_bit);
                    e.print("__{d}: u{d} = 0x{x},\n", .{ current_bit, gap, reset });
                }

                e.indent -= 1;
                e.line("};");

                e.line("pub inline fn write(self: *volatile @This(), val: W) void {");
                e.line("    self.raw = @bitCast(val);");
                e.line("}");
            }

            if (register.readable and register.writable) {
                e.line("pub inline fn snapshot(self: *volatile @This()) struct { R, W } {");
                e.line("    const val = self.raw;");
                e.line("    return .{ @bitCast(val), @bitCast(val) };");
                e.line("}");
            }
            e.indent -= 1;
            e.line("};");
        }

        fn declareRegister(e: *Self, register: *const parser.Register, offset: u32) !u32 {
            if (register.offset > offset) {
                const pad_size = register.offset - offset;
                e.print("__pad_0x{x}: [{d}]u8,\n", .{ offset, pad_size });
            } else if (register.offset < offset) {
                std.debug.panic("collision detected while emitting register: {s}", .{register.chainname});
            }

            if (register.length > 1) {
                e.print("{s}: [{d}]{s}, // @ 0x{x}\n", .{ register.snake_name, register.length, register.chainname, register.offset });
            } else {
                e.print("{s}: {s}, // @ 0x{x}\n", .{ register.snake_name, register.chainname, register.offset });
            }

            return register.offset + trueSize(.{ .register = register.* });
        }

        fn emitField(e: *Self, field: *const parser.Field) !void {
            const ad: *const AdapterData = if (field.adapter_data) |raw|
                @ptrCast(@alignCast(raw))
            else
                &.{};

            if (ad.override) |override|
                return override(ad, e.w, Node{ .field = field });

            if (field.rw_values.len > 0) {
                e.print("pub const {s}ValueRW = enum(u{d}) {{\n", .{ field.name, field.width });
                e.indent += 1;

                for (field.rw_values) |*value| {
                    try e.emitValue(value);
                }

                if (field.rw_values.len != @as(u32, 1) << @truncate(field.width)) e.line("_,");
                e.indent -= 1;
                e.line("};");
            }

            if (field.ro_values.len > 0) {
                e.print("pub const {s}ValueRO = enum(u{d}) {{\n", .{ field.name, field.width });
                e.indent += 1;

                for (field.ro_values) |*value| {
                    try e.emitValue(value);
                }

                // e.line("_,");
                if (field.ro_values.len != @as(u32, 1) << @truncate(field.width)) e.line("_,");
                e.indent -= 1;
                e.line("};");
            }

            if (field.wo_values.len > 0) {
                e.print("pub const {s}ValueWO = enum(u{d}) {{\n", .{ field.name, field.width });
                e.indent += 1;

                for (field.wo_values) |*value| {
                    try e.emitValue(value);
                }

                // e.line("_,");
                if (field.wo_values.len != @as(u32, 1) << @truncate(field.width)) e.line("_,");
                e.indent -= 1;
                e.line("};");
            }
        }

        fn emitValue(e: *Self, value: *const parser.Value) !void {
            const ad: *const AdapterData = if (value.adapter_data) |raw|
                @ptrCast(@alignCast(raw))
            else
                &.{};

            if (ad.override) |override|
                return override(ad, e.w, Node{ .value = value });

            if (value.description) |desc| e.emitDescription(desc);
            e.print("{s} = 0x{x},\n", .{ value.name, value.value });
        }

        fn emitInterrupts(e: *Self, interrupts: []const parser.Interrupt) !void {
            var max: usize = 0;
            e.line("pub const Interrupt = enum(u32) {");
            for (interrupts) |interrupt| {
                e.print("    {s} = {d},\n", .{ interrupt.name, interrupt.number });
                max = interrupt.number;
            }

            e.print(
                \\    _,
                \\
                \\    // enables the interrupt by writing to NVIC_ISER
                \\    pub inline fn enable(self: Interrupt) void {{
                \\        const val = @intFromEnum(self);
                \\        const nvic: [*]volatile u32 = @ptrFromInt(0xE000E100);
                \\        nvic[val / 32] = @as(u32, 1) << @intCast(val % 32);
                \\    }}
                \\
                \\    // disables the interrupt by writing to NVIC_ICER
                \\    pub inline fn disable(self: Interrupt) void {{
                \\        const val = @intFromEnum(self);
                \\        const nvic: [*]volatile u32 = @ptrFromInt(0xE000E180);
                \\        nvic[val / 32] = @as(u32, 1) << @intCast(val % 32);
                \\    }}
                \\}};
                \\
                \\pub const ExceptionHandler = *const fn () callconv(.c) noreturn;
                \\pub const InterruptHandler = *const fn () callconv(.c) void;
                \\
                \\fn unhandledException() callconv(.c) noreturn {{
                \\    asm volatile("bkpt #0" ::: .{{ .memory = true }});
                \\    while (true) asm volatile("wfi" ::: .{{ .memory = true }});
                \\}}
                \\
                \\fn unhandledInterrupt() callconv(.c) void {{
                \\    asm volatile("bkpt #0" ::: .{{ .memory = true }});
                \\    while (true) asm volatile("wfi" ::: .{{ .memory = true }});
                \\}}
                \\
                \\pub const VectorTable = extern struct {{
                \\    sp: *const anyopaque,
                \\    reset: ExceptionHandler,
                \\    nmi: ExceptionHandler = unhandledException,
                \\    hardFault: ExceptionHandler = unhandledException,
                \\    memManage: ExceptionHandler = unhandledException,
                \\    busFault: ExceptionHandler = unhandledException,
                \\    usageFault: ExceptionHandler = unhandledException,
                \\    secureFault: ExceptionHandler = unhandledException,
                \\    __e08: u32 = 0,
                \\    __e09: u32 = 0,
                \\    __e10: u32 = 0,
                \\    svCall: ExceptionHandler = unhandledException,
                \\    debugMonitor: ExceptionHandler = unhandledException,
                \\    __e13: u32 = 0,
                \\    pendSV: ExceptionHandler = unhandledException,
                \\    sysTick: ExceptionHandler = unhandledException,
                \\
                \\    irq: [{0d}]InterruptHandler = blk: {{
                \\        var arr: [{0d}]InterruptHandler = undefined;
                \\        for (0..{0d}) |i| arr[i] = &unhandledInterrupt;
                \\        break :blk arr;
                \\    }},
                \\
                \\    pub inline fn setInterrupt(self: *VectorTable, int: Interrupt, handler: InterruptHandler) void {{
                \\        self.irq[@intFromEnum(int)] = handler;
                \\    }}
                \\}};
                \\
            , .{max + 1});
        }

        fn emitDescription(e: *Self, desc: []const u8) void {
            if (desc.len == 0) return;

            var lines = std.mem.splitScalar(u8, desc, '\n');
            while (lines.next()) |l| {
                const clean_line = std.mem.trim(u8, l, "\r \t");
                e.print("/// {s}\n", .{clean_line});
            }
        }

        fn checkOverride(self: Self, raw_ad: ?*anyopaque, node: Node) !bool {
            const ad: *const self.AdapterData = if (raw_ad) |raw| @ptrCast(@alignCast(raw)) else &.{};
            if (ad.override) |override| {
                override(ad, self.w, node);
                return true;
            }

            return false;
        }

        pub fn emitLayoutTests(e: *Self, peripherals: []const parser.Peripheral) !void {
            e.line("const testing = @import(\"std\").testing;");

            for (peripherals) |*p| {
                if (p.inherit != null) continue;

                try e.emitNodeLayoutTest(p.name, p.children);
                try e.emitRecursiveClusterTests(p.children);
            }
        }

        fn emitNodeLayoutTest(e: *Self, parent_name: []const u8, children: []const parser.Child) !void {
            if (children.len == 0) return;

            e.print("test \"{s} Memory Layout\" {{\n", .{parent_name});
            e.indent += 1;

            for (children) |child| {
                const name = switch (child) {
                    .cluster => |c| c.snake_name,
                    .register => |r| r.snake_name,
                };
                const offset = switch (child) {
                    .cluster => |c| c.offset,
                    .register => |r| r.offset,
                };

                var clean_name = name;
                if (std.mem.startsWith(u8, name, "@\"") and std.mem.endsWith(u8, name, "\"")) {
                    clean_name = name[2 .. name.len - 1];
                }

                e.print("try testing.expectEqual(@as(usize, 0x{x}), @offsetOf({s}, \"{s}\"));\n", .{ offset, parent_name, clean_name });

                const len = switch (child) {
                    .cluster => |c| c.length,
                    .register => |r| r.length,
                };
                const stride = switch (child) {
                    .cluster => |c| c.stride,
                    .register => |r| r.stride,
                };

                if (len > 1) {
                    const typ = switch (child) {
                        .cluster => |c| c.chainname,
                        .register => |r| r.chainname,
                    };

                    e.print("try testing.expectEqual(@as(usize, 0x{x}), @sizeOf({s}));\n", .{ stride, typ });

                    e.print("for (0..{d}) |i| {{\n", .{len});
                    e.indent += 1;

                    e.print("const expected = @as(usize, 0x{x}) + (i * 0x{x});\n", .{ offset, stride });

                    e.print("const dummy: *const {s} = @ptrFromInt(0x1000);\n", .{parent_name});

                    e.print("const actual = @intFromPtr(&dummy.{s}[i]) - @intFromPtr(dummy);\n", .{name});

                    e.print("try testing.expectEqual(expected, actual);\n", .{});
                    e.indent -= 1;
                    e.line("}");
                }
            }

            e.indent -= 1;
            e.line("}\n");
        }

        fn emitRecursiveClusterTests(e: *Self, children: []const parser.Child) !void {
            for (children) |child| {
                if (child == .cluster) {
                    try e.emitNodeLayoutTest(child.cluster.chainname, child.cluster.children);
                    try e.emitRecursiveClusterTests(child.cluster.children);
                }
            }
        }
        // helpers
        fn print(self: Self, comptime format: []const u8, args: anytype) void {
            self.w.splatBytesAll("    ", self.indent) catch @panic("couldn't print");
            self.w.print(format, args) catch @panic("couldn't print");
        }

        fn line(self: Self, text: []const u8) void {
            self.print("{s}\n", .{text});
        }
    };
}

pub fn emit(comptime AdapterData: type, w: *std.Io.Writer, peripherals: []const parser.Peripheral, interrupts: []const parser.Interrupt) !void {
    if (!@hasDecl(AdapterData, "none")) @compileError("AdapterData is missing `none` field");
    if (!@hasField(AdapterData, "override")) @compileError("AdapterData is missing `override` field");

    var emitter = Emitter(AdapterData){ .w = w };
    for (peripherals) |*p| try emitter.definePeripheral(p);
    for (peripherals) |*p| try emitter.declarePeripheral(p);

    try emitter.emitInterrupts(interrupts);

    try emitter.emitLayoutTests(peripherals);
}

fn calculatePadding(offset: u32, reset: u32, current_bit: u32) struct { u32, u32 } {
    const gap = offset - current_bit;
    const mask: u32 = if (gap == 32) 0xFFFFFFFF else (@as(u32, 1) << @truncate(gap)) - 1;
    return .{
        gap,
        (reset >> @truncate(current_bit)) & mask,
    };
}

fn trueSize(child: parser.Child) u32 {
    switch (child) {
        .register => |r| {
            const len: u32 = if (r.length == 0) 1 else @truncate(r.length);
            // If it's an array with a stride, its padded size IS the stride
            const single_size = if (len > 1 and r.stride > 4) @as(u32, @truncate(r.stride)) else 4;

            return len * single_size;
        },
        .cluster => |c| {
            if (c.children.len == 0) return 0;

            const last = c.children[c.children.len - 1];
            const offset = switch (last) {
                inline else => |lc| lc.offset,
            };

            var single_size = offset + trueSize(last);

            const len: u32 = @truncate(c.length);
            if (len > 1 and c.stride > single_size) {
                single_size = @truncate(c.stride);
            }

            return len * single_size;
        },
    }
}
