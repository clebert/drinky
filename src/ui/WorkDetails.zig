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
        purpose: PurposeOffsets,
        required_end: usize,
        fields: paint.Metadata.Fields = .{},
        result: ?role.Name = null,
    };

    const Command = struct {
        id: u64,
        purpose: PurposeOffsets,
        time_end: usize,
        timeout_end: usize,
        end: usize,
    };
};

const PurposeOffsets = struct {
    start: usize,
    label_end: usize,
    end: usize,

    fn write(writer: *std.Io.Writer, comptime label: []const u8, options: *const struct {
        number: ?usize = null,
        description: ?[]const u8,
        fallback: []const u8,
    }) std.Io.Writer.Error!PurposeOffsets {
        const start = writer.buffered().len;
        try writer.writeAll("\n" ++ label);
        if (options.number) |number| try writer.print(" {d}", .{number});
        const label_end = writer.buffered().len;
        try writer.writeAll(paint.purpose_lead);
        const description_start = writer.buffered().len;
        if (options.description) |description| try format.writeSingleLine(writer, description);
        if (writer.buffered().len == description_start) try writer.writeAll(options.fallback);
        return .{ .start = start + 1, .label_end = label_end, .end = writer.buffered().len };
    }

    fn view(self: *const PurposeOffsets, text: []const u8) paint.Box.Purpose {
        return .{
            .label = text[self.start..self.label_end],
            .text = text[self.label_end + paint.purpose_lead.len .. self.end],
        };
    }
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
        const purpose = try PurposeOffsets.write(writer, paint.task_label, &.{
            .number = if (options.parallel) self.count + 1 else null,
            .description = task,
            .fallback = "Subagent",
        });
        var line: Line.Task = .{ .purpose = purpose, .required_end = purpose.end };
        switch (call.phase) {
            .pending => unreachable,
            .running => |*running| {
                const report = if (running.progress) |*progress| switch (progress.*) {
                    .subagent => |*subagent| subagent,
                    .bash => unreachable,
                } else null;
                if (options.parallel) {
                    const phase = if (report) |shown| @tagName(shown.phase) else "starting";
                    try writer.print(paint.separator ++ "Phase: {s}", .{phase});
                    line.fields.append(.{ .end = writer.buffered().len });
                } else if (!options.verbose) {
                    try writeElapsedTime(writer, options.now_ms - running.started_ms);
                    line.fields.append(.{ .end = writer.buffered().len });
                }
                if (report) |shown| try agent.write(writer, &line.fields, &shown.agent);
            },
            .finished => |*finished| {
                line.result = try paint.writeOutcome(writer, finished.status);
                line.required_end = writer.buffered().len;
                if (options.parallel) {
                    try writeElapsedTime(writer, finished.ended_ms - finished.started_ms);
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
    const purpose = try PurposeOffsets.write(writer, paint.command_label, &.{
        .description = command.description,
        .fallback = "bash",
    });
    if (!options.verbose or self.count > 0) {
        try writeElapsedTime(writer, options.now_ms - timing.started_ms);
    }
    const time_end = writer.buffered().len;
    const left_ms = @max(timing.deadline_ms - options.now_ms, 0);
    const second = std.time.ms_per_s;
    var buffer: [24]u8 = undefined;
    const timeout = format.durationSeconds(&buffer, @divCeil(left_ms, second) * second);
    try writer.print(paint.separator ++ "Timeout: {s}", .{timeout});
    const timeout_end = writer.buffered().len;
    try writer.writeAll(paint.separator ++ reference.stop_command_hint);
    self.buffer[self.count] = .{ .command = .{
        .id = timing.command_id,
        .purpose = purpose,
        .time_end = time_end,
        .timeout_end = timeout_end,
        .end = writer.buffered().len,
    } };
    self.count += 1;
}

fn writeElapsedTime(writer: *std.Io.Writer, elapsed_ms: i64) std.Io.Writer.Error!void {
    var buffer: [24]u8 = undefined;
    const time = format.durationSeconds(&buffer, elapsed_ms);
    try writer.print(paint.separator ++ "Time: {s}", .{time});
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
    const shown = line.purpose.view(text);
    const required = text[line.purpose.end..line.required_end];
    const room = columns -| terminal.width.ofText(required);
    try paint.purpose(sink, &shown, &.{
        .columns = if (room > shown.leadColumns()) room else columns,
        .running = line.result == null,
    });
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
    const shown = line.purpose.view(text);
    const hint = text[line.timeout_end..line.end];
    const full_metadata = text[line.purpose.end..line.timeout_end];
    const time_metadata = text[line.purpose.end..line.time_end];
    const label_columns = terminal.width.ofText(shown.label);
    const hint_columns = terminal.width.ofText(hint);
    const hint_shown = columns >= label_columns + hint_columns;
    const room = if (hint_shown) columns - hint_columns else columns;
    const purpose_columns = shown.leadColumns() + terminal.width.ofText(shown.text);
    const metadata = if (columns > narrow_columns_max and
        purpose_columns + terminal.width.ofText(full_metadata) <= room)
        full_metadata
    else if (purpose_columns + terminal.width.ofText(time_metadata) <= room)
        time_metadata
    else
        "";
    try paint.purpose(sink, &shown, &.{
        .columns = room - terminal.width.ofText(metadata),
        .running = true,
    });
    try role.apply(sink, .muted);
    if (sink.columns_written > label_columns) try sink.text(metadata);
    if (hint_shown) try sink.text(hint);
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

fn expectDetail(call: *const application.Live.Call, columns: usize, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var details: WorkDetails = .{};
    try details.write(&writer, &.{ .calls = &.{call.*} }, .{
        .parallel = call.phase == .finished,
        .verbose = false,
        .now_ms = 5_000,
    });
    details.text = writer.buffered();
    var rig: testing.Rig = undefined;
    rig.init(std.testing.allocator);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = columns, .rows = 4 });
    _ = try details.render(&placement);
    try std.testing.expectEqualStrings(expected, std.mem.trim(u8, try rig.plain(), "\r\n"));
}

test "a finished task keeps its state and drops a description without room for a letter" {
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 24, .expected = "Task 1: Check (complete)" },
        .{ .columns = 21, .expected = "Task 1: C… (complete)" },
        .{ .columns = 20, .expected = "Task 1 (complete)" },
        .{ .columns = 19, .expected = "Task 1: Check" },
        .{ .columns = 9, .expected = "Task 1" },
    };
    for (cases) |case| try expectDetail(&.{
        .name = "readonly_subagent",
        .argument_bytes = 0,
        .opened_ms = 0,
        .phase = .{ .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .complete } },
        .purpose = .{ .task = "Check" },
    }, case.columns, case.expected);
}

test "a combining mark at the start of a description takes no room from its command row" {
    const hint = paint.separator ++ reference.stop_command_hint;
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 37, .expected = "Bash: \u{093E}Test · Time: 5s" ++ hint },
        .{ .columns = 36, .expected = "Bash: \u{093E}Test" ++ hint },
    };
    for (cases) |case| try expectDetail(&.{
        .name = "bash",
        .argument_bytes = 0,
        .opened_ms = 0,
        .phase = .{ .running = .{ .started_ms = 0, .progress = .{ .bash = .{
            .timing = .{ .command_id = 1, .started_ms = 0, .deadline_ms = 120_000 },
            .output_bytes = 0,
        } } } },
        .purpose = .{ .command = "\u{093E}Test" },
    }, case.columns, case.expected);
}

test "a narrow task row keeps its state color and the context that fits" {
    const dim = "\x1b[2m";
    const cases = comptime [_]struct {
        status: @FieldType(application.Live.Call.Finished, "status"),
        expected: []const u8,
    }{
        .{ .status = .complete, .expected = role.sequence(.success) ++ dim ++ " (complete)" },
        .{ .status = .partial, .expected = role.sequence(.warning) ++ dim ++ " (partial)" },
        .{ .status = .canceled, .expected = role.sequence(.warning) ++ dim ++ " (canceled)" },
        .{ .status = .failed, .expected = role.sequence(.@"error") ++ dim ++ " (failed)" },
    };
    for (cases) |case| {
        const call: application.Live.Call = .{
            .name = "readonly_subagent",
            .argument_bytes = 0,
            .opened_ms = 0,
            .phase = .{ .finished = .{
                .started_ms = 0,
                .ended_ms = 1_000,
                .status = case.status,
                .agent = .{
                    .model = "a/reviewer",
                    .effort = .high,
                    .context = .{ .tokens = 90, .window = 100 },
                },
            } },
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
        try testing.expectShows(painted, &.{case.expected});
        const plain = try rig.plain();
        try testing.expectShows(plain, &.{" · Time: 1s"});
        try testing.expectShows(plain, &.{" · Context: 90%"});
        try testing.expectHides(plain, &.{"Model:"});
    }
}

test "parallel task rows keep a running label cyan and dim a finished label" {
    const calls = [_]application.Live.Call{
        .{
            .name = "readonly_subagent",
            .argument_bytes = 0,
            .opened_ms = 0,
            .phase = .{ .running = .{ .started_ms = 0 } },
            .purpose = .{ .task = "Review" },
        },
        .{
            .name = "readonly_subagent",
            .argument_bytes = 0,
            .opened_ms = 0,
            .phase = .{ .finished = .{ .started_ms = 0, .ended_ms = 1_000, .status = .complete } },
            .purpose = .{ .task = "Check" },
        },
    };
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var details: WorkDetails = .{};
    try details.write(&writer, &.{ .calls = &calls }, .{
        .parallel = true,
        .verbose = false,
        .now_ms = 2_000,
    });
    details.text = writer.buffered();
    var rig: testing.Rig = undefined;
    rig.init(std.testing.allocator);
    defer rig.deinit();
    const placement = try rig.begin(&.{ .columns = 80, .rows = 4 });
    _ = try details.render(&placement);
    const painted = try rig.painted();
    const activity = comptime role.sequence(.activity);
    const muted = comptime role.sequence(.muted);
    try testing.expectShows(painted, &.{
        activity ++ "Task 1: \x1b[0mReview",
        activity ++ "\x1b[2mTask 2: \x1b[0m" ++ muted ++ "Check",
    });
}
