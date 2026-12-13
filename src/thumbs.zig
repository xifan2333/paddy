const std = @import("std");
const c = std.c;
const fmt = std.fmt;
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;

const CaptureFormat = enum {
    xrgb8888,
    argb8888,
    xbgr8888,
    abgr8888,
};

const CaptureTask = struct {
    ctx: *App,
    toplevel: *ext.ForeignToplevelHandleV1,
    identifier: ?[]u8 = null,
    toplevel_done: bool = false,

    source: ?*ext.ImageCaptureSourceV1 = null,
    session: ?*ext.ImageCopyCaptureSessionV1 = null,
    frame: ?*ext.ImageCopyCaptureFrameV1 = null,

    buf_w: u32 = 0,
    buf_h: u32 = 0,
    shm_fmt: ?wl.Shm.Format = null,
    cap_fmt: CaptureFormat = .xrgb8888,

    shm_fd: c.fd_t = -1,
    shm_ptr: ?[*]align(4096) u8 = null,
    shm_size: usize = 0,
    shm_pool: ?*wl.ShmPool = null,
    wl_buf: ?*wl.Buffer = null,

    finished: bool = false,

    fn deinit(self: *CaptureTask) void {
        self.cleanupBuffer();
        if (self.frame) |f| {
            f.destroy();
            self.frame = null;
        }
        if (self.session) |s| {
            s.destroy();
            self.session = null;
        }
        if (self.source) |src| {
            src.destroy();
            self.source = null;
        }
        self.toplevel.destroy();
        if (self.identifier) |id| self.ctx.gpa.free(id);
        self.ctx.gpa.destroy(self);
    }

    fn cleanupBuffer(self: *CaptureTask) void {
        if (self.wl_buf) |b| {
            b.destroy();
            self.wl_buf = null;
        }
        if (self.shm_pool) |p| {
            p.destroy();
            self.shm_pool = null;
        }
        if (self.shm_ptr) |ptr| {
            _ = c.munmap(ptr, self.shm_size);
            self.shm_ptr = null;
            self.shm_size = 0;
        }
        if (self.shm_fd >= 0) {
            _ = c.close(self.shm_fd);
            self.shm_fd = -1;
        }
    }

    fn startCapture(self: *CaptureTask) void {
        if (self.finished or self.session != null) return;
        if (self.identifier == null) {
            self.finished = true;
            return;
        }
        const src_mgr = self.ctx.source_mgr orelse {
            self.finished = true;
            return;
        };
        const cap_mgr = self.ctx.capture_mgr orelse {
            self.finished = true;
            return;
        };

        const src = src_mgr.createSource(self.toplevel) catch {
            self.finished = true;
            return;
        };
        self.source = src;
        const sess = cap_mgr.createSession(src, .{}) catch {
            self.finished = true;
            return;
        };
        self.session = sess;
        sess.setListener(*CaptureTask, sessionListener, self);
    }

    fn requestFrame(self: *CaptureTask) void {
        if (self.finished or self.frame != null) return;
        const shm = self.ctx.shm orelse {
            self.finished = true;
            return;
        };
        const sess = self.session orelse {
            self.finished = true;
            return;
        };
        const wl_fmt = self.shm_fmt orelse {
            self.finished = true;
            return;
        };
        if (self.buf_w == 0 or self.buf_h == 0 or self.buf_w > 16384 or self.buf_h > 16384) {
            self.finished = true;
            return;
        }

        const stride: u32 = self.buf_w * 4;
        const size: usize = @as(usize, stride) * @as(usize, self.buf_h);

        const fd = c.memfd_create("paddy-thumb", c.MFD.CLOEXEC);
        if (fd < 0) {
            self.finished = true;
            return;
        }
        if (c.ftruncate(fd, @intCast(size)) != 0) {
            _ = c.close(fd);
            self.finished = true;
            return;
        }
        const mapped = c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (mapped == c.MAP_FAILED) {
            _ = c.close(fd);
            self.finished = true;
            return;
        }

        self.shm_fd = fd;
        self.shm_ptr = @ptrCast(@alignCast(mapped));
        self.shm_size = size;

        const pool = shm.createPool(fd, @intCast(size)) catch {
            self.finished = true;
            return;
        };
        self.shm_pool = pool;
        const buf = pool.createBuffer(0, @intCast(self.buf_w), @intCast(self.buf_h), @intCast(stride), wl_fmt) catch {
            self.finished = true;
            return;
        };
        self.wl_buf = buf;

        const frame = sess.createFrame() catch {
            self.finished = true;
            return;
        };
        self.frame = frame;
        frame.setListener(*CaptureTask, frameListener, self);
        frame.attachBuffer(buf);
        frame.damageBuffer(0, 0, @intCast(self.buf_w), @intCast(self.buf_h));
        frame.capture();
    }

    fn saveThumbnail(self: *CaptureTask) void {
        const ptr = self.shm_ptr orelse return;
        const id_raw = self.identifier orelse return;

        // Sanitize identifier to a safe filename.
        var safe_buf: [128]u8 = undefined;
        const id_len = @min(id_raw.len, safe_buf.len);
        for (id_raw[0..id_len], 0..) |ch, i| {
            safe_buf[i] = if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.') ch else '_';
        }
        const path = fmt.allocPrintSentinel(self.ctx.gpa, "{s}/{s}.png", .{ self.ctx.out_dir, safe_buf[0..id_len] }, 0) catch return;
        defer self.ctx.gpa.free(path);

        const ts = self.ctx.thumb_size;
        const rgba = self.ctx.gpa.alloc(u8, @as(usize, ts) * @as(usize, ts) * 4) catch return;
        defer self.ctx.gpa.free(rgba);

        downscaleLetterbox(ptr[0..self.shm_size], self.buf_w, self.buf_h, self.cap_fmt, rgba, ts);

        const png_bytes = encodePngRgba(self.ctx.gpa, rgba, ts, ts) catch return;
        defer self.ctx.gpa.free(png_bytes);

        const fd = c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
        if (fd < 0) return;
        defer _ = c.close(fd);

        var off: usize = 0;
        while (off < png_bytes.len) {
            const n = c.write(fd, png_bytes.ptr + off, png_bytes.len - off);
            if (n <= 0) break;
            off += @intCast(n);
        }
    }

    fn toplevelListener(_: *ext.ForeignToplevelHandleV1, event: ext.ForeignToplevelHandleV1.Event, self: *CaptureTask) void {
        switch (event) {
            .identifier => |ev| {
                if (self.identifier) |old| self.ctx.gpa.free(old);
                self.identifier = self.ctx.gpa.dupe(u8, mem.span(ev.identifier)) catch null;
            },
            .done => {
                if (!self.toplevel_done) {
                    self.toplevel_done = true;
                    self.startCapture();
                }
            },
            .closed => self.finished = true,
            else => {},
        }
    }

    fn sessionListener(_: *ext.ImageCopyCaptureSessionV1, event: ext.ImageCopyCaptureSessionV1.Event, self: *CaptureTask) void {
        switch (event) {
            .buffer_size => |ev| {
                self.buf_w = ev.width;
                self.buf_h = ev.height;
            },
            .shm_format => |ev| {
                switch (ev.format) {
                    .argb8888 => {
                        self.shm_fmt = .argb8888;
                        self.cap_fmt = .argb8888;
                    },
                    .xrgb8888 => if (self.shm_fmt == null) {
                        self.shm_fmt = .xrgb8888;
                        self.cap_fmt = .xrgb8888;
                    },
                    .abgr8888 => if (self.shm_fmt == null) {
                        self.shm_fmt = .abgr8888;
                        self.cap_fmt = .abgr8888;
                    },
                    .xbgr8888 => if (self.shm_fmt == null) {
                        self.shm_fmt = .xbgr8888;
                        self.cap_fmt = .xbgr8888;
                    },
                    else => {},
                }
            },
            .done => self.requestFrame(),
            .stopped => self.finished = true,
            else => {},
        }
    }

    fn frameListener(_: *ext.ImageCopyCaptureFrameV1, event: ext.ImageCopyCaptureFrameV1.Event, self: *CaptureTask) void {
        switch (event) {
            .ready => {
                self.saveThumbnail();
                self.finished = true;
            },
            .failed => self.finished = true,
            else => {},
        }
    }
};

const App = struct {
    gpa: mem.Allocator,
    out_dir: []const u8,
    thumb_size: u32,
    shm: ?*wl.Shm = null,
    toplevel_list: ?*ext.ForeignToplevelListV1 = null,
    source_mgr: ?*ext.ForeignToplevelImageCaptureSourceManagerV1 = null,
    capture_mgr: ?*ext.ImageCopyCaptureManagerV1 = null,
    tasks: std.ArrayList(*CaptureTask) = .empty,

    fn allFinished(self: *const App) bool {
        for (self.tasks.items) |t| {
            if (!t.finished) return false;
        }
        return true;
    }

    fn deinit(self: *App) void {
        for (self.tasks.items) |t| t.deinit();
        self.tasks.deinit(self.gpa);
        if (self.capture_mgr) |m| m.destroy();
        if (self.source_mgr) |m| m.destroy();
        if (self.toplevel_list) |l| l.destroy();
        if (self.shm) |s| s.destroy();
    }
};

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, app: *App) void {
    switch (event) {
        .global => |g| {
            if (mem.orderZ(u8, g.interface, wl.Shm.interface.name) == .eq) {
                app.shm = registry.bind(g.name, wl.Shm, 1) catch return;
            } else if (mem.orderZ(u8, g.interface, ext.ForeignToplevelListV1.interface.name) == .eq) {
                app.toplevel_list = registry.bind(g.name, ext.ForeignToplevelListV1, 1) catch return;
            } else if (mem.orderZ(u8, g.interface, ext.ForeignToplevelImageCaptureSourceManagerV1.interface.name) == .eq) {
                app.source_mgr = registry.bind(g.name, ext.ForeignToplevelImageCaptureSourceManagerV1, 1) catch return;
            } else if (mem.orderZ(u8, g.interface, ext.ImageCopyCaptureManagerV1.interface.name) == .eq) {
                app.capture_mgr = registry.bind(g.name, ext.ImageCopyCaptureManagerV1, 1) catch return;
            }
        },
        .global_remove => {},
    }
}

fn toplevelListListener(_: *ext.ForeignToplevelListV1, event: ext.ForeignToplevelListV1.Event, app: *App) void {
    switch (event) {
        .toplevel => |ev| {
            const task = app.gpa.create(CaptureTask) catch return;
            task.* = .{ .ctx = app, .toplevel = ev.toplevel };
            ev.toplevel.setListener(*CaptureTask, CaptureTask.toplevelListener, task);
            app.tasks.append(app.gpa, task) catch {
                app.gpa.destroy(task);
            };
        },
        .finished => {},
    }
}

/// Downscales `src` (`src_w x src_h` 32-bit pixels) into a centered `size x size` RGBA square,
/// preserving aspect ratio with transparent letterboxing.
pub fn downscaleLetterbox(
    src: []const u8,
    src_w: u32,
    src_h: u32,
    cap_fmt: CaptureFormat,
    dst: []u8,
    size: u32,
) void {
    @memset(dst, 0);
    if (src_w == 0 or src_h == 0 or size == 0) return;

    var dst_w: u32 = size;
    var dst_h: u32 = size;
    if (src_w >= src_h) {
        dst_h = @max(1, @as(u32, @intCast((@as(u64, src_h) * size) / src_w)));
    } else {
        dst_w = @max(1, @as(u32, @intCast((@as(u64, src_w) * size) / src_h)));
    }
    const off_x: u32 = (size - dst_w) / 2;
    const off_y: u32 = (size - dst_h) / 2;

    for (0..dst_h) |dy| {
        const sy: u32 = @intCast((@as(u64, dy) * src_h) / dst_h);
        const src_row = @as(usize, sy) * @as(usize, src_w) * 4;
        const dst_row = @as(usize, off_y + @as(u32, @intCast(dy))) * @as(usize, size) * 4;

        for (0..dst_w) |dx| {
            const sx: u32 = @intCast((@as(u64, dx) * src_w) / dst_w);
            const si = src_row + @as(usize, sx) * 4;
            const di = dst_row + @as(usize, off_x + @as(u32, @intCast(dx))) * 4;
            if (si + 4 > src.len or di + 4 > dst.len) continue;

            // Little-endian memory order for DRM/wl_shm 32-bit formats:
            // argb8888/xrgb8888 => [B, G, R, A/X]
            // abgr8888/xbgr8888 => [R, G, B, A/X]
            switch (cap_fmt) {
                .xrgb8888 => {
                    dst[di + 0] = src[si + 2];
                    dst[di + 1] = src[si + 1];
                    dst[di + 2] = src[si + 0];
                    dst[di + 3] = 255;
                },
                .argb8888 => {
                    dst[di + 0] = src[si + 2];
                    dst[di + 1] = src[si + 1];
                    dst[di + 2] = src[si + 0];
                    dst[di + 3] = src[si + 3];
                },
                .xbgr8888 => {
                    dst[di + 0] = src[si + 0];
                    dst[di + 1] = src[si + 1];
                    dst[di + 2] = src[si + 2];
                    dst[di + 3] = 255;
                },
                .abgr8888 => {
                    dst[di + 0] = src[si + 0];
                    dst[di + 1] = src[si + 1];
                    dst[di + 2] = src[si + 2];
                    dst[di + 3] = src[si + 3];
                },
            }
        }
    }
}

fn appendPngChunk(gpa: mem.Allocator, out: *std.ArrayList(u8), chunk_type: *const [4]u8, data: []const u8) !void {
    var len_be: [4]u8 = undefined;
    mem.writeInt(u32, &len_be, @intCast(data.len), .big);
    try out.appendSlice(gpa, &len_be);
    try out.appendSlice(gpa, chunk_type);
    try out.appendSlice(gpa, data);

    var crc = std.hash.Crc32.init();
    crc.update(chunk_type);
    crc.update(data);
    var crc_be: [4]u8 = undefined;
    mem.writeInt(u32, &crc_be, crc.final(), .big);
    try out.appendSlice(gpa, &crc_be);
}

/// Minimal pure-Zig RGBA PNG encoder using uncompressed zlib/DEFLATE stored blocks.
pub fn encodePngRgba(gpa: mem.Allocator, rgba: []const u8, width: u32, height: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    // PNG signature
    try out.appendSlice(gpa, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a });

    // IHDR: width, height, bit_depth=8, color_type=6 (RGBA), compression=0, filter=0, interlace=0
    var ihdr: [13]u8 = undefined;
    mem.writeInt(u32, ihdr[0..4], width, .big);
    mem.writeInt(u32, ihdr[4..8], height, .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try appendPngChunk(gpa, &out, "IHDR", &ihdr);

    // Build raw scanlines (1 filter byte = 0 per row + width*4 RGBA bytes).
    const row_bytes: usize = @as(usize, width) * 4;
    const raw_len: usize = @as(usize, height) * (1 + row_bytes);
    const raw = try gpa.alloc(u8, raw_len);
    defer gpa.free(raw);
    for (0..height) |y| {
        const dst_off = y * (1 + row_bytes);
        raw[dst_off] = 0;
        const src_off = y * row_bytes;
        @memcpy(raw[dst_off + 1 .. dst_off + 1 + row_bytes], rgba[src_off .. src_off + row_bytes]);
    }

    // Wrap raw scanlines in a zlib stream using uncompressed DEFLATE stored blocks (<= 65535 bytes each).
    var zlib: std.ArrayList(u8) = .empty;
    defer zlib.deinit(gpa);
    try zlib.appendSlice(gpa, &.{ 0x78, 0x01 }); // CMF=0x78, FLG=0x01 (valid FCHECK)

    var pos: usize = 0;
    while (pos < raw.len) {
        const rem = raw.len - pos;
        const block_len: u16 = @intCast(@min(rem, 65535));
        const is_final: u8 = if (pos + block_len >= raw.len) 1 else 0;
        try zlib.append(gpa, is_final);
        var hdr: [4]u8 = undefined;
        mem.writeInt(u16, hdr[0..2], block_len, .little);
        mem.writeInt(u16, hdr[2..4], ~block_len, .little);
        try zlib.appendSlice(gpa, &hdr);
        try zlib.appendSlice(gpa, raw[pos .. pos + block_len]);
        pos += block_len;
    }

    var adler_be: [4]u8 = undefined;
    mem.writeInt(u32, &adler_be, std.hash.Adler32.hash(raw), .big);
    try zlib.appendSlice(gpa, &adler_be);

    try appendPngChunk(gpa, &out, "IDAT", zlib.items);
    try appendPngChunk(gpa, &out, "IEND", &.{});

    return out.toOwnedSlice(gpa);
}

fn nowMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return ts.sec * 1000 + @divTrunc(ts.nsec, 1_000_000);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_dir: []const u8 = if (args.len >= 2) args[1] else "/dev/shm/paddy-thumbs";
    const thumb_size: u32 = if (args.len >= 3)
        std.math.clamp(fmt.parseInt(u32, args[2], 10) catch 128, 32, 512)
    else
        128;

    const dir_z = try init.gpa.dupeSentinel(u8, out_dir, 0);
    defer init.gpa.free(dir_z);
    _ = c.mkdir(dir_z.ptr, 0o700);

    const display = try wl.Display.connect(null);
    defer display.disconnect();

    const registry = try display.getRegistry();
    var app: App = .{
        .gpa = init.gpa,
        .out_dir = out_dir,
        .thumb_size = thumb_size,
    };
    defer app.deinit();

    registry.setListener(*App, registryListener, &app);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const list = app.toplevel_list orelse return;
    if (app.shm == null or app.source_mgr == null or app.capture_mgr == null) return;

    list.setListener(*App, toplevelListListener, &app);
    // First roundtrip receives all ext_foreign_toplevel_handle_v1 objects and their events.
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    // Second roundtrip flushes capture session creation and receives buffer constraints.
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const deadline = nowMs() + 500;
    const wl_fd = display.getFd();
    var pfd = [_]c.pollfd{.{ .fd = wl_fd, .events = c.POLL.IN, .revents = 0 }};

    while (!app.allFinished()) {
        if (display.dispatchPending() != .SUCCESS) break;
        _ = display.flush();
        if (app.allFinished()) break;

        const rem = deadline - nowMs();
        if (rem <= 0) break;

        if (!display.prepareRead()) continue;
        _ = display.flush();

        pfd[0].revents = 0;
        const pr = c.poll(&pfd, 1, @intCast(@min(rem, 100)));
        if (pr > 0 and (pfd[0].revents & c.POLL.IN) != 0) {
            if (display.readEvents() != .SUCCESS) break;
        } else {
            display.cancelRead();
        }
    }
}

test "encodePngRgba produces valid PNG signature and chunks" {
    const gpa = std.testing.allocator;
    const pixels = [_]u8{
        255, 0, 0,   255, 0,   255, 0,   255,
        0,   0, 255, 255, 255, 255, 255, 255,
    };
    const png = try encodePngRgba(gpa, &pixels, 2, 2);
    defer gpa.free(png);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a }, png[0..8]);
    try std.testing.expectEqualStrings("IHDR", png[12..16]);
    try std.testing.expectEqualStrings("IEND", png[png.len - 8 .. png.len - 4]);
}
