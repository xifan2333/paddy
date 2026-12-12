const std = @import("std");
const c = std.c;
const fmt = std.fmt;
const math = std.math;
const mem = std.mem;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and px < self.x + self.width and
            py >= self.y and py < self.y + self.height;
    }

    pub fn eql(a: Rect, b: Rect) bool {
        return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
    }
};

pub const MainLocation = enum {
    left,
    right,
    top,
    bottom,

    pub fn name(self: MainLocation) []const u8 {
        return switch (self) {
            .left => "left",
            .right => "right",
            .top => "top",
            .bottom => "bottom",
        };
    }
};

pub const Param = struct {
    key: []u8,
    value: []u8,

    pub fn deinit(self: *Param, gpa: mem.Allocator) void {
        gpa.free(self.key);
        gpa.free(self.value);
    }
};

pub const Config = struct {
    main_location: MainLocation = .left,
    main_count: u32 = 1,
    main_ratio: f64 = 0.55,
    stack_ratio: f64 = 0.50,
    view_padding: i32 = 4,
    outer_padding: i32 = 4,
};

/// Master-stack tiling layout with adjustable secondary stack ratio (`stack_ratio`).
/// Writes `count` rectangles into `out[0..count]` in global coordinates.
pub fn arrangeMasterStack(usable: Rect, count: usize, cfg: Config, out: []Rect) void {
    if (count == 0) return;

    const op = @max(0, cfg.outer_padding);
    const vp = @max(0, cfg.view_padding);
    const main_count: usize = @min(@max(1, cfg.main_count), count);
    const secondary_count: usize = count - main_count;

    const total_w: i32 = switch (cfg.main_location) {
        .left, .right => @max(1, usable.width - 2 * op),
        .top, .bottom => @max(1, usable.height - 2 * op),
    };
    const total_h: i32 = switch (cfg.main_location) {
        .left, .right => @max(1, usable.height - 2 * op),
        .top, .bottom => @max(1, usable.width - 2 * op),
    };

    const ratio = math.clamp(cfg.main_ratio, 0.1, 0.9);
    const sratio = math.clamp(cfg.stack_ratio, 0.1, 0.9);

    const main_w: i32 = if (secondary_count > 0)
        @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(total_w)) * ratio))))
    else
        total_w;
    const secondary_w: i32 = @max(0, total_w - main_w);

    // Precompute first secondary window span when secondary_count >= 2.
    const first_sec_h: i32 = if (secondary_count >= 2) blk: {
        const raw: i32 = @intFromFloat(@round(@as(f64, @floatFromInt(total_h)) * sratio));
        const max_first = @max(1, total_h - @as(i32, @intCast(secondary_count - 1)));
        break :blk math.clamp(raw, 1, max_first);
    } else total_h;
    const rest_sec_h: i32 = @max(1, total_h - first_sec_h);

    for (0..count) |i| {
        var x: i32 = 0;
        var y: i32 = 0;
        var w: i32 = 0;
        var h: i32 = 0;

        if (i < main_count) {
            const k: i32 = @intCast(i);
            const c_cnt: i32 = @intCast(main_count);
            const y0 = @divTrunc(total_h * k, c_cnt);
            const y1 = @divTrunc(total_h * (k + 1), c_cnt);
            x = 0;
            y = y0;
            w = main_w;
            h = y1 - y0;
        } else if (secondary_count == 1) {
            x = main_w;
            y = 0;
            w = secondary_w;
            h = total_h;
        } else if (i == main_count) {
            x = main_w;
            y = 0;
            w = secondary_w;
            h = first_sec_h;
        } else {
            const k: i32 = @intCast(i - main_count - 1);
            const c_cnt: i32 = @intCast(secondary_count - 1);
            const y0 = first_sec_h + @divTrunc(rest_sec_h * k, c_cnt);
            const y1 = first_sec_h + @divTrunc(rest_sec_h * (k + 1), c_cnt);
            x = main_w;
            y = y0;
            w = secondary_w;
            h = y1 - y0;
        }

        x += vp;
        y += vp;
        w = @max(1, w - 2 * vp);
        h = @max(1, h - 2 * vp);

        out[i] = switch (cfg.main_location) {
            .left => .{
                .x = usable.x + op + x,
                .y = usable.y + op + y,
                .width = w,
                .height = h,
            },
            .right => .{
                .x = usable.x + op + (total_w - w - x),
                .y = usable.y + op + y,
                .width = w,
                .height = h,
            },
            .top => .{
                .x = usable.x + op + y,
                .y = usable.y + op + x,
                .width = h,
                .height = w,
            },
            .bottom => .{
                .x = usable.x + op + y,
                .y = usable.y + op + (total_w - w - x),
                .width = h,
                .height = w,
            },
        };
    }
}

/// Runs an external layout script (`script_path <count> <usable_w> <usable_h>`)
/// with `PADDY_*` environment variables and a hard wall-clock timeout.
/// Script stdout must contain `count` lines of `x y w h` (relative to `usable`).
pub fn runExternalLayout(
    gpa: mem.Allocator,
    environ: *const std.process.Environ.Map,
    script_path: []const u8,
    usable: Rect,
    count: usize,
    tags: u32,
    output_name: ?[]const u8,
    cfg: Config,
    extra_params: []const Param,
    timeout_ms: i32,
    out: []Rect,
) !void {
    if (count == 0) return;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Prepare argv: [script_path, count, usable.width, usable.height, null]
    const arg0 = try arena.dupeSentinel(u8, script_path, 0);
    const arg1 = try fmt.allocPrintSentinel(arena, "{d}", .{count}, 0);
    const arg2 = try fmt.allocPrintSentinel(arena, "{d}", .{@max(1, usable.width)}, 0);
    const arg3 = try fmt.allocPrintSentinel(arena, "{d}", .{@max(1, usable.height)}, 0);
    var argv = [_:null]?[*:0]const u8{ arg0.ptr, arg1.ptr, arg2.ptr, arg3.ptr };

    // Prepare environment block with PADDY_* layout variables.
    var env_map = try environ.clone(arena);
    try env_map.put("PADDY_MAIN_COUNT", try fmt.allocPrint(arena, "{d}", .{cfg.main_count}));
    try env_map.put("PADDY_MAIN_RATIO", try fmt.allocPrint(arena, "{d}", .{@as(i32, @intFromFloat(@round(cfg.main_ratio * 1000.0)))}));
    try env_map.put("PADDY_STACK_RATIO", try fmt.allocPrint(arena, "{d}", .{@as(i32, @intFromFloat(@round(cfg.stack_ratio * 1000.0)))}));
    try env_map.put("PADDY_MAIN_LOCATION", cfg.main_location.name());
    try env_map.put("PADDY_VIEW_PADDING", try fmt.allocPrint(arena, "{d}", .{cfg.view_padding}));
    try env_map.put("PADDY_OUTER_PADDING", try fmt.allocPrint(arena, "{d}", .{cfg.outer_padding}));
    try env_map.put("PADDY_TAGS", try fmt.allocPrint(arena, "{d}", .{tags}));
    if (output_name) |n| try env_map.put("PADDY_OUTPUT", n);

    for (extra_params) |p| {
        var key_buf = try arena.alloc(u8, "PADDY_".len + p.key.len);
        @memcpy(key_buf[0.."PADDY_".len], "PADDY_");
        for (p.key, 0..) |ch, idx| {
            key_buf["PADDY_".len + idx] = if (ch == '-') '_' else std.ascii.toUpper(ch);
        }
        try env_map.put(key_buf, p.value);
    }

    const envp = try env_map.createPosixBlock(arena, .{});

    var pipe_fds: [2]c.fd_t = undefined;
    if (c.pipe2(&pipe_fds, .{ .CLOEXEC = true, .NONBLOCK = true }) != 0) {
        return error.PipeFailed;
    }
    const read_fd = pipe_fds[0];
    const write_fd = pipe_fds[1];

    const pid = c.fork();
    if (pid < 0) {
        _ = c.close(read_fd);
        _ = c.close(write_fd);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child process: wire stdout to pipe write end and exec.
        _ = c.close(read_fd);
        // Clear NONBLOCK on stdout before dup2.
        const flags = c.fcntl(write_fd, c.F.GETFL, @as(c_int, 0));
        if (flags >= 0) {
            _ = c.fcntl(write_fd, c.F.SETFL, flags & ~@as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }
        _ = c.dup2(write_fd, c.STDOUT_FILENO);
        _ = c.close(write_fd);
        _ = c.execve(arg0.ptr, @ptrCast(&argv), @ptrCast(envp.slice.ptr));
        c._exit(127);
    }

    // Parent process: read stdout with hard timeout.
    _ = c.close(write_fd);
    defer _ = c.close(read_fd);

    var output_buf: std.ArrayList(u8) = .empty;
    defer output_buf.deinit(gpa);

    var remaining_ms: i32 = @max(5, timeout_ms);
    var pfd = [_]c.pollfd{.{ .fd = read_fd, .events = c.POLL.IN, .revents = 0 }};
    var chunk: [1024]u8 = undefined;
    var timed_out = false;

    while (true) {
        var t0: c.timespec = undefined;
        _ = c.clock_gettime(.MONOTONIC, &t0);

        const pr = c.poll(&pfd, 1, remaining_ms);
        if (pr == 0) {
            timed_out = true;
            break;
        }
        if (pr < 0) {
            timed_out = true;
            break;
        }

        const n = c.read(read_fd, &chunk, chunk.len);
        if (n == 0) break;
        if (n > 0) {
            try output_buf.appendSlice(gpa, chunk[0..@intCast(n)]);
            if (output_buf.items.len > 64 * 1024) {
                timed_out = true;
                break;
            }
        }

        var t1: c.timespec = undefined;
        _ = c.clock_gettime(.MONOTONIC, &t1);
        const elapsed_ms: i64 = (t1.sec - t0.sec) * 1000 + @divTrunc(t1.nsec - t0.nsec, 1_000_000);
        remaining_ms -= @intCast(@max(1, elapsed_ms));
        if (remaining_ms <= 0) {
            timed_out = true;
            break;
        }
    }

    if (timed_out) {
        _ = c.kill(pid, c.SIG.KILL);
        var st: c_int = 0;
        _ = c.waitpid(pid, &st, 0);
        return error.LayoutTimeout;
    }

    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
    const ustatus: u32 = @bitCast(status);
    if (!c.W.IFEXITED(ustatus) or c.W.EXITSTATUS(ustatus) != 0) {
        return error.LayoutScriptFailed;
    }

    try parseRectLines(output_buf.items, usable, count, out);
}

pub fn parseRectLines(text: []const u8, usable: Rect, count: usize, out: []Rect) !void {
    var idx: usize = 0;
    var lines = mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (idx >= count) return error.InvalidRectCount;

        var fields = mem.tokenizeAny(u8, trimmed, " \t");
        const xs = fields.next() orelse return error.InvalidRectFormat;
        const ys = fields.next() orelse return error.InvalidRectFormat;
        const ws = fields.next() orelse return error.InvalidRectFormat;
        const hs = fields.next() orelse return error.InvalidRectFormat;
        if (fields.next() != null) return error.InvalidRectFormat;

        const rx = fmt.parseInt(i32, xs, 10) catch return error.InvalidRectFormat;
        const ry = fmt.parseInt(i32, ys, 10) catch return error.InvalidRectFormat;
        const rw = fmt.parseInt(i32, ws, 10) catch return error.InvalidRectFormat;
        const rh = fmt.parseInt(i32, hs, 10) catch return error.InvalidRectFormat;
        if (rw <= 0 or rh <= 0) return error.InvalidRectFormat;

        out[idx] = .{
            .x = usable.x + rx,
            .y = usable.y + ry,
            .width = rw,
            .height = rh,
        };
        idx += 1;
    }

    if (idx != count) return error.InvalidRectCount;
}

test "arrangeMasterStack single window" {
    var rects: [1]Rect = undefined;
    arrangeMasterStack(.{ .x = 0, .y = 0, .width = 1000, .height = 500 }, 1, .{
        .outer_padding = 10,
        .view_padding = 5,
    }, &rects);
    try std.testing.expectEqual(Rect{ .x = 15, .y = 15, .width = 970, .height = 470 }, rects[0]);
}

test "arrangeMasterStack with stack_ratio" {
    var rects: [3]Rect = undefined;
    arrangeMasterStack(.{ .x = 100, .y = 50, .width = 1000, .height = 600 }, 3, .{
        .main_location = .left,
        .main_count = 1,
        .main_ratio = 0.6,
        .stack_ratio = 0.25,
        .outer_padding = 0,
        .view_padding = 0,
    }, &rects);
    try std.testing.expectEqual(Rect{ .x = 100, .y = 50, .width = 600, .height = 600 }, rects[0]);
    try std.testing.expectEqual(Rect{ .x = 700, .y = 50, .width = 400, .height = 150 }, rects[1]);
    try std.testing.expectEqual(Rect{ .x = 700, .y = 200, .width = 400, .height = 450 }, rects[2]);
}

test "parseRectLines" {
    var rects: [2]Rect = undefined;
    try parseRectLines("0 0 600 800\n600 0 400 800\n", .{ .x = 10, .y = 20, .width = 1000, .height = 800 }, 2, &rects);
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .width = 600, .height = 800 }, rects[0]);
    try std.testing.expectEqual(Rect{ .x = 610, .y = 20, .width = 400, .height = 800 }, rects[1]);
    try std.testing.expectError(error.InvalidRectCount, parseRectLines("0 0 600 800\n", .{}, 2, &rects));
}
