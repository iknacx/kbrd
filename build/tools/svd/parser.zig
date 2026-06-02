const std = @import("std");
const Element = @import("../xml.zig").Element;

pub const Child = union(enum) {
    cluster: Cluster,
    register: Register,
};

pub const Interrupt = struct {
    name: []const u8,
    number: u32,
};

pub const Peripheral = struct {
    name: []const u8,
    snake_name: []const u8 = "",
    description: ?[]const u8 = null,

    base: u32,
    reset: u32,
    access: []const u8,

    inherit: ?[]const u8 = null,
    children: []Child = &.{},

    adapter_data: ?*anyopaque = null,

    pub fn parse(allocator: std.mem.Allocator, root: *Element, node: *Element, interrupts: *std.ArrayList(Interrupt)) !Peripheral {
        const name = try node.findText("name");
        const description = node.findText("description") catch null;

        const base = try node.findInt(u32, "baseAddress");
        const reset = node.findInt(u32, "resetValue") catch try root.findInt(u32, "resetValue");
        const access = node.findText("access") catch root.findText("access") catch "read-write";

        var int_it = node.findAll("interrupt");
        outer: while (int_it.next()) |int| {
            const int_name = int.findText("name") catch continue;
            const int_value = int.findInt(u32, "value") catch continue;

            for (interrupts.items) |val| if (val.number == int_value) continue :outer;

            try interrupts.append(allocator, .{
                .name = int_name,
                .number = int_value,
            });
        }

        var arr: std.ArrayList(Child) = .empty;
        errdefer arr.deinit(allocator);

        if (node.find("registers")) |registers| {
            var c_it = registers.findAll("cluster");
            while (c_it.next()) |c_node| {
                try arr.append(allocator, .{
                    .cluster = try Cluster.parse(allocator, c_node, reset, access),
                });
            }

            var r_it = registers.findAll("register");
            while (r_it.next()) |r_node| {
                try arr.append(allocator, .{
                    .register = try Register.parse(allocator, r_node, reset, access),
                });
            }
        }

        const inherit = node.attributes.get("derivedFrom");

        std.mem.sort(Child, arr.items, {}, struct {
            fn lessThan(_: void, a: Child, b: Child) bool {
                const a_offs = switch (a) {
                    inline else => |c| c.offset,
                };

                const b_offs = switch (b) {
                    inline else => |c| c.offset,
                };

                return a_offs < b_offs;
            }
        }.lessThan);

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
};

pub const Cluster = struct {
    name: []const u8,
    snake_name: []const u8 = "",
    chainname: []const u8 = "",
    description: ?[]const u8 = null,

    reset: u32,
    offset: u32,
    access: []const u8,

    length: usize = 1,
    stride: usize = 0,
    children: []Child = &.{},

    adapter_data: ?*anyopaque = null,

    pub fn parse(allocator: std.mem.Allocator, node: *Element, p_reset: u32, p_access: []const u8) !Cluster {
        const name = try node.findText("name");
        const offset = try node.findInt(u32, "addressOffset");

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
                .cluster = try Cluster.parse(allocator, c_node, reset, access),
            });
        }

        var r_it = node.findAll("register");
        while (r_it.next()) |r_node| {
            try arr.append(allocator, .{
                .register = try Register.parse(allocator, r_node, reset, access),
            });
        }

        std.mem.sort(Child, arr.items, {}, struct {
            fn lessThan(_: void, a: Child, b: Child) bool {
                const a_offs = switch (a) {
                    inline else => |c| c.offset,
                };

                const b_offs = switch (b) {
                    inline else => |c| c.offset,
                };

                return a_offs < b_offs;
            }
        }.lessThan);

        return Cluster{
            .name = name,
            .description = description,

            .reset = reset,
            .offset = offset,
            .access = access,

            .length = length,
            .stride = stride,
            .children = try arr.toOwnedSlice(allocator),
        };
    }
};

pub const Register = struct {
    name: []const u8,
    snake_name: []const u8 = "",
    chainname: []const u8 = "",
    description: ?[]const u8 = null,

    reset: u32,
    offset: u32,
    access: []const u8,

    length: usize,
    stride: usize,
    fields: []Field = &.{},

    readable: bool,
    writable: bool,

    adapter_data: ?*anyopaque = null,

    pub fn parse(allocator: std.mem.Allocator, node: *Element, p_reset: u32, p_access: []const u8) !Register {
        const name = try node.findText("name");
        const offset = try node.findInt(u32, "addressOffset");
        const description = node.findText("description") catch null;

        const reset = node.findInt(u32, "resetValue") catch p_reset;
        const access = node.findText("access") catch p_access;

        const length = node.findInt(usize, "dim") catch 1;
        const stride = node.findInt(usize, "dimIncrement") catch 0;

        var readable: bool = false;
        var writable: bool = false;

        var arr: std.ArrayList(Field) = .empty;
        errdefer arr.deinit(allocator);

        var it = node.findAllRecursive("field");
        while (it.next()) |field| {
            const f = try Field.parse(allocator, field, reset, access);
            if (f.readable) readable = true;
            if (f.writable) writable = true;
            try arr.append(allocator, f);
        }

        const fields = try arr.toOwnedSlice(allocator);

        std.mem.sort(Field, fields, {}, struct {
            fn lessThanFn(_: void, a: Field, b: Field) bool {
                return a.offset < b.offset;
            }
        }.lessThanFn);

        return Register{
            .name = name,
            .description = description,

            .reset = reset,
            .offset = offset,
            .access = access,

            .length = length,
            .stride = stride,
            .fields = fields,

            .readable = readable,
            .writable = writable,
        };
    }
};

pub const Field = struct {
    name: []const u8,
    snake_name: []const u8 = "",
    description: ?[]const u8 = null,

    reset: u32,
    width: u32,
    offset: u32,
    access: []const u8,
    modifier: ?[]const u8,

    readable: bool = false,
    writable: bool = false,

    ro_values: []Value = &.{},
    rw_values: []Value = &.{},
    wo_values: []Value = &.{},

    adapter_data: ?*anyopaque = null,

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

        var reset = (p_reset >> @truncate(offset)) & mask;
        const access = node.findText("access") catch p_access;

        const modifier = if (node.findText("modifiedWriteValues")) |mod| blk: {
            inline for (&.{ "onetoclear", "onetoset", "onetotoggle" }) |m| {
                if (std.ascii.eqlIgnoreCase(m, mod)) {
                    reset = 0;
                    break :blk mod;
                }
            }

            inline for (&.{ "zerotoclear", "zerotoset", "zerototoggle" }) |m| {
                if (std.ascii.eqlIgnoreCase(m, mod)) {
                    reset = (@as(u32, 1) << @truncate(width)) - 1;
                    break :blk mod;
                }
            }

            break :blk mod;
        } else |_| null;

        var readable = false;
        var writable = false;

        inline for (&.{ "read-only", "read-write", "read-writeonce" }) |a| {
            if (std.ascii.eqlIgnoreCase(a, access)) {
                readable = true;
                break;
            }
        }

        inline for (&.{ "write-only", "read-write", "writeonce", "read-writeonce" }) |a| {
            if (std.ascii.eqlIgnoreCase(a, access)) {
                writable = true;
                break;
            }
        }

        var ro: std.ArrayList(Value) = .empty;
        errdefer ro.deinit(allocator);
        var rw: std.ArrayList(Value) = .empty;
        errdefer rw.deinit(allocator);
        var wo: std.ArrayList(Value) = .empty;
        errdefer wo.deinit(allocator);

        var it_values = node.findAll("enumeratedValues");
        while (it_values.next()) |values| {
            const arr = blk: {
                const usage = values.findText("usage") catch break :blk &rw;

                if (std.ascii.eqlIgnoreCase(usage, "read")) break :blk &ro;
                if (std.ascii.eqlIgnoreCase(usage, "write")) break :blk &wo;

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

            .readable = readable,
            .writable = writable,

            .ro_values = try ro.toOwnedSlice(allocator),
            .wo_values = try wo.toOwnedSlice(allocator),
            .rw_values = try rw.toOwnedSlice(allocator),
        };
    }
};

pub const Value = struct {
    name: []const u8,
    description: ?[]const u8 = null,
    value: u32,

    adapter_data: ?*anyopaque = null,

    pub fn parse(node: *Element) !Value {
        return Value{
            .name = try node.findText("name"),
            .description = node.findText("description") catch null,
            .value = try node.findInt(u32, "value"),
        };
    }
};

pub fn parse(allocator: std.mem.Allocator, source: []const u8) !struct { []Peripheral, []Interrupt } {
    const root = try Element.parse(allocator, source);
    const device = root.find("device") orelse return error.DeviceNotFound;

    var peripherals: std.ArrayList(Peripheral) = .empty;
    errdefer peripherals.deinit(allocator);

    var interrupts: std.ArrayList(Interrupt) = .empty;
    errdefer interrupts.deinit(allocator);

    var it = device.findAllRecursive("peripheral");
    while (it.next()) |node| {
        const peripheral = try Peripheral.parse(allocator, device, node, &interrupts);
        try peripherals.append(allocator, peripheral);
    }

    std.mem.sort(Peripheral, peripherals.items, {}, struct {
        fn lessThan(_: void, a: Peripheral, b: Peripheral) bool {
            return a.base < b.base;
        }
    }.lessThan);

    std.mem.sort(Interrupt, interrupts.items, {}, struct {
        fn lessThan(_: void, a: Interrupt, b: Interrupt) bool {
            return a.number < b.number;
        }
    }.lessThan);

    return .{
        try peripherals.toOwnedSlice(allocator),
        try interrupts.toOwnedSlice(allocator),
    };
}
