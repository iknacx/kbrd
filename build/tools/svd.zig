const std = @import("std");
const Element = @import("xml.zig").Element;

pub const Target = enum { RP2040, nrf54l15_application, nrf54l15_flpr };

fn writeSanitized(w: *std.Io.Writer, str: []const u8) !void {
    const keywords = enum { @"align", @"test", @"error", @"break", @"resume" };

    const is_digit = std.ascii.isDigit(str[0]);
    const is_keyword = std.meta.stringToEnum(keywords, str) != null;

    if (is_digit or is_keyword) {
        try w.print("@\"{s}\"", .{str});
    } else {
        try w.writeAll(str);
    }
}

fn writeDescription(w: *std.Io.Writer, level: usize, desc: []const u8) !void {
    var lines = std.mem.splitScalar(u8, desc, '\n');
    while (lines.next()) |line| {
        const clean_line = std.mem.trim(u8, line, "\r \t");

        if (level > 0) {
            try w.splatBytesAll("    ", level);
        }

        try w.print("/// {s}\n", .{clean_line});
    }
}

const Child = union(enum) {
    cluster: Cluster,
    register: Register,
};

var interrupts: std.AutoArrayHashMapUnmanaged(u32, []const u8) = .empty;

const Peripheral = struct {
    name: []const u8,
    description: ?[]const u8 = null,

    base: u32,
    reset: u32,
    access: []const u8,

    inherit: ?[]const u8 = null,
    children: []const Child = &.{},

    pub fn parse(allocator: std.mem.Allocator, root: *Element, node: *Element, target: Target) !Peripheral {
        const name = blk: {
            const name = try node.findText("name");
            break :blk std.mem.cutPrefix(u8, name, "GLOBAL_") orelse name;
        };

        const description = node.findText("description") catch null;

        const base = try node.findInt(u32, "baseAddress");

        const reset = node.findInt(u32, "resetValue") catch try root.findInt(u32, "resetValue");
        const access = node.findText("access") catch root.findText("access") catch "read-write";

        var int_it = node.findAll("interrupt");
        while (int_it.next()) |int| {
            const int_name = int.findText("name") catch continue;
            const int_value = int.findInt(u32, "value") catch continue;

            if (interrupts.contains(int_value)) continue;
            try interrupts.put(allocator, int_value, int_name);
        }

        var arr: std.ArrayList(Child) = .empty;
        errdefer arr.deinit(allocator);

        const supports_atomics = blk: {
            if (target != .RP2040) break :blk false;

            const upper = base >> 24;
            break :blk upper == 0x40 or upper == 0x50;
        };

        if (node.find("registers")) |registers| {
            var c_it = registers.findAll("cluster");
            while (c_it.next()) |c_node| {
                try arr.append(allocator, .{
                    .cluster = try Cluster.parse(allocator, c_node, name, reset, access, supports_atomics),
                });
            }

            var r_it = registers.findAll("register");
            while (r_it.next()) |r_node| {
                try arr.append(allocator, .{
                    .register = try Register.parse(allocator, r_node, name, reset, access, supports_atomics),
                });
            }
        }

        const inherit = blk: {
            const inherit = node.attributes.get("derivedFrom") orelse break :blk null;
            break :blk std.mem.cutPrefix(u8, inherit, "GLOBAL_") orelse inherit;
        };

        return Peripheral{
            .name = name,
            .description = description,
            .base = base,
            .reset = reset,
            .access = access,
            .inherit = inherit,
            .children = try arr.toOwnedSlice(allocator),
        };
    }

    pub fn define(self: Peripheral, w: *std.Io.Writer) !void {
        if (self.children.len == 0 and self.inherit != null) return;

        try w.print("const {s} = opaque {{\n", .{self.name});
        for (self.children) |child| switch (child) {
            inline else => |c| try c.define(w, 1),
        };

        for (self.children) |child| switch (child) {
            inline else => |c| try c.declare(w, 1),
        };

        try w.writeAll("};\n\n");
    }

    pub fn declare(self: Peripheral, w: *std.Io.Writer) !void {
        var buf: [256]u8 = undefined;

        const lower = std.ascii.lowerString(&buf, self.name);

        if (self.description) |desc| {
            try writeDescription(w, 0, desc);
        }

        try w.writeAll("pub const ");
        try writeSanitized(w, lower);
        const name = if (self.inherit) |from| from else self.name;
        try w.print(": *volatile {s} = @ptrFromInt(0x{x:0>8});\n", .{ name, self.base });
    }
};

const Cluster = struct {
    name: []const u8,
    chain: []const u8,
    description: ?[]const u8 = null,

    reset: u32,
    offset: u32,
    access: []const u8,

    length: usize = 1,
    stride: usize = 0,
    children: []const Child = &.{},

    pub fn parse(allocator: std.mem.Allocator, node: *Element, p_chain: []const u8, p_reset: u32, p_access: []const u8, supports_atomics: bool) !Cluster {
        var name = try node.findText("name");
        if (std.mem.endsWith(u8, name, "[%s]")) {
            name = name[0 .. name.len - 4];
        }

        const offset = try node.findInt(u32, "addressOffset");

        const chain = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ p_chain, name });
        const description = node.findText("description") catch null;

        const reset = node.findInt(u32, "resetValue") catch p_reset;
        const access = node.findText("access") catch p_access;

        const length = node.findInt(usize, "dim") catch 1;
        const stride = node.findInt(usize, "dimIncrement") catch 0;

        var arr: std.ArrayList(Child) = .empty;
        errdefer arr.deinit(allocator);

        var c_it = node.findAll("cluster");
        while (c_it.next()) |c_node| {
            try arr.append(allocator, .{
                .cluster = try Cluster.parse(allocator, c_node, chain, reset, access, supports_atomics),
            });
        }

        var r_it = node.findAll("register");
        while (r_it.next()) |r_node| {
            try arr.append(allocator, .{
                .register = try Register.parse(allocator, r_node, chain, reset, access, supports_atomics),
            });
        }

        return Cluster{
            .name = name,
            .chain = chain,
            .description = description,

            .reset = reset,
            .offset = offset,
            .access = access,

            .length = length,
            .stride = stride,
            .children = try arr.toOwnedSlice(allocator),
        };
    }

    pub fn define(self: Cluster, w: *std.Io.Writer, level: usize) !void {
        if (self.children.len == 0) return;

        try w.splatBytesAll("    ", level);
        try w.print("const {s} = opaque {{\n", .{self.name});
        for (self.children) |child| switch (child) {
            inline else => |c| try c.define(w, level + 1),
        };

        for (self.children) |child| switch (child) {
            inline else => |c| try c.declare(w, level + 1),
        };
        try w.splatBytesAll("    ", level);
        try w.writeAll("};\n\n");
    }

    fn declare(self: Cluster, w: *std.Io.Writer, level: usize) !void {
        if (self.children.len == 0) return;
        var buf: [256]u8 = undefined;

        const lower = std.ascii.lowerString(&buf, self.name);
        const index = if (self.length > 1) ", index: usize" else "";

        if (self.description) |desc| {
            try writeDescription(w, level, desc);
        }
        try w.splatBytesAll("    ", level);
        try w.writeAll("pub inline fn ");

        try writeSanitized(w, lower);
        try w.print("(self: *volatile @This(){s}) *volatile {s} {{\n", .{ index, self.chain });

        try w.splatBytesAll("    ", level + 1);
        if (self.length > 1) {
            try w.print("if (index >= {d}) @panic(\"OOB\");\n", .{self.length});
            try w.splatBytesAll("    ", level + 1);
            try w.print("return @ptrFromInt(@intFromPtr(self) + 0x{x} + (index * 0x{x}));\n", .{ self.offset, self.stride });
        } else {
            try w.print("return @ptrFromInt(@intFromPtr(self) + 0x{x});\n", .{self.offset});
        }

        try w.splatBytesAll("    ", level);
        try w.writeAll("}\n");
    }
};

const Register = struct {
    name: []const u8,
    chain: []const u8,
    description: ?[]const u8 = null,

    reset: u32,
    offset: u32,
    access: []const u8,

    length: usize = 1,
    stride: usize = 0,
    fields: []const Field = &.{},
    supports_atomics: bool,

    pub fn parse(allocator: std.mem.Allocator, node: *Element, p_chain: []const u8, p_reset: u32, p_access: []const u8, supports_atomics: bool) !Register {
        var name = try node.findText("name");
        if (std.mem.endsWith(u8, name, "[%s]")) {
            name = name[0 .. name.len - 4];
        }
        const offset = try node.findInt(u32, "addressOffset");

        const chain = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ p_chain, name });
        const description = node.findText("description") catch null;

        const reset = node.findInt(u32, "resetValue") catch p_reset;
        const access = node.findText("access") catch p_access;

        const length = node.findInt(usize, "dim") catch 1;
        const stride = node.findInt(usize, "dimIncrement") catch 0;

        var arr: std.ArrayList(Field) = .empty;
        errdefer arr.deinit(allocator);

        var it = node.findAllRecursive("field");
        while (it.next()) |field| {
            try arr.append(allocator, try Field.parse(allocator, field, reset, access));
        }

        const fields = try arr.toOwnedSlice(allocator);

        std.mem.sort(Field, fields, {}, struct {
            fn lessThanFn(_: void, a: Field, b: Field) bool {
                return a.offset < b.offset;
            }
        }.lessThanFn);

        return Register{
            .name = name,
            .chain = chain,
            .description = description,

            .reset = reset,
            .offset = offset,
            .access = access,

            .length = length,
            .stride = stride,
            .fields = fields,
            .supports_atomics = supports_atomics,
        };
    }

    pub fn define(self: Register, w: *std.Io.Writer, level: usize) !void {
        try w.splatBytesAll("    ", level);
        try w.print("const {s} = extern struct {{\n", .{self.name});
        for (self.fields) |field| try field.define(w, level + 1);

        // 1. Scan the fields to see what capabilities this register actually has
        var has_readable = false;
        var has_writable = false;
        for (self.fields) |field| {
            if (field.isReadable()) has_readable = true;
            if (field.isWritable()) has_writable = true;
        }

        // --- READ STRUCT ---
        if (has_readable) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub const R = packed struct(u32) {\n");

            var current_bit: u32 = 0;
            for (self.fields) |field| {
                if (!field.isReadable()) continue;

                if (field.offset > current_bit) {
                    const gap = field.offset - current_bit;
                    try w.splatBytesAll("    ", level + 2);
                    try w.print("__{d}: u{d},\n", .{ current_bit, gap });
                }

                current_bit = field.offset + field.width;
                try field.declareReadable(w, level + 2);
            }

            if (current_bit < 32) {
                try w.splatBytesAll("    ", level + 2);
                try w.print("__{d}: u{d},\n", .{ current_bit, 32 - current_bit });
            }
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("};\n\n");
        }

        // --- WRITE STRUCT ---
        if (has_writable) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub const W = packed struct(u32) {\n");

            var current_bit: u32 = 0;
            for (self.fields) |field| {
                if (!field.isWritable()) continue;

                if (field.offset > current_bit) {
                    const gap = field.offset - current_bit;

                    const mask: u32 = if (gap == 32) 0xFFFFFFFF else (@as(u32, 1) << @truncate(gap)) - 1;
                    const reset = (self.reset >> @truncate(current_bit)) & mask;

                    try w.splatBytesAll("    ", level + 2);
                    try w.print("__{d}: u{d} = 0x{x},\n", .{ current_bit, gap, reset });
                }

                current_bit = field.offset + field.width;
                try field.declareWritable(w, level + 2, false);
            }

            if (current_bit < 32) {
                const gap = 32 - current_bit;
                const mask: u32 = if (gap == 32) 0xFFFFFFFF else (@as(u32, 1) << @truncate(gap)) - 1;
                const reset = (self.reset >> @truncate(current_bit)) & mask;

                try w.splatBytesAll("    ", level + 2);
                try w.print("__{d}: u{d} = 0x{x},\n", .{ current_bit, gap, reset });
            }
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("};\n\n");

            if (self.supports_atomics) {
                try w.splatBytesAll("    ", level + 1);
                try w.writeAll("pub const AW = packed struct(u32) {\n");

                current_bit = 0;
                for (self.fields) |field| {
                    if (!field.isWritable()) continue;

                    if (field.offset > current_bit) {
                        const gap = field.offset - current_bit;

                        try w.splatBytesAll("    ", level + 2);
                        try w.print("__{d}: u{d} = 0,\n", .{ current_bit, gap });
                    }

                    current_bit = field.offset + field.width;
                    try field.declareWritable(w, level + 2, true);
                }

                if (current_bit < 32) {
                    const gap = 32 - current_bit;

                    try w.splatBytesAll("    ", level + 2);
                    try w.print("__{d}: u{d} = 0,\n", .{ current_bit, gap });
                }
                try w.splatBytesAll("    ", level + 1);
                try w.writeAll("};\n\n");
            }
        }

        try w.splatBytesAll("    ", level + 1);
        try w.writeAll("raw: u32,\n\n");

        if (has_readable) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn read(self: *volatile @This()) R {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("return @bitCast(self.raw);\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
        }

        if (has_writable) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn write(self: *volatile @This(), val: W) void {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("self.raw = @bitCast(val);\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
        }

        if (has_readable and has_writable) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn snapshot(self: *volatile @This()) struct { R, W } {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("const val = self.raw;\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("return .{ @bitCast(val), @bitCast(val) };\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
        }

        if (has_writable and self.supports_atomics) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn set(self: *volatile @This(), val: AW) void {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("const ptr: *volatile @This() = @ptrFromInt(@intFromPtr(self) + 0x2000);\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("ptr.raw = @bitCast(val);\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn clr(self: *volatile @This(), val: AW) void {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("const ptr: *volatile @This() = @ptrFromInt(@intFromPtr(self) + 0x3000);\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("ptr.raw = @bitCast(val);\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("pub inline fn xor(self: *volatile @This(), val: AW) void {\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("const ptr: *volatile @This() = @ptrFromInt(@intFromPtr(self) + 0x1000);\n");
            try w.splatBytesAll("    ", level + 2);
            try w.writeAll("ptr.raw = @bitCast(val);\n");
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("}\n");
        }

        try w.splatBytesAll("    ", level);
        try w.writeAll("};\n\n");
    }

    fn declare(self: Register, w: *std.Io.Writer, level: usize) !void {
        if (self.fields.len == 0) return;
        var buf: [256]u8 = undefined;

        const lower = std.ascii.lowerString(&buf, self.name);
        const index = if (self.length > 1) ", index: usize" else "";

        if (self.description) |desc| {
            try writeDescription(w, level, desc);
        }

        try w.splatBytesAll("    ", level);
        try w.writeAll("pub inline fn ");

        try writeSanitized(w, lower);
        try w.print("(self: *volatile @This(){s}) *volatile {s} {{\n", .{ index, self.chain });

        try w.splatBytesAll("    ", level + 1);
        if (self.length > 1) {
            try w.print("if (index >= {d}) @panic(\"OOB\")\n;", .{self.length});
            try w.splatBytesAll("    ", level + 1);
            try w.print("return @ptrFromInt(@intFromPtr(self) + 0x{x} + (index * 0x{x}));\n", .{ self.offset, self.stride });
        } else {
            try w.print("return @ptrFromInt(@intFromPtr(self) + 0x{x});\n", .{self.offset});
        }

        try w.splatBytesAll("    ", level);
        try w.writeAll("}\n");
    }
};

const Field = struct {
    name: []const u8,
    description: ?[]const u8 = null,

    reset: u32,
    width: u32,
    offset: u32,
    access: []const u8,
    modifier: ?[]const u8,

    ro_values: []const Value = &.{},
    rw_values: []const Value = &.{},
    wo_values: []const Value = &.{},

    pub fn parse(allocator: std.mem.Allocator, node: *Element, p_reset: u32, p_access: []const u8) !Field {
        const name = try node.findText("name");

        const description = node.findText("description") catch null;

        const offset, const width = blk: {
            if (node.findInt(u32, "lsb")) |lsb| {
                const msb = try node.findInt(u32, "msb");

                break :blk .{ lsb, msb - lsb + 1 };
            } else |_| if (node.findInt(u32, "bitOffset")) |offset| {
                const width = try node.findInt(u32, "bitWidth");
                break :blk .{ offset, width };
            } else |_| {
                const range = try node.findText("bitRange");
                const raw_msb, const raw_lsb = std.mem.cutScalar(u8, range, ':') orelse return error.NoBitRange;

                const msb = try std.fmt.parseInt(u32, raw_msb[1..raw_msb.len], 0);
                const lsb = try std.fmt.parseInt(u32, raw_lsb[0 .. raw_lsb.len - 1], 0);

                break :blk .{ lsb, msb - lsb + 1 };
            }
        };

        const mask: u32 = if (width == 32) 0xFFFFFFFF else (@as(u32, 1) << @truncate(width)) - 1;
        const reset = (p_reset >> @truncate(offset)) & mask;

        const access = node.findText("access") catch p_access;
        const modifier = node.findText("modifiedWriteValues") catch null;

        var ro: std.ArrayList(Value) = .empty;
        errdefer ro.deinit(allocator);
        var rw: std.ArrayList(Value) = .empty;
        errdefer rw.deinit(allocator);
        var wo: std.ArrayList(Value) = .empty;
        errdefer wo.deinit(allocator);

        var it_values = node.findAll("enumeratedValues");
        while (it_values.next()) |values| {
            const arr = blk: {
                if (values.findText("usage")) |usage| {
                    if (std.ascii.eqlIgnoreCase(usage, "read")) break :blk &ro;
                    if (std.ascii.eqlIgnoreCase(usage, "write")) break :blk &wo;
                } else |_| {
                    if (std.ascii.eqlIgnoreCase(access, "read-only")) break :blk &ro;
                    if (std.ascii.eqlIgnoreCase(access, "write-only") or
                        std.ascii.eqlIgnoreCase(access, "writeOnce")) break :blk &wo;
                }
                break :blk &rw;
            };

            var it_value = values.findAll("enumeratedValue");
            outer: while (it_value.next()) |value_node| {
                const val = try Value.parse(value_node);

                for (arr.items) |item| {
                    if (item.value == val.value) continue :outer;
                    if (std.ascii.eqlIgnoreCase(item.name, val.name)) continue :outer;
                }

                try arr.append(allocator, val);
            }
        }

        return Field{
            .name = name,
            .description = description,

            .reset = reset,
            .width = width,
            .offset = offset,
            .access = access,
            .modifier = modifier,

            .ro_values = try ro.toOwnedSlice(allocator),
            .wo_values = try wo.toOwnedSlice(allocator),
            .rw_values = try rw.toOwnedSlice(allocator),
        };
    }

    fn isReadable(self: Field) bool {
        inline for (&.{ "read-only", "read-write", "read-writeonce" }) |access| {
            if (std.ascii.eqlIgnoreCase(access, self.access)) return true;
        }
        return false;
    }

    fn isWritable(self: Field) bool {
        inline for (&.{ "write-only", "read-write", "writeonce", "read-writeonce" }) |access| {
            if (std.ascii.eqlIgnoreCase(access, self.access)) return true;
        }
        return false;
    }

    fn defineEnum(self: Field, w: *std.Io.Writer, level: usize, suffix: []const u8, list: []const Value) !void {
        var buf: [256]u8 = undefined;

        var count: usize = 0;
        if (self.description) |desc| {
            try writeDescription(w, level, desc);
        }
        try w.splatBytesAll("    ", level);
        try w.print("const {s}Value{s} = enum(u{d}) {{\n", .{ self.name, suffix, self.width });
        for (list) |value| {
            if (value.description) |desc| {
                try writeDescription(w, level + 1, desc);
            }
            const lower = std.ascii.lowerString(&buf, value.name);
            try w.splatBytesAll("    ", level + 1);
            try writeSanitized(w, lower);
            try w.print(" = 0x{x},\n", .{value.value});
            count += 1;
        }

        const max_values: usize = if (self.width >= 32) std.math.maxInt(usize) else (@as(usize, 1) << @truncate(self.width));
        if (count < max_values) {
            try w.splatBytesAll("    ", level + 1);
            try w.writeAll("_,\n");
        }
        try w.splatBytesAll("    ", level);
        try w.writeAll("};\n\n");
    }

    pub fn define(self: Field, w: *std.Io.Writer, level: usize) !void {
        const enum_count = @as(u8, if (self.ro_values.len > 0) 1 else 0) +
            @as(u8, if (self.wo_values.len > 0) 1 else 0) +
            @as(u8, if (self.rw_values.len > 0) 1 else 0);

        const use_suffix = enum_count > 1;

        if (self.ro_values.len > 0) {
            const suffix = if (use_suffix) "RO" else "";
            try self.defineEnum(w, level, suffix, self.ro_values);
        }

        if (self.wo_values.len > 0) {
            const suffix = if (use_suffix) "WO" else "";
            try self.defineEnum(w, level, suffix, self.wo_values);
        }

        if (self.rw_values.len > 0) {
            const suffix = if (use_suffix) "RW" else "";
            try self.defineEnum(w, level, suffix, self.rw_values);
        }
    }

    fn declareReadable(self: Field, w: *std.Io.Writer, level: usize) !void {
        var buf: [256]u8 = undefined;
        const lower_name = std.ascii.lowerString(&buf, self.name);

        const enum_count = @as(u8, if (self.ro_values.len > 0) 1 else 0) +
            @as(u8, if (self.wo_values.len > 0) 1 else 0) +
            @as(u8, if (self.rw_values.len > 0) 1 else 0);
        const use_suffix = enum_count > 1;

        const suffix = blk: {
            if (self.ro_values.len > 0) {
                break :blk if (use_suffix) "RO" else "";
            } else if (self.rw_values.len > 0) {
                break :blk if (use_suffix) "RW" else "";
            } else break :blk null;
        };

        if (self.description) |desc| {
            try writeDescription(w, level, desc);
        }
        try w.splatBytesAll("    ", level);
        try writeSanitized(w, lower_name);
        if (suffix) |s| {
            try w.print(": {s}Value{s},\n", .{ self.name, s });
        } else {
            if (self.width == 1) {
                try w.writeAll(": bool,\n");
            } else {
                try w.print(": u{d},\n", .{self.width});
            }
        }
    }

    fn declareWritable(self: Field, w: *std.Io.Writer, level: usize, force_zero: bool) !void {
        var buf: [256]u8 = undefined;
        const lower_name = std.ascii.lowerString(&buf, self.name);

        const enum_count = @as(u8, if (self.ro_values.len > 0) 1 else 0) +
            @as(u8, if (self.wo_values.len > 0) 1 else 0) +
            @as(u8, if (self.rw_values.len > 0) 1 else 0);
        const use_suffix = enum_count > 1;

        const suffix = blk: {
            if (self.wo_values.len > 0) {
                break :blk if (use_suffix) "WO" else "";
            } else if (self.rw_values.len > 0) {
                break :blk if (use_suffix) "RW" else "";
            } else break :blk null;
        };

        var safe_reset = self.reset;
        if (force_zero)
            safe_reset = 0
        else if (self.modifier) |mod| {
            if (std.ascii.eqlIgnoreCase(mod, "oneToClear") or
                std.ascii.eqlIgnoreCase(mod, "oneToSet") or
                std.ascii.eqlIgnoreCase(mod, "oneToToggle"))
            {
                safe_reset = 0;
            } else if (std.ascii.eqlIgnoreCase(mod, "zeroToClear") or
                std.ascii.eqlIgnoreCase(mod, "zeroToSet") or
                std.ascii.eqlIgnoreCase(mod, "zeroToToggle"))
            {
                safe_reset = (@as(u32, 1) << @truncate(self.width)) - 1;
            }
        }

        if (self.description) |desc| {
            try writeDescription(w, level, desc);
        }
        try w.splatBytesAll("    ", level);
        try writeSanitized(w, lower_name);

        if (suffix) |s| {
            try w.print(": {s}Value{s} = @enumFromInt(0x{x}),\n", .{ self.name, s, safe_reset });
        } else {
            if (self.width == 1) {
                try w.print(": bool = {any},\n", .{safe_reset != 0});
            } else {
                try w.print(": u{d} = 0x{x},\n", .{ self.width, safe_reset });
            }
        }
    }
};

const Value = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    value: u32,

    pub fn parse(node: *Element) !Value {
        return Value{
            .name = try node.findText("name"),
            .description = node.findText("description") catch null,
            .value = try node.findInt(u32, "value"),
        };
    }
};

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.skip();

    const in = args.next() orelse return error.NoInput;
    const out = args.next() orelse return error.NoOutput;

    const svd = try std.Io.Dir.cwd().openFile(init.io, in, .{ .mode = .read_only });
    defer svd.close(init.io);

    const size = try svd.length(init.io);
    var mmap = try svd.createMemoryMap(init.io, .{ .len = size, .protection = .{ .read = true } });
    defer mmap.destroy(init.io);

    if (mmap.memory.len < size) @panic("size mismatch");

    const allocator = init.arena.allocator();
    defer _ = init.arena.reset(.free_all);

    const root = try Element.parse(allocator, mmap.memory);
    const device = root.find("device") orelse return error.DeviceNotFound;

    const target = blk: {
        const name = try device.findText("name");
        break :blk std.meta.stringToEnum(Target, name) orelse return error.UnknownTarget;
    };

    const file = try std.Io.Dir.cwd().createFile(init.io, out, .{});
    defer file.close(init.io);

    var w_buf: [4096]u8 = undefined;
    var out_w = file.writerStreaming(init.io, &w_buf);
    const writer = &out_w.interface;

    var peripherals: std.ArrayList(Peripheral) = .empty;
    defer peripherals.deinit(allocator);

    var it = device.findAllRecursive("peripheral");
    while (it.next()) |node| {
        const peripheral = try Peripheral.parse(allocator, device, node, target);
        try peripheral.define(writer);

        try peripherals.append(allocator, peripheral);
    }

    interrupts.sort(struct {
        keys: []u32,
        pub fn lessThan(ctx: @This(), a_idx: usize, b_idx: usize) bool {
            return ctx.keys[a_idx] < ctx.keys[b_idx];
        }
    }{ .keys = interrupts.keys() });

    var buf: [256]u8 = undefined;
    var int_it = interrupts.iterator();

    var max: usize = 0;
    try writer.writeAll("pub const Interrupt = enum(u32) {\n");
    while (int_it.next()) |int| {
        const lower = std.ascii.lowerString(&buf, int.value_ptr.*);
        try writer.print("    {s} = {d},\n", .{ lower, int.key_ptr.* });
        max = int.key_ptr.*;
    }

    try writer.print(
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
        \\    hard_fault: ExceptionHandler = unhandledException,
        \\    mem_manage: ExceptionHandler = unhandledException,
        \\    bus_fault: ExceptionHandler = unhandledException,
        \\    usage_fault: ExceptionHandler = unhandledException,
        \\    secure_fault: ExceptionHandler = unhandledException,
        \\    __e08: u32 = 0,
        \\    __e09: u32 = 0,
        \\    __e10: u32 = 0,
        \\    sv_call: ExceptionHandler = unhandledException,
        \\    debug_monitor: ExceptionHandler = unhandledException,
        \\    __e13: u32 = 0,
        \\    pend_sv: ExceptionHandler = unhandledException,
        \\    sys_tick: ExceptionHandler = unhandledException,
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

    for (peripherals.items) |peripheral| {
        try peripheral.declare(writer);
    }

    try writer.flush();
}
