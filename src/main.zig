const std = @import("std");
const c = std.c;
const mem = std.mem;
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const command = @import("command.zig");
const Ipc = @import("Ipc.zig");
const Status = @import("Status.zig");
const Wm = @import("Wm.zig");

const Globals = struct {
    wm: ?*river.WindowManagerV1 = null,
    wm_version: u32 = 0,
    xkb_bindings: ?*river.XkbBindingsV1 = null,
    layer_shell: ?*river.LayerShellV1 = null,
    workspace_manager: ?*river.WorkspaceManagerV1 = null,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    // CLI client mode when invoked with arguments (`paddy <command> [args...]`).
    if (args.len > 1) {
        const code = try Ipc.runClient(init.gpa, init.io, init.environ_map, args[1..]);
        if (code != 0) std.process.exit(code);
        return;
    }

    // Daemon mode: connect to River compositor.
    const display = try wl.Display.connect(null);
    defer display.disconnect();

    const registry = try display.getRegistry();
    var globals: Globals = .{};
    registry.setListener(*Globals, registryListener, &globals);
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;

    const wm_obj = globals.wm orelse return error.RiverWindowManagerMissing;
    const xkb_obj = globals.xkb_bindings orelse return error.RiverXkbBindingsMissing;

    var wm: Wm = undefined;
    try wm.init(
        init.gpa,
        init.io,
        init.environ_map,
        registry,
        wm_obj,
        globals.wm_version,
        xkb_obj,
        globals.layer_shell,
        globals.workspace_manager,
    );
    defer wm.deinit();

    // Roundtrip once to verify we did not receive `unavailable` before claiming the IPC socket.
    if (display.roundtrip() != .SUCCESS) return error.RoundtripFailed;
    if (!wm.running) return;

    var ipc = try Ipc.createServer(init.gpa, init.environ_map);
    defer ipc.deinit();

    // Launch ~/.config/paddy/init asynchronously now that the IPC socket is ready.
    wm.spawnInit(false);

    const wl_fd = display.getFd();
    var pfds = [_]c.pollfd{
        .{ .fd = wl_fd, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = ipc.fd, .events = c.POLL.IN, .revents = 0 },
    };

    while (wm.running) {
        reapZombies();

        if (display.dispatchPending() != .SUCCESS) return error.DispatchFailed;
        _ = display.flush();

        if (!display.prepareRead()) continue;
        _ = display.flush();

        pfds[0].revents = 0;
        pfds[1].revents = 0;
        const ret = c.poll(&pfds, pfds.len, 1000);
        if (ret < 0) {
            display.cancelRead();
            continue;
        }
        if (ret == 0) {
            display.cancelRead();
            continue;
        }

        if ((pfds[0].revents & c.POLL.IN) != 0) {
            if (display.readEvents() != .SUCCESS) return error.ReadEventsFailed;
        } else {
            display.cancelRead();
        }

        if ((pfds[1].revents & c.POLL.IN) != 0) {
            handleIpcConnections(&wm, &ipc);
        }
    }
}

fn handleIpcConnections(wm: *Wm, ipc: *const Ipc) void {
    // Bounded batch per poll tick so IPC clients cannot starve Wayland dispatch.
    var count: usize = 0;
    while (count < 16) : (count += 1) {
        const client_fd = ipc.acceptClient() orelse break;

        const raw = Ipc.readRequest(wm.gpa, client_fd) catch {
            Ipc.writeResponse(client_fd, false, "read failed");
            _ = c.close(client_fd);
            continue;
        };
        defer wm.gpa.free(raw);

        const tokens = Ipc.parseTokens(wm.gpa, raw) catch {
            Ipc.writeResponse(client_fd, false, "out of memory");
            _ = c.close(client_fd);
            continue;
        };
        defer wm.gpa.free(tokens);

        const is_subscribe = (tokens.len == 1 and mem.eql(u8, tokens[0], "subscribe")) or
            (tokens.len == 2 and mem.eql(u8, tokens[0], "status") and mem.eql(u8, tokens[1], "--stream"));
        if (is_subscribe) {
            const snap = Status.formatSnapshot(wm.gpa, wm) catch {
                _ = c.close(client_fd);
                continue;
            };
            defer wm.gpa.free(snap);
            // Ownership of client_fd transfers to broadcaster.
            wm.broadcaster.addSubscriber(client_fd, snap);
            continue;
        }

        defer _ = c.close(client_fd);
        var out_msg: ?[]u8 = null;
        defer if (out_msg) |m| wm.gpa.free(m);

        if (wm.handleIpcCommand(tokens, &out_msg)) {
            Ipc.writeResponse(client_fd, true, out_msg);
        } else |err| {
            Ipc.writeResponse(client_fd, false, command.errToMsg(err));
        }
    }
}

fn reapZombies() void {
    var status: c_int = 0;
    while (c.waitpid(-1, &status, c.W.NOHANG) > 0) {}
}

fn registryListener(registry: *wl.Registry, event: wl.Registry.Event, globals: *Globals) void {
    switch (event) {
        .global => |g| {
            if (mem.orderZ(u8, g.interface, river.WindowManagerV1.interface.name) == .eq) {
                const ver = @min(g.version, 7);
                globals.wm = registry.bind(g.name, river.WindowManagerV1, ver) catch return;
                globals.wm_version = ver;
            } else if (mem.orderZ(u8, g.interface, river.XkbBindingsV1.interface.name) == .eq) {
                globals.xkb_bindings = registry.bind(g.name, river.XkbBindingsV1, @min(g.version, 3)) catch return;
            } else if (mem.orderZ(u8, g.interface, river.LayerShellV1.interface.name) == .eq) {
                globals.layer_shell = registry.bind(g.name, river.LayerShellV1, @min(g.version, 1)) catch return;
            } else if (mem.orderZ(u8, g.interface, river.WorkspaceManagerV1.interface.name) == .eq) {
                globals.workspace_manager = registry.bind(g.name, river.WorkspaceManagerV1, @min(g.version, 1)) catch return;
            }
        },
        .global_remove => {},
    }
}

test {
    _ = @import("Layout.zig");
    _ = @import("Ipc.zig");
    _ = @import("Rule.zig");
    _ = @import("Status.zig");
    _ = @import("command.zig");
}
