const std = @import("std");

pub fn pluralSuffix(count: u64) []const u8 {
    return if (count == 1) "" else "s";
}

pub inline fn repeat(
    comptime fragment: []const u8,
    comptime count: usize,
) *const [fragment.len * count]u8 {
    const fragments: [count][fragment.len]u8 = @splat(fragment.*);
    return @ptrCast(&fragments);
}

pub fn validPrefix(bytes: []const u8) []const u8 {
    var length = bytes.len;
    for (0..4) |_| {
        if (std.unicode.utf8ValidateSlice(bytes[0..length])) return bytes[0..length];
        if (length == 0) break;
        length -= 1;
    }
    return bytes;
}

pub fn duration(buffer: []u8, milliseconds: i64) []const u8 {
    const total: u64 = @intCast(@max(milliseconds, 0));
    if (total < std.time.ms_per_s)
        return std.mem.print(buffer, "{d}ms", .{total}) catch unreachable;
    if (total < std.time.ms_per_min) {
        const tenths = @divFloor(total, 100);
        return std.mem.print(buffer, "{d}.{d}s", .{
            @divFloor(tenths, 10),
            @mod(tenths, 10),
        }) catch unreachable;
    }
    const seconds = @divFloor(total, std.time.ms_per_s);
    return std.mem.print(buffer, "{d}m {d}s", .{
        @divFloor(seconds, std.time.s_per_min),
        @mod(seconds, std.time.s_per_min),
    }) catch unreachable;
}

test pluralSuffix {
    try std.testing.expectEqualStrings("s", pluralSuffix(0));
    try std.testing.expectEqualStrings("", pluralSuffix(1));
    try std.testing.expectEqualStrings("s", pluralSuffix(2));
}

test repeat {
    try std.testing.expectEqualStrings("", repeat("ab", 0));
    try std.testing.expectEqualStrings("é-é-é-", repeat("é-", 3));
}

test "a cut text keeps its valid UTF-8 prefix" {
    try std.testing.expectEqualStrings("abc", validPrefix("abc"));
    try std.testing.expectEqualStrings("a", validPrefix("a\xe2\x82"));
    try std.testing.expectEqualStrings("a€", validPrefix("a€"));
    try std.testing.expectEqualStrings("\x80\x80\x80\x80\x80", validPrefix("\x80\x80\x80\x80\x80"));
}

test duration {
    var buffer: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0ms", duration(&buffer, 0));
    try std.testing.expectEqualStrings("42ms", duration(&buffer, 42));
    try std.testing.expectEqualStrings("999ms", duration(&buffer, 999));
    try std.testing.expectEqualStrings("1.0s", duration(&buffer, 1_000));
    try std.testing.expectEqualStrings("41.6s", duration(&buffer, 41_600));
    try std.testing.expectEqualStrings("59.9s", duration(&buffer, 59_999));
    try std.testing.expectEqualStrings("1m 0s", duration(&buffer, 60_000));
    try std.testing.expectEqualStrings("2m 5s", duration(&buffer, 125_400));
    try std.testing.expectEqualStrings("0ms", duration(&buffer, -1));
}
