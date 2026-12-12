const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Output = @import("Output.zig");
const Seat = @import("Seat.zig");
const Window = @import("Window.zig");

const Wm = @This();

gpa: std.mem.Allocator,
io: std.Io,

obj: *river.WindowManagerV1,
xkb_bindings: *river.XkbBindingsV1,
layer_shell: ?*river.LayerShellV1,

outputs: wl.list.Head(Output, .link) = undefined,
windows: wl.list.Head(Window, .link) = undefined,
seats: wl.list.Head(Seat, .link) = undefined,

border_width: i32 = 2,
border_focused: [4]u32 = .{ 0x7a7a7a7a, 0xa2a2a2a2, 0xf7f7f7f7, 0xffffffff },
border_unfocused: [4]u32 = .{ 0x41414141, 0x48484848, 0x68686868, 0xffffffff },

running: bool = true,

pub fn init(
    wm: *Wm,
    gpa: std.mem.Allocator,
    io: std.Io,
    obj: *river.WindowManagerV1,
    xkb_bindings: *river.XkbBindingsV1,
    layer_shell: ?*river.LayerShellV1,
) void {
    wm.* = .{
        .gpa = gpa,
        .io = io,
        .obj = obj,
        .xkb_bindings = xkb_bindings,
        .layer_shell = layer_shell,
    };
    wm.outputs.init();
    wm.windows.init();
    wm.seats.init();
    obj.setListener(*Wm, listener, wm);
}

pub fn deinit(wm: *Wm) void {
    while (wm.seats.first()) |s| s.destroy();
    while (wm.windows.first()) |w| w.destroy();
    while (wm.outputs.first()) |o| o.destroy();
}

fn manageStart(wm: *Wm) void {
    // 1. Clean up closed windows, removed outputs, and removed seats.
    {
        var it = wm.windows.safeIterator(.forward);
        while (it.next()) |w| {
            if (!w.closed) continue;
            var sit = wm.seats.iterator(.forward);
            while (sit.next()) |s| {
                if (s.focused == w) s.focused = null;
                if (s.interacted == w) s.interacted = null;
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
            }
            // Find a successor output before destroying.
            var successor: ?*Output = null;
            var oit = wm.outputs.iterator(.forward);
            while (oit.next()) |cand| {
                if (cand != o and !cand.removed) {
                    successor = cand;
                    break;
                }
            }
            var wit = wm.windows.iterator(.forward);
            while (wit.next()) |w| {
                if (w.output == o) {
                    if (successor) |succ| {
                        succ.attachWindow(w);
                    } else {
                        w.wm_stack_link.remove();
                        w.focus_stack_link.remove();
                        w.output = null;
                    }
                }
            }
            if (successor) |succ| {
                const merged = succ.tags | o.tags;
                if (merged != succ.tags) {
                    succ.previous_tags = succ.tags;
                    succ.tags = merged;
                }
            }
            o.destroy();
        }
    }
    {
        var it = wm.seats.safeIterator(.forward);
        while (it.next()) |s| {
            if (s.removed) s.destroy();
        }
    }

    // 2. Attach newly created or unassigned windows to the focused output.
    const default_out: ?*Output = if (wm.seats.first()) |s|
        s.focused_output orelse wm.outputs.first()
    else
        wm.outputs.first();

    var newly_focused: ?*Window = null;
    if (default_out) |out| {
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| {
            if (w.output == null) {
                w.tags = out.tags;
                out.attachWindow(w);
                if (w.new) newly_focused = w;
            }
        }
    }

    // 3. Process seat input actions and interactions.
    {
        var sit = wm.seats.iterator(.forward);
        while (sit.next()) |s| {
            if (newly_focused) |w| s.focusWindow(w);
            s.manage();
        }
    }

    // 4. Arrange tiled windows on each output.
    {
        var oit = wm.outputs.iterator(.forward);
        while (oit.next()) |o| o.arrange();
    }

    // 5. Propose window dimensions and apply initial capabilities.
    {
        var wit = wm.windows.iterator(.forward);
        while (wit.next()) |w| w.manage();
    }

    // 6. Reconcile seat focus after tag/window changes.
    {
        var sit = wm.seats.iterator(.forward);
        while (sit.next()) |s| s.focusWindow(null);
    }

    wm.obj.manageFinish();
}

fn renderStart(wm: *Wm) void {
    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        var is_focused = false;
        var sit = wm.seats.iterator(.forward);
        while (sit.next()) |s| {
            if (s.focused == w) {
                is_focused = true;
                break;
            }
        }
        w.render(is_focused);
    }
    wm.obj.renderFinish();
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
        .window => |ev| {
            _ = Window.create(wm, ev.id) catch |err| {
                std.log.err("failed to create window: {}", .{err});
            };
        },
        .output => |ev| {
            _ = Output.create(wm, ev.id) catch |err| {
                std.log.err("failed to create output: {}", .{err});
            };
        },
        .seat => |ev| {
            _ = Seat.create(wm, ev.id) catch |err| {
                std.log.err("failed to create seat: {}", .{err});
            };
        },
        else => {},
    }
}
