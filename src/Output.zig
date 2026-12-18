const std = @import("std");
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Layout = @import("Layout.zig");
const OutputWorkspaces = @import("Workspace.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

const Output = @This();

pub const AttachMode = union(enum) {
    top,
    bottom,
    above,
    below,
    after: u32,
};

wm: *Wm,
obj: *river.OutputV1,
wl_output: ?*wl.Output = null,
layer_shell: ?*river.LayerShellOutputV1 = null,
workspaces: ?*OutputWorkspaces = null,
name: ?[]u8 = null,

link: wl.list.Link = undefined,

x: i32 = 0,
y: i32 = 0,
width: i32 = 0,
height: i32 = 0,
non_exclusive_area: ?Layout.Rect = null,
geometry_changed: bool = false,
name_changed: bool = false,

tags: u32 = 1 << 0,
previous_tags: u32 = 1 << 0,
/// Extra tags shown temporarily while this output hosts evacuated windows.
evacuated_tags: u32 = 0,
/// Per-tag bitmask of collapsed WorkspaceFloating windows on this output.
floating_hidden_tags: u32 = 0,
attach_mode: ?AttachMode = null,
layout_cfg: Layout.Config = .{},
layout_script: ?[]u8 = null,

/// Cached external layout result to avoid re-forking when layout inputs are unchanged.
cache_valid: bool = false,
cache_count: usize = 0,
cache_usable: Layout.Rect = .{},
cache_tags: u32 = 0,
cache_generation: u64 = 0,
cache_rects: std.ArrayList(Layout.Rect) = .empty,

/// Window management / layout order (river-classic wm_stack).
wm_stack: wl.list.Head(Window, .wm_stack_link) = undefined,
/// Focus / MRU order (river-classic focus_stack).
focus_stack: wl.list.Head(Window, .focus_stack_link) = undefined,

removed: bool = false,

pub fn create(wm: *Wm, river_output: *river.OutputV1) !*Output {
    const output = try wm.gpa.create(Output);
    errdefer wm.gpa.destroy(output);

    const ls_out = if (wm.layer_shell) |ls|
        ls.getOutput(river_output) catch null
    else
        null;

    output.* = .{
        .wm = wm,
        .obj = river_output,
        .layer_shell = ls_out,
        .layout_cfg = wm.default_layout_cfg,
    };
    output.link.init();
    output.wm_stack.init();
    output.focus_stack.init();

    river_output.setListener(*Output, listener, output);
    if (ls_out) |lo| {
        lo.setListener(*Output, layerShellListener, output);
    }

    wm.outputs.append(output);
    return output;
}

pub fn destroy(output: *Output) void {
    if (output.workspaces) |ws| ws.destroy();
    if (output.name) |n| output.wm.gpa.free(n);
    if (output.layout_script) |s| output.wm.gpa.free(s);
    output.cache_rects.deinit(output.wm.gpa);
    if (output.wl_output) |wo| wo.release();
    if (output.layer_shell) |lo| lo.destroy();
    output.obj.destroy();
    output.link.remove();
    output.wm.gpa.destroy(output);
}

pub const TagState = struct {
    occupied: u32 = 0,
    urgent: u32 = 0,
    pinned_count: usize = 0,
};

/// Native workspaces and IPC must agree on occupied and urgent tags.
pub fn tagState(output: *Output) TagState {
    var state: TagState = .{};
    var it = output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.closed) continue;
        if (w.capture_sessions > 0) state.urgent |= w.tags;
        if (w.tags == Window.TAG_ALL) {
            state.pinned_count += 1;
        } else {
            state.occupied |= w.tags;
        }
    }
    return state;
}

pub fn selectTags(output: *Output, mask: u32) void {
    if (mask == 0) return;
    // An explicit selection takes precedence over automatic hotplug recovery.
    output.evacuated_tags = 0;
    if (mask == output.tags) return;
    output.previous_tags = output.tags;
    output.tags = mask;
}

pub fn showEvacuatedWindow(output: *Output, window: *const Window, source_tags: u32) void {
    if (window.tags == Window.TAG_ALL) return;
    const mask = window.tags & source_tags;
    if (window.former_output != null) {
        output.evacuated_tags |= mask & ~output.tags;
    } else {
        // No connector name to match on reconnect. Keep these windows reachable.
        output.evacuated_tags &= ~mask;
    }
    output.tags |= mask;
}

pub fn pruneEvacuatedTags(output: *Output) void {
    if (output.evacuated_tags == 0) return;
    var remaining: u32 = 0;
    var it = output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.closed and w.former_output != null and w.tags != Window.TAG_ALL) remaining |= w.tags;
    }
    output.tags &= ~(output.evacuated_tags & ~remaining);
    output.evacuated_tags &= remaining;
}

test "evacuation only borrows visible tags until the last guest leaves" {
    var out: Output = .{ .wm = undefined, .obj = undefined, .tags = 1, .previous_tags = 2 };
    out.wm_stack.init();
    var name = "HDMI-A-1".*;
    var guest: Window = .{ .wm = undefined, .obj = undefined, .node = undefined, .id = 1, .tags = 12, .former_output = &name };
    guest.wm_stack_link.init();
    out.wm_stack.append(&guest);
    out.showEvacuatedWindow(&guest, 8);
    out.pruneEvacuatedTags();
    try std.testing.expectEqual(9, out.tags);
    try std.testing.expectEqual(2, out.previous_tags);
    guest.wm_stack_link.remove();
    out.pruneEvacuatedTags();
    try std.testing.expectEqual(1, out.tags);
    try std.testing.expectEqual(2, out.previous_tags);

    out.showEvacuatedWindow(&guest, 8);
    out.selectTags(8);
    out.pruneEvacuatedTags();
    try std.testing.expectEqual(8, out.tags);

    guest.tags = Window.TAG_ALL;
    out.showEvacuatedWindow(&guest, 2);
    try std.testing.expectEqual(8, out.tags);
}

pub fn hiddenFloatingCount(output: *Output) usize {
    var count: usize = 0;
    var it = output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.closed or !w.isCollapsible()) continue;
        if ((w.tags & output.tags) != 0 and (w.tags & output.floating_hidden_tags) != 0) {
            count += 1;
        }
    }
    return count;
}

pub fn pruneFloatingHiddenTags(output: *Output) void {
    var collapsible_mask: u32 = 0;
    var it = output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.closed and w.isCollapsible()) collapsible_mask |= w.tags;
    }
    output.floating_hidden_tags &= collapsible_mask;
}

pub fn effectiveAttachMode(output: *const Output) AttachMode {
    return output.attach_mode orelse output.wm.default_attach_mode;
}

pub fn attachWindow(output: *Output, window: *Window, mode: AttachMode, focused: ?*Window) void {
    if (window.output != null) {
        window.wm_stack_link.remove();
        window.focus_stack_link.remove();
    }
    window.output = output;

    switch (mode) {
        .top => output.wm_stack.prepend(window),
        .bottom => output.wm_stack.append(window),
        .above => {
            if (focused) |f| {
                if (f.output == output and f != window) {
                    f.wm_stack_link.prev.?.insert(&window.wm_stack_link);
                } else {
                    output.wm_stack.prepend(window);
                }
            } else {
                output.wm_stack.prepend(window);
            }
        },
        .below => {
            if (focused) |f| {
                if (f.output == output and f != window) {
                    f.wm_stack_link.insert(&window.wm_stack_link);
                } else {
                    output.wm_stack.append(window);
                }
            } else {
                output.wm_stack.append(window);
            }
        },
        .after => |n| {
            var count: u32 = 0;
            var it = output.wm_stack.iterator(.forward);
            var anchor: ?*Window = null;
            while (it.next()) |w| {
                if (w.isVisible()) {
                    count += 1;
                    anchor = w;
                    if (count >= n) break;
                }
            }
            if (n == 0) {
                output.wm_stack.prepend(window);
            } else if (anchor) |a| {
                a.wm_stack_link.insert(&window.wm_stack_link);
            } else {
                output.wm_stack.append(window);
            }
        },
    }

    output.focus_stack.prepend(window);
}

pub fn bounds(output: *const Output) Layout.Rect {
    return .{
        .x = output.x,
        .y = output.y,
        .width = output.width,
        .height = output.height,
    };
}

pub fn usableArea(output: *const Output) Layout.Rect {
    return output.non_exclusive_area orelse output.bounds();
}

/// Output-local usable area with origin at (0, 0).
pub fn localUsableArea(output: *const Output) Layout.Rect {
    const u = output.usableArea();
    return .{
        .x = 0,
        .y = 0,
        .width = u.width,
        .height = u.height,
    };
}

pub fn fullscreenWindow(output: *Output) ?*Window {
    var it = output.focus_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.isVisible() and w.fullscreen) return w;
    }
    return null;
}

pub fn arrange(output: *Output) void {
    output.pruneFloatingHiddenTags();

    var tiled: std.ArrayList(*Window) = .empty;
    defer tiled.deinit(output.wm.gpa);

    var it = output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.isVisible() or w.floating or w.fullscreen) continue;
        tiled.append(output.wm.gpa, w) catch return;
    }

    if (tiled.items.len == 0) return;

    const rects = output.wm.gpa.alloc(Layout.Rect, tiled.items.len) catch return;
    defer output.wm.gpa.free(rects);

    const usable = output.localUsableArea();
    const script = output.layout_script orelse output.wm.default_layout_script;
    if (script) |script_path| {
        const gen = output.wm.layout_generation;
        const hit = output.cache_valid and
            output.cache_count == tiled.items.len and
            output.cache_usable.eql(usable) and
            output.cache_tags == output.tags and
            output.cache_generation == gen and
            output.cache_rects.items.len == tiled.items.len;

        if (hit) {
            @memcpy(rects, output.cache_rects.items);
        } else {
            if (Layout.runExternalLayout(
                output.wm.gpa,
                output.wm.environ,
                script_path,
                usable,
                tiled.items.len,
                output.tags,
                output.name,
                output.layout_cfg,
                output.wm.layout_params.items,
                output.wm.layout_timeout_ms,
                rects,
            )) {
                output.cache_rects.clearRetainingCapacity();
                output.cache_rects.appendSlice(output.wm.gpa, rects) catch {};
                output.cache_valid = (output.cache_rects.items.len == tiled.items.len);
                output.cache_count = tiled.items.len;
                output.cache_usable = usable;
                output.cache_tags = output.tags;
                output.cache_generation = gen;
            } else |err| {
                std.log.warn("external layout '{s}' failed ({}); falling back to master-stack", .{ script_path, err });
                output.cache_valid = false;
                Layout.arrangeMasterStack(usable, tiled.items.len, output.layout_cfg, rects);
            }
        }
    } else {
        Layout.arrangeMasterStack(usable, tiled.items.len, output.layout_cfg, rects);
    }

    for (tiled.items, rects) |w, rect| {
        w.target = rect;
    }
}

pub fn topVisibleWindow(output: *Output) ?*Window {
    var it = output.focus_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.isVisible()) return w;
    }
    return null;
}

fn listener(_: *river.OutputV1, event: river.OutputV1.Event, output: *Output) void {
    switch (event) {
        .removed => output.removed = true,
        .position => |ev| {
            if (output.x != ev.x or output.y != ev.y) {
                output.x = ev.x;
                output.y = ev.y;
                output.geometry_changed = true;
            }
        },
        .dimensions => |ev| {
            if (output.width != ev.width or output.height != ev.height) {
                output.width = ev.width;
                output.height = ev.height;
                output.geometry_changed = true;
            }
        },
        .wl_output => |ev| {
            if (output.wm.registry) |reg| {
                const wo = reg.bind(ev.name, wl.Output, 4) catch return;
                output.wl_output = wo;
                wo.setListener(*Output, wlOutputListener, output);
            }
        },
        else => {},
    }
}

fn wlOutputListener(_: *wl.Output, event: wl.Output.Event, output: *Output) void {
    switch (event) {
        .name => |ev| {
            const new_name = mem.span(ev.name);
            if (output.name) |old| {
                if (mem.eql(u8, old, new_name)) return;
                output.wm.gpa.free(old);
            }
            output.name = output.wm.gpa.dupe(u8, new_name) catch null;
            output.name_changed = true;
            output.wm.markDirty();
        },
        else => {},
    }
}

fn layerShellListener(_: *river.LayerShellOutputV1, event: river.LayerShellOutputV1.Event, output: *Output) void {
    switch (event) {
        .non_exclusive_area => |ev| {
            const next: Layout.Rect = .{
                .x = ev.x,
                .y = ev.y,
                .width = ev.width,
                .height = ev.height,
            };
            if (output.non_exclusive_area == null or !output.non_exclusive_area.?.eql(next)) {
                output.non_exclusive_area = next;
                output.geometry_changed = true;
            }
        },
    }
}
