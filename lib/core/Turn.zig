const std = @import("std");

const Conversation = @import("Conversation.zig");
const fatal = @import("fatal.zig");
const Provider = @import("Provider.zig");
const Runner = @import("Runner.zig");
const Session = @import("Session.zig");
const testing = @import("testing.zig");
const timeout = @import("timeout.zig");
const Tool = @import("Tool.zig");

const Turn = @This();

pub const tool_calls_max: usize = 64;
pub const read_only_calls_max: usize = 32;
pub const rounds_max: usize = 1000;
const skills_max: usize = 64;
const canceled_call_text = "Drinky canceled the call before it received its result. " ++
    "The call can have completed some or all of its work.";
const unstarted_call_text = "Drinky did not run the call because the turn ended.";

gpa: std.mem.Allocator,
io: std.Io,
options: Session.Options,
conversation: *Conversation,
prompts: *std.ArrayList(Session.Prompt),
waiting: *Session.Waiting,
shared: *Session.Shared,
setup: *const Session.Setup,
measured: ?Measured,

pub const End = struct {
    outcome: Session.Outcome,
    measured: ?Measured,

    pub fn deinit(self: *const End, gpa: std.mem.Allocator) void {
        self.outcome.deinit(gpa);
        if (self.measured) |*measured| measured.deinit(gpa);
    }
};

pub const Measured = struct {
    tokens: u64,
    account: []const u8,
    model: []const u8,
    effort: ?Provider.Effort,

    pub fn dupe(self: *const Measured, gpa: std.mem.Allocator) error{OutOfMemory}!Measured {
        const account = try gpa.dupe(u8, self.account);
        errdefer gpa.free(account);
        return .{
            .tokens = self.tokens,
            .account = account,
            .model = try gpa.dupe(u8, self.model),
            .effort = self.effort,
        };
    }

    pub fn deinit(self: *const Measured, gpa: std.mem.Allocator) void {
        gpa.free(self.account);
        gpa.free(self.model);
    }

    pub fn matches(self: *const Measured, setup: *const Session.Setup) bool {
        return std.mem.eql(u8, self.account, setup.account) and
            std.mem.eql(u8, self.model, setup.model) and
            self.effort == setup.effort;
    }
};

const Step = union(enum) {
    reply: Provider.Stop.Reason,
    ended: Session.Outcome,
};

const Reply = union(enum) {
    accepted: Provider.Stop.Reason,
    canceled,
    failed: Provider.Failure,
};

const Read = union(enum) {
    stopped: Provider.Stop,
    canceled,
    failed: Provider.Failure,
};

const Batch = struct {
    ready: std.Io.Event = .unset,
    finished: ?std.Io.Queue(usize) = null,
};

const AnswerError = Runner.Error || std.Io.ConcurrentError;

const Staging = struct {
    gpa: std.mem.Allocator,
    entries: std.ArrayList(Entry),
    order_hints: std.AutoHashMapUnmanaged(usize, Provider.Order) = .empty,
    text: std.ArrayList(u8),
    failure_message: std.ArrayList(u8),
    text_start: ?TextStart,
    text_order: ?Provider.Order,
    call_block: ?usize,
    reasoning_blocks: ?Session.Event.BlockRange,
    blocks: usize,
    usage: ?Provider.Usage,

    const TextStart = struct { block: usize, slot: usize };

    const Slot = struct {
        order: *Provider.Order,
        ordinary_minimum: ?u64 = null,
        merged: ?*Provider.Order = null,

        fn before(_: void, left: Slot, right: Slot) bool {
            const indexed = left.order.index != null;
            if (indexed != (right.order.index != null)) return indexed;
            return left.order.precedes(right.order);
        }
    };

    const Entry = struct {
        kind: Kind,
        blocks: ?Session.Event.BlockRange,
        order: Provider.Order,

        const Kind = union(enum) {
            item: Conversation.Item,
            call: Pending,
        };

        fn isProof(self: *const Entry) bool {
            return self.kind == .item and self.kind.item == .reasoning;
        }

        fn precedes(_: void, left: Entry, right: Entry) bool {
            return left.order.precedes(&right.order);
        }

        fn deinit(self: *const Entry, gpa: std.mem.Allocator) void {
            switch (self.kind) {
                .item => |item| item.deinit(gpa),
                .call => |pending| {
                    pending.call.deinit(gpa);
                    if (pending.output) |output| output.deinit(gpa);
                    if (pending.progress) |progress| progress.deinit(gpa);
                },
            }
        }
    };

    const Pending = struct {
        call: Tool.Call,
        output: ?Tool.Output,
        started: bool,
        progress: ?Tool.Progress = null,
    };

    const Kept = struct {
        count: usize,
        blocks: usize,
        last_output_block: usize,

        fn empty(self: *const Kept) bool {
            return self.count == 0;
        }
    };

    fn init(gpa: std.mem.Allocator) Staging {
        return .{
            .gpa = gpa,
            .entries = .empty,
            .text = .empty,
            .failure_message = .empty,
            .text_start = null,
            .text_order = null,
            .call_block = null,
            .reasoning_blocks = null,
            .blocks = 0,
            .usage = null,
        };
    }

    fn deinit(self: *Staging) void {
        self.discard();
        self.entries.deinit(self.gpa);
        self.order_hints.deinit(self.gpa);
        self.text.deinit(self.gpa);
        self.failure_message.deinit(self.gpa);
    }

    fn discard(self: *Staging) void {
        self.release(0);
        self.order_hints.clearRetainingCapacity();
        self.failure_message.clearRetainingCapacity();
        self.text_start = null;
        self.text_order = null;
        self.call_block = null;
        self.reasoning_blocks = null;
        self.blocks = 0;
        self.usage = null;
    }

    fn release(self: *Staging, kept_count: usize) void {
        for (self.entries.items[kept_count..]) |entry| entry.deinit(self.gpa);
        self.entries.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
    }

    fn appendText(self: *Staging, delta: []const u8) error{OutOfMemory}!bool {
        const started = self.text_start == null;
        if (started) {
            self.blocks += 1;
            self.text_start = .{ .block = self.blocks, .slot = self.entries.items.len };
        }
        try self.text.appendSlice(self.gpa, delta);
        return started;
    }

    fn flushText(self: *Staging) error{OutOfMemory}!void {
        if (self.text.items.len != 0)
            try self.keepMessage(try self.text.toOwnedSlice(self.gpa), self.text_order);
    }

    fn trackText(self: *Staging, order: *const Provider.Order) error{OutOfMemory}!void {
        if (self.text_order) |previous| {
            if (previous.appearance != order.appearance) try self.flushText();
        }
        self.text_order = order.*;
    }

    fn noteSequence(self: *Staging, sequence: []const usize) error{OutOfMemory}!void {
        for (sequence, 1..) |appearance, rank| {
            const hint = try self.order_hints.getOrPut(self.gpa, appearance);
            if (hint.found_existing) {
                hint.value_ptr.appearance = rank;
            } else {
                hint.value_ptr.* = .{ .appearance = rank };
            }
        }
    }

    fn resolveOrder(self: *Staging) error{OutOfMemory}!void {
        const entries = self.entries.items;
        var indexed: usize = 0;
        var sequenced = false;
        for (entries) |*entry| {
            if (self.order_hints.fetchRemove(entry.order.appearance)) |hint| {
                if (entry.isProof()) sequenced = true;
                if (entry.order.index == null) entry.order = hint.value;
            }
            indexed += @intFromBool(entry.order.index != null);
        }
        if (indexed == 0 or indexed == entries.len) return;

        const slots = try self.gpa.alloc(Slot, entries.len + self.order_hints.count());
        defer self.gpa.free(slots);
        var minimum: u64 = 0;
        for (entries, slots[0..entries.len]) |*entry, *slot| {
            slot.* = .{ .order = &entry.order };
            if (entry.isProof()) continue;
            slot.ordinary_minimum = minimum;
            if (entry.order.index) |index| minimum = @max(minimum, index +| 1);
        }
        var reserved = self.order_hints.valueIterator();
        for (slots[entries.len..]) |*slot| {
            slot.* = .{ .order = reserved.next().? };
            indexed += @intFromBool(slot.order.index != null);
        }
        std.mem.sort(Slot, slots, {}, Slot.before);
        const missing = slots[indexed..];
        const merged = !sequenced and mergeGaps(entries, slots[0..indexed], missing);
        var occupied: usize = 0;
        var next: u64 = 0;
        for (missing) |slot| {
            if (!merged) next = @max(next, slot.ordinary_minimum orelse 0);
            while (occupied < indexed) : (occupied += 1) {
                const index = slots[occupied].order.index.?;
                if (index > next) break;
                if (index == next) next +|= 1;
            }
            const order = if (merged) slot.merged.? else slot.order;
            order.index = next;
            next +|= 1;
        }
    }

    fn mergeGaps(entries: []Entry, fixed: []const Slot, missing: []Slot) bool {
        var floating: []const Slot = missing;
        var written: usize = 0;
        var start: usize = 0;
        var previous: ?u64 = null;
        for (0..fixed.len + 1) |rank| {
            var limit = missing.len;
            if (rank < fixed.len) {
                const index = fixed[rank].order.index.?;
                if (index == previous or index > rank + missing.len) return false;
                previous = index;
                if (fixed[rank].ordinary_minimum == null) continue;
                limit = @as(usize, @intCast(index)) - rank;
            }

            var end = start;
            var ordinary: usize = 0;
            while (end < entries.len) : (end += 1) {
                const entry = &entries[end];
                if (entry.isProof()) continue;
                if (entry.order.index != null) break;
                ordinary += 1;
            }
            if (rank < fixed.len and (end == entries.len or
                fixed[rank].order != &entries[end].order)) return false;
            if (written + ordinary > limit) return false;
            var quota = limit - written - ordinary;
            for (missing[written..limit]) |*slot| {
                while (start < end and entries[start].isProof()) start += 1;
                if (quota != 0) {
                    while (floating.len != 0 and floating[0].ordinary_minimum != null)
                        floating = floating[1..];
                    if (floating.len == 0) return false;
                    if (start == end or floating[0].order.precedes(&entries[start].order)) {
                        slot.merged = floating[0].order;
                        floating = floating[1..];
                        quota -= 1;
                        continue;
                    }
                }
                slot.merged = &entries[start].order;
                start += 1;
            }
            written = limit;
            start = end + 1;
        }
        return true;
    }

    fn finish(self: *Staging) error{OutOfMemory}!void {
        try self.flushText();
        const entries = self.entries.items;
        var count: usize = 0;
        for (entries) |*entry| count += @intFromBool(entry.isProof());
        if (count == 0) return;
        try self.resolveOrder();

        const proofs = try self.gpa.alloc(Entry, count);
        defer self.gpa.free(proofs);
        var output = entries.len;
        var source = entries.len;
        while (source > 0) {
            source -= 1;
            const entry = &entries[source];
            if (entry.isProof()) {
                count -= 1;
                proofs[count] = entry.*;
            } else {
                output -= 1;
                entries[output] = entry.*;
            }
        }
        std.sort.pdq(Entry, proofs, {}, Entry.precedes);
        var proof: usize = 0;
        for (entries) |*target| {
            if (output == entries.len or proofs[proof].order.precedes(&entries[output].order)) {
                target.* = proofs[proof];
                proof += 1;
                if (proof == proofs.len) break;
            } else {
                target.* = entries[output];
                output += 1;
            }
        }
    }

    fn keepMessage(
        self: *Staging,
        text: []const u8,
        order: ?Provider.Order,
    ) error{OutOfMemory}!void {
        errdefer self.gpa.free(text);
        const start = self.text_start orelse TextStart{
            .block = self.blocks,
            .slot = self.entries.items.len,
        };
        try self.entries.insert(self.gpa, start.slot, .{
            .kind = .{ .item = .{ .message = .{ .role = .assistant, .text = text } } },
            .blocks = .{ .first = start.block, .last = start.block },
            .order = order orelse .{ .appearance = start.slot + 1 },
        });
        self.text_start = null;
        self.text_order = null;
        self.text.clearRetainingCapacity();
    }

    fn keep(
        self: *Staging,
        output: *const Provider.Output,
        order: ?Provider.Order,
    ) error{ Invalid, OutOfMemory }!void {
        const completion = order orelse Provider.Order{ .appearance = self.entries.items.len + 1 };
        switch (output.*) {
            .message => |text| {
                if (text.len == 0) return error.Invalid;
                try self.keepMessage(try self.gpa.dupe(u8, text), order);
            },
            .reasoning, .late_reasoning, .detached_reasoning => |*proof| {
                if (proof.account.len == 0 or proof.payload.len == 0) return error.Invalid;
                const copy = try proof.dupe(self.gpa);
                errdefer copy.deinit(self.gpa);
                const detached = output.* == .detached_reasoning;
                try self.entries.append(self.gpa, .{
                    .kind = .{ .item = .{ .reasoning = copy } },
                    .blocks = if (detached) null else self.reasoning_blocks,
                    .order = completion,
                });
                if (!detached) self.reasoning_blocks = null;
            },
            .tool_call => |*call| {
                if (call.id.len == 0 or self.duplicate(call.id)) return error.Invalid;
                const arguments = call.argumentsJson();
                if (!try objectJson(self.gpa, arguments)) return error.Invalid;
                const source: Tool.Call = .{
                    .id = call.id,
                    .name = call.name,
                    .arguments = arguments,
                };
                const copy = try source.dupe(self.gpa);
                errdefer copy.deinit(self.gpa);
                const block = self.call_block orelse self.blocks;
                try self.entries.append(self.gpa, .{
                    .kind = .{ .call = .{ .call = copy, .output = null, .started = false } },
                    .blocks = .{ .first = block, .last = block },
                    .order = completion,
                });
                self.call_block = null;
            },
        }
    }

    fn duplicate(self: *const Staging, id: []const u8) bool {
        for (self.entries.items) |entry| switch (entry.kind) {
            .call => |pending| if (std.mem.eql(u8, pending.call.id, id)) return true,
            .item => {},
        };
        return false;
    }

    fn hasCalls(self: *const Staging) bool {
        for (self.entries.items) |entry| {
            if (entry.kind == .call) return true;
        }
        return false;
    }

    fn callIndexes(self: *const Staging, buffer: *[tool_calls_max]usize) []const usize {
        var count: usize = 0;
        for (self.entries.items, 0..) |entry, index| {
            if (entry.kind != .call) continue;
            buffer[count] = index;
            count += 1;
        }
        return buffer[0..count];
    }

    fn pendingAt(self: *Staging, index: usize) *Pending {
        return &self.entries.items[index].kind.call;
    }

    fn keepFailure(self: *Staging, failure: *const Provider.Failure) Provider.Failure {
        self.failure_message.clearRetainingCapacity();
        self.failure_message.appendSlice(self.gpa, failure.message) catch fatal.outOfMemory();
        return .{
            .reason = failure.reason,
            .retry_after_ms = failure.retry_after_ms,
            .message = self.failure_message.items,
        };
    }

    fn resolve(self: *const Staging) Kept {
        const entries = self.entries.items;
        var count = entries.len;
        var unanswered = self.call_block;
        for (entries, 0..) |entry, index| {
            if (entry.kind == .call and entry.kind.call.output == null) {
                unanswered = entry.blocks.?.first;
                count = index;
                break;
            }
        }
        while (count > 0 and entries[count - 1].isProof()) count -= 1;
        var blocks: usize = 0;
        var last_output_block: usize = 0;
        for (entries[0..count]) |entry| {
            const range = entry.blocks orelse continue;
            blocks = @max(blocks, range.last);
            if (!entry.isProof()) last_output_block = @max(last_output_block, range.last);
        }
        if (unanswered) |first| blocks = @max(last_output_block, @min(blocks, first -| 1));
        return .{ .count = count, .blocks = blocks, .last_output_block = last_output_block };
    }

    fn preview(
        self: *const Staging,
        items: *std.ArrayList(Conversation.Item),
        unfinished: *std.ArrayList([]const u8),
    ) error{OutOfMemory}!void {
        const gpa = self.gpa;
        const entries = self.entries.items;
        var count = entries.len;
        while (count > 0 and entries[count - 1].isProof()) count -= 1;
        for (entries[0..count]) |*entry| {
            try items.ensureUnusedCapacity(gpa, 1);
            items.appendAssumeCapacity(switch (entry.kind) {
                .item => |*item| try item.dupe(gpa),
                .call => |*pending| .{ .tool_call = try pending.call.dupe(gpa) },
            });
        }
        for (entries[0..count]) |*entry| {
            const pending = switch (entry.kind) {
                .call => |*pending| pending,
                .item => continue,
            };
            try items.ensureUnusedCapacity(gpa, 1);
            try unfinished.ensureUnusedCapacity(gpa, 1);
            const output = pending.output orelse Session.Durable.interrupted_output;
            const result: Tool.Result = .{ .call_id = pending.call.id, .output = output };
            items.appendAssumeCapacity(.{ .tool_result = try result.dupe(gpa) });
            if (pending.output == null)
                unfinished.appendAssumeCapacity(try gpa.dupe(u8, pending.call.id));
        }
    }
};

const CallSink = struct {
    turn: *Turn,
    pending: *Staging.Pending,

    const vtable: Runner.Sink.VTable = .{ .emit = forward };

    fn sink(self: *CallSink) Runner.Sink {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn forward(ptr: *anyopaque, event: *const Runner.Event) void {
        const self: *CallSink = @ptrCast(@alignCast(ptr));
        const turn = self.turn;
        switch (event.*) {
            .quota => |quota| turn.emit(&.{ .quota = quota }),
            .credits => |credits| turn.emit(&.{ .credits = credits }),
            .progress => |*progress| {
                const kept = progress.dupe(turn.gpa) catch fatal.outOfMemory();
                if (self.pending.progress) |*previous| previous.deinit(turn.gpa);
                self.pending.progress = kept;
                turn.emit(&.{ .tool_progress = .{
                    .call_id = self.pending.call.id,
                    .progress = progress.*,
                } });
            },
        }
    }
};

fn closedCallText(pending: *const Staging.Pending) []const u8 {
    return if (pending.started) canceled_call_text else unstarted_call_text;
}

fn closedCallContent(self: *const Turn, pending: *const Staging.Pending) error{OutOfMemory}![]u8 {
    const subagent = if (pending.progress) |*progress| switch (progress.*) {
        .subagent => |*subagent| subagent,
        .bash => null,
    } else null;
    const known = subagent orelse return self.gpa.dupe(u8, closedCallText(pending));
    var content: std.Io.Writer.Allocating = .init(self.gpa);
    errdefer content.deinit();
    const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    content.writer.print("{s} ", .{closedCallText(pending)}) catch return error.OutOfMemory;
    known.writeNote(&content.writer, now_ms) catch return error.OutOfMemory;
    return content.toOwnedSlice();
}

pub fn run(self: *Turn) End {
    const outcome = self.rounds();
    return .{ .outcome = outcome, .measured = self.measured };
}

fn emit(self: *Turn, event: *const Session.Event) void {
    self.options.sink.emit(self.io, event);
}

fn rounds(self: *Turn) Session.Outcome {
    var staging: Staging = .init(self.gpa);
    defer staging.deinit();
    var round: usize = 0;
    while (round < rounds_max) : (round += 1) {
        const reason = switch (self.step(&staging)) {
            .reply => |reason| reason,
            .ended => |outcome| return outcome,
        };
        const calls = staging.hasCalls();
        if (calls and round + 1 == rounds_max) {
            self.commit(&staging) catch fatal.outOfMemory();
            return .exhausted;
        }
        if (calls) self.publishPending(&staging);
        if (calls) self.answer(&staging) catch |err| {
            if (err == error.Canceled) self.answerCanceled(&staging);
            self.commit(&staging) catch fatal.outOfMemory();
            return switch (err) {
                error.Canceled => .canceled,
                error.OutOfMemory => fatal.outOfMemory(),
                error.ConcurrencyUnavailable => .{
                    .failed = .{ .reason = .concurrency_unavailable },
                },
            };
        };
        self.commit(&staging) catch fatal.outOfMemory();
        const loaded = self.loadSkills() catch |err| return switch (err) {
            error.Canceled => .canceled,
            error.OutOfMemory => fatal.outOfMemory(),
        };
        if (!calls and !loaded) return .{ .stopped = reason };
        if (round + 1 < rounds_max) self.joinWaiting();
    }
    return .exhausted;
}

fn step(self: *Turn, staging: *Staging) Step {
    var attempt: u32 = 1;
    while (true) : (attempt += 1) {
        switch (self.reply(staging)) {
            .accepted => |reason| return .{ .reply = reason },
            .canceled => return self.endCanceled(staging),
            .failed => |failure| {
                const delay_ms = self.setup.retry.delay(attempt, &failure) orelse
                    return self.endFailed(staging, &failure);
                if (staging.blocks > 0) self.emit(&.{ .tail_discarded = staging.blocks });
                self.emit(&.{ .attempt_failed = .{
                    .attempt = attempt,
                    .failure = failure,
                    .delay_ms = delay_ms,
                } });
                staging.discard();
                timeout.sleep(self.io, delay_ms) catch return .{ .ended = .canceled };
            },
        }
    }
}

fn endCanceled(self: *Turn, staging: *Staging) Step {
    self.commit(staging) catch fatal.outOfMemory();
    return .{ .ended = .canceled };
}

fn endFailed(self: *Turn, staging: *Staging, failure: *const Provider.Failure) Step {
    const outcome: Session.Outcome = .{
        .failed = failure.dupe(self.gpa) catch fatal.outOfMemory(),
    };
    self.commit(staging) catch fatal.outOfMemory();
    return .{ .ended = outcome };
}

fn reply(self: *Turn, staging: *Staging) Reply {
    staging.discard();
    const setup = self.setup;
    const request: Provider.Request = .{
        .model = setup.model,
        .system = setup.system,
        .items = self.conversation.items.items,
        .tools = self.options.tools,
        .tokens_max = setup.tokens_max,
        .effort = setup.effort,
        .cache_key = &self.conversation.cache_key,
    };
    setup.provider.open(&request) catch |err| return switch (err) {
        error.Canceled => .canceled,
        error.OutOfMemory => fatal.outOfMemory(),
    };
    defer setup.provider.close();
    const result = self.read(staging, setup.provider);
    staging.finish() catch fatal.outOfMemory();
    const stop = switch (result) {
        .stopped => |stop| stop,
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    };
    const calls = staging.hasCalls();
    if (calls and stop.reason != .complete) return .{ .failed = .{ .reason = .invalid_reply } };
    const kept = staging.resolve();
    if (!calls and kept.empty()) return .{ .failed = .{ .reason = .empty_reply } };
    if (staging.usage) |usage| self.measure(usage.total(), setup);
    if (stop.model.len != 0 and !std.mem.eql(u8, stop.model, setup.model)) {
        self.emit(&.{ .model_served = .{ .requested = setup.model, .served = stop.model } });
    }
    return .{ .accepted = stop.reason };
}

fn read(self: *Turn, staging: *Staging, provider: Provider) Read {
    defer if (staging.usage) |usage| self.emit(&.{ .usage = usage });
    var invalid = false;
    var tool_calls: usize = 0;
    for (0..Provider.reply_events_max) |_| {
        const maybe_event = provider.next() catch |err| return switch (err) {
            error.Canceled => .canceled,
            error.OutOfMemory => fatal.outOfMemory(),
        };
        const event = maybe_event orelse return .{ .failed = .{ .reason = .invalid_reply } };
        switch (event) {
            .stopped => |stop| {
                if (invalid) return .{ .failed = .{ .reason = .invalid_reply } };
                return .{ .stopped = stop };
            },
            .failed => |*failure| return .{ .failed = staging.keepFailure(failure) },
            .output, .ordered_output => {
                const output = if (event == .output)
                    &event.output
                else
                    &event.ordered_output.output;
                if (output.* == .tool_call) {
                    if (tool_calls == tool_calls_max) {
                        return .{ .failed = .{ .reason = .too_many_tool_calls } };
                    }
                    tool_calls += 1;
                }
                if (invalid) continue;
                const order = if (event == .ordered_output) event.ordered_output.order else null;
                switch (output.*) {
                    .reasoning => if (staging.reasoning_blocks == null)
                        self.startReasoning(staging),
                    .late_reasoning, .detached_reasoning => {},
                    .tool_call => |*call| if (staging.call_block == null)
                        self.startCall(staging, call.name),
                    .message => |text| {
                        if (order) |*value|
                            staging.trackText(value) catch fatal.outOfMemory();
                        if (staging.text_start == null and text.len != 0)
                            self.showMessage(staging, text);
                    },
                }
                staging.keep(output, order) catch |err| switch (err) {
                    error.Invalid => invalid = true,
                    error.OutOfMemory => fatal.outOfMemory(),
                };
            },
            .reserved_output => |order| staging.order_hints.put(
                self.gpa,
                order.appearance,
                order,
            ) catch fatal.outOfMemory(),
            .output_sequence => |sequence| staging.noteSequence(sequence) catch fatal.outOfMemory(),
            .text, .ordered_text => {
                const delta = if (event == .ordered_text) delta: {
                    staging.trackText(&event.ordered_text.order) catch fatal.outOfMemory();
                    break :delta event.ordered_text.delta orelse continue;
                } else event.text;
                const started = staging.appendText(delta) catch fatal.outOfMemory();
                if (started) self.emit(&.text_started);
                self.emit(&.{ .text = delta });
            },
            .reasoning_started => self.startReasoning(staging),
            .reasoning => |delta| {
                if (staging.reasoning_blocks == null) self.startReasoning(staging);
                self.emit(&.{ .reasoning = delta });
            },
            .tool_call_started => |name| self.startCall(staging, name),
            .tool_call_arguments => |delta| self.emit(&.{ .tool_call_arguments = delta }),
            .usage => |usage| staging.usage = usage,
            .quota => |quota| self.emit(&.{ .quota = quota }),
            .credits => |credits| self.emit(&.{ .credits = credits }),
        }
    }
    return .{ .failed = .{ .reason = .invalid_reply } };
}

fn startReasoning(self: *Turn, staging: *Staging) void {
    staging.blocks += 1;
    if (staging.reasoning_blocks) |*blocks| {
        blocks.last = staging.blocks;
    } else {
        staging.reasoning_blocks = .{ .first = staging.blocks, .last = staging.blocks };
    }
    self.emit(&.reasoning_started);
}

fn startCall(self: *Turn, staging: *Staging, name: []const u8) void {
    staging.blocks += 1;
    staging.call_block = staging.blocks;
    self.emit(&.{ .tool_call_started = name });
}

fn showMessage(self: *Turn, staging: *Staging, text: []const u8) void {
    staging.blocks += 1;
    self.emit(&.text_started);
    self.emit(&.{ .text = text });
}

fn measure(self: *Turn, tokens: u64, setup: *const Session.Setup) void {
    const account = self.gpa.dupe(u8, setup.account) catch fatal.outOfMemory();
    const model = self.gpa.dupe(u8, setup.model) catch fatal.outOfMemory();
    if (self.measured) |*measured| measured.deinit(self.gpa);
    self.measured = .{
        .tokens = tokens,
        .account = account,
        .model = model,
        .effort = setup.effort,
    };
    self.emit(&.{ .context = tokens });
}

fn answer(self: *Turn, staging: *Staging) AnswerError!void {
    var buffer: [tool_calls_max]usize = undefined;
    const calls = staging.callIndexes(&buffer);
    var position: usize = 0;
    while (position < calls.len) {
        try self.io.checkCancel();
        const pending = staging.pendingAt(calls[position]);
        if (Tool.executionOf(self.options.tools, pending.call.name).mutates()) {
            if (!try self.shared.allowMutation(self.io)) {
                self.settle(staging, calls[position], .{
                    .content = try self.gpa.dupe(u8, "Drinky could not save the pending call. " ++
                        "Drinky did not run the call."),
                    .conditions = .initOne(.failed),
                });
                position += 1;
                continue;
            }
            pending.started = true;
            self.emit(&.{ .tool_started = pending.call });
            var sink: CallSink = .{ .turn = self, .pending = pending };
            const output = try self.options.runner.run(
                self.gpa,
                &pending.call,
                self.history(),
                self.setup.variables,
                sink.sink(),
            );
            self.settle(staging, calls[position], output);
            position += 1;
            continue;
        }
        position += try self.answerBatch(staging, calls[position..]);
    }
}

fn answerBatch(self: *Turn, staging: *Staging, calls: []const usize) AnswerError!usize {
    var futures: [read_only_calls_max]std.Io.Future(Runner.Error!Tool.Output) = undefined;
    var sinks: [read_only_calls_max]CallSink = undefined;
    var positions: [read_only_calls_max]usize = undefined;
    var batch: Batch = .{};
    var spawned: usize = 0;
    var limited: usize = 0;
    var limited_max = read_only_calls_max;
    for (calls[0..@min(calls.len, read_only_calls_max)]) |index| {
        const pending = staging.pendingAt(index);
        const call = &pending.call;
        switch (Tool.executionOf(self.options.tools, call.name)) {
            .mutating => break,
            .read_only => {},
            .limited_read_only => |limit| {
                std.debug.assert(limit > 0);
                limited_max = @min(limited_max, limit);
                if (limited >= limited_max) break;
                limited += 1;
                if (batch.finished == null) batch.finished = .init(&positions);
            },
        }
        sinks[spawned] = .{ .turn = self, .pending = pending };
        futures[spawned] = self.io.concurrent(runCall, .{ &sinks[spawned], &batch, spawned }) catch
            break;
        spawned += 1;
        pending.started = true;
        self.emit(&.{ .tool_started = call.* });
    }
    if (spawned == 0) return error.ConcurrencyUnavailable;
    batch.ready.set(self.io);
    defer for (futures[0..spawned], 0..) |*future, position| {
        if (sinks[position].pending.output != null) continue;
        const output = future.cancel(self.io) catch |err| switch (err) {
            error.Canceled => continue,
            error.OutOfMemory => fatal.outOfMemory(),
        };
        self.settle(staging, calls[position], output);
    };
    for (0..spawned) |joined| {
        const position = if (batch.finished) |*finished|
            finished.getOne(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Closed => unreachable,
            }
        else
            joined;
        const output = try futures[position].await(self.io);
        self.settle(staging, calls[position], output);
    }
    return spawned;
}

fn runCall(sink: *CallSink, batch: *Batch, position: usize) Runner.Error!Tool.Output {
    const turn = sink.turn;
    try batch.ready.wait(turn.io);
    defer if (batch.finished) |*finished|
        finished.putOneUncancelable(turn.io, position) catch unreachable;
    return turn.options.runner.run(
        turn.gpa,
        &sink.pending.call,
        turn.history(),
        turn.setup.variables,
        sink.sink(),
    );
}

fn history(self: *const Turn) []const Conversation.Item {
    return self.conversation.items.items;
}

fn settle(self: *Turn, staging: *Staging, index: usize, output: Tool.Output) void {
    const pending = staging.pendingAt(index);
    pending.output = output;
    self.emit(&.{ .tool_result = .{ .call = pending.call, .output = output } });
    self.publishPending(staging);
}

fn publishPending(self: *Turn, staging: *const Staging) void {
    var items: std.ArrayList(Conversation.Item) = .empty;
    var unfinished: std.ArrayList([]const u8) = .empty;
    staging.preview(&items, &unfinished) catch fatal.outOfMemory();
    const revision = revision: {
        self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        self.shared.replacePending(self.gpa, items, unfinished);
        break :revision self.shared.advance();
    };
    self.emit(&.{ .checkpoint = revision });
}

fn answerCanceled(self: *Turn, staging: *Staging) void {
    var buffer: [tool_calls_max]usize = undefined;
    for (staging.callIndexes(&buffer)) |index| {
        const pending = staging.pendingAt(index);
        if (pending.output != null) continue;
        const content = self.closedCallContent(pending) catch fatal.outOfMemory();
        self.settle(staging, index, .{ .content = content, .conditions = .initOne(.canceled) });
    }
}

fn loadSkills(self: *Turn) Runner.Error!bool {
    var loaded = false;
    for (0..skills_max) |_| {
        const items = self.conversation.items.items;
        const skill = (try self.options.runner.takeSkill(self.gpa, items)) orelse break;
        defer {
            self.gpa.free(skill.name);
            self.gpa.free(skill.source);
        }
        const revision = revision: {
            self.shared.lock(self.io);
            defer self.shared.unlock(self.io);
            self.conversation.append(self.gpa, .{
                .message = .{ .role = .user, .text = skill.text },
            }) catch |err| {
                self.gpa.free(skill.text);
                return err;
            };
            break :revision self.shared.advance();
        };
        self.emit(&.{ .skill_loaded = .{ .name = skill.name, .source = skill.source } });
        self.emit(&.{ .checkpoint = revision });
        loaded = true;
    }
    return loaded;
}

fn joinWaiting(self: *Turn) void {
    var texts: std.ArrayList([]const u8) = .empty;
    defer texts.deinit(self.gpa);
    const revision = revision: {
        self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        texts = self.waiting.take(self.io);
        if (texts.items.len == 0) return;
        const items = &self.conversation.items;
        items.ensureUnusedCapacity(self.gpa, texts.items.len) catch fatal.outOfMemory();
        self.prompts.ensureUnusedCapacity(self.gpa, texts.items.len) catch fatal.outOfMemory();
        for (texts.items) |text| {
            self.prompts.appendAssumeCapacity(.{ .item = items.items.len, .turn = null });
            items.appendAssumeCapacity(.{ .message = .{ .role = .user, .text = text } });
        }
        break :revision self.shared.advance();
    };
    for (texts.items) |text| self.emit(&.{ .message_joined = text });
    self.emit(&.{ .checkpoint = revision });
}

fn commit(self: *Turn, staging: *Staging) error{OutOfMemory}!void {
    defer staging.discard();
    const kept = staging.resolve();
    const dropped = staging.blocks - kept.blocks;
    var orphaned = false;
    for (staging.entries.items[kept.count..]) |entry| {
        if (!entry.isProof()) continue;
        const range = entry.blocks orelse continue;
        if (range.last <= kept.last_output_block or range.first > kept.blocks) continue;
        self.emit(&.{ .reasoning_orphaned = range });
        orphaned = true;
    }
    if (dropped > 0 or orphaned) self.emit(&.{ .tail_discarded = dropped });
    const revision = try self.appendKept(staging, kept.count) orelse return;
    if (kept.count > 0) self.emit(&.committed);
    self.emit(&.{ .checkpoint = revision });
}

fn appendKept(self: *Turn, staging: *Staging, kept_count: usize) error{OutOfMemory}!?u64 {
    const entries = staging.entries.items[0..kept_count];
    var call_count: usize = 0;
    for (entries) |entry| call_count += @intFromBool(entry.kind == .call);
    const count = kept_count + call_count;
    self.shared.lock(self.io);
    defer self.shared.unlock(self.io);
    const pending_dropped = self.shared.clearPending(self.gpa);
    if (count == 0) return if (pending_dropped) self.shared.advance() else null;

    var ids: std.ArrayList([]u8) = .empty;
    defer ids.deinit(self.gpa);
    errdefer for (ids.items) |id| self.gpa.free(id);
    try ids.ensureTotalCapacity(self.gpa, call_count);
    for (entries) |entry| switch (entry.kind) {
        .call => |pending| ids.appendAssumeCapacity(try self.gpa.dupe(u8, pending.call.id)),
        .item => {},
    };
    const items = &self.conversation.items;
    try items.ensureUnusedCapacity(self.gpa, count);

    for (entries) |entry| switch (entry.kind) {
        .item => |item| items.appendAssumeCapacity(item),
        .call => |pending| items.appendAssumeCapacity(.{ .tool_call = pending.call }),
    };
    var id_index: usize = 0;
    for (entries) |entry| switch (entry.kind) {
        .call => |pending| {
            items.appendAssumeCapacity(.{
                .tool_result = .{ .call_id = ids.items[id_index], .output = pending.output.? },
            });
            if (pending.progress) |progress| progress.deinit(self.gpa);
            id_index += 1;
        },
        .item => {},
    };
    staging.release(kept_count);
    return self.shared.advance();
}

fn objectJson(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return false;
    return std.json.validate(gpa, trimmed);
}

test "staging releases the proof and complete and partial text at every allocation failure" {
    try std.testing.checkAllAllocationFailures(testing.no_resize_allocator, stageProof, .{});
}

fn stageProof(gpa: std.mem.Allocator) !void {
    var staging: Staging = .init(gpa);
    defer staging.deinit();
    _ = try staging.appendText("fir");
    try staging.keep(&.{ .message = "first" }, null);
    _ = try staging.appendText("sec");
    try staging.keep(&.{ .late_reasoning = .{ .account = "account-a", .payload = "p" } }, .{
        .appearance = 3,
        .index = 1,
    });
    try staging.noteSequence(&.{ 1, 3, 2 });
    try staging.finish();
}

test "a pending tail keeps the results in call order and identifies unfinished calls" {
    const gpa = std.testing.allocator;
    var staging: Staging = .init(gpa);
    defer staging.deinit();
    const outputs = [_]Provider.Output{
        .{ .reasoning = .{ .account = "account-a", .payload = "p1" } },
        .{ .message = "I read the files." },
        .{ .tool_call = .{ .id = "c1", .name = "read", .arguments = "{}" } },
        .{ .tool_call = .{ .id = "c2", .name = "write", .arguments = "{}" } },
        .{ .tool_call = .{ .id = "c3", .name = "write", .arguments = "{}" } },
        .{ .reasoning = .{ .account = "account-a", .payload = "p2" } },
    };
    for (&outputs) |*output| try staging.keep(output, null);
    var buffer: [tool_calls_max]usize = undefined;
    const calls = staging.callIndexes(&buffer);
    staging.pendingAt(calls[0]).output = .{ .content = try gpa.dupe(u8, "done") };
    staging.pendingAt(calls[1]).started = true;

    var items: std.ArrayList(Conversation.Item) = .empty;
    defer {
        for (items.items) |item| item.deinit(gpa);
        items.deinit(gpa);
    }
    var unfinished: std.ArrayList([]const u8) = .empty;
    defer {
        for (unfinished.items) |id| gpa.free(id);
        unfinished.deinit(gpa);
    }
    try staging.preview(&items, &unfinished);

    const tags = [_]std.meta.Tag(Conversation.Item){
        .reasoning,   .message,     .tool_call,   .tool_call, .tool_call,
        .tool_result, .tool_result, .tool_result,
    };
    try std.testing.expectEqual(tags.len, items.items.len);
    for (tags, items.items) |tag, item| try std.testing.expectEqual(tag, std.meta.activeTag(item));
    const results = items.items[5..];
    try std.testing.expectEqualStrings("done", results[0].tool_result.output.content);
    try std.testing.expect(results[1].tool_result.output.conditions.contains(.canceled));
    try std.testing.expect(results[2].tool_result.output.conditions.contains(.canceled));
    try std.testing.expectEqual(@as(usize, 2), unfinished.items.len);
    try std.testing.expectEqualStrings("c2", unfinished.items[0]);
    try std.testing.expectEqualStrings("c3", unfinished.items[1]);
}
