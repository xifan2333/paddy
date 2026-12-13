const std = @import("std");
const fmt = std.fmt;
const math = std.math;
const mem = std.mem;
const wayland = @import("wayland");
const xkb = @import("xkbcommon");
const river = wayland.client.river;

const Layout = @import("Layout.zig");
const Output = @import("Output.zig");
const Rule = @import("Rule.zig");
const Seat = @import("Seat.zig");
const Status = @import("Status.zig");
const Window = @import("Window.zig");
const Wm = @import("Wm.zig");

pub const Error = error{
    NoCommand,
    UnknownCommand,
    NotEnoughArguments,
    TooManyArguments,
    UnknownOption,
    InvalidValue,
    InvalidDirection,
    InvalidRgba,
    InvalidKeysym,
    InvalidModifiers,
    InvalidButton,
    OutOfMemory,
};

const Handler = *const fn (*Wm, ?*Seat, []const []const u8, *?[]u8) Error!void;

const command_table = std.StaticStringMap(Handler).initComptime(.{
    // Window actions
    .{ "close", cmdClose },
    .{ "zoom", cmdZoom },
    .{ "toggle-float", cmdToggleFloat },
    .{ "toggle-floating-views", cmdToggleFloatingViews },
    .{ "toggle-fullscreen", cmdToggleFullscreen },
    .{ "focus-view", cmdFocusView },
    .{ "focus-window", cmdFocusWindow },
    .{ "list-windows", cmdListWindows },
    .{ "swap", cmdSwap },
    .{ "move", cmdMove },
    .{ "resize", cmdResize },
    .{ "snap", cmdSnap },
    .{ "default-attach-mode", cmdDefaultAttachMode },
    .{ "output-attach-mode", cmdOutputAttachMode },
    // Tag actions
    .{ "set-focused-tags", cmdSetFocusedTags },
    .{ "toggle-focused-tags", cmdToggleFocusedTags },
    .{ "set-view-tags", cmdSetViewTags },
    .{ "toggle-view-tags", cmdToggleViewTags },
    .{ "focus-previous-tags", cmdFocusPreviousTags },
    .{ "send-to-previous-tags", cmdSendToPreviousTags },
    .{ "spawn-tagmask", cmdSpawnTagmask },
    // Output actions
    .{ "focus-output", cmdFocusOutput },
    .{ "send-to-output", cmdSendToOutput },
    // Layout actions (rivertile canonical + paddy extensions)
    .{ "main-location", cmdMainLocation },
    .{ "main-count", cmdMainCount },
    .{ "main-ratio", cmdMainRatio },
    .{ "stack-ratio", cmdStackRatio },
    .{ "view-padding", cmdViewPadding },
    .{ "outer-padding", cmdOuterPadding },
    .{ "layout", cmdLayout },
    .{ "output-layout", cmdOutputLayout },
    .{ "layout-set", cmdLayoutSet },
    .{ "layout-timeout", cmdLayoutTimeout },
    // Modes & bindings
    .{ "declare-mode", cmdDeclareMode },
    .{ "enter-mode", cmdEnterMode },
    .{ "map", cmdMap },
    .{ "unmap", cmdUnmap },
    .{ "map-pointer", cmdMapPointer },
    .{ "unmap-pointer", cmdUnmapPointer },
    // Rules
    .{ "rule-add", cmdRuleAdd },
    .{ "rule-del", cmdRuleDel },
    .{ "list-rules", cmdListRules },
    // Appearance & policies
    .{ "border-width", cmdBorderWidth },
    .{ "border-color-focused", cmdBorderColorFocused },
    .{ "border-color-unfocused", cmdBorderColorUnfocused },
    .{ "border-color-urgent", cmdBorderColorUrgent },
    .{ "focus-follows-cursor", cmdFocusFollowsCursor },
    .{ "set-cursor-warp", cmdSetCursorWarp },
    .{ "xcursor-theme", cmdXcursorTheme },
    // System
    .{ "spawn", cmdSpawn },
    .{ "reload", cmdReload },
    .{ "exit", cmdExit },
    .{ "ping", cmdPing },
    .{ "status", cmdStatus },
});

pub fn run(wm: *Wm, seat: ?*Seat, args: []const []const u8, out: *?[]u8) Error!void {
    if (args.len == 0) return Error.NoCommand;
    const handler = command_table.get(args[0]) orelse return Error.UnknownCommand;
    try handler(wm, seat, args, out);
}

pub fn errToMsg(err: Error) []const u8 {
    return switch (err) {
        Error.NoCommand => "no command given",
        Error.UnknownCommand => "unknown command",
        Error.NotEnoughArguments => "not enough arguments",
        Error.TooManyArguments => "too many arguments",
        Error.UnknownOption => "unknown option",
        Error.InvalidValue => "invalid value",
        Error.InvalidDirection => "invalid direction",
        Error.InvalidRgba => "invalid color (expected #RRGGBB, 0xRRGGBB, #RRGGBBAA or 0xRRGGBBAA)",
        Error.InvalidKeysym => "invalid keysym",
        Error.InvalidModifiers => "invalid modifiers",
        Error.InvalidButton => "invalid pointer button",
        Error.OutOfMemory => "out of memory",
    };
}

// ============================================================================
// Parsing helpers
// ============================================================================

pub fn parseRgba(raw: []const u8) Error![4]u32 {
    var s = raw;
    if (mem.startsWith(u8, s, "#")) {
        s = s[1..];
    } else if (mem.startsWith(u8, s, "0x") or mem.startsWith(u8, s, "0X")) {
        s = s[2..];
    }
    if (s.len != 6 and s.len != 8) return Error.InvalidRgba;

    const r8 = fmt.parseInt(u8, s[0..2], 16) catch return Error.InvalidRgba;
    const g8 = fmt.parseInt(u8, s[2..4], 16) catch return Error.InvalidRgba;
    const b8 = fmt.parseInt(u8, s[4..6], 16) catch return Error.InvalidRgba;
    const a8: u8 = if (s.len == 8)
        fmt.parseInt(u8, s[6..8], 16) catch return Error.InvalidRgba
    else
        0xff;

    // Premultiplied 32-bit RGBA channels (0x00000000..0xffffffff).
    const a_scale: u64 = @as(u64, a8) * 0x01010101;
    const scale = struct {
        fn ch(v: u8, alpha: u8) u32 {
            const premul: u64 = (@as(u64, v) * @as(u64, alpha) + 127) / 255;
            return @intCast(premul * 0x01010101);
        }
    }.ch;
    return .{ scale(r8, a8), scale(g8, a8), scale(b8, a8), @intCast(a_scale) };
}

pub fn parseModifiers(raw: []const u8) Error!river.SeatV1.Modifiers {
    var mods: river.SeatV1.Modifiers = .{};
    if (std.ascii.eqlIgnoreCase(raw, "none") or raw.len == 0) return mods;

    var it = mem.splitScalar(u8, raw, '+');
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, "shift")) {
            mods.shift = true;
        } else if (std.ascii.eqlIgnoreCase(part, "ctrl") or std.ascii.eqlIgnoreCase(part, "control")) {
            mods.ctrl = true;
        } else if (std.ascii.eqlIgnoreCase(part, "alt") or std.ascii.eqlIgnoreCase(part, "mod1")) {
            mods.mod1 = true;
        } else if (std.ascii.eqlIgnoreCase(part, "mod3")) {
            mods.mod3 = true;
        } else if (std.ascii.eqlIgnoreCase(part, "super") or std.ascii.eqlIgnoreCase(part, "mod4") or std.ascii.eqlIgnoreCase(part, "logo")) {
            mods.mod4 = true;
        } else if (std.ascii.eqlIgnoreCase(part, "mod5")) {
            mods.mod5 = true;
        } else if (std.ascii.eqlIgnoreCase(part, "none")) {
            // no-op
        } else {
            return Error.InvalidModifiers;
        }
    }
    return mods;
}

pub fn parseKeysym(gpa: mem.Allocator, name: []const u8) Error!u32 {
    const z = try gpa.dupeSentinel(u8, name, 0);
    defer gpa.free(z);
    const ks = xkb.Keysym.fromName(z, .case_insensitive);
    if (ks == .NoSymbol) return Error.InvalidKeysym;
    return @backingInt(ks);
}

pub fn parseButton(name: []const u8) Error!u32 {
    if (mem.eql(u8, name, "BTN_LEFT") or std.ascii.eqlIgnoreCase(name, "left")) return 0x110;
    if (mem.eql(u8, name, "BTN_RIGHT") or std.ascii.eqlIgnoreCase(name, "right")) return 0x111;
    if (mem.eql(u8, name, "BTN_MIDDLE") or std.ascii.eqlIgnoreCase(name, "middle")) return 0x112;
    if (mem.eql(u8, name, "BTN_SIDE") or std.ascii.eqlIgnoreCase(name, "side")) return 0x113;
    if (mem.eql(u8, name, "BTN_EXTRA") or std.ascii.eqlIgnoreCase(name, "extra")) return 0x114;
    return fmt.parseInt(u32, name, 0) catch Error.InvalidButton;
}

fn parseAttachMode(args: []const []const u8) Error!Output.AttachMode {
    if (args.len == 0) return Error.NotEnoughArguments;
    if (mem.eql(u8, args[0], "top")) return .top;
    if (mem.eql(u8, args[0], "bottom")) return .bottom;
    if (mem.eql(u8, args[0], "above")) return .above;
    if (mem.eql(u8, args[0], "below")) return .below;
    if (mem.eql(u8, args[0], "after")) {
        if (args.len < 2) return Error.NotEnoughArguments;
        const n = fmt.parseInt(u32, args[1], 10) catch return Error.InvalidValue;
        return .{ .after = n };
    }
    return Error.InvalidValue;
}

fn targetOutput(wm: *Wm, seat: ?*Seat) ?*Output {
    if (seat) |s| {
        if (s.focused_output) |o| return o;
    }
    return wm.outputs.first();
}

// ============================================================================
// Window commands
// ============================================================================

fn cmdClose(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const s = seat orelse return;
    if (s.focused) |w| w.pending_close = true;
}

fn cmdZoom(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const s = seat orelse return;
    const out = s.focused_output orelse return;
    const focused = s.focused orelse return;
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
    s.focusWindow(target, false);
}

fn cmdToggleFloat(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const s = seat orelse return;
    if (s.focused) |w| w.setFloating(!w.floating);
}

fn cmdToggleFloatingViews(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const out = targetOutput(wm, seat) orelse return;

    var has_visible_floating = false;
    var has_hidden_floating = false;
    var it = out.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (w.closed or !w.isCollapsible()) continue;
        if ((w.tags & out.tags) == 0) continue;
        if ((w.tags & out.floating_hidden_tags) != 0) {
            has_hidden_floating = true;
        } else {
            has_visible_floating = true;
        }
    }

    if (has_visible_floating) {
        out.floating_hidden_tags |= out.tags;
        if (seat) |s| {
            // Transfer focus to a visible tiled window if focused was collapsed.
            if (s.focused) |f| {
                if (!f.isVisible()) s.focusWindow(null, false);
            }
        }
    } else if (has_hidden_floating) {
        out.floating_hidden_tags &= ~out.tags;
        // Focus topmost restored workspace floating window.
        if (seat) |s| {
            var fit = out.focus_stack.iterator(.forward);
            while (fit.next()) |w| {
                if (w.isCollapsible() and w.isVisible()) {
                    s.focusWindow(w, false);
                    break;
                }
            }
        }
    }
}

fn cmdToggleFullscreen(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const s = seat orelse return;
    if (s.focused) |w| w.setFullscreen(!w.fullscreen, w.output);
}

const NavDir = enum { next, previous, left, right, up, down };

fn parseNavDir(s: []const u8) Error!NavDir {
    if (mem.eql(u8, s, "next")) return .next;
    if (mem.eql(u8, s, "previous") or mem.eql(u8, s, "prev")) return .previous;
    if (mem.eql(u8, s, "left")) return .left;
    if (mem.eql(u8, s, "right")) return .right;
    if (mem.eql(u8, s, "up")) return .up;
    if (mem.eql(u8, s, "down")) return .down;
    return Error.InvalidDirection;
}

fn findNeighborWindow(wm: *Wm, out: *Output, cur: *Window, dir: NavDir, skip_floating: bool) ?*Window {
    var visible: std.ArrayList(*Window) = .empty;
    defer visible.deinit(wm.gpa);

    var it = out.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.isVisible()) continue;
        if (skip_floating and w.floating) continue;
        visible.append(wm.gpa, w) catch return null;
    }
    if (visible.items.len <= 1) return null;

    switch (dir) {
        .next, .previous => {
            const idx = mem.indexOfScalar(*Window, visible.items, cur) orelse return visible.items[0];
            const next_idx = if (dir == .next)
                (idx + 1) % visible.items.len
            else
                (idx + visible.items.len - 1) % visible.items.len;
            return visible.items[next_idx];
        },
        .left, .right, .up, .down => {
            const cb = cur.currentBox();
            const cx = cb.x + @divTrunc(cb.width, 2);
            const cy = cb.y + @divTrunc(cb.height, 2);
            var best: ?*Window = null;
            var best_dist: i64 = math.maxInt(i64);
            for (visible.items) |cand| {
                if (cand == cur) continue;
                const b = cand.currentBox();
                const bx = b.x + @divTrunc(b.width, 2);
                const by = b.y + @divTrunc(b.height, 2);
                const dx: i64 = bx - cx;
                const dy: i64 = by - cy;
                const ok = switch (dir) {
                    .left => dx < 0,
                    .right => dx > 0,
                    .up => dy < 0,
                    .down => dy > 0,
                    else => unreachable,
                };
                if (!ok) continue;
                const primary: i64 = switch (dir) {
                    .left, .right => @intCast(@abs(dx)),
                    .up, .down => @intCast(@abs(dy)),
                    else => unreachable,
                };
                const secondary: i64 = switch (dir) {
                    .left, .right => @intCast(@abs(dy)),
                    .up, .down => @intCast(@abs(dx)),
                    else => unreachable,
                };
                const score = primary * primary + secondary * secondary * 4;
                if (score < best_dist) {
                    best_dist = score;
                    best = cand;
                }
            }
            return best;
        },
    }
}

fn cmdFocusView(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var skip_floating = false;
    var idx: usize = 1;
    if (idx < args.len and mem.eql(u8, args[idx], "-skip-floating")) {
        skip_floating = true;
        idx += 1;
    }
    if (idx >= args.len) return Error.NotEnoughArguments;
    if (idx + 1 < args.len) return Error.TooManyArguments;

    const dir = try parseNavDir(args[idx]);
    const s = seat orelse return;
    const out = s.focused_output orelse return;
    const cur = s.focused orelse {
        s.focusWindow(out.topVisibleWindow(), false);
        return;
    };
    if (findNeighborWindow(wm, out, cur, dir, skip_floating)) |target| {
        s.focusWindow(target, false);
    }
}

fn cmdListWindows(wm: *Wm, _: ?*Seat, args: []const []const u8, out: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    out.* = try Status.formatWindowList(wm.gpa, wm);
}

fn cmdFocusWindow(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;

    const query = args[1];
    const parsed_id = fmt.parseInt(u32, query, 10) catch null;

    var found: ?*Window = null;
    var wit = wm.windows.iterator(.forward);
    while (wit.next()) |w| {
        if (w.closed) continue;
        if (w.identifier) |ident| {
            if (mem.eql(u8, ident, query)) {
                found = w;
                break;
            }
        }
        if (parsed_id) |pid| {
            if (w.id == pid) {
                found = w;
                break;
            }
        }
    }

    const target = found orelse return Error.InvalidValue;
    if (target.output) |out| {
        // Ensure target window's tag is visible on its output.
        if ((target.tags & out.tags) == 0 and target.tags != 0) {
            if ((target.tags & Window.TAG_SCRATCHPAD) != 0) {
                out.tags |= Window.TAG_SCRATCHPAD;
            } else {
                const lowest_bit: u32 = target.tags & (~target.tags +% 1);
                if (lowest_bit != 0) {
                    out.previous_tags = out.tags;
                    out.tags = lowest_bit;
                }
            }
        }
        if (target.isCollapsible()) {
            out.floating_hidden_tags &= ~target.tags;
        }
    }
    if (seat) |s| s.focusWindow(target, false);
}

fn swapWmStackLinks(a: *Window, b: *Window) void {
    if (a == b) return;
    a.wm_stack_link.swapWith(&b.wm_stack_link);
}

fn cmdSwap(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;

    const dir = try parseNavDir(args[1]);
    const s = seat orelse return;
    const out = s.focused_output orelse return;
    const cur = s.focused orelse return;
    if (cur.floating) return;
    if (findNeighborWindow(wm, out, cur, dir, true)) |target| {
        swapWmStackLinks(cur, target);
    }
}

fn cmdMove(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 3) return Error.NotEnoughArguments;
    if (args.len > 3) return Error.TooManyArguments;

    const delta = fmt.parseInt(i32, args[2], 10) catch return Error.InvalidValue;
    const s = seat orelse return;
    const w = s.focused orelse return;

    if (mem.eql(u8, args[1], "left")) {
        w.moveFloating(-delta, 0);
    } else if (mem.eql(u8, args[1], "right")) {
        w.moveFloating(delta, 0);
    } else if (mem.eql(u8, args[1], "up")) {
        w.moveFloating(0, -delta);
    } else if (mem.eql(u8, args[1], "down")) {
        w.moveFloating(0, delta);
    } else {
        return Error.InvalidDirection;
    }
}

fn cmdResize(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 3) return Error.NotEnoughArguments;
    if (args.len > 3) return Error.TooManyArguments;

    const delta = fmt.parseInt(i32, args[2], 10) catch return Error.InvalidValue;
    const s = seat orelse return;
    const w = s.focused orelse return;

    const horiz = if (mem.eql(u8, args[1], "horizontal"))
        true
    else if (mem.eql(u8, args[1], "vertical"))
        false
    else
        return Error.InvalidValue;

    if (w.floating) {
        if (horiz) w.resizeFloating(delta, 0) else w.resizeFloating(0, delta);
    } else if (w.output) |out| {
        const area = out.usableArea();
        const span: f64 = @floatFromInt(@max(1, if (horiz) area.width else area.height));
        const step = @as(f64, @floatFromInt(delta)) / span;
        if (horiz) {
            out.layout_cfg.main_ratio = math.clamp(out.layout_cfg.main_ratio + step, 0.1, 0.9);
            wm.default_layout_cfg.main_ratio = out.layout_cfg.main_ratio;
        } else {
            out.layout_cfg.stack_ratio = math.clamp(out.layout_cfg.stack_ratio + step, 0.1, 0.9);
            wm.default_layout_cfg.stack_ratio = out.layout_cfg.stack_ratio;
        }
        wm.layout_generation += 1;
    }
}

fn cmdSnap(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;

    const s = seat orelse return;
    const w = s.focused orelse return;
    if (mem.eql(u8, args[1], "left")) {
        w.snap(.left);
    } else if (mem.eql(u8, args[1], "right")) {
        w.snap(.right);
    } else if (mem.eql(u8, args[1], "up")) {
        w.snap(.up);
    } else if (mem.eql(u8, args[1], "down")) {
        w.snap(.down);
    } else {
        return Error.InvalidDirection;
    }
}

fn cmdDefaultAttachMode(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    wm.default_attach_mode = try parseAttachMode(args[1..]);
}

fn cmdOutputAttachMode(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    const mode = try parseAttachMode(args[1..]);
    if (targetOutput(wm, seat)) |out| out.attach_mode = mode;
}

// ============================================================================
// Tag commands
// ============================================================================

fn cmdSetFocusedTags(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const mask = fmt.parseInt(u32, args[1], 0) catch return Error.InvalidValue;
    if (mask == 0) return Error.InvalidValue;
    if (targetOutput(wm, seat)) |out| {
        if (out.tags != mask) {
            out.previous_tags = out.tags;
            out.tags = mask;
        }
    } else {
        wm.fallback_tags = mask;
    }
}

fn cmdToggleFocusedTags(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const mask = fmt.parseInt(u32, args[1], 0) catch return Error.InvalidValue;
    if (targetOutput(wm, seat)) |out| {
        const next = out.tags ^ mask;
        if (next != 0) {
            out.previous_tags = out.tags;
            out.tags = next;
        }
    }
}

fn cmdSetViewTags(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const mask = fmt.parseInt(u32, args[1], 0) catch return Error.InvalidValue;
    if (mask == 0) return Error.InvalidValue;
    const s = seat orelse return;
    if (s.focused) |w| w.tags = mask;
}

fn cmdToggleViewTags(_: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const mask = fmt.parseInt(u32, args[1], 0) catch return Error.InvalidValue;
    const s = seat orelse return;
    if (s.focused) |w| {
        const next = w.tags ^ mask;
        if (next != 0) w.tags = next;
    }
}

fn cmdFocusPreviousTags(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    if (targetOutput(wm, seat)) |out| {
        const tmp = out.tags;
        out.tags = out.previous_tags;
        out.previous_tags = tmp;
    }
}

fn cmdSendToPreviousTags(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    const s = seat orelse return;
    const out = targetOutput(wm, seat) orelse return;
    if (s.focused) |w| {
        if (out.previous_tags != 0) w.tags = out.previous_tags;
    }
}

fn cmdSpawnTagmask(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    wm.spawn_tagmask = fmt.parseInt(u32, args[1], 0) catch return Error.InvalidValue;
}

// ============================================================================
// Output commands
// ============================================================================

fn findOutputTarget(wm: *Wm, cur: *Output, indicator: []const u8) Error!?*Output {
    if (wm.findOutputByName(indicator)) |o| return o;

    const dir = parseNavDir(indicator) catch return Error.InvalidDirection;
    var list: std.ArrayList(*Output) = .empty;
    defer list.deinit(wm.gpa);
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| {
        if (!o.removed) list.append(wm.gpa, o) catch return Error.OutOfMemory;
    }
    if (list.items.len <= 1) return null;

    switch (dir) {
        .next, .previous => {
            const idx = mem.indexOfScalar(*Output, list.items, cur) orelse return list.items[0];
            const next_idx = if (dir == .next)
                (idx + 1) % list.items.len
            else
                (idx + list.items.len - 1) % list.items.len;
            return list.items[next_idx];
        },
        .left, .right, .up, .down => {
            const cx = cur.x + @divTrunc(cur.width, 2);
            const cy = cur.y + @divTrunc(cur.height, 2);
            var best: ?*Output = null;
            var best_dist: i64 = math.maxInt(i64);
            for (list.items) |o| {
                if (o == cur) continue;
                const dx: i64 = (o.x + @divTrunc(o.width, 2)) - cx;
                const dy: i64 = (o.y + @divTrunc(o.height, 2)) - cy;
                const ok = switch (dir) {
                    .left => dx < 0,
                    .right => dx > 0,
                    .up => dy < 0,
                    .down => dy > 0,
                    else => unreachable,
                };
                if (!ok) continue;
                const d = dx * dx + dy * dy;
                if (d < best_dist) {
                    best_dist = d;
                    best = o;
                }
            }
            return best;
        },
    }
}

fn cmdFocusOutput(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const s = seat orelse return;
    const cur = s.focused_output orelse wm.outputs.first() orelse return;
    if (try findOutputTarget(wm, cur, args[1])) |dest| {
        s.focusOutput(dest, false);
        s.focusWindow(null, false);
    }
}

fn cmdSendToOutput(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var current_tags = false;
    var idx: usize = 1;
    if (idx < args.len and mem.eql(u8, args[idx], "-current-tags")) {
        current_tags = true;
        idx += 1;
    }
    if (idx >= args.len) return Error.NotEnoughArguments;
    if (idx + 1 < args.len) return Error.TooManyArguments;

    const s = seat orelse return;
    const w = s.focused orelse return;
    const cur = w.output orelse s.focused_output orelse return;
    if (try findOutputTarget(wm, cur, args[idx])) |dest| {
        if (dest == cur) return;
        w.migrateFloatingGeometry(cur.usableArea(), dest.usableArea());
        if (current_tags) w.tags = dest.tags;
        dest.attachWindow(w, dest.effectiveAttachMode(), null);
        s.focusWindow(null, false);
    }
}

// ============================================================================
// Layout commands
// ============================================================================

fn cmdMainLocation(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const loc: Layout.MainLocation = if (mem.eql(u8, args[1], "left"))
        .left
    else if (mem.eql(u8, args[1], "right"))
        .right
    else if (mem.eql(u8, args[1], "top"))
        .top
    else if (mem.eql(u8, args[1], "bottom"))
        .bottom
    else
        return Error.InvalidValue;

    wm.default_layout_cfg.main_location = loc;
    if (targetOutput(wm, seat)) |out| out.layout_cfg.main_location = loc;
    wm.layout_generation += 1;
}

fn cmdMainCount(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const raw = args[1];
    if (raw.len == 0) return Error.InvalidValue;
    const delta = fmt.parseInt(i32, raw, 10) catch return Error.InvalidValue;
    const is_rel = (raw[0] == '+' or raw[0] == '-');

    const apply = struct {
        fn update(cur: *u32, val: i32, rel: bool) void {
            const next: i32 = if (rel) @as(i32, @intCast(cur.*)) + val else val;
            cur.* = @intCast(@max(1, next));
        }
    }.update;

    if (targetOutput(wm, seat)) |out| {
        apply(&out.layout_cfg.main_count, delta, is_rel);
        wm.default_layout_cfg.main_count = out.layout_cfg.main_count;
    } else {
        apply(&wm.default_layout_cfg.main_count, delta, is_rel);
    }
    wm.layout_generation += 1;
}

fn cmdMainRatio(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const raw = args[1];
    if (raw.len == 0) return Error.InvalidValue;
    const val = fmt.parseFloat(f64, raw) catch return Error.InvalidValue;
    if (!math.isFinite(val)) return Error.InvalidValue;
    const is_rel = (raw[0] == '+' or raw[0] == '-');

    if (targetOutput(wm, seat)) |out| {
        const next = if (is_rel) out.layout_cfg.main_ratio + val else val;
        out.layout_cfg.main_ratio = math.clamp(next, 0.1, 0.9);
        wm.default_layout_cfg.main_ratio = out.layout_cfg.main_ratio;
    } else {
        const next = if (is_rel) wm.default_layout_cfg.main_ratio + val else val;
        wm.default_layout_cfg.main_ratio = math.clamp(next, 0.1, 0.9);
    }
    wm.layout_generation += 1;
}

fn cmdStackRatio(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const raw = args[1];
    if (raw.len == 0) return Error.InvalidValue;
    const val = fmt.parseFloat(f64, raw) catch return Error.InvalidValue;
    if (!math.isFinite(val)) return Error.InvalidValue;
    const is_rel = (raw[0] == '+' or raw[0] == '-');

    if (targetOutput(wm, seat)) |out| {
        const next = if (is_rel) out.layout_cfg.stack_ratio + val else val;
        out.layout_cfg.stack_ratio = math.clamp(next, 0.1, 0.9);
        wm.default_layout_cfg.stack_ratio = out.layout_cfg.stack_ratio;
    } else {
        const next = if (is_rel) wm.default_layout_cfg.stack_ratio + val else val;
        wm.default_layout_cfg.stack_ratio = math.clamp(next, 0.1, 0.9);
    }
    wm.layout_generation += 1;
}

fn cmdViewPadding(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const v = fmt.parseInt(i32, args[1], 10) catch return Error.InvalidValue;
    if (v < 0) return Error.InvalidValue;
    wm.default_layout_cfg.view_padding = v;
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| o.layout_cfg.view_padding = v;
    wm.layout_generation += 1;
}

fn cmdOuterPadding(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const v = fmt.parseInt(i32, args[1], 10) catch return Error.InvalidValue;
    if (v < 0) return Error.InvalidValue;
    wm.default_layout_cfg.outer_padding = v;
    var it = wm.outputs.iterator(.forward);
    while (it.next()) |o| o.layout_cfg.outer_padding = v;
    wm.layout_generation += 1;
}

fn cmdLayout(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    if (wm.default_layout_script) |old| wm.gpa.free(old);
    if (mem.eql(u8, args[1], "builtin") or mem.eql(u8, args[1], "master-stack") or args[1].len == 0) {
        wm.default_layout_script = null;
    } else {
        wm.default_layout_script = try wm.gpa.dupe(u8, args[1]);
    }
    wm.layout_generation += 1;
}

fn cmdOutputLayout(wm: *Wm, seat: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const out = targetOutput(wm, seat) orelse return;
    if (out.layout_script) |old| wm.gpa.free(old);
    if (mem.eql(u8, args[1], "builtin") or mem.eql(u8, args[1], "default") or args[1].len == 0) {
        out.layout_script = null;
    } else {
        out.layout_script = try wm.gpa.dupe(u8, args[1]);
    }
    out.cache_valid = false;
    wm.layout_generation += 1;
}

fn cmdLayoutSet(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 3) return Error.NotEnoughArguments;
    if (args.len > 3) return Error.TooManyArguments;
    const key = args[1];
    const raw = args[2];
    if (key.len == 0 or raw.len == 0) return Error.InvalidValue;

    for (wm.layout_params.items) |*p| {
        if (mem.eql(u8, p.key, key)) {
            const new_val = if (raw[0] == '+' or raw[0] == '-') blk: {
                const cur = fmt.parseInt(i64, p.value, 10) catch return Error.InvalidValue;
                const delta = fmt.parseInt(i64, raw, 10) catch return Error.InvalidValue;
                break :blk try fmt.allocPrint(wm.gpa, "{d}", .{cur + delta});
            } else try wm.gpa.dupe(u8, raw);
            wm.gpa.free(p.value);
            p.value = new_val;
            wm.layout_generation += 1;
            return;
        }
    }

    const k_dup = try wm.gpa.dupe(u8, key);
    errdefer wm.gpa.free(k_dup);
    const v_dup = try wm.gpa.dupe(u8, raw);
    try wm.layout_params.append(wm.gpa, .{ .key = k_dup, .value = v_dup });
    wm.layout_generation += 1;
}

fn cmdLayoutTimeout(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const ms = fmt.parseInt(i32, args[1], 10) catch return Error.InvalidValue;
    if (ms < 5 or ms > 5000) return Error.InvalidValue;
    wm.layout_timeout_ms = ms;
}

// ============================================================================
// Modes & bindings commands
// ============================================================================

fn cmdDeclareMode(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    try wm.declareMode(args[1]);
}

fn cmdEnterMode(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    wm.enterMode(args[1]) catch |err| switch (err) {
        error.InvalidValue => return Error.InvalidValue,
        error.OutOfMemory => return Error.OutOfMemory,
    };
}

fn dupeTokens(gpa: mem.Allocator, slice: []const []const u8) Error![][]u8 {
    var out = try gpa.alloc([]u8, slice.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |t| gpa.free(t);
        gpa.free(out);
    }
    for (slice, 0..) |tok, i| {
        out[i] = try gpa.dupe(u8, tok);
        filled = i + 1;
    }
    return out;
}

fn cmdMap(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var idx: usize = 1;
    var release = false;
    var layout_override: ?u32 = null;

    while (idx < args.len and mem.startsWith(u8, args[idx], "-")) {
        if (mem.eql(u8, args[idx], "-release")) {
            release = true;
            idx += 1;
        } else if (mem.eql(u8, args[idx], "-layout")) {
            if (idx + 1 >= args.len) return Error.NotEnoughArguments;
            layout_override = fmt.parseInt(u32, args[idx + 1], 10) catch return Error.InvalidValue;
            idx += 2;
        } else {
            return Error.UnknownOption;
        }
    }

    if (args.len - idx < 4) return Error.NotEnoughArguments;
    const mode = args[idx];
    if (!wm.hasMode(mode)) return Error.InvalidValue;
    const mods = try parseModifiers(args[idx + 1]);
    const keysym = try parseKeysym(wm.gpa, args[idx + 2]);
    const cmd_slice = args[idx + 3 ..];

    // Replace existing binding with identical (mode, mods, keysym, release).
    for (wm.key_bindings.items) |*b| {
        if (mem.eql(u8, b.mode, mode) and b.modifiers == mods and b.keysym == keysym and b.release == release) {
            const new_cmd = try dupeTokens(wm.gpa, cmd_slice);
            for (b.cmd) |t| wm.gpa.free(t);
            wm.gpa.free(b.cmd);
            b.cmd = new_cmd;
            b.layout_override = layout_override;
            wm.bindings_generation += 1;
            return;
        }
    }

    const mode_dup = try wm.gpa.dupe(u8, mode);
    errdefer wm.gpa.free(mode_dup);
    const cmd_dup = try dupeTokens(wm.gpa, cmd_slice);
    errdefer {
        for (cmd_dup) |t| wm.gpa.free(t);
        wm.gpa.free(cmd_dup);
    }

    try wm.key_bindings.append(wm.gpa, .{
        .mode = mode_dup,
        .modifiers = mods,
        .keysym = keysym,
        .layout_override = layout_override,
        .release = release,
        .cmd = cmd_dup,
    });
    wm.bindings_generation += 1;
}

fn cmdUnmap(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var idx: usize = 1;
    var release = false;
    if (idx < args.len and mem.eql(u8, args[idx], "-release")) {
        release = true;
        idx += 1;
    }
    if (args.len - idx != 3) return if (args.len - idx < 3) Error.NotEnoughArguments else Error.TooManyArguments;
    const mode = args[idx];
    const mods = try parseModifiers(args[idx + 1]);
    const keysym = try parseKeysym(wm.gpa, args[idx + 2]);

    var i: usize = 0;
    while (i < wm.key_bindings.items.len) {
        const b = &wm.key_bindings.items[i];
        if (mem.eql(u8, b.mode, mode) and b.modifiers == mods and b.keysym == keysym and b.release == release) {
            var removed = wm.key_bindings.orderedRemove(i);
            removed.deinit(wm.gpa);
            wm.bindings_generation += 1;
            continue;
        }
        i += 1;
    }
}

fn cmdMapPointer(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 5) return Error.NotEnoughArguments;
    const mode = args[1];
    if (!wm.hasMode(mode)) return Error.InvalidValue;
    const mods = try parseModifiers(args[2]);
    const button = try parseButton(args[3]);
    const cmd_slice = args[4..];

    for (wm.pointer_bindings.items) |*b| {
        if (mem.eql(u8, b.mode, mode) and b.modifiers == mods and b.button == button) {
            const new_cmd = try dupeTokens(wm.gpa, cmd_slice);
            for (b.cmd) |t| wm.gpa.free(t);
            wm.gpa.free(b.cmd);
            b.cmd = new_cmd;
            wm.bindings_generation += 1;
            return;
        }
    }

    const mode_dup = try wm.gpa.dupe(u8, mode);
    errdefer wm.gpa.free(mode_dup);
    const cmd_dup = try dupeTokens(wm.gpa, cmd_slice);
    errdefer {
        for (cmd_dup) |t| wm.gpa.free(t);
        wm.gpa.free(cmd_dup);
    }

    try wm.pointer_bindings.append(wm.gpa, .{
        .mode = mode_dup,
        .modifiers = mods,
        .button = button,
        .cmd = cmd_dup,
    });
    wm.bindings_generation += 1;
}

fn cmdUnmapPointer(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 4) return Error.NotEnoughArguments;
    if (args.len > 4) return Error.TooManyArguments;
    const mode = args[1];
    const mods = try parseModifiers(args[2]);
    const button = try parseButton(args[3]);

    var i: usize = 0;
    while (i < wm.pointer_bindings.items.len) {
        const b = &wm.pointer_bindings.items[i];
        if (mem.eql(u8, b.mode, mode) and b.modifiers == mods and b.button == button) {
            var removed = wm.pointer_bindings.orderedRemove(i);
            removed.deinit(wm.gpa);
            wm.bindings_generation += 1;
            continue;
        }
        i += 1;
    }
}

// ============================================================================
// Rule commands
// ============================================================================

fn parseRuleActionKind(name: []const u8) Error!Rule.ActionKind {
    if (mem.eql(u8, name, "float") or mem.eql(u8, name, "no-float")) return .float;
    if (mem.eql(u8, name, "ssd") or mem.eql(u8, name, "csd")) return .ssd;
    if (mem.eql(u8, name, "tags")) return .tags;
    if (mem.eql(u8, name, "dimensions")) return .dimensions;
    if (mem.eql(u8, name, "position")) return .position;
    if (mem.eql(u8, name, "fullscreen") or mem.eql(u8, name, "no-fullscreen")) return .fullscreen;
    if (mem.eql(u8, name, "output")) return .output;
    return Error.InvalidValue;
}

fn cmdRuleAdd(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var idx: usize = 1;
    var app_id: ?[]const u8 = null;
    var title: ?[]const u8 = null;

    while (idx < args.len and mem.startsWith(u8, args[idx], "-")) {
        if (mem.eql(u8, args[idx], "-app-id")) {
            if (idx + 1 >= args.len) return Error.NotEnoughArguments;
            app_id = args[idx + 1];
            idx += 2;
        } else if (mem.eql(u8, args[idx], "-title")) {
            if (idx + 1 >= args.len) return Error.NotEnoughArguments;
            title = args[idx + 1];
            idx += 2;
        } else {
            return Error.UnknownOption;
        }
    }

    if (idx >= args.len) return Error.NotEnoughArguments;
    const act_name = args[idx];
    const act_args = args[idx + 1 ..];

    const action: Rule.Action = blk: {
        if (mem.eql(u8, act_name, "float")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .float = true };
        } else if (mem.eql(u8, act_name, "no-float")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .float = false };
        } else if (mem.eql(u8, act_name, "ssd")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .ssd = true };
        } else if (mem.eql(u8, act_name, "csd")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .ssd = false };
        } else if (mem.eql(u8, act_name, "tags")) {
            if (act_args.len != 1) return if (act_args.len < 1) Error.NotEnoughArguments else Error.TooManyArguments;
            const mask = fmt.parseInt(u32, act_args[0], 0) catch return Error.InvalidValue;
            if (mask == 0) return Error.InvalidValue;
            break :blk .{ .tags = mask };
        } else if (mem.eql(u8, act_name, "dimensions")) {
            if (act_args.len != 2) return if (act_args.len < 2) Error.NotEnoughArguments else Error.TooManyArguments;
            const w = fmt.parseInt(i32, act_args[0], 10) catch return Error.InvalidValue;
            const h = fmt.parseInt(i32, act_args[1], 10) catch return Error.InvalidValue;
            if (w <= 0 or h <= 0) return Error.InvalidValue;
            break :blk .{ .dimensions = .{ .width = w, .height = h } };
        } else if (mem.eql(u8, act_name, "position")) {
            if (act_args.len != 2) return if (act_args.len < 2) Error.NotEnoughArguments else Error.TooManyArguments;
            const x = fmt.parseInt(i32, act_args[0], 10) catch return Error.InvalidValue;
            const y = fmt.parseInt(i32, act_args[1], 10) catch return Error.InvalidValue;
            break :blk .{ .position = .{ .x = x, .y = y } };
        } else if (mem.eql(u8, act_name, "fullscreen")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .fullscreen = true };
        } else if (mem.eql(u8, act_name, "no-fullscreen")) {
            if (act_args.len != 0) return Error.TooManyArguments;
            break :blk .{ .fullscreen = false };
        } else if (mem.eql(u8, act_name, "output")) {
            if (act_args.len != 1) return if (act_args.len < 1) Error.NotEnoughArguments else Error.TooManyArguments;
            break :blk .{ .output = try wm.gpa.dupe(u8, act_args[0]) };
        } else {
            return Error.InvalidValue;
        }
    };

    var rule: Rule = .{
        .app_id = if (app_id) |s| try wm.gpa.dupe(u8, s) else null,
        .title = if (title) |s| try wm.gpa.dupe(u8, s) else null,
        .action = action,
    };
    errdefer rule.deinit(wm.gpa);

    try wm.rules.append(wm.gpa, rule);
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return mem.eql(u8, a.?, b.?);
}

fn cmdRuleDel(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    var idx: usize = 1;
    var app_id: ?[]const u8 = null;
    var title: ?[]const u8 = null;

    while (idx < args.len and mem.startsWith(u8, args[idx], "-")) {
        if (mem.eql(u8, args[idx], "-app-id")) {
            if (idx + 1 >= args.len) return Error.NotEnoughArguments;
            app_id = args[idx + 1];
            idx += 2;
        } else if (mem.eql(u8, args[idx], "-title")) {
            if (idx + 1 >= args.len) return Error.NotEnoughArguments;
            title = args[idx + 1];
            idx += 2;
        } else {
            return Error.UnknownOption;
        }
    }

    if (idx >= args.len) return Error.NotEnoughArguments;
    if (idx + 1 < args.len) return Error.TooManyArguments;
    const kind = try parseRuleActionKind(args[idx]);

    var i: usize = 0;
    while (i < wm.rules.items.len) {
        const r = &wm.rules.items[i];
        if (std.meta.activeTag(r.action) == kind and optStrEql(r.app_id, app_id) and optStrEql(r.title, title)) {
            var removed = wm.rules.orderedRemove(i);
            removed.deinit(wm.gpa);
            continue;
        }
        i += 1;
    }
}

fn cmdListRules(wm: *Wm, _: ?*Seat, args: []const []const u8, out: *?[]u8) Error!void {
    if (args.len > 2) return Error.TooManyArguments;
    const filter: ?Rule.ActionKind = if (args.len == 2) try parseRuleActionKind(args[1]) else null;

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(wm.gpa);

    for (wm.rules.items) |*r| {
        if (filter) |f| {
            if (std.meta.activeTag(r.action) != f) continue;
        }
        if (buf.items.len > 0) try buf.append(wm.gpa, ';');
        if (r.app_id) |a| try buf.print(wm.gpa, "-app-id {s} ", .{a});
        if (r.title) |t| try buf.print(wm.gpa, "-title {s} ", .{t});
        try r.formatAction(wm.gpa, &buf);
    }

    if (buf.items.len > 0) {
        out.* = try buf.toOwnedSlice(wm.gpa);
    } else {
        buf.deinit(wm.gpa);
    }
}

// ============================================================================
// Appearance & policy commands
// ============================================================================

fn cmdBorderWidth(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    const v = fmt.parseInt(i32, args[1], 10) catch return Error.InvalidValue;
    if (v < 0) return Error.InvalidValue;
    wm.border_width = v;
}

fn cmdBorderColorFocused(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    wm.border_focused = try parseRgba(args[1]);
}

fn cmdBorderColorUnfocused(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    wm.border_unfocused = try parseRgba(args[1]);
}

fn cmdBorderColorUrgent(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    wm.border_urgent = try parseRgba(args[1]);
}

fn cmdFocusFollowsCursor(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    if (mem.eql(u8, args[1], "disabled")) {
        wm.focus_follows_cursor = .disabled;
    } else if (mem.eql(u8, args[1], "normal")) {
        wm.focus_follows_cursor = .normal;
    } else if (mem.eql(u8, args[1], "always")) {
        wm.focus_follows_cursor = .always;
    } else {
        return Error.InvalidValue;
    }
}

fn cmdSetCursorWarp(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 2) return Error.TooManyArguments;
    if (mem.eql(u8, args[1], "disabled")) {
        wm.cursor_warp = .disabled;
    } else if (mem.eql(u8, args[1], "on-output-change")) {
        wm.cursor_warp = .on_output_change;
    } else if (mem.eql(u8, args[1], "on-focus-change")) {
        wm.cursor_warp = .on_focus_change;
    } else {
        return Error.InvalidValue;
    }
}

fn cmdXcursorTheme(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    if (args.len > 3) return Error.TooManyArguments;
    const size: u32 = if (args.len == 3)
        fmt.parseInt(u32, args[2], 10) catch return Error.InvalidValue
    else
        24;
    const dup = try wm.gpa.dupeSentinel(u8, args[1], 0);
    if (wm.xcursor_theme) |old| wm.gpa.free(old);
    wm.xcursor_theme = dup;
    wm.xcursor_size = size;
    wm.xcursor_generation += 1;
}

// ============================================================================
// System commands
// ============================================================================

fn cmdSpawn(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len < 2) return Error.NotEnoughArguments;
    // river-classic convention: single argument runs via `sh -c`, multiple args exec directly.
    if (args.len == 2) {
        _ = std.process.spawn(wm.io, .{
            .argv = &.{ "sh", "-c", args[1] },
        }) catch {};
    } else {
        _ = std.process.spawn(wm.io, .{
            .argv = args[1..],
        }) catch {};
    }
}

fn cmdReload(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    wm.clearConfigurableState();
    wm.enterMode("normal") catch {};
    wm.spawnInit(true);
}

fn cmdExit(wm: *Wm, _: ?*Seat, args: []const []const u8, _: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    wm.pending_exit_session = true;
}

fn cmdPing(wm: *Wm, _: ?*Seat, args: []const []const u8, out: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    out.* = try wm.gpa.dupe(u8, "pong");
}

fn cmdStatus(wm: *Wm, _: ?*Seat, args: []const []const u8, out: *?[]u8) Error!void {
    if (args.len > 1) return Error.TooManyArguments;
    out.* = try Status.formatSnapshot(wm.gpa, wm);
}

// ============================================================================
// Tests
// ============================================================================

test "parseRgba" {
    const c1 = try parseRgba("#7aa2f7");
    try std.testing.expectEqual([4]u32{ 0x7a7a7a7a, 0xa2a2a2a2, 0xf7f7f7f7, 0xffffffff }, c1);

    const c2 = try parseRgba("0xff000080");
    try std.testing.expectEqual(@as(u32, 0x80808080), c2[3]);
    try std.testing.expectEqual(@as(u32, 0x80808080), c2[0]);
    try std.testing.expectEqual(@as(u32, 0), c2[1]);

    try std.testing.expectError(Error.InvalidRgba, parseRgba("#123"));
}

test "parseModifiers" {
    const m = try parseModifiers("Super+Shift+Ctrl");
    try std.testing.expect(m.mod4 and m.shift and m.ctrl and !m.mod1);
    const none = try parseModifiers("None");
    try std.testing.expect(!none.mod4 and !none.shift);
    try std.testing.expectError(Error.InvalidModifiers, parseModifiers("Bogus"));
}
