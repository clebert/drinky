const std = @import("std");

const Provider = @import("Provider.zig");
const testing = @import("testing.zig");
const text = @import("text.zig");

const Tool = @This();

name: []const u8,
description: []const u8,
parameters: []const Parameter,
execution: Execution = .read_only,

pub const Execution = union(enum) {
    mutating,
    read_only,
    limited_read_only: usize,

    pub fn mutates(self: Execution) bool {
        return switch (self) {
            .mutating => true,
            .read_only, .limited_read_only => false,
        };
    }
};

pub const Parameter = struct {
    name: []const u8,
    type: Type,
    description: []const u8,
    required: bool = false,

    pub const Type = enum { string, integer, boolean };
};

pub const Call = struct {
    id: []const u8,
    name: []const u8,
    arguments: []const u8,

    pub fn dupe(self: *const Call, gpa: std.mem.Allocator) error{OutOfMemory}!Call {
        const id = try gpa.dupe(u8, self.id);
        errdefer gpa.free(id);
        const name = try gpa.dupe(u8, self.name);
        errdefer gpa.free(name);
        return .{ .id = id, .name = name, .arguments = try gpa.dupe(u8, self.arguments) };
    }

    pub fn deinit(self: *const Call, gpa: std.mem.Allocator) void {
        gpa.free(self.id);
        gpa.free(self.name);
        gpa.free(self.arguments);
    }

    pub fn argumentsJson(self: *const Call) []const u8 {
        return if (self.arguments.len == 0) "{}" else self.arguments;
    }
};

pub const Result = struct {
    call_id: []const u8,
    output: Output,

    pub fn dupe(self: *const Result, gpa: std.mem.Allocator) error{OutOfMemory}!Result {
        const call_id = try gpa.dupe(u8, self.call_id);
        errdefer gpa.free(call_id);
        return .{ .call_id = call_id, .output = try self.output.dupe(gpa) };
    }

    pub fn deinit(self: *const Result, gpa: std.mem.Allocator) void {
        gpa.free(self.call_id);
        self.output.deinit(gpa);
    }
};

pub const Output = struct {
    content: []const u8 = "",
    conditions: std.EnumSet(Condition) = .empty,
    measures: std.EnumMap(Measure, u64) = .empty,

    const Json = struct {
        content: []const u8,
        conditions: []const Condition,
        measures: std.enums.EnumFieldStruct(Measure, ?u64, @as(?u64, null)),
    };

    pub fn jsonStringify(self: *const Output, writer: anytype) !void {
        var conditions: [std.enums.values(Condition).len]Condition = undefined;
        var count: usize = 0;
        var iterator = self.conditions.iterator();
        while (iterator.next()) |condition| : (count += 1) conditions[count] = condition;
        var measures: @FieldType(Json, "measures") = .{};
        inline for (comptime std.enums.values(Measure)) |measure| {
            @field(measures, @tagName(measure)) = self.measures.get(measure);
        }
        try writer.write(Json{
            .content = self.content,
            .conditions = conditions[0..count],
            .measures = measures,
        });
    }

    pub fn jsonParse(
        gpa: std.mem.Allocator,
        source: anytype,
        options: std.json.ParseOptions,
    ) !Output {
        const json = try std.json.innerParse(Json, gpa, source, options);
        var output: Output = .{ .content = json.content };
        for (json.conditions) |condition| output.conditions.insert(condition);
        inline for (comptime std.enums.values(Measure)) |measure| {
            const maybe_value = @field(json.measures, @tagName(measure));
            if (maybe_value) |value| output.measures.put(measure, value);
        }
        return output;
    }

    pub fn dupe(self: *const Output, gpa: std.mem.Allocator) error{OutOfMemory}!Output {
        return .{
            .content = try gpa.dupe(u8, self.content),
            .conditions = self.conditions,
            .measures = self.measures,
        };
    }

    pub fn deinit(self: *const Output, gpa: std.mem.Allocator) void {
        gpa.free(self.content);
    }

    pub fn hasFailure(self: *const Output) bool {
        var conditions = self.conditions.iterator();
        while (conditions.next()) |condition| {
            if (condition.isFailure()) return true;
        }
        return false;
    }
};

pub const Condition = enum {
    line_truncated,
    lines_truncated,
    output_truncated,
    incomplete,
    time_limit_reached,
    tree_limit_reached,
    match_limit_reached,
    byte_limit_reached,
    unknown_tool,
    invalid_arguments,
    skill_required,
    path_missing,
    path_not_file,
    path_not_text,
    path_too_large,
    target_missing,
    target_ambiguous,
    timed_out,
    terminated,
    stopped,
    overflowed,
    canceled,
    failed,

    fn isFailure(self: Condition) bool {
        return switch (self) {
            .line_truncated,
            .lines_truncated,
            .output_truncated,
            .incomplete,
            .time_limit_reached,
            .tree_limit_reached,
            .match_limit_reached,
            .byte_limit_reached,
            => false,
            .unknown_tool,
            .invalid_arguments,
            .skill_required,
            .path_missing,
            .path_not_file,
            .path_not_text,
            .path_too_large,
            .target_missing,
            .target_ambiguous,
            .timed_out,
            .terminated,
            .stopped,
            .overflowed,
            .canceled,
            .failed,
            => true,
        };
    }
};

pub const Measure = enum {
    lines,
    line_first,
    lines_total,
    lines_removed,
    lines_added,
    matches,
    matches_omitted,
    entries_unread,
    files_oversized,
    duration_ms,
    exit_code,
};

pub const Agent = struct {
    model: []const u8,
    effort: Provider.Effort,
    context: ?Progress.Context = null,

    pub fn dupe(self: *const Agent, gpa: std.mem.Allocator) error{OutOfMemory}!Agent {
        var copy = self.*;
        copy.model = try gpa.dupe(u8, self.model);
        return copy;
    }

    pub fn deinit(self: *const Agent, gpa: std.mem.Allocator) void {
        gpa.free(self.model);
    }
};

pub const Progress = union(enum) {
    bash: Bash,
    subagent: Subagent,

    pub const Bash = struct {
        timing: Timing,
        output_bytes: u64,
    };

    pub const Timing = struct {
        command_id: u64,
        started_ms: i64,
        deadline_ms: i64,
    };

    pub const Command = struct {
        description: ?[]const u8,
        timing: ?Timing = null,
    };

    pub const Subagent = struct {
        agent: Agent,
        phase: Phase,
        phase_started_ms: i64,
        reports: u64,

        pub fn writeNote(
            self: *const Subagent,
            writer: *std.Io.Writer,
            now_ms: i64,
        ) std.Io.Writer.Error!void {
            var buffer: [24]u8 = undefined;
            const time = text.duration(&buffer, now_ms - self.phase_started_ms);
            switch (self.phase) {
                .starting => try writer.print(
                    "The subagent was still starting after {s}.",
                    .{time},
                ),
                .waiting => try writer.print("The subagent waited {s} for a model reply.", .{time}),
                .thinking => try writer.print("The subagent thought for {s}.", .{time}),
                .writing => try writer.print("The subagent wrote text for {s}.", .{time}),
                .retrying => try writer.print(
                    "The subagent retried a failed model request for {s}.",
                    .{time},
                ),
                .calling => |names| {
                    try writer.writeAll("The subagent prepared calls to ");
                    try writeNames(writer, names);
                    try writer.print(" for {s}.", .{time});
                },
                .running => |*tools| {
                    try writer.writeAll("The subagent ran ");
                    try writeNames(writer, tools.names);
                    try writer.print(" for {s}.", .{time});
                    const command = tools.command orelse return;
                    if (command.description) |description| try writer.print(
                        " The command had the description `{s}`.",
                        .{description},
                    );
                },
            }
        }
    };

    pub const Context = struct {
        tokens: ?u64,
        window: ?u64,

        pub const Pressure = struct { remaining: u64, critical: bool };

        pub fn pressure(self: *const Context) ?Pressure {
            const used = self.tokens orelse return null;
            const window = self.window orelse return null;
            if (window == 0) return null;
            const remaining = window -| used;
            if (remaining > @min(48_000, @divFloor(window, 4))) return null;
            return .{
                .remaining = remaining,
                .critical = remaining <= @min(16_000, @divFloor(window, 8)),
            };
        }
    };

    pub const Phase = union(enum) {
        starting,
        waiting,
        thinking,
        writing,
        retrying,
        calling: []const []const u8,
        running: Tools,

        pub fn eql(self: *const Phase, other: *const Phase) bool {
            const same_tag = std.meta.activeTag(self.*) == std.meta.activeTag(other.*);
            return switch (self.*) {
                .starting, .waiting, .thinking, .writing, .retrying => same_tag,
                .calling => |names| switch (other.*) {
                    .calling => |other_names| eqlNames(names, other_names),
                    .starting, .waiting, .thinking, .writing, .retrying, .running => false,
                },
                .running => |*tools| switch (other.*) {
                    .running => |*other_tools| tools.eql(other_tools),
                    .starting, .waiting, .thinking, .writing, .retrying, .calling => false,
                },
            };
        }

        pub fn hash(self: *const Phase, hasher: *std.hash.Wyhash) void {
            std.hash.autoHash(hasher, std.meta.activeTag(self.*));
            const tools = switch (self.*) {
                .starting, .waiting, .thinking, .writing, .retrying => return,
                .calling => |names| return hashNames(hasher, names),
                .running => |*tools| tools,
            };
            hashNames(hasher, tools.names);
            const command = if (tools.command) |*command| command else return;
            std.hash.autoHash(hasher, command.timing);
            std.hash.autoHash(hasher, command.description != null);
            if (command.description) |description| hasher.update(description);
        }

        fn dupe(self: *const Phase, gpa: std.mem.Allocator) error{OutOfMemory}!Phase {
            return switch (self.*) {
                .starting, .waiting, .thinking, .writing, .retrying => self.*,
                .calling => |names| .{ .calling = try dupeNames(gpa, names) },
                .running => |*tools| .{ .running = try tools.dupe(gpa) },
            };
        }

        fn deinit(self: *const Phase, gpa: std.mem.Allocator) void {
            switch (self.*) {
                .starting, .waiting, .thinking, .writing, .retrying => {},
                .calling => |names| freeNames(gpa, names),
                .running => |*tools| tools.deinit(gpa),
            }
        }
    };

    pub const Tools = struct {
        names: []const []const u8,
        command: ?Command,

        fn eql(self: *const Tools, other: *const Tools) bool {
            if (!eqlNames(self.names, other.names)) return false;
            const command = self.command orelse return other.command == null;
            const other_command = other.command orelse return false;
            if (!std.meta.eql(command.timing, other_command.timing)) return false;
            const description = command.description orelse return other_command.description == null;
            return std.mem.eql(u8, description, other_command.description orelse return false);
        }

        fn dupe(self: *const Tools, gpa: std.mem.Allocator) error{OutOfMemory}!Tools {
            const names = try dupeNames(gpa, self.names);
            errdefer freeNames(gpa, names);
            const command = self.command orelse return .{ .names = names, .command = null };
            return .{ .names = names, .command = .{
                .description = if (command.description) |description|
                    try gpa.dupe(u8, description)
                else
                    null,
                .timing = command.timing,
            } };
        }

        fn deinit(self: *const Tools, gpa: std.mem.Allocator) void {
            freeNames(gpa, self.names);
            const command = self.command orelse return;
            if (command.description) |description| gpa.free(description);
        }
    };

    pub fn dupe(self: *const Progress, gpa: std.mem.Allocator) error{OutOfMemory}!Progress {
        return switch (self.*) {
            .bash => self.*,
            .subagent => |*subagent| {
                const agent = try subagent.agent.dupe(gpa);
                errdefer agent.deinit(gpa);
                return .{ .subagent = .{
                    .agent = agent,
                    .phase = try subagent.phase.dupe(gpa),
                    .phase_started_ms = subagent.phase_started_ms,
                    .reports = subagent.reports,
                } };
            },
        };
    }

    pub fn deinit(self: *const Progress, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .bash => {},
            .subagent => |*subagent| {
                subagent.agent.deinit(gpa);
                subagent.phase.deinit(gpa);
            },
        }
    }

    fn eqlNames(names: []const []const u8, other_names: []const []const u8) bool {
        if (names.len != other_names.len) return false;
        for (names, other_names) |name, other_name| {
            if (!std.mem.eql(u8, name, other_name)) return false;
        }
        return true;
    }

    fn dupeNames(
        gpa: std.mem.Allocator,
        names: []const []const u8,
    ) error{OutOfMemory}![]const []const u8 {
        const copies = try gpa.alloc([]const u8, names.len);
        var count: usize = 0;
        errdefer {
            for (copies[0..count]) |copy| gpa.free(copy);
            gpa.free(copies);
        }
        for (names, copies) |name, *copy| {
            copy.* = try gpa.dupe(u8, name);
            count += 1;
        }
        return copies;
    }

    fn freeNames(gpa: std.mem.Allocator, names: []const []const u8) void {
        for (names) |name| gpa.free(name);
        gpa.free(names);
    }

    fn hashNames(hasher: *std.hash.Wyhash, names: []const []const u8) void {
        for (names) |name| {
            std.hash.autoHash(hasher, name.len);
            hasher.update(name);
        }
    }

    fn writeNames(writer: *std.Io.Writer, names: []const []const u8) std.Io.Writer.Error!void {
        for (names, 0..) |name, index| {
            if (index > 0) try writer.writeAll(", ");
            try writer.writeAll(name);
        }
    }
};

pub fn executionOf(tools: []const Tool, name: []const u8) Execution {
    for (tools) |*tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool.execution;
    }
    return .read_only;
}

test "context pressure uses remaining tokens and the smaller limit at each boundary" {
    for ([_]Progress.Context{
        .{ .tokens = null, .window = 80_000 },
        .{ .tokens = 80_000, .window = null },
        .{ .tokens = 80_000, .window = 0 },
        .{ .tokens = 60_000, .window = 80_001 },
        .{ .tokens = 351_999, .window = 400_000 },
    }) |context| try std.testing.expectEqual(null, context.pressure());

    const cases = [_]struct { u64, u64, u64, bool }{
        .{ 80_001, 60_001, 20_000, false },
        .{ 80_001, 70_000, 10_001, false },
        .{ 80_001, 70_001, 10_000, true },
        .{ 160_000, 120_000, 40_000, false },
        .{ 160_000, 144_000, 16_000, true },
        .{ 400_000, 352_000, 48_000, false },
        .{ 400_000, 383_999, 16_001, false },
        .{ 400_000, 384_000, 16_000, true },
        .{ 400_000, 410_000, 0, true },
    };
    for (cases) |case| {
        const context: Progress.Context = .{ .window = case[0], .tokens = case[1] };
        const pressure = context.pressure().?;
        try std.testing.expectEqual(case[2], pressure.remaining);
        try std.testing.expectEqual(case[3], pressure.critical);
    }
}

test "an output fails on a failure condition and not on a note" {
    var output: Output = .{};
    try std.testing.expect(!output.hasFailure());
    output.conditions.insert(.output_truncated);
    output.conditions.insert(.time_limit_reached);
    try std.testing.expect(!output.hasFailure());
    output.conditions.insert(.path_missing);
    try std.testing.expect(output.hasFailure());
}

test "a call copies every field and frees them" {
    const gpa = std.testing.allocator;
    const source: Call = .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a.txt\"}" };
    const copy = try source.dupe(gpa);
    defer copy.deinit(gpa);
    try std.testing.expectEqualStrings("c1", copy.id);
    try std.testing.expectEqualStrings("read", copy.name);
    try std.testing.expectEqualStrings("{\"path\":\"a.txt\"}", copy.arguments);
    try std.testing.expect(copy.arguments.ptr != source.arguments.ptr);
}

test "an output keeps its content, conditions, and measures through JSON" {
    const gpa = std.testing.allocator;
    var output: Output = .{ .content = "line\n\x00\xff" };
    output.conditions.insert(.canceled);
    output.conditions.insert(.output_truncated);
    output.measures.put(.exit_code, 2);
    output.measures.put(.duration_ms, 40);
    const json = try std.json.Stringify.valueAlloc(gpa, output, .{});
    defer gpa.free(json);
    const parsed = try std.json.parseFromSlice(Output, gpa, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings(output.content, parsed.value.content);
    try std.testing.expect(parsed.value.conditions.eql(output.conditions));
    try std.testing.expectEqual(@as(?u64, 2), parsed.value.measures.get(.exit_code));
    try std.testing.expectEqual(@as(?u64, 40), parsed.value.measures.get(.duration_ms));
    try std.testing.expectEqual(@as(?u64, null), parsed.value.measures.get(.lines));
}

test "a subagent note names the last phase and its time" {
    const cases = [_]struct { phase: Progress.Phase, expected: []const u8 }{
        .{ .phase = .starting, .expected = "The subagent was still starting after 2m 5s." },
        .{ .phase = .waiting, .expected = "The subagent waited 2m 5s for a model reply." },
        .{ .phase = .thinking, .expected = "The subagent thought for 2m 5s." },
        .{ .phase = .writing, .expected = "The subagent wrote text for 2m 5s." },
        .{
            .phase = .retrying,
            .expected = "The subagent retried a failed model request for 2m 5s.",
        },
        .{
            .phase = .{ .calling = &.{ "read", "grep" } },
            .expected = "The subagent prepared calls to read, grep for 2m 5s.",
        },
        .{
            .phase = .{ .running = .{ .names = &.{ "read", "grep" }, .command = null } },
            .expected = "The subagent ran read, grep for 2m 5s.",
        },
        .{
            .phase = .{ .running = .{
                .names = &.{"bash"},
                .command = .{ .description = "Run the tests" },
            } },
            .expected = "The subagent ran bash for 2m 5s. " ++
                "The command had the description `Run the tests`.",
        },
    };
    for (cases) |case| {
        const subagent: Progress.Subagent = .{
            .agent = .{ .model = "openai/gpt-5.6-sol", .effort = .high },
            .phase = case.phase,
            .phase_started_ms = 1_000,
            .reports = 1,
        };
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try subagent.writeNote(&writer, 126_400);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "a progress copy releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        testing.no_resize_allocator,
        checkProgressCopy,
        .{},
    );
}

fn checkProgressCopy(gpa: std.mem.Allocator) !void {
    const phases = [_]Progress.Phase{
        .{ .calling = &.{ "bash", "read" } },
        .{ .running = .{
            .names = &.{ "bash", "read" },
            .command = .{ .description = "Build the project" },
        } },
        .{ .running = .{
            .names = &.{"bash"},
            .command = .{
                .description = null,
                .timing = .{ .command_id = 1, .started_ms = 1, .deadline_ms = 10 },
            },
        } },
    };
    for (&phases) |*phase| {
        const progress: Progress = .{ .subagent = .{
            .agent = .{ .model = "openai/gpt-5.6-sol", .effort = .high },
            .phase = phase.*,
            .phase_started_ms = 1,
            .reports = 3,
        } };
        const copy = try progress.dupe(gpa);
        defer copy.deinit(gpa);
        try std.testing.expect(copy.subagent.phase.eql(&progress.subagent.phase));
    }
}
