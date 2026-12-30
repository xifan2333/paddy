const std = @import("std");
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const Rule = @import("Rule.zig");
const Seat = @import("Seat.zig");
const Wm = @import("Wm.zig");

const Window = @This();

pub const TAG_ALL: u32 = 0xffffffff;
pub const TAG_SCRATCHPAD: u32 = 1 << 31;

pub const Layer = enum {
    tiled,
    workspace_floating,
    scratchpad,
    pinned,
    fullscreen,
};

pub const PointerRequest = union(enum) {
    none,
    move: *Seat,
    resize: struct { seat: *Seat, edges: river.WindowV1.Edges },
};

pub const FullscreenRequest = union(enum) {
    none,
    enter: ?*Output,
    exit,
};

pub const MoveOutputOptions = struct {
    tag_policy: enum { adopt_dest, keep } = .adopt_dest,
    attach_mode: ?Output.AttachMode = null,
    clear_former: bool = true,
};

pub const ClipResult = union(enum) {
    none,
    clip: Layout.Rect,
    outside,
};

pub const SizeEnforceState = enum {
    idle,
    /// `.dimensions` mismatch seen; next manage must propose the client's
    /// current size so River's configure cache changes.
    kick_pending,
    /// Client-size configure sent; waiting for River's dimensions event.
    kick_sent,
    /// Dimensions event after kick observed; next manage must propose desired size.
    desired_pending,
    /// Desired-size configure sent; waiting for the client's response.
    waiting_desired,
    /// Client refused the desired size; stop fighting until dims match again.
    suppressed,
};

wm: *Wm,
id: u32,
obj: *river.WindowV1,
node: *river.NodeV1,

link: wl.list.Link = undefined,
wm_stack_link: wl.list.Link = undefined,
focus_stack_link: wl.list.Link = undefined,

output: ?*Output = null,
former_output: ?[]u8 = null,
tags: u32 = 1 << 0,

identifier: ?[]u8 = null,
app_id: ?[]u8 = null,
title: ?[]u8 = null,
has_parent: bool = false,
capture_sessions: u32 = 0,

floating: bool = false,
fullscreen: bool = false,
fullscreen_output: ?*Output = null,
ssd: bool = true,
clipped: bool = false,

new: bool = true,
app_id_rules_applied: bool = false,
title_rules_applied: bool = false,
closed: bool = false,
pending_close: bool = false,
ssd_dirty: bool = true,
tiled_dirty: bool = true,
fullscreen_dirty: bool = false,
fullscreen_request: FullscreenRequest = .none,
pointer_request: PointerRequest = .none,

/// Actual content dimensions last reported by compositor.
width: i32 = 0,
height: i32 = 0,
/// Current rendered content top-left position (output-local, relative to `output.usableArea()`).
x: i32 = 0,
y: i32 = 0,
position_initialized: bool = false,

/// Target tiled box (output-local outer box including borders, relative to `output.usableArea()`).
target: Layout.Rect = .{},
/// Saved floating box (output-local content x/y/width/height, relative to `output.usableArea()`).
float_geo: ?Layout.Rect = null,
/// Rule position (output-local, relative to `output.usableArea()`).
rule_position: ?struct { x: i32, y: i32 } = null,
rule_dimensions: ?Rule.Dimensions = null,

last_proposed_w: i32 = -1,
last_proposed_h: i32 = -1,
/// Progress of re-asserting a dimensions-rule floating window after a
/// client-initiated resize.
size_enforce: SizeEnforceState = .idle,

pub fn create(wm: *Wm, river_window: *river.WindowV1) !*Window {
    const window = try wm.gpa.create(Window);
    errdefer wm.gpa.destroy(window);

    const node = try river_window.getNode();
    errdefer node.destroy();

    const id = wm.next_window_id;
    wm.next_window_id += 1;

    window.* = .{
        .wm = wm,
        .id = id,
        .obj = river_window,
        .node = node,
    };
    window.link.init();
    window.wm_stack_link.init();
    window.focus_stack_link.init();

    river_window.setListener(*Window, listener, window);
    wm.windows.append(window);
    return window;
}

pub fn destroy(window: *Window) void {
    if (window.output != null) {
        window.wm_stack_link.remove();
        window.focus_stack_link.remove();
        window.output = null;
    }
    if (window.former_output) |s| window.wm.gpa.free(s);
    if (window.identifier) |s| window.wm.gpa.free(s);
    if (window.app_id) |s| window.wm.gpa.free(s);
    if (window.title) |s| window.wm.gpa.free(s);
    window.node.destroy();
    window.obj.destroy();
    window.link.remove();
    window.wm.gpa.destroy(window);
}

pub fn setFormerOutput(window: *Window, name: ?[]const u8) void {
    if (window.former_output) |old| {
        window.wm.gpa.free(old);
        window.former_output = null;
    }
    if (name) |n| {
        window.former_output = window.wm.gpa.dupe(u8, n) catch null;
    }
}

pub fn layer(window: *const Window) Layer {
    if (window.fullscreen) return .fullscreen;
    if (window.tags == TAG_ALL) return .pinned;
    if ((window.tags & TAG_SCRATCHPAD) != 0) return .scratchpad;
    if (window.floating) return .workspace_floating;
    return .tiled;
}

pub fn isCollapsible(window: *const Window) bool {
    return window.layer() == .workspace_floating;
}

pub fn isVisible(window: *const Window) bool {
    const out = window.output orelse return false;
    if ((window.tags & out.tags) == 0) return false;
    if (window.isCollapsible() and (window.tags & out.floating_hidden_tags) != 0) return false;
    return true;
}

/// Window box in output-local coordinates relative to `output.usableArea()`.
pub fn localBox(window: *const Window) Layout.Rect {
    if (window.fullscreen) {
        if (window.output) |out| return out.localUsableArea();
    }
    if (!window.floating and !window.fullscreen) return window.target;
    if (window.float_geo) |fg| return fg;
    return .{
        .x = window.x,
        .y = window.y,
        .width = @max(1, window.width),
        .height = @max(1, window.height),
    };
}

/// Window box in compositor global coordinates.
pub fn globalBox(window: *const Window) Layout.Rect {
    const lb = window.localBox();
    if (window.output) |out| {
        const u = out.usableArea();
        return .{
            .x = u.x + lb.x,
            .y = u.y + lb.y,
            .width = lb.width,
            .height = lb.height,
        };
    }
    return lb;
}

/// Clamps an output-local origin so the entire box fits inside `[0..area_w, 0..area_h]`
/// (or aligns to 0 when the box is larger than the area).
pub fn clampLocalOrigin(x: i32, y: i32, w: i32, h: i32, area_w: i32, area_h: i32) struct { x: i32, y: i32 } {
    const max_x = @max(0, area_w - @max(1, w));
    const max_y = @max(0, area_h - @max(1, h));
    return .{
        .x = std.math.clamp(x, 0, max_x),
        .y = std.math.clamp(y, 0, max_y),
    };
}

/// Clamps an output-local origin so at least `min_visible` pixels of the window
/// remain reachable inside `[0..area_w, 0..area_h]`.
pub fn clampLocalVisible(
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    area_w: i32,
    area_h: i32,
    min_visible: i32,
) struct { x: i32, y: i32 } {
    const ww = @max(1, w);
    const hh = @max(1, h);
    const vis_x = @min(min_visible, @min(ww, @max(1, area_w)));
    const vis_y = @min(min_visible, @min(hh, @max(1, area_h)));
    const min_x = vis_x - ww;
    const max_x = @max(min_x, area_w - vis_x);
    const min_y = vis_y - hh;
    const max_y = @max(min_y, area_h - vis_y);
    return .{
        .x = std.math.clamp(x, min_x, max_x),
        .y = std.math.clamp(y, min_y, max_y),
    };
}

/// Computes the river `set_clip_box` rectangle (relative to window content top-left)
/// that restricts the window + borders to `out_bounds`.
pub fn computeClipBox(
    gx: i32,
    gy: i32,
    win_w: i32,
    win_h: i32,
    bw: i32,
    out_bounds: Layout.Rect,
) ClipResult {
    if (win_w <= 0 or win_h <= 0 or out_bounds.width <= 0 or out_bounds.height <= 0) return .none;

    const win_left = gx - bw;
    const win_top = gy - bw;
    const win_right = gx + win_w + bw;
    const win_bottom = gy + win_h + bw;

    const out_left = out_bounds.x;
    const out_top = out_bounds.y;
    const out_right = out_bounds.x + out_bounds.width;
    const out_bottom = out_bounds.y + out_bounds.height;

    if (win_left >= out_left and win_top >= out_top and win_right <= out_right and win_bottom <= out_bottom) {
        return .none;
    }

    const clip_left = @max(win_left, out_left);
    const clip_top = @max(win_top, out_top);
    const clip_right = @min(win_right, out_right);
    const clip_bottom = @min(win_bottom, out_bottom);

    if (clip_right <= clip_left or clip_bottom <= clip_top) {
        return .outside;
    }

    return .{ .clip = .{
        .x = clip_left - gx,
        .y = clip_top - gy,
        .width = clip_right - clip_left,
        .height = clip_bottom - clip_top,
    } };
}

pub fn clampFloatingToOutput(window: *Window) void {
    const out = window.output orelse return;
    const area = out.usableArea();
    if (area.width <= 0 or area.height <= 0) return;

    if (window.float_geo) |*fg| {
        const pos = clampLocalOrigin(fg.x, fg.y, fg.width, fg.height, area.width, area.height);
        fg.x = pos.x;
        fg.y = pos.y;
        if (window.floating) {
            window.x = pos.x;
            window.y = pos.y;
        }
    } else if (window.floating and window.position_initialized) {
        const pos = clampLocalOrigin(window.x, window.y, window.width, window.height, area.width, area.height);
        window.x = pos.x;
        window.y = pos.y;
    }
}

pub fn clampFloatingVisible(window: *Window) void {
    const out = window.output orelse return;
    const area = out.usableArea();
    if (area.width <= 0 or area.height <= 0) return;

    const min_vis: i32 = 64;
    if (window.float_geo) |*fg| {
        const pos = clampLocalVisible(fg.x, fg.y, fg.width, fg.height, area.width, area.height, min_vis);
        fg.x = pos.x;
        fg.y = pos.y;
        if (window.floating) {
            window.x = pos.x;
            window.y = pos.y;
        }
    } else if (window.floating and window.position_initialized) {
        const pos = clampLocalVisible(window.x, window.y, window.width, window.height, area.width, area.height, min_vis);
        window.x = pos.x;
        window.y = pos.y;
    }
}

/// Single authoritative cross-output transition enforcing tag visibility,
/// floating geometry clamping, fullscreen synchronization, and hotplug state.
pub fn moveToOutput(window: *Window, dest: *Output, opts: MoveOutputOptions) void {
    if (window.output == dest) {
        if (opts.clear_former) window.setFormerOutput(null);
        return;
    }

    if (opts.tag_policy == .adopt_dest) {
        if (window.tags == TAG_ALL) {
            // Keep pinned across all tags on destination output.
        } else if ((window.tags & TAG_SCRATCHPAD) != 0) {
            // Keep scratchpad membership and ensure scratchpad is visible on destination.
            dest.tags |= TAG_SCRATCHPAD;
        } else {
            window.tags = dest.tags;
        }
    }

    dest.attachWindow(window, opts.attach_mode orelse dest.effectiveAttachMode(), null);

    if (window.isCollapsible()) {
        dest.floating_hidden_tags &= ~window.tags;
    }

    window.clampFloatingToOutput();

    if (window.fullscreen) {
        window.fullscreen_output = dest;
        window.fullscreen_dirty = true;
    }

    if (opts.clear_former) {
        window.setFormerOutput(null);
    }
}

pub fn setFloating(window: *Window, flag: bool) void {
    if (window.floating == flag) return;
    window.floating = flag;
    window.size_enforce = .idle;
    window.tiled_dirty = true;
    if (flag) {
        if (window.output) |out| {
            if (window.isCollapsible()) out.floating_hidden_tags &= ~window.tags;
        }
        if (window.float_geo) |fg| {
            window.x = fg.x;
            window.y = fg.y;
            window.position_initialized = true;
            window.clampFloatingToOutput();
        } else if (window.rule_dimensions) |rd| {
            if (window.output) |out| {
                const area = out.usableArea();
                const raw_x = if (window.rule_position) |rp| rp.x else @divTrunc(area.width - rd.width, 2);
                const raw_y = if (window.rule_position) |rp| rp.y else @divTrunc(area.height - rd.height, 2);
                const pos = clampLocalOrigin(raw_x, raw_y, rd.width, rd.height, area.width, area.height);
                window.float_geo = .{
                    .x = pos.x,
                    .y = pos.y,
                    .width = @max(1, rd.width),
                    .height = @max(1, rd.height),
                };
                window.x = pos.x;
                window.y = pos.y;
                window.position_initialized = true;
            }
        } else {
            // Let the application negotiate its own natural size via proposeDimensions(0, 0).
            window.position_initialized = false;
            window.invalidateProposedDimensions();
        }
    }
}

pub fn setFullscreen(window: *Window, flag: bool, target_out: ?*Output) void {
    if (flag) {
        if (target_out) |tout| {
            if (window.output != tout) {
                window.moveToOutput(tout, .{ .tag_policy = .adopt_dest, .clear_former = true });
            }
        }
        window.fullscreen = true;
        window.fullscreen_output = window.output;
        window.fullscreen_dirty = true;
    } else if (window.fullscreen) {
        window.fullscreen = false;
        window.fullscreen_output = null;
        window.fullscreen_dirty = true;
    }
}

/// Clears fullscreen state without emitting exit_fullscreen (used when River
/// implicitly exits fullscreen upon `river_output_v1.removed`).
pub fn clearFullscreenSilently(window: *Window) void {
    window.fullscreen = false;
    window.fullscreen_output = null;
    window.fullscreen_dirty = false;
    window.invalidateProposedDimensions();
}

pub fn invalidateProposedDimensions(window: *Window) void {
    window.last_proposed_w = -1;
    window.last_proposed_h = -1;
}

pub fn setSsd(window: *Window, ssd: bool) void {
    if (window.ssd == ssd) return;
    window.ssd = ssd;
    window.ssd_dirty = true;
}

pub fn moveFloating(window: *Window, dx: i32, dy: i32) void {
    if (!window.floating) return;
    var fg = window.float_geo orelse Layout.Rect{
        .x = window.x,
        .y = window.y,
        .width = @max(1, window.width),
        .height = @max(1, window.height),
    };
    fg.x += dx;
    fg.y += dy;
    window.float_geo = fg;
    window.x = fg.x;
    window.y = fg.y;
    window.position_initialized = true;
    window.clampFloatingVisible();
}

pub fn resizeFloating(window: *Window, dw: i32, dh: i32) void {
    if (!window.floating) return;
    var fg = window.float_geo orelse Layout.Rect{
        .x = window.x,
        .y = window.y,
        .width = @max(1, window.width),
        .height = @max(1, window.height),
    };
    fg.width = @max(50, fg.width + dw);
    fg.height = @max(50, fg.height + dh);
    window.float_geo = fg;
    window.size_enforce = .idle;
    window.clampFloatingVisible();
}

pub fn snap(window: *Window, dir: enum { left, right, up, down }) void {
    const out = window.output orelse return;
    const area = out.usableArea();
    const bw = if (window.ssd) window.wm.border_width else 0;
    window.floating = true;
    window.tiled_dirty = true;

    const half_w = @max(1, @divTrunc(area.width, 2) - 2 * bw);
    const half_h = @max(1, @divTrunc(area.height, 2) - 2 * bw);
    const full_w = @max(1, area.width - 2 * bw);
    const full_h = @max(1, area.height - 2 * bw);

    const fg: Layout.Rect = switch (dir) {
        .left => .{ .x = bw, .y = bw, .width = half_w, .height = full_h },
        .right => .{ .x = @divTrunc(area.width, 2) + bw, .y = bw, .width = half_w, .height = full_h },
        .up => .{ .x = bw, .y = bw, .width = full_w, .height = half_h },
        .down => .{ .x = bw, .y = @divTrunc(area.height, 2) + bw, .width = full_w, .height = half_h },
    };
    window.float_geo = fg;
    window.x = fg.x;
    window.y = fg.y;
    window.position_initialized = true;
    window.size_enforce = .idle;
}

pub const RuleScope = enum {
    all,
    title_only,
};

pub fn applyRules(window: *Window, scope: RuleScope) void {
    var explicit_float: ?bool = null;
    var explicit_tags: ?u32 = null;
    var explicit_output: ?*Output = null;
    var explicit_fullscreen: ?bool = null;

    for (window.wm.rules.items) |*rule| {
        if (scope == .title_only and rule.title == null) continue;
        if (!rule.matches(window.app_id, window.title)) continue;
        switch (rule.action) {
            .float => |v| explicit_float = v,
            .ssd => |v| window.setSsd(v),
            .tags => |t| if (t != 0) {
                explicit_tags = t;
            },
            .dimensions => |d| {
                window.rule_dimensions = d;
                window.size_enforce = .idle;
                if (window.float_geo) |*fg| {
                    fg.width = d.width;
                    fg.height = d.height;
                }
            },
            .position => |p| {
                window.rule_position = .{ .x = p.x, .y = p.y };
                if (window.float_geo) |*fg| {
                    fg.x = p.x;
                    fg.y = p.y;
                    window.x = p.x;
                    window.y = p.y;
                    window.position_initialized = true;
                }
            },
            .fullscreen => |v| explicit_fullscreen = v,
            .output => |out_name| {
                if (window.wm.findOutputByName(out_name)) |target_out| {
                    explicit_output = target_out;
                }
            },
        }
    }

    if (explicit_output) |target_out| {
        window.moveToOutput(target_out, .{
            .tag_policy = if (explicit_tags != null) .keep else .adopt_dest,
            .clear_former = true,
        });
    }

    if (explicit_tags) |t| {
        window.tags = t;
    }

    if (explicit_float) |v| {
        window.setFloating(v);
    } else if (scope == .all and window.has_parent) {
        window.setFloating(true);
    }

    if (explicit_fullscreen) |v| {
        window.setFullscreen(v, window.output);
    }

    window.clampFloatingToOutput();
}

pub fn proposeDimensions(window: *Window, width: i32, height: i32) void {
    const w = @max(0, width);
    const h = @max(0, height);
    if (w == window.last_proposed_w and h == window.last_proposed_h and (w != 0 or h != 0)) {
        return;
    }
    window.last_proposed_w = w;
    window.last_proposed_h = h;
    window.obj.proposeDimensions(w, h);
}

/// Phase 1 of manage sequence (runs BEFORE `Output.arrange()`):
/// Applies rules, parent-floating, and pending fullscreen/pointer requests so
/// `Output.arrange()` immediately sees final floating/fullscreen/tag/output state
/// without ever tiling a floating window for one frame.
pub fn prepareManage(window: *Window) void {
    if (window.new) {
        window.new = false;
        window.obj.setCapabilities(.{
            .window_menu = false,
            .maximize = false,
            .fullscreen = true,
            .minimize = false,
        });
        window.applyRules(.all);
        if (window.app_id != null) window.app_id_rules_applied = true;
        if (window.title != null) window.title_rules_applied = true;
    }

    switch (window.fullscreen_request) {
        .none => {},
        .enter => |out| window.setFullscreen(true, out),
        .exit => window.setFullscreen(false, null),
    }
    window.fullscreen_request = .none;

    switch (window.pointer_request) {
        .none => {},
        .move => |seat| seat.startPointerMove(window),
        .resize => |req| req.seat.startPointerResize(window, req.edges),
    }
    window.pointer_request = .none;
}

/// Phase 2 of manage sequence (runs AFTER `Output.arrange()`):
/// Emits protocol requests (`close`, `useSsd`/`useCsd`, `setTiled`, `fullscreen`, `proposeDimensions`).
pub fn manage(window: *Window) void {
    if (window.pending_close) {
        window.pending_close = false;
        window.obj.close();
    }

    if (window.ssd_dirty) {
        window.ssd_dirty = false;
        if (window.ssd) window.obj.useSsd() else window.obj.useCsd();
    }

    if (window.tiled_dirty) {
        window.tiled_dirty = false;
        window.obj.setTiled(if (window.floating) .{} else .{
            .top = true,
            .bottom = true,
            .left = true,
            .right = true,
        });
    }

    if (window.fullscreen_dirty) {
        window.fullscreen_dirty = false;
        if (window.fullscreen) {
            if (window.fullscreen_output orelse window.output) |out| {
                window.obj.informFullscreen();
                window.obj.fullscreen(out.obj);
            }
        } else {
            window.obj.informNotFullscreen();
            window.obj.exitFullscreen();
            // River protocol: position and dimensions are undefined after exit_fullscreen
            // until propose_dimensions and set_position are re-issued.
            window.invalidateProposedDimensions();
        }
    }

    if (!window.isVisible() or window.fullscreen) return;

    if (window.floating) {
        switch (window.size_enforce) {
            .kick_pending => {
                // River skips xdg_toplevel configure when proposed dimensions equal
                // its last configure_sent, even after the client resized itself.
                // Propose the current client size first so the desired size below
                // is actually delivered as a new configure.
                window.proposeDimensions(@max(1, window.width), @max(1, window.height));
                window.size_enforce = .kick_sent;
                return;
            },
            .desired_pending => {
                if (window.float_geo) |fg| {
                    window.proposeDimensions(fg.width, fg.height);
                }
                window.size_enforce = .waiting_desired;
                return;
            },
            else => {},
        }
        if (window.float_geo) |fg| {
            window.proposeDimensions(fg.width, fg.height);
        } else if (window.rule_dimensions) |rd| {
            window.proposeDimensions(rd.width, rd.height);
        } else if (!window.position_initialized or window.last_proposed_w < 0) {
            // Propose (0, 0) so the client chooses its own preferred dimensions.
            window.proposeDimensions(0, 0);
        }
    } else {
        const bw = if (window.ssd) window.wm.border_width else 0;
        window.proposeDimensions(
            @max(1, window.target.width - 2 * bw),
            @max(1, window.target.height - 2 * bw),
        );
    }
}

pub fn render(window: *Window, is_focused: bool, is_being_dragged: bool) void {
    if (!window.isVisible()) {
        window.obj.hide();
        return;
    }

    const out = window.output orelse {
        window.obj.hide();
        return;
    };
    const usable = out.usableArea();
    const bw = if (window.ssd and !window.fullscreen) window.wm.border_width else 0;

    if (!window.fullscreen) {
        if (window.floating) {
            if (!window.position_initialized and window.width > 0 and window.height > 0) {
                const raw_x = if (window.rule_position) |rp| rp.x else @divTrunc(usable.width - window.width, 2);
                const raw_y = if (window.rule_position) |rp| rp.y else @divTrunc(usable.height - window.height, 2);
                const pos = clampLocalOrigin(raw_x, raw_y, window.width, window.height, usable.width, usable.height);
                window.x = pos.x;
                window.y = pos.y;
                window.float_geo = .{ .x = pos.x, .y = pos.y, .width = window.width, .height = window.height };
                window.position_initialized = true;
            }
        } else {
            window.x = window.target.x + bw;
            window.y = window.target.y + bw;
            window.position_initialized = true;
        }

        const gx = usable.x + window.x;
        const gy = usable.y + window.y;
        window.node.setPosition(gx, gy);

        // Enforce strict per-output visual containment via clip_box when not mid-drag.
        if (window.wm.wm_version >= 2) {
            if (is_being_dragged) {
                if (window.clipped) {
                    window.obj.setClipBox(0, 0, 0, 0);
                    window.clipped = false;
                }
            } else {
                switch (computeClipBox(gx, gy, window.width, window.height, bw, out.bounds())) {
                    .none => {
                        if (window.clipped) {
                            window.obj.setClipBox(0, 0, 0, 0);
                            window.clipped = false;
                        }
                    },
                    .clip => |cb| {
                        window.obj.setClipBox(cb.x, cb.y, cb.width, cb.height);
                        window.clipped = true;
                    },
                    .outside => {
                        window.obj.hide();
                        return;
                    },
                }
            }
        }

        const rgba = if (window.capture_sessions > 0)
            window.wm.border_urgent
        else if (is_focused)
            window.wm.border_focused
        else
            window.wm.border_unfocused;

        if (bw > 0) {
            window.obj.setBorders(
                .{ .top = true, .bottom = true, .left = true, .right = true },
                bw,
                rgba[0],
                rgba[1],
                rgba[2],
                rgba[3],
            );
        } else {
            window.obj.setBorders(.{}, 0, 0, 0, 0, 0);
        }
    }
    window.obj.show();
}

fn replaceString(gpa: mem.Allocator, slot: *?[]u8, val: ?[*:0]const u8) void {
    if (slot.*) |old| gpa.free(old);
    slot.* = if (val) |v| gpa.dupe(u8, mem.span(v)) catch null else null;
}

fn shouldReassertPinnedSize(window: *const Window, width: i32, height: i32) bool {
    if (!window.floating or window.fullscreen) return false;
    const rd = window.rule_dimensions orelse return false;
    if (!rd.force) return false;
    const fg = window.float_geo orelse return false;
    const desired_w = @max(1, fg.width);
    const desired_h = @max(1, fg.height);
    return width != desired_w or height != desired_h;
}

fn listener(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
    switch (event) {
        .closed => window.closed = true,
        .dimensions => |ev| {
            window.width = ev.width;
            window.height = ev.height;
            if (!window.isVisible() or window.wm.isWindowBeingResized(window) or
                !shouldReassertPinnedSize(window, ev.width, ev.height))
            {
                window.size_enforce = .idle;
            } else switch (window.size_enforce) {
                .idle => {
                    window.size_enforce = .kick_pending;
                    window.wm.obj.manageDirty();
                },
                .kick_sent => {
                    window.size_enforce = .desired_pending;
                    window.wm.obj.manageDirty();
                },
                .waiting_desired => {
                    window.size_enforce = .suppressed;
                },
                .kick_pending, .desired_pending, .suppressed => {},
            }
        },
        .app_id => |ev| {
            replaceString(window.wm.gpa, &window.app_id, ev.app_id);
            if (!window.new and !window.app_id_rules_applied and window.app_id != null) {
                window.app_id_rules_applied = true;
                window.applyRules(.all);
            }
        },
        .title => |ev| {
            replaceString(window.wm.gpa, &window.title, ev.title);
            if (!window.new and !window.title_rules_applied and window.title != null) {
                window.title_rules_applied = true;
                window.applyRules(.title_only);
            }
        },
        .parent => |ev| {
            window.has_parent = (ev.parent != null);
            if (window.has_parent and !window.new) window.setFloating(true);
        },
        .fullscreen_requested => |ev| {
            const out: ?*Output = if (ev.output) |o| @ptrCast(@alignCast(o.getUserData())) else null;
            window.fullscreen_request = .{ .enter = out };
        },
        .exit_fullscreen_requested => {
            window.fullscreen_request = .exit;
        },
        .pointer_move_requested => |ev| {
            if (ev.seat) |s| {
                window.pointer_request = .{ .move = @ptrCast(@alignCast(s.getUserData())) };
            }
        },
        .pointer_resize_requested => |ev| {
            if (ev.seat) |s| {
                window.pointer_request = .{ .resize = .{
                    .seat = @ptrCast(@alignCast(s.getUserData())),
                    .edges = ev.edges,
                } };
            }
        },
        .identifier => |ev| {
            replaceString(window.wm.gpa, &window.identifier, ev.identifier);
        },
        .capture_sessions => |ev| {
            window.capture_sessions = ev.count;
        },
        else => {},
    }
}

test "shouldReassertPinnedSize only enforces dimensions-rule floating windows" {
    var w: Window = .{
        .wm = undefined,
        .id = 0,
        .obj = undefined,
        .node = undefined,
        .floating = true,
        .float_geo = .{ .x = 0, .y = 0, .width = 960, .height = 540 },
    };

    // No dimensions rule: leave client-chosen floating sizes alone.
    try std.testing.expect(!shouldReassertPinnedSize(&w, 1920, 1080));

    // Dimensions rule without force is initial-only, matching River classic.
    w.rule_dimensions = .{ .width = 960, .height = 540, .force = false };
    try std.testing.expect(!shouldReassertPinnedSize(&w, 1920, 1080));

    w.rule_dimensions = .{ .width = 960, .height = 540, .force = true };
    try std.testing.expect(!shouldReassertPinnedSize(&w, 960, 540));
    try std.testing.expect(shouldReassertPinnedSize(&w, 1920, 1080));

    // User-resized floating geometry becomes the desired size.
    w.float_geo = .{ .x = 0, .y = 0, .width = 1200, .height = 700 };
    try std.testing.expect(!shouldReassertPinnedSize(&w, 1200, 700));
    try std.testing.expect(shouldReassertPinnedSize(&w, 960, 540));

    // Fullscreen and tiled windows are not constrained by the float rule.
    w.fullscreen = true;
    try std.testing.expect(!shouldReassertPinnedSize(&w, 1920, 1080));
    w.fullscreen = false;
    w.floating = false;
    try std.testing.expect(!shouldReassertPinnedSize(&w, 1920, 1080));
}

test "clampLocalOrigin keeps window inside output usable area" {
    const p1 = clampLocalOrigin(1500, 900, 1000, 680, 1366, 742);
    try std.testing.expectEqual(@as(i32, 366), p1.x);
    try std.testing.expectEqual(@as(i32, 62), p1.y);

    const p2 = clampLocalOrigin(-100, -50, 400, 300, 1366, 742);
    try std.testing.expectEqual(@as(i32, 0), p2.x);
    try std.testing.expectEqual(@as(i32, 0), p2.y);

    // Oversized window aligns to (0, 0) rather than panicking.
    const p3 = clampLocalOrigin(200, 200, 2000, 1200, 1366, 742);
    try std.testing.expectEqual(@as(i32, 0), p3.x);
    try std.testing.expectEqual(@as(i32, 0), p3.y);
}

test "clampLocalVisible guarantees grab margin inside output" {
    const p = clampLocalVisible(1350, 720, 400, 300, 1366, 742, 64);
    try std.testing.expectEqual(@as(i32, 1366 - 64), p.x);
    try std.testing.expectEqual(@as(i32, 742 - 64), p.y);

    const p_neg = clampLocalVisible(-500, -500, 400, 300, 1366, 742, 64);
    try std.testing.expectEqual(@as(i32, 64 - 400), p_neg.x);
    try std.testing.expectEqual(@as(i32, 64 - 300), p_neg.y);
}

test "computeClipBox prevents spillover across output boundaries" {
    const lvds: Layout.Rect = .{ .x = 0, .y = 0, .width = 1366, .height = 768 };

    // Fits inside LVDS-1: no clip needed.
    try std.testing.expectEqual(ClipResult.none, computeClipBox(100, 50, 800, 600, 2, lvds));

    // Overflows right and bottom edge onto adjacent screen / dead zone.
    const res = computeClipBox(500, 226, 1000, 680, 2, lvds);
    switch (res) {
        .clip => |cb| {
            try std.testing.expectEqual(@as(i32, -2), cb.x);
            try std.testing.expectEqual(@as(i32, -2), cb.y);
            try std.testing.expectEqual(@as(i32, 868), cb.width);
            try std.testing.expectEqual(@as(i32, 544), cb.height);
        },
        else => return error.UnexpectedClipResult,
    }

    // Completely outside output.
    try std.testing.expectEqual(ClipResult.outside, computeClipBox(2000, 100, 500, 400, 2, lvds));
}
