//! Encoder for a single esbuild 0.28.2 stdio-service `build` request.
//!
//! The wire format is private to esbuild and changes between releases, so this
//! file must be reviewed whenever the pinned esbuild version changes.
//!
//! Message: u32 body length (excluding itself), u32 header, one typed value.
//! All integers are little-endian. The header is `id << 1 | is_response`, so
//! request 0 has header 0.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Upper bound for a whole message, including the leading length field.
pub const max_message_len: usize = 16 * 1024 * 1024;

pub const Request = struct {
    cwd: []const u8,
    entry: union(enum) {
        file: []const u8,
        stdin: struct {
            contents: []const u8,
            resolve_dir: []const u8,
        },
    },
    flags: []const []const u8,
    node_paths: []const []const u8 = &.{},
};

/// Encodes `req` as one complete message. The caller owns the result.
/// The host must already have validated paths and flags.
/// Returns `error.MessageTooLarge` if the message would exceed `max_message_len`.
pub fn encode(gpa: Allocator, req: Request) ![]u8 {
    var enc: Encoder = .{ .gpa = gpa };
    errdefer enc.out.deinit(gpa);

    try enc.int(0); // Body length, patched below.
    try enc.int(0); // Header: request 0.

    try enc.tag(.object);
    try enc.int(10);

    try enc.key("command");
    try enc.string("build");

    try enc.key("key");
    try enc.tag(.int32);
    try enc.int(0);

    try enc.key("entries");
    switch (req.entry) {
        .file => |path| {
            try enc.array(1);
            try enc.array(2);
            try enc.string(""); // Output path: let esbuild derive it.
            try enc.string(path);
        },
        .stdin => try enc.array(0),
    }

    try enc.key("flags");
    try enc.strings(req.flags);

    try enc.key("write");
    try enc.boolean(false);

    try enc.key("stdinContents");
    switch (req.entry) {
        .file => try enc.tag(.null),
        .stdin => |stdin| try enc.bytes(stdin.contents),
    }

    try enc.key("stdinResolveDir");
    switch (req.entry) {
        .file => try enc.tag(.null),
        .stdin => |stdin| try enc.string(stdin.resolve_dir),
    }

    try enc.key("absWorkingDir");
    try enc.string(req.cwd);

    try enc.key("nodePaths");
    try enc.strings(req.node_paths);

    try enc.key("context");
    try enc.boolean(false);

    const body_len: u32 = @intCast(enc.out.items.len - 4);
    std.mem.writeInt(u32, enc.out.items[0..4], body_len, .little);
    return enc.out.toOwnedSlice(gpa);
}

const Tag = enum(u8) {
    null = 0,
    boolean = 1,
    int32 = 2,
    string = 3,
    bytes = 4,
    array = 5,
    object = 6,
};

const Encoder = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    const Error = Allocator.Error || error{MessageTooLarge};

    /// Every write goes through here, so `out.items.len` never exceeds
    /// `max_message_len` and the subtraction cannot underflow.
    fn raw(self: *Encoder, data: []const u8) Error!void {
        if (data.len > max_message_len - self.out.items.len) return error.MessageTooLarge;
        try self.out.appendSlice(self.gpa, data);
    }

    fn int(self: *Encoder, value: u32) Error!void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, value, .little);
        try self.raw(&buf);
    }

    /// Writes a byte length or element count. Each element takes at least one
    /// byte, so a count above the message limit can never fit.
    fn count(self: *Encoder, n: usize) Error!void {
        if (n > max_message_len) return error.MessageTooLarge;
        try self.int(@intCast(n));
    }

    fn tag(self: *Encoder, value: Tag) Error!void {
        try self.raw(&.{@backingInt(value)});
    }

    /// Length-prefixed bytes without a tag. Object keys use this form.
    fn slice(self: *Encoder, data: []const u8) Error!void {
        try self.count(data.len);
        try self.raw(data);
    }

    fn key(self: *Encoder, name: []const u8) Error!void {
        try self.slice(name);
    }

    fn boolean(self: *Encoder, value: bool) Error!void {
        try self.tag(.boolean);
        try self.raw(&.{@intFromBool(value)});
    }

    fn string(self: *Encoder, value: []const u8) Error!void {
        try self.tag(.string);
        try self.slice(value);
    }

    fn bytes(self: *Encoder, value: []const u8) Error!void {
        try self.tag(.bytes);
        try self.slice(value);
    }

    /// Starts an array. The caller then writes exactly `n` typed values.
    fn array(self: *Encoder, n: usize) Error!void {
        try self.tag(.array);
        try self.count(n);
    }

    fn strings(self: *Encoder, values: []const []const u8) Error!void {
        try self.array(values.len);
        for (values) |value| try self.string(value);
    }
};

const testing = std.testing;

const file_request: Request = .{
    .cwd = "/w",
    .entry = .{ .file = "a.js" },
    .flags = &.{"--bundle"},
};

const stdin_request: Request = .{
    .cwd = "/w",
    .entry = .{ .stdin = .{ .contents = "x\x00\xff", .resolve_dir = "/r" } },
    .flags = &.{},
    .node_paths = &.{"/n"},
};

test "file entry has the expected bytes" {
    const expected =
        "\xd0\x00\x00\x00" ++ // 208-byte body
        "\x00\x00\x00\x00" ++
        "\x06\x0a\x00\x00\x00" ++
        "\x07\x00\x00\x00command" ++ "\x03\x05\x00\x00\x00build" ++
        "\x03\x00\x00\x00key" ++ "\x02\x00\x00\x00\x00" ++
        "\x07\x00\x00\x00entries" ++ "\x05\x01\x00\x00\x00" ++
        "\x05\x02\x00\x00\x00" ++ "\x03\x00\x00\x00\x00" ++ "\x03\x04\x00\x00\x00a.js" ++
        "\x05\x00\x00\x00flags" ++ "\x05\x01\x00\x00\x00" ++ "\x03\x08\x00\x00\x00--bundle" ++
        "\x05\x00\x00\x00write" ++ "\x01\x00" ++
        "\x0d\x00\x00\x00stdinContents" ++ "\x00" ++
        "\x0f\x00\x00\x00stdinResolveDir" ++ "\x00" ++
        "\x0d\x00\x00\x00absWorkingDir" ++ "\x03\x02\x00\x00\x00/w" ++
        "\x09\x00\x00\x00nodePaths" ++ "\x05\x00\x00\x00\x00" ++
        "\x07\x00\x00\x00context" ++ "\x01\x00";

    const actual = try encode(testing.allocator, file_request);
    defer testing.allocator.free(actual);
    try testing.expectEqualSlices(u8, expected, actual);
}

test "stdin entry has the expected bytes and keeps binary contents" {
    const expected =
        "\xc4\x00\x00\x00" ++ // 196-byte body
        "\x00\x00\x00\x00" ++
        "\x06\x0a\x00\x00\x00" ++
        "\x07\x00\x00\x00command" ++ "\x03\x05\x00\x00\x00build" ++
        "\x03\x00\x00\x00key" ++ "\x02\x00\x00\x00\x00" ++
        "\x07\x00\x00\x00entries" ++ "\x05\x00\x00\x00\x00" ++
        "\x05\x00\x00\x00flags" ++ "\x05\x00\x00\x00\x00" ++
        "\x05\x00\x00\x00write" ++ "\x01\x00" ++
        "\x0d\x00\x00\x00stdinContents" ++ "\x04\x03\x00\x00\x00x\x00\xff" ++
        "\x0f\x00\x00\x00stdinResolveDir" ++ "\x03\x02\x00\x00\x00/r" ++
        "\x0d\x00\x00\x00absWorkingDir" ++ "\x03\x02\x00\x00\x00/w" ++
        "\x09\x00\x00\x00nodePaths" ++ "\x05\x01\x00\x00\x00" ++ "\x03\x02\x00\x00\x00/n" ++
        "\x07\x00\x00\x00context" ++ "\x01\x00";

    const actual = try encode(testing.allocator, stdin_request);
    defer testing.allocator.free(actual);
    try testing.expectEqualSlices(u8, expected, actual);
}

test "empty stdin contents stay bytes rather than null" {
    var req = stdin_request;
    req.entry.stdin.contents = "";

    const actual = try encode(testing.allocator, req);
    defer testing.allocator.free(actual);
    try testing.expect(std.mem.find(u8, actual, "stdinContents\x04\x00\x00\x00\x00") != null);
}

test "message limit is exact and includes the length field" {
    const gpa = testing.allocator;

    var req = stdin_request;
    req.entry.stdin.contents = "";
    const base = try encode(gpa, req);
    const overhead = base.len;
    gpa.free(base);

    const contents = try gpa.alloc(u8, max_message_len - overhead + 1);
    defer gpa.free(contents);
    @memset(contents, 'x');

    req.entry.stdin.contents = contents[0 .. contents.len - 1];
    const largest = try encode(gpa, req);
    defer gpa.free(largest);
    try testing.expectEqual(max_message_len, largest.len);
    try testing.expectEqual(
        @as(u32, @intCast(max_message_len - 4)),
        std.mem.readInt(u32, largest[0..4], .little),
    );

    req.entry.stdin.contents = contents;
    try testing.expectError(error.MessageTooLarge, encode(gpa, req));
}

test "oversized contents are rejected before allocating space for them" {
    const contents = try testing.allocator.alloc(u8, max_message_len + 1);
    defer testing.allocator.free(contents);
    @memset(contents, 'x');

    var req = stdin_request;
    req.entry.stdin.contents = contents;

    // Too small for the contents: a late check would report OutOfMemory.
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    try testing.expectError(error.MessageTooLarge, encode(fba.allocator(), req));
}

test "limit applies to the sum of all fields" {
    const flag = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(flag);
    @memset(flag, 'x');

    const flags: [17][]const u8 = @splat(flag);
    var req = file_request;
    req.flags = &flags;
    try testing.expectError(error.MessageTooLarge, encode(testing.allocator, req));
}

fn encodeAndFree(gpa: Allocator, req: Request) !void {
    const message = try encode(gpa, req);
    gpa.free(message);
}

test "allocation failures are reported without leaks" {
    try testing.checkAllAllocationFailures(testing.allocator, encodeAndFree, .{file_request});
    try testing.checkAllAllocationFailures(testing.allocator, encodeAndFree, .{stdin_request});
}
