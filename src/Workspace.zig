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
pending_tags: ?u32 = null,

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
    const tags = self.pending_tags orelse return;
    self.pending_tags = null;
    self.output.selectTags(tags);
}

fn stateForTag(active: u32, tags: Output.TagState, index: u5) river.WorkspaceV1.State {
    const mask = @as(u32, 1) << index;
    return .{
        .active = (active & mask) != 0,
        .urgent = (tags.urgent & mask) != 0,
        .hidden = ((active | tags.occupied | tags.urgent) & mask) == 0,
    };
}

pub fn syncState(self: *OutputWorkspaces) void {
    const tags = self.output.tagState();
    for (&self.entries) |*e| {
        const st = stateForTag(self.output.tags, tags, e.index);
        if (st != e.last_state) {
            e.last_state = st;
            e.obj.setState(st);
        }
    }
}

fn workspaceListener(_: *river.WorkspaceV1, event: river.WorkspaceV1.Event, entry: *Entry) void {
    const mask = @as(u32, 1) << entry.index;
    const self = entry.parent;
    // Resolve a batch in delivery order and update history only once at manage_start.
    switch (event) {
        .activate_requested => self.pending_tags = mask,
        .deactivate_requested => {
            const tags = self.pending_tags orelse self.output.tags;
            const next = tags & ~mask;
            if (next != 0 and next != tags) self.pending_tags = next;
        },
        else => {},
    }
}

test "native requests affect one output and preserve nonempty selection and history" {
    var out: Output = .{ .wm = undefined, .obj = undefined, .tags = 3, .previous_tags = 8 };
    var ws: OutputWorkspaces = .{ .output = &out, .group = undefined, .entries = undefined };
    var first: Entry = .{ .parent = &ws, .index = 0, .obj = undefined };
    var second: Entry = .{ .parent = &ws, .index = 1, .obj = undefined };
    workspaceListener(undefined, .deactivate_requested, &first);
    workspaceListener(undefined, .deactivate_requested, &second);
    try std.testing.expectEqual(3, out.tags);
    ws.applyPendingRequests();
    try std.testing.expectEqual(2, out.tags);
    try std.testing.expectEqual(3, out.previous_tags);

    workspaceListener(undefined, .activate_requested, &second);
    ws.applyPendingRequests();
    try std.testing.expectEqual(3, out.previous_tags);
    workspaceListener(undefined, .activate_requested, &first);
    ws.applyPendingRequests();
    try std.testing.expectEqual(1, out.tags);
    try std.testing.expectEqual(2, out.previous_tags);
    try std.testing.expectEqual(null, ws.pending_tags);
}

test "native tags show active, occupied and urgent workspaces only" {
    const tags: Output.TagState = .{ .occupied = 2, .urgent = 4, .pinned_count = 1 };
    for (0..tag_count) |i| {
        const state = stateForTag(1 | (1 << 8), tags, @intCast(i));
        try std.testing.expectEqual(i == 0 or i == 8, state.active);
        try std.testing.expectEqual(i == 2, state.urgent);
        try std.testing.expectEqual(i >= 3 and i < 8, state.hidden);
    }
}
