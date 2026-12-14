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

wm: *Wm,
id: u32,
obj: *river.WindowV1,
node: *river.NodeV1,

link: wl.list.Link = undefined,
wm_stack_link: wl.list.Link = undefined,
focus_stack_link: wl.list.Link = undefined,

output: ?*Output = null,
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
/// Current rendered content top-left position (global logical coordinates).
x: i32 = 0,
y: i32 = 0,
position_initialized: bool = false,

/// Target tiled box (outer box including borders).
target: Layout.Rect = .{},
/// Saved floating box (content x/y/width/height).
float_geo: ?Layout.Rect = null,
rule_position: ?struct { x: i32, y: i32 } = null,
rule_dimensions: ?struct { width: i32, height: i32 } = null,

last_proposed_w: i32 = -1,
last_proposed_h: i32 = -1,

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
    if (window.identifier) |s| window.wm.gpa.free(s);
    if (window.app_id) |s| window.wm.gpa.free(s);
    if (window.title) |s| window.wm.gpa.free(s);
    window.node.destroy();
    window.obj.destroy();
    window.link.remove();
    window.wm.gpa.destroy(window);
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

pub fn currentBox(window: *const Window) Layout.Rect {
    if (!window.floating and !window.fullscreen) return window.target;
    if (window.float_geo) |fg| return fg;
    return .{
        .x = window.x,
        .y = window.y,
        .width = @max(1, window.width),
        .height = @max(1, window.height),
    };
}

pub fn setFloating(window: *Window, flag: bool) void {
    if (window.floating == flag) return;
    window.floating = flag;
    window.tiled_dirty = true;
    if (flag) {
        if (window.output) |out| {
            if (window.isCollapsible()) out.floating_hidden_tags &= ~window.tags;
        }
        if (window.float_geo) |fg| {
            window.x = fg.x;
            window.y = fg.y;
            window.position_initialized = true;
        } else if (window.rule_dimensions) |rd| {
            if (window.output) |out| {
                const area = out.usableArea();
                const px = if (window.rule_position) |rp| rp.x else area.x + @divTrunc(area.width - rd.width, 2);
                const py = if (window.rule_position) |rp| rp.y else area.y + @divTrunc(area.height - rd.height, 2);
                window.float_geo = .{
                    .x = px,
                    .y = py,
                    .width = @max(1, rd.width),
                    .height = @max(1, rd.height),
                };
                window.x = px;
                window.y = py;
                window.position_initialized = true;
            }
        } else {
            // Let the application negotiate its own natural size via proposeDimensions(0, 0).
            window.position_initialized = false;
            window.last_proposed_w = -1;
            window.last_proposed_h = -1;
        }
    }
}

/// Translates a floating window's coordinates when migrating between outputs
/// and clamps it inside the destination output's usable area.
pub fn migrateFloatingGeometry(window: *Window, old_area: Layout.Rect, new_area: Layout.Rect) void {
    if (!window.floating) return;
    const dx = new_area.x - old_area.x;
    const dy = new_area.y - old_area.y;

    const w = if (window.float_geo) |fg| fg.width else @max(1, window.width);
    const h = if (window.float_geo) |fg| fg.height else @max(1, window.height);
    const raw_x = (if (window.float_geo) |fg| fg.x else window.x) + dx;
    const raw_y = (if (window.float_geo) |fg| fg.y else window.y) + dy;

    const max_x = @max(new_area.x, new_area.x + new_area.width - w);
    const max_y = @max(new_area.y, new_area.y + new_area.height - h);
    const clamped_x = std.math.clamp(raw_x, new_area.x, max_x);
    const clamped_y = std.math.clamp(raw_y, new_area.y, max_y);

    window.x = clamped_x;
    window.y = clamped_y;
    if (window.float_geo != null) {
        window.float_geo = .{ .x = clamped_x, .y = clamped_y, .width = w, .height = h };
    }
}

pub fn setFullscreen(window: *Window, flag: bool, target_out: ?*Output) void {
    const out = target_out orelse window.output;
    if (flag) {
        window.fullscreen = true;
        window.fullscreen_output = out;
        window.fullscreen_dirty = true;
    } else if (window.fullscreen) {
        window.fullscreen = false;
        window.fullscreen_output = null;
        window.fullscreen_dirty = true;
    }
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
        .left => .{ .x = area.x + bw, .y = area.y + bw, .width = half_w, .height = full_h },
        .right => .{ .x = area.x + @divTrunc(area.width, 2) + bw, .y = area.y + bw, .width = half_w, .height = full_h },
        .up => .{ .x = area.x + bw, .y = area.y + bw, .width = full_w, .height = half_h },
        .down => .{ .x = area.x + bw, .y = area.y + @divTrunc(area.height, 2) + bw, .width = full_w, .height = half_h },
    };
    window.float_geo = fg;
    window.x = fg.x;
    window.y = fg.y;
    window.position_initialized = true;
}

pub const RuleScope = enum {
    all,
    title_only,
};

pub fn applyRules(window: *Window, scope: RuleScope) void {
    var explicit_float: ?bool = null;
    for (window.wm.rules.items) |*rule| {
        if (scope == .title_only and rule.title == null) continue;
        if (!rule.matches(window.app_id, window.title)) continue;
        switch (rule.action) {
            .float => |v| explicit_float = v,
            .ssd => |v| window.setSsd(v),
            .tags => |t| if (t != 0) {
                window.tags = t;
            },
            .dimensions => |d| {
                window.rule_dimensions = .{ .width = d.width, .height = d.height };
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
            .fullscreen => |v| window.setFullscreen(v, window.output),
            .output => |out_name| {
                if (window.wm.findOutputByName(out_name)) |target_out| {
                    if (window.output != target_out) {
                        target_out.attachWindow(window, target_out.effectiveAttachMode(), null);
                    }
                }
            },
        }
    }

    if (explicit_float) |v| {
        window.setFloating(v);
    } else if (scope == .all and window.has_parent) {
        window.setFloating(true);
    }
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
        }
    }

    if (!window.isVisible() or window.fullscreen) return;

    if (window.floating) {
        if (window.float_geo) |fg| {
            window.proposeDimensions(fg.width, fg.height);
        } else if (window.rule_dimensions) |rd| {
            window.proposeDimensions(rd.width, rd.height);
        } else if (!window.position_initialized) {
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

pub fn render(window: *Window, is_focused: bool) void {
    if (!window.isVisible()) {
        window.obj.hide();
        return;
    }

    const bw = if (window.ssd and !window.fullscreen) window.wm.border_width else 0;
    if (!window.fullscreen) {
        if (window.floating) {
            if (!window.position_initialized and window.width > 0 and window.height > 0) {
                if (window.output) |out| {
                    const area = out.usableArea();
                    const px = if (window.rule_position) |rp| rp.x else area.x + @divTrunc(area.width - window.width, 2);
                    const py = if (window.rule_position) |rp| rp.y else area.y + @divTrunc(area.height - window.height, 2);
                    window.x = px;
                    window.y = py;
                    window.float_geo = .{ .x = px, .y = py, .width = window.width, .height = window.height };
                    window.position_initialized = true;
                }
            }
            window.node.setPosition(window.x, window.y);
        } else {
            window.x = window.target.x + bw;
            window.y = window.target.y + bw;
            window.position_initialized = true;
            window.node.setPosition(window.x, window.y);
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

fn listener(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
    switch (event) {
        .closed => window.closed = true,
        .dimensions => |ev| {
            window.width = ev.width;
            window.height = ev.height;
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
