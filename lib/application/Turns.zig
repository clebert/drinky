const std = @import("std");

const core = @import("core");
const tools = @import("tools");

const Transcript = @import("Transcript.zig");

const Turns = @This();

gpa: std.mem.Allocator,
list: std.ArrayList(Turn),

pub const Turn = struct {
    id: u64,
    range: Transcript.Range,
    prompt: ?[]const u8,
    mutated: bool,
    joined: std.ArrayList([]const u8) = .empty,
    ended: bool = false,

    pub fn saved(self: *const Turn) Saved {
        return .{
            .id = self.id,
            .range = self.range,
            .prompt = self.prompt,
            .mutated = self.mutated,
            .joined = self.joined.items,
            .ended = self.ended,
        };
    }
};

pub const Join = struct {
    record: usize,
    mutated_before: bool,
    mutated_after: bool = false,
};

pub const Saved = struct {
    id: u64,
    range: Transcript.Range,
    prompt: ?[]const u8,
    mutated: bool,
    joined: []const []const u8,
    ended: bool,

    pub fn lastJoin(
        self: *const Saved,
        records: []const Transcript.Saved,
        durable: *const core.Session.Durable,
    ) error{InvalidSession}!?Join {
        if (self.joined.len == 0) return null;
        const text = self.joined[self.joined.len - 1];
        const prompt = durable.prompts[durable.prompts.len - 1];
        if (prompt.turn != null or prompt.item >= durable.items.len) return error.InvalidSession;
        const item = &durable.items[prompt.item];
        if (item.* != .message or item.message.role != .user or
            !std.mem.eql(u8, item.message.text, text)) return error.InvalidSession;

        var index = self.range.end;
        while (index > self.range.start) {
            index -= 1;
            const source = &records[index].source;
            if (source.* != .user) continue;
            if (!std.mem.eql(u8, source.user, text)) return error.InvalidSession;
            return .{
                .record = index,
                .mutated_before = self.mutated and mutates(records[self.range.start..index]),
                .mutated_after = self.mutated and mutates(records[index + 1 .. self.range.end]),
            };
        }
        return error.InvalidSession;
    }

    fn mutates(records: []const Transcript.Saved) bool {
        for (records) |*record| {
            if (record.source != .tool_result) continue;
            const execution = tools.Registry.execution(record.source.tool_result.name) orelse
                .mutating;
            if (execution.mutates()) return true;
        }
        return false;
    }

    pub fn trim(self: *Saved, point: Join) Transcript.Range {
        const removed: Transcript.Range = .{ .start = point.record, .end = self.range.end };
        self.range.end = point.record;
        self.mutated = point.mutated_before;
        self.joined = self.joined[0 .. self.joined.len - 1];
        return removed;
    }
};

pub fn init(gpa: std.mem.Allocator) Turns {
    return .{ .gpa = gpa, .list = .empty };
}

pub fn deinit(self: *Turns) void {
    self.truncate(0);
    self.list.deinit(self.gpa);
}

pub fn all(self: *const Turns) []const Turn {
    return self.list.items;
}

pub fn find(self: *const Turns, id: u64) ?usize {
    for (self.list.items, 0..) |turn, index| {
        if (turn.id == id) return index;
    }
    return null;
}

pub fn begin(
    self: *Turns,
    options: *const struct { id: u64, start: usize, prompt: ?[]const u8 },
) error{OutOfMemory}!void {
    try self.list.ensureUnusedCapacity(self.gpa, 1);
    const prompt = if (options.prompt) |text| try self.gpa.dupe(u8, text) else null;
    self.list.appendAssumeCapacity(.{
        .id = options.id,
        .range = .{ .start = options.start, .end = options.start },
        .prompt = prompt,
        .mutated = false,
    });
}

pub fn restore(self: *Turns, saved: *const Saved) error{OutOfMemory}!void {
    try self.begin(&.{ .id = saved.id, .start = saved.range.start, .prompt = saved.prompt });
    errdefer self.truncate(self.list.items.len - 1);
    const turn = self.last();
    turn.mutated = saved.mutated;
    for (saved.joined) |text| try self.join(text);
    if (saved.ended) self.end(saved.range.end);
}

pub fn markMutated(self: *Turns) void {
    self.last().mutated = true;
}

pub fn end(self: *Turns, block_count: usize) void {
    const turn = self.last();
    std.debug.assert(block_count >= turn.range.start);
    std.debug.assert(!turn.ended);
    turn.ended = true;
    turn.range.end = block_count;
}

pub fn join(self: *Turns, text: []const u8) error{OutOfMemory}!void {
    const joined = &self.last().joined;
    try joined.ensureUnusedCapacity(self.gpa, 1);
    joined.appendAssumeCapacity(try self.gpa.dupe(u8, text));
}

pub fn takePrompt(self: *Turns, index: usize) ?[]const u8 {
    const turn = &self.list.items[index];
    defer turn.prompt = null;
    return turn.prompt;
}

pub fn takeJoined(self: *Turns, point: Join) []const u8 {
    const turn = self.last();
    turn.range.end = point.record;
    turn.mutated = point.mutated_before;
    return turn.joined.pop().?;
}

fn releaseJoined(gpa: std.mem.Allocator, joined: *std.ArrayList([]const u8)) void {
    for (joined.items) |text| gpa.free(text);
    joined.deinit(gpa);
    joined.* = .empty;
}

pub fn truncate(self: *Turns, count: usize) void {
    std.debug.assert(count <= self.list.items.len);
    for (self.list.items[count..]) |*turn| {
        if (turn.prompt) |prompt| self.gpa.free(prompt);
        releaseJoined(self.gpa, &turn.joined);
    }
    self.list.shrinkRetainingCapacity(count);
}

fn last(self: *Turns) *Turn {
    return self.list.lastPtr().?;
}

test "each joined message is freed after a take or a truncate, and a failed copy leaks nothing" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkJoinAllocations,
        .{},
    );
}

fn checkJoinAllocations(gpa: std.mem.Allocator) error{OutOfMemory}!void {
    var turns: Turns = .init(gpa);
    defer turns.deinit();
    try turns.begin(&.{ .id = 1, .start = 0, .prompt = "First." });
    try turns.join("Also.");
    turns.end(2);
    gpa.free(turns.takeJoined(.{ .record = 1, .mutated_before = false, .mutated_after = false }));
    try turns.begin(&.{ .id = 2, .start = 0, .prompt = "Second." });
    try turns.join("More.");
}

test "a restored turn keeps its prompt, joined messages, and end, and a failed copy leaks nothing" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRestore,
        .{},
    );
}

fn checkRestore(gpa: std.mem.Allocator) !void {
    var turns: Turns = .init(gpa);
    defer turns.deinit();
    try turns.restore(&.{
        .id = 3,
        .range = .{ .start = 1, .end = 4 },
        .prompt = "Fix it.",
        .mutated = true,
        .joined = &.{ "Also.", "Then." },
        .ended = true,
    });
    const turn = turns.all()[0];
    try std.testing.expectEqualStrings("Fix it.", turn.prompt.?);
    try std.testing.expectEqual(@as(usize, 4), turn.range.end);
    try std.testing.expectEqualStrings("Then.", turn.joined.items[1]);
    try std.testing.expect(turn.ended);
}
