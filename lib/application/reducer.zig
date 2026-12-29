const std = @import("std");
const core = @import("core");
const Live = @import("Live.zig");
const Record = @import("Record.zig");
const Surface = @import("Surface.zig");
const testing = @import("testing.zig");

pub fn apply(
    self: *Surface,
    event: *const core.Session.Event,
    time: Surface.Time,
) !?core.Session.Outcome {
    self.applyAccounting(event, time);
    const turn = self.activeTurn() orelse return null;
    switch (event.*) {
        .setup_dropped => unreachable,
        .text_started => {
            finishThinking(self);
            try beginText(self, turn);
        },
        .text => |delta| {
            if (turn.lastBlock(.text) == null) {
                finishThinking(self);
                try beginText(self, turn);
            }
            try self.transcript.appendStream(.model, delta);
            const block = turn.lastBlock(.text).?;
            if (block.transcript_index == null) {
                block.transcript_index = self.transcript.runIndex();
                if (block.transcript_index != null)
                    self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = .complete });
            }
        },
        .reasoning_started => try beginThinking(self, turn, time.awake_ms),
        .reasoning => |delta| {
            if (turn.lastBlock(.reasoning) == null or self.thinking_active == null) {
                try beginThinking(self, turn, time.awake_ms);
            } else if (self.transcript.runIndex() != self.thinking_active) {
                _ = try openThinking(self, time.awake_ms);
            }
            try self.transcript.appendStream(.thinking, delta);
        },
        .tool_call_started => |name| {
            finishThinking(self);
            try startCall(self, turn, name, time.awake_ms);
        },
        .tool_call_arguments => |delta| growCall(turn, delta),
        .tool_started => |*call| {
            finishThinking(self);
            try runCall(self, turn, call, time);
        },
        .tool_progress => |*progress| {
            const block = turn.callById(progress.call_id) orelse return null;
            try block.call.?.keepProgress(self.gpa, &progress.progress);
        },
        .tool_result => |*result| {
            finishThinking(self);
            try settleCall(self, turn, result, time.awake_ms);
        },
        .committed => {
            finishThinking(self);
            self.transcript.endMessage();
            try self.transcript.writeAnswer(turn.committed, &self.answer);
            turn.committed = self.transcript.entries().len;
            turn.releaseBlocks(self.gpa, 0);
        },
        .tail_discarded => |count| try discardTail(self, turn, count),
        .checkpoint, .usage, .quota, .credits, .context, .context_paused => {},
        .model_served => |served| try recordServed(self, turn, &served, time),
        .attempt_failed => |*attempt| {
            finishThinking(self);
            restoreThinking(self, turn);
            self.transcript.endMessage();
            const uncommitted = self.transcript.entries()[turn.committed..];
            const status: Record.Work.Status = for (uncommitted) |*entry| {
                if (entry.record.work != null) break .failed;
            } else .complete;
            try self.transcript.append(
                &.{ .event = .{ .attempt_failed = .from(attempt) } },
                .{ .survives_discard = true },
            );
            self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = status });
        },
        .skill_loaded, .context_note => {
            const note: Record.Note = if (event.* == .skill_loaded)
                .{ .skill = event.skill_loaded }
            else
                .{ .context = event.context_note };
            if (note == .context and note.context == .handoff) {
                self.transcript.retained -= turn.thinking_discarded.items.len;
                turn.clearDiscardedThinking(self.gpa);
            }
            finishThinking(self);
            self.transcript.endMessage();
            try self.transcript.append(&.{ .user_note = note }, .{});
            self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = .complete });
        },
        .message_joined => |text| {
            finishThinking(self);
            self.transcript.endMessage();
            self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = .complete });
            try self.transcript.append(&.{ .user = text }, .{});
        },
        .retry_started => |start| {
            const source: Record.Source = switch (start) {
                .resent => .{ .event = .conversation_resent },
                .continue_requested => .{ .user_note = .retry },
            };
            try self.transcript.append(&source, .{});
        },
        .turn_ended => |outcome| {
            const status: Record.Work.Status = switch (outcome) {
                .stopped => |reason| switch (reason) {
                    .complete => .complete,
                    .truncated => .truncated,
                },
                .canceled => .canceled,
                .failed, .exhausted => .failed,
            };
            finishThinking(self);
            if (status != .complete) restoreThinking(self, turn);
            self.transcript.endMessage();
            try recordOutcome(self, &outcome);
            self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = status });
            self.endTurn(&outcome);
            return outcome;
        },
    }
    return null;
}

fn beginThinking(self: *Surface, turn: *Surface.Turn, now_ms: i64) !void {
    try turn.blocks.ensureUnusedCapacity(self.gpa, 1);
    const index = try openThinking(self, now_ms);
    turn.blocks.appendAssumeCapacity(
        .{ .kind = .reasoning, .transcript_index = index, .call = null },
    );
}

fn openThinking(self: *Surface, now_ms: i64) !usize {
    const index = try self.transcript.beginThinking(now_ms);
    self.thinking_active = index;
    return index;
}

fn finishThinking(self: *Surface) void {
    self.thinking_active = null;
}

fn beginText(self: *Surface, turn: *Surface.Turn) !void {
    self.transcript.endMessage();
    try turn.blocks.append(self.gpa, .{ .kind = .text, .transcript_index = null, .call = null });
    self.transcript.beginRun(.model);
}

fn startCall(self: *Surface, turn: *Surface.Turn, name: []const u8, now_ms: i64) !void {
    self.transcript.endMessage();
    try self.reserveLive(turn.blocks.items.len + 1);
    try turn.blocks.ensureUnusedCapacity(self.gpa, 1);
    if (turn.firstCall(&.{.streaming})) |block| block.call.?.phase = .queued;
    const call = try Surface.Call.init(self.gpa, &.{
        .name = name,
        .record_id = self.transcript.allocateId(),
        .opened_ms = now_ms,
    });
    turn.blocks.appendAssumeCapacity(.{ .kind = .call, .transcript_index = null, .call = call });
}

fn growCall(turn: *Surface.Turn, delta: []const u8) void {
    const block = turn.firstCall(&.{.streaming}) orelse return;
    block.call.?.bytes += delta.len;
}

fn runCall(
    self: *Surface,
    turn: *Surface.Turn,
    started: *const core.Tool.Call,
    time: Surface.Time,
) !void {
    const block = turn.firstCall(&.{ .streaming, .queued }) orelse return;
    const call = &block.call.?;
    try self.describeCall(call, started);
    call.id = try self.gpa.dupe(u8, started.id);
    call.phase = .{ .running = .{ .started_ms = time.awake_ms } };
    while (turn.firstCall(&.{.streaming})) |later| later.call.?.phase = .queued;
}

fn settleCall(
    self: *Surface,
    turn: *Surface.Turn,
    result: *const core.Session.Event.ToolResult,
    now_ms: i64,
) !void {
    const block = turn.callById(result.call.id) orelse
        turn.firstCall(&.{ .running, .queued, .streaming }) orelse
        return self.appendUnknownResult(result, now_ms);
    const call = &block.call.?;
    if (call.phase != .running) try self.describeCall(call, &result.call);
    block.transcript_index = try self.appendCallResult(call, result, &.{
        .now_ms = now_ms,
        .canceled = result.output.conditions.contains(.canceled),
    });
    const previous = call.phase;
    call.phase = .done;
    if (previous != .running or !call.isTask()) return;
    for (turn.blocks.items) |*other| {
        const peer = if (other.call) |*peer| peer else continue;
        if (peer.phase != .running or !peer.isTask()) continue;
        call.phase = .{ .awaiting_peers = .{
            .started_ms = previous.running.started_ms,
            .ended_ms = now_ms,
            .agent = call.agent(),
            .status = if (result.output.conditions.contains(.canceled))
                .canceled
            else if (result.output.hasFailure())
                .failed
            else if (result.output.conditions.contains(.incomplete))
                .partial
            else
                .complete,
        } };
        return;
    }
    for (turn.blocks.items) |*other| {
        const peer = if (other.call) |*peer| peer else continue;
        if (peer.phase == .awaiting_peers) peer.phase = .done;
    }
}

fn discardTail(self: *Surface, turn: *Surface.Turn, count: usize) !void {
    self.transcript.endMessage();
    const kept = turn.blocks.items.len -| count;
    if (kept == 0) self.answer.clearRetainingCapacity();
    var first: ?usize = null;
    for (turn.blocks.items[kept..]) |block| {
        const index = block.transcript_index orelse continue;
        first = if (first) |found| @min(found, index) else index;
    }
    if (first) |index| {
        const discarded = @max(index, turn.committed);
        try self.transcript.takeThinking(discarded, &turn.thinking_discarded);
        for (turn.blocks.items[0..kept]) |block| {
            if (block.kind != .call) continue;
            const retained = block.transcript_index orelse continue;
            if (retained >= discarded) self.transcript.list.items[retained].survives_discard = true;
        }
        if (self.thinking_active) |active| if (active >= discarded) finishThinking(self);
        self.transcript.discard(discarded);
    }
    turn.releaseBlocks(self.gpa, kept);
}

fn restoreThinking(self: *Surface, turn: *Surface.Turn) void {
    self.transcript.restoreThinking(&turn.thinking_discarded);
}

fn recordServed(
    self: *Surface,
    turn: *Surface.Turn,
    served: *const core.Session.Event.ModelServed,
    time: Surface.Time,
) !void {
    if (self.chosenModel()) |model| {
        if (model.sameName(served.requested) and model.serves(served.served)) return;
    }
    const reported = turn.served_buffer[0..turn.served_length];
    const length = @min(served.served.len, turn.served_buffer.len);
    if (std.mem.eql(u8, reported, served.served[0..length])) return;
    @memcpy(turn.served_buffer[0..length], served.served[0..length]);
    turn.served_length = length;
    self.transcript.endMessage();
    try self.transcript.append(&.{ .event = .{ .model_substituted = .{
        .requested = served.requested,
        .served = served.served,
    } } }, .{ .survives_discard = true });
    self.transcript.closeWork(&.{ .time_ms = time.awake_ms, .status = .complete });
}

fn recordOutcome(self: *Surface, outcome: *const core.Session.Outcome) !void {
    const event: Record.Event = switch (outcome.*) {
        .stopped => |reason| switch (reason) {
            .complete => return,
            .truncated => .reply_truncated,
        },
        .canceled => .turn_canceled,
        .exhausted => .tool_rounds_exhausted,
        .failed => |*failure| .{ .request_failed = .from(failure) },
    };
    try self.transcript.append(&.{ .event = event }, .{});
}

test "a tool call is pending while it streams and describes its command once it runs" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const call: core.Tool.Call = .{
        .id = "call",
        .name = "bash",
        .arguments = "{\"command\":\"git push\",\"description\":\"Push the branch\"}",
    };
    const time: Surface.Time = .{ .awake_ms = 1, .boot_ms = 1 };
    _ = try reduction.apply(&.{ .tool_call_started = "bash" }, time);
    _ = try reduction.apply(&.{ .tool_call_arguments = call.arguments }, time);
    const streaming = lastLive(&reduction).?;
    try std.testing.expectEqual(1, streaming.calls.len);
    try std.testing.expect(streaming.calls[0].phase == .pending);

    _ = try reduction.apply(&.{ .tool_started = call }, time);
    const running = lastLive(&reduction).?;
    try std.testing.expectEqual(1, running.calls.len);
    try std.testing.expectEqualStrings("Push the branch", running.calls[0].purpose.?.command);
    switch (running.calls[0].phase) {
        .pending, .finished => return error.TestUnexpectedResult,
        .running => |state| try std.testing.expectEqual(1, state.started_ms),
    }
}

test "a subagent reports an unlabeled command for stops but adds no description on cancel" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("Run the build.");
    const call: core.Tool.Call = .{
        .id = "build",
        .name = "bash",
        .arguments = "{\"command\":\"zig build\"}",
    };
    const time: Surface.Time = .{ .awake_ms = 1_000, .boot_ms = 1_000 };
    _ = try reduction.apply(&.{ .tool_call_started = call.name }, time);
    _ = try reduction.apply(&.{ .tool_started = call }, time);
    const timing: core.Tool.Progress.Timing = .{
        .command_id = 7,
        .started_ms = time.awake_ms,
        .deadline_ms = 121_000,
    };
    _ = try reduction.apply(&.{ .tool_progress = .{
        .call_id = call.id,
        .progress = .{ .bash = .{ .timing = timing, .output_bytes = 0 } },
    } }, time);
    const live = lastLive(&reduction).?;
    var names: [1][]const u8 = undefined;
    const report: core.Tool.Progress.Subagent = .{
        .agent = .{ .model = "a/m", .effort = .high },
        .phase = live.activity(&names).?,
        .phase_started_ms = time.awake_ms,
        .reports = 1,
    };
    try std.testing.expectEqual(timing, report.phase.running.command.?.timing.?);
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try report.writeNote(&writer, 6_000);
    try std.testing.expectEqualStrings("The subagent ran bash for 5.0s.", writer.buffered());
}

test "a progress report reaches the live call, and its agent reaches the result record" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const call: core.Tool.Call = .{
        .id = "s1",
        .name = "subagent",
        .arguments = "{\"prompt\":\"Review.\"}",
    };
    const time: Surface.Time = .{ .awake_ms = 1, .boot_ms = 1 };
    _ = try reduction.apply(&.{ .tool_call_started = "subagent" }, time);
    _ = try reduction.apply(&.{ .tool_started = call }, time);
    const progress: core.Tool.Progress = .{ .subagent = .{
        .agent = .{ .model = "openai/gpt-5.6-sol", .effort = .max },
        .phase = .{ .running = .{
            .names = &.{"bash"},
            .command = .{ .description = "Build the project" },
        } },
        .phase_started_ms = 1,
        .reports = 1,
    } };
    _ = try reduction.apply(&.{ .tool_progress = .{
        .call_id = "s1",
        .progress = progress,
    } }, time);
    _ = try reduction.apply(&.{ .tool_progress = .{
        .call_id = "unknown",
        .progress = .{ .bash = .{
            .timing = .{ .command_id = 1, .started_ms = 0, .deadline_ms = 1_000 },
            .output_bytes = 1,
        } },
    } }, time);
    const live = lastLive(&reduction).?;
    try std.testing.expectEqualStrings("subagent", live.calls[0].task() orelse return error.NoTask);
    const shown = live.calls[0].phase.running.progress.?.subagent;
    try std.testing.expectEqualStrings(
        "Build the project",
        shown.phase.running.command.?.description.?,
    );

    _ = try reduction.apply(&.{ .tool_result = .{
        .call = call,
        .output = .{ .content = "Looks good." },
    } }, time);
    const entries = reduction.surface.transcript.entries();
    const result = entries[entries.len - 1].record.content.tool_result;
    try std.testing.expectEqualStrings("openai/gpt-5.6-sol", result.agent.?.model);
    try std.testing.expectEqual(core.Provider.Effort.max, result.agent.?.effort);
}

test "a live subagent distinguishes absent context, unknown context, tokens, and window" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const time: Surface.Time = .{ .awake_ms = 1, .boot_ms = 1 };
    const call: core.Tool.Call = .{ .id = "s1", .name = "subagent", .arguments = "{}" };
    _ = try reduction.apply(&.{ .tool_call_started = call.name }, time);
    _ = try reduction.apply(&.{ .tool_started = call }, time);
    const readings = [_]?core.Tool.Progress.Context{
        null,
        .{ .tokens = null, .window = null },
        .{ .tokens = 100, .window = null },
        .{ .tokens = null, .window = 100 },
    };
    for (readings) |reading| {
        reduction.clear();
        _ = try reduction.apply(&.{ .tool_progress = .{ .call_id = call.id, .progress = .{
            .subagent = .{
                .agent = .{ .model = "a/m", .effort = .high, .context = reading },
                .phase = .thinking,
                .phase_started_ms = 1,
                .reports = 1,
            },
        } } }, time);
        const live = lastLive(&reduction) orelse return error.TestExpectedLiveUpdate;
        const agent = live.calls[0].phase.running.progress.?.subagent.agent;
        try std.testing.expectEqualDeep(reading, agent.context);
    }
}

fn lastLive(reduction: *const testing.Reduction) ?*const Live {
    var index = reduction.events.items.len;
    while (index > 0) {
        index -= 1;
        const event = &reduction.events.items[index];
        if (event.* == .live) return &event.live;
    }
    return null;
}

test "a joined message stays in the transcript when a later attempt fails" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const events = [_]core.Session.Event{
        .{ .tool_call_started = "read" },
        .{ .tool_started = .{ .id = "call", .name = "read", .arguments = "{}" } },
        .{ .tool_result = .{
            .call = .{ .id = "call", .name = "read", .arguments = "{}" },
            .output = .{ .content = "text" },
        } },
        .committed,
        .{ .message_joined = "Also." },
        .reasoning_started,
        .{ .reasoning = "lost" },
        .{ .tail_discarded = 1 },
        .{ .attempt_failed = .{
            .attempt = 1,
            .failure = .{ .reason = .overloaded },
            .delay_ms = 0,
        } },
        .text_started,
        .{ .text = "answer" },
        .committed,
    };
    for (&events) |*event| _ = try reduction.apply(event, .{ .awake_ms = 1, .boot_ms = 1 });
    var records: [16]Record = undefined;
    const entries = reduction.surface.transcript.entries();
    for (entries, records[0..entries.len]) |*entry, *record| record.* = entry.record;
    try testing.expectUsers(records[0..entries.len], &.{ "prompt", "Also." });
    const joined = for (entries, 0..) |*entry, index| {
        if (entry.record.content == .user and index > 0) break index;
    } else unreachable;
    try std.testing.expect(entries[joined - 1].record.work.?.end != null);
}

test "a turn at the round limit reports only text retained from the final reply" {
    const time: Surface.Time = .{ .awake_ms = 1, .boot_ms = 1 };
    const call: core.Tool.Call = .{ .id = "c1", .name = "read", .arguments = "{}" };
    for ([_][]const u8{ "", "partial" }) |final| {
        var reduction: testing.Reduction = undefined;
        reduction.init(std.testing.allocator, .{ .effort = .high });
        defer reduction.deinit();
        try reduction.start("prompt");
        const previous = [_]core.Session.Event{
            .text_started,
            .{ .text = "progress" },
            .{ .tool_call_started = call.name },
            .{ .tool_started = call },
            .{ .tool_result = .{ .call = call, .output = .{ .content = "ok" } } },
            .committed,
        };
        for (&previous) |*event| _ = try reduction.apply(event, time);
        if (final.len > 0) {
            _ = try reduction.apply(&.text_started, time);
            _ = try reduction.apply(&.{ .text = final }, time);
        }
        _ = try reduction.apply(&.{ .tool_call_started = call.name }, time);
        _ = try reduction.apply(&.{ .tail_discarded = 1 }, time);
        if (final.len > 0) _ = try reduction.apply(&.committed, time);
        _ = try reduction.apply(&.{ .turn_ended = .exhausted }, time);
        const ended = reduction.events.getLast().turn_ended;
        try std.testing.expectEqualStrings(final, ended.answer);
    }
}

test "the answer and one model substitution survive a discard of trailing thinking" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const events = [_]core.Session.Event{
        .text_started,
        .{ .text = "answer" },
        .reasoning_started,
        .{ .reasoning = "tail" },
        .{ .model_served = .{ .requested = "a", .served = "b" } },
        .{ .tail_discarded = 1 },
        .committed,
    };
    for (&events) |*event| _ = try reduction.apply(event, .{ .awake_ms = 1, .boot_ms = 1 });
    try std.testing.expectEqualStrings("answer", reduction.surface.answer.items);
    const entries = reduction.surface.transcript.entries();
    try std.testing.expectEqual(3, entries.len);
    try std.testing.expectEqualDeep(Record.Event{
        .model_substituted = .{ .requested = "a", .served = "b" },
    }, entries[2].record.content.event);
}

test "a failed handoff does not restore thinking from the discarded tool request" {
    var reduction: testing.Reduction = undefined;
    reduction.init(std.testing.allocator, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const events = [_]core.Session.Event{
        .reasoning_started,
        .{ .reasoning = "Plan the call." },
        .{ .tool_call_started = "write" },
        .context_paused,
        .{ .tail_discarded = 2 },
        .{ .context_note = .handoff },
        .text_started,
        .{ .text = "Partial handoff." },
        .reasoning_started,
        .{ .reasoning = "Next step." },
        .{ .tail_discarded = 1 },
        .committed,
        .{ .turn_ended = .{ .failed = .{ .reason = .network } } },
    };
    for (&events) |*event| _ = try reduction.apply(event, .{ .awake_ms = 1, .boot_ms = 1 });
    const entries = reduction.surface.transcript.entries();
    try std.testing.expectEqual(5, entries.len);
    try std.testing.expectEqualStrings("Partial handoff.", entries[2].record.content.model.items);
    try std.testing.expectEqualStrings("Next step.", entries[3].record.content.thinking.items);
}

test "a turn reduction frees each partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkReductionAllocations,
        .{},
    );
}

fn checkReductionAllocations(gpa: std.mem.Allocator) error{OutOfMemory}!void {
    var reduction: testing.Reduction = undefined;
    reduction.init(gpa, .{ .effort = .high });
    defer reduction.deinit();
    try reduction.start("prompt");
    const call: core.Tool.Call = .{
        .id = "call",
        .name = "read",
        .arguments = "{\"path\":\"a.zig\"}",
    };
    const events = [_]core.Session.Event{
        .{ .retry_started = .continue_requested },
        .reasoning_started,
        .{ .reasoning = "first" },
        .reasoning_started,
        .{ .reasoning = "discard" },
        .{ .tail_discarded = 1 },
        .reasoning_started,
        .{ .reasoning = "second" },
        .{ .tool_call_started = "read" },
        .{ .tool_call_arguments = call.arguments },
        .{ .tool_started = call },
        .{ .tool_progress = .{ .call_id = "call", .progress = .{ .subagent = .{
            .agent = .{ .model = "openai/gpt-5.6-sol", .effort = .high },
            .phase = .{ .running = .{
                .names = &.{"bash"},
                .command = .{ .description = "Build the project" },
            } },
            .phase_started_ms = 1,
            .reports = 1,
        } } } },
        .{ .tool_result = .{ .call = call, .output = .{ .content = "text" } } },
        .committed,
        .{ .message_joined = "Also." },
        .text_started,
        .{ .text = "answer" },
        .{ .model_served = .{ .requested = "requested", .served = "served" } },
        .{ .attempt_failed = .{
            .attempt = 1,
            .failure = .{ .reason = .overloaded },
            .delay_ms = 0,
        } },
        .{ .text = "again" },
        .committed,
        .{ .turn_ended = .{ .stopped = .complete } },
    };
    for (&events) |*event| _ = try reduction.apply(event, .{ .awake_ms = 1, .boot_ms = 1 });
    try reduction.start("next");
    const canceled = [_]core.Session.Event{
        .{ .retry_started = .resent },
        .reasoning_started,
        .{ .reasoning = "partial" },
        .{ .tail_discarded = 1 },
        .{ .turn_ended = .canceled },
    };
    for (&canceled) |*event| _ = try reduction.apply(event, .{ .awake_ms = 2, .boot_ms = 2 });
}
