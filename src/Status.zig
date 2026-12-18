const std = @import("std");
const c = std.c;
const mem = std.mem;

const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

const Status = @This();

const Subscriber = struct {
    fd: c.fd_t,
    output_filter: ?[]u8 = null,
    last_snapshot: ?[]u8 = null,

    fn deinit(self: *Subscriber, gpa: mem.Allocator) void {
        _ = c.close(self.fd);
        if (self.output_filter) |f| gpa.free(f);
        if (self.last_snapshot) |s| gpa.free(s);
    }
};

pub const Broadcaster = struct {
    gpa: mem.Allocator,
    subscribers: std.ArrayList(Subscriber) = .empty,

    pub fn init(gpa: mem.Allocator) Broadcaster {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Broadcaster) void {
        for (self.subscribers.items) |*sub| sub.deinit(self.gpa);
        self.subscribers.deinit(self.gpa);
    }

    pub fn addSubscriber(self: *Broadcaster, wm: *Wm, fd: c.fd_t, output_filter: ?[]const u8) void {
        // Ensure non-blocking so a stalled reader can never block the WM loop.
        const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (flags >= 0) {
            _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }

        const initial = if (output_filter) |name|
            formatOutputSnapshot(self.gpa, wm, name) catch {
                _ = c.close(fd);
                return;
            }
        else
            formatSnapshot(self.gpa, wm) catch {
                _ = c.close(fd);
                return;
            };

        if (!sendLine(fd, initial)) {
            self.gpa.free(initial);
            _ = c.close(fd);
            return;
        }

        const filter_dup: ?[]u8 = if (output_filter) |name|
            self.gpa.dupe(u8, name) catch {
                self.gpa.free(initial);
                _ = c.close(fd);
                return;
            }
        else
            null;

        self.subscribers.append(self.gpa, .{
            .fd = fd,
            .output_filter = filter_dup,
            .last_snapshot = initial,
        }) catch {
            if (filter_dup) |f| self.gpa.free(f);
            self.gpa.free(initial);
            _ = c.close(fd);
        };
    }

    pub fn broadcastIfChanged(self: *Broadcaster, wm: *Wm) void {
        if (self.subscribers.items.len == 0) return;

        var cached_full: ?[]u8 = null;
        defer if (cached_full) |s| self.gpa.free(s);

        var i: usize = 0;
        while (i < self.subscribers.items.len) {
            const sub = &self.subscribers.items[i];

            const snap: []const u8, const owned: ?[]u8 = if (sub.output_filter) |name| blk: {
                const s = formatOutputSnapshot(self.gpa, wm, name) catch {
                    i += 1;
                    continue;
                };
                break :blk .{ s, s };
            } else blk: {
                if (cached_full == null) {
                    cached_full = formatSnapshot(self.gpa, wm) catch {
                        i += 1;
                        continue;
                    };
                }
                break :blk .{ cached_full.?, null };
            };

            const unchanged = if (sub.last_snapshot) |prev| mem.eql(u8, prev, snap) else false;
            if (unchanged) {
                if (owned) |s| self.gpa.free(s);
                i += 1;
                continue;
            }

            if (!sendLine(sub.fd, snap)) {
                if (owned) |s| self.gpa.free(s);
                var removed = self.subscribers.swapRemove(i);
                removed.deinit(self.gpa);
                continue;
            }

            const new_last = owned orelse (self.gpa.dupe(u8, snap) catch {
                i += 1;
                continue;
            });
            if (sub.last_snapshot) |prev| self.gpa.free(prev);
            sub.last_snapshot = new_last;
            i += 1;
        }
    }
};

fn sendLine(fd: c.fd_t, line: []const u8) bool {
    if (!sendAll(fd, line)) return false;
    return sendAll(fd, "\n");
}

fn sendAll(fd: c.fd_t, data: []const u8) bool {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.send(fd, data.ptr + off, data.len - off, c.MSG.NOSIGNAL);
        if (n <= 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn appendJsonString(gpa: mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            else => {
                if (ch < 0x20) {
                    try buf.print(gpa, "\\u{x:0>4}", .{ch});
                } else {
                    try buf.append(gpa, ch);
                }
            },
        }
    }
    try buf.append(gpa, '"');
}

fn appendRectJson(gpa: mem.Allocator, buf: *std.ArrayList(u8), r: Layout.Rect) !void {
    try buf.print(gpa, "{{\"x\":{d},\"y\":{d},\"width\":{d},\"height\":{d}}}", .{
        r.x, r.y, r.width, r.height,
    });
}

fn appendWindowSummaryJson(gpa: mem.Allocator, buf: *std.ArrayList(u8), win: ?*Window) !void {
    const w = win orelse {
        try buf.appendSlice(gpa, "null");
        return;
    };
    try buf.print(gpa, "{{\"id\":{d},\"identifier\":", .{w.id});
    if (w.identifier) |ident| try appendJsonString(gpa, buf, ident) else try buf.appendSlice(gpa, "null");
    try buf.appendSlice(gpa, ",\"app_id\":");
    if (w.app_id) |a| try appendJsonString(gpa, buf, a) else try buf.appendSlice(gpa, "null");
    try buf.appendSlice(gpa, ",\"title\":");
    if (w.title) |t| try appendJsonString(gpa, buf, t) else try buf.appendSlice(gpa, "null");
    try buf.append(gpa, '}');
}

fn appendOutputFields(
    gpa: mem.Allocator,
    buf: *std.ArrayList(u8),
    wm: *Wm,
    out: *Output,
    focused_output: ?*Output,
    focused_win: ?*Window,
) !void {
    const is_focused = (focused_output == out);
    const hidden_floating_count = out.hiddenFloatingCount();

    const tags = out.tagState();
    const scratchpad_occupied = (tags.occupied & Window.TAG_SCRATCHPAD) != 0;
    const scratchpad_focused = (out.tags & Window.TAG_SCRATCHPAD) != 0;
    const layout_name: []const u8 = out.layout_script orelse wm.default_layout_script orelse "builtin";
    const active_win: ?*Window = if (is_focused)
        (if (focused_win) |fw| (if (fw.output == out) fw else null) else null)
    else
        out.topVisibleWindow();

    try buf.appendSlice(gpa, "\"name\":");
    if (out.name) |n| try appendJsonString(gpa, buf, n) else try buf.appendSlice(gpa, "null");
    try buf.print(gpa, ",\"focused\":{},\"geometry\":", .{is_focused});
    try appendRectJson(gpa, buf, out.bounds());
    try buf.appendSlice(gpa, ",\"usable\":");
    try appendRectJson(gpa, buf, out.usableArea());
    try buf.print(
        gpa,
        ",\"tags\":{d},\"previous_tags\":{d},\"occupied_tags\":{d},\"urgent_tags\":{d},\"floating_hidden_tags\":{d},\"hidden_floating_count\":{d},\"scratchpad_occupied\":{},\"scratchpad_focused\":{},\"pinned_count\":{d},\"layout\":",
        .{
            out.tags,
            out.previous_tags,
            tags.occupied,
            tags.urgent,
            out.floating_hidden_tags,
            hidden_floating_count,
            scratchpad_occupied,
            scratchpad_focused,
            tags.pinned_count,
        },
    );
    try appendJsonString(gpa, buf, layout_name);
    try buf.appendSlice(gpa, ",\"focused_window\":");
    try appendWindowSummaryJson(gpa, buf, active_win);
}

fn totalCaptureSessions(wm: *Wm) u32 {
    var total: u32 = 0;
    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        if (!w.closed) total +|= w.capture_sessions;
    }
    return total;
}

/// Formats a full multi-output JSON status snapshot with `outputs[]` as a first-class array.
pub fn formatSnapshot(gpa: mem.Allocator, wm: *Wm) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const primary = wm.primarySeat();
    const focused_out: ?*Output = if (primary) |s| (s.focused_output orelse wm.outputs.first()) else wm.outputs.first();
    const focused_win: ?*Window = if (primary) |s| s.focused else null;
    const captures = totalCaptureSessions(wm);

    try buf.appendSlice(gpa, "{\"focused_output\":");
    if (focused_out) |fo| {
        if (fo.name) |n| try appendJsonString(gpa, &buf, n) else try buf.appendSlice(gpa, "null");
    } else {
        try buf.appendSlice(gpa, "null");
    }

    try buf.appendSlice(gpa, ",\"mode\":");
    try appendJsonString(gpa, &buf, wm.active_mode);
    try buf.print(gpa, ",\"capturing\":{},\"capture_sessions\":{d},\"outputs\":[", .{
        captures > 0,
        captures,
    });

    var first = true;
    var oit = wm.outputs.iterator(.forward);
    while (oit.next()) |o| {
        if (o.removed) continue;
        if (!first) try buf.append(gpa, ',');
        first = false;
        try buf.append(gpa, '{');
        try appendOutputFields(gpa, &buf, wm, o, focused_out, focused_win);
        try buf.append(gpa, '}');
    }

    try buf.appendSlice(gpa, "]}");
    return buf.toOwnedSlice(gpa);
}

/// Formats a single-output JSON status snapshot scoped to `output_name`.
pub fn formatOutputSnapshot(gpa: mem.Allocator, wm: *Wm, output_name: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const primary = wm.primarySeat();
    const focused_out: ?*Output = if (primary) |s| (s.focused_output orelse wm.outputs.first()) else wm.outputs.first();
    const focused_win: ?*Window = if (primary) |s| s.focused else null;
    const captures = totalCaptureSessions(wm);

    if (wm.findOutputByName(output_name)) |out| {
        if (!out.removed) {
            try buf.appendSlice(gpa, "{\"connected\":true,\"mode\":");
            try appendJsonString(gpa, &buf, wm.active_mode);
            try buf.print(gpa, ",\"capturing\":{},\"capture_sessions\":{d},", .{
                captures > 0,
                captures,
            });
            try appendOutputFields(gpa, &buf, wm, out, focused_out, focused_win);
            try buf.append(gpa, '}');
            return buf.toOwnedSlice(gpa);
        }
    }

    try buf.appendSlice(gpa, "{\"connected\":false,\"name\":");
    try appendJsonString(gpa, &buf, output_name);
    try buf.appendSlice(gpa, ",\"focused\":false,\"mode\":");
    try appendJsonString(gpa, &buf, wm.active_mode);
    try buf.print(gpa, ",\"capturing\":{},\"capture_sessions\":{d}}}", .{
        captures > 0,
        captures,
    });
    return buf.toOwnedSlice(gpa);
}

/// Formats all live windows as a single-line JSON array for `paddy list-windows`.
pub fn formatWindowList(gpa: mem.Allocator, wm: *Wm, output: ?*Output) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const primary = wm.primarySeat();
    const focused_win: ?*Window = if (primary) |s| s.focused else null;

    try buf.append(gpa, '[');
    var first = true;
    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        if (w.closed or (output != null and w.output != output)) continue;
        if (!first) try buf.append(gpa, ',');
        first = false;

        try buf.print(gpa, "{{\"id\":{d},\"identifier\":", .{w.id});
        if (w.identifier) |id_str| {
            try appendJsonString(gpa, &buf, id_str);
        } else {
            try buf.appendSlice(gpa, "null");
        }

        try buf.appendSlice(gpa, ",\"output\":");
        if (w.output) |o| {
            if (o.name) |n| try appendJsonString(gpa, &buf, n) else try buf.appendSlice(gpa, "null");
        } else {
            try buf.appendSlice(gpa, "null");
        }

        try buf.print(
            gpa,
            ",\"tags\":{d},\"visible\":{},\"floating\":{},\"fullscreen\":{},\"focused\":{},\"geometry\":",
            .{
                w.tags,
                w.isVisible(),
                w.floating,
                w.fullscreen,
                focused_win == w,
            },
        );
        try appendRectJson(gpa, &buf, w.globalBox());

        try buf.appendSlice(gpa, ",\"app_id\":");
        if (w.app_id) |a| try appendJsonString(gpa, &buf, a) else try buf.appendSlice(gpa, "null");

        try buf.appendSlice(gpa, ",\"title\":");
        if (w.title) |t| try appendJsonString(gpa, &buf, t) else try buf.appendSlice(gpa, "null");
        try buf.append(gpa, '}');
    }
    try buf.append(gpa, ']');

    return buf.toOwnedSlice(gpa);
}

test "appendJsonString escapes special chars" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try appendJsonString(gpa, &buf, "a\"b\\c\nd");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\"", buf.items);
}
