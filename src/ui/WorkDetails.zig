const std = @import("std");
const application = @import("application");
const terminal = @import("terminal");
const format = @import("../format.zig");
const reference = @import("../reference.zig");
const attribute = @import("attribute.zig");
const paint = @import("paint.zig");
const role = @import("role.zig");

const WorkDetails = @This();

buffer: [application.Live.subagents_max]Line = undefined,
count: usize = 0,
text: []const u8 = "",

const narrow_columns_max = 40;

const Line = struct {
    start: usize,
    label_end: usize,
    value_end: usize,
    required_end: usize,
    end: usize,
    result: ?role.Name = null,
};

pub const Options = struct {
    parallel: bool,
    verbose: bool,
    now_ms: i64,
};

const Command = struct {
    description: []const u8,
    timing: application.ToolProgress.Timing,
};

pub fn shownCommand(live: *const application.Live, now_ms: i64) ?Command {
    const command = live.runningCommand() orelse return null;
    const timing = command.timing orelse return null;
    if (now_ms - timing.started_ms < reference.command_caption_delay_ms) return null;
    return .{ .description = command.description, .timing = timing };
}

pub fn write(
    self: *WorkDetails,
    writer: *std.Io.Writer,
    live: *const application.Live,
    options: Options,
) std.Io.Writer.Error!void {
    self.count = 0;
    for (live.calls) |*call| {
        const task = call.task() orelse continue;
        const start = writer.buffered().len;
        try writer.writeByte('\n');
        if (options.parallel) {
            try writer.print("Task {d}: ", .{self.count + 1});
        } else try writer.writeAll("Task: ");
        const label_end = writer.buffered().len;
        try format.writeSingleLine(writer, task);
        if (writer.buffered().len == label_end) try writer.writeAll("Subagent");
        const value_end = writer.buffered().len;
        var line: Line = .{
            .start = start + 1,
            .label_end = label_end,
            .value_end = value_end,
            .required_end = value_end,
            .end = value_end,
        };
        switch (call.phase) {
            .pending => unreachable,
            .running => |*running| if (options.parallel) {
                const phase = if (running.progress) |*progress| switch (progress.*) {
                    .subagent => |*subagent| @tagName(subagent.phase),
                    .bash => unreachable,
                } else "starting";
                try writer.print(paint.separator ++ "Phase: {s}", .{phase});
                line.end = writer.buffered().len;
            },
            .finished => |finished| {
                try writer.print(" ({t})", .{finished.status});
                line.result = switch (finished.status) {
                    .complete => .success,
                    .partial, .canceled => .warning,
                    .failed => .@"error",
                };
                line.required_end = writer.buffered().len;
                line.end = line.required_end;
            },
        }
        self.buffer[self.count] = line;
        self.count += 1;
        if (self.count == self.buffer.len) return;
    }
    const command = shownCommand(live, options.now_ms) orelse return;
    const timing = command.timing;
    const start = writer.buffered().len;
    try writer.writeAll("\nBash: ");
    const label_end = writer.buffered().len;
    try format.writeSingleLine(writer, command.description);
    if (writer.buffered().len == label_end) try writer.writeAll("bash");
    const value_end = writer.buffered().len;
    var buffer: [24]u8 = undefined;
    if (!options.verbose or self.count > 0) {
        const time = format.durationSeconds(&buffer, options.now_ms - timing.started_ms);
        try writer.print(paint.separator ++ "Time: {s}", .{time});
    }
    const required_end = writer.buffered().len;
    const left_ms = @max(timing.deadline_ms - options.now_ms, 0);
    const second = std.time.ms_per_s;
    const timeout = format.durationSeconds(&buffer, @divCeil(left_ms, second) * second);
    try writer.print(paint.separator ++ "Timeout: {s}", .{timeout});
    self.buffer[self.count] = .{
        .start = start + 1,
        .label_end = label_end,
        .value_end = value_end,
        .required_end = required_end,
        .end = writer.buffered().len,
    };
    self.count += 1;
}

pub fn render(self: *const WorkDetails, placement: *const paint.Placement) !void {
    const text = self.text;
    const lines = self.buffer[0..self.count];
    const columns = placement.columns;
    for (lines, 0..) |line, index| {
        const row = placement.base + 1 + index;
        if (!placement.begin(row)) continue;
        const sink = placement.sink;
        const required = text[line.value_end..line.required_end];
        const room = columns -| terminal.width.ofText(required);
        const label = paint.cut(text[line.start..line.label_end], columns);
        try role.apply(sink, if (line.result != null) .muted else .activity);
        try attribute.apply(sink, .dim);
        try sink.text(label.kept);
        try label.writeEllipsis(sink);
        try attribute.apply(sink, .reset);
        const limit = if (room > sink.columns_written) room else columns;
        if (line.result != null) try role.apply(sink, .muted);
        if (limit > sink.columns_written) {
            const body = text[line.label_end..line.value_end];
            const value = paint.cut(body, limit - sink.columns_written);
            try sink.text(value.kept);
            try value.writeEllipsis(sink);
        }
        try attribute.apply(sink, .reset);
        try role.apply(sink, line.result orelse .muted);
        if (room >= sink.columns_written) try sink.text(required);
        if (columns > narrow_columns_max and line.end > line.required_end and
            terminal.width.ofText(text[line.start..line.end]) <= columns)
        {
            try sink.text(text[line.required_end..line.end]);
        }
        try attribute.apply(sink, .reset);
        placement.end(row);
    }
}

test "extra live tasks cannot overrun the detail rows" {
    const task: application.Live.Call = .{
        .name = "readonly_subagent",
        .argument_bytes = 0,
        .opened_ms = 0,
        .phase = .{ .running = .{ .started_ms = 0 } },
        .purpose = .{ .task = "Review the change" },
    };
    const calls: [application.Live.subagents_max + 1]application.Live.Call = @splat(task);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var details: WorkDetails = .{};
    try details.write(&writer, &.{ .calls = &calls }, .{
        .parallel = true,
        .verbose = false,
        .now_ms = 1,
    });
    try std.testing.expectEqual(application.Live.subagents_max, details.count);
    try std.testing.expectEqual(details.count, std.mem.count(u8, writer.buffered(), "Task "));
}
