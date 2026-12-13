const std = @import("std");
const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Core paddy WM protocol bindings.
    const scanner = Scanner.create(b, .{});
    scanner.addCustomProtocol(b.path("protocol/river-window-management-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-xkb-bindings-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-layer-shell-v1.xml"));
    scanner.addCustomProtocol(b.path("protocol/river-workspace-v1.xml"));
    scanner.generate("wl_output", 4);
    scanner.generate("river_window_manager_v1", 7);
    scanner.generate("river_xkb_bindings_v1", 3);
    scanner.generate("river_layer_shell_v1", 1);
    scanner.generate("river_workspace_manager_v1", 1);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });
    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wayland", .module = wayland },
            .{ .name = "xkbcommon", .module = xkbcommon },
        },
    });
    root_mod.linkSystemLibrary("wayland-client", .{});
    root_mod.linkSystemLibrary("xkbcommon", .{});

    const exe = b.addExecutable(.{
        .name = "paddy",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    // Standalone window thumbnail capture helper (`paddy-thumbs`) for fuzzel --dmenu overview.
    const thumbs_scanner = Scanner.create(b, .{});
    thumbs_scanner.addCustomProtocol(b.path("protocol/upstream/ext-foreign-toplevel-list-v1.xml"));
    thumbs_scanner.addCustomProtocol(b.path("protocol/upstream/ext-image-capture-source-v1.xml"));
    thumbs_scanner.addCustomProtocol(b.path("protocol/upstream/ext-image-copy-capture-v1.xml"));
    thumbs_scanner.generate("wl_output", 4);
    thumbs_scanner.generate("wl_shm", 1);
    thumbs_scanner.generate("ext_foreign_toplevel_list_v1", 1);
    thumbs_scanner.generate("ext_foreign_toplevel_image_capture_source_manager_v1", 1);
    thumbs_scanner.generate("ext_image_copy_capture_manager_v1", 1);

    const thumbs_wayland = b.createModule(.{ .root_source_file = thumbs_scanner.result });
    const thumbs_mod = b.createModule(.{
        .root_source_file = b.path("src/thumbs.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wayland", .module = thumbs_wayland },
        },
    });
    thumbs_mod.linkSystemLibrary("wayland-client", .{});

    const thumbs_exe = b.addExecutable(.{
        .name = "paddy-thumbs",
        .root_module = thumbs_mod,
    });
    b.installArtifact(thumbs_exe);

    const unit_tests = b.addTest(.{
        .root_module = root_mod,
    });
    const thumbs_tests = b.addTest(.{
        .root_module = thumbs_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const run_thumbs_tests = b.addRunArtifact(thumbs_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
    test_step.dependOn(&run_thumbs_tests.step);
}
