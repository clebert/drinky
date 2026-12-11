const std = @import("std");

const application = @import("application");

pub const Roots = struct {
    working_directory: []const u8 = "",
    home_directory: []const u8 = "",
};

pub const Target = struct {
    account: usize,
    server: ?[]const u8 = null,

    pub fn format(self: Target, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll(application.query.accountId(self.account));
        if (self.server) |server| try writer.print("/{s}", .{server});
    }
};

pub fn path(
    gpa: std.mem.Allocator,
    target: []const u8,
    roots: *const Roots,
) error{OutOfMemory}![]u8 {
    const working = roots.working_directory;
    const home = roots.home_directory;
    if (application.support.paths.relativeTo(&.{
        .boundary = working,
        .target = target,
    })) |relative| return gpa.dupe(u8, relative);
    if (application.support.paths.relativeTo(&.{ .boundary = home, .target = target })) |relative|
        return gpa.print("~/{s}", .{relative});
    if (home.len > 0 and application.support.paths.contains(&.{
        .boundary = home,
        .target = target,
    })) return gpa.dupe(u8, "~");
    return gpa.dupe(u8, target);
}

pub fn durationSeconds(buffer: []u8, milliseconds: i64) []const u8 {
    const total: u64 = @intCast(@max(milliseconds, 0));
    const seconds = @divFloor(total, std.time.ms_per_s);
    if (seconds < std.time.s_per_min)
        return std.mem.print(buffer, "{d}s", .{seconds}) catch unreachable;
    return std.mem.print(buffer, "{d}m {d}s", .{
        @divFloor(seconds, std.time.s_per_min),
        @mod(seconds, std.time.s_per_min),
    }) catch unreachable;
}

pub fn coarseDuration(buffer: []u8, seconds: u64) []const u8 {
    const unit: struct { size: u64, suffix: []const u8 } = if (seconds < std.time.s_per_hour)
        .{ .size = std.time.s_per_min, .suffix = "m" }
    else if (seconds < std.time.s_per_day)
        .{ .size = std.time.s_per_hour, .suffix = "h" }
    else
        .{ .size = std.time.s_per_day, .suffix = "d" };
    return std.mem.print(buffer, "{d}{s}", .{ @divFloor(seconds, unit.size), unit.suffix }) catch
        unreachable;
}

pub fn singleLine(text: []u8) []u8 {
    var writer: std.Io.Writer = .fixed(text);
    writeSingleLine(&writer, text) catch unreachable;
    return writer.buffered();
}

pub fn writeSingleLine(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var shown = false;
    var blank = false;
    for (text) |byte| {
        if (byte == ' ' or byte <= 0x1f or byte == 0x7f) {
            blank = shown;
            continue;
        }
        if (blank) try writer.writeByte(' ');
        try writer.writeByte(byte);
        shown = true;
        blank = false;
    }
}

test path {
    const gpa = std.testing.allocator;
    const roots: Roots = .{ .working_directory = "/home/you/work", .home_directory = "/home/you" };
    const cases = [_]struct { target: []const u8, expected: []const u8 }{
        .{ .target = "/home/you/work/src/App.zig", .expected = "src/App.zig" },
        .{ .target = "/home/you/.drinky/config.json", .expected = "~/.drinky/config.json" },
        .{ .target = "/home/you", .expected = "~" },
        .{ .target = "/home/yours/a.zig", .expected = "/home/yours/a.zig" },
        .{ .target = "/etc/hosts", .expected = "/etc/hosts" },
        .{ .target = "src/App.zig", .expected = "src/App.zig" },
    };
    for (cases) |case| {
        const shown = try path(gpa, case.target, &roots);
        defer gpa.free(shown);
        try std.testing.expectEqualStrings(case.expected, shown);
    }
    const bare = try path(gpa, "/home/you/work/src/App.zig", &.{});
    defer gpa.free(bare);
    try std.testing.expectEqualStrings("/home/you/work/src/App.zig", bare);
}

test durationSeconds {
    var buffer: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0s", durationSeconds(&buffer, 0));
    try std.testing.expectEqualStrings("0s", durationSeconds(&buffer, 999));
    try std.testing.expectEqualStrings("1s", durationSeconds(&buffer, 1_000));
    try std.testing.expectEqualStrings("30s", durationSeconds(&buffer, 30_400));
    try std.testing.expectEqualStrings("59s", durationSeconds(&buffer, 59_999));
    try std.testing.expectEqualStrings("1m 0s", durationSeconds(&buffer, 60_000));
    try std.testing.expectEqualStrings("2m 5s", durationSeconds(&buffer, 125_400));
    try std.testing.expectEqualStrings("60m 0s", durationSeconds(&buffer, 3_600_000));
    try std.testing.expectEqualStrings("0s", durationSeconds(&buffer, -1));
}

test coarseDuration {
    var buffer: [24]u8 = undefined;
    const cases = [_]struct { seconds: u64, text: []const u8 }{
        .{ .seconds = 59, .text = "0m" },
        .{ .seconds = 60, .text = "1m" },
        .{ .seconds = 3_599, .text = "59m" },
        .{ .seconds = 3_600, .text = "1h" },
        .{ .seconds = 86_399, .text = "23h" },
        .{ .seconds = 86_400, .text = "1d" },
        .{ .seconds = 40 * 86_400, .text = "40d" },
    };
    for (cases) |case|
        try std.testing.expectEqualStrings(case.text, coarseDuration(&buffer, case.seconds));
}
