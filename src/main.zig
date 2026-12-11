const std = @import("std");
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Ctx = struct {
    wm: ?*river.WindowManagerV1 = null,
};

pub fn main() !void {
    const display = try wl.Display.connect(null);
    defer display.disconnect();
    const registry = try display.getRegistry();

    var ctx: Ctx = .{};
    registry.setListener(*Ctx, registryListener, &ctx);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const wm = ctx.wm orelse return error.RiverWindowManagerMissing;
    wm.setListener(*Ctx, wmListener, &ctx);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, ctx: *Ctx) void {
    switch (event) {
        .global => |g| {
            if (mem.orderZ(u8, g.interface, river.WindowManagerV1.interface.name) == .eq) {
                ctx.wm = registry.bind(g.name, river.WindowManagerV1, 6) catch return;
            }
        },
        .global_remove => {},
    }
}

fn wmListener(_: *river.WindowManagerV1, event: river.WindowManagerV1.Event, _: *Ctx) void {
    switch (event) {
        .output => |o| {
            std.debug.print("output announced\n", .{});
            o.id.setListener(?*anyopaque, outputListener, null);
        },
        else => {},
    }
}

fn outputListener(_: *river.OutputV1, event: river.OutputV1.Event, _: ?*anyopaque) void {
    switch (event) {
        .position => |p| std.debug.print("output position {d},{d}\n", .{ p.x, p.y }),
        .dimensions => |d| std.debug.print("output dimensions {d}x{d}\n", .{ d.width, d.height }),
        .removed => std.debug.print("output removed\n", .{}),
        else => {},
    }
}

