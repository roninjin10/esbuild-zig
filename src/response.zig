//! Decode the reply to build request 0. Text and output bytes borrow the frame.
//! No lengths from the service are used as allocation sizes without checks.
const std = @import("std");
const Text = []const u8;
const eq = std.mem.eql;
const Invalid = error{InvalidResponse};
const invalid = error.InvalidResponse;
pub const version = "0.28.2";
pub const max_frame = 32 * 1024 * 1024;

pub const Reply = struct {
    output: ?Text,
    errors: []const Text,
    warnings: []const Text,
};

const Reader = struct {
    rest: Text,

    fn take(self: *Reader, n: usize) Invalid!Text {
        if (n > self.rest.len) return invalid;
        defer self.rest = self.rest[n..];
        return self.rest[0..n];
    }

    fn byte(self: *Reader) Invalid!u8 {
        return (try self.take(1))[0];
    }

    fn tag(self: *Reader, expected: u8) Invalid!void {
        if (try self.byte() != expected) return invalid;
    }

    fn word(self: *Reader) Invalid!u32 {
        const s = try self.take(4);
        return std.mem.readInt(u32, s[0..4], .little);
    }

    fn bytes(self: *Reader) Invalid!Text {
        return self.take(try self.word());
    }

    fn string(self: *Reader) Invalid!Text {
        const value = try self.bytes();
        if (!std.unicode.utf8ValidateSlice(value)) return invalid;
        return value;
    }

    fn count(self: *Reader, expected: u8) Invalid!u32 {
        try self.tag(expected);
        const n = try self.word();
        if (n > self.rest.len) return invalid;
        return n;
    }

    // Diagnostic locations and notes may contain nested arrays and objects.
    fn skip(self: *Reader, depth: u8) Invalid!void {
        if (depth == 0) return invalid;
        switch (try self.byte()) {
            0 => {},
            1 => if (try self.byte() > 1) return invalid,
            2 => _ = try self.word(),
            // A diagnostic location can contain an original line of source
            // with non-UTF-8 bytes. Ignore its contents, still check its size.
            3, 4 => _ = try self.bytes(),
            5, 6 => |kind| {
                const n = try self.word();
                if (n > self.rest.len) return invalid;
                for (0..n) |_| {
                    if (kind == 6) _ = try self.string();
                    try self.skip(depth - 1);
                }
            },
            else => return invalid,
        }
    }

    fn messages(self: *Reader, arena: std.mem.Allocator) ![]const Text {
        const n = try self.count(5);
        if (n > 65536) return error.TooManyDiagnostics;
        const result = try arena.alloc(Text, n);
        for (result) |*message| {
            var text: ?Text = null;
            for (0..try self.count(6)) |_| {
                if (eq(u8, try self.string(), "text")) {
                    if (text != null) return invalid;
                    try self.tag(3);
                    text = try self.bytes();
                } else try self.skip(16);
            }
            message.* = text orelse return invalid;
        }
        return result;
    }

    fn files(self: *Reader) !?Text {
        const n = try self.count(5);
        if (n == 0) return null;
        if (n != 1) return error.MultipleOutputs;
        var output: ?Text = null;
        for (0..try self.count(6)) |_| {
            if (eq(u8, try self.string(), "contents")) {
                if (output != null) return invalid;
                try self.tag(4);
                output = try self.bytes();
            } else try self.skip(16);
        }
        return output orelse return invalid;
    }
};

/// The executable writes its version before reading the request.
/// Only one complete response is valid for this one-shot service.
pub fn parse(arena: std.mem.Allocator, frame: Text) !Reply {
    if (frame.len > max_frame) return error.ResponseTooLarge;
    var r = Reader{ .rest = frame };
    if (!eq(u8, try r.string(), version)) return error.WrongVersion;
    const length = try r.word();
    if (length != r.rest.len or try r.word() != 1) return invalid;
    var errors: ?[]const Text = null;
    var warnings: ?[]const Text = null;
    var output: ?Text = null;
    var seen_files = false;
    const fields = try r.count(6);
    for (0..fields) |_| {
        const key = try r.string();
        if (eq(u8, key, "errors")) {
            if (errors != null) return invalid;
            errors = try r.messages(arena);
        } else if (eq(u8, key, "warnings")) {
            if (warnings != null) return invalid;
            warnings = try r.messages(arena);
        } else if (eq(u8, key, "outputFiles")) {
            if (seen_files) return invalid;
            seen_files = true;
            output = try r.files();
        } else if (eq(u8, key, "error")) {
            // Invalid flag values fail before esbuild constructs a build.
            if (fields != 1) return invalid;
            try r.tag(3);
            const message = try r.bytes();
            if (r.rest.len != 0 or message.len == 0) return invalid;
            const items = try arena.alloc(Text, 1);
            items[0] = message;
            return .{ .errors = items, .warnings = &.{}, .output = null };
        } else return invalid;
    }
    if (r.rest.len != 0 or errors == null or warnings == null) return invalid;
    if ((errors.?.len == 0) != (output != null)) return invalid;
    return .{ .errors = errors.?, .warnings = warnings.?, .output = output };
}

const testing = std.testing;
const zero = "\x00\x00\x00\x00";
const one = "\x01\x00\x00\x00";
const header = "\x06\x00\x00\x00" ++ version;
const no_errors = "\x06\x00\x00\x00errors\x05" ++ zero;
const no_warnings = "\x08\x00\x00\x00warnings\x05" ++ zero;
const files_key = "\x0b\x00\x00\x00outputFiles\x05";
const contents_key = "\x08\x00\x00\x00contents\x04";
const success = "\x06\x03\x00\x00\x00" ++ no_errors ++ no_warnings ++ files_key ++ one ++ "\x06" ++ one ++ contents_key;

fn packet(comptime body: Text) *const [18 + body.len]u8 {
    return comptime blk: {
        const length = std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(4 + body.len)));
        break :blk header ++ length ++ one ++ body;
    };
}

test "single output, including empty bytes and non-UTF8" {
    const empty = try parse(testing.allocator, packet(success ++ zero));
    try testing.expectEqual(0, empty.output.?.len);
    const binary = try parse(testing.allocator, packet(success ++ one ++ "\xff"));
    try testing.expectEqualSlices(u8, "\xff", binary.output.?);
}

test "truncated frames, wrong header, leftover bytes and missing output" {
    const complete = packet(success ++ one ++ "x");
    for (0..complete.len) |n| {
        try testing.expectError(invalid, parse(testing.allocator, complete[0..n]));
    }
    var bad = complete.*;
    bad[4] = '9';
    try testing.expectError(error.WrongVersion, parse(testing.allocator, &bad));
    bad = complete.*;
    bad[14] = 3;
    try testing.expectError(invalid, parse(testing.allocator, &bad));
    try testing.expectError(invalid, parse(testing.allocator, packet(success ++ zero ++ "x")));
    try testing.expectError(invalid, parse(testing.allocator, packet("\x06\x02\x00\x00\x00" ++ no_errors ++ no_warnings)));
}

test "require a single contents field and one output" {
    const start = "\x06\x03\x00\x00\x00" ++ no_errors ++ no_warnings ++ files_key;
    const two = "\x02\x00\x00\x00";
    const file = "\x06" ++ one ++ contents_key ++ zero;
    try testing.expectError(error.MultipleOutputs, parse(testing.allocator, packet(start ++ two ++ file ++ file)));
    try testing.expectError(invalid, parse(testing.allocator, packet(start ++ one ++ "\x06" ++ two ++ contents_key ++ zero ++ contents_key ++ zero)));
    try testing.expectError(invalid, parse(testing.allocator, packet(success ++ "\xff\xff\xff\xff")));
}

const failure = "\x06\x02\x00\x00\x00" ++ no_warnings ++ "\x06\x00\x00\x00errors\x05" ++ one ++
    "\x06\x02\x00\x00\x00\x04\x00\x00\x00text\x03\x03\x00\x00\x00bad\x05\x00\x00\x00notes";

fn diagnose(gpa: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const nested = "\x05" ++ one ++ "\x06" ++ one ++ one ++ "k\x05\x05\x00\x00\x00" ++
        "\x00\x01\x01\x02" ++ zero ++ "\x03" ++ zero ++ "\x04" ++ zero;
    const result = try parse(arena.allocator(), packet(failure ++ nested));
    try testing.expect(result.output == null);
    try testing.expectEqual(1, result.errors.len);
    try testing.expectEqualStrings("bad", result.errors[0]);
}

test "diagnostics retain text and skip structured notes" {
    try testing.checkAllAllocationFailures(testing.allocator, diagnose, .{});
}

test "malformed diagnostic metadata cannot leave the reader out of bounds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(invalid, parse(a, packet(failure ++ "\x07")));
    try testing.expectError(invalid, parse(a, packet(failure ++ "\x01\x02")));
    const raw = try parse(a, packet(failure ++ "\x03" ++ one ++ "\xff"));
    try testing.expectEqualStrings("bad", raw.errors[0]);
    const nested = comptime blk: {
        var levels: Text = "\x00";
        for (0..17) |_| levels = "\x05" ++ one ++ levels;
        break :blk levels;
    };
    try testing.expectError(invalid, parse(a, packet(failure ++ nested)));
}

test "service flag errors preserve the diagnostic and reject trailing data" {
    const issue = "\x06" ++ one ++ "\x05\x00\x00\x00error\x03\x03\x00\x00\x00bad";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try parse(a, packet(issue));
    try testing.expect(result.output == null);
    try testing.expectEqualStrings("bad", result.errors[0]);
    try testing.expectError(invalid, parse(a, packet(issue ++ "\x00")));
}
