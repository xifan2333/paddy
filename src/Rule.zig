const std = @import("std");
const mem = std.mem;

const Rule = @This();

pub const ActionKind = enum {
    float,
    ssd,
    tags,
    dimensions,
    position,
    fullscreen,
    output,
};

pub const Dimensions = struct {
    width: i32,
    height: i32,
    force: bool = false,
};

pub const Action = union(ActionKind) {
    float: bool,
    ssd: bool,
    tags: u32,
    dimensions: Dimensions,
    position: struct { x: i32, y: i32 },
    fullscreen: bool,
    output: []u8,

    pub fn deinit(self: *Action, gpa: mem.Allocator) void {
        switch (self.*) {
            .output => |s| gpa.free(s),
            else => {},
        }
    }
};

app_id: ?[]u8 = null,
title: ?[]u8 = null,
action: Action,

pub fn deinit(self: *Rule, gpa: mem.Allocator) void {
    if (self.app_id) |s| gpa.free(s);
    if (self.title) |s| gpa.free(s);
    self.action.deinit(gpa);
}

pub fn matches(self: *const Rule, app_id: ?[]const u8, title: ?[]const u8) bool {
    if (self.app_id) |pat| {
        const val = app_id orelse return false;
        if (!globMatch(pat, val)) return false;
    }
    if (self.title) |pat| {
        const val = title orelse return false;
        if (!globMatch(pat, val)) return false;
    }
    return true;
}

/// Glob matching supporting `*` anywhere in the pattern.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and pattern[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (pi < pattern.len and pattern[pi] == text[ti]) {
            pi += 1;
            ti += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }

    while (pi < pattern.len and pattern[pi] == '*') : (pi += 1) {}
    return pi == pattern.len;
}

pub fn formatAction(self: *const Rule, gpa: mem.Allocator, buf: *std.ArrayList(u8)) !void {
    switch (self.action) {
        .float => |v| try buf.appendSlice(gpa, if (v) "float" else "no-float"),
        .ssd => |v| try buf.appendSlice(gpa, if (v) "ssd" else "csd"),
        .tags => |t| try buf.print(gpa, "tags {d}", .{t}),
        .dimensions => |d| {
            try buf.print(gpa, "dimensions {d} {d}", .{ d.width, d.height });
            if (d.force) try buf.appendSlice(gpa, " force");
        },
        .position => |p| try buf.print(gpa, "position {d} {d}", .{ p.x, p.y }),
        .fullscreen => |v| try buf.appendSlice(gpa, if (v) "fullscreen" else "no-fullscreen"),
        .output => |o| try buf.print(gpa, "output {s}", .{o}),
    }
}

test "formatAction includes force only when set" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);

    var rule: Rule = .{ .action = .{ .dimensions = .{ .width = 960, .height = 540 } } };
    try rule.formatAction(std.testing.allocator, &list);
    try std.testing.expectEqualStrings("dimensions 960 540", list.items);

    list.clearRetainingCapacity();
    rule.action = .{ .dimensions = .{ .width = 960, .height = 540, .force = true } };
    try rule.formatAction(std.testing.allocator, &list);
    try std.testing.expectEqualStrings("dimensions 960 540 force", list.items);
}

test "globMatch" {
    try std.testing.expect(globMatch("*", "anything"));
    try std.testing.expect(globMatch("float*", "floating-term"));
    try std.testing.expect(globMatch("*term*", "my-terminal-1"));
    try std.testing.expect(!globMatch("foo*", "barfoo"));
    try std.testing.expect(globMatch("mpv", "mpv"));
    try std.testing.expect(!globMatch("mpv", "mpv2"));
}
