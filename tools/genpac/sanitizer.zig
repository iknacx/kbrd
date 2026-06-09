const std = @import("std");
const parser = @import("parser.zig");

const reserved: std.StaticStringMap(void) = .initComptime(.{
    .{"fn"},  .{"var"},   .{"await"}, .{"resume"},  .{"orelse"},   .{"continue"},
    .{"if"},  .{"else"},  .{"while"}, .{"extern"},  .{"opaque"},   .{"noinline"},
    .{"or"},  .{"enum"},  .{"break"}, .{"switch"},  .{"inline"},   .{"volatile"},
    .{"and"}, .{"test"},  .{"align"}, .{"export"},  .{"noalias"},  .{"nosuspend"},
    .{"asm"}, .{"async"}, .{"defer"}, .{"return"},  .{"suspend"},  .{"unreachable"},
    .{"pub"}, .{"union"}, .{"catch"}, .{"struct"},  .{"errdefer"}, .{"threadlocal"},
    .{"try"}, .{"const"}, .{"error"}, .{"bitpack"}, .{"comptime"}, .{"usingnamespace"},
    .{"for"},
});

pub fn sanitize(allocator: std.mem.Allocator, peripherals: []parser.Peripheral, interrupts: []parser.Interrupt) !void {
    for (peripherals) |*p| try sanitizePeripheral(allocator, p);
    for (interrupts) |*i| try sanitizeInterrupt(allocator, i);
}

fn sanitizePeripheral(allocator: std.mem.Allocator, peripheral: *parser.Peripheral) !void {
    const raw_name = std.mem.cutPrefix(u8, peripheral.name, "GLOBAL_") orelse peripheral.name;
    peripheral.name = try normalize(allocator, raw_name, false);
    peripheral.snake_name = try normalize(allocator, peripheral.name, true);

    if (peripheral.inherit) |*inherit| {
        inherit.* = std.mem.cutPrefix(u8, inherit.*, "GLOBAL_") orelse inherit.*;
    }

    for (peripheral.children) |*child| switch (child.*) {
        .cluster => |*c| try sanitizeCluster(allocator, c, peripheral.name),
        .register => |*r| try sanitizeRegister(allocator, r, peripheral.name),
    };
}

fn sanitizeCluster(allocator: std.mem.Allocator, cluster: *parser.Cluster, chain: []const u8) !void {
    cluster.name = try normalize(allocator, cluster.name, false);
    cluster.snake_name = try normalize(allocator, cluster.name, true);

    cluster.chainname = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ chain, cluster.name });

    for (cluster.children) |*child| switch (child.*) {
        .cluster => |*c| try sanitizeCluster(allocator, c, cluster.chainname),
        .register => |*r| try sanitizeRegister(allocator, r, cluster.chainname),
    };

    if (cluster.length > 1 or cluster.children.len == 0) return;

    const shift = switch (cluster.children[0]) {
        inline else => |*v| v.offset,
    };

    if (shift > 0) {
        cluster.offset += shift;
        for (cluster.children) |*child| switch (child.*) {
            inline else => |*c| c.offset -= shift,
        };
    }
}

fn sanitizeRegister(allocator: std.mem.Allocator, register: *parser.Register, chain: []const u8) !void {
    register.name = try normalize(allocator, register.name, false);
    register.snake_name = try normalize(allocator, register.name, true);

    register.chainname = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ chain, register.name });

    for (register.fields) |*field| try sanitizeField(allocator, field);
}

fn sanitizeField(allocator: std.mem.Allocator, field: *parser.Field) !void {
    field.name = try normalize(allocator, field.name, false);
    field.snake_name = try normalize(allocator, field.name, true);

    for (field.rw_values) |*value| try sanitizeValue(allocator, value);
    for (field.ro_values) |*value| try sanitizeValue(allocator, value);
    for (field.wo_values) |*value| try sanitizeValue(allocator, value);
}

fn sanitizeValue(allocator: std.mem.Allocator, value: *parser.Value) !void {
    value.name = try normalize(allocator, value.name, true);
}

fn sanitizeInterrupt(allocator: std.mem.Allocator, interrupt: *parser.Interrupt) !void {
    interrupt.name = try normalize(allocator, interrupt.name, true);
}

fn normalize(allocator: std.mem.Allocator, raw: []const u8, lower: bool) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    const stripped = std.mem.cutSuffix(u8, raw, "[%s]") orelse raw;

    for (stripped, 0..) |curr, idx| {
        if (idx > 0) {
            const prev = raw[idx - 1];

            if (prev != '_' and std.ascii.isLower(prev) and std.ascii.isUpper(curr)) {
                try result.append(allocator, '_');
            }
        }

        try result.append(allocator, if (lower) std.ascii.toLower(curr) else curr);
    }

    if (result.items.len == 0) return error.EmptyName;
    const final_str = result.items;

    const is_reserved = reserved.has(final_str);
    const starts_with_digit = std.ascii.isDigit(final_str[0]);

    if (is_reserved or starts_with_digit) {
        const escaped = try std.fmt.allocPrint(allocator, "@\"{s}\"", .{final_str});
        return escaped;
    }

    return result.toOwnedSlice(allocator);
}
