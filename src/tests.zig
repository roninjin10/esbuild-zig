//! A deterministic stand-in for esbuild that runs in a separate process.
//! The test controls both sides of the pipe. It needs no network or npm.
const std = @import("std");
const t = std.testing;
const api = @import("root.zig");
const wire = @import("request.zig");
const Text = []const u8;

const version = "\x06\x00\x00\x000.28.2";
const one = "\x01\x00\x00\x00";
const zero = "\x00\x00\x00\x00";
const output_size = 256 * 1024;
const header = one ++ "\x06\x03\x00\x00\x00" ++
    "\x06\x00\x00\x00errors\x05" ++ zero ++
    "\x08\x00\x00\x00warnings\x05" ++ zero ++
    "\x0b\x00\x00\x00outputFiles\x05" ++ one ++
    "\x06\x02\x00\x00\x00\x04\x00\x00\x00path\x03\x08\x00\x00\x00<stdout>" ++
    "\x08\x00\x00\x00contents\x04";

fn reply(dir: std.Io.Dir) !void {
    const size = version.len + 4 + header.len + 4 + output_size;
    const data = try t.allocator.alloc(u8, size);
    defer t.allocator.free(data);
    var w = std.Io.Writer.fixed(data);
    try w.writeAll(version);
    try w.writeInt(u32, size - version.len - 4, .little);
    try w.writeAll(header);
    try w.writeInt(u32, output_size, .little);
    try w.splatByteAll('!', output_size);
    try t.expectEqual(size, w.end);
    try dir.writeFile(t.io, .{ .sub_path = "reply", .data = data });
}

fn service(dir: std.Io.Dir, comptime action: Text) ![:0]u8 {
    // The script is fixed test data. Its output does not depend on project
    // files or user input. The service must see exactly one complete message.
    const script =
        \\#!/bin/sh
        \\set -eu
        \\test "$#" = 1 && test "$1" = '--service=0.28.2' || exit 5
        \\cd "$(dirname "$0")"
        \\cmp expected -
    ;
    try dir.writeFile(t.io, .{ .sub_path = "service", .data = script ++ "\n" ++ action ++ "\n" });
    const path = try dir.realPathFileAlloc(t.io, "service", t.allocator);
    errdefer t.allocator.free(path);
    const mode = try std.process.run(t.allocator, t.io, .{ .argv = &.{ "/bin/chmod", "700", path } });
    defer t.allocator.free(mode.stdout);
    defer t.allocator.free(mode.stderr);
    try t.expect(mode.term.success());
    return path;
}

const sample: api.Request = .{
    .cwd = "/tmp",
    .entry = .{ .stdin = .{ .contents = "", .resolve_dir = "/tmp" } },
    .flags = &.{"--bundle"},
};

fn expectPacket(dir: std.Io.Dir, req: api.Request) !void {
    var expected = req;
    expected.flags = &.{ "--bundle", "--log-level=silent" };
    const data = try wire.encode(t.allocator, expected);
    defer t.allocator.free(data);
    try dir.writeFile(t.io, .{ .sub_path = "expected", .data = data });
}

test "large request and reply survive pipe boundaries and outlive the request" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try reply(tmp.dir);
    const exe = try service(tmp.dir, "cat reply");
    defer t.allocator.free(exe);

    var result = blk: {
        const bytes = try t.allocator.alloc(u8, 512 * 1024);
        defer t.allocator.free(bytes);
        @memset(bytes, 'x');
        var req = sample;
        req.entry.stdin.contents = bytes;
        try expectPacket(tmp.dir, req);
        break :blk try api.build(t.allocator, t.io, exe, req);
    };
    defer result.deinit();
    try t.expectEqual(0, result.errors.len);
    try t.expectEqual(0, result.warnings.len);
    try t.expectEqual(output_size, result.output.?.len);
    try t.expectEqual(output_size, std.mem.count(u8, result.output.?, "!"));
}

fn rejected(comptime action: Text, expected: anyerror) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try reply(tmp.dir);
    try expectPacket(tmp.dir, sample);
    const exe = try service(tmp.dir, action);
    defer t.allocator.free(exe);
    try t.expectError(expected, api.build(t.allocator, t.io, exe, sample));
}

test "reject a valid frame when the process failed or wrote to stderr" {
    try rejected("cat reply; exit 7", error.ServiceFailed);
    try rejected("echo unexpected >&2; cat reply", error.ServiceFailed);
}

test "reject a truncated frame and wrong service handshake" {
    try rejected("head -c 19 reply", error.InvalidResponse);
    try rejected("printf '\\006\\000\\000\\0000.28.1'", error.WrongVersion);
}

test "stop reading a service response beyond the byte limit" {
    const action = std.fmt.comptimePrint("exec head -c {d} /dev/zero", .{api.max_response + 1});
    try rejected(action, error.ResponseTooLarge);
}
