const std = @import("std");
const Controller = @import("Controller.zig");
const Record = @import("Record.zig");
const reference = @import("reference.zig");
const testing = @import("testing.zig");

const Transcript = @This();

gpa: std.mem.Allocator,
list: std.ArrayList(Entry) = .empty,
model: Stream = .{},
thinking: Stream = .{},
retained: usize = 0,
removed: std.ArrayList(u64) = .empty,
id_next: u64 = 1,
dirty_from: usize = 0,

pub const Range = struct {
    start: usize,
    end: usize,
};

pub const Entry = struct {
    record: Record,
    survives_discard: bool = false,
    orphaned: bool = false,
    revision: u32 = 0,
    published: ?Mark = null,

    pub fn deinit(self: *Entry, gpa: std.mem.Allocator) void {
        self.record.deinit(gpa);
    }

    pub fn saved(self: *const Entry) Saved {
        return .{
            .id = self.record.id,
            .survives_discard = self.survives_discard,
            .work = self.record.work,
            .source = self.record.sourceValue(),
        };
    }

    pub fn discarded(self: *const Entry, in_tail: bool) bool {
        return self.orphaned or (in_tail and !self.survives_discard);
    }

    fn mark(self: *const Entry) Mark {
        const text = self.record.streamedText() orelse "";
        return .{ .text_length = text.len, .work = self.record.work, .revision = self.revision };
    }
};

pub const Held = struct {
    index: usize,
    entry: Entry,
};

const Mark = struct {
    text_length: usize,
    work: ?Record.Work,
    revision: u32,
};

const Stream = struct {
    index: ?usize = null,
    held: std.ArrayList(u8) = .empty,

    const Kind = enum { model, thinking };

    fn reset(self: *Stream) void {
        self.index = null;
        self.held.clearRetainingCapacity();
    }
};

pub const Options = struct {
    id: ?u64 = null,
    survives_discard: bool = false,
};

pub const Saved = struct {
    id: u64,
    survives_discard: bool,
    work: ?Record.Work,
    source: Record.Source,
};

pub fn init(gpa: std.mem.Allocator) Transcript {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Transcript) void {
    for (self.list.items) |*entry| entry.deinit(self.gpa);
    self.list.deinit(self.gpa);
    self.model.held.deinit(self.gpa);
    self.thinking.held.deinit(self.gpa);
    self.removed.deinit(self.gpa);
}

pub fn entries(self: *const Transcript) []const Entry {
    return self.list.items;
}

pub fn allocateId(self: *Transcript) u64 {
    defer self.id_next += 1;
    return self.id_next;
}

pub fn append(self: *Transcript, source: *const Record.Source, options: Options) !void {
    self.endMessage();
    try self.reserve();
    var entry: Entry = .{
        .record = try .init(self.gpa, options.id orelse self.allocateId(), source),
        .survives_discard = options.survives_discard,
    };
    errdefer entry.deinit(self.gpa);
    self.list.appendAssumeCapacity(entry);
}

pub fn restore(self: *Transcript, saved: *const Saved) error{OutOfMemory}!void {
    try self.append(&saved.source, .{ .id = saved.id, .survives_discard = saved.survives_discard });
    self.list.items[self.list.items.len - 1].record.work = saved.work;
    self.id_next = @max(self.id_next, saved.id +| 1);
}

pub fn replaceEvent(self: *Transcript, index: usize, event: *const Record.Event) !void {
    try self.list.items[index].record.replaceEvent(self.gpa, event);
    self.revise(index);
}

pub fn replaceAuthorization(
    self: *Transcript,
    index: usize,
    authorization: *const Record.Authorization,
) !void {
    const record = &self.list.items[index].record;
    const next = try Record.init(self.gpa, record.id, &.{ .authorization = authorization.* });
    record.deinit(self.gpa);
    record.* = next;
    self.revise(index);
}

fn revise(self: *Transcript, index: usize) void {
    self.list.items[index].revision +%= 1;
    self.dirty_from = @min(self.dirty_from, index);
}

fn stream(self: *Transcript, kind: Stream.Kind) *Stream {
    return switch (kind) {
        .model => &self.model,
        .thinking => &self.thinking,
    };
}

pub fn beginRun(self: *Transcript, kind: Stream.Kind) void {
    self.stream(kind).reset();
}

pub fn beginWork(self: *Transcript, started_ms: i64) void {
    if (self.list.lastPtr()) |last| {
        if (last.record.content == .model)
            self.closeWork(&.{ .time_ms = started_ms, .status = .complete });
    }
}

pub fn beginThinking(self: *Transcript, started_ms: i64) !usize {
    self.beginWork(started_ms);
    self.beginRun(.thinking);
    const index = try self.openRun(.thinking);
    self.thinking.index = index;
    self.list.items[index].record.work = .{ .started_ms = started_ms };
    return index;
}

pub fn closeWork(self: *Transcript, end: *const Record.Work.End) void {
    var index = self.list.items.len;
    while (index > 0) {
        index -= 1;
        const record = &self.list.items[index].record;
        if (record.content == .user) return;
        const work = if (record.work) |*work| work else continue;
        if (work.end == null) {
            work.end = end.*;
            self.dirty_from = @min(self.dirty_from, index);
        }
        return;
    }
}

pub fn appendStream(self: *Transcript, kind: Stream.Kind, delta: []const u8) !void {
    const run = self.stream(kind);
    if (run.index == null) {
        if (delta.len == 0) return;
        if (std.mem.findNone(u8, delta, reference.blank_bytes) == null)
            return run.held.appendSlice(self.gpa, delta);
        run.index = try self.openRun(kind);
    }
    const index = run.index.?;
    const record = &self.list.items[index].record;
    try record.appendText(self.gpa, delta);
    if (record.work) |*work| work.end = null;
    self.dirty_from = @min(self.dirty_from, index);
}

fn openRun(self: *Transcript, kind: Stream.Kind) !usize {
    const run = self.stream(kind);
    const source: Record.Source = switch (kind) {
        .thinking => .{ .thinking = run.held.items },
        .model => .{ .model = run.held.items },
    };
    try self.reserve();
    self.list.appendAssumeCapacity(.{
        .record = try .init(self.gpa, self.allocateId(), &source),
    });
    run.held.clearRetainingCapacity();
    return self.list.items.len - 1;
}

pub fn reserve(self: *Transcript) error{OutOfMemory}!void {
    const count = self.list.items.len + self.retained + 1;
    try self.list.ensureTotalCapacity(self.gpa, count);
    try self.removed.ensureTotalCapacity(self.gpa, count);
}

pub fn endMessage(self: *Transcript) void {
    self.model.reset();
    self.thinking.reset();
}

pub fn truncate(self: *Transcript, count: usize) void {
    self.remove(.{ .start = count, .end = self.list.items.len });
}

pub fn remove(self: *Transcript, range: Range) void {
    std.debug.assert(range.start <= range.end);
    std.debug.assert(range.end <= self.list.items.len);
    self.endMessage();
    for (self.list.items[range.start..range.end]) |*entry| self.drop(entry);
    self.list.replaceRangeAssumeCapacity(range.start, range.end - range.start, &.{});
    self.dirty_from = @min(self.dirty_from, range.start);
}

pub fn clear(self: *Transcript) void {
    self.endMessage();
    for (self.list.items) |*entry| entry.deinit(self.gpa);
    self.list.clearRetainingCapacity();
    self.removed.clearRetainingCapacity();
    self.dirty_from = 0;
}

pub fn discard(
    self: *Transcript,
    prefix: Range,
    held: *std.ArrayList(Held),
) error{OutOfMemory}!void {
    const tail = self.list.items[prefix.start..];
    var thinking: usize = 0;
    for (tail, prefix.start..) |*entry, index| {
        if (entry.record.content == .thinking and entry.discarded(index >= prefix.end))
            thinking += 1;
    }
    try held.ensureUnusedCapacity(self.gpa, thinking);
    self.endMessage();
    var kept = prefix.start;
    for (tail, prefix.start..) |*entry, index| {
        if (!entry.discarded(index >= prefix.end)) {
            self.list.items[kept] = entry.*;
            kept += 1;
        } else if (entry.record.content == .thinking) {
            self.unpublish(entry);
            entry.orphaned = false;
            held.appendAssumeCapacity(.{ .index = kept + held.items.len, .entry = entry.* });
        } else self.drop(entry);
    }
    self.retained = held.items.len;
    self.list.shrinkRetainingCapacity(kept);
    self.dirty_from = @min(self.dirty_from, prefix.start);
}

pub fn restoreThinking(self: *Transcript, held: *std.ArrayList(Held)) void {
    if (held.items.len == 0) return;
    const first = held.items[0].index;
    for (self.list.items[first..]) |*entry| self.unpublish(entry);
    self.dirty_from = @min(self.dirty_from, first);
    _ = self.list.addManyAsSliceAssumeCapacity(held.items.len);
    var index = self.list.items.len;
    while (index > first) {
        index -= 1;
        self.list.items[index] = if (held.lastPtr().?.index == index)
            held.pop().?.entry
        else
            self.list.items[index - held.items.len];
    }
    self.retained = 0;
}

fn drop(self: *Transcript, entry: *Entry) void {
    self.unpublish(entry);
    entry.deinit(self.gpa);
}

fn unpublish(self: *Transcript, entry: *Entry) void {
    if (entry.published == null) return;
    entry.published = null;
    self.removed.appendAssumeCapacity(entry.record.id);
}

pub fn writeAnswer(
    self: *const Transcript,
    start: usize,
    answer: *std.ArrayList(u8),
) error{OutOfMemory}!void {
    answer.clearRetainingCapacity();
    for (self.list.items[start..]) |*entry| {
        const text = switch (entry.record.content) {
            .model => |list| list.items,
            .user, .user_note, .thinking, .tool_result, .event, .authorization => continue,
        };
        if (answer.items.len > 0) try answer.appendSlice(self.gpa, "\n\n");
        try answer.appendSlice(self.gpa, text);
    }
}

pub fn flush(self: *Transcript, sink: Controller.Sink, io: std.Io) void {
    if (self.removed.items.len > 0) {
        sink.emit(io, &.{ .remove_records = self.removed.items });
        self.removed.clearRetainingCapacity();
    }
    for (self.list.items[self.dirty_from..]) |*entry| {
        const record = &entry.record;
        defer entry.published = entry.mark();
        const mark = entry.published orelse {
            sink.emit(io, &.{ .append_record = record.* });
            continue;
        };
        const maybe_text = record.streamedText();
        const work_changed = !std.meta.eql(mark.work, record.work);
        if (mark.revision != entry.revision or (maybe_text == null and work_changed)) {
            sink.emit(io, &.{ .replace_record = record.* });
            continue;
        }
        const text = maybe_text orelse continue;
        if (text.len == mark.text_length and !work_changed) continue;
        sink.emit(io, &.{ .record_text = .{
            .id = record.id,
            .text = text[mark.text_length..],
            .work = record.work,
        } });
    }
    self.dirty_from = self.list.items.len;
}

pub fn sync(self: *Transcript) void {
    for (self.list.items[self.dirty_from..]) |*entry| entry.published = entry.mark();
    self.dirty_from = self.list.items.len;
    self.removed.clearRetainingCapacity();
}

test "streamed deltas collect into one block until a discrete block ends the run" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.appendStream(.model, "hel");
    try transcript.appendStream(.model, "lo");
    try std.testing.expectEqual(@as(usize, 1), transcript.entries().len);
    try std.testing.expectEqualStrings("hello", textAt(&transcript, 0));

    try transcript.append(&.{ .user = "hi" }, .{});
    try transcript.appendStream(.model, "more");
    try std.testing.expectEqual(@as(usize, 3), transcript.entries().len);
    try std.testing.expectEqualStrings("more", textAt(&transcript, 2));
}

fn textAt(transcript: *const Transcript, index: usize) []const u8 {
    return switch (transcript.entries()[index].record.content) {
        .user, .thinking, .model => |list| list.items,
        .event => |*event| event.choices_corrupt,
        .user_note, .tool_result, .authorization => unreachable,
    };
}

fn textEvent(text: []const u8) Record.Source {
    return .{ .event = .{ .choices_corrupt = text } };
}

test "an empty delta opens no block and does not break a run" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.appendStream(.thinking, "");
    try transcript.appendStream(.model, "");
    try std.testing.expectEqual(@as(usize, 0), transcript.entries().len);

    try transcript.appendStream(.model, "he");
    try transcript.appendStream(.model, "");
    try transcript.appendStream(.model, "llo");
    try std.testing.expectEqual(@as(usize, 1), transcript.entries().len);
    try std.testing.expectEqualStrings("hello", textAt(&transcript, 0));
}

test "a run holds its whitespace until another byte opens the block" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.appendStream(.thinking, "\n");
    try transcript.appendStream(.thinking, " \t\r\n");
    try std.testing.expectEqual(@as(usize, 0), transcript.entries().len);

    try transcript.appendStream(.model, "answer");
    try std.testing.expectEqual(@as(usize, 1), transcript.entries().len);
    try std.testing.expectEqualStrings("answer", textAt(&transcript, 0));

    transcript.endMessage();
    try transcript.appendStream(.thinking, "\n\n");
    try transcript.appendStream(.thinking, "weigh it");
    try std.testing.expectEqual(@as(usize, 2), transcript.entries().len);
    try std.testing.expectEqualStrings("\n\nweigh it", textAt(&transcript, 1));

    transcript.endMessage();
    try transcript.appendStream(.model, " ");
    transcript.endMessage();
    try transcript.appendStream(.model, " ");
    transcript.endMessage();
    try transcript.appendStream(.model, "fresh");
    try std.testing.expectEqual(@as(usize, 3), transcript.entries().len);
    try std.testing.expectEqualStrings("fresh", textAt(&transcript, 2));
}

test "endMessage and beginRun force the next delta into a new block" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.appendStream(.model, "a");
    transcript.endMessage();
    try transcript.appendStream(.model, "b");
    try std.testing.expectEqual(@as(usize, 2), transcript.entries().len);
    try std.testing.expectEqual(@as(?usize, 1), transcript.model.index);

    transcript.beginRun(.model);
    try std.testing.expect(transcript.model.index == null);
    try transcript.appendStream(.model, "c");
    try std.testing.expectEqual(@as(usize, 3), transcript.entries().len);
    try std.testing.expectEqual(@as(?usize, 2), transcript.model.index);
    try std.testing.expectEqualStrings("c", textAt(&transcript, 2));
}

test "truncate removes optimistic tail blocks" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.append(&.{ .user = "keep" }, .{});
    try transcript.append(&.{ .user = "rollback" }, .{});
    transcript.truncate(1);
    try std.testing.expectEqual(@as(usize, 1), transcript.entries().len);
    try std.testing.expectEqualStrings("keep", textAt(&transcript, 0));
}

test "remove drops the blocks of its range and keeps the blocks around it" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.append(&.{ .user = "keep prompt" }, .{});
    try transcript.append(&.{ .user = "drop prompt" }, .{});
    try transcript.appendStream(.model, "drop reply");
    try transcript.append(&textEvent("drop retry"), .{ .survives_discard = true });
    try transcript.append(&textEvent("keep later event"), .{});
    transcript.remove(.{ .start = 1, .end = 4 });

    try std.testing.expectEqual(@as(usize, 2), transcript.entries().len);
    try std.testing.expectEqualStrings("keep prompt", textAt(&transcript, 0));
    try std.testing.expectEqualStrings("keep later event", textAt(&transcript, 1));
}

test "a discard preserves only marked events after its checkpoint" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.append(&textEvent("keep before checkpoint"), .{});
    try transcript.append(&.{ .user = "drop user prompt" }, .{});
    try transcript.append(&textEvent("keep retry"), .{ .survives_discard = true });
    try transcript.append(&textEvent("drop ordinary event"), .{});
    try transcript.appendStream(.model, "drop partial reply");
    var held: std.ArrayList(Held) = .empty;
    defer held.deinit(gpa);
    try transcript.discard(.{ .start = 1, .end = 1 }, &held);

    try std.testing.expectEqual(@as(usize, 2), transcript.entries().len);
    try std.testing.expectEqualStrings("keep before checkpoint", textAt(&transcript, 0));
    try std.testing.expectEqualStrings("keep retry", textAt(&transcript, 1));
}

test "reasoning collects into a thinking block that the answer run does not extend" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();

    try transcript.appendStream(.thinking, "weigh ");
    try transcript.appendStream(.thinking, "it");
    try transcript.appendStream(.model, "answer");
    try std.testing.expectEqual(@as(usize, 2), transcript.entries().len);
    try std.testing.expectEqualStrings("weigh it", textAt(&transcript, 0));
    try std.testing.expectEqualStrings("answer", textAt(&transcript, 1));
}

test "a flush sends new records, added text, replacements, and removals by id once" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    var changes: Changes = .{};
    defer changes.deinit();

    try transcript.append(&textEvent("notice"), .{});
    try transcript.appendStream(.model, "hel");
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{ "append 1 notice", "append 2 hel" });

    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{});

    try transcript.appendStream(.model, "lo");
    const started = try transcript.beginThinking(5);
    try transcript.appendStream(.thinking, "weigh");
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{ "text 2 lo", "append 3 weigh" });

    transcript.closeWork(&.{ .time_ms = 9, .status = .complete });
    try transcript.replaceEvent(0, &.{ .choices_corrupt = "edited" });
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{ "replace 1 edited", "text 3 " });
    try std.testing.expectEqual(@as(usize, 2), started);

    transcript.remove(.{ .start = 1, .end = 3 });
    try transcript.append(&textEvent("later"), .{});
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{ "remove 2 3", "append 4 later" });
}

test "discarded thinking leaves the published records and returns with its id" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    var changes: Changes = .{};
    defer changes.deinit();
    var held: std.ArrayList(Held) = .empty;
    defer {
        for (held.items) |*item| item.entry.deinit(gpa);
        held.deinit(gpa);
    }

    try transcript.append(&.{ .user = "prompt" }, .{});
    _ = try transcript.beginThinking(1);
    try transcript.appendStream(.thinking, "weigh");
    try transcript.appendStream(.model, "partial");
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{ "append 1 prompt", "append 2 weigh", "append 3 partial" });

    try transcript.discard(.{ .start = 1, .end = 1 }, &held);
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{"remove 2 3"});

    transcript.restoreThinking(&held);
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{"append 2 weigh"});
}

test "a cleared transcript sends no removal, and a synced transcript sends nothing" {
    const gpa = std.testing.allocator;
    var transcript: Transcript = .init(gpa);
    defer transcript.deinit();
    var changes: Changes = .{};
    defer changes.deinit();

    try transcript.append(&.{ .user = "prompt" }, .{});
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{"append 1 prompt"});
    transcript.clear();
    try transcript.append(&.{ .user = "fresh" }, .{});
    transcript.sync();
    transcript.flush(changes.sink(), std.testing.io);
    try changes.expect(&.{});
}

const Changes = struct {
    lines: std.ArrayList([]u8) = .empty,

    const vtable: Controller.Sink.VTable = .{ .emit = emit };

    fn sink(self: *Changes) Controller.Sink {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn deinit(self: *Changes) void {
        for (self.lines.items) |line| std.testing.allocator.free(line);
        self.lines.deinit(std.testing.allocator);
    }

    fn emit(ptr: *anyopaque, event: *const Controller.Event) void {
        const self: *Changes = @ptrCast(@alignCast(ptr));
        const gpa = std.testing.allocator;
        const line = switch (event.*) {
            .append_record => |*record| print("append", record),
            .replace_record => |*record| print("replace", record),
            .record_text => |text| gpa.print("text {d} {s}", .{ text.id, text.text }),
            .remove_records => |ids| removal: {
                var line: std.Io.Writer.Allocating = .init(gpa);
                defer line.deinit();
                line.writer.writeAll("remove") catch unreachable;
                for (ids) |id| line.writer.print(" {d}", .{id}) catch unreachable;
                break :removal gpa.dupe(u8, line.written());
            },
            .snapshot,
            .live,
            .statistics,
            .state,
            .clear_conversation,
            .paste_replayed,
            .turn_ended,
            .messages_returned,
            .sign_in_ended,
            .fetch_ended,
            .no_account,
            .display,
            .startup_refused,
            .session_moved,
            => unreachable,
        } catch unreachable;
        self.lines.append(gpa, line) catch unreachable;
    }

    fn print(comptime verb: []const u8, record: *const Record) error{OutOfMemory}![]u8 {
        const text = switch (record.content) {
            .user, .thinking, .model => |list| list.items,
            .event => |*event| event.choices_corrupt,
            .user_note, .tool_result, .authorization => unreachable,
        };
        return std.testing.allocator.print(verb ++ " {d} {s}", .{ record.id, text });
    }

    fn expect(self: *Changes, expected: []const []const u8) !void {
        defer {
            for (self.lines.items) |line| std.testing.allocator.free(line);
            self.lines.clearRetainingCapacity();
        }
        try std.testing.expectEqual(expected.len, self.lines.items.len);
        for (expected, self.lines.items) |line, actual|
            try std.testing.expectEqualStrings(line, actual);
    }
};
