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
context: Tool.Progress.Context,
measured: *?Measured,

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
    text: std.ArrayList(u8),
    failure_message: std.ArrayList(u8),
    text_slot: ?usize,
    open_block: ?Block,
    blocks: usize,
    usage: ?Provider.Usage,

    const Entry = struct {
        kind: Kind,
        block_end: usize,

        const Kind = union(enum) {
            item: Conversation.Item,
            text,
            call: Pending,
        };

        fn deinit(self: *const Entry, gpa: std.mem.Allocator) void {
            switch (self.kind) {
                .item => |item| item.deinit(gpa),
                .text => {},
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

    const Block = enum { text, reasoning, call };

    const Kept = struct {
        count: usize,
        blocks: usize,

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
            .text_slot = null,
            .open_block = null,
            .blocks = 0,
            .usage = null,
        };
    }

    fn deinit(self: *Staging) void {
        self.discard();
        self.entries.deinit(self.gpa);
        self.text.deinit(self.gpa);
        self.failure_message.deinit(self.gpa);
    }

    fn discard(self: *Staging) void {
        self.release(0);
        self.failure_message.clearRetainingCapacity();
        self.text_slot = null;
        self.open_block = null;
        self.blocks = 0;
        self.usage = null;
    }

    fn release(self: *Staging, kept_count: usize) void {
        for (self.entries.items[kept_count..]) |entry| entry.deinit(self.gpa);
        self.entries.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
    }

    fn openBlock(self: *Staging, block: Block) void {
        self.blocks += 1;
        self.open_block = block;
    }

    fn closeBlock(self: *Staging, block: Block) void {
        if (self.open_block == block) self.open_block = null;
    }

    fn appendText(self: *Staging, delta: []const u8) error{OutOfMemory}!bool {
        const started = self.open_block != .text;
        if (started) {
            try self.flushText();
            self.openBlock(.text);
        }
        if (self.text_slot == null) try self.placeText();
        try self.text.appendSlice(self.gpa, delta);
        return started;
    }

    fn placeText(self: *Staging) error{OutOfMemory}!void {
        try self.entries.append(self.gpa, .{ .kind = .text, .block_end = self.blocks });
        self.text_slot = self.entries.items.len - 1;
    }

    fn flushText(self: *Staging) error{OutOfMemory}!void {
        const slot = self.text_slot orelse return;
        if (self.text.items.len == 0) {
            self.text_slot = null;
            _ = self.entries.orderedRemove(slot);
            return;
        }
        const text = try self.text.toOwnedSlice(self.gpa);
        self.entries.items[slot].kind = .{
            .item = .{ .message = .{ .role = .assistant, .text = text } },
        };
        self.text_slot = null;
    }

    fn keep(self: *Staging, output: *const Provider.Output) error{ Invalid, OutOfMemory }!void {
        switch (output.*) {
            .message => |text| {
                if (text.len == 0) return error.Invalid;
                const copy = try self.gpa.dupe(u8, text);
                errdefer self.gpa.free(copy);
                const item: Conversation.Item = .{
                    .message = .{ .role = .assistant, .text = copy },
                };
                self.closeBlock(.text);
                const slot = self.text_slot orelse {
                    try self.entries.append(self.gpa, .{
                        .kind = .{ .item = item },
                        .block_end = self.blocks,
                    });
                    return;
                };
                self.text_slot = null;
                self.text.clearRetainingCapacity();
                self.entries.items[slot].kind = .{ .item = item };
            },
            .reasoning, .reasoning_before_open => |*proof| {
                if (proof.account.len == 0 or proof.payload.len == 0) return error.Invalid;
                const copy = try proof.dupe(self.gpa);
                errdefer copy.deinit(self.gpa);
                const entry: Entry = .{
                    .kind = .{ .item = .{ .reasoning = copy } },
                    .block_end = self.blocks,
                };
                if (output.* == .reasoning_before_open and self.open_block == .text) {
                    const slot = self.text_slot orelse return error.Invalid;
                    try self.entries.insert(self.gpa, slot, entry);
                    self.text_slot = slot + 1;
                } else {
                    try self.entries.append(self.gpa, entry);
                    if (output.* == .reasoning) self.closeBlock(.reasoning);
                }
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
                try self.entries.append(self.gpa, .{
                    .kind = .{ .call = .{ .call = copy, .output = null, .started = false } },
                    .block_end = self.blocks,
                });
                self.closeBlock(.call);
            },
        }
    }

    fn duplicate(self: *const Staging, id: []const u8) bool {
        for (self.entries.items) |entry| switch (entry.kind) {
            .call => |pending| if (std.mem.eql(u8, pending.call.id, id)) return true,
            .item, .text => {},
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

    fn resolve(self: *Staging) error{OutOfMemory}!Kept {
        try self.flushText();
        const entries = self.entries.items;
        var count = entries.len;
        for (entries, 0..) |entry, index| {
            if (entry.kind == .call and entry.kind.call.output == null) {
                count = index;
                break;
            }
        }
        while (count > 0 and entries[count - 1].kind == .item and
            entries[count - 1].kind.item == .reasoning) count -= 1;
        return .{ .count = count, .blocks = if (count > 0) entries[count - 1].block_end else 0 };
    }

    fn preview(
        self: *const Staging,
        items: *std.ArrayList(Conversation.Item),
        unfinished: *std.ArrayList([]const u8),
    ) error{OutOfMemory}!void {
        const gpa = self.gpa;
        const entries = self.entries.items;
        var count = entries.len;
        while (count > 0 and entries[count - 1].kind == .item and
            entries[count - 1].kind.item == .reasoning) count -= 1;
        for (entries[0..count]) |*entry| {
            try items.ensureUnusedCapacity(gpa, 1);
            items.appendAssumeCapacity(switch (entry.kind) {
                .item => |*item| try item.dupe(gpa),
                .call => |*pending| .{ .tool_call = try pending.call.dupe(gpa) },
                .text => unreachable,
            });
        }
        for (entries[0..count]) |*entry| {
            const pending = switch (entry.kind) {
                .call => |*pending| pending,
                .item, .text => continue,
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

fn emit(self: *Turn, event: *const Session.Event) void {
    self.options.sink.emit(self.io, event);
}

pub fn run(self: *Turn) Session.Outcome {
    var staging: Staging = .init(self.gpa);
    defer staging.deinit();
    var warned = false;
    var continued = false;
    var round: usize = 0;
    while (round < rounds_max) : (round += 1) {
        if (!warned) if (self.context.pressure()) |pressure| {
            self.contextNote(.{ .warning = pressure.remaining });
            warned = true;
        };
        const reason = switch (self.step(&staging)) {
            .reply => |reason| reason,
            .ended => |outcome| return outcome,
        };
        const calls = staging.hasCalls();
        if (calls and round + 1 == rounds_max) {
            self.commit(&staging) catch fatal.outOfMemory();
            return .exhausted;
        }
        if (calls and !continued) if (self.criticalRemaining()) |remaining| {
            self.emit(&.context_paused);
            self.shared.context_ready.wait(self.io) catch {
                self.commit(&staging) catch fatal.outOfMemory();
                return .canceled;
            };
            switch (self.shared.context_decision) {
                .proceed => {
                    continued = true;
                    warned = false;
                },
                .handoff => {
                    self.commit(&staging) catch fatal.outOfMemory();
                    if (!warned) self.contextNote(.{ .warning = remaining });
                    return self.handoff(&staging);
                },
            }
        };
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

fn criticalRemaining(self: *const Turn) ?u64 {
    if (!self.setup.pause_on_pressure) return null;
    const pressure = self.context.pressure() orelse return null;
    return if (pressure.critical) pressure.remaining else null;
}

fn contextNote(self: *Turn, note: Session.ContextNote) void {
    var buffer: [80]u8 = undefined;
    const message = switch (note) {
        .warning => |remaining| self.options.context_warning(remaining, &buffer),
        .handoff => self.options.handoff_request,
    };
    const text = self.gpa.dupe(u8, message) catch fatal.outOfMemory();
    self.appendNote(text, &.{ .context_note = note });
}

fn appendNote(self: *Turn, text: []const u8, event: *const Session.Event) void {
    const revision = revision: {
        self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        self.conversation.append(self.gpa, .{
            .message = .{ .role = .user, .text = text },
        }) catch fatal.outOfMemory();
        break :revision self.shared.advance();
    };
    self.emit(event);
    self.emit(&.{ .checkpoint = revision });
}

fn handoff(self: *Turn, staging: *Staging) Session.Outcome {
    self.contextNote(.handoff);
    const outcome: Session.Outcome = switch (self.reply(staging)) {
        .accepted => |reason| if (staging.hasCalls())
            .{ .failed = .{ .reason = .unsupported_reply } }
        else
            .{ .stopped = reason },
        .canceled => .canceled,
        .failed => |*failure| .{ .failed = failure.dupe(self.gpa) catch fatal.outOfMemory() },
    };
    self.commit(staging) catch fatal.outOfMemory();
    return outcome;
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
    const stop = switch (self.read(staging, setup.provider)) {
        .stopped => |stop| stop,
        .canceled => return .canceled,
        .failed => |failure| return .{ .failed = failure },
    };
    const calls = staging.hasCalls();
    if (calls and stop.reason != .complete) return .{ .failed = .{ .reason = .invalid_reply } };
    const kept = staging.resolve() catch fatal.outOfMemory();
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
            .output => |*output| {
                if (output.* == .tool_call) {
                    if (tool_calls == tool_calls_max) {
                        return .{ .failed = .{ .reason = .too_many_tool_calls } };
                    }
                    tool_calls += 1;
                }
                if (invalid) continue;
                switch (output.*) {
                    .reasoning => if (staging.open_block != .reasoning)
                        self.startReasoning(staging),
                    .reasoning_before_open => {},
                    .tool_call => |*call| if (staging.open_block != .call)
                        self.startCall(staging, call.name),
                    .message => |text| if (staging.text_slot == null and text.len != 0)
                        self.showMessage(staging, text),
                }
                staging.keep(output) catch |err| switch (err) {
                    error.Invalid => invalid = true,
                    error.OutOfMemory => fatal.outOfMemory(),
                };
            },
            .text => |delta| {
                const started = staging.appendText(delta) catch fatal.outOfMemory();
                if (started) self.emit(&.text_started);
                self.emit(&.{ .text = delta });
            },
            .reasoning_started => self.startReasoning(staging),
            .reasoning => |delta| {
                if (staging.open_block != .reasoning) self.startReasoning(staging);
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
    staging.openBlock(.reasoning);
    self.emit(&.reasoning_started);
}

fn startCall(self: *Turn, staging: *Staging, name: []const u8) void {
    staging.openBlock(.call);
    self.emit(&.{ .tool_call_started = name });
}

fn showMessage(self: *Turn, staging: *Staging, text: []const u8) void {
    staging.openBlock(.text);
    self.emit(&.text_started);
    self.emit(&.{ .text = text });
}

fn measure(self: *Turn, tokens: u64, setup: *const Session.Setup) void {
    const account = self.gpa.dupe(u8, setup.account) catch fatal.outOfMemory();
    const model = self.gpa.dupe(u8, setup.model) catch fatal.outOfMemory();
    {
        self.shared.lock(self.io);
        defer self.shared.unlock(self.io);
        if (self.measured.*) |*previous| previous.deinit(self.gpa);
        self.measured.* = .{
            .tokens = tokens,
            .account = account,
            .model = model,
            .effort = setup.effort,
        };
    }
    self.context.tokens = tokens;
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
        self.appendNote(skill.text, &.{ .skill_loaded = .{
            .name = skill.name,
            .source = skill.source,
        } });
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
    const kept = try staging.resolve();
    const dropped = staging.blocks - kept.blocks;
    if (dropped > 0) self.emit(&.{ .tail_discarded = dropped });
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
        .item, .text => {},
    };
    const items = &self.conversation.items;
    try items.ensureUnusedCapacity(self.gpa, count);

    for (entries) |entry| switch (entry.kind) {
        .item => |item| items.appendAssumeCapacity(item),
        .call => |pending| items.appendAssumeCapacity(.{ .tool_call = pending.call }),
        .text => unreachable,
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
        .item, .text => {},
    };
    staging.release(kept_count);
    return self.shared.advance();
}

fn objectJson(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0 or trimmed[0] != '{') return false;
    return std.json.validate(gpa, trimmed);
}

test "staging releases the proof and both messages at every allocation failure" {
    try std.testing.checkAllAllocationFailures(testing.no_resize_allocator, stageProof, .{});
}

fn stageProof(gpa: std.mem.Allocator) !void {
    var staging: Staging = .init(gpa);
    defer staging.deinit();
    try staging.keep(&.{ .message = "first" });
    _ = try staging.appendText("sec");
    try staging.keep(&.{ .reasoning_before_open = .{ .account = "account-a", .payload = "p" } });
    try staging.keep(&.{ .message = "second" });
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
    for (&outputs) |*output| try staging.keep(output);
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
