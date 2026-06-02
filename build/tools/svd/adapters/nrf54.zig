const std = @import("std");
const parser = @import("../parser.zig");
const emitter = @import("../emitter.zig");

pub const AdapterData = struct {
    pub const none: AdapterData = .{};

    inject: ?*const fn (*const AdapterData, *std.Io.Writer, emitter.Node) anyerror!void = null,
    override: ?*const fn (*const AdapterData, *std.Io.Writer, emitter.Node) anyerror!void = null,
};

pub fn transform(allocator: std.mem.Allocator, peripherals: []parser.Peripheral) !void {
    for (peripherals) |*peripheral| try transformPeripheral(allocator, peripheral);
}

fn transformPeripheral(allocator: std.mem.Allocator, peripheral: *parser.Peripheral) !void {
    peripheral.name = std.mem.cutPrefix(u8, peripheral.name, "GLOBAL_") orelse peripheral.name;

    if (peripheral.inherit) |*inherit| {
        inherit.* = std.mem.cutPrefix(u8, inherit.*, "GLOBAL_") orelse inherit.*;
    }

    for (peripheral.children) |*child| try switch (child.*) {
        .cluster => |*c| transformCluster(allocator, c),
        .register => |*r| transformRegister(allocator, r),
    };
}

fn transformCluster(allocator: std.mem.Allocator, cluster: *parser.Cluster) !void {
    for (cluster.children) |*child| switch (child.*) {
        .cluster => |*c| try transformCluster(allocator, c),
        .register => |*r| try transformRegister(allocator, r),
    };
}

fn transformRegister(allocator: std.mem.Allocator, register: *parser.Register) !void {
    for (register.fields) |*field| try transformField(allocator, field);
}

fn transformField(allocator: std.mem.Allocator, field: *parser.Field) !void {
    for (field.rw_values) |*value| try transformValue(allocator, value);
    for (field.ro_values) |*value| try transformValue(allocator, value);
    for (field.wo_values) |*value| try transformValue(allocator, value);
}

fn transformValue(allocator: std.mem.Allocator, value: *parser.Value) !void {
    _ = allocator; // autofix
    _ = value; // autofix
    return;
}
