const std = @import("std");

/// The compiler as a library: pure Zig, no dependencies, no I/O. `src/root.zig`
/// is the curated public surface; everything else is reachable only through it,
/// which is what the amalgamation turns into real privacy. The JavaScript render
/// runtime is a module of its own (`pjsx_render_runtime`), imported by name, so the
/// amalgamation reaches the same file.
pub fn build(b: *std.Build) *std.Build.Module {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const render_runtime = b.createModule(.{
        .root_source_file = b.path("src/runtime/render_runtime.zig"),
        .target = target,
        .optimize = optimize,
    });

    return b.addModule("pjsx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{
                .name = "pjsx_render_runtime",
                .module = render_runtime,
            },
        },
    });
}
