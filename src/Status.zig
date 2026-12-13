const std = @import("std");
const c = std.c;
const mem = std.mem;

const Output = @import("Output.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

const Status = @This();

pub const Broadcaster = struct {
    gpa: mem.Allocator,
    clients: std.ArrayList(c.fd_t) = .empty,
    last_snapshot: ?[]u8 = null,

    pub fn init(gpa: mem.Allocator) Broadcaster {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Broadcaster) void {
        for (self.clients.items) |fd| _ = c.close(fd);
        self.clients.deinit(self.gpa);
        if (self.last_snapshot) |s| self.gpa.free(s);
    }

    pub fn addSubscriber(self: *Broadcaster, fd: c.fd_t, initial_line: []const u8) void {
        // Ensure non-blocking so a stalled reader can never block the WM loop.
        const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (flags >= 0) {
            _ = c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }
        if (!sendLine(fd, initial_line)) {
            _ = c.close(fd);
            return;
        }
        self.clients.append(self.gpa, fd) catch {
            _ = c.close(fd);
        };
    }

    pub fn broadcastIfChanged(self: *Broadcaster, wm: *Wm) void {
        if (self.clients.items.len == 0) return;

        const snap = formatSnapshot(wm.gpa, wm) catch return;
        if (self.last_snapshot) |prev| {
            if (mem.eql(u8, prev, snap)) {
                wm.gpa.free(snap);
                return;
            }
            wm.gpa.free(prev);
        }
        self.last_snapshot = snap;

        var i: usize = 0;
        while (i < self.clients.items.len) {
            const fd = self.clients.items[i];
            if (!sendLine(fd, snap)) {
                _ = c.close(fd);
                _ = self.clients.swapRemove(i);
                continue;
            }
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

/// Formats a single-line JSON status snapshot representing the current WM state.
pub fn formatSnapshot(gpa: mem.Allocator, wm: *Wm) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const primary = wm.primarySeat();
    const out: ?*Output = if (primary) |s| (s.focused_output orelse wm.outputs.first()) else wm.outputs.first();
    const focused_win: ?*Window = if (primary) |s| s.focused else null;

    const focused_tags: u32 = if (out) |o| o.tags else wm.fallback_tags;
    const floating_hidden_tags: u32 = if (out) |o| o.floating_hidden_tags else 0;
    const hidden_floating_count: usize = if (out) |o| o.hiddenFloatingCount() else 0;

    var occupied_tags: u32 = 0;
    var pinned_count: usize = 0;
    var capture_sessions: u32 = 0;

    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        if (w.closed) continue;
        capture_sessions +|= w.capture_sessions;
        if (w.tags == Window.TAG_ALL) {
            pinned_count += 1;
            continue;
        }
        if (out == null or w.output == out) {
            occupied_tags |= w.tags;
        }
    }

    const scratchpad_occupied = (occupied_tags & Window.TAG_SCRATCHPAD) != 0;
    const scratchpad_focused = (focused_tags & Window.TAG_SCRATCHPAD) != 0;

    const layout_name: []const u8 = if (out) |o|
        (o.layout_script orelse wm.default_layout_script orelse "builtin")
    else
        (wm.default_layout_script orelse "builtin");

    try buf.appendSlice(gpa, "{\"output\":");
    if (out) |o| {
        if (o.name) |n| try appendJsonString(gpa, &buf, n) else try buf.appendSlice(gpa, "null");
    } else {
        try buf.appendSlice(gpa, "null");
    }

    try buf.print(
        gpa,
        ",\"focused_tags\":{d},\"occupied_tags\":{d},\"floating_hidden_tags\":{d},\"hidden_floating_count\":{d},\"scratchpad_occupied\":{},\"scratchpad_focused\":{},\"pinned_count\":{d},\"capturing\":{},\"capture_sessions\":{d},\"focused_title\":",
        .{
            focused_tags,
            occupied_tags,
            floating_hidden_tags,
            hidden_floating_count,
            scratchpad_occupied,
            scratchpad_focused,
            pinned_count,
            capture_sessions > 0,
            capture_sessions,
        },
    );

    if (focused_win) |fw| {
        if (fw.title) |t| try appendJsonString(gpa, &buf, t) else try buf.appendSlice(gpa, "null");
    } else {
        try buf.appendSlice(gpa, "null");
    }

    try buf.appendSlice(gpa, ",\"focused_app_id\":");
    if (focused_win) |fw| {
        if (fw.app_id) |a| try appendJsonString(gpa, &buf, a) else try buf.appendSlice(gpa, "null");
    } else {
        try buf.appendSlice(gpa, "null");
    }

    try buf.appendSlice(gpa, ",\"layout\":");
    try appendJsonString(gpa, &buf, layout_name);
    try buf.appendSlice(gpa, ",\"mode\":");
    try appendJsonString(gpa, &buf, wm.active_mode);
    try buf.append(gpa, '}');

    return buf.toOwnedSlice(gpa);
}

/// Formats all live windows as a single-line JSON array for `paddy list-windows`.
pub fn formatWindowList(gpa: mem.Allocator, wm: *Wm) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    const primary = wm.primarySeat();
    const focused_win: ?*Window = if (primary) |s| s.focused else null;

    try buf.append(gpa, '[');
    var first = true;
    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        if (w.closed) continue;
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
            ",\"tags\":{d},\"floating\":{},\"fullscreen\":{},\"focused\":{},\"app_id\":",
            .{
                w.tags,
                w.floating,
                w.fullscreen,
                focused_win == w,
            },
        );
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
