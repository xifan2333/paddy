const std = @import("std");
const c = std.c;
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const command = @import("command.zig");
const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const OutputWorkspaces = @import("Workspace.zig");
const Rule = @import("Rule.zig");
const Seat = @import("Seat.zig");
const Status = @import("Status.zig");
const Window = @import("Window.zig");

const Wm = @This();

pub const FocusFollowsCursor = enum {
    disabled,
    normal,
    always,
};

pub const CursorWarp = enum {
    disabled,
    on_output_change,
    on_focus_change,
};

pub const KeyBindingDef = struct {
    mode: []u8,
    modifiers: river.SeatV1.Modifiers,
    keysym: u32,
    layout_override: ?u32 = null,
    release: bool = false,
    cmd: [][]u8,

    pub fn deinit(self: *KeyBindingDef, gpa: mem.Allocator) void {
        gpa.free(self.mode);
        for (self.cmd) |tok| gpa.free(tok);
        gpa.free(self.cmd);
    }
};

pub const PointerBindingDef = struct {
    mode: []u8,
    modifiers: river.SeatV1.Modifiers,
    button: u32,
    cmd: [][]u8,

    pub fn deinit(self: *PointerBindingDef, gpa: mem.Allocator) void {
        gpa.free(self.mode);
        for (self.cmd) |tok| gpa.free(tok);
        gpa.free(self.cmd);
    }
};

gpa: mem.Allocator,
io: std.Io,
environ: *const std.process.Environ.Map,

registry: ?*wl.Registry = null,
obj: *river.WindowManagerV1,
wm_version: u32,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: ?*river.LayerShellV1,
workspace_manager: ?*river.WorkspaceManagerV1,
broadcaster: Status.Broadcaster = undefined,

outputs: wl.list.Head(Output, .link) = undefined,
windows: wl.list.Head(Window, .link) = undefined,
seats: wl.list.Head(Seat, .link) = undefined,
next_window_id: u32 = 1,

/// Fallback tag state used only while zero outputs are connected.
fallback_tags: u32 = 1 << 0,
spawn_tagmask: u32 = 0xffffffff,
default_attach_mode: Output.AttachMode = .top,
default_layout_cfg: Layout.Config = .{},
default_layout_script: ?[]u8 = null,
layout_params: std.ArrayList(Layout.Param) = .empty,
layout_timeout_ms: i32 = 50,
layout_generation: u64 = 1,

border_width: i32 = 2,
border_focused: [4]u32 = .{ 0x7a7a7a7a, 0xa2a2a2a2, 0xf7f7f7f7, 0xffffffff },
border_unfocused: [4]u32 = .{ 0x41414141, 0x48484848, 0x68686868, 0xffffffff },
border_urgent: [4]u32 = .{ 0xf7f7f7f7, 0x76767676, 0x8e8e8e8e, 0xffffffff },

focus_follows_cursor: FocusFollowsCursor = .disabled,
cursor_warp: CursorWarp = .disabled,
xcursor_theme: ?[:0]u8 = null,
xcursor_size: u32 = 24,
xcursor_generation: u64 = 0,

modes: std.ArrayList([]u8) = .empty,
active_mode: []u8 = undefined,
pre_lock_mode: ?[]u8 = null,
key_bindings: std.ArrayList(KeyBindingDef) = .empty,
pointer_bindings: std.ArrayList(PointerBindingDef) = .empty,
bindings_generation: u64 = 1,

rules: std.ArrayList(Rule) = .empty,

running: bool = true,
pending_exit_session: bool = false,

pub fn init(
    wm: *Wm,
    gpa: mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    registry: *wl.Registry,
    obj: *river.WindowManagerV1,
    wm_version: u32,
    xkb_bindings: *river.XkbBindingsV1,
    layer_shell: ?*river.LayerShellV1,
    workspace_manager: ?*river.WorkspaceManagerV1,
) !void {
    wm.* = .{
        .gpa = gpa,
        .io = io,
        .environ = environ,
        .registry = registry,
        .obj = obj,
        .wm_version = wm_version,
        .xkb_bindings = xkb_bindings,
        .layer_shell = layer_shell,
        .workspace_manager = workspace_manager,
        .broadcaster = Status.Broadcaster.init(gpa),
    };
    wm.outputs.init();
    wm.windows.init();
    wm.seats.init();

    try wm.declareMode("normal");
    try wm.declareMode("locked");
    wm.active_mode = try gpa.dupe(u8, "normal");

    obj.setListener(*Wm, listener, wm);
}

pub fn deinit(wm: *Wm) void {
    wm.broadcaster.deinit();
    while (wm.seats.first()) |s| s.destroy();
    while (wm.windows.first()) |w| w.destroy();
    while (wm.outputs.first()) |o| o.destroy();
    wm.clearConfigurableState();
    for (wm.modes.items) |m| wm.gpa.free(m);
    wm.modes.deinit(wm.gpa);
    wm.gpa.free(wm.active_mode);
    if (wm.pre_lock_mode) |m| wm.gpa.free(m);
    if (wm.xcursor_theme) |t| wm.gpa.free(t);
    if (wm.default_layout_script) |s| wm.gpa.free(s);
    for (wm.layout_params.items) |*p| p.deinit(wm.gpa);
    wm.layout_params.deinit(wm.gpa);
    wm.key_bindings.deinit(wm.gpa);
    wm.pointer_bindings.deinit(wm.gpa);
    wm.rules.deinit(wm.gpa);
}

pub fn clearConfigurableState(wm: *Wm) void {
    for (wm.key_bindings.items) |*b| b.deinit(wm.gpa);
    wm.key_bindings.clearRetainingCapacity();
    for (wm.pointer_bindings.items) |*b| b.deinit(wm.gpa);
    wm.pointer_bindings.clearRetainingCapacity();
    for (wm.rules.items) |*r| r.deinit(wm.gpa);
    wm.rules.clearRetainingCapacity();
    for (wm.layout_params.items) |*p| p.deinit(wm.gpa);
    wm.layout_params.clearRetainingCapacity();
    if (wm.default_layout_script) |s| {
        wm.gpa.free(s);
        wm.default_layout_script = null;
    }
    wm.bindings_generation += 1;
    wm.layout_generation += 1;
}

pub fn declareMode(wm: *Wm, name: []const u8) !void {
    for (wm.modes.items) |m| {
        if (mem.eql(u8, m, name)) return;
    }
    try wm.modes.append(wm.gpa, try wm.gpa.dupe(u8, name));
}

pub fn hasMode(wm: *const Wm, name: []const u8) bool {
    for (wm.modes.items) |m| {
        if (mem.eql(u8, m, name)) return true;
    }
    return false;
}

pub fn enterMode(wm: *Wm, name: []const u8) !void {
    if (!wm.hasMode(name)) return error.InvalidValue;
    if (mem.eql(u8, wm.active_mode, name)) return;
    const dup = try wm.gpa.dupe(u8, name);
    wm.gpa.free(wm.active_mode);
    wm.active_mode = dup;
    wm.bindings_generation += 1;
}

pub fn findOutputByName(wm: *Wm, name: []const u8) ?*Output {
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| {
        if (o.name) |n| {
            if (mem.eql(u8, n, name)) return o;
        }
    }
    return null;
}

pub fn outputAt(wm: *Wm, px: i32, py: i32) ?*Output {
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| {
        if (o.removed) continue;
        if (px >= o.x and px < o.x + o.width and py >= o.y and py < o.y + o.height) {
            return o;
        }
    }
    return null;
}

pub fn nearestOutput(wm: *Wm, px: i32, py: i32) ?*Output {
    var best: ?*Output = null;
    var best_dist: i64 = std.math.maxInt(i64);
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| {
        if (o.removed or o.width <= 0 or o.height <= 0) continue;
        const cx = std.math.clamp(px, o.x, o.x + o.width - 1);
        const cy = std.math.clamp(py, o.y, o.y + o.height - 1);
        const dx: i64 = @as(i64, px) - @as(i64, cx);
        const dy: i64 = @as(i64, py) - @as(i64, cy);
        const d2 = dx * dx + dy * dy;
        if (d2 < best_dist) {
            best_dist = d2;
            best = o;
        }
    }
    return best;
}

pub fn primarySeat(wm: *Wm) ?*Seat {
    return wm.seats.first();
}

pub fn markDirty(wm: *Wm) void {
    wm.obj.manageDirty();
}

pub fn spawnInit(wm: *Wm, is_reload: bool) void {
    const init_path = blk: {
        if (wm.environ.get("XDG_CONFIG_HOME")) |cfg| {
            break :blk std.fmt.allocPrintSentinel(wm.gpa, "{s}/paddy/init", .{cfg}, 0) catch return;
        } else if (wm.environ.get("HOME")) |home| {
            break :blk std.fmt.allocPrintSentinel(wm.gpa, "{s}/.config/paddy/init", .{home}, 0) catch return;
        } else {
            return;
        }
    };
    defer wm.gpa.free(init_path);

    if (c.access(init_path.ptr, c.X_OK) != 0) {
        if (!is_reload) {
            std.log.info("no executable init script at {s}; installing minimal fallback bindings", .{init_path});
            wm.installFallbackBindings();
        }
        return;
    }

    var env_copy = wm.environ.clone(wm.gpa) catch return;
    defer env_copy.deinit();
    if (is_reload) {
        env_copy.put("PADDY_RELOAD", "1") catch {};
    }

    _ = std.process.spawn(wm.io, .{
        .argv = &.{init_path},
        .environ_map = &env_copy,
    }) catch |err| {
        std.log.err("failed to spawn init script {s}: {}", .{ init_path, err });
    };
}

fn installFallbackBindings(wm: *Wm) void {
    var msg: ?[]u8 = null;
    const cmds = [_][]const []const u8{
        &.{ "map", "normal", "Super", "Return", "spawn", "foot" },
        &.{ "map", "normal", "Super", "q", "close" },
        &.{ "map", "normal", "Super+Shift", "e", "exit" },
    };
    for (cmds) |tokens| {
        command.run(wm, wm.primarySeat(), tokens, &msg) catch {};
        if (msg) |m| {
            wm.gpa.free(m);
            msg = null;
        }
    }
}

pub fn handleIpcCommand(wm: *Wm, tokens: []const []const u8, out_msg: *?[]u8) command.Error!void {
    try command.run(wm, wm.primarySeat(), tokens, out_msg);
    wm.markDirty();
}

fn manageStart(wm: *Wm) void {
    if (wm.pending_exit_session) {
        wm.pending_exit_session = false;
        if (wm.wm_version >= 4) wm.obj.exitSession();
        wm.running = false;
        wm.obj.manageFinish();
        return;
    }

    // 1. Clean up closed windows, removed outputs, and removed seats.
    {
        var it = wm.windows.safeIterator(.forward);
        while (it.next()) |w| {
            if (!w.closed) continue;
            var sit = wm.seats.iterator(.forward);
            while (sit.next()) |s| {
                if (s.focused == w) {
                    s.focused = null;
                    s.focus_dirty = true;
                }
                if (s.sent_focused == w) s.sent_focused = null;
                if (s.hovered == w) s.hovered = null;
                if (s.interacted == w) s.interacted = null;
                s.cancelOpForWindow(w);
            }
            w.destroy();
        }
    }
    {
        var it = wm.outputs.safeIterator(.forward);
        while (it.next()) |o| {
            if (!o.removed) continue;
            var sit = wm.seats.iterator(.forward);
            while (sit.next()) |s| {
                if (s.focused_output == o) s.focused_output = null;
                s.cancelOpForOutput(o);
            }
            // Deterministic spatial successor: smallest (x, y).
            var successor: ?*Output = null;
            var oit = wm.outputs.iterator(.forward);
            while (oit.next()) |cand| {
                if (cand == o or cand.removed) continue;
                if (successor) |cur| {
                    if (cand.x < cur.x or (cand.x == cur.x and cand.y < cur.y)) {
                        successor = cand;
                    }
                } else {
                    successor = cand;
                }
            }
            var wit = wm.windows.iterator(.forward);
            while (wit.next()) |w| {
                // River implicitly exits fullscreen when its target output is removed.
                if (w.fullscreen_output == o) {
                    w.clearFullscreenSilently();
                }
                switch (w.fullscreen_request) {
                    .enter => |req_out| if (req_out == o) {
                        w.fullscreen_request = .none;
                    },
                    else => {},
                }
                if (w.output == o) {
                    if (w.former_output == null) {
                        if (o.name) |n| w.setFormerOutput(n);
                    }
                    if (successor) |succ| {
                        succ.showEvacuatedWindow(w, o.tags);
                        w.moveToOutput(succ, .{
                            .tag_policy = .keep,
                            .attach_mode = .bottom,
                            .clear_former = false,
                        });
                    } else {
                        w.wm_stack_link.remove();
                        w.focus_stack_link.remove();
                        w.output = null;
                    }
                }
            }
            if (successor == null) wm.fallback_tags = o.tags;
            o.destroy();
        }
    }
    {
        var it = wm.seats.safeIterator(.forward);
        while (it.next()) |s| {
            if (s.removed) s.destroy();
        }
    }

    // 1.5. Re-clamp windows after output geometry changes and re-adopt evacuated windows on reconnect.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| {
            if (o.geometry_changed) {
                o.geometry_changed = false;
                var wit = o.wm_stack.iterator(.forward);
                while (wit.next()) |w| {
                    if (!w.closed) w.clampFloatingToOutput();
                }
            }
            if (o.name_changed) {
                o.name_changed = false;
                if (o.name) |oname| {
                    const was_empty = (o.wm_stack.first() == null);
                    var restored_tags: u32 = 0;
                    var wit = wm.windows.iterator(.forward);
                    while (wit.next()) |w| {
                        if (w.closed) continue;
                        if (w.former_output) |former| {
                            if (mem.eql(u8, former, oname)) {
                                if (w.output == o) {
                                    w.setFormerOutput(null);
                                    continue;
                                }
                                if (w.tags != Window.TAG_ALL) restored_tags |= w.tags;
                                w.moveToOutput(o, .{
                                    .tag_policy = .keep,
                                    .attach_mode = .bottom,
                                    .clear_former = true,
                                });
                            }
                        }
                    }
                    if (was_empty and restored_tags != 0 and (restored_tags & o.tags) == 0) {
                        const normal_tags = restored_tags & ~Window.TAG_SCRATCHPAD;
                        const pick_from = if (normal_tags != 0) normal_tags else restored_tags;
                        const lowest_bit: u32 = pick_from & (~pick_from +% 1);
                        o.selectTags(lowest_bit);
                    }
                }
            }
        }
    }

    // Wait until every returning output has reclaimed its windows.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| o.pruneEvacuatedTags();
    }

    // 2. Attach newly created or parked windows to the focused output.
    const primary = wm.primarySeat();
    const default_out: ?*Output = if (primary) |s|
        s.focused_output orelse wm.outputs.first()
    else
        wm.outputs.first();

    var newly_focused: ?*Window = null;
    if (default_out) |out| {
        const focused_win = if (primary) |s| s.focused else null;
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| {
            if (w.output == null) {
                if (w.new) {
                    const masked = out.tags & wm.spawn_tagmask;
                    w.tags = if (masked != 0) masked else out.tags;
                }
                out.attachWindow(w, out.effectiveAttachMode(), focused_win);
                if (w.new) {
                    newly_focused = w;
                } else {
                    w.clampFloatingToOutput();
                }
            }
        }
    }

    // 3. Apply initial window rules, parent-floating, and fullscreen/pointer requests BEFORE arranging.
    {
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| w.prepareManage();
    }

    // 4. Ensure river-workspace-v1 groups exist and apply pending bar requests.
    if (wm.workspace_manager) |wsm| {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| {
            if (o.workspaces == null) {
                o.workspaces = OutputWorkspaces.create(wsm, o) catch null;
            }
            if (o.workspaces) |ws| ws.applyPendingRequests();
        }
    }

    // 5. Process seat actions, interactions, pointer ops, and bindings sync.
    {
        var sit = wm.seats.iterator(.forward);
        while (sit.next()) |s| {
            if (newly_focused) |w| s.focusWindow(w, false);
            s.manage();
        }
    }

    // 6. Arrange tiled windows on each output.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| o.arrange();
    }

    // 7. Emit window protocol requests (close, ssd, tiled, fullscreen, proposeDimensions).
    {
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| w.manage();
    }

    // 8. Reconcile and commit seat focus/warp/layer-default protocol requests.
    {
        var sit = wm.seats.iterator(.forward);
        while (sit.next()) |s| s.commitFocus();
    }

    // 9. Sync workspace states before committing manage sequence.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| {
            if (o.workspaces) |ws| ws.syncState();
        }
    }

    wm.obj.manageFinish();
    wm.broadcaster.broadcastIfChanged(wm);
}

fn renderStart(wm: *Wm) void {
    // 1. Render tiled windows first (bottom layer).
    {
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| {
            if (w.floating) continue;
            w.render(wm.isWindowFocused(w), false);
        }
    }

    // 2. Render floating windows above tiled windows in MRU order:
    //    iterate focus_stack in reverse so oldest is placed first and newest/most-recently-focused is on top.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| {
            var fit = o.focus_stack.iterator(.reverse);
            while (fit.next()) |w| {
                if (!w.floating) continue;
                w.render(wm.isWindowFocused(w), wm.isWindowDragged(w));
                if (w.isVisible()) w.node.placeTop();
            }
        }
    }

    var sit = wm.seats.iterator(.forward);
    while (sit.next()) |s| s.render();

    wm.obj.renderFinish();
}

fn isWindowFocused(wm: *Wm, w: *Window) bool {
    var sit = wm.seats.iterator(.forward);
    while (sit.next()) |s| {
        if (s.focused == w) return true;
    }
    return false;
}

fn isWindowDragged(wm: *Wm, w: *Window) bool {
    var sit = wm.seats.iterator(.forward);
    while (sit.next()) |s| {
        switch (s.op) {
            .move => |m| if (m.window == w) return true,
            else => {},
        }
    }
    return false;
}

pub fn isWindowBeingResized(wm: *Wm, w: *Window) bool {
    var sit = wm.seats.iterator(.forward);
    while (sit.next()) |s| {
        switch (s.op) {
            .resize => |r| if (r.window == w) return true,
            else => {},
        }
    }
    return false;
}

fn listener(_: *river.WindowManagerV1, event: river.WindowManagerV1.Event, wm: *Wm) void {
    switch (event) {
        .unavailable => {
            std.log.err("another window manager is already running", .{});
            wm.running = false;
        },
        .finished => wm.running = false,
        .manage_start => wm.manageStart(),
        .render_start => wm.renderStart(),
        .session_locked => {
            if (wm.pre_lock_mode) |old| wm.gpa.free(old);
            wm.pre_lock_mode = wm.gpa.dupe(u8, wm.active_mode) catch null;
            wm.enterMode("locked") catch {};
        },
        .session_unlocked => {
            if (wm.pre_lock_mode) |prev| {
                wm.enterMode(prev) catch {};
                wm.gpa.free(prev);
                wm.pre_lock_mode = null;
            } else {
                wm.enterMode("normal") catch {};
            }
        },
        .window => |ev| {
            _ = Window.create(wm, ev.id) catch |err| {
                std.log.err("failed to create window: {}", .{err});
            };
        },
        .output => |ev| {
            const was_empty = (wm.outputs.first() == null);
            const out = Output.create(wm, ev.id) catch |err| {
                std.log.err("failed to create output: {}", .{err});
                return;
            };
            if (was_empty) out.tags = wm.fallback_tags;
        },
        .seat => |ev| {
            _ = Seat.create(wm, ev.id) catch |err| {
                std.log.err("failed to create seat: {}", .{err});
            };
        },
    }
}
