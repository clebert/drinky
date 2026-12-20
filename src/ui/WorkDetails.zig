const std = @import("std");
const application = @import("application");
const terminal = @import("terminal");
const format = @import("../format.zig");
const reference = @import("../reference.zig");
const agent = @import("agent.zig");
const attribute = @import("attribute.zig");
const paint = @import("paint.zig");
const role = @import("role.zig");
const testing = @import("testing.zig");

const WorkDetails = @This();

buffer: [application.Live.subagents_max]Line = undefined,
count: usize = 0,
text: []const u8 = "",

const narrow_columns_max = 40;

const Line = union(enum) {
    task: Task,
    command: Command,

    const Task = struct {
        start: usize,
        label_end: usize,
        value_end: usize,
        required_end: usize,
        fields: paint.Metadata.Fields = .{},
        result: ?role.Name = null,
    };

    const Command = struct {
        id: u64,
        start: usize,
        label_end: usize,
        description_start: usize,
        value_end: usize,
        time_end: usize,
        timeout_end: usize,
        end: usize,
    };
};

pub const Options = struct {
    parallel: bool,
    verbose: bool,
    now_ms: i64,
};

pub const RenderedCommand = struct { id: u64, line: usize };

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
        var line: Line.Task = .{
            .start = start + 1,
            .label_end = label_end,
            .value_end = value_end,
            .required_end = value_end,
        };
        switch (call.phase) {
            .pending => unreachable,
            .running => |*running| {
                if (!options.verbose and !options.parallel) {
                    var time_buffer: [24]u8 = undefined;
                    const time = format.durationSeconds(
                        &time_buffer,
                        options.now_ms - running.started_ms,
                    );
                    try writer.print(paint.separator ++ "Time: {s}", .{time});
                    line.fields.append(.{ .end = writer.buffered().len });
                }
                if (options.parallel) {
                    const report = if (running.progress) |*progress| switch (progress.*) {
                        .subagent => |*subagent| subagent,
                        .bash => unreachable,
                    } else null;
                    const phase = if (report) |shown| @tagName(shown.phase) else "starting";
                    try writer.print(paint.separator ++ "Phase: {s}", .{phase});
                    line.fields.append(.{ .end = writer.buffered().len });
                    if (report) |shown| try agent.write(writer, &line.fields, &shown.agent);
                }
            },
            .finished => |*finished| {
                try writer.print(" ({t})", .{finished.status});
                line.result = switch (finished.status) {
                    .complete => .success,
                    .partial, .canceled => .warning,
                    .failed => .@"error",
                };
                line.required_end = writer.buffered().len;
                if (options.parallel) {
                    var time_buffer: [24]u8 = undefined;
                    const time = format.durationSeconds(
                        &time_buffer,
                        finished.ended_ms - finished.started_ms,
                    );
                    try writer.print(paint.separator ++ "Time: {s}", .{time});
                    line.fields.append(.{ .end = writer.buffered().len });
                }
                if (finished.agent) |*shown| try agent.write(writer, &line.fields, shown);
            },
        }
        self.buffer[self.count] = .{ .task = line };
        self.count += 1;
        if (self.count == self.buffer.len) return;
    }
    const command = live.runningCommand() orelse return;
    const timing = command.timing orelse return;
    if (options.now_ms - timing.started_ms < reference.command_stop_delay_ms) return;
    const start = writer.buffered().len;
    try writer.writeAll("\nBash");
    const label_end = writer.buffered().len;
    try writer.writeAll(": ");
    const description_start = writer.buffered().len;
    try format.writeSingleLine(writer, command.description);
    if (writer.buffered().len == description_start) try writer.writeAll("bash");
    const value_end = writer.buffered().len;
    var buffer: [24]u8 = undefined;
    if (!options.verbose or self.count > 0) {
        const time = format.durationSeconds(&buffer, options.now_ms - timing.started_ms);
        try writer.print(paint.separator ++ "Time: {s}", .{time});
    }
    const time_end = writer.buffered().len;
    const left_ms = @max(timing.deadline_ms - options.now_ms, 0);
    const second = std.time.ms_per_s;
    const timeout = format.durationSeconds(&buffer, @divCeil(left_ms, second) * second);
    try writer.print(paint.separator ++ "Timeout: {s}", .{timeout});
    const timeout_end = writer.buffered().len;
    try writer.writeAll(paint.separator ++ reference.stop_command_hint);
    self.buffer[self.count] = .{ .command = .{
        .id = timing.command_id,
        .start = start + 1,
        .label_end = label_end,
        .description_start = description_start,
        .value_end = value_end,
        .time_end = time_end,
        .timeout_end = timeout_end,
        .end = writer.buffered().len,
    } };
    self.count += 1;
}

pub fn render(self: *const WorkDetails, placement: *const paint.Placement) !?RenderedCommand {
    const text = self.text;
    const lines = self.buffer[0..self.count];
    var rendered: ?RenderedCommand = null;
    for (lines, 0..) |*line, index| {
        const row = placement.base + 1 + index;
        if (!placement.begin(row)) continue;
        switch (line.*) {
            .task => |*task| try renderTask(text, task, placement),
            .command => |*command| {
                try renderCommand(text, command, placement);
                rendered = .{ .id = command.id, .line = row };
            },
        }
        placement.end(row);
    }
    return rendered;
}

fn renderTask(
    text: []const u8,
    line: *const Line.Task,
    placement: *const paint.Placement,
) !void {
    const sink = placement.sink;
    const columns = placement.columns;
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
    if (line.result) |result| {
        try role.apply(sink, result);
        try attribute.apply(sink, .dim);
        if (room >= sink.columns_written) try sink.text(required);
        try attribute.apply(sink, .reset);
    }
    if (line.fields.count == 0) return;
    try role.apply(sink, .muted);
    try paint.metadataFields(sink, line.fields.items(), &.{
        .text = text,
        .start = line.required_end,
        .room = columns -| sink.columns_written,
    });
    try attribute.apply(sink, .reset);
}

fn renderCommand(
    text: []const u8,
    line: *const Line.Command,
    placement: *const paint.Placement,
) !void {
    const sink = placement.sink;
    const columns = placement.columns;
    const hint = text[line.timeout_end..line.end];
    const hint_columns = terminal.width.ofText(hint);
    const description = text[line.description_start..line.value_end];
    const full_metadata = text[line.value_end..line.timeout_end];
    const time_metadata = text[line.value_end..line.time_end];
    const full_label = text[line.start..line.description_start];
    const compact_label = text[line.start..line.label_end];
    const full_label_columns = terminal.width.ofText(full_label);
    const compact_label_columns = terminal.width.ofText(compact_label);
    const hint_shown = columns >= compact_label_columns + hint_columns;
    const hint_columns_shown = if (hint_shown) hint_columns else 0;
    var metadata: []const u8 = "";
    var body_room: usize = 0;
    if (columns >= full_label_columns + hint_columns_shown) {
        const room = columns - full_label_columns - hint_columns_shown;
        body_room = room;
        if (columns > narrow_columns_max and
            terminal.width.ofText(description) + terminal.width.ofText(full_metadata) <= room)
        {
            metadata = full_metadata;
            body_room = room - terminal.width.ofText(full_metadata);
        } else if (terminal.width.ofText(description) +
            terminal.width.ofText(time_metadata) <= room)
        {
            metadata = time_metadata;
            body_room = room - terminal.width.ofText(time_metadata);
        }
    }
    const shown = paint.cut(description, body_room);
    const show_description = body_room > 0 and (shown.kept.len != 0 or !shown.shortened);
    if (!show_description) {
        try writeCommandLabel(sink, compact_label, columns);
        if (hint_shown) {
            try role.apply(sink, .muted);
            try sink.text(hint);
            try attribute.apply(sink, .reset);
        }
        return;
    }
    try writeCommandLabel(sink, full_label, columns);
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
    try role.apply(sink, .muted);
    try sink.text(metadata);
    if (hint_shown) try sink.text(hint);
    try attribute.apply(sink, .reset);
}

fn writeCommandLabel(
    sink: *terminal.View.Sink,
    label: []const u8,
    columns: usize,
) !void {
    const shown = paint.cut(label, columns);
    try role.apply(sink, .activity);
    try attribute.apply(sink, .dim);
    try sink.text(shown.kept);
    try shown.writeEllipsis(sink);
    try attribute.apply(sink, .reset);
}

test "a single running task row shows time only in compact mode" {
    const call: application.Live.Call = .{
        .name = "readonly_subagent",
        .argument_bytes = 0,
        .opened_ms = 0,
        .phase = .{ .running = .{ .started_ms = 1_000 } },
        .purpose = .{ .task = "Review the change" },
    };
    for ([_]bool{ false, true }) |verbose| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var details: WorkDetails = .{};
        try details.write(&writer, &.{ .calls = &.{call} }, .{
            .parallel = false,
            .verbose = verbose,
            .now_ms = 73_000,
        });
        const expected = if (verbose)
            "\nTask: Review the change"
        else
            "\nTask: Review the change · Time: 1m 12s";
        try std.testing.expectEqualStrings(expected, writer.buffered());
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

test "a narrow task row keeps its state color and the context that fits" {
    const cases = [_]struct {
        finished: application.Live.Call.Finished,
        suffix: []const u8,
        color: []const u8,
    }{
        .{
            .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .complete },
            .suffix = " (complete)",
            .color = role.sequence(.success),
        },
        .{
            .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .partial },
            .suffix = " (partial)",
            .color = role.sequence(.warning),
        },
        .{
            .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .canceled },
            .suffix = " (canceled)",
            .color = role.sequence(.warning),
        },
        .{
            .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .failed },
            .suffix = " (failed)",
            .color = role.sequence(.@"error"),
        },
    };
    for (cases) |case| {
        var finished = case.finished;
        finished.agent = .{
            .model = "a/reviewer",
            .effort = .high,
            .context = .{ .tokens = 90, .window = 100 },
        };
        const call: application.Live.Call = .{
            .name = "readonly_subagent",
            .argument_bytes = 0,
            .opened_ms = 0,
            .phase = .{ .finished = finished },
            .purpose = .{ .task = "Check" },
        };
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        var details: WorkDetails = .{};
        try details.write(&writer, &.{ .calls = &.{call} }, .{
            .parallel = true,
            .verbose = false,
            .now_ms = 2_000,
        });
        details.text = writer.buffered();
        var rig: testing.Rig = undefined;
        rig.init(std.testing.allocator);
        defer rig.deinit();
        const placement = try rig.begin(&.{ .columns = 60, .rows = 4 });
        _ = try details.render(&placement);
        const painted = try rig.painted();
        const expected = try std.testing.allocator.print("{s}\x1b[2m{s}", .{
            case.color,
            case.suffix,
        });
        defer std.testing.allocator.free(expected);
        try testing.expectShows(painted, &.{expected});
        const plain = try rig.plain();
        try testing.expectShows(plain, &.{" · Time: 1s"});
        try testing.expectShows(plain, &.{" · Context: 90%"});
        try testing.expectHides(plain, &.{"Model:"});
    }
}
