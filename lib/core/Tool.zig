const std = @import("std");

const Provider = @import("Provider.zig");
const testing = @import("testing.zig");
const text = @import("text.zig");

const Tool = @This();

name: []const u8,
description: []const u8,
parameters: []const Parameter,
mutates: bool = false,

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

    pub fn dupe(self: *const Agent, gpa: std.mem.Allocator) error{OutOfMemory}!Agent {
        return .{ .model = try gpa.dupe(u8, self.model), .effort = self.effort };
    }

    pub fn deinit(self: *const Agent, gpa: std.mem.Allocator) void {
        gpa.free(self.model);
    }
};

pub const Progress = union(enum) {
    output_bytes: u64,
    subagent: Subagent,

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
                .tools => |*tools| {
                    try writer.writeAll("The subagent ran ");
                    for (tools.names, 0..) |name, index| {
                        if (index > 0) try writer.writeAll(", ");
                        try writer.writeAll(name);
                    }
                    try writer.print(" for {s}.", .{time});
                    if (tools.command) |command| try writer.print(
                        " The command was `{s}`.",
                        .{command},
                    );
                },
            }
        }
    };

    pub const Phase = union(enum) {
        starting,
        waiting,
        thinking,
        writing,
        retrying,
        tools: Tools,

        pub fn eql(self: *const Phase, other: *const Phase) bool {
            const tools = switch (self.*) {
                .tools => |*tools| tools,
                .starting, .waiting, .thinking, .writing, .retrying => {
                    return std.meta.activeTag(self.*) == std.meta.activeTag(other.*);
                },
            };
            const other_tools = switch (other.*) {
                .tools => |*other_tools| other_tools,
                .starting, .waiting, .thinking, .writing, .retrying => return false,
            };
            return tools.eql(other_tools);
        }

        fn dupe(self: *const Phase, gpa: std.mem.Allocator) error{OutOfMemory}!Phase {
            return switch (self.*) {
                .tools => |*tools| .{ .tools = try tools.dupe(gpa) },
                .starting, .waiting, .thinking, .writing, .retrying => self.*,
            };
        }

        fn deinit(self: *const Phase, gpa: std.mem.Allocator) void {
            switch (self.*) {
                .tools => |*tools| tools.deinit(gpa),
                .starting, .waiting, .thinking, .writing, .retrying => {},
            }
        }
    };

    pub const Tools = struct {
        names: []const []const u8,
        command: ?[]const u8,

        fn eql(self: *const Tools, other: *const Tools) bool {
            if (self.names.len != other.names.len) return false;
            for (self.names, other.names) |name, other_name| {
                if (!std.mem.eql(u8, name, other_name)) return false;
            }
            const command = self.command orelse return other.command == null;
            const other_command = other.command orelse return false;
            return std.mem.eql(u8, command, other_command);
        }

        fn dupe(self: *const Tools, gpa: std.mem.Allocator) error{OutOfMemory}!Tools {
            const names = try gpa.alloc([]const u8, self.names.len);
            var count: usize = 0;
            errdefer {
                for (names[0..count]) |name| gpa.free(name);
                gpa.free(names);
            }
            for (self.names, names) |name, *copy| {
                copy.* = try gpa.dupe(u8, name);
                count += 1;
            }
            return .{
                .names = names,
                .command = if (self.command) |command| try gpa.dupe(u8, command) else null,
            };
        }

        fn deinit(self: *const Tools, gpa: std.mem.Allocator) void {
            for (self.names) |name| gpa.free(name);
            gpa.free(self.names);
            if (self.command) |command| gpa.free(command);
        }
    };

    pub fn dupe(self: *const Progress, gpa: std.mem.Allocator) error{OutOfMemory}!Progress {
        return switch (self.*) {
            .output_bytes => self.*,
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
            .output_bytes => {},
            .subagent => |*subagent| {
                subagent.agent.deinit(gpa);
                subagent.phase.deinit(gpa);
            },
        }
    }
};

pub fn mutating(tools: []const Tool, name: []const u8) bool {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool.mutates;
    }
    return false;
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
            .phase = .{ .tools = .{ .names = &.{ "read", "grep" }, .command = null } },
            .expected = "The subagent ran read, grep for 2m 5s.",
        },
        .{
            .phase = .{ .tools = .{ .names = &.{"bash"}, .command = "zig build test" } },
            .expected = "The subagent ran bash for 2m 5s. The command was `zig build test`.",
        },
    };
    for (cases) |case| {
        const subagent: Progress.Subagent = .{
            .agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high },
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
    const progress: Progress = .{ .subagent = .{
        .agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high },
        .phase = .{ .tools = .{ .names = &.{ "bash", "read" }, .command = "zig build" } },
        .phase_started_ms = 1,
        .reports = 3,
    } };
    const copy = try progress.dupe(gpa);
    defer copy.deinit(gpa);
    try std.testing.expect(copy.subagent.phase.eql(&progress.subagent.phase));
}
