const std = @import("std");
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const command = @import("command.zig");
const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

const Seat = @This();

pub const LayerFocus = enum {
    none,
    non_exclusive,
    exclusive,
};

pub const PointerOp = union(enum) {
    none,
    move: struct {
        window: *Window,
        start_gx: i32,
        start_gy: i32,
    },
    resize: struct {
        window: *Window,
        start_x: i32,
        start_y: i32,
        start_w: i32,
        start_h: i32,
        edges: river.WindowV1.Edges,
    },
    tiled_move: struct {
        window: *Window,
        start_px: i32,
        start_py: i32,
    },
    tiled_resize: struct {
        window: *Window,
        output: *Output,
        start_main_ratio: f64,
        start_stack_ratio: f64,
        adjust_stack: bool,
    },
};

const ActiveKeyBinding = struct {
    obj: *river.XkbBindingV1,
    seat: *Seat,
    def_index: usize,
    release: bool,
    enabled: bool = false,
    link: wl.list.Link = undefined,

    fn destroy(b: *ActiveKeyBinding) void {
        b.obj.destroy();
        b.link.remove();
        b.seat.wm.gpa.destroy(b);
    }

    fn xkbListener(_: *river.XkbBindingV1, event: river.XkbBindingV1.Event, b: *ActiveKeyBinding) void {
        const trigger = if (b.release) event == .released else event == .pressed;
        if (trigger) {
            b.seat.pending_key_defs.append(b.seat.wm.gpa, b.def_index) catch {};
        }
    }
};

const ActivePointerBinding = struct {
    obj: *river.PointerBindingV1,
    seat: *Seat,
    def_index: usize,
    enabled: bool = false,
    link: wl.list.Link = undefined,

    fn destroy(b: *ActivePointerBinding) void {
        b.obj.destroy();
        b.link.remove();
        b.seat.wm.gpa.destroy(b);
    }

    fn ptrListener(_: *river.PointerBindingV1, event: river.PointerBindingV1.Event, b: *ActivePointerBinding) void {
        if (event == .pressed) {
            b.seat.pending_ptr_defs.append(b.seat.wm.gpa, b.def_index) catch {};
        }
    }
};

wm: *Wm,
obj: *river.SeatV1,
layer_shell: ?*river.LayerShellSeatV1 = null,

link: wl.list.Link = undefined,
key_bindings: wl.list.Head(ActiveKeyBinding, .link) = undefined,
ptr_bindings: wl.list.Head(ActivePointerBinding, .link) = undefined,
bindings_generation: u64 = 0,
xcursor_applied: u64 = 0,

focused: ?*Window = null,
sent_focused: ?*Window = null,
focus_dirty: bool = false,
focused_output: ?*Output = null,
output_default_dirty: bool = false,
warp_pending: bool = false,
hovered: ?*Window = null,
hover_changed: bool = false,
pointer_moved: bool = false,
pointer_x: i32 = 0,
pointer_y: i32 = 0,
interacted: ?*Window = null,
layer_focus: LayerFocus = .none,

pending_key_defs: std.ArrayList(usize) = .empty,
pending_ptr_defs: std.ArrayList(usize) = .empty,

op: PointerOp = .none,
op_dx: i32 = 0,
op_dy: i32 = 0,
op_release: bool = false,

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
    seat.key_bindings.init();
    seat.ptr_bindings.init();

    river_seat.setListener(*Seat, listener, seat);
    if (ls_seat) |ls| {
        ls.setListener(*Seat, layerShellListener, seat);
    }

    wm.seats.append(seat);
    return seat;
}

pub fn destroy(seat: *Seat) void {
    seat.clearBindings();
    seat.pending_key_defs.deinit(seat.wm.gpa);
    seat.pending_ptr_defs.deinit(seat.wm.gpa);
    if (seat.layer_shell) |ls| ls.destroy();
    seat.obj.destroy();
    seat.link.remove();
    seat.wm.gpa.destroy(seat);
}

fn clearBindings(seat: *Seat) void {
    while (seat.key_bindings.first()) |b| b.destroy();
    while (seat.ptr_bindings.first()) |b| b.destroy();
}

pub fn syncBindings(seat: *Seat) void {
    if (seat.bindings_generation == seat.wm.bindings_generation) return;
    seat.bindings_generation = seat.wm.bindings_generation;

    seat.clearBindings();

    for (seat.wm.key_bindings.items, 0..) |*def, idx| {
        const b = seat.wm.gpa.create(ActiveKeyBinding) catch continue;
        const obj = seat.wm.xkb_bindings.getXkbBinding(seat.obj, def.keysym, def.modifiers) catch {
            seat.wm.gpa.destroy(b);
            continue;
        };
        if (def.layout_override) |lo| obj.setLayoutOverride(lo);
        const active = mem.eql(u8, def.mode, seat.wm.active_mode);
        b.* = .{
            .obj = obj,
            .seat = seat,
            .def_index = idx,
            .release = def.release,
            .enabled = active,
        };
        b.link.init();
        seat.key_bindings.append(b);
        obj.setListener(*ActiveKeyBinding, ActiveKeyBinding.xkbListener, b);
        if (active) obj.enable();
    }

    for (seat.wm.pointer_bindings.items, 0..) |*def, idx| {
        const b = seat.wm.gpa.create(ActivePointerBinding) catch continue;
        const obj = seat.obj.getPointerBinding(def.button, def.modifiers) catch {
            seat.wm.gpa.destroy(b);
            continue;
        };
        const active = mem.eql(u8, def.mode, seat.wm.active_mode);
        b.* = .{
            .obj = obj,
            .seat = seat,
            .def_index = idx,
            .enabled = active,
        };
        b.link.init();
        seat.ptr_bindings.append(b);
        obj.setListener(*ActivePointerBinding, ActivePointerBinding.ptrListener, b);
        if (active) obj.enable();
    }
}

/// Pure in-memory update: protocol requests (`setDefault`, `pointerWarp`) are
/// flushed exclusively in `commitFocus()` during `manageStart()`.
pub fn focusOutput(seat: *Seat, output: ?*Output, from_pointer: bool) void {
    if (seat.focused_output == output) return;
    seat.focused_output = output;
    seat.output_default_dirty = true;
    seat.focus_dirty = true;
    if (output != null and !from_pointer and seat.wm.cursor_warp != .disabled and seat.wm.wm_version >= 3) {
        seat.warp_pending = true;
    }
}

/// Pure in-memory focus resolution: safe to call from IPC commands outside
/// `manageStart()`. Protocol requests are emitted solely by `commitFocus()`.
pub fn focusWindow(seat: *Seat, target: ?*Window, from_pointer: bool) void {
    if (seat.layer_focus == .exclusive) {
        if (seat.focused != null) {
            seat.focused = null;
            seat.focus_dirty = true;
        }
        return;
    }

    if (target) |w| {
        if (w.output) |out| seat.focusOutput(out, from_pointer);
    }

    const out = seat.focused_output orelse {
        if (seat.focused != null) {
            seat.focused = null;
            seat.focus_dirty = true;
        }
        return;
    };

    const chosen: ?*Window = blk: {
        if (out.fullscreenWindow()) |fs| break :blk fs;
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
            seat.focused = w;
            seat.focus_dirty = true;
            if (!from_pointer and seat.wm.cursor_warp == .on_focus_change and seat.wm.wm_version >= 3) {
                seat.warp_pending = true;
            }
        }
        w.focus_stack_link.remove();
        out.focus_stack.prepend(w);
    } else if (seat.focused != null) {
        seat.focused = null;
        seat.focus_dirty = true;
    }
}

/// Emits focus, layer-shell default output, and pointer-warp protocol requests.
/// MUST only be called during a `manage_start` .. `manage_finish` sequence.
pub fn commitFocus(seat: *Seat) void {
    seat.focusWindow(null, false);

    if (seat.output_default_dirty) {
        seat.output_default_dirty = false;
        if (seat.focused_output) |out| {
            if (out.layer_shell) |lo| lo.setDefault();
        }
    }

    if (seat.warp_pending) {
        seat.warp_pending = false;
        if (seat.wm.wm_version >= 3) {
            if (seat.focused) |w| {
                const box = w.globalBox();
                seat.obj.pointerWarp(
                    box.x + @divTrunc(box.width, 2),
                    box.y + @divTrunc(box.height, 2),
                );
            } else if (seat.focused_output) |out| {
                const area = out.usableArea();
                seat.obj.pointerWarp(
                    area.x + @divTrunc(area.width, 2),
                    area.y + @divTrunc(area.height, 2),
                );
            }
        }
    }

    if (seat.layer_focus == .exclusive) {
        seat.sent_focused = null;
        seat.focus_dirty = false;
        return;
    }

    if (seat.focus_dirty or seat.focused != seat.sent_focused) {
        seat.focus_dirty = false;
        if (seat.focused) |w| {
            seat.obj.focusWindow(w.obj);
            w.node.placeTop();
            seat.sent_focused = w;
        } else {
            seat.obj.clearFocus();
            seat.sent_focused = null;
        }
    }
}

pub fn startPointerMove(seat: *Seat, window: *Window) void {
    if (seat.op != .none) return;
    seat.focusWindow(window, true);
    const was_floating = window.floating;
    const was_initialized = window.position_initialized;
    const old_g = window.globalBox();
    window.setFloating(true);

    const start_gx: i32, const start_gy: i32 = if (was_floating and was_initialized) blk: {
        const g = window.globalBox();
        break :blk .{ g.x, g.y };
    } else if (!was_floating and was_initialized) blk: {
        if (window.output) |out| {
            const u = out.usableArea();
            window.x = old_g.x - u.x;
            window.y = old_g.y - u.y;
            if (window.float_geo) |*fg| {
                fg.x = window.x;
                fg.y = window.y;
            }
        }
        window.position_initialized = true;
        break :blk .{ old_g.x, old_g.y };
    } else blk: {
        // Newly created window requesting move (e.g. tab tear-off): anchor to pointer
        // instead of global (0, 0).
        const gx = seat.pointer_x - @divTrunc(@max(0, window.width), 2);
        const gy = seat.pointer_y - 16;
        if (window.output) |out| {
            const u = out.usableArea();
            window.x = gx - u.x;
            window.y = gy - u.y;
        }
        window.position_initialized = true;
        break :blk .{ gx, gy };
    };

    seat.obj.opStartPointer();
    seat.op = .{ .move = .{
        .window = window,
        .start_gx = start_gx,
        .start_gy = start_gy,
    } };
    seat.op_dx = 0;
    seat.op_dy = 0;
}

pub fn startPointerResize(seat: *Seat, window: *Window, edges: river.WindowV1.Edges) void {
    if (seat.op != .none) return;
    seat.focusWindow(window, true);
    const prev_local = window.localBox();
    window.setFloating(true);
    if (window.float_geo == null and window.width > 0 and window.height > 0) {
        window.x = prev_local.x;
        window.y = prev_local.y;
        window.float_geo = .{
            .x = prev_local.x,
            .y = prev_local.y,
            .width = window.width,
            .height = window.height,
        };
        window.position_initialized = true;
    }
    window.size_enforce = .idle;
    window.obj.informResizeStart();
    seat.obj.opStartPointer();
    seat.op = .{ .resize = .{
        .window = window,
        .start_x = window.x,
        .start_y = window.y,
        .start_w = @max(1, window.width),
        .start_h = @max(1, window.height),
        .edges = edges,
    } };
    seat.op_dx = 0;
    seat.op_dy = 0;
}

pub fn startTiledMove(seat: *Seat, window: *Window) void {
    if (seat.op != .none) return;
    seat.focusWindow(window, true);
    seat.obj.opStartPointer();
    seat.op = .{ .tiled_move = .{
        .window = window,
        .start_px = seat.pointer_x,
        .start_py = seat.pointer_y,
    } };
    seat.op_dx = 0;
    seat.op_dy = 0;
}

pub fn startTiledResize(seat: *Seat, window: *Window) void {
    if (seat.op != .none) return;
    const out = window.output orelse return;
    seat.focusWindow(window, true);

    // Check if window is in the secondary stack and there are >= 2 secondary windows.
    var idx: usize = 0;
    var win_slot: ?usize = null;
    var it = out.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.isVisible() or w.floating or w.fullscreen) continue;
        if (w == window) win_slot = idx;
        idx += 1;
    }
    const mc: usize = @min(@max(1, out.layout_cfg.main_count), idx);
    const sec_count = idx -| mc;
    const in_secondary = if (win_slot) |s| s >= mc else false;

    seat.obj.opStartPointer();
    seat.op = .{ .tiled_resize = .{
        .window = window,
        .output = out,
        .start_main_ratio = out.layout_cfg.main_ratio,
        .start_stack_ratio = out.layout_cfg.stack_ratio,
        .adjust_stack = in_secondary and sec_count >= 2,
    } };
    seat.op_dx = 0;
    seat.op_dy = 0;
}

pub fn cancelOpForWindow(seat: *Seat, window: *Window) void {
    switch (seat.op) {
        .none => {},
        .move => |m| if (m.window == window) {
            seat.obj.opEnd();
            seat.op = .none;
        },
        .resize => |r| if (r.window == window) {
            seat.obj.opEnd();
            seat.op = .none;
        },
        .tiled_move => |m| if (m.window == window) {
            seat.obj.opEnd();
            seat.op = .none;
        },
        .tiled_resize => |r| if (r.window == window) {
            seat.obj.opEnd();
            seat.op = .none;
        },
    }
}

pub fn cancelOpForOutput(seat: *Seat, output: *Output) void {
    switch (seat.op) {
        .tiled_resize => |r| if (r.output == output) {
            seat.obj.opEnd();
            seat.op = .none;
        },
        else => {},
    }
}

pub fn manage(seat: *Seat) void {
    if (seat.xcursor_applied != seat.wm.xcursor_generation) {
        seat.xcursor_applied = seat.wm.xcursor_generation;
        if (seat.wm.xcursor_theme) |theme| {
            if (seat.wm.wm_version >= 2) {
                seat.obj.setXcursorTheme(theme.ptr, seat.wm.xcursor_size);
            }
        }
    }

    if (seat.focused_output == null) {
        seat.focusOutput(seat.wm.outputs.first(), true);
    }

    // Focus-follows-cursor (including moving pointer onto an empty output)
    if (seat.op == .none and seat.wm.focus_follows_cursor != .disabled) {
        if (seat.hovered) |hov| {
            const should_focus = switch (seat.wm.focus_follows_cursor) {
                .disabled => false,
                .normal => seat.hover_changed,
                .always => seat.hover_changed or seat.pointer_moved,
            };
            if (should_focus) {
                seat.focusWindow(hov, true);
            }
        } else if (seat.hover_changed or seat.pointer_moved) {
            if (seat.wm.outputAt(seat.pointer_x, seat.pointer_y)) |ptr_out| {
                if (ptr_out != seat.focused_output) {
                    seat.focusOutput(ptr_out, true);
                    seat.focusWindow(null, true);
                }
            }
        }
    }
    seat.hover_changed = false;
    seat.pointer_moved = false;

    if (seat.interacted) |w| {
        seat.interacted = null;
        seat.focusWindow(w, true);
    }

    // Execute triggered key bindings
    if (seat.pending_key_defs.items.len > 0) {
        const indices = seat.wm.gpa.dupe(usize, seat.pending_key_defs.items) catch &.{};
        defer if (indices.len > 0) seat.wm.gpa.free(indices);
        seat.pending_key_defs.clearRetainingCapacity();

        for (indices) |idx| {
            if (idx < seat.wm.key_bindings.items.len) {
                const cmd = seat.wm.key_bindings.items[idx].cmd;
                var out_msg: ?[]u8 = null;
                command.run(seat.wm, seat, cmd, &out_msg) catch |err| {
                    std.log.warn("keybinding command failed: {s}", .{command.errToMsg(err)});
                };
                if (out_msg) |m| seat.wm.gpa.free(m);
            }
        }
    }

    // Execute triggered pointer bindings
    if (seat.pending_ptr_defs.items.len > 0) {
        const indices = seat.wm.gpa.dupe(usize, seat.pending_ptr_defs.items) catch &.{};
        defer if (indices.len > 0) seat.wm.gpa.free(indices);
        seat.pending_ptr_defs.clearRetainingCapacity();

        for (indices) |idx| {
            if (idx < seat.wm.pointer_bindings.items.len) {
                const cmd = seat.wm.pointer_bindings.items[idx].cmd;
                if (cmd.len > 0 and mem.eql(u8, cmd[0], "move-view")) {
                    if (seat.hovered) |w| {
                        if (w.floating) {
                            seat.startPointerMove(w);
                        } else if (!w.fullscreen) {
                            seat.startTiledMove(w);
                        }
                    }
                } else if (cmd.len > 0 and mem.eql(u8, cmd[0], "resize-view")) {
                    if (seat.hovered) |w| {
                        if (w.floating) {
                            seat.startPointerResize(w, .{ .right = true, .bottom = true });
                        } else if (!w.fullscreen) {
                            seat.startTiledResize(w);
                        }
                    }
                } else {
                    var out_msg: ?[]u8 = null;
                    command.run(seat.wm, seat, cmd, &out_msg) catch |err| {
                        std.log.warn("pointer command failed: {s}", .{command.errToMsg(err)});
                    };
                    if (out_msg) |m| seat.wm.gpa.free(m);
                }
            }
        }
    }

    // Update interactive pointer op
    switch (seat.op) {
        .none => {},
        .move => |m| {
            const gx = m.start_gx + seat.op_dx;
            const gy = m.start_gy + seat.op_dy;
            if (m.window.output) |cur_out| {
                const u = cur_out.usableArea();
                m.window.x = gx - u.x;
                m.window.y = gy - u.y;
                if (m.window.float_geo) |*fg| {
                    fg.x = m.window.x;
                    fg.y = m.window.y;
                }
            }
            if (seat.op_release) {
                seat.obj.opEnd();
                seat.op = .none;
                const w_box = m.window.localBox();
                const cx = gx + @divTrunc(w_box.width, 2);
                const cy = gy + @divTrunc(w_box.height, 2);

                // Resolve destination: window center -> live pointer output -> nearest output.
                // Prevents mismatched-resolution dead zones from stranding windows off-screen.
                const center_out = seat.wm.outputAt(cx, cy);
                const ptr_out = seat.wm.outputAt(seat.pointer_x, seat.pointer_y);
                const dest = center_out orelse ptr_out orelse seat.wm.nearestOutput(cx, cy) orelse m.window.output;
                if (dest) |d| {
                    const dest_usable = d.usableArea();
                    const local_x = gx - dest_usable.x;
                    const local_y = gy - dest_usable.y;
                    m.window.x = local_x;
                    m.window.y = local_y;
                    if (m.window.float_geo) |*fg| {
                        fg.x = local_x;
                        fg.y = local_y;
                    } else if (m.window.width > 0 and m.window.height > 0) {
                        m.window.float_geo = .{
                            .x = local_x,
                            .y = local_y,
                            .width = m.window.width,
                            .height = m.window.height,
                        };
                    }
                    m.window.position_initialized = true;

                    if (d != m.window.output) {
                        m.window.moveToOutput(d, .{
                            .tag_policy = .adopt_dest,
                            .clear_former = true,
                        });
                        seat.focusWindow(m.window, true);
                    } else if (center_out == null) {
                        // Released in dead zone / past monitor edge: pull completely back on-screen.
                        m.window.clampFloatingToOutput();
                    } else {
                        m.window.clampFloatingVisible();
                    }
                }
            }
        },
        .resize => |r| {
            if (seat.op_release) {
                r.window.obj.informResizeEnd();
                seat.obj.opEnd();
                seat.op = .none;
                r.window.clampFloatingVisible();
            } else {
                var w = r.start_w;
                var h = r.start_h;
                if (r.edges.left) w -= seat.op_dx;
                if (r.edges.right) w += seat.op_dx;
                if (r.edges.top) h -= seat.op_dy;
                if (r.edges.bottom) h += seat.op_dy;
                w = @max(50, w);
                h = @max(50, h);
                if (r.window.float_geo) |*fg| {
                    fg.width = w;
                    fg.height = h;
                }
                r.window.proposeDimensions(w, h);
            }
        },
        .tiled_move => |m| {
            const px = m.start_px + seat.op_dx;
            const py = m.start_py + seat.op_dy;
            if (seat.wm.outputAt(px, py)) |dest| {
                if (dest != m.window.output) {
                    m.window.moveToOutput(dest, .{
                        .tag_policy = .adopt_dest,
                        .clear_former = true,
                    });
                    seat.focusWindow(m.window, true);
                }
            }
            if (m.window.output) |out| {
                var it = out.wm_stack.iterator(.forward);
                while (it.next()) |cand| {
                    if (cand == m.window or !cand.isVisible() or cand.floating or cand.fullscreen) continue;
                    if (cand.globalBox().contains(px, py)) {
                        m.window.wm_stack_link.swapWith(&cand.wm_stack_link);
                        break;
                    }
                }
            }
            if (seat.op_release) {
                seat.obj.opEnd();
                seat.op = .none;
            }
        },
        .tiled_resize => |r| {
            if (seat.op_release) {
                seat.obj.opEnd();
                seat.op = .none;
            } else {
                const area = r.output.usableArea();
                const horiz = (r.output.layout_cfg.main_location == .left or r.output.layout_cfg.main_location == .right);
                const main_span: f64 = @floatFromInt(@max(1, if (horiz) area.width else area.height));
                const stack_span: f64 = @floatFromInt(@max(1, if (horiz) area.height else area.width));
                const main_delta: f64 = switch (r.output.layout_cfg.main_location) {
                    .left => @floatFromInt(seat.op_dx),
                    .right => @floatFromInt(-seat.op_dx),
                    .top => @floatFromInt(seat.op_dy),
                    .bottom => @floatFromInt(-seat.op_dy),
                };
                const stack_delta: f64 = @floatFromInt(if (horiz) seat.op_dy else seat.op_dx);

                const new_main = std.math.clamp(r.start_main_ratio + main_delta / main_span, 0.1, 0.9);
                r.output.layout_cfg.main_ratio = new_main;
                seat.wm.default_layout_cfg.main_ratio = new_main;

                if (r.adjust_stack) {
                    const new_stack = std.math.clamp(r.start_stack_ratio + stack_delta / stack_span, 0.1, 0.9);
                    r.output.layout_cfg.stack_ratio = new_stack;
                    seat.wm.default_layout_cfg.stack_ratio = new_stack;
                }
                seat.wm.layout_generation += 1;
            }
        },
    }
    seat.op_release = false;

    seat.syncBindings();
}

pub fn render(seat: *Seat) void {
    switch (seat.op) {
        .none, .tiled_move, .tiled_resize => {},
        .move => |m| {
            const gx = m.start_gx + seat.op_dx;
            const gy = m.start_gy + seat.op_dy;
            if (m.window.output) |out| {
                const u = out.usableArea();
                m.window.x = gx - u.x;
                m.window.y = gy - u.y;
            }
            if (m.window.clipped and seat.wm.wm_version >= 2) {
                m.window.obj.setClipBox(0, 0, 0, 0);
                m.window.clipped = false;
            }
            m.window.node.setPosition(gx, gy);
        },
        .resize => |r| {
            var nx = r.start_x;
            var ny = r.start_y;
            if (r.edges.left) nx += r.start_w - r.window.width;
            if (r.edges.top) ny += r.start_h - r.window.height;
            r.window.x = nx;
            r.window.y = ny;
            if (r.window.float_geo) |*fg| {
                fg.x = nx;
                fg.y = ny;
            }
            const u: Layout.Rect = if (r.window.output) |out| out.usableArea() else .{};
            r.window.node.setPosition(u.x + nx, u.y + ny);
        },
    }
}

fn listener(_: *river.SeatV1, event: river.SeatV1.Event, seat: *Seat) void {
    switch (event) {
        .removed => seat.removed = true,
        .pointer_enter => |ev| {
            seat.hovered = if (ev.window) |w| @ptrCast(@alignCast(w.getUserData())) else null;
            seat.hover_changed = true;
        },
        .pointer_leave => {
            seat.hovered = null;
            seat.hover_changed = true;
        },
        .pointer_position => |ev| {
            seat.pointer_x = ev.x;
            seat.pointer_y = ev.y;
            seat.pointer_moved = true;
        },
        .window_interaction => |ev| {
            seat.interacted = if (ev.window) |w| @ptrCast(@alignCast(w.getUserData())) else null;
        },
        .op_delta => |ev| {
            seat.op_dx = ev.dx;
            seat.op_dy = ev.dy;
        },
        .op_release => seat.op_release = true,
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
