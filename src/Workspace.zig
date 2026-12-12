const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.client.wl;
const river = wayland.client.river;

const Output = @import("Output.zig");

/// Bridges an Output's tags (1..9) to `river-workspace-v1` (exposed by River as `ext-workspace-v1`).
/// Only created when the compositor advertises `river_workspace_manager_v1`.
const OutputWorkspaces = @This();

pub const tag_count = 9;

const Entry = struct {
    parent: *OutputWorkspaces,
    index: u5,
    obj: *river.WorkspaceV1,
    last_state: river.WorkspaceV1.State = .{},
};

output: *Output,
group: *river.WorkspaceGroupV1,
entries: [tag_count]Entry,
pending_activate: u32 = 0,
pending_deactivate: u32 = 0,

pub fn create(mgr: *river.WorkspaceManagerV1, output: *Output) !*OutputWorkspaces {
    const gpa = output.wm.gpa;
    const self = try gpa.create(OutputWorkspaces);
    errdefer gpa.destroy(self);

    const group = try mgr.createWorkspaceGroup(.{});
    errdefer group.destroy();
    group.outputAdd(output.obj);

    self.* = .{
        .output = output,
        .group = group,
        .entries = undefined,
    };

    const names = [tag_count][:0]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9" };
    var created: usize = 0;
    errdefer {
        for (self.entries[0..created]) |*e| e.obj.destroy();
    }

    for (0..tag_count) |i| {
        const ws = try group.createWorkspace(
            null,
            names[i].ptr,
            .{ .activate = true, .deactivate = true },
        );
        var coord = [_]u32{@intCast(i)};
        var arr: wl.Array = .{
            .size = @sizeOf(@TypeOf(coord)),
            .alloc = @sizeOf(@TypeOf(coord)),
            .data = @ptrCast(&coord),
        };
        ws.setCoordinates(&arr);

        self.entries[i] = .{
            .parent = self,
            .index = @intCast(i),
            .obj = ws,
        };
        ws.setListener(*Entry, workspaceListener, &self.entries[i]);
        created = i + 1;
    }

    return self;
}

pub fn destroy(self: *OutputWorkspaces) void {
    for (&self.entries) |*e| e.obj.destroy();
    self.group.destroy();
    self.output.wm.gpa.destroy(self);
}

pub fn applyPendingRequests(self: *OutputWorkspaces) void {
    if (self.pending_activate != 0) {
        const mask = self.pending_activate;
        self.pending_activate = 0;
        if (self.output.tags != mask) {
            self.output.previous_tags = self.output.tags;
            self.output.tags = mask;
        }
    }
    if (self.pending_deactivate != 0) {
        const mask = self.pending_deactivate;
        self.pending_deactivate = 0;
        const next = self.output.tags & ~mask;
        if (next != 0 and next != self.output.tags) {
            self.output.previous_tags = self.output.tags;
            self.output.tags = next;
        }
    }
}

pub fn syncState(self: *OutputWorkspaces) void {
    var urgent_tags: u32 = 0;
    var it = self.output.wm_stack.iterator(.forward);
    while (it.next()) |w| {
        if (!w.closed and w.capture_sessions > 0) {
            urgent_tags |= w.tags;
        }
    }

    for (&self.entries) |*e| {
        const mask = @as(u32, 1) << e.index;
        const st: river.WorkspaceV1.State = .{
            .active = (self.output.tags & mask) != 0,
            .urgent = (urgent_tags & mask) != 0,
            .hidden = false,
        };
        if (st != e.last_state) {
            e.last_state = st;
            e.obj.setState(st);
        }
    }
}

fn workspaceListener(_: *river.WorkspaceV1, event: river.WorkspaceV1.Event, entry: *Entry) void {
    const mask = @as(u32, 1) << entry.index;
    switch (event) {
        .activate_requested => entry.parent.pending_activate = mask,
        .deactivate_requested => entry.parent.pending_deactivate |= mask,
        else => {},
    }
}
