const std = @import("std");

const Containment = struct {
    boundary: []const u8,
    target: []const u8,
};

pub fn relativeTo(options: *const Containment) ?[]const u8 {
    if (!contains(options)) return null;
    const suffix = options.target[options.boundary.len..];
    for (suffix, 0..) |byte, index| {
        if (!std.Io.Dir.path.isSep(byte)) return suffix[index..];
    }
    return null;
}

pub fn contains(options: *const Containment) bool {
    const boundary = options.boundary;
    const target = options.target;
    if (std.mem.eql(u8, boundary, target)) return true;
    if (boundary.len == 0 or target.len <= boundary.len) return false;
    if (!std.mem.startsWith(u8, target, boundary)) return false;
    if (std.Io.Dir.path.isSep(boundary[boundary.len - 1])) return true;
    return std.Io.Dir.path.isSep(target[boundary.len]);
}

pub fn isText(bytes: []const u8) bool {
    return std.mem.findScalar(u8, bytes, 0) == null and std.unicode.utf8ValidateSlice(bytes);
}

pub fn truncate(text: []const u8, bytes_max: usize) []const u8 {
    if (text.len <= bytes_max) return text;
    const prefix = text[0..bytes_max];
    var start = bytes_max;
    while (start > bytes_max -| 3 and text[start] & 0xC0 == 0x80) start -= 1;
    if (start == bytes_max) return prefix;

    const tail = text[start..];
    const length = std.unicode.utf8ByteSequenceLength(tail[0]) catch return prefix;
    if (length <= bytes_max - start or length > tail.len) return prefix;
    if (!std.unicode.utf8ValidateSlice(tail[0..length])) return prefix;
    return text[0..start];
}

pub fn lines(text: []const u8) usize {
    if (text.len == 0) return 0;
    const breaks = std.mem.count(u8, text, "\n");
    return if (text[text.len - 1] == '\n') breaks else breaks + 1;
}

test relativeTo {
    try std.testing.expectEqualStrings(
        "src/App.zig",
        relativeTo(&.{ .boundary = "/work", .target = "/work/src/App.zig" }).?,
    );
    try std.testing.expectEqualStrings(
        "src/App.zig",
        relativeTo(&.{ .boundary = "/work/", .target = "/work/src/App.zig" }).?,
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        relativeTo(&.{ .boundary = "/work", .target = "/workspace/App.zig" }),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        relativeTo(&.{ .boundary = "/work", .target = "/work" }),
    );
    try std.testing.expectEqual(
        @as(?[]const u8, null),
        relativeTo(&.{ .boundary = "", .target = "/work/App.zig" }),
    );
}

test "relativeTo skips only the separators at the boundary" {
    try std.testing.expectEqualStrings(
        "src/a",
        relativeTo(&.{ .boundary = "/work", .target = "/work//src/a" }).?,
    );
    try std.testing.expectEqualStrings(
        "src//a",
        relativeTo(&.{ .boundary = "/work/", .target = "/work///src//a" }).?,
    );
    try std.testing.expect(relativeTo(&.{ .boundary = "/work", .target = "/work///" }) == null);
}

test contains {
    try std.testing.expect(contains(&.{ .boundary = "/repo", .target = "/repo" }));
    try std.testing.expect(contains(&.{ .boundary = "/repo", .target = "/repo/file" }));
    try std.testing.expect(!contains(&.{ .boundary = "/repo", .target = "/repository/file" }));
    try std.testing.expect(contains(&.{ .boundary = "/", .target = "/outside" }));
    try std.testing.expect(!contains(&.{ .boundary = "", .target = "/outside" }));
}

test isText {
    try std.testing.expect(isText(""));
    try std.testing.expect(isText("caf\xC3\xA9\n"));
    try std.testing.expect(!isText("a\x00b"));
    try std.testing.expect(!isText("caf\xE9"));
}

test truncate {
    try std.testing.expectEqualStrings("a", truncate("a\xC3\xA9", 2));
    try std.testing.expectEqualStrings("a\xC3\xA9", truncate("a\xC3\xA9", 3));
    try std.testing.expectEqualStrings("a\xC3\xA9", truncate("a\xC3\xA9", 10));
    try std.testing.expectEqualStrings("", truncate("", 5));
}

test lines {
    try std.testing.expectEqual(@as(usize, 0), lines(""));
    try std.testing.expectEqual(@as(usize, 1), lines("a"));
    try std.testing.expectEqual(@as(usize, 1), lines("a\n"));
    try std.testing.expectEqual(@as(usize, 3), lines("a\nb\nc"));
    try std.testing.expectEqual(@as(usize, 3), lines("a\nb\nc\n"));
    try std.testing.expectEqual(@as(usize, 2), lines("a\n\n"));
}
