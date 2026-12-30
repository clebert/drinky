const std = @import("std");

const Record = @import("Record.zig");

const Reports = @This();

subject: Record.Event.Subject,
items: std.ArrayList(Record.Event) = .empty,

pub const count_max = 1024;

pub fn deinit(self: *Reports, gpa: std.mem.Allocator) void {
    for (self.items.items) |*event| event.deinit(gpa);
    self.items.deinit(gpa);
    self.* = undefined;
}

pub fn events(self: *const Reports) []const Record.Event {
    return self.items.items;
}

pub fn add(
    self: *Reports,
    gpa: std.mem.Allocator,
    event: *const Record.Event,
) error{OutOfMemory}!void {
    const owned: Record.Event = switch (self.items.items.len) {
        count_max => return,
        count_max - 1 => .{ .reports_omitted = self.subject },
        else => try event.dupe(gpa),
    };
    errdefer owned.deinit(gpa);
    try self.items.append(gpa, owned);
}

test "the reports stop at their cap with one event that names the omission" {
    const gpa = std.testing.allocator;
    var reports: Reports = .{ .subject = .skills };
    defer reports.deinit(gpa);

    const path = "/skills/demo/SKILL.md";
    var source = path.*;
    try reports.add(gpa, &.{ .skill_report = .{ .not_text = &source } });
    source[0] = 'x';
    for (1..count_max + 8) |index|
        try reports.add(gpa, &.{ .skill_report = .{ .count_capped = index } });

    const retained = reports.events();
    try std.testing.expectEqual(@as(usize, count_max), retained.len);
    try std.testing.expectEqualStrings(path, retained[0].skill_report.not_text);
    for (1..count_max - 1) |index| {
        try std.testing.expectEqual(
            Record.Event{ .skill_report = .{ .count_capped = index } },
            retained[index],
        );
    }
    try std.testing.expectEqual(
        Record.Event{ .reports_omitted = .skills },
        retained[count_max - 1],
    );
}
