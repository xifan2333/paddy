const std = @import("std");
const c = std.c;
const mem = std.mem;

const Ipc = @This();

pub const max_request_bytes = 64 * 1024;

fd: c.fd_t,
path: [:0]u8,
gpa: mem.Allocator,

pub fn socketPath(gpa: mem.Allocator, environ: *const std.process.Environ.Map) ![:0]u8 {
    const runtime_dir = environ.get("XDG_RUNTIME_DIR") orelse "/tmp";
    const display = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";

    // Sanitize display name so it never contains path separators.
    var safe_buf: [64]u8 = undefined;
    const len = @min(display.len, safe_buf.len);
    for (display[0..len], 0..) |ch, i| {
        safe_buf[i] = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') ch else '_';
    }
    return std.fmt.allocPrintSentinel(gpa, "{s}/paddy-{s}.sock", .{ runtime_dir, safe_buf[0..len] }, 0);
}

fn makeSockaddrUn(path: [:0]const u8) !c.sockaddr.un {
    var addr: c.sockaddr.un = std.mem.zeroes(c.sockaddr.un);
    addr.family = c.AF.UNIX;
    if (path.len >= addr.path.len) return error.SocketPathTooLong;
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    return addr;
}

pub fn createServer(gpa: mem.Allocator, environ: *const std.process.Environ.Map) !Ipc {
    const path = try socketPath(gpa, environ);
    errdefer gpa.free(path);

    // Remove any stale socket file at this path.
    _ = c.unlink(path.ptr);

    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.NONBLOCK | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    const addr = try makeSockaddrUn(path);
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) {
        return error.BindFailed;
    }
    if (c.listen(fd, 32) < 0) {
        return error.ListenFailed;
    }

    return .{
        .fd = fd,
        .path = path,
        .gpa = gpa,
    };
}

pub fn deinit(self: *Ipc) void {
    _ = c.close(self.fd);
    _ = c.unlink(self.path.ptr);
    self.gpa.free(self.path);
}

pub fn acceptClient(self: *const Ipc) ?c.fd_t {
    const client_fd = c.accept4(self.fd, null, null, c.SOCK.CLOEXEC);
    if (client_fd < 0) return null;
    return client_fd;
}

/// Reads a single newline-terminated request from `client_fd` with a short timeout.
pub fn readRequest(gpa: mem.Allocator, client_fd: c.fd_t) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    var pfd = [_]c.pollfd{.{ .fd = client_fd, .events = c.POLL.IN, .revents = 0 }};
    var chunk: [1024]u8 = undefined;

    while (buf.items.len < max_request_bytes) {
        const pr = c.poll(&pfd, 1, 50);
        if (pr <= 0) break;
        const n = c.read(client_fd, &chunk, chunk.len);
        if (n <= 0) break;
        const slice = chunk[0..@intCast(n)];
        if (mem.indexOfScalar(u8, slice, '\n')) |nl| {
            try buf.appendSlice(gpa, slice[0..nl]);
            break;
        }
        try buf.appendSlice(gpa, slice);
    }

    return buf.toOwnedSlice(gpa);
}

/// Parses an IPC payload into argument tokens.
/// If NUL bytes are present (from `paddy` CLI), splits on NUL so spaces in args are preserved.
/// Otherwise (e.g. raw `nc -U`), splits on ASCII whitespace.
pub fn parseTokens(gpa: mem.Allocator, raw: []const u8) ![][]const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    errdefer tokens.deinit(gpa);

    const trimmed = mem.trimEnd(u8, raw, "\r\n");
    if (trimmed.len == 0) return tokens.toOwnedSlice(gpa);

    if (mem.indexOfScalar(u8, trimmed, 0) != null) {
        var it = mem.splitScalar(u8, trimmed, 0);
        while (it.next()) |tok| {
            if (tok.len > 0) try tokens.append(gpa, tok);
        }
    } else {
        var it = mem.tokenizeAny(u8, trimmed, " \t");
        while (it.next()) |tok| {
            try tokens.append(gpa, tok);
        }
    }

    return tokens.toOwnedSlice(gpa);
}

pub fn writeResponse(client_fd: c.fd_t, ok: bool, msg: ?[]const u8) void {
    const prefix: []const u8 = if (ok) "ok" else "err";
    writeAll(client_fd, prefix);
    if (msg) |m| {
        if (m.len > 0) {
            writeAll(client_fd, " ");
            writeAll(client_fd, m);
        }
    }
    writeAll(client_fd, "\n");
}

fn writeAll(fd: c.fd_t, data: []const u8) void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

pub const StreamRequest = struct {
    output_filter: ?[]const u8 = null,
};

/// Parses streaming subscription commands (`subscribe` or `status --stream`),
/// supporting optional `-o` / `--output <name>` either before or after the command.
pub fn parseStreamRequest(args: []const []const u8) ?StreamRequest {
    var i: usize = 0;
    var output_filter: ?[]const u8 = null;

    if (args.len >= 2 and (mem.eql(u8, args[0], "--output") or mem.eql(u8, args[0], "-o"))) {
        output_filter = args[1];
        i = 2;
    }
    if (i >= args.len) return null;

    if (mem.eql(u8, args[i], "subscribe")) {
        i += 1;
        while (i < args.len) {
            if ((mem.eql(u8, args[i], "--output") or mem.eql(u8, args[i], "-o")) and i + 1 < args.len) {
                output_filter = args[i + 1];
                i += 2;
            } else {
                return null;
            }
        }
        return .{ .output_filter = output_filter };
    }

    if (mem.eql(u8, args[i], "status")) {
        i += 1;
        var has_stream = false;
        while (i < args.len) {
            if (mem.eql(u8, args[i], "--stream")) {
                has_stream = true;
                i += 1;
            } else if ((mem.eql(u8, args[i], "--output") or mem.eql(u8, args[i], "-o")) and i + 1 < args.len) {
                output_filter = args[i + 1];
                i += 2;
            } else {
                return null;
            }
        }
        if (has_stream) return .{ .output_filter = output_filter };
    }

    return null;
}

/// CLI client mode: sends `args` to the running paddy daemon and writes response to stdout/stderr.
pub fn runClient(
    gpa: mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    args: []const []const u8,
) !u8 {
    const path = try socketPath(gpa, environ);
    defer gpa.free(path);

    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) return error.SocketFailed;
    defer _ = c.close(fd);

    const addr = try makeSockaddrUn(path);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.un)) < 0) {
        try writeFile(io, .stderr, "paddy: cannot connect to daemon socket\n");
        return 1;
    }

    // Encode args separated by NUL, ending with newline.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    for (args, 0..) |arg, i| {
        if (i > 0) try payload.append(gpa, 0);
        try payload.appendSlice(gpa, arg);
    }
    // Append trailing NUL when single-arg so empty-safe NUL protocol is unambiguous.
    if (args.len == 1) try payload.append(gpa, 0);
    try payload.append(gpa, '\n');

    writeAll(fd, payload.items);

    const is_stream = (parseStreamRequest(args) != null);

    if (is_stream) {
        var buf: [2048]u8 = undefined;
        while (true) {
            const n = c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            try writeFile(io, .stdout, buf[0..@intCast(n)]);
        }
        return 0;
    }

    var resp: std.ArrayList(u8) = .empty;
    defer resp.deinit(gpa);
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) break;
        try resp.appendSlice(gpa, buf[0..@intCast(n)]);
    }

    const line = mem.trimEnd(u8, resp.items, "\r\n");
    if (mem.eql(u8, line, "ok")) {
        return 0;
    } else if (mem.startsWith(u8, line, "ok ")) {
        try writeFile(io, .stdout, line[3..]);
        try writeFile(io, .stdout, "\n");
        return 0;
    } else if (mem.startsWith(u8, line, "err ")) {
        try writeFile(io, .stderr, "error: ");
        try writeFile(io, .stderr, line[4..]);
        try writeFile(io, .stderr, "\n");
        return 1;
    } else {
        try writeFile(io, .stderr, "error: invalid response from daemon\n");
        return 1;
    }
}

fn writeFile(io: std.Io, dest: enum { stdout, stderr }, bytes: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    // Each write gets a fresh writer. Keep the descriptor offset when stdout
    // is redirected to a file, including across subscription updates.
    var writer = switch (dest) {
        .stdout => std.Io.File.stdout(),
        .stderr => std.Io.File.stderr(),
    }.writerStreaming(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

test "parseTokens NUL and whitespace modes" {
    const gpa = std.testing.allocator;
    const t1 = try parseTokens(gpa, "spawn\x00sh\x00-c\x00echo hello world\n");
    defer gpa.free(t1);
    try std.testing.expectEqual(@as(usize, 4), t1.len);
    try std.testing.expectEqualStrings("echo hello world", t1[3]);

    const t2 = try parseTokens(gpa, "set-focused-tags 4\n");
    defer gpa.free(t2);
    try std.testing.expectEqual(@as(usize, 2), t2.len);
    try std.testing.expectEqualStrings("set-focused-tags", t2[0]);
    try std.testing.expectEqualStrings("4", t2[1]);
}

test "parseStreamRequest" {
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = null }), parseStreamRequest(&.{"subscribe"}));
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = "HDMI-A-1" }), parseStreamRequest(&.{ "--output", "HDMI-A-1", "subscribe" }));
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = "LVDS-1" }), parseStreamRequest(&.{ "subscribe", "-o", "LVDS-1" }));
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = null }), parseStreamRequest(&.{ "status", "--stream" }));
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = "HDMI-A-1" }), parseStreamRequest(&.{ "status", "--output", "HDMI-A-1", "--stream" }));
    try std.testing.expectEqual(@as(?StreamRequest, .{ .output_filter = "HDMI-A-1" }), parseStreamRequest(&.{ "-o", "HDMI-A-1", "status", "--stream" }));
    try std.testing.expectEqual(@as(?StreamRequest, null), parseStreamRequest(&.{"status"}));
    try std.testing.expectEqual(@as(?StreamRequest, null), parseStreamRequest(&.{ "--output", "HDMI-A-1", "status" }));
}
