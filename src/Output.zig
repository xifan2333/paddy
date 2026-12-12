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

tags: u32 = 1 << 0,
previous_tags: u32 = 1 << 0,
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

pub fn usableArea(output: *const Output) Layout.Rect {
    return output.non_exclusive_area orelse .{
        .x = output.x,
        .y = output.y,
        .width = output.width,
        .height = output.height,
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
    if (output.fullscreenWindow() != null) return;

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

    const usable = output.usableArea();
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
            output.x = ev.x;
            output.y = ev.y;
        },
        .dimensions => |ev| {
            output.width = ev.width;
            output.height = ev.height;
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
            if (output.name) |old| output.wm.gpa.free(old);
            output.name = output.wm.gpa.dupe(u8, mem.span(ev.name)) catch null;
        },
        else => {},
    }
}

fn layerShellListener(_: *river.LayerShellOutputV1, event: river.LayerShellOutputV1.Event, output: *Output) void {
    switch (event) {
        .non_exclusive_area => |ev| {
            output.non_exclusive_area = .{
                .x = ev.x,
                .y = ev.y,
                .width = ev.width,
                .height = ev.height,
            };
        },
    }
}
