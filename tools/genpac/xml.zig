const std = @import("std");

pub const Iterator = struct {
    current: ?*Element,

    pub fn next(it: *@This()) ?*Element {
        defer if (it.current) |item| {
            it.current = item.next;
        };

        return it.current;
    }
};

pub const MatchIterator = struct {
    current: ?*Element,
    target: []const u8,

    pub fn next(self: *MatchIterator) ?*Element {
        var it = Iterator{ .current = self.current };
        while (it.next()) |node| {
            if (std.mem.eql(u8, node.name, self.target)) {
                self.current = node.next;
                return node;
            }
        }

        return null;
    }
};

pub const DeepMatchIterator = struct {
    root: *Element,
    current: ?*Element,
    target: []const u8,

    pub fn next(self: *DeepMatchIterator) ?*Element {
        var node = self.current orelse return null;

        while (true) {
            if (node.fst) |child| node = child else if (node.next) |sibling| node = sibling else {
                var p = node.parent;
                while (p != null and p != self.root and p.?.next == null) {
                    p = p.?.parent;
                }

                if (p == null or p == self.root) {
                    self.current = null;
                    return null;
                }

                node = p.?.next.?;
            }

            if (std.mem.eql(u8, node.name, self.target)) {
                self.current = node;
                return node;
            }
        }
    }
};

pub const Element = struct {
    name: []const u8,
    attributes: std.array_hash_map.String([]const u8) = .empty,

    // content
    text: ?[]const u8 = null,

    parent: ?*Element = null,

    // children
    fst: ?*Element = null,
    lst: ?*Element = null,

    // siblings
    prev: ?*Element = null,
    next: ?*Element = null,

    fn parseOpenData(allocator: std.mem.Allocator, data: []const u8) !struct { []const u8, std.array_hash_map.String([]const u8) } {
        var attrs: std.array_hash_map.String([]const u8) = .empty;
        errdefer attrs.deinit(allocator);

        const tag, const attrs_raw = std.mem.cutScalar(u8, data, ' ') orelse .{ data, "" };

        var rest = attrs_raw;
        while (rest.len > 0) {
            const attr, rest = std.mem.cutScalar(u8, rest, ' ') orelse .{ rest, "" };
            const name, const value = std.mem.cutScalar(u8, attr, '=') orelse break;

            try attrs.put(allocator, name, value[1 .. value.len - 1]);
        }

        return .{ tag, attrs };
    }

    fn appendChild(self: *Element, child: *Element) void {
        if (self.lst) |lst| {
            lst.next = child;
            child.prev = lst;
        } else {
            self.fst = child;
        }

        self.lst = child;
    }

    pub fn parse(allocator: std.mem.Allocator, buffer: []const u8) !*Element {
        if (buffer.len == 0) return error.EmptyFile;
        var l = Lexer{ .buffer = buffer, .index = 0 };

        const root = try allocator.create(Element);
        errdefer allocator.destroy(root);

        root.* = Element{ .name = "root" };

        var current = root;

        while (try l.next()) |token| switch (token) {
            .open => |data| {
                const node = try allocator.create(Element);
                errdefer allocator.destroy(node);

                const name, const attrs = try parseOpenData(allocator, data);

                node.* = Element{
                    .name = name,
                    .attributes = attrs,
                    .parent = current,
                };

                current = node;
            },

            .text => |text| current.text = text,

            .self_close => |data| {
                const node = try allocator.create(Element);
                errdefer allocator.destroy(node);

                const name, const attrs = try parseOpenData(allocator, data);

                node.* = Element{
                    .name = name,
                    .attributes = attrs,
                    .parent = current,
                };

                current.appendChild(node);
            },

            .close => |name| {
                if (!std.mem.eql(u8, current.name, name)) {
                    std.debug.panic("tags mismatch. (open: \"{s}\", close: \"{s}\")", .{ current.name, name });
                }

                const child = current;
                if (current.parent) |parent| current = parent;

                current.appendChild(child);
            },
        };

        if (!std.mem.eql(u8, root.name, current.name)) {
            std.debug.panic("parsed xml is unfinished, last tag was {s}", .{current.name});
        }

        return root;
    }

    fn print(self: *Element, level: usize) void {
        for (0..level) |_| std.debug.print("  ", .{});
        std.debug.print("{s}", .{self.name});

        if (self.attributes.count() > 0) {
            std.debug.print("(", .{});
            var it = self.attributes.iterator();
            {
                const attr = it.next().?;
                std.debug.print("{s}: {s}", .{ attr.key_ptr.*, attr.value_ptr.* });
            }

            while (it.next()) |attr| {
                std.debug.print(", {s}: {s}", .{ attr.key_ptr.*, attr.value_ptr.* });
            }

            std.debug.print(")", .{});
        }

        if (self.text) |text|
            std.debug.print(": {s}", .{text});

        std.debug.print("\n", .{});

        var it = self.children();
        while (it.next()) |child| {
            @This().print(child, level + 1);
        }
    }

    pub fn children(self: *Element) Iterator {
        return Iterator{ .current = self.fst };
    }

    pub fn find(self: *Element, name: []const u8) ?*Element {
        var it = self.findAll(name);
        return it.next();
    }

    pub fn findText(self: *Element, name: []const u8) ![]const u8 {
        const child = self.find(name) orelse return error.NotFound;
        return child.text orelse return error.EmptyNode;
    }

    pub fn findInt(self: *Element, T: type, name: []const u8) !T {
        const text = try self.findText(name);
        return std.fmt.parseInt(T, text, 0);
    }

    pub fn findAll(self: *Element, name: []const u8) MatchIterator {
        return .{ .current = self.fst, .target = name };
    }

    pub fn findRecursive(self: *Element, name: []const u8) ?*Element {
        if (std.mem.eql(u8, self.name, name)) return self;

        var it = self.findAllRecursive(name);
        return it.next();
    }

    pub fn findAllRecursive(self: *Element, name: []const u8) DeepMatchIterator {
        return .{
            .root = self,
            .current = self,
            .target = name,
        };
    }
};

const Token = union(enum) {
    open: []const u8,
    close: []const u8,
    self_close: []const u8,

    text: []const u8,
};

const Lexer = struct {
    buffer: []const u8,
    index: usize,

    fn next(self: *Lexer) !?Token {
        while (self.index < self.buffer.len) {
            if (std.ascii.isWhitespace(self.buffer[self.index])) {
                self.index += 1;
                continue;
            }

            if (self.buffer[self.index] == '<') {
                self.index += 1;
                const start = self.index;

                const end = std.mem.findScalarPos(u8, self.buffer, start, '>') orelse return error.EndOfFile;
                self.index = end + 1;

                const inner = self.buffer[start..end];
                if (inner.len == 0) @panic("tag name is empty");

                if (inner[0] == '!') {
                    if (!std.mem.endsWith(u8, inner, "--")) {
                        self.index = std.mem.findPos(u8, self.buffer, start, "-->") orelse return error.EndOfFile;
                        self.index += 3;
                    }

                    continue;
                } else if (inner[0] == '?') {
                    continue;
                }

                if (inner[0] == '/') {
                    return .{ .close = inner[1..] };
                } else if (inner[inner.len - 1] == '/') {
                    return .{ .self_close = inner[0 .. inner.len - 1] };
                } else {
                    return .{ .open = inner };
                }
            } else {
                const start = self.index;
                self.index = std.mem.findScalarPos(u8, self.buffer, start, '<') orelse return error.EndOfFile;

                return .{
                    .text = std.mem.trim(u8, self.buffer[start..self.index], " \r\n\t"),
                };
            }
        }

        return null;
    }
};
