const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const lib = b.addModule("esbuild", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const command = b.addExecutable(.{
        .name = "esbuild-json",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "esbuild", .module = lib }},
        }),
    });
    b.installArtifact(command);
    const tests = b.addTest(.{ .root_module = lib });
    b.step("test", "Check requests, service replies and process handling").dependOn(&b.addRunArtifact(tests).step);
}
