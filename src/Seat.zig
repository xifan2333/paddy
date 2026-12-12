const std = @import("std");
const wayland = @import("wayland");
const xkb = @import("xkbcommon");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Output = @import("Output.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

const Seat = @This();

pub const LayerFocus = enum {
    none,
    non_exclusive,
    exclusive,
};

pub const Action = union(enum) {
    none,
    spawn_term,
    close,
    focus_next,
    focus_prev,
    zoom,
    set_focused_tags: u32,
    set_view_tags: u32,
    exit,
};

const XkbBinding = struct {
    obj: *river.XkbBindingV1,
    seat: *Seat,
    action: Action,
    link: wl.list.Link = undefined,

    fn create(seat: *Seat, mods: river.SeatV1.Modifiers, keysym: xkb.Keysym, action: Action) void {
        const b = seat.wm.gpa.create(XkbBinding) catch return;
        const obj = seat.wm.xkb_bindings.getXkbBinding(seat.obj, @backingInt(keysym), mods) catch {
            seat.wm.gpa.destroy(b);
            return;
        };
        b.* = .{
            .obj = obj,
            .seat = seat,
            .action = action,
        };
        b.link.init();
        seat.xkb_bindings.append(b);
        obj.setListener(*XkbBinding, xkbListener, b);
        obj.enable();
    }

    fn destroy(b: *XkbBinding) void {
        b.obj.destroy();
        b.link.remove();
        b.seat.wm.gpa.destroy(b);
    }

    fn xkbListener(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, b: *XkbBinding) void {
        if (event == .pressed) {
            b.seat.pending_action = b.action;
        }
    }
};

wm: *Wm,
obj: *river.SeatV1,
layer_shell: ?*river.LayerShellSeatV1 = null,

link: wl.list.Link = undefined,
xkb_bindings: wl.list.Head(XkbBinding, .link) = undefined,

focused: ?*Window = null,
focused_output: ?*Output = null,
interacted: ?*Window = null,
layer_focus: LayerFocus = .none,
pending_action: Action = .none,

new: bool = true,
removed: bool = false,

pub fn create(wm: *Wm, river_seat: *river.SeatV1) !*Seat {
    const seat = try wm.gpa.create(Seat);
    errdefer wm.gpa.destroy(seat);

    const ls_seat = if (wm.layer_shell) |ls|
        ls.getSeat(river_seat) catch null
    else
        null;

    seat.* = .{
        .wm = wm,
        .obj = river_seat,
        .layer_shell = ls_seat,
    };
    seat.link.init();
    seat.xkb_bindings.init();

    river_seat.setListener(*Seat, listener, seat);
    if (ls_seat) |ls| {
        ls.setListener(*Seat, layerShellListener, seat);
    }

    wm.seats.append(seat);
    return seat;
}

pub fn destroy(seat: *Seat) void {
    while (seat.xkb_bindings.first()) |b| b.destroy();
    if (seat.layer_shell) |ls| ls.destroy();
    seat.obj.destroy();
    seat.link.remove();
    seat.wm.gpa.destroy(seat);
}

pub fn focusOutput(seat: *Seat, output: ?*Output) void {
    if (seat.focused_output == output) return;
    seat.focused_output = output;
    if (output) |out| {
        if (out.layer_shell) |lo| lo.setDefault();
    }
}

pub fn focusWindow(seat: *Seat, target: ?*Window) void {
    if (seat.layer_focus == .exclusive) {
        seat.focused = null;
        return;
    }

    if (target) |w| {
        if (w.output) |out| seat.focusOutput(out);
    }

    const out = seat.focused_output orelse {
        if (seat.focused != null) {
            seat.obj.clearFocus();
            seat.focused = null;
        }
        return;
    };

    const chosen: ?*Window = blk: {
        if (target) |w| {
            if (w.isVisible() and w.output == out) break :blk w;
        }
        if (seat.focused) |cur| {
            if (cur.isVisible() and cur.output == out) break :blk cur;
        }
        break :blk out.topVisibleWindow();
    };

    if (chosen) |w| {
        if (seat.focused != w) {
            seat.obj.focusWindow(w.obj);
            seat.focused = w;
        }
        // Keep MRU order in output.focus_stack.
        w.focus_stack_link.remove();
        out.focus_stack.prepend(w);
        w.node.placeTop();
    } else if (seat.focused != null) {
        seat.obj.clearFocus();
        seat.focused = null;
    }
}

pub fn manage(seat: *Seat) void {
    if (seat.new) {
        seat.new = false;
        seat.installDefaultBindings();
    }

    if (seat.focused_output == null) {
        seat.focusOutput(seat.wm.outputs.first());
    }

    if (seat.interacted) |w| {
        seat.interacted = null;
        seat.focusWindow(w);
    }

    const action = seat.pending_action;
    seat.pending_action = .none;
    seat.handleAction(action);
}

fn installDefaultBindings(seat: *Seat) void {
    const super: river.SeatV1.Modifiers = .{ .mod4 = true };
    const super_shift: river.SeatV1.Modifiers = .{ .mod4 = true, .shift = true };

    XkbBinding.create(seat, super, .Return, .spawn_term);
    XkbBinding.create(seat, super, .q, .close);
    XkbBinding.create(seat, super, .j, .focus_next);
    XkbBinding.create(seat, super, .k, .focus_prev);
    XkbBinding.create(seat, super_shift, .Return, .zoom);
    XkbBinding.create(seat, super_shift, .e, .exit);

    const num_keys = [_]xkb.Keysym{ .@"1", .@"2", .@"3", .@"4", .@"5", .@"6", .@"7", .@"8", .@"9" };
    for (num_keys, 0..) |ks, i| {
        const mask = @as(u32, 1) << @intCast(i);
        XkbBinding.create(seat, super, ks, .{ .set_focused_tags = mask });
        XkbBinding.create(seat, super_shift, ks, .{ .set_view_tags = mask });
    }
}

fn handleAction(seat: *Seat, action: Action) void {
    switch (action) {
        .none => {},
        .spawn_term => {
            _ = std.process.spawn(seat.wm.io, .{ .argv = &.{"foot"} }) catch {};
        },
        .close => {
            if (seat.focused) |w| w.obj.close();
        },
        .focus_next => seat.cycleFocus(.forward),
        .focus_prev => seat.cycleFocus(.reverse),
        .zoom => seat.zoomFocused(),
        .set_focused_tags => |mask| {
            if (seat.focused_output) |out| {
                if (mask != 0 and out.tags != mask) {
                    out.previous_tags = out.tags;
                    out.tags = mask;
                }
            }
        },
        .set_view_tags => |mask| {
            if (seat.focused) |w| {
                if (mask != 0) w.tags = mask;
            }
        },
        .exit => seat.wm.obj.exitSession(),
    }
}

fn cycleFocus(seat: *Seat, dir: enum { forward, reverse }) void {
    const out = seat.focused_output orelse return;
    var visible: std.ArrayList(*Window) = .empty;
    defer visible.deinit(seat.wm.gpa);

    var it = out.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.isVisible()) visible.append(seat.wm.gpa, w) catch return;
    }
    if (visible.items.len == 0) return;

    const cur = seat.focused orelse {
        seat.focusWindow(visible.items[0]);
        return;
    };
    const idx = std.mem.indexOfScalar(*Window, visible.items, cur) orelse {
        seat.focusWindow(visible.items[0]);
        return;
    };
    const next_idx = switch (dir) {
        .forward => (idx + 1) % visible.items.len,
        .reverse => (idx + visible.items.len - 1) % visible.items.len,
    };
    seat.focusWindow(visible.items[next_idx]);
}

fn zoomFocused(seat: *Seat) void {
    const out = seat.focused_output orelse return;
    const focused = seat.focused orelse return;
    if (focused.output != out) return;

    var first_visible: ?*Window = null;
    var second_visible: ?*Window = null;
    var it = out.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.isVisible() or w.floating) continue;
        if (first_visible == null) {
            first_visible = w;
        } else {
            second_visible = w;
            break;
        }
    }

    const target = if (first_visible == focused) (second_visible orelse return) else focused;
    target.wm_stack_link.remove();
    out.wm_stack.prepend(target);
    seat.focusWindow(target);
}

fn listener(_: *river.SeatV1, event: river.SeatV1.Event, seat: *Seat) void {
    switch (event) {
        .removed => seat.removed = true,
        .window_interaction => |ev| {
            seat.interacted = if (ev.window) |w|
                @ptrCast(@alignCast(w.getUserData()))
            else
                null;
        },
        else => {},
    }
}

fn layerShellListener(_: *river.LayerShellSeatV1, event: river.LayerShellSeatV1.Event, seat: *Seat) void {
    seat.layer_focus = switch (event) {
        .focus_exclusive => .exclusive,
        .focus_non_exclusive => .non_exclusive,
        .focus_none => .none,
    };
}
