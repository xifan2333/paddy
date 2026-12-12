const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const Wm = @import("Wm.zig");

const Window = @This();

wm: *Wm,
obj: *river.WindowV1,
node: *river.NodeV1,

link: wl.list.Link = undefined,
wm_stack_link: wl.list.Link = undefined,
focus_stack_link: wl.list.Link = undefined,

output: ?*Output = null,
tags: u32 = 1 << 0,

floating: bool = false,
fullscreen: bool = false,
ssd: bool = true,

new: bool = true,
closed: bool = false,

width: i32 = 0,
height: i32 = 0,
target: Layout.Rect = .{},
last_proposed_w: i32 = -1,
last_proposed_h: i32 = -1,

pub fn create(wm: *Wm, river_window: *river.WindowV1) !*Window {
    const window = try wm.gpa.create(Window);
    errdefer wm.gpa.destroy(window);

    const node = try river_window.getNode();
    errdefer node.destroy();

    window.* = .{
        .wm = wm,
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
    window.node.destroy();
    window.obj.destroy();
    window.link.remove();
    window.wm.gpa.destroy(window);
}

pub fn isVisible(window: *const Window) bool {
    const out = window.output orelse return false;
    return (window.tags & out.tags) != 0;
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

pub fn manage(window: *Window) void {
    if (window.new) {
        window.new = false;
        window.obj.setCapabilities(.{
            .window_menu = false,
            .maximize = false,
            .fullscreen = true,
            .minimize = false,
        });
        if (window.ssd) {
            window.obj.useSsd();
        } else {
            window.obj.useCsd();
        }
        window.obj.setTiled(if (window.floating) .{} else .{
            .top = true,
            .bottom = true,
            .left = true,
            .right = true,
        });
    }

    if (!window.isVisible() or window.fullscreen) return;

    if (window.floating) {
        if (window.width == 0 or window.height == 0) {
            window.proposeDimensions(0, 0);
        }
    } else {
        const bw = window.wm.border_width;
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

    const bw = window.wm.border_width;
    if (!window.fullscreen) {
        if (!window.floating) {
            window.node.setPosition(window.target.x + bw, window.target.y + bw);
        }
        const rgba = if (is_focused) window.wm.border_focused else window.wm.border_unfocused;
        window.obj.setBorders(
            .{ .top = true, .bottom = true, .left = true, .right = true },
            bw,
            rgba[0],
            rgba[1],
            rgba[2],
            rgba[3],
        );
    }
    window.obj.show();
}

fn listener(_: *river.WindowV1, event: river.WindowV1.Event, window: *Window) void {
    switch (event) {
        .closed => window.closed = true,
        .dimensions => |ev| {
            window.width = ev.width;
            window.height = ev.height;
        },
        .parent => |ev| {
            if (ev.parent != null) {
                window.floating = true;
            }
        },
        else => {},
    }
}
