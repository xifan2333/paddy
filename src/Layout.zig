const std = @import("std");
const math = std.math;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
};

pub const MainLocation = enum {
    left,
    right,
    top,
    bottom,
};

pub const Config = struct {
    main_location: MainLocation = .left,
    main_count: u32 = 1,
    main_ratio: f64 = 0.6,
    view_padding: i32 = 6,
    outer_padding: i32 = 6,
};

/// Master-stack tiling layout modeled after rivertile.
/// Writes `count` rectangles into `out[0..count]` in global coordinates.
pub fn arrangeMasterStack(usable: Rect, count: usize, cfg: Config, out: []Rect) void {
    if (count == 0) return;

    const op = @max(0, cfg.outer_padding);
    const vp = @max(0, cfg.view_padding);
    const main_count: usize = @min(@max(1, cfg.main_count), count);
    const secondary_count: usize = count - main_count;

    const total_w: i32 = switch (cfg.main_location) {
        .left, .right => @max(1, usable.width - 2 * op),
        .top, .bottom => @max(1, usable.height - 2 * op),
    };
    const total_h: i32 = switch (cfg.main_location) {
        .left, .right => @max(1, usable.height - 2 * op),
        .top, .bottom => @max(1, usable.width - 2 * op),
    };

    const ratio = math.clamp(cfg.main_ratio, 0.1, 0.9);
    const main_w: i32 = if (secondary_count > 0)
        @max(1, @as(i32, @intFromFloat(@round(@as(f64, @floatFromInt(total_w)) * ratio))))
    else
        total_w;
    const secondary_w: i32 = @max(0, total_w - main_w);

    for (0..count) |i| {
        var x: i32 = 0;
        var y: i32 = 0;
        var w: i32 = 0;
        var h: i32 = 0;

        if (i < main_count) {
            const k: i32 = @intCast(i);
            const c: i32 = @intCast(main_count);
            const y0 = @divTrunc(total_h * k, c);
            const y1 = @divTrunc(total_h * (k + 1), c);
            x = 0;
            y = y0;
            w = main_w;
            h = y1 - y0;
        } else {
            const k: i32 = @intCast(i - main_count);
            const c: i32 = @intCast(secondary_count);
            const y0 = @divTrunc(total_h * k, c);
            const y1 = @divTrunc(total_h * (k + 1), c);
            x = main_w;
            y = y0;
            w = secondary_w;
            h = y1 - y0;
        }

        x += vp;
        y += vp;
        w = @max(1, w - 2 * vp);
        h = @max(1, h - 2 * vp);

        out[i] = switch (cfg.main_location) {
            .left => .{
                .x = usable.x + op + x,
                .y = usable.y + op + y,
                .width = w,
                .height = h,
            },
            .right => .{
                .x = usable.x + op + (total_w - w - x),
                .y = usable.y + op + y,
                .width = w,
                .height = h,
            },
            .top => .{
                .x = usable.x + op + y,
                .y = usable.y + op + x,
                .width = h,
                .height = w,
            },
            .bottom => .{
                .x = usable.x + op + y,
                .y = usable.y + op + (total_w - w - x),
                .width = h,
                .height = w,
            },
        };
    }
}

test "arrangeMasterStack single window" {
    var rects: [1]Rect = undefined;
    arrangeMasterStack(.{ .x = 0, .y = 0, .width = 1000, .height = 500 }, 1, .{
        .outer_padding = 10,
        .view_padding = 5,
    }, &rects);
    try std.testing.expectEqual(Rect{ .x = 15, .y = 15, .width = 970, .height = 470 }, rects[0]);
}

test "arrangeMasterStack master and two secondary" {
    var rects: [3]Rect = undefined;
    arrangeMasterStack(.{ .x = 100, .y = 50, .width = 1000, .height = 600 }, 3, .{
        .main_location = .left,
        .main_count = 1,
        .main_ratio = 0.6,
        .outer_padding = 0,
        .view_padding = 0,
    }, &rects);
    try std.testing.expectEqual(Rect{ .x = 100, .y = 50, .width = 600, .height = 600 }, rects[0]);
    try std.testing.expectEqual(Rect{ .x = 700, .y = 50, .width = 400, .height = 300 }, rects[1]);
    try std.testing.expectEqual(Rect{ .x = 700, .y = 350, .width = 400, .height = 300 }, rects[2]);
}
