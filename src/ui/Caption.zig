const std = @import("std");

const terminal = @import("terminal");

const attribute = @import("attribute.zig");
const paint = @import("paint.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

const Caption = @This();

title: ?Title = null,
controls: []const u8,
rows_max: usize = std.math.maxInt(usize),

pub const Title = struct {
    text: []const u8,
    keep_first_control: bool = false,
};

const Layout = struct {
    rows: usize = 0,
    inline_controls: []const u8 = "",
    lines: ControlLines,
};

const ControlLines = struct {
    rest: []const u8,
    columns: usize,

    fn next(self: *ControlLines) ?[]const u8 {
        if (self.rest.len == 0) return null;
        const row = paint.packRow(self.rest, self.columns, .keep);
        const line = self.rest[0..row.end];
        self.rest = self.rest[row.next..];
        return line;
    }
};

pub fn rows(self: *const Caption, columns: usize) usize {
    return self.layout(columns).rows;
}

pub fn render(self: *const Caption, placement: *const paint.Placement) !usize {
    var arrangement = self.layout(placement.columns);
    const sink = placement.sink;
    for (0..arrangement.rows) |index| {
        const line = placement.base + index;
        const maybe_title = if (index == 0) self.title else null;
        const controls = if (maybe_title != null)
            arrangement.inline_controls
        else
            arrangement.lines.next().?;
        if (!placement.begin(line)) continue;
        if (maybe_title) |title| {
            try role.apply(sink, .accent);
            try writeHeadText(sink, title.text, placement.columns);
            try attribute.apply(sink, .reset);
        }
        if (controls.len != 0) {
            try role.apply(sink, .muted);
            if (maybe_title != null) try sink.text(paint.separator);
            try writeHeadText(sink, controls, placement.columns - sink.columns_written);
            try attribute.apply(sink, .reset);
        }
        placement.end(line);
    }
    return arrangement.rows;
}

fn layout(self: *const Caption, columns: usize) Layout {
    var result: Layout = .{ .lines = .{ .rest = self.controls, .columns = columns } };
    if (self.rows_max == 0) return result;
    if (self.title) |title| {
        result.rows = 1;
        const gap = terminal.width.ofText(paint.separator);
        const room = columns -| terminal.width.ofText(title.text) -| gap;
        const inline_controls = if (std.mem.findScalar(u8, title.text, '\n') == null)
            packedSpan(self.controls, room)
        else
            "";
        if (self.rows_max == 1 or inline_controls.len == self.controls.len) {
            result.inline_controls = inline_controls;
            return result;
        }
        if (title.keep_first_control and inline_controls.len != 0) {
            const end = std.mem.find(u8, self.controls, paint.separator).?;
            result.inline_controls = self.controls[0..end];
            result.lines.rest = self.controls[end + paint.separator.len ..];
        }
    }
    var lines = result.lines;
    while (result.rows < self.rows_max and lines.next() != null) result.rows += 1;
    return result;
}

fn packedSpan(text: []const u8, room: usize) []const u8 {
    if (text.len == 0 or std.mem.findScalar(u8, text, '\n') != null) return "";
    return text[0..paint.packRow(text, room, .drop).end];
}

fn writeHeadText(sink: *terminal.View.Sink, text: []const u8, columns_max: usize) !void {
    const shown = paint.headCut(text, columns_max);
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
}

test "a wide caption keeps its accent title and muted controls on one row" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Effort" },
        .controls = "↑/↓: Move · Enter: Select · Esc: Cancel",
    };
    try std.testing.expectEqual(@as(usize, 1), caption.rows(80));

    const painted = try rendered(gpa, &caption, 80);
    defer gpa.free(painted);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, painted, "\r\n"));
    const title = comptime role.sequence(.accent) ++ "Effort\x1b[0m";
    const controls = comptime role.sequence(.muted) ++ " · ↑/↓: Move";
    try testing.expectShows(painted, &.{title});
    try testing.expectShows(painted, &.{controls});
}

fn rendered(gpa: std.mem.Allocator, caption: *const Caption, columns: usize) ![]u8 {
    var rig: testing.Rig = undefined;
    rig.init(gpa);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 20 });
    _ = try caption.render(&placement);
    return gpa.dupe(u8, try rig.painted());
}

fn plainRendered(gpa: std.mem.Allocator, caption: *const Caption, columns: usize) ![]u8 {
    const painted = try rendered(gpa, caption, columns);
    defer gpa.free(painted);
    return terminal.testing.plainText(gpa, painted);
}

test "the first overflow separates the title from the complete control legend" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Effort" },
        .controls = "↑/↓: Move · Enter: Select · Esc: Cancel",
    };
    try std.testing.expectEqual(@as(usize, 2), caption.rows(40));
    const plain = try plainRendered(gpa, &caption, 40);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "Effort\r\n↑/↓: Move · Enter: Select · Esc: Cancel",
        plain,
    );
}

test "a narrow caption cuts its one-row title and packs whole controls" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Model: anthropic-claude" },
        .controls = "↑/↓: Move · Enter: Select · Esc: Cancel",
    };
    try std.testing.expectEqual(@as(usize, 4), caption.rows(14));
    const plain = try plainRendered(gpa, &caption, 14);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "Model: anthro…\r\n↑/↓: Move\r\nEnter: Select\r\nEsc: Cancel",
        plain,
    );
}

test "a lone overwide control segment cuts and never wraps on" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Effort" },
        .controls = "↑/↓: Move · Enter: Select · Esc: Cancel",
    };
    try std.testing.expectEqual(@as(usize, 4), caption.rows(8));
    const plain = try plainRendered(gpa, &caption, 8);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "Effort\r\n↑/↓: Mo…\r\nEnter: …\r\nEsc: Ca…",
        plain,
    );
}

test "a bounded split drops the control segments past its row bound" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Model: anthropic-claude" },
        .controls = "↑/↓: Move · Enter: Select · Esc: Cancel",
        .rows_max = 3,
    };
    try std.testing.expectEqual(@as(usize, 3), caption.rows(14));
    const plain = try plainRendered(gpa, &caption, 14);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings(
        "Model: anthro…\r\n↑/↓: Move\r\nEnter: Select",
        plain,
    );
}

test "a bounded caption keeps one title row before the controls" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "Model: anthropic-claude" },
        .controls = "Esc: Close",
        .rows_max = 2,
    };
    try std.testing.expectEqual(@as(usize, 2), caption.rows(14));
    const plain = try plainRendered(gpa, &caption, 14);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("Model: anthro…\r\nEsc: Close", plain);
}

test "a one-row caption drops whole segments and keeps the title longest" {
    const gpa = std.testing.allocator;
    const caption: Caption = .{
        .title = .{ .text = "System prompt" },
        .controls = "Esc: Close · M: Source · ↑/↓: Scroll · PgUp/PgDn: Page · Home/End: Jump",
        .rows_max = 1,
    };
    const ladder = [_]struct { columns: usize, row: []const u8 }{
        .{
            .columns = 87,
            .row = "System prompt · Esc: Close · M: Source · ↑/↓: Scroll · " ++
                "PgUp/PgDn: Page · Home/End: Jump",
        },
        .{
            .columns = 70,
            .row = "System prompt · Esc: Close · M: Source · ↑/↓: Scroll · PgUp/PgDn: Page",
        },
        .{ .columns = 52, .row = "System prompt · Esc: Close · M: Source · ↑/↓: Scroll" },
        .{ .columns = 38, .row = "System prompt · Esc: Close · M: Source" },
        .{ .columns = 26, .row = "System prompt · Esc: Close" },
        .{ .columns = 25, .row = "System prompt" },
        .{ .columns = 13, .row = "System prompt" },
        .{ .columns = 9, .row = "System p…" },
    };
    for (ladder) |step| {
        try std.testing.expectEqual(@as(usize, 1), caption.rows(step.columns));
        const plain = try plainRendered(gpa, &caption, step.columns);
        defer gpa.free(plain);
        try std.testing.expectEqualStrings(step.row, plain);
    }
}
