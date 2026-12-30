const std = @import("std");
const esbuild = @import("esbuild");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedExecutableAndProjectPaths;
    var result = try esbuild.build(init.gpa, init.io, args[1], .{
        .cwd = args[2],
        .entry = .{ .stdin = .{
            .contents = "import { answer } from './examples/answer.js'; console.log(answer)",
            .resolve_dir = args[2],
        } },
        .flags = &.{ "--bundle", "--minify", "--platform=browser", "--format=iife" },
    });
    defer result.deinit();
    for (result.warnings) |msg| std.debug.print("warning: {s}\n", .{msg});
    for (result.errors) |msg| std.debug.print("error: {s}\n", .{msg});
    const js = result.output orelse return error.BuildFailed;
    try std.Io.File.stdout().writeStreamingAll(init.io, js);
}
