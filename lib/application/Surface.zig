const std = @import("std");
const accounts = @import("accounts");
const core = @import("core");
const tools = @import("tools");
const Choice = @import("Choice.zig");
const Controller = @import("Controller.zig");
const Live = @import("Live.zig");
const Record = @import("Record.zig");
const reducer = @import("reducer.zig");
const State = @import("State.zig");
const Transcript = @import("Transcript.zig");
const Turns = @import("Turns.zig");
const Surface = @This();
gpa: std.mem.Allocator,
io: std.Io,
sink: Controller.Sink,
tool_registry: *const tools.Registry,
transcript: Transcript,
turn: ?Turn = null,
statistics: Statistics = .{},
statistics_published: Statistics = .{},
choice: Choice,
thinking_active: ?usize = null,
muted: bool = false,
answer: std.ArrayList(u8) = .empty,
live_calls: std.ArrayList(Live.Call) = .empty,
live_hash: u64,

pub const Time = struct { awake_ms: i64, boot_ms: i64 };
pub const Statistics = struct {
    context_tokens: ?u64 = 0,
    cache: ?Reading(core.Provider.Usage) = null,
    quota: ?Reading(core.Provider.Quota) = null,
    credits: ?Reading(core.Provider.Credits) = null,

    pub fn Reading(comptime Value: type) type {
        return struct { value: Value, seen_ms: i64 };
    }

    fn apply(self: *Statistics, event: *const core.Session.Event, options: *const struct {
        turn_active: bool,
        boot_ms: i64,
    }) void {
        const seen_ms = options.boot_ms;
        switch (event.*) {
            .context => |tokens| self.context_tokens = tokens,
            .usage => |usage| {
                if (options.turn_active) self.cache = .{ .value = usage, .seen_ms = seen_ms };
            },
            .quota => |quota| self.quota = .{ .value = quota, .seen_ms = seen_ms },
            .credits => |credits| self.credits = .{ .value = credits, .seen_ms = seen_ms },
            .setup_dropped,
            .text_started,
            .text,
            .reasoning_started,
            .reasoning,
            .tool_call_started,
            .tool_call_arguments,
            .tool_started,
            .tool_progress,
            .tool_result,
            .committed,
            .checkpoint,
            .context_paused,
            .context_note,
            .tail_discarded,
            .model_served,
            .attempt_failed,
            .skill_loaded,
            .message_joined,
            .retry_started,
            .turn_ended,
            => {},
        }
    }
};

pub const Turn = struct {
    committed: usize,
    canceled: bool = false,
    blocks: std.ArrayList(Block) = .empty,
    thinking_discarded: std.ArrayList(Transcript.Entry) = .empty,
    served_buffer: [accounts.Model.name_bytes_max]u8 = undefined,
    served_length: usize = 0,

    pub fn clearDiscardedThinking(self: *Turn, gpa: std.mem.Allocator) void {
        for (self.thinking_discarded.items) |*entry| entry.deinit(gpa);
        self.thinking_discarded.clearRetainingCapacity();
    }

    pub fn deinit(self: *Turn, gpa: std.mem.Allocator) void {
        self.clearDiscardedThinking(gpa);
        self.thinking_discarded.deinit(gpa);
        self.releaseBlocks(gpa, 0);
        self.blocks.deinit(gpa);
    }

    pub fn releaseBlocks(self: *Turn, gpa: std.mem.Allocator, kept: usize) void {
        for (self.blocks.items[kept..]) |*block| block.deinit(gpa);
        self.blocks.shrinkRetainingCapacity(kept);
    }

    pub fn lastBlock(self: *Turn, kind: Block.Kind) ?*Block {
        const block = self.blocks.lastPtr() orelse return null;
        return if (block.kind == kind) block else null;
    }

    pub fn firstCall(self: *Turn, phases: []const std.meta.Tag(Call.Phase)) ?*Block {
        for (self.blocks.items) |*block| {
            const call = if (block.call) |*call| call else continue;
            for (phases) |phase| {
                if (call.phase == phase) return block;
            }
        }
        return null;
    }

    pub fn callById(self: *Turn, id: []const u8) ?*Block {
        for (self.blocks.items) |*block| {
            const call = if (block.call) |*call| call else continue;
            const call_id = call.id orelse continue;
            if (call.phase == .running and std.mem.eql(u8, call_id, id)) return block;
        }
        return null;
    }
};
pub const Block = struct {
    kind: Kind,
    transcript_index: ?usize,
    call: ?Call,

    const Kind = enum { text, reasoning, call };

    fn deinit(self: *Block, gpa: std.mem.Allocator) void {
        if (self.call) |*call| call.deinit(gpa);
    }
};

pub const Call = struct {
    name: []const u8,
    id: ?[]const u8 = null,
    record_id: u64,
    phase: Phase,
    bytes: usize = 0,
    opened_ms: i64,
    description: tools.Registry.Description = .{ .subject = null },
    purpose: ?tools.Registry.Purpose = null,
    progress: ?core.Tool.Progress = null,

    pub const Phase = union(enum) {
        streaming,
        queued,
        running: Running,
        awaiting_peers: Live.Call.Finished,
        done,
    };
    const Running = struct { started_ms: i64 };

    pub fn init(gpa: std.mem.Allocator, options: *const struct {
        name: []const u8,
        record_id: u64,
        opened_ms: i64,
    }) !Call {
        return .{
            .name = try gpa.dupe(u8, options.name),
            .record_id = options.record_id,
            .phase = .streaming,
            .opened_ms = options.opened_ms,
        };
    }

    fn deinit(self: *Call, gpa: std.mem.Allocator) void {
        gpa.free(self.name);
        if (self.id) |id| gpa.free(id);
        self.description.deinit(gpa);
        if (self.purpose) |*purpose| purpose.deinit(gpa);
        if (self.progress) |*progress| progress.deinit(gpa);
    }

    pub fn keepProgress(
        self: *Call,
        gpa: std.mem.Allocator,
        progress: *const core.Tool.Progress,
    ) error{OutOfMemory}!void {
        const kept = try progress.dupe(gpa);
        if (self.progress) |*previous| previous.deinit(gpa);
        self.progress = kept;
    }

    fn livePurpose(self: *const Call) ?tools.Registry.Purpose {
        if (self.purpose) |purpose| return purpose;
        const progress = if (self.progress) |*progress| progress else return null;
        return switch (progress.*) {
            .bash => null,
            .subagent => .{ .task = self.name },
        };
    }

    pub fn isTask(self: *const Call) bool {
        const purpose = self.livePurpose() orelse return false;
        return purpose == .task;
    }

    pub fn agent(self: *const Call) ?core.Tool.Agent {
        const progress = if (self.progress) |*progress| progress else return null;
        return switch (progress.*) {
            .subagent => |*subagent| subagent.agent,
            .bash => null,
        };
    }
};
pub fn init(
    gpa: std.mem.Allocator,
    io: std.Io,
    sink: Controller.Sink,
    tool_registry: *const tools.Registry,
    choice: Choice,
) Surface {
    return .{
        .gpa = gpa,
        .io = io,
        .sink = sink,
        .tool_registry = tool_registry,
        .choice = choice,
        .transcript = .init(gpa),
        .live_hash = hashLive(&.{}),
    };
}
pub fn deinit(self: *Surface) void {
    if (self.turn) |*turn| turn.deinit(self.gpa);
    self.transcript.deinit();
    self.answer.deinit(self.gpa);
    self.live_calls.deinit(self.gpa);
}
fn emit(self: *Surface, event: *const Controller.Event) void {
    if (!self.muted) self.sink.emit(self.io, event);
}
pub fn flush(self: *Surface, sink: Controller.Sink, maybe_state: ?*const State) void {
    if (self.muted) {
        self.transcript.sync();
        self.live_hash = hashLive(&self.live());
        self.statistics_published = self.statistics;
        return;
    }
    self.transcript.flush(sink, self.io);
    if (!std.meta.eql(self.statistics, self.statistics_published)) {
        self.statistics_published = self.statistics;
        sink.emit(self.io, &.{ .statistics = self.statistics });
    }
    if (maybe_state) |value| sink.emit(self.io, &.{ .state = value.* });
    const live_now = self.live();
    const hash = hashLive(&live_now);
    if (hash != self.live_hash) {
        self.live_hash = hash;
        sink.emit(self.io, &.{ .live = live_now });
    }
}
pub fn live(self: *Surface) Live {
    self.live_calls.clearRetainingCapacity();
    const turn = self.activeTurn() orelse return .{};
    for (turn.blocks.items) |*block| {
        const call = if (block.call) |*call| call else continue;
        const phase: Live.Call.Phase = switch (call.phase) {
            .streaming, .queued => .pending,
            .awaiting_peers => |finished| .{ .finished = finished },
            .running => |running| .{ .running = .{
                .started_ms = running.started_ms,
                .progress = call.progress,
            } },
            .done => continue,
        };
        self.live_calls.appendAssumeCapacity(.{
            .name = call.name,
            .argument_bytes = call.bytes,
            .purpose = call.livePurpose(),
            .opened_ms = call.opened_ms,
            .phase = phase,
        });
    }
    return .{ .calls = self.live_calls.items, .thinking = self.thinking_active != null };
}
pub fn reserveLive(self: *Surface, count: usize) error{OutOfMemory}!void {
    try self.live_calls.ensureTotalCapacity(self.gpa, count);
}
fn hashLive(state: *const Live) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    std.hash.autoHash(&hasher, state.thinking);
    for (state.calls) |*call| {
        std.hash.autoHash(&hasher, .{ call.argument_bytes, call.opened_ms, call.name.len });
        hasher.update(call.name);
        std.hash.autoHash(&hasher, std.meta.activeTag(call.phase));
        if (call.purpose) |purpose| {
            std.hash.autoHash(&hasher, std.meta.activeTag(purpose));
            switch (purpose) {
                inline else => |text| {
                    std.hash.autoHash(&hasher, text.len);
                    hasher.update(text);
                },
            }
        }
        switch (call.phase) {
            .pending => {},
            .finished => |*finished| {
                std.hash.autoHash(&hasher, .{
                    finished.started_ms,
                    finished.ended_ms,
                    finished.status,
                });
                if (finished.agent) |*agent| hashAgent(&hasher, agent);
            },
            .running => |running| {
                std.hash.autoHash(&hasher, running.started_ms);
                if (running.progress) |*progress| hashProgress(&hasher, progress);
            },
        }
    }
    return hasher.final();
}
fn hashProgress(hasher: *std.hash.Wyhash, progress: *const core.Tool.Progress) void {
    std.hash.autoHash(hasher, std.meta.activeTag(progress.*));
    switch (progress.*) {
        .bash => |bash| std.hash.autoHash(hasher, bash),
        .subagent => |*subagent| {
            std.hash.autoHash(hasher, .{ subagent.phase_started_ms, subagent.reports });
            hashAgent(hasher, &subagent.agent);
            subagent.phase.hash(hasher);
        },
    }
}
fn hashAgent(hasher: *std.hash.Wyhash, agent: *const core.Tool.Agent) void {
    std.hash.autoHash(hasher, .{ agent.model.len, agent.effort, agent.context != null });
    hasher.update(agent.model);
    if (agent.context) |context| {
        std.hash.autoHash(hasher, .{ context.tokens != null, context.window != null, context });
    }
}
pub fn beginTurn(self: *Surface) void {
    std.debug.assert(self.turn == null);
    self.transcript.endMessage();
    self.answer.clearRetainingCapacity();
    self.turn = .{ .committed = self.transcript.entries().len };
}

pub fn applyAccounting(self: *Surface, event: *const core.Session.Event, time: Time) void {
    self.statistics.apply(event, &.{
        .turn_active = self.turn != null,
        .boot_ms = time.boot_ms,
    });
}

pub fn chosenModel(self: *const Surface) ?*const accounts.Model {
    return if (self.choice.model) |*found| found else null;
}

pub fn describeCall(self: *Surface, call: *Call, tool_call: *const core.Tool.Call) !void {
    const description = try tools.Registry.describe(self.gpa, tool_call);
    const purpose = self.tool_registry.purpose(self.gpa, tool_call) catch |err| {
        description.deinit(self.gpa);
        return err;
    };
    call.description.deinit(self.gpa);
    call.description = description;
    if (call.purpose) |*previous| previous.deinit(self.gpa);
    call.purpose = purpose;
    if (!std.mem.eql(u8, call.name, tool_call.name)) {
        const name = try self.gpa.dupe(u8, tool_call.name);
        self.gpa.free(call.name);
        call.name = name;
    }
}
pub fn appendUnknownResult(
    self: *Surface,
    result: *const core.Session.Event.ToolResult,
    now_ms: i64,
) !void {
    const description = try tools.Registry.describe(self.gpa, &result.call);
    defer description.deinit(self.gpa);
    try self.transcript.append(&.{ .tool_result = .{
        .name = result.call.name,
        .arguments = result.call.argumentsJson(),
        .description = description,
        .output = result.output,
        .started_ms = now_ms,
    } }, .{});
}

pub fn appendCallResult(
    self: *Surface,
    call: *const Call,
    result: *const core.Session.Event.ToolResult,
    options: *const struct { now_ms: i64, canceled: bool },
) !usize {
    const index = self.transcript.entries().len;
    try self.transcript.append(&.{ .tool_result = .{
        .name = call.name,
        .arguments = result.call.argumentsJson(),
        .description = call.description,
        .output = result.output,
        .elapsed_ms = switch (call.phase) {
            .running => |running| if (options.canceled)
                options.now_ms - running.started_ms
            else
                null,
            .streaming, .queued, .awaiting_peers, .done => null,
        },
        .started_ms = call.opened_ms,
        .agent = call.agent(),
    } }, .{ .id = call.record_id });
    return index;
}

pub fn endTurn(self: *Surface, outcome: *const core.Session.Outcome) void {
    if (self.turn) |*turn| turn.deinit(self.gpa);
    self.transcript.retained = 0;
    self.turn = null;
    self.transcript.endMessage();
    self.thinking_active = null;
    self.emit(&.{ .turn_ended = .{ .outcome = outcome.*, .answer = self.answer.items } });
}

pub fn activeTurn(self: *Surface) ?*Turn {
    return if (self.turn) |*turn| turn else null;
}

pub fn clearConversation(self: *Surface) void {
    self.transcript.clear();
    self.statistics = .{ .quota = self.statistics.quota, .credits = self.statistics.credits };
    self.emit(&.clear_conversation);
}
pub fn showChoice(self: *Surface, choice: *const Choice) void {
    const statistics = &self.statistics;
    if (!self.choice.eql(choice)) statistics.cache = null;
    if (self.choice.account != choice.account) {
        statistics.quota = null;
        statistics.credits = null;
    }
    self.choice = choice.*;
}
pub fn appendEvent(self: *Surface, event: *const Record.Event) !void {
    try self.transcript.append(&.{ .event = event.* }, .{ .survives_discard = true });
    self.transcript.closeWork(&.{
        .time_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds(),
        .status = .complete,
    });
}
pub fn appendAuthorization(self: *Surface, authorization: *const Record.Authorization) !void {
    try self.transcript.append(
        &.{ .authorization = authorization.* },
        .{ .survives_discard = true },
    );
    self.transcript.closeWork(&.{
        .time_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds(),
        .status = .complete,
    });
}
pub fn appendUser(self: *Surface, text: []const u8) !void {
    try self.transcript.append(&.{ .user = text }, .{});
}
pub fn appendSkillNote(self: *Surface, skill: *const core.Session.Event.SkillLoaded) !void {
    try self.transcript.append(&.{ .user_note = .{ .skill = skill.* } }, .{});
}
pub fn replaceEvent(self: *Surface, index: usize, event: *const Record.Event) !void {
    try self.transcript.replaceEvent(index, event);
}
pub fn rewind(self: *Surface, dropped: []const Turns.Turn) void {
    for (0..dropped.len) |offset| self.transcript.remove(dropped[dropped.len - 1 - offset].range);
}
pub fn apply(self: *Surface, event: *const core.Session.Event, time: Time) !?core.Session.Outcome {
    return reducer.apply(self, event, time);
}
