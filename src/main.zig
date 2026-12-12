const std = @import("std");
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Wm = @import("Wm.zig");

const Globals = struct {
    wm: ?*river.WindowManagerV1 = null,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
};

pub fn main(init: std.process.Init) !void {
    const display = try wl.Display.connect(null);
    defer display.disconnect();

    const registry = try display.getRegistry();
    var globals: Globals = .{};
    registry.setListener(*Globals, registryListener, &globals);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const wm_obj = globals.wm orelse return error.RiverWindowManagerMissing;
    const xkb_obj = globals.xkb_bindings orelse return error.RiverXkbBindingsMissing;

    var wm: Wm = undefined;
    wm.init(init.gpa, init.io, wm_obj, xkb_obj, globals.layer_shell);
    defer wm.deinit();

    while (wm.running) {
        if (display.dispatch() != .SUCCESS) return error.DispatchFailed;
    }
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |g| {
            if (mem.orderZ(u8, g.interface, river.WindowManagerV1.interface.name) == .eq) {
                globals.wm = registry.bind(g.name, river.WindowManagerV1, @min(g.version, 7)) catch return;
            } else if (mem.orderZ(u8, g.interface, river.XkbBindingsV1.interface.name) == .eq) {
                globals.xkb_bindings = registry.bind(g.name, river.XkbBindingsV1, @min(g.version, 3)) catch return;
            } else if (mem.orderZ(u8, g.interface, river.LayerShellV1.interface.name) == .eq) {
                globals.layer_shell = registry.bind(g.name, river.LayerShellV1, @min(g.version, 1)) catch return;
            }
        },
        .global_remove => {},
    }
}

test {
    _ = @import("Layout.zig");
}
