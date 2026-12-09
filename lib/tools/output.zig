const std = @import("std");

const core = @import("core");

const replacement = "\u{FFFD}";

pub fn sentence(
    gpa: std.mem.Allocator,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!core.Tool.Output {
    return .{ .content = try gpa.print(format, args) };
}

pub fn failure(
    gpa: std.mem.Allocator,
    reason: core.Tool.Condition,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!core.Tool.Output {
    return .{
        .content = try gpa.print(format, args),
        .conditions = .initOne(reason),
    };
}

pub fn cannot(
    gpa: std.mem.Allocator,
    err: anyerror,
    comptime verb: []const u8,
    path: []const u8,
) error{ Canceled, OutOfMemory }!core.Tool.Output {
    if (err == error.Canceled) return error.Canceled;
    if (err == error.OutOfMemory) return error.OutOfMemory;
    const shown = if (path.len == 0) "an empty path" else path;
    return failure(
        gpa,
        condition(err),
        "Drinky could not " ++ verb ++ " {s} because of error {s}.",
        .{ shown, @errorName(err) },
    );
}

fn condition(err: anyerror) core.Tool.Condition {
    return switch (err) {
        error.FileNotFound => .path_missing,
        error.IsDir, error.NotDir => .path_not_file,
        else => .failed,
    };
}

pub fn sanitize(gpa: std.mem.Allocator, input: []const u8) ![]u8 {
    var output_writer: std.Io.Writer.Allocating = .init(gpa);
    errdefer output_writer.deinit();
    var index: usize = 0;
    while (index < input.len) {
        const byte = input[index];
        if (byte == '\n' or byte == '\t') {
            try output_writer.writer.writeByte(byte);
            index += 1;
        } else if (byte == 0x1b) {
            index = controlSequenceEnd(input, index) orelse (index + 1);
        } else if (byte < 0x20 or byte == 0x7f) {
            index += 1;
        } else if (byte < 0x80) {
            try output_writer.writer.writeByte(byte);
            index += 1;
        } else if (decodeAt(input, index)) |length| {
            try output_writer.writer.writeAll(input[index .. index + length]);
            index += length;
        } else {
            try output_writer.writer.writeAll(replacement);
            index += 1;
        }
    }
    return output_writer.toOwnedSlice();
}

fn controlSequenceEnd(input: []const u8, start: usize) ?usize {
    std.debug.assert(start < input.len and input[start] == 0x1b);
    if (input.len - start < 3 or input[start + 1] != '[') return null;

    var index = start + 2;
    while (index < input.len and input[index] >= 0x30 and input[index] <= 0x3f) {
        index += 1;
    }
    while (index < input.len and input[index] >= 0x20 and input[index] <= 0x2f) {
        index += 1;
    }
    if (index < input.len and input[index] >= 0x40 and input[index] <= 0x7e) {
        return index + 1;
    }
    return null;
}

fn decodeAt(bytes: []const u8, index: usize) ?usize {
    const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return null;
    if (index + length > bytes.len) return null;
    const sequence = bytes[index .. index + length];
    _ = std.unicode.utf8Decode(sequence) catch return null;
    return length;
}

test "a failure carries its sentence and one failing condition" {
    const gpa = std.testing.allocator;
    const failed = try failure(gpa, .path_not_text, "Drinky cannot read {s}.", .{"a.bin"});
    defer failed.deinit(gpa);
    try std.testing.expect(failed.hasFailure());
    try std.testing.expectEqualStrings("Drinky cannot read a.bin.", failed.content);
    try std.testing.expect(failed.conditions.eql(.initOne(.path_not_text)));
    try std.testing.expectEqual(@as(usize, 0), failed.measures.count());

    const noted = try sentence(gpa, "Drinky wrote {s}.", .{"a.zig"});
    defer noted.deinit(gpa);
    try std.testing.expect(!noted.hasFailure());
    try std.testing.expectEqual(@as(usize, 0), noted.conditions.count());
}

test "cannot names an empty path and maps the error to a condition" {
    const gpa = std.testing.allocator;
    const missing = try cannot(gpa, error.FileNotFound, "read", "");
    defer missing.deinit(gpa);
    try std.testing.expectEqualStrings(
        "Drinky could not read an empty path because of error FileNotFound.",
        missing.content,
    );
    try std.testing.expect(missing.conditions.eql(.initOne(.path_missing)));

    const directory = try cannot(gpa, error.IsDir, "read", "src");
    defer directory.deinit(gpa);
    try std.testing.expect(directory.conditions.eql(.initOne(.path_not_file)));

    const denied = try cannot(gpa, error.AccessDenied, "write", "a.zig");
    defer denied.deinit(gpa);
    try std.testing.expect(denied.conditions.eql(.initOne(.failed)));

    try std.testing.expectError(error.Canceled, cannot(gpa, error.Canceled, "read", "a.zig"));
}

test "sanitize keeps text, drops controls, and replaces invalid bytes" {
    const gpa = std.testing.allocator;
    const input = [_]u8{ 'a', '\t', 'b', '\r', '\n', 0x1b, 0xff, '!' };
    const clean = try sanitize(gpa, &input);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("a\tb\n" ++ replacement ++ "!", clean);
}

test "sanitize strips complete terminal control sequences" {
    const gpa = std.testing.allocator;
    const input = "\x1b[1mBACKLOG.md:1:1: \x1b[31merror:\x1b[0m " ++
        "\x1b[?25lhidden cursor\x1b[2 q";
    const clean = try sanitize(gpa, input);
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("BACKLOG.md:1:1: error: hidden cursor", clean);
}

test "sanitize preserves malformed terminal control sequence tails" {
    const gpa = std.testing.allocator;
    const clean = try sanitize(gpa, "\x1b[ 3m\n\x1b[31");
    defer gpa.free(clean);
    try std.testing.expectEqualStrings("[ 3m\n[31", clean);
}
