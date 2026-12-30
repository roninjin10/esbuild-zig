const std = @import("std");
const esbuild = @import("esbuild");
const Text = []const u8;
const usage = "usage: esbuild-json /absolute/path/to/esbuild < request.json\n";

const Input = struct {
    cwd: Text,
    entry: ?Text = null,
    stdin: ?Text = null,
    resolveDir: ?Text = null,
    flags: []const Text = &.{},
    nodePaths: []const Text = &.{},

    fn request(self: Input) !esbuild.Request {
        var req = esbuild.Request{
            .cwd = self.cwd,
            .entry = undefined,
            .flags = self.flags,
            .node_paths = self.nodePaths,
        };
        if (self.entry) |path| {
            if (self.stdin != null or self.resolveDir != null) return error.InvalidEntry;
            req.entry = .{ .file = path };
        } else {
            req.entry = .{ .stdin = .{
                .contents = self.stdin orelse return error.InvalidEntry,
                .resolve_dir = self.resolveDir orelse return error.MissingResolveDir,
            } };
        }
        return req;
    }
};

fn report(io: std.Io, prefix: Text, messages: []const Text) !void {
    const err = std.Io.File.stderr();
    for (messages) |message| {
        try err.writeStreamingAll(io, prefix);
        try err.writeStreamingAll(io, message);
        try err.writeStreamingAll(io, "\n");
    }
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.Usage;
    if (std.mem.eql(u8, args[1], "--help")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return 0;
    }

    var buf: [8192]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(init.io, &buf);
    const bytes = try stdin.interface.allocRemaining(init.gpa, .limited(esbuild.max_request));
    defer init.gpa.free(bytes);
    const input = try std.json.parseFromSlice(Input, init.gpa, bytes, .{});
    defer input.deinit();
    var result = try esbuild.build(init.gpa, init.io, args[1], try input.value.request());
    defer result.deinit();
    try report(init.io, "warning: ", result.warnings);
    try report(init.io, "error: ", result.errors);
    if (result.output) |out| {
        try std.Io.File.stdout().writeStreamingAll(init.io, out);
        return 0;
    }
    return 1;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        if (err == error.Usage) {
            std.debug.print(usage, .{});
        } else {
            std.debug.print("esbuild-json: {s}\n", .{@errorName(err)});
        }
        return 2;
    };
}
