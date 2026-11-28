const std = @import("std");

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
