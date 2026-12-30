//! A single in-memory JavaScript bundle using the esbuild 0.28.2 service.
//! Only use trusted executables and project trees. No shell or plugin host.
const std = @import("std");
const request = @import("request.zig");
const response = @import("response.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Text = []const u8;
pub const Request = request.Request;
pub const max_request = request.max_message_len;
pub const max_response = response.max_frame;
pub const version = response.version;

pub const Result = struct {
    /// One bundle or null when esbuild reported errors. May be zero bytes.
    output: ?Text,
    /// Raw diagnostic text in service order, without location and note metadata.
    errors: []const Text,
    warnings: []const Text,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn validString(s: Text) bool {
    return std.mem.findScalar(u8, s, 0) == null and std.unicode.utf8ValidateSlice(s);
}

fn absolute(s: Text) bool {
    return std.mem.startsWith(u8, s, "/") and validString(s);
}

fn supported(flag: Text) bool {
    if (std.mem.eql(u8, flag, "--loader=ts")) return true;
    const exact = [_]Text{
        "--bundle",              "--minify",                "--sourcemap=inline", "--legal-comments=eof",
        "--legal-comments=none", "--legal-comments=inline",
    };
    for (exact) |item| if (std.mem.eql(u8, flag, item)) return true;
    const prefixes = [_]Text{
        "--format=",   "--platform=", "--target=",    "--global-name=", "--charset=",
        "--external:", "--define:",   "--banner:js=", "--loader:",      "--jsx=",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, flag, prefix) and flag.len > prefix.len) return true;
    }
    return false;
}

fn validate(req: Request) !void {
    if (!absolute(req.cwd)) return error.InvalidDirectory;
    switch (req.entry) {
        .file => |path| if (path.len == 0 or !validString(path)) return error.InvalidEntry,
        .stdin => |s| {
            if (!absolute(s.resolve_dir)) return error.InvalidDirectory;
        },
    }
    for (req.node_paths) |dir| if (!absolute(dir)) return error.InvalidDirectory;
    if (req.flags.len > 4096) return error.TooManyFlags;
    for (req.flags) |flag| {
        if (!validString(flag) or !supported(flag)) return error.UnsupportedFlag;
    }
}

fn packet(gpa: Allocator, req: Request) ![]u8 {
    try validate(req);
    var options = req;
    const flags = try gpa.alloc(Text, req.flags.len + 1);
    defer gpa.free(flags);
    @memcpy(flags[0..req.flags.len], req.flags);
    flags[req.flags.len] = "--log-level=silent";
    options.flags = flags;
    return request.encode(gpa, options);
}

fn exchange(gpa: Allocator, io: Io, executable: Text, data: Text) ![]u8 {
    var child = try std.process.spawn(io, .{
        .argv = &.{ executable, "--service=" ++ version },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);

    // With no plugins or pings, esbuild writes only the ten-byte version
    // header before receiving a whole packet. Closing stdin signals that
    // this is the only request. The service waits for that request to finish.
    try child.stdin.?.writeStreamingAll(io, data);
    child.stdin.?.close(io);
    child.stdin = null;

    const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    var buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(gpa, io, buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (true) {
        const eof = if (streams.fill(65536, deadline)) |_| false else |err| switch (err) {
            error.EndOfStream => true,
            else => |e| return e,
        };
        try streams.checkAnyError();
        if (streams.reader(0).buffered().len > max_response) return error.ResponseTooLarge;
        if (streams.reader(1).buffered().len > 0) return error.ServiceFailed;
        if (eof) break;
    }
    if (!(try child.wait(io)).success()) return error.ServiceFailed;
    return streams.toOwnedSlice(0);
}

/// Call deinit on the returned result, even when it contains build errors.
/// Transport or protocol failures are returned through the error union.
pub fn build(gpa: Allocator, io: Io, executable: Text, req: Request) !Result {
    if (!absolute(executable)) return error.InvalidExecutable;
    const data = try packet(gpa, req);
    defer gpa.free(data);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const frame = try exchange(arena.allocator(), io, executable, data);
    const result = try response.parse(arena.allocator(), frame);
    return .{
        .output = result.output,
        .errors = result.errors,
        .warnings = result.warnings,
        .arena = arena,
    };
}

test {
    _ = request;
    _ = response;
    _ = @import("tests.zig");
}

const t = std.testing;
const example: Request = .{
    .cwd = "/project",
    .entry = .{ .stdin = .{ .resolve_dir = "/project", .contents = "" } },
    .flags = &.{"--bundle"},
};

test "validate input before spawning the service" {
    var req = example;
    try t.expectError(error.InvalidExecutable, build(t.allocator, t.io, "esbuild", req));
    req.cwd = ".";
    try t.expectError(error.InvalidDirectory, validate(req));
    req.cwd = "/work";
    req.node_paths = &.{ "/one", "two" };
    try t.expectError(error.InvalidDirectory, validate(req));
    req.node_paths = &.{};
    req.entry.stdin.resolve_dir = "";
    try t.expectError(error.InvalidDirectory, validate(req));
    req.entry = .{ .file = "source\x00.js" };
    try t.expectError(error.InvalidEntry, validate(req));
    req.entry = .{ .file = "index.js" };
    try validate(req);
}

test "options cannot enable files, logging, or additional entries" {
    for ([_]Text{ "--outfile=f", "--outdir=dist", "--log-level=info", "other.js", "--watch", "--sourcemap", "--serve", "--target=", "--platform=\x00" }) |flag| {
        var req = example;
        req.flags = &.{flag};
        try t.expectError(error.UnsupportedFlag, validate(req));
    }
    var req = example;
    const many: [4097]Text = @splat("--bundle");
    req.flags = &many;
    try t.expectError(error.TooManyFlags, validate(req));
}

test "known options leave diagnostics in the response" {
    var req = example;
    req.flags = &.{ "--bundle", "--minify", "--sourcemap=inline", "--format=iife", "--charset=utf8", "--global-name=Viewer" };
    const bytes = try packet(t.allocator, req);
    defer t.allocator.free(bytes);
    try t.expectEqual(1, std.mem.count(u8, bytes, "--log-level=silent"));
}
