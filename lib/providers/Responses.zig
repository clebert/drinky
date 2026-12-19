const std = @import("std");

const core = @import("core");

const Credential = @import("Credential.zig");
const Dialect = @import("Dialect.zig");
const json = @import("json.zig");
const testing = @import("testing.zig");
const Transport = @import("Transport.zig");

const Responses = @This();
const tool_namespace = "drinky";

gpa: std.mem.Allocator,
options: Options,
reply: Dialect.Reply,
request_id: ?[]const u8 = null,
incomplete_message: bool,
open_message: ?OpenOutput = null,
open_call: ?OpenOutput = null,
argument_hint: ?struct { id: []const u8, index: ?u64 } = null,
open_reasoning: ?OpenReasoning = null,
last_output: ?core.Provider.Order = null,
appearance: usize = 0,
completed_item_ids: std.StringHashMapUnmanaged(?usize),

pub const Options = struct {
    account: []const u8,
    endpoint: []const u8,
    codex: bool = false,
    switches: Switches = .{},
    efforts: Efforts = effort_names,
};

pub const Switches = struct {
    chatgpt: bool = false,
    plain_reasoning: bool = false,
    require_parameters: bool = false,
    system_message: bool = false,
    empty_message: bool = false,
};

pub const Efforts = std.EnumArray(core.Provider.Effort, []const u8);

pub const effort_names: Efforts = names: {
    var names: Efforts = undefined;
    for (std.enums.values(core.Provider.Effort)) |level| names.set(level, @tagName(level));
    break :names names;
};

const IdentifyOptions = struct {
    token: []const u8,
    codex_account_id: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
};

const Stored = struct {
    id: []const u8,
    text: []const u8 = "",
    encrypted_content: []const u8 = "",
    raw_text: []const u8 = "",

    fn replayable(self: *const Stored, switches: *const Switches) bool {
        if (self.id.len == 0) return false;
        if (self.encrypted_content.len != 0) return true;
        return switches.plain_reasoning and (self.text.len != 0 or self.raw_text.len != 0);
    }
};

const Part = struct {
    kind: Kind,
    index: u64,
    started: bool = false,

    const Kind = enum { summary, text };
};

const Identity = struct {
    id: ?[]const u8 = null,
    order: core.Provider.Order,

    const Match = enum { same, different, unknown };

    fn match(self: *const Identity, maybe_id: ?[]const u8, index: ?u64) Match {
        var result: Match = .unknown;
        if (self.id) |expected| if (maybe_id) |id| {
            if (!std.mem.eql(u8, expected, id)) return .different;
            result = .same;
        };
        if (self.order.index != null and index != null) {
            if (self.order.index != index) return .different;
            result = .same;
        }
        return result;
    }

    fn learn(
        self: *Identity,
        gpa: std.mem.Allocator,
        maybe_id: ?[]const u8,
        index: ?u64,
    ) error{OutOfMemory}!void {
        if (self.id == null) {
            if (maybe_id) |id| self.id = try gpa.dupe(u8, id);
        }
        if (self.order.index == null) self.order.index = index;
    }

    fn deinit(self: *const Identity, gpa: std.mem.Allocator) void {
        if (self.id) |id| gpa.free(id);
    }
};

const OpenOutput = struct {
    identity: Identity,
    streaming: bool = false,
};

const OpenReasoning = struct {
    identity: Identity,
    part: ?Part = null,
    streaming: bool = false,
};

const ReasoningEnd = struct {
    order: core.Provider.Order,
    stream: enum { none, matching, unrelated } = .none,
};

const ItemStatus = enum { completed, incomplete };

const Role = enum { developer, user, assistant };

const vtable: Dialect.VTable = .{
    .prepare = prepare,
    .failure = failure,
    .keepDetailsOnRejection = keepDetailsOnRejection,
    .readHead = readHead,
    .reset = reset,
    .decode = decode,
};

const Slot = struct {
    used: ?f64 = null,
    minutes: ?u32 = null,
    reset_seconds: ?u64 = null,

    fn window(self: *const Slot) ?core.Provider.Quota.Window {
        if (self.minutes == 0) return null;
        return .{
            .used_percent = self.used orelse return null,
            .window_minutes = self.minutes,
            .reset_seconds = self.reset_seconds,
        };
    }
};

pub fn init(gpa: std.mem.Allocator, options: Options) Responses {
    return .{
        .gpa = gpa,
        .options = options,
        .reply = .{},
        .incomplete_message = false,
        .completed_item_ids = .empty,
    };
}

pub fn deinit(self: *Responses) void {
    if (self.request_id) |id| self.gpa.free(id);
    self.clearReasoning();
    self.clearItemIds();
    self.completed_item_ids.deinit(self.gpa);
    self.clearOutput(&self.open_message);
    self.clearOutput(&self.open_call);
    self.clearArgumentHint();
    self.reply.deinit(self.gpa);
}

pub fn dialect(self: *Responses) Dialect {
    return .{ .ptr = self, .vtable = &vtable };
}

fn prepare(
    ptr: *anyopaque,
    arena: std.mem.Allocator,
    request: *const core.Provider.Request,
    token: *const Credential.Token,
) error{OutOfMemory}!Transport.Request {
    const self: *Responses = @ptrCast(@alignCast(ptr));
    var prepared: Transport.Request = .{
        .url = self.options.endpoint,
        .headers = &.{.{ .name = "accept", .value = "text/event-stream" }},
        .body = try self.body(arena, request),
    };
    const session_id = request.cache_key;
    try identify(arena, &prepared, &.{
        .token = token.value,
        .codex_account_id = if (self.options.codex) codexAccountId(token) else null,
        .session_id = if (Transport.validHeaderValue(session_id)) session_id else null,
    });
    return prepared;
}

pub fn codexAccountId(token: *const Credential.Token) ?[]const u8 {
    const id = token.account_id orelse return null;
    return if (id.len == 0) null else id;
}

pub fn identify(
    arena: std.mem.Allocator,
    request: *Transport.Request,
    options: *const IdentifyOptions,
) error{OutOfMemory}!void {
    request.authorization = try arena.print("Bearer {s}", .{options.token});
    request.user_agent = Transport.client_name;
    const account_id = options.codex_account_id orelse return;
    request.headers = try std.mem.concat(arena, std.http.Header, &.{ request.headers, &.{
        .{ .name = "chatgpt-account-id", .value = account_id },
        .{ .name = "originator", .value = Transport.client_name },
    } });
    const session_id = options.session_id orelse return;
    request.headers = try std.mem.concat(arena, std.http.Header, &.{ request.headers, &.{
        .{ .name = "session-id", .value = session_id },
    } });
}

pub fn body(
    self: *const Responses,
    arena: std.mem.Allocator,
    request: *const core.Provider.Request,
) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    self.writeBody(arena, &out.writer, request) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeBody(
    self: *const Responses,
    arena: std.mem.Allocator,
    writer: *std.Io.Writer,
    request: *const core.Provider.Request,
) !void {
    var stringify: std.json.Stringify = .{
        .writer = writer,
        .options = .{ .emit_null_optional_fields = false },
    };
    try stringify.beginObject();
    const system_message = self.options.switches.system_message;
    try stringify.objectField("model");
    try stringify.write(request.model);
    if (!system_message) {
        try stringify.objectField("instructions");
        try stringify.write(request.system);
    }
    if (request.cache_key.len > 0) {
        try stringify.objectField("prompt_cache_key");
        try stringify.write(request.cache_key);
    }
    if (request.effort) |effort| {
        try stringify.objectField("reasoning");
        try stringify.write(.{ .effort = self.options.efforts.get(effort), .summary = "auto" });
    }
    if (request.tools.len > 0) {
        try stringify.objectField("tools");
        try stringify.beginArray();
        if (self.options.switches.chatgpt) {
            try stringify.beginObject();
            try stringify.objectField("type");
            try stringify.write("namespace");
            try stringify.objectField("name");
            try stringify.write(tool_namespace);
            try stringify.objectField("description");
            try stringify.write("Drinky tools for work in the local project.");
            try stringify.objectField("tools");
            try stringify.beginArray();
        }
        for (request.tools) |*tool| try writeTool(&stringify, tool);
        if (self.options.switches.chatgpt) {
            try stringify.endArray();
            try stringify.endObject();
        }
        try stringify.endArray();
        try stringify.objectField("tool_choice");
        try stringify.write("auto");
        if (!self.options.switches.require_parameters) {
            try stringify.objectField("parallel_tool_calls");
            try stringify.write(true);
        }
    }
    try stringify.objectField("store");
    try stringify.write(false);
    if (!self.options.switches.plain_reasoning) {
        try stringify.objectField("include");
        try stringify.beginArray();
        try stringify.write("reasoning.encrypted_content");
        try stringify.endArray();
    }
    try stringify.objectField("input");
    try stringify.beginArray();
    if (system_message) try writeMessage(&stringify, .developer, request.system);
    for (request.items) |*item| try self.writeItem(arena, &stringify, item);
    try stringify.endArray();
    try stringify.objectField("stream");
    try stringify.write(true);
    if (self.options.switches.require_parameters) {
        try stringify.objectField("provider");
        try stringify.write(.{ .require_parameters = true });
    }
    try stringify.endObject();
}

fn writeItem(
    self: *const Responses,
    arena: std.mem.Allocator,
    stringify: *std.json.Stringify,
    item: *const core.Conversation.Item,
) !void {
    switch (item.*) {
        .message => |*message| try writeMessage(stringify, switch (message.role) {
            .user => .user,
            .assistant => .assistant,
        }, message.text),
        .reasoning => |*proof| {
            const account = self.options.account;
            const stored = (try Dialect.decodeProof(Stored, arena, account, proof)) orelse return;
            if (stored.replayable(&self.options.switches)) try writeReasoning(stringify, &stored);
        },
        .tool_call => |*call| try self.writeToolCall(stringify, call),
        .tool_result => |*result| try writeToolResult(arena, stringify, result),
    }
}

fn writeMessage(stringify: *std.json.Stringify, role: Role, text: []const u8) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("message");
    try stringify.objectField("role");
    try stringify.write(@tagName(role));
    try stringify.objectField("content");
    try stringify.beginArray();
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write(switch (role) {
        .developer, .user => "input_text",
        .assistant => "output_text",
    });
    try stringify.objectField("text");
    try stringify.write(text);
    try stringify.endObject();
    try stringify.endArray();
    try stringify.endObject();
}

fn writeReasoning(stringify: *std.json.Stringify, stored: *const Stored) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("reasoning");
    try stringify.objectField("id");
    try stringify.write(stored.id);
    try stringify.objectField("summary");
    try stringify.beginArray();
    if (stored.text.len > 0) {
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("summary_text");
        try stringify.objectField("text");
        try stringify.write(stored.text);
        try stringify.endObject();
    }
    try stringify.endArray();
    if (stored.encrypted_content.len != 0) {
        try stringify.objectField("encrypted_content");
        try stringify.write(stored.encrypted_content);
    } else if (stored.raw_text.len != 0) {
        try stringify.objectField("content");
        try stringify.beginArray();
        try stringify.beginObject();
        try stringify.objectField("type");
        try stringify.write("reasoning_text");
        try stringify.objectField("text");
        try stringify.write(stored.raw_text);
        try stringify.endObject();
        try stringify.endArray();
    }
    try stringify.endObject();
}

fn writeToolCall(
    self: *const Responses,
    stringify: *std.json.Stringify,
    call: *const core.Tool.Call,
) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("function_call");
    if (self.options.switches.chatgpt) {
        try stringify.objectField("namespace");
        try stringify.write(tool_namespace);
    }
    try stringify.objectField("call_id");
    try stringify.write(call.id);
    try stringify.objectField("name");
    try stringify.write(call.name);
    try stringify.objectField("arguments");
    try stringify.write(call.argumentsJson());
    try stringify.endObject();
}

fn writeToolResult(
    arena: std.mem.Allocator,
    stringify: *std.json.Stringify,
    result: *const core.Tool.Result,
) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("function_call_output");
    try stringify.objectField("call_id");
    try stringify.write(result.call_id);
    try stringify.objectField("output");
    if (result.output.hasFailure()) {
        try stringify.write(try arena.print("Error: {s}", .{result.output.content}));
    } else {
        try stringify.write(result.output.content);
    }
    try stringify.endObject();
}

fn writeTool(stringify: *std.json.Stringify, tool: *const core.Tool) !void {
    try stringify.beginObject();
    try stringify.objectField("type");
    try stringify.write("function");
    try stringify.objectField("name");
    try stringify.write(tool.name);
    try stringify.objectField("description");
    try stringify.write(tool.description);
    try stringify.objectField("strict");
    try stringify.write(false);
    try stringify.objectField("parameters");
    try json.writeParametersSchema(stringify, tool.parameters);
    try stringify.endObject();
}

fn failure(
    ptr: *anyopaque,
    arena: std.mem.Allocator,
    failed: *const Dialect.Failed,
) error{OutOfMemory}!core.Provider.Failure {
    const self: *Responses = @ptrCast(@alignCast(ptr));
    var parsed: Dialect.Failed.Parsed = .{};
    if (try json.parseObject(arena, failed.body)) |object| {
        const detail = if (self.options.switches.chatgpt)
            errorDetail(object)
        else
            json.object(object.getPtr("error")) orelse object;
        parsed = .{
            .reason = self.errorReason(detail),
            .retry_after_ms = resetHint(detail),
            .detail = try self.errorDescription(arena, object, failed.body),
        };
    } else if (self.request_id) |id| {
        parsed.detail = try diagnostics(arena, failed.body, &.{.{ "request ID", id }});
    }
    return failed.failure(arena, &parsed);
}

fn keepDetailsOnRejection(ptr: *anyopaque) bool {
    const self: *const Responses = @ptrCast(@alignCast(ptr));
    return self.options.switches.chatgpt;
}

fn readHead(
    ptr: *anyopaque,
    reply: *const Transport.Reply,
    now_seconds: i64,
) error{OutOfMemory}!?core.Provider.Quota {
    _ = now_seconds;
    const self: *Responses = @ptrCast(@alignCast(ptr));
    if (self.options.switches.chatgpt) {
        const header = reply.header("x-request-id") orelse reply.header("x-oai-request-id");
        const next = if (header) |id| try self.gpa.dupe(u8, id) else null;
        if (self.request_id) |id| self.gpa.free(id);
        self.request_id = next;
    }
    return parseQuota(reply.headers);
}

fn reset(ptr: *anyopaque) void {
    const self: *Responses = @ptrCast(@alignCast(ptr));
    self.reply.reset();
    self.incomplete_message = false;
    self.clearOutput(&self.open_message);
    self.clearOutput(&self.open_call);
    self.clearArgumentHint();
    self.last_output = null;
    self.appearance = 0;
    self.clearReasoning();
    self.clearItemIds();
}

fn nextOrder(self: *Responses, index: ?u64) core.Provider.Order {
    self.appearance += 1;
    return .{ .appearance = self.appearance, .index = index };
}

fn trackReasoning(self: *Responses, id: ?[]const u8, index: ?u64) error{OutOfMemory}!void {
    if (self.open_reasoning) |*open| {
        if (open.identity.match(id, index) == .different) self.clearReasoning();
    }
    if (self.open_reasoning == null) self.open_reasoning = .{
        .identity = .{ .order = self.nextOrder(index) },
    };
    try self.open_reasoning.?.identity.learn(self.gpa, id, index);
}

fn trackOutput(
    self: *Responses,
    slot: *?OpenOutput,
    id: ?[]const u8,
    index: ?u64,
) error{OutOfMemory}!*OpenOutput {
    if (slot.*) |*open| {
        if (open.identity.match(id, index) == .different) self.clearOutput(slot);
    }
    if (slot.* == null) slot.* = .{ .identity = .{ .order = self.nextOrder(index) } };
    const output = &slot.*.?;
    try output.identity.learn(self.gpa, id, index);
    return output;
}

fn clearReasoning(self: *Responses) void {
    if (self.open_reasoning) |*open| open.identity.deinit(self.gpa);
    self.open_reasoning = null;
}

fn clearOutput(self: *Responses, slot: *?OpenOutput) void {
    if (slot.*) |*open| open.identity.deinit(self.gpa);
    slot.* = null;
}

fn clearArgumentHint(self: *Responses) void {
    if (self.argument_hint) |hint| self.gpa.free(hint.id);
    self.argument_hint = null;
}

fn finishOutput(
    self: *Responses,
    slot: *?OpenOutput,
    id: []const u8,
    index: ?u64,
) core.Provider.Order {
    defer self.clearOutput(slot);
    const output = if (slot.*) |*open| open else return self.nextOrder(index);
    if (output.identity.match(id, index) == .different) return self.nextOrder(index);
    if (index != null) output.identity.order.index = index;
    return output.identity.order;
}

fn finishReasoning(self: *Responses, id: []const u8, index: ?u64) ReasoningEnd {
    const open = if (self.open_reasoning) |*open| open else return .{
        .order = self.nextOrder(index),
    };
    const match = open.identity.match(id, index);
    if (match == .different) return .{
        .order = self.nextOrder(index),
        .stream = if (open.streaming) .unrelated else .none,
    };
    defer self.clearReasoning();
    if (index != null) open.identity.order.index = index;
    return .{
        .order = if (match == .same) open.identity.order else self.nextOrder(index),
        .stream = if (open.streaming) .matching else .none,
    };
}

fn lateProof(self: *const Responses, order: *const core.Provider.Order) bool {
    if (self.last_output) |*last| if (order.precedes(last)) return true;
    for ([_]*const ?OpenOutput{ &self.open_message, &self.open_call }) |slot| {
        const output = if (slot.*) |*open| open else continue;
        if (output.streaming and order.precedes(&output.identity.order)) return true;
    }
    return false;
}

fn clearItemIds(self: *Responses) void {
    var ids = self.completed_item_ids.keyIterator();
    while (ids.next()) |id| self.gpa.free(id.*);
    self.completed_item_ids.clearRetainingCapacity();
}

fn decode(
    ptr: *anyopaque,
    arena: std.mem.Allocator,
    payload: []const u8,
    events: *Dialect.Events,
) error{OutOfMemory}!Dialect.Decoded {
    const self: *Responses = @ptrCast(@alignCast(ptr));
    if (std.mem.eql(u8, payload, "[DONE]")) return .done;
    const object = (try json.parseObject(arena, payload)) orelse return .ignored;
    const kind = json.string(object.getPtr("type")) orelse return .ignored;

    if (std.mem.eql(u8, kind, "error") or std.mem.eql(u8, kind, "response.failed")) {
        try events.append(arena, .{ .failed = try self.streamedFailure(arena, object) });
        return .progress;
    }
    if (std.mem.eql(u8, kind, "response.refusal.delta") or
        std.mem.eql(u8, kind, "response.refusal.done"))
    {
        self.reply.reject(.unsupported);
        return .progress;
    }
    if (std.mem.eql(u8, kind, "response.created")) {
        if (json.object(object.getPtr("response"))) |response|
            try self.captureServedModel(response);
        return .progress;
    }
    if (std.mem.eql(u8, kind, "response.output_item.done")) {
        try self.outputItem(arena, object, events);
        return .progress;
    }
    const item_id = json.string(object.getPtr("item_id"));
    const index = outputIndex(object);
    const content_added = std.mem.eql(u8, kind, "response.content_part.added");
    if (content_added or std.mem.eql(u8, kind, "response.content_part.done")) {
        const part = json.object(object.getPtr("part")) orelse return .progress;
        const part_kind = json.string(part.getPtr("type")) orelse return .progress;
        if (std.mem.eql(u8, part_kind, "output_text"))
            return self.messageText(arena, &.{ .id = item_id, .index = index }, events);
        if (std.mem.eql(u8, part_kind, "reasoning_text")) {
            if (content_added) return self.reasoningPart(arena, object, events, .text, "");
            try self.trackReasoning(item_id, index);
        }
        return .progress;
    }
    if (std.mem.eql(u8, kind, "response.output_text.delta") or
        std.mem.eql(u8, kind, "response.output_text.done"))
    {
        return self.messageText(arena, &.{
            .id = item_id,
            .index = index,
            .delta = json.string(object.getPtr("delta")),
        }, events);
    }
    if (std.mem.eql(u8, kind, "response.reasoning_summary_text.delta")) {
        const delta = json.string(object.getPtr("delta")) orelse return .progress;
        return self.reasoningPart(arena, object, events, .summary, delta);
    }
    if (std.mem.eql(u8, kind, "response.reasoning_text.delta")) {
        const delta = json.string(object.getPtr("delta")) orelse return .progress;
        return self.reasoningPart(arena, object, events, .text, delta);
    }
    if (std.mem.eql(u8, kind, "response.reasoning_summary_part.added"))
        return self.reasoningPart(arena, object, events, .summary, summaryPartText(object));
    if (std.mem.eql(u8, kind, "response.output_item.added"))
        return self.addedItem(arena, object, events);
    if (std.mem.eql(u8, kind, "response.function_call_arguments.delta"))
        return self.callArguments(arena, object, events, .delta);
    if (std.mem.eql(u8, kind, "response.function_call_arguments.done"))
        return self.callArguments(arena, object, events, .done);
    if (std.mem.eql(u8, kind, "response.reasoning_summary_text.done") or
        std.mem.eql(u8, kind, "response.reasoning_summary_part.done") or
        std.mem.eql(u8, kind, "response.reasoning_text.done"))
    {
        try self.trackReasoning(item_id, index);
        return .progress;
    }

    const maybe_stop_reason: ?core.Provider.Stop.Reason =
        if (std.mem.eql(u8, kind, "response.completed"))
            .complete
        else if (std.mem.eql(u8, kind, "response.incomplete"))
            .truncated
        else
            null;
    if (maybe_stop_reason) |stop_reason| {
        try self.terminal(arena, object, stop_reason, events);
        return .progress;
    }
    return if (std.mem.startsWith(u8, kind, "response.")) .progress else .ignored;
}

fn terminal(
    self: *Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    reason: core.Provider.Stop.Reason,
    events: *Dialect.Events,
) error{OutOfMemory}!void {
    if (reason == .complete and self.incomplete_message) self.reply.reject(.invalid);
    if (json.object(object.getPtr("response"))) |response| {
        try self.reconcileTerminalOutput(arena, response, events);
        try self.captureServedModel(response);
    } else {
        self.reply.reject(.invalid);
    }
    if (completedUsage(object)) |usage| {
        mergeUsage(&self.reply.usage, usage);
        try events.append(arena, .{ .usage = self.reply.usage });
    }
    try self.reply.end(arena, events, reason);
}

fn captureServedModel(self: *Responses, response: *const std.json.ObjectMap) !void {
    const model_name = json.string(response.getPtr("model")) orelse return;
    try self.reply.serve(self.gpa, model_name);
}

fn itemStatus(item: *const std.json.ObjectMap) ?ItemStatus {
    const status_value = item.getPtr("status") orelse return .completed;
    const status = json.string(status_value) orelse return null;
    if (std.mem.eql(u8, status, "completed")) return .completed;
    if (std.mem.eql(u8, status, "incomplete")) return .incomplete;
    return null;
}

fn recordCompletedItem(self: *Responses, id: []const u8) !?*?usize {
    if (id.len == 0) return null;
    const result = try self.completed_item_ids.getOrPut(self.gpa, id);
    if (result.found_existing) return null;
    errdefer _ = self.completed_item_ids.remove(id);
    result.key_ptr.* = try self.gpa.dupe(u8, id);
    result.value_ptr.* = null;
    return result.value_ptr;
}

fn acceptsCall(self: *const Responses, item: *const std.json.ObjectMap) bool {
    if (!self.options.switches.chatgpt) return true;
    const namespace = json.string(item.getPtr("namespace")) orelse return false;
    return std.mem.eql(u8, namespace, tool_namespace);
}

fn markTerminalItemRejection(self: *Responses, item: *const std.json.ObjectMap) void {
    const kind = json.string(item.getPtr("type")) orelse return self.reply.reject(.invalid);
    if (std.mem.eql(u8, kind, "reasoning")) return;
    if (std.mem.eql(u8, kind, "function_call")) {
        if (!self.acceptsCall(item)) self.reply.reject(.unsupported);
        return;
    }
    if (!std.mem.eql(u8, kind, "message")) return self.reply.reject(.unsupported);
    const content = json.array(item.getPtr("content")) orelse return self.reply.reject(.invalid);
    for (content.items) |*value| {
        const part = json.object(value) orelse return self.reply.reject(.invalid);
        const part_kind = json.string(part.getPtr("type")) orelse
            return self.reply.reject(.invalid);
        if (!std.mem.eql(u8, part_kind, "output_text")) return self.reply.reject(.unsupported);
    }
}

fn reconcileTerminalOutput(
    self: *Responses,
    arena: std.mem.Allocator,
    response: *const std.json.ObjectMap,
    events: *Dialect.Events,
) !void {
    const output_value = response.getPtr("output") orelse return;
    const output = json.array(output_value) orelse {
        self.reply.reject(.invalid);
        return;
    };
    if (output.items.len == 0) return;
    var terminal_ids: std.StringHashMapUnmanaged(void) = .empty;
    const sequence = try arena.alloc(usize, output.items.len);
    for (output.items, sequence) |*value, *appearance| {
        const item = json.object(value) orelse {
            self.reply.reject(.invalid);
            continue;
        };
        self.markTerminalItemRejection(item);
        const id = json.string(item.getPtr("id")) orelse {
            self.reply.reject(.invalid);
            continue;
        };
        const result = try terminal_ids.getOrPut(arena, id);
        if (result.found_existing) {
            self.reply.reject(.invalid);
            continue;
        }
        const recorded = self.completed_item_ids.get(id) orelse {
            self.reply.reject(.invalid);
            continue;
        };
        if (self.reply.rejection == null) appearance.* = recorded.?;
    }
    if (terminal_ids.count() != self.completed_item_ids.count()) self.reply.reject(.invalid);
    if (self.reply.rejection == null) try events.append(arena, .{ .output_sequence = sequence });
}

fn joinedReasoning(
    arena: std.mem.Allocator,
    item: *const std.json.ObjectMap,
    options: *const struct { field: []const u8, part_type: []const u8 },
) !?[]const u8 {
    const parts_value = item.getPtr(options.field) orelse return "";
    if (parts_value.* == .null) return "";
    const parts = json.array(parts_value) orelse return null;
    var text: std.ArrayList(u8) = .empty;
    for (parts.items, 0..) |*value, index| {
        const part = json.object(value) orelse return null;
        const kind = json.string(part.getPtr("type")) orelse return null;
        if (!std.mem.eql(u8, kind, options.part_type)) return null;
        const part_text = json.string(part.getPtr("text")) orelse return null;
        if (index != 0) try text.appendSlice(arena, "\n\n");
        try text.appendSlice(arena, part_text);
    }
    return text.items;
}

fn outputItem(
    self: *Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    events: *Dialect.Events,
) !void {
    const reply = &self.reply;
    const item = json.object(object.getPtr("item")) orelse return reply.reject(.invalid);
    const item_kind = json.string(item.getPtr("type")) orelse return reply.reject(.invalid);
    const id = json.string(item.getPtr("id")) orelse return reply.reject(.invalid);
    const status = itemStatus(item) orelse return reply.reject(.invalid);
    const appearance = try self.recordCompletedItem(id) orelse return reply.reject(.invalid);

    if (std.mem.eql(u8, item_kind, "message")) {
        if (item.getPtr("role")) |role_value| {
            const role = json.string(role_value) orelse return reply.reject(.invalid);
            if (!std.mem.eql(u8, role, "assistant")) return reply.reject(.invalid);
        }
        const content = json.array(item.getPtr("content")) orelse return reply.reject(.invalid);
        var text: std.ArrayList(u8) = .empty;
        for (content.items) |*value| {
            const part = json.object(value) orelse return reply.reject(.invalid);
            const part_kind = json.string(part.getPtr("type")) orelse return reply.reject(.invalid);
            if (!std.mem.eql(u8, part_kind, "output_text")) return reply.reject(.unsupported);
            const part_text = json.string(part.getPtr("text")) orelse return reply.reject(.invalid);
            try text.appendSlice(arena, part_text);
        }
        const order = self.finishOutput(&self.open_message, id, outputIndex(object));
        appearance.* = order.appearance;
        if (text.items.len == 0) {
            if (!self.options.switches.empty_message) return reply.reject(.invalid);
            return events.append(arena, .{ .reserved_output = order });
        }
        if (status == .incomplete) self.incomplete_message = true;
        self.last_output = order;
        try events.append(arena, .{ .ordered_output = .{
            .order = order,
            .output = .{ .message = text.items },
        } });
        return;
    }
    if (std.mem.eql(u8, item_kind, "reasoning")) {
        const end = self.finishReasoning(id, outputIndex(object));
        const order = end.order;
        appearance.* = order.appearance;
        if (status != .completed) return reply.reject(.invalid);
        const encrypted_value = item.getPtr("encrypted_content") orelse
            &@as(std.json.Value, .null);
        const encrypted_content = if (encrypted_value.* == .null)
            ""
        else
            json.string(encrypted_value) orelse return reply.reject(.invalid);
        const text = try joinedReasoning(arena, item, &.{
            .field = "summary",
            .part_type = "summary_text",
        }) orelse return reply.reject(.invalid);
        const raw_text = try joinedReasoning(arena, item, &.{
            .field = "content",
            .part_type = "reasoning_text",
        }) orelse return reply.reject(.invalid);
        const stored: Stored = .{
            .id = id,
            .text = text,
            .encrypted_content = encrypted_content,
            .raw_text = raw_text,
        };
        if (!stored.replayable(&self.options.switches)) {
            if (!self.options.switches.plain_reasoning) return reply.reject(.invalid);
            return events.append(arena, .{ .reserved_output = order });
        }
        const account = self.options.account;
        const proof = try Dialect.encodeProof(Stored, arena, account, &stored);
        try events.append(arena, .{ .ordered_output = .{
            .order = order,
            .output = switch (end.stream) {
                .unrelated => .{ .detached_reasoning = proof },
                .matching, .none => if (self.lateProof(&order))
                    .{ .late_reasoning = proof }
                else
                    .{ .reasoning = proof },
            },
        } });
        if (end.stream != .matching) if (self.open_call) |*call| {
            call.identity.order.appearance = self.nextOrder(null).appearance;
        };
        return;
    }
    if (std.mem.eql(u8, item_kind, "function_call")) {
        if (!self.acceptsCall(item)) return reply.reject(.unsupported);
        if (status != .completed) return reply.reject(.invalid);
        const call_id = json.string(item.getPtr("call_id")) orelse return reply.reject(.invalid);
        const name = json.string(item.getPtr("name")) orelse return reply.reject(.invalid);
        const arguments = json.string(item.getPtr("arguments")) orelse
            return reply.reject(.invalid);
        if (call_id.len == 0) return reply.reject(.invalid);
        var order = self.finishOutput(&self.open_call, id, outputIndex(object));
        if (self.argument_hint) |hint| {
            if (std.mem.eql(u8, hint.id, id)) {
                if (order.index == null) order.index = hint.index;
                self.clearArgumentHint();
            }
        }
        appearance.* = order.appearance;
        self.last_output = order;
        try events.append(arena, .{ .ordered_output = .{
            .order = order,
            .output = .{ .tool_call = .{ .id = call_id, .name = name, .arguments = arguments } },
        } });
        return;
    }
    return reply.reject(.unsupported);
}

fn messageText(
    self: *Responses,
    arena: std.mem.Allocator,
    frame: *const struct { id: ?[]const u8, index: ?u64, delta: ?[]const u8 = null },
    events: *Dialect.Events,
) error{OutOfMemory}!Dialect.Decoded {
    const delta = frame.delta orelse "";
    var indexed = false;
    if (self.open_message) |*open| {
        if (delta.len == 0 and open.streaming and
            open.identity.match(frame.id, frame.index) == .different) return .progress;
        indexed = open.identity.order.index != null;
    }
    const output = try self.trackOutput(&self.open_message, frame.id, frame.index);
    if (delta.len == 0 and (!output.streaming or indexed or frame.index == null)) return .progress;
    output.streaming = true;
    try events.append(arena, .{ .ordered_text = .{
        .order = output.identity.order,
        .delta = if (delta.len == 0) null else delta,
    } });
    return .progress;
}

fn reasoningPart(
    self: *Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    events: *Dialect.Events,
    kind: Part.Kind,
    delta: []const u8,
) error{OutOfMemory}!Dialect.Decoded {
    try self.trackReasoning(json.string(object.getPtr("item_id")), outputIndex(object));
    const maybe_index = switch (kind) {
        .summary => summaryIndex(object),
        .text => contentIndex(object),
    };
    if (maybe_index == null and delta.len == 0) return .progress;
    const open = &self.open_reasoning.?;
    const index = maybe_index orelse if (open.part) |part| part.index else 0;
    if (open.part == null or open.part.?.kind != kind or open.part.?.index != index)
        open.part = .{ .kind = kind, .index = index };
    if (delta.len == 0) return .progress;
    if (!open.part.?.started) {
        try events.append(arena, .reasoning_started);
        open.streaming = true;
        open.part.?.started = true;
    }
    try events.append(arena, .{ .reasoning = delta });
    return .progress;
}

fn summaryPartText(object: *const std.json.ObjectMap) []const u8 {
    const part = json.object(object.getPtr("part")) orelse return "";
    const kind = json.string(part.getPtr("type")) orelse return "";
    if (!std.mem.eql(u8, kind, "summary_text")) return "";
    return json.string(part.getPtr("text")) orelse "";
}

fn summaryIndex(object: *const std.json.ObjectMap) ?u64 {
    return json.unsigned(object.getPtr("summary_index"));
}

fn contentIndex(object: *const std.json.ObjectMap) ?u64 {
    return json.unsigned(object.getPtr("content_index"));
}

fn outputIndex(object: *const std.json.ObjectMap) ?u64 {
    return json.unsigned(object.getPtr("output_index"));
}

fn addedItem(
    self: *Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    events: *Dialect.Events,
) !Dialect.Decoded {
    const item = json.object(object.getPtr("item")) orelse return .progress;
    const kind = json.string(item.getPtr("type")) orelse return .progress;
    const id = json.string(item.getPtr("id"));
    const index = outputIndex(object);
    if (std.mem.eql(u8, kind, "reasoning")) {
        try self.trackReasoning(id, index);
        return .progress;
    }
    if (std.mem.eql(u8, kind, "message"))
        return self.messageText(arena, &.{ .id = id, .index = index }, events);
    if (!std.mem.eql(u8, kind, "function_call")) return .progress;
    if (!self.acceptsCall(item)) {
        self.reply.reject(.unsupported);
        return .progress;
    }
    const output = try self.trackOutput(&self.open_call, id, index);
    if (output.streaming) return .progress;
    const name = json.string(item.getPtr("name")) orelse return .progress;
    output.streaming = true;
    try events.append(arena, .{ .tool_call_started = name });
    return .progress;
}

fn callArguments(
    self: *Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    events: *Dialect.Events,
    kind: enum { delta, done },
) error{OutOfMemory}!Dialect.Decoded {
    const id = json.string(object.getPtr("item_id"));
    const index = outputIndex(object);
    const output = if (self.open_call) |*call| call else {
        if (id == null or index == null) return .progress;
        if (self.argument_hint) |*hint| {
            if (hint.index != index or !std.mem.eql(u8, hint.id, id.?)) hint.index = null;
        } else {
            self.argument_hint = .{ .id = try self.gpa.dupe(u8, id.?), .index = index };
        }
        return .progress;
    };
    switch (output.identity.match(id, index)) {
        .different => {
            if (kind == .delta) self.reply.reject(.uncorrelated);
            return .progress;
        },
        .unknown => return .progress,
        .same => try output.identity.learn(self.gpa, id, index),
    }
    if (kind == .done or !output.streaming) return .progress;
    const delta = json.string(object.getPtr("delta")) orelse return .progress;
    try events.append(arena, .{ .tool_call_arguments = delta });
    return .progress;
}

fn streamedFailure(
    self: *const Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
) error{OutOfMemory}!core.Provider.Failure {
    const detail = errorDetail(object);
    return .{
        .reason = self.errorReason(detail) orelse .invalid_request,
        .retry_after_ms = resetHint(detail),
        .message = try self.errorDescription(arena, object, ""),
    };
}

fn errorDetail(object: *const std.json.ObjectMap) *const std.json.ObjectMap {
    if (json.object(object.getPtr("error"))) |detail| return detail;
    if (json.object(object.getPtr("response"))) |response| {
        if (json.object(response.getPtr("error"))) |detail| return detail;
    }
    return object;
}

fn errorReason(
    self: *const Responses,
    detail: *const std.json.ObjectMap,
) ?core.Provider.Failure.Reason {
    if (self.options.switches.chatgpt) {
        if (json.string(detail.getPtr("code"))) |code| {
            if (std.mem.eql(u8, code, "subscription_sharing_usage_limit_exceeded"))
                return .usage_limit_reached;
            if (std.mem.eql(u8, code, "subscription_sharing_user_unavailable"))
                return .account_unavailable;
            if (std.mem.eql(u8, code, "subscription_sharing_usage_unavailable"))
                return .usage_unavailable;
        }
    }
    if (hasUsageLimitType(detail)) return .quota_exhausted;
    const code = json.string(detail.getPtr("code")) orelse return null;
    if (std.mem.eql(u8, code, "server_error")) return .overloaded;
    if (std.mem.eql(u8, code, "rate_limit_exceeded")) return .rate_limited;
    if (std.mem.eql(u8, code, "insufficient_quota")) return .quota_exhausted;
    if (std.mem.eql(u8, code, "context_length_exceeded")) return .context_overflow;
    return null;
}

fn resetHint(detail: *const std.json.ObjectMap) ?u64 {
    const seconds = json.unsigned(detail.getPtr("resets_in_seconds")) orelse return null;
    return seconds *| 1000;
}

fn completedUsage(object: *const std.json.ObjectMap) ?*const std.json.ObjectMap {
    const response = json.object(object.getPtr("response")) orelse return null;
    return json.object(response.getPtr("usage"));
}

fn errorMessage(object: *const std.json.ObjectMap) ?[]const u8 {
    if (json.string(object.getPtr("message"))) |message| return message;
    if (json.object(object.getPtr("error"))) |detail| {
        if (json.string(detail.getPtr("message"))) |message| return message;
    }
    if (json.string(object.getPtr("error"))) |message| return message;
    if (json.object(object.getPtr("response"))) |response| {
        if (json.object(response.getPtr("error"))) |detail|
            return json.string(detail.getPtr("message"));
    }
    return null;
}

fn upstreamText(arena: std.mem.Allocator, detail: *const std.json.ObjectMap) !?[]const u8 {
    const metadata = json.object(detail.getPtr("metadata")) orelse return null;
    const raw = metadata.getPtr("raw") orelse return null;
    if (json.object(raw)) |body_object| return errorMessage(body_object);
    const text = json.string(raw) orelse return null;
    if (text.len == 0) return null;
    const body_object = (try json.parseObject(arena, text)) orelse return text;
    return errorMessage(body_object) orelse text;
}

fn errorDescription(
    self: *const Responses,
    arena: std.mem.Allocator,
    object: *const std.json.ObjectMap,
    fallback: []const u8,
) ![]const u8 {
    if (self.options.switches.chatgpt) {
        const detail = errorDetail(object);
        const response = json.object(object.getPtr("response")) orelse object;
        const reason = self.errorReason(detail);
        const plan_limit = reason == .quota_exhausted and hasUsageLimitType(detail);
        const supplied = json.string(detail.getPtr("message")) orelse errorMessage(object);
        const has_message = if (supplied) |text| text.len > 0 else false;
        const message = if (plan_limit and !has_message)
            try usageLimitText(arena, detail)
        else
            supplied orelse fallback;
        const id = self.request_id orelse json.string(detail.getPtr("request_id")) orelse
            json.string(response.getPtr("request_id")) orelse
            json.string(object.getPtr("request_id"));
        const limited = reason == .usage_limit_reached or (plan_limit and has_message);
        const maybe_seconds = if (limited)
            json.unsigned(detail.getPtr("resets_in_seconds"))
        else
            null;
        return diagnostics(arena, message, &.{
            .{ "code", json.string(detail.getPtr("code")) },
            .{ "param", json.string(detail.getPtr("param")) },
            .{ "request ID", id },
            .{ "plan_type", if (limited) json.string(detail.getPtr("plan_type")) else null },
            .{
                "resets_in_seconds",
                if (maybe_seconds) |seconds| try arena.print("{d}", .{seconds}) else null,
            },
        });
    }
    const detail = json.object(object.getPtr("error")) orelse object;
    if (hasUsageLimitType(detail)) return usageLimitText(arena, detail);
    if (try upstreamText(arena, detail)) |text| return text;
    return errorMessage(object) orelse fallback;
}

fn diagnostics(
    arena: std.mem.Allocator,
    message: []const u8,
    fields: []const struct { []const u8, ?[]const u8 },
) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (fields) |field| {
        const name, const maybe_value = field;
        const value = maybe_value orelse continue;
        if (text.items.len == 0) {
            try text.appendSlice(arena, message);
            try text.appendSlice(arena, if (message.len == 0) "[" else " [");
        } else try text.appendSlice(arena, ", ");
        try text.print(arena, "{s}: {s}", .{ name, value });
    }
    if (text.items.len == 0) return message;
    try text.append(arena, ']');
    return text.items;
}

fn hasUsageLimitType(detail: *const std.json.ObjectMap) bool {
    const kind = json.string(detail.getPtr("type")) orelse return false;
    return std.mem.eql(u8, kind, "usage_limit_reached");
}

fn usageLimitText(arena: std.mem.Allocator, detail: *const std.json.ObjectMap) ![]const u8 {
    const plan = json.string(detail.getPtr("plan_type")) orelse "";
    const subject = if (plan.len == 0)
        "The subscription"
    else
        try arena.print("The {c}{s} plan", .{
            std.ascii.toUpper(plan[0]),
            plan[1..],
        });
    const maybe_seconds = json.unsigned(detail.getPtr("resets_in_seconds"));
    const reset_text = if (maybe_seconds) |seconds|
        try arena.print(" It resets in {s}.", .{try resetText(arena, seconds)})
    else
        "";
    return arena.print(
        "{s} reached its usage limit.{s}",
        .{ subject, reset_text },
    );
}

fn resetText(arena: std.mem.Allocator, seconds: u64) ![]const u8 {
    const minutes = @divFloor(seconds, 60);
    const hours = @divFloor(minutes, 60);
    const days = @divFloor(hours, 24);
    if (minutes == 0) return "less than a minute";
    if (hours == 0) return arena.print("{d} minute{s}", .{
        minutes,
        core.text.pluralSuffix(minutes),
    });
    if (days == 0) {
        const rest_minutes = minutes - hours * 60;
        if (rest_minutes == 0) return arena.print("{d} hour{s}", .{
            hours,
            core.text.pluralSuffix(hours),
        });
        return arena.print("{d} hour{s} {d} minute{s}", .{
            hours,
            core.text.pluralSuffix(hours),
            rest_minutes,
            core.text.pluralSuffix(rest_minutes),
        });
    }
    const rest_hours = hours - days * 24;
    if (rest_hours == 0)
        return arena.print("{d} day{s}", .{ days, core.text.pluralSuffix(days) });
    return arena.print("{d} day{s} {d} hour{s}", .{
        days,
        core.text.pluralSuffix(days),
        rest_hours,
        core.text.pluralSuffix(rest_hours),
    });
}

fn mergeUsage(usage: *core.Provider.Usage, object: *const std.json.ObjectMap) void {
    const total_input = json.unsigned(object.getPtr("input_tokens")) orelse 0;
    var cached: u64 = 0;
    var written: u64 = 0;
    if (json.object(object.getPtr("input_tokens_details"))) |details| {
        cached = json.unsigned(details.getPtr("cached_tokens")) orelse 0;
        written = json.unsigned(details.getPtr("cache_write_tokens")) orelse 0;
    }
    usage.cache_read = cached;
    usage.cache_write = written;
    usage.input = total_input -| cached -| written;
    if (json.unsigned(object.getPtr("output_tokens"))) |value| usage.output = value;
}

fn parseQuota(headers: []const std.http.Header) ?core.Provider.Quota {
    var primary: Slot = .{};
    var secondary: Slot = .{};
    for (headers) |header| {
        const value = std.mem.trim(u8, header.value, " \t");
        if (std.ascii.eqlIgnoreCase(header.name, "x-codex-primary-used-percent")) {
            primary.used = parseQuotaPercent(value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-primary-window-minutes")) {
            primary.minutes = std.fmt.parseInt(u32, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-primary-reset-after-seconds")) {
            primary.reset_seconds = parseResetSeconds(value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-secondary-used-percent")) {
            secondary.used = parseQuotaPercent(value);
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-secondary-window-minutes")) {
            secondary.minutes = std.fmt.parseInt(u32, value, 10) catch null;
        } else if (std.ascii.eqlIgnoreCase(header.name, "x-codex-secondary-reset-after-seconds")) {
            secondary.reset_seconds = parseResetSeconds(value);
        }
    }
    const windows: core.Provider.Quota = .{
        .primary = primary.window(),
        .secondary = secondary.window(),
    };
    if (windows.primary == null and windows.secondary == null) return null;
    return windows;
}

fn parseResetSeconds(value: []const u8) ?u64 {
    const seconds = std.fmt.parseInt(u64, value, 10) catch return null;
    return if (seconds == 0) null else seconds;
}

fn parseQuotaPercent(value: []const u8) ?f64 {
    const percent = std.fmt.parseFloat(f64, value) catch return null;
    return core.Provider.Quota.Window.usedPercent(percent);
}

test "the body names the model, the instructions, the effort, the tools, and the input" {
    const items = [_]core.Conversation.Item{
        .{ .message = .{ .role = .user, .text = "hi \"there\"" } },
    };
    var request = testRequest(&items, .high);
    request.tools = &testing.tools;
    const parsed = try Rig.body(test_options, &request);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("gpt-5.6-sol", root.get("model").?.string);
    try std.testing.expectEqualStrings("be terse", root.get("instructions").?.string);
    try std.testing.expectEqual(false, root.get("store").?.bool);
    try std.testing.expectEqual(true, root.get("stream").?.bool);
    try std.testing.expect(root.get("max_output_tokens") == null);
    const reasoning = root.get("reasoning").?.object;
    try std.testing.expectEqualStrings("high", reasoning.get("effort").?.string);
    try std.testing.expectEqualStrings("auto", reasoning.get("summary").?.string);
    try std.testing.expectEqualStrings(
        "reasoning.encrypted_content",
        root.get("include").?.array.items[0].string,
    );
    try std.testing.expect(root.get("prompt_cache_key") == null);

    const message = root.get("input").?.array.items[0].object;
    try std.testing.expectEqualStrings("message", message.get("type").?.string);
    try std.testing.expectEqualStrings("user", message.get("role").?.string);
    const content = message.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("input_text", content.get("type").?.string);
    try std.testing.expectEqualStrings("hi \"there\"", content.get("text").?.string);

    const tool = root.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("function", tool.get("type").?.string);
    try std.testing.expectEqualStrings("read", tool.get("name").?.string);
    try std.testing.expectEqual(false, tool.get("strict").?.bool);
    const schema = tool.get("parameters").?.object;
    try std.testing.expectEqualStrings("object", schema.get("type").?.string);
    try std.testing.expectEqualStrings(
        "string",
        schema.get("properties").?.object.get("path").?.object.get("type").?.string,
    );
    try std.testing.expectEqualStrings("path", schema.get("required").?.array.items[0].string);
    try std.testing.expectEqualStrings("auto", root.get("tool_choice").?.string);
    try std.testing.expect(root.get("parallel_tool_calls").?.bool);
}

const test_options: Options = .{
    .account = "xai",
    .endpoint = "https://api.x.ai/v1/responses",
};

fn proofItem(account: []const u8, stored: *const Stored) !core.Conversation.Item {
    const payload = try std.json.Stringify.valueAlloc(std.testing.allocator, stored.*, .{});
    return .{ .reasoning = .{ .account = account, .payload = payload } };
}

fn freeProofs(items: []const core.Conversation.Item) void {
    for (items) |item| if (item == .reasoning) std.testing.allocator.free(item.reasoning.payload);
}

const Rig = testing.DialectRig(Responses);

fn testRequest(
    items: []const core.Conversation.Item,
    effort: ?core.Provider.Effort,
) core.Provider.Request {
    return .{
        .model = "gpt-5.6-sol",
        .tokens_max = 8192,
        .system = "be terse",
        .items = items,
        .tools = &.{},
        .effort = effort,
        .cache_key = "",
    };
}

test "the cache key goes out when the request holds one, and no effort sends no reasoning" {
    const items = [_]core.Conversation.Item{.{ .message = .{ .role = .user, .text = "hi" } }};
    var request = testRequest(&items, null);
    request.cache_key = "session-abc";
    const parsed = try Rig.body(test_options, &request);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "session-abc",
        parsed.value.object.get("prompt_cache_key").?.string,
    );
    try std.testing.expect(parsed.value.object.get("reasoning") == null);
    const content = parsed.value.object.get("input").?.array.items[0].object
        .get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("input_text", content.get("type").?.string);
}

test "the effort goes out as the word that the options name for its level" {
    const items = [_]core.Conversation.Item{.{ .message = .{ .role = .user, .text = "hi" } }};
    var options = test_options;
    options.efforts.set(.max, "think-max");
    for ([_]struct { level: core.Provider.Effort, word: []const u8 }{
        .{ .level = .max, .word = "think-max" },
        .{ .level = .xhigh, .word = "xhigh" },
    }) |case| {
        const request = testRequest(&items, case.level);
        const parsed = try Rig.body(options, &request);
        defer parsed.deinit();
        const reasoning = parsed.value.object.get("reasoning").?.object;
        try std.testing.expectEqualStrings(case.word, reasoning.get("effort").?.string);
    }
}

test "an empty message item fails the reply unless the empty message switch skips it" {
    const frames = [_][]const u8{
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1",
        \\"status":"completed","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"role":"assistant","status":"completed","content":[{"type":"output_text","text":""}]}}
        ,
        \\{"type":"response.completed","response":{"status":"completed","output":[
        \\{"type":"function_call","id":"fc_1","status":"completed","call_id":"call_1",
        \\"name":"read","arguments":"{}"},{"type":"message","id":"msg_1","role":"assistant",
        \\"status":"completed","content":[{"type":"output_text","text":""}]}]}}
        ,
    };
    var strict: Rig = undefined;
    strict.init(test_options);
    defer strict.deinit();
    try strict.frames.feed(&frames);
    try strict.frames.expect(
        \\tool_call:call_1|read|{}
        \\failed:invalid_reply|-|
        \\
    );

    var options = test_options;
    options.switches.empty_message = true;
    var tolerant: Rig = undefined;
    tolerant.init(options);
    defer tolerant.deinit();
    try tolerant.frames.feed(&frames);
    try tolerant.frames.expect(
        \\tool_call:call_1|read|{}
        \\stopped:complete|
        \\
    );
}

test "the system message switch sends the system prompt as the first developer message" {
    const items = [_]core.Conversation.Item{.{ .message = .{ .role = .user, .text = "hi" } }};
    const request = testRequest(&items, null);
    const moved = try Rig.body(.{
        .account = "openai",
        .endpoint = "e",
        .switches = .{ .system_message = true },
    }, &request);
    defer moved.deinit();
    try std.testing.expect(moved.value.object.get("instructions") == null);
    const input = moved.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("message", input[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
    const content = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("input_text", content.get("type").?.string);
    try std.testing.expectEqualStrings("be terse", content.get("text").?.string);
    try std.testing.expectEqualStrings("user", input[1].object.get("role").?.string);

    const kept = try Rig.body(test_options, &request);
    defer kept.deinit();
    try std.testing.expectEqualStrings("be terse", kept.value.object.get("instructions").?.string);
    const first = kept.value.object.get("input").?.array.items[0].object;
    try std.testing.expectEqualStrings("user", first.get("role").?.string);
}

test "a Codex request names a cache key that fits a header in the session header" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var codex: Responses = .init(std.testing.allocator, .{
        .account = "openai-codex",
        .endpoint = "https://chatgpt.com/backend-api/codex/responses",
        .codex = true,
    });
    var api: Responses = .init(std.testing.allocator, test_options);
    const cases = [_]struct { responses: *Responses, cache_key: []const u8, sent: bool }{
        .{ .responses = &codex, .cache_key = "conversation-1", .sent = true },
        .{ .responses = &codex, .cache_key = "", .sent = false },
        .{ .responses = &codex, .cache_key = "conversation\r\nx-injected: 1", .sent = false },
        .{ .responses = &api, .cache_key = "conversation-1", .sent = false },
    };
    for (&cases) |*case| {
        var request = testRequest(&.{}, null);
        request.cache_key = case.cache_key;
        const prepared = try case.responses.dialect().prepare(arena.allocator(), &request, &.{
            .value = "t",
            .account_id = "acct-1234",
        });
        var maybe_session_id: ?[]const u8 = null;
        for (prepared.headers) |header| {
            if (std.mem.eql(u8, header.name, "session-id")) maybe_session_id = header.value;
        }
        if (case.sent) {
            try std.testing.expectEqualStrings(case.cache_key, maybe_session_id.?);
        } else {
            try std.testing.expect(maybe_session_id == null);
        }
    }
}

test "tool call arguments go out as a JSON string and a failed result takes the Error prefix" {
    var failed: core.Tool.Output = .{ .content = "boom" };
    failed.conditions.insert(.failed);
    var noted: core.Tool.Output = .{ .content = "ok" };
    noted.conditions.insert(.line_truncated);
    const items = [_]core.Conversation.Item{
        .{ .tool_call = .{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } },
        .{ .tool_call = .{ .id = "call_2", .name = "list", .arguments = "" } },
        .{ .tool_result = .{ .call_id = "call_1", .output = failed } },
        .{ .tool_result = .{ .call_id = "call_2", .output = noted } },
        .{ .message = .{ .role = .assistant, .text = "prior turn" } },
    };
    const parsed = try Rig.body(test_options, &testRequest(&items, null));
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqualStrings("function_call", input[0].object.get("type").?.string);
    try std.testing.expectEqualStrings(
        "{\"path\":\"a.zig\"}",
        input[0].object.get("arguments").?.string,
    );
    try std.testing.expectEqualStrings("{}", input[1].object.get("arguments").?.string);
    try std.testing.expectEqualStrings(
        "function_call_output",
        input[2].object.get("type").?.string,
    );
    try std.testing.expectEqualStrings("Error: boom", input[2].object.get("output").?.string);
    try std.testing.expectEqualStrings("ok", input[3].object.get("output").?.string);
    const content = input[4].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("output_text", content.get("type").?.string);
}

test "the body replays only the complete proof of its own account" {
    const items = [_]core.Conversation.Item{
        try proofItem("openai-codex", &.{
            .id = "rs_1",
            .text = "weigh it",
            .encrypted_content = "enc",
        }),
        try proofItem("openai", &.{
            .id = "rs_other",
            .text = "foreign",
            .encrypted_content = "other",
        }),
        try proofItem("openai-codex", &.{ .id = "rs_2", .text = "no blob" }),
        .{ .reasoning = .{
            .account = "openai-codex",
            .payload = try std.testing.allocator.dupe(u8, "not json"),
        } },
        .{ .message = .{ .role = .assistant, .text = "done" } },
    };
    defer freeProofs(&items);
    const parsed = try Rig.body(
        .{ .account = "openai-codex", .endpoint = "e" },
        &testRequest(&items, null),
    );
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("reasoning", input[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("rs_1", input[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("enc", input[0].object.get("encrypted_content").?.string);
    try std.testing.expectEqualStrings(
        "weigh it",
        input[0].object.get("summary").?.array.items[0].object.get("text").?.string,
    );
    try std.testing.expectEqualStrings("message", input[1].object.get("type").?.string);
}

const golden_items = [_]core.Conversation.Item{
    .{ .message = .{ .role = .user, .text = "first" } },
    .{ .reasoning = .{
        .account = "xai",
        .payload = "{\"id\":\"rs_1\",\"text\":\"think\",\"encrypted_content\":\"enc1\"}",
    } },
    .{ .tool_call = .{ .id = "call_1", .name = "read", .arguments = "{\"path\":\"a.zig\"}" } },
    .{ .message = .{ .role = .assistant, .text = "checking" } },
    .{ .tool_result = .{ .call_id = "call_1", .output = .{ .content = "contents" } } },
    .{ .reasoning = .{
        .account = "xai",
        .payload = "{\"id\":\"rs_2\",\"encrypted_content\":\"enc2\"}",
    } },
    .{ .tool_call = .{ .id = "call_2", .name = "write", .arguments = "{\"path\":\"b\"}" } },
    .{ .tool_result = .{ .call_id = "call_2", .output = .{
        .content = "denied",
        .conditions = .initOne(.failed),
    } } },
    .{ .reasoning = .{
        .account = "openai-codex",
        .payload = "{\"id\":\"rs_3\",\"text\":\"foreign\",\"encrypted_content\":\"enc3\"}",
    } },
    .{ .message = .{ .role = .assistant, .text = "all set" } },
};

const golden = testing.oneLine(
    \\{"model":"gpt-5.6-sol","instructions":"be terse","reasoning":{"effort":"xhigh",
    \\"summary":"auto"},"tools":[{"type":"function","name":"read","description":"read a file",
    \\"strict":false,"parameters":{"type":"object","properties":{"path":{"type":"string",
    \\"description":"the path"}},"required":["path"],"additionalProperties":false}}],
    \\"tool_choice":"auto","parallel_tool_calls":true,"store":false,
    \\"include":["reasoning.encrypted_content"],"input":[{"type":"message","role":"user",
    \\"content":[{"type":"input_text","text":"first"}]},{"type":"reasoning","id":"rs_1",
    \\"summary":[{"type":"summary_text","text":"think"}],"encrypted_content":"enc1"},
    \\{"type":"function_call","call_id":"call_1","name":"read","arguments":"{\"path\":\"a.zig\"}"},
    \\{"type":"message","role":"assistant","content":[{"type":"output_text","text":"checking"}]},
    \\{"type":"function_call_output","call_id":"call_1","output":"contents"},{"type":"reasoning",
    \\"id":"rs_2","summary":[],"encrypted_content":"enc2"},{"type":"function_call",
    \\"call_id":"call_2","name":"write","arguments":"{\"path\":\"b\"}"},
    \\{"type":"function_call_output","call_id":"call_2","output":"Error: denied"},{"type":"message",
    \\"role":"assistant","content":[{"type":"output_text","text":"all set"}]}],"stream":true}
);

test "the golden bytes keep the Responses wire shape stable" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const responses: Responses = .init(std.testing.allocator, test_options);
    var request = testRequest(&golden_items, .xhigh);
    request.tools = &testing.tools;
    const bytes = try responses.body(arena.allocator(), &request);
    try std.testing.expectEqualStrings(golden, bytes);
}

test "a routed request requires its parameters and replays plain reasoning" {
    const items = [_]core.Conversation.Item{
        try proofItem("openrouter", &.{
            .id = "rs_or",
            .text = "think",
            .encrypted_content = "enc",
            .raw_text = "raw reasoning",
        }),
        try proofItem("deepseek", &.{
            .id = "rs_foreign",
            .text = "foreign summary",
            .raw_text = "foreign reasoning",
        }),
        try proofItem("openrouter", &.{ .id = "rs_plain", .raw_text = "plain reasoning" }),
    };
    defer freeProofs(&items);
    var request = testRequest(&items, null);
    request.tools = &testing.tools;
    const parsed = try Rig.body(.{
        .account = "openrouter",
        .endpoint = "e",
        .switches = .{ .plain_reasoning = true, .require_parameters = true },
    }, &request);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("provider").?.object.get("require_parameters").?.bool);
    try std.testing.expect(root.get("include") == null);
    try std.testing.expect(root.get("parallel_tool_calls") == null);
    try std.testing.expectEqualStrings("auto", root.get("tool_choice").?.string);
    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("rs_or", input[0].object.get("id").?.string);
    try std.testing.expectEqualStrings("enc", input[0].object.get("encrypted_content").?.string);
    try std.testing.expect(input[0].object.get("content") == null);
    try std.testing.expectEqualStrings("rs_plain", input[1].object.get("id").?.string);
    try std.testing.expect(input[1].object.get("encrypted_content") == null);
    const plain_part = input[1].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("reasoning_text", plain_part.get("type").?.string);
    try std.testing.expectEqualStrings("plain reasoning", plain_part.get("text").?.string);

    const strict = try Rig.body(.{ .account = "openrouter", .endpoint = "e" }, &request);
    defer strict.deinit();
    try std.testing.expect(strict.value.object.get("parallel_tool_calls").?.bool);
    try std.testing.expect(strict.value.object.get("provider") == null);
    try std.testing.expectEqualStrings(
        "reasoning.encrypted_content",
        strict.value.object.get("include").?.array.items[0].string,
    );
    try std.testing.expectEqual(@as(usize, 1), strict.value.object.get("input").?.array.items.len);
}

test "prepare sends the bearer token, the event-stream accept, and the Codex identity" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const request = testRequest(&.{}, null);
    var codex: Responses = .init(std.testing.allocator, .{
        .account = "openai-codex",
        .endpoint = "https://chatgpt.com/backend-api/codex/responses",
        .codex = true,
    });
    const prepared = try codex.dialect().prepare(arena.allocator(), &request, &.{
        .value = "secret-token",
        .account_id = "acct-1234",
    });
    try std.testing.expectEqualStrings(
        "https://chatgpt.com/backend-api/codex/responses",
        prepared.url,
    );
    try std.testing.expectEqualStrings("Bearer secret-token", prepared.authorization.?);
    try std.testing.expectEqualStrings(Transport.client_name, prepared.user_agent.?);
    try std.testing.expectEqual(@as(usize, 3), prepared.headers.len);
    try std.testing.expectEqualStrings("accept", prepared.headers[0].name);
    try std.testing.expectEqualStrings("text/event-stream", prepared.headers[0].value);
    try std.testing.expectEqualStrings("chatgpt-account-id", prepared.headers[1].name);
    try std.testing.expectEqualStrings("acct-1234", prepared.headers[1].value);
    try std.testing.expectEqualStrings("originator", prepared.headers[2].name);
    try std.testing.expectEqualStrings(Transport.client_name, prepared.headers[2].value);
    try std.testing.expect(std.mem.startsWith(u8, prepared.body, "{\"model\":\"gpt-5.6-sol\""));

    const anonymous = try codex.dialect().prepare(arena.allocator(), &request, &.{
        .value = "secret-token",
        .account_id = "",
    });
    try std.testing.expectEqual(1, anonymous.headers.len);
    try std.testing.expectEqualStrings("accept", anonymous.headers[0].name);
}

test "an empty terminal output snapshot does not reject the streamed reply" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"id":"msg_1","type":"message",
        \\"status":"completed","content":[{"type":"output_text","text":"Hello!"}],
        \\"role":"assistant"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed","output":[],
        \\"usage":{"input_tokens":5,"output_tokens":2}}}
        ,
    });
    try rig.frames.expect(
        \\message:Hello!
        \\usage:5/2/0/0
        \\stopped:complete|
        \\
    );
}

test "the terminal response names the model that served the reply" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try std.testing.expectEqual(Dialect.Decoded.progress, try rig.frames.decode(
        \\{"type":"response.created","response":{"model":"gpt-5.6-luna"}}
    ));
    try rig.frames.feed(&.{
        \\{"type":"response.completed","response":{"status":"completed"}}
    });
    try rig.frames.expect("stopped:complete|gpt-5.6-luna\n");

    var renamed: Rig = undefined;
    renamed.init(test_options);
    defer renamed.deinit();
    try renamed.frames.feed(&.{
        \\{"type":"response.created","response":{"model":"gpt-5.6-sol"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed","model":"gpt-5.6-terra"}}
        ,
    });
    try renamed.frames.expect("stopped:complete|gpt-5.6-terra\n");

    var unnamed: Rig = undefined;
    unnamed.init(test_options);
    defer unnamed.deinit();
    try unnamed.frames.feed(&.{
        \\{"type":"response.completed","response":{"status":"completed"}}
    });
    try unnamed.frames.expect("stopped:complete|\n");
}

test "display deltas and completed messages stay separate, and parts join without a separator" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_text.delta","item_id":"msg_1","delta":"hello "}
        ,
        \\{"type":"response.output_text.delta","item_id":"msg_1","delta":""}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"role":"assistant","status":"completed","content":[{"type":"output_text","text":"hello "},
        \\{"type":"output_text","text":"world"}]}}
        ,
    });
    try rig.frames.expect(
        \\text:hello 
        \\message:hello world
        \\
    );
}

test "an incomplete message survives only an incomplete terminal response" {
    var truncated: Rig = undefined;
    truncated.init(test_options);
    defer truncated.deinit();
    try truncated.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"role":"assistant","status":"incomplete","content":[{"type":"output_text",
        \\"text":"partial"}]}}
        ,
        \\{"type":"response.incomplete","response":{"status":"incomplete"}}
        ,
    });
    try truncated.frames.expect(
        \\message:partial
        \\stopped:truncated|
        \\
    );

    var completed: Rig = undefined;
    completed.init(test_options);
    defer completed.deinit();
    try completed.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_2",
        \\"role":"assistant","status":"incomplete","content":[{"type":"output_text",
        \\"text":"partial"}]}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try completed.frames.expect(
        \\message:partial
        \\failed:invalid_reply|-|
        \\
    );
}

test "done items are authoritative and a duplicate id latches invalid" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"type":"message",
        \\"id":"provisional"}}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"message",
        \\"id":"authoritative","role":"assistant","status":"completed",
        \\"content":[{"type":"output_text","text":"done"}]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","id":"authoritative",
        \\"role":"assistant","content":[{"type":"output_text","text":"twice"}]}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try rig.frames.expect(
        \\message:done
        \\failed:invalid_reply|-|
        \\
    );
}

test "an unsupported completed item rejects the whole reply with its usage" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"role":"assistant","content":[{"type":"output_text","text":"recognized"}]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"web_search_call","id":"search_1",
        \\"status":"completed"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed",
        \\"usage":{"output_tokens":4}}}
        ,
    });
    try rig.frames.expect(
        \\message:recognized
        \\usage:0/4/0/0
        \\failed:unsupported_reply|-|The reply holds content that Drinky cannot keep.
        \\
    );
}

test "the terminal output snapshot must match the done-item set" {
    var missing: Rig = undefined;
    missing.init(test_options);
    defer missing.deinit();
    try missing.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"role":"assistant","content":[{"type":"output_text","text":"one"}]}}
        ,
        \\{"type":"response.completed","response":{"status":"completed","output":[{"type":"message",
        \\"id":"msg_1","role":"assistant","content":[{"type":"output_text","text":"one"}]},
        \\{"type":"message","id":"msg_2","role":"assistant","content":[{"type":"output_text",
        \\"text":"two"}]}]}}
        ,
    });
    try missing.frames.expect(
        \\message:one
        \\failed:invalid_reply|-|
        \\
    );

    var unsupported: Rig = undefined;
    unsupported.init(test_options);
    defer unsupported.deinit();
    try unsupported.frames.feed(&.{
        \\{"type":"response.completed","response":{"status":"completed",
        \\"output":[{"type":"web_search_call","id":"search_1","status":"completed"}]}}
    });
    try unsupported.frames.expect(
        \\failed:unsupported_reply|-|The reply holds content that Drinky cannot keep.
        \\
    );
}

test "reasoning parts stream with a start each, and the done item carries the proof" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_summary_text.delta","item_id":"r","summary_index":0,
        \\"delta":"a"}
        ,
        \\{"type":"response.reasoning_summary_part.done","item_id":"r","summary_index":0,
        \\"part":{"type":"summary_text","text":"a"}}
        ,
        \\{"type":"response.output_text.delta","item_id":"m","delta":"answer"}
        ,
        \\{"type":"response.reasoning_summary_part.added","item_id":"r","summary_index":1,
        \\"part":{"type":"summary_text","text":""}}
        ,
    });
    try rig.frames.expect("reasoning_started\nreasoning:a\ntext:answer\n");
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_summary_text.delta","item_id":"r","delta":"b"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"r","summary_index":1,
        \\"delta":"c"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"r",
        \\"status":"completed","summary":[{"type":"summary_text","text":"x"},
        \\{"type":"summary_text","text":"y"}],"encrypted_content":"enc"}}
        ,
    });
    try rig.frames.expect(
        \\reasoning_started
        \\reasoning:b
        \\reasoning:c
        \\proof_before_open:xai:{"id":"r","text":"x\n\ny","encrypted_content":"enc","raw_text":""}
        \\
    );
}

test "an indexed reasoning delta places its proof before text without either item start" {
    var options = test_options;
    options.switches.plain_reasoning = true;
    var rig: Rig = undefined;
    rig.init(options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_text.delta","output_index":0,"content_index":0,
        \\"item_id":"rs_1","delta":"Go."}
        ,
        \\{"type":"response.output_text.delta","output_index":1,"item_id":"msg_1","delta":"Hel"}
        ,
        \\{"type":"response.output_text.delta","output_index":1,"item_id":"msg_1","delta":"\u006c"}
        ,
    });
    try rig.frames.expect("reasoning_started\nreasoning:Go.\ntext:Hel\ntext:l\n");
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning",
        \\"id":"rs_1","summary":[],"content":[{"type":"reasoning_text","text":"Go."}]}}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"type":"message",
        \\"id":"msg_1","content":[{"type":"output_text","text":"Hello"}]}}
        ,
    });
    try rig.frames.expect(
        \\proof_before_open:xai:{"id":"rs_1","text":"","encrypted_content":"","raw_text":"Go."}
        \\message:Hello
        \\
    );
}

test "raw reasoning text deltas stream like summary deltas" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_text.delta","item_id":"rs_1","output_index":0,
        \\"content_index":0,"delta":"think"}
        ,
        \\{"type":"response.reasoning_text.delta","item_id":"rs_1","output_index":0,
        \\"content_index":0,"delta":" more"}
        ,
        \\{"type":"response.reasoning_text.delta","item_id":"rs_1","output_index":0,
        \\"content_index":1,"delta":"again"}
        ,
        \\{"type":"response.reasoning_text.done","item_id":"rs_1","output_index":0,
        \\"content_index":1,"text":"again"}
        ,
        \\{"type":"response.output_text.delta","item_id":"msg_1","delta":"hi"}
        ,
    });
    try rig.frames.expect(
        \\reasoning_started
        \\reasoning:think
        \\reasoning: more
        \\reasoning_started
        \\reasoning:again
        \\text:hi
        \\
    );
}

test "a raw part addition starts its first delta by id after answer text" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_text.delta","item_id":"r","content_index":0,"delta":"a"}
        ,
        \\{"type":"response.content_part.added","item_id":"r","content_index":1,
        \\"part":{"type":"reasoning_text","text":""}}
        ,
        \\{"type":"response.output_text.delta","item_id":"m","delta":"answer"}
        ,
        \\{"type":"response.reasoning_text.delta","item_id":"r","delta":"b"}
        ,
        \\{"type":"response.reasoning_text.delta","item_id":"r","content_index":1,"delta":"c"}
        ,
    });
    try rig.frames.expect("reasoning_started\nreasoning:a\ntext:answer\n" ++
        "reasoning_started\nreasoning:b\nreasoning:c\n");
}

test "a new reasoning item or index starts a new part but answer text does not" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_1","summary_index":0,
        \\"delta":"**a**"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"status":"completed","summary":[{"type":"summary_text","text":"**a**"}],
        \\"encrypted_content":"enc"}}
        ,
        \\{"type":"response.reasoning_summary_part.added","item_id":"rs_2","summary_index":0,
        \\"part":{"type":"summary_text","text":""}}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","summary_index":0,
        \\"delta":"**b**"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","summary_index":1,
        \\"delta":"**c**"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","delta":"d"}
        ,
        \\{"type":"response.output_text.delta","item_id":"msg_1","delta":""}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","summary_index":1,
        \\"delta":""}
        ,
        \\{"type":"response.output_text.delta","item_id":"msg_1","delta":"answer"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_2","summary_index":1,
        \\"delta":"e"}
        ,
        \\{"type":"response.reasoning_summary_text.delta","item_id":"rs_3","summary_index":1,
        \\"delta":"f"}
        ,
    });
    try rig.frames.expect(
        \\reasoning_started
        \\reasoning:**a**
        \\proof:xai:{"id":"rs_1","text":"**a**","encrypted_content":"enc","raw_text":""}
        \\reasoning_started
        \\reasoning:**b**
        \\reasoning_started
        \\reasoning:**c**
        \\reasoning:d
        \\text:answer
        \\reasoning:e
        \\reasoning_started
        \\reasoning:f
        \\
    );
}

test "empty reasoning without encryption keeps the answer of a plain account" {
    const payloads = [_][]const u8{
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],
        \\"encrypted_content":""}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":null,
        \\"content":null,"encrypted_content":null}}
        ,
    };
    for (payloads) |payload| {
        var rig: Rig = undefined;
        rig.init(.{
            .account = "openrouter",
            .endpoint = "e",
            .switches = .{ .plain_reasoning = true },
        });
        defer rig.deinit();
        try rig.frames.feed(&.{
            payload,
            \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
            \\"content":[{"type":"output_text","text":"answer"}]}}
            ,
            \\{"type":"response.completed","response":{"output":[{"type":"reasoning","id":"rs_1",
            \\"summary":[]},{"type":"message","id":"msg_1","content":[{"type":"output_text",
            \\"text":"answer"}]}],"usage":{"input_tokens":7,"output_tokens":3}}}
            ,
        });
        try rig.frames.expect(
            \\message:answer
            \\usage:7/3/0/0
            \\stopped:complete|
            \\
        );
    }
}

test "a plain account keeps the reasoning text of an item without encryption" {
    var rig: Rig = undefined;
    rig.init(.{
        .account = "deepseek",
        .endpoint = "e",
        .switches = .{ .plain_reasoning = true },
    });
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"summary":[{"type":"summary_text","text":"sum"}],"content":[{"type":"reasoning_text",
        \\"text":"raw"}]}}
    });
    try rig.frames.expect(
        \\proof:deepseek:{"id":"rs_1","text":"sum","encrypted_content":"","raw_text":"raw"}
        \\
    );
}

test "an invalid completed reasoning item latches through the terminal usage" {
    const invalid = [_][]const u8{
        \\{"type":"response.output_item.done","item":{"type":"reasoning","summary":[],
        \\"encrypted_content":"enc"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],
        \\"encrypted_content":42}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"status":"incomplete","summary":[],"encrypted_content":"enc"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"summary":[{"type":"other","text":"hmm"}],"encrypted_content":"enc"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],
        \\"content":[{"type":"other","text":"hmm"}]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],
        \\"content":[{"type":"reasoning_text"}]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"summary":[{"type":"summary_text","text":"hmm"}]}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[],
        \\"content":[{"type":"reasoning_text","text":"hmm"}]}}
        ,
    };
    for (invalid) |payload| {
        var rig: Rig = undefined;
        rig.init(test_options);
        defer rig.deinit();
        try rig.frames.feed(&.{
            payload,
            \\{"type":"response.completed","response":{"usage":{"input_tokens":7,
            \\"output_tokens":3}}}
            ,
        });
        try rig.frames.expect(
            \\usage:7/3/0/0
            \\failed:invalid_reply|-|
            \\
        );
    }
}

test "a refusal and an invalid function call latch until the terminal usage" {
    var refused: Rig = undefined;
    refused.init(test_options);
    defer refused.deinit();
    try refused.frames.feed(&.{
        \\{"type":"response.refusal.delta","delta":"cannot help"}
        ,
        \\{"type":"response.refusal.done","refusal":"cannot help"}
        ,
        \\{"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":9,
        \\"output_tokens":4}}}
        ,
    });
    try refused.frames.expect(
        \\usage:9/4/0/0
        \\failed:unsupported_reply|-|The reply holds content that Drinky cannot keep.
        \\
    );

    var calls: Rig = undefined;
    calls.init(test_options);
    defer calls.deinit();
    try calls.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1",
        \\"status":"incomplete","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_2",
        \\"status":"completed","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_3",
        \\"status":"completed","call_id":"","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_4",
        \\"status":"completed","call_id":"call_1","arguments":"{}"}}
        ,
        \\{"type":"response.incomplete","response":{"status":"incomplete","usage":{"input_tokens":8,
        \\"output_tokens":2}}}
        ,
    });
    try calls.frames.expect(
        \\usage:8/2/0/0
        \\failed:invalid_reply|-|
        \\
    );
}

test "a proof without a matching reasoning start stays standalone across a reset" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","item":{"id":"r","type":"reasoning"}}
        ,
        \\{"type":"response.output_text.delta","delta":"partial"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"other",
        \\"encrypted_content":"enc"}}
        ,
    });
    try rig.frames.expect(
        \\text:partial
        \\proof:xai:{"id":"other","text":"","encrypted_content":"enc","raw_text":""}
        \\
    );
    rig.wire.dialect().reset();
    try rig.frames.feed(&.{
        \\{"type":"response.reasoning_text.delta","output_index":0,"delta":"new"}
        ,
        \\{"type":"response.output_text.delta","delta":"fresh"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"r",
        \\"encrypted_content":"enc"}}
        ,
    });
    try rig.frames.expect(
        \\reasoning_started
        \\reasoning:new
        \\text:fresh
        \\proof:xai:{"id":"r","text":"","encrypted_content":"enc","raw_text":""}
        \\
    );
}

test "only correlated arguments stream during an empty plain reasoning item" {
    var options = test_options;
    options.switches.plain_reasoning = true;
    var rig: Rig = undefined;
    rig.init(options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","item":{"id":"rs_1","type":"reasoning"}}
        ,
        \\{"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{"}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":2,
        \\"delta":"wrong"}
        ,
    });
    try rig.frames.expect("tool_call_started:read\ntool_call_arguments:{\n");
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1","summary":[]}}
    });
    try rig.frames.expect("");
    try rig.frames.feed(&.{
        \\{"type":"response.function_call_arguments.delta","output_index":1,"delta":"}"}
        ,
        \\{"type":"response.completed","response":{"usage":{"output_tokens":4}}}
        ,
    });
    try rig.frames.expect(
        \\tool_call_arguments:}
        \\usage:0/4/0/0
        \\failed:unsupported_reply|-|The stream named a block other than the open one.
        \\
    );
}

test "a streamed function call shows its name and arguments before its done item" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{}"}
        ,
        \\{"type":"response.function_call_arguments.done","item_id":"fc_1","arguments":"{}"}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try rig.frames.expect(
        \\tool_call_started:read
        \\tool_call_arguments:{}
        \\tool_call:call_1|read|{}
        \\stopped:complete|
        \\
    );
}

test "an id-less function call streams through its output index" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":4,"item":{"type":"function_call",
        \\"call_id":"call_1","name":"write"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":4,
        \\"delta":"{"}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try rig.frames.expect(
        \\tool_call_started:write
        \\tool_call_arguments:{
        \\stopped:complete|
        \\
    );
}

test "an argument fragment that names another item rejects the reply" {
    var named: Rig = undefined;
    named.init(test_options);
    defer named.deinit();
    try named.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_2","delta":"{}"}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try named.frames.expect(
        \\tool_call_started:read
        \\failed:unsupported_reply|-|The stream named a block other than the open one.
        \\
    );

    var unnamed: Rig = undefined;
    unnamed.init(test_options);
    defer unnamed.deinit();
    try unnamed.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_2","delta":"{}"}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try unnamed.frames.expect(
        \\failed:unsupported_reply|-|The stream named a block other than the open one.
        \\
    );
}

test "a fragment with no open call or an unnamed call paints nothing and keeps the reply" {
    var early: Rig = undefined;
    early.init(test_options);
    defer early.deinit();
    try early.frames.feed(&.{
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{}"}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try early.frames.expect(
        \\tool_call:call_1|read|{}
        \\stopped:complete|
        \\
    );

    var unnamed: Rig = undefined;
    unnamed.init(test_options);
    defer unnamed.deinit();
    try unnamed.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{}"}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try unnamed.frames.expect(
        \\tool_call:call_1|read|{}
        \\stopped:complete|
        \\
    );
}

test "a fragment after the done item of the open call keeps the reply" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try rig.frames.feed(&.{
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":0,
        \\"delta":"{}"}
        ,
        \\{"type":"response.output_item.done","output_index":0,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read","arguments":"{}"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_2","output_index":1,
        \\"delta":"{\"path\":\"b\"}"}
        ,
        \\{"type":"response.output_item.done","output_index":1,"item":{"id":"fc_2",
        \\"type":"function_call","call_id":"call_2","name":"write","arguments":"{\"path\":\"b\"}"}}
        ,
        \\{"type":"response.completed","response":{"status":"completed"}}
        ,
    });
    try rig.frames.expect(
        \\tool_call_started:read
        \\tool_call_arguments:{}
        \\tool_call:call_1|read|{}
        \\tool_call:call_2|write|{"path":"b"}
        \\stopped:complete|
        \\
    );
}

test "a terminal event needs a response object, and an incomplete one carries its usage" {
    var malformed: Rig = undefined;
    malformed.init(test_options);
    defer malformed.deinit();
    try malformed.frames.feed(&.{
        \\{"type":"response.completed"}
    });
    try malformed.frames.expect("failed:invalid_reply|-|\n");

    var truncated: Rig = undefined;
    truncated.init(test_options);
    defer truncated.deinit();
    try truncated.frames.feed(&.{
        \\{"type":"response.incomplete","response":{"status":"incomplete",
        \\"incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":50,
        \\"input_tokens_details":{"cached_tokens":10,"cache_write_tokens":5},
        \\"output_tokens":128000}}}
    });
    try truncated.frames.expect(
        \\usage:35/128000/10/5
        \\stopped:truncated|
        \\
    );
}

test "a streamed error frame fails with its reason and message" {
    const cases = [_]struct { payload: []const u8, expected: []const u8 }{
        .{
            .payload =
            \\{"type":"error","message":"rate limit"}
            ,
            .expected = "failed:invalid_request|-|rate limit\n",
        },
        .{
            .payload =
            \\{"type":"error","code":"server_error","message":"server failed"}
            ,
            .expected = "failed:overloaded|-|server failed\n",
        },
        .{
            .payload = "{\"type\":\"response.failed\",\"response\":{\"error\":" ++
                "{\"code\":\"rate_limit_exceeded\",\"message\":\"rate limited\"}}}",
            .expected = "failed:rate_limited|-|rate limited\n",
        },
        .{
            .payload = "{\"type\":\"response.failed\",\"response\":{\"error\":" ++
                "{\"code\":\"invalid_prompt\",\"message\":\"bad request\"}}}",
            .expected = "failed:invalid_request|-|bad request\n",
        },
        .{
            .payload =
            \\{"type":"error","error":{"code":"insufficient_quota","message":"no funds"}}
            ,
            .expected = "failed:quota_exhausted|-|no funds\n",
        },
        .{
            .payload =
            \\{"type":"error","error":{"code":"context_length_exceeded","message":"too long"}}
            ,
            .expected = "failed:context_overflow|-|too long\n",
        },
        .{
            .payload =
            \\{"type":"error","error":{"type":"usage_limit_reached","plan_type":"pro",
            \\"resets_in_seconds":600}}
            ,
            .expected = "failed:quota_exhausted|600000|" ++
                "The Pro plan reached its usage limit. It resets in 10 minutes.\n",
        },
        .{
            .payload =
            \\{"type":"error"}
            ,
            .expected = "failed:invalid_request|-|\n",
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init(test_options);
        defer rig.deinit();
        try rig.frames.feed(&.{case.payload});
        try rig.frames.expect(case.expected);
    }
}

test "a failed head reports its status with the message of its body" {
    try Rig.expectFailure(test_options, &.{
        .status = .bad_request,
        .retry_after_ms = null,
        .body =
        \\{"error":{"type":"invalid_request_error","message":"bad request"}}
        ,
    }, "failed:invalid_request|-|400 Bad Request: bad request");
    try Rig.expectFailure(test_options, &.{
        .status = .unauthorized,
        .retry_after_ms = null,
        .body =
        \\{"message":"no account"}
        ,
    }, "failed:unauthorized|-|401 Unauthorized: no account");
    try Rig.expectFailure(test_options, &.{
        .status = .forbidden,
        .retry_after_ms = null,
        .body =
        \\{"code":"Client specified an invalid argument","error":"Incorrect API key provided"}
        ,
    }, "failed:invalid_request|-|403 Forbidden: Incorrect API key provided");
    try Rig.expectFailure(test_options, &.{
        .status = .internal_server_error,
        .retry_after_ms = null,
        .body =
        \\{"error":{"message":"cut off
        ,
    }, "failed:overloaded|-|500 Internal Server Error: {\"error\":{\"message\":\"cut off");
    try Rig.expectFailure(test_options, &.{
        .status = .bad_gateway,
        .retry_after_ms = null,
        .body = "<html>gateway</html>",
    }, "failed:overloaded|-|502 Bad Gateway: <html>gateway</html>");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = 7000,
        .body = "",
    }, "failed:rate_limited|7000|429 Too Many Requests");
    try Rig.expectFailure(test_options, &.{
        .status = .payment_required,
        .retry_after_ms = null,
        .body = "{}",
    }, "failed:quota_exhausted|-|402 Payment Required: {}");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body =
        \\{"error":{"code":"insufficient_quota","message":"no funds"}}
        ,
    }, "failed:quota_exhausted|-|429 Too Many Requests: no funds");
    try Rig.expectFailure(test_options, &.{
        .status = .bad_request,
        .retry_after_ms = null,
        .body =
        \\{"error":{"code":"context_length_exceeded","message":"too long"}}
        ,
    }, "failed:context_overflow|-|400 Bad Request: too long");
}

test "a failed head reports the upstream text of a routed error" {
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body = "{\"error\":{\"message\":\"Provider returned error\",\"code\":429," ++
            "\"metadata\":{\"raw\":\"upstream is rate-limited\",\"provider_name\":\"Makora\"}}}",
    }, "failed:rate_limited|-|429 Too Many Requests: upstream is rate-limited");
    try Rig.expectFailure(test_options, &.{
        .status = .bad_gateway,
        .retry_after_ms = null,
        .body =
        \\{"error":{"message":"Provider returned error","metadata":{"raw":""}}}
        ,
    }, "failed:overloaded|-|502 Bad Gateway: Provider returned error");
    try Rig.expectFailure(test_options, &.{
        .status = .bad_gateway,
        .retry_after_ms = null,
        .body =
        \\{"error":{"message":"Provider returned error","metadata":{"raw":{"code":429}}}}
        ,
    }, "failed:overloaded|-|502 Bad Gateway: Provider returned error");
    try Rig.expectFailure(test_options, &.{
        .status = @fromBackingInt(529),
        .retry_after_ms = null,
        .body = "{\"error\":{\"message\":\"Provider returned error\",\"code\":529," ++
            "\"metadata\":{\"raw\":\"{\\\"type\\\":\\\"error\\\"," ++
            "\\\"error\\\":{\\\"type\\\":\\\"overloaded_error\\\"," ++
            "\\\"message\\\":\\\"Overloaded\\\"}}\",\"provider_name\":\"Anthropic\"}}}",
    }, "failed:overloaded|-|529: Overloaded");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body =
        \\{"error":{"message":"Provider returned error","metadata":{"raw":{"error":{"code":429,
        \\"message":"Resource exhausted"}}}}}
        ,
    }, "failed:rate_limited|-|429 Too Many Requests: Resource exhausted");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body =
        \\{"error":{"message":"Provider returned error",
        \\"metadata":{"raw":"{\"status\":\"RESOURCE_EXHAUSTED\"}"}}}
        ,
    }, "failed:rate_limited|-|429 Too Many Requests: {\"status\":\"RESOURCE_EXHAUSTED\"}");
}

test "a spent plan names the plan and the wait, and a head hint wins over the body" {
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body =
        \\{"error":{"type":"usage_limit_reached","message":"The usage limit has been reached",
        \\"plan_type":"plus","resets_at":1787303122,"eligible_promo":null,
        \\"resets_in_seconds":321378}}
        ,
    }, "failed:quota_exhausted|321378000|429 Too Many Requests: " ++
        "The Plus plan reached its usage limit. It resets in 3 days 17 hours.");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = null,
        .body =
        \\{"error":{"type":"usage_limit_reached"}}
        ,
    }, "failed:quota_exhausted|-|429 Too Many Requests: " ++
        "The subscription reached its usage limit.");
    try Rig.expectFailure(test_options, &.{
        .status = .too_many_requests,
        .retry_after_ms = 7000,
        .body =
        \\{"error":{"type":"usage_limit_reached","resets_in_seconds":600}}
        ,
    }, "failed:quota_exhausted|7000|429 Too Many Requests: " ++
        "The subscription reached its usage limit. It resets in 10 minutes.");
}

test "the wait before a reset reads in at most two units" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqualStrings("less than a minute", try resetText(allocator, 30));
    try std.testing.expectEqualStrings("1 minute", try resetText(allocator, 60));
    try std.testing.expectEqualStrings("59 minutes", try resetText(allocator, 3599));
    try std.testing.expectEqualStrings("1 hour", try resetText(allocator, 3600));
    try std.testing.expectEqualStrings("1 hour 1 minute", try resetText(allocator, 3660));
    try std.testing.expectEqualStrings("2 hours 30 minutes", try resetText(allocator, 9000));
    try std.testing.expectEqualStrings("1 day", try resetText(allocator, 86400));
    try std.testing.expectEqualStrings("1 day 1 hour", try resetText(allocator, 90000));
}

test "a malformed line and an unknown frame are filler, a structural frame is progress" {
    var rig: Rig = undefined;
    rig.init(test_options);
    defer rig.deinit();
    try std.testing.expectEqual(Dialect.Decoded.ignored, try rig.frames.decode(
        \\{"type":"response.output_text.del
    ));
    try std.testing.expectEqual(Dialect.Decoded.ignored, try rig.frames.decode("not json at all"));
    try std.testing.expectEqual(Dialect.Decoded.ignored, try rig.frames.decode(
        \\{"type":"surprise.new.event"}
    ));
    try std.testing.expectEqual(Dialect.Decoded.ignored, try rig.frames.decode(
        \\{"note":"no type here"}
    ));
    try std.testing.expectEqual(Dialect.Decoded.ignored, try rig.frames.decode("42"));
    try std.testing.expectEqual(Dialect.Decoded.progress, try rig.frames.decode(
        \\{"type":"response.in_progress","response":{}}
    ));
    try std.testing.expectEqual(Dialect.Decoded.done, try rig.frames.decode("[DONE]"));
    try rig.frames.expect("");
}

test "the head quota reads the Codex windows" {
    const both = [_]std.http.Header{
        .{ .name = "x-codex-primary-used-percent", .value = "11.5" },
        .{ .name = "x-codex-primary-window-minutes", .value = "300" },
        .{ .name = "x-codex-primary-reset-after-seconds", .value = "9000" },
        .{ .name = "x-codex-secondary-used-percent", .value = "74" },
        .{ .name = "x-codex-secondary-window-minutes", .value = "10080" },
        .{ .name = "x-codex-secondary-reset-after-seconds", .value = "580769" },
    };
    const quota_both = parseQuota(&both).?;
    try std.testing.expectEqual(@as(f64, 11.5), quota_both.primary.?.used_percent);
    try std.testing.expectEqual(@as(?u32, 300), quota_both.primary.?.window_minutes);
    try std.testing.expectEqual(@as(?u64, 9000), quota_both.primary.?.reset_seconds);
    try std.testing.expectEqual(@as(f64, 74), quota_both.secondary.?.used_percent);
    try std.testing.expectEqual(@as(?u32, 10080), quota_both.secondary.?.window_minutes);
    try std.testing.expectEqual(@as(?u64, 580_769), quota_both.secondary.?.reset_seconds);

    const weekly_primary = [_]std.http.Header{
        .{ .name = "x-codex-primary-used-percent", .value = "4" },
        .{ .name = "x-codex-primary-window-minutes", .value = "10080" },
        .{ .name = "x-codex-primary-reset-after-seconds", .value = "596187" },
    };
    const empty_secondary = [_]std.http.Header{
        .{ .name = "x-codex-secondary-used-percent", .value = "0" },
        .{ .name = "x-codex-secondary-window-minutes", .value = "0" },
        .{ .name = "x-codex-secondary-reset-after-seconds", .value = "0" },
    };
    const slots = parseQuota(&(weekly_primary ++ empty_secondary)).?;
    try std.testing.expectEqual(@as(?u32, 10080), slots.primary.?.window_minutes);
    try std.testing.expectEqual(@as(?u64, 596_187), slots.primary.?.reset_seconds);
    try std.testing.expect(slots.secondary == null);
    try std.testing.expect(parseQuota(&empty_secondary) == null);

    const weekly = [_]std.http.Header{
        .{ .name = "X-Codex-Secondary-Used-Percent", .value = " 0 " },
        .{ .name = "x-codex-secondary-window-minutes", .value = "10080" },
    };
    const weekly_quota = parseQuota(&weekly).?;
    try std.testing.expect(weekly_quota.primary == null);
    try std.testing.expectEqual(@as(f64, 0), weekly_quota.secondary.?.used_percent);

    const partial = parseQuota(&.{.{ .name = "x-codex-primary-used-percent", .value = "5" }}).?;
    try std.testing.expectEqual(@as(f64, 5), partial.primary.?.used_percent);
    try std.testing.expectEqual(@as(?u32, null), partial.primary.?.window_minutes);

    try std.testing.expect(parseQuota(&.{}) == null);
    try std.testing.expect(parseQuota(&.{
        .{ .name = "x-ratelimit-limit-requests", .value = "8300" },
        .{ .name = "x-ratelimit-remaining-tokens", .value = "53000000" },
    }) == null);
}

test "quota percentages and resets reject values that are no measurement" {
    try std.testing.expectEqual(@as(?f64, 0), parseQuotaPercent("0"));
    try std.testing.expectEqual(@as(?f64, 100), parseQuotaPercent("100"));
    try std.testing.expectEqual(@as(?f64, 100), parseQuotaPercent("100.1"));
    try std.testing.expect(parseQuotaPercent("nan") == null);
    try std.testing.expect(parseQuotaPercent("inf") == null);
    try std.testing.expect(parseQuotaPercent("-inf") == null);
    try std.testing.expect(parseQuotaPercent("-0.1") == null);
    try std.testing.expect(parseQuotaPercent("not-a-number") == null);

    try std.testing.expectEqual(@as(?u64, 580_769), parseResetSeconds("580769"));
    try std.testing.expectEqual(@as(?u64, 1), parseResetSeconds("1"));
    try std.testing.expect(parseResetSeconds("0") == null);
    try std.testing.expect(parseResetSeconds("") == null);
    try std.testing.expect(parseResetSeconds("-5") == null);
    try std.testing.expect(parseResetSeconds("soon") == null);
}

test "decoding frees its state at every allocation-failure point" {
    try Rig.checkDecodeAllocationFailures(test_options, &.{
        \\{"type":"response.reasoning_text.delta","output_index":0,"item_id":"rs_1","delta":"hmm"}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","output_index":1,
        \\"delta":"{"}
        ,
        \\{"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"call_1","name":"read"}}
        ,
        \\{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{}"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"reasoning","id":"rs_1",
        \\"summary":[{"type":"summary_text","text":"hmm"}],"encrypted_content":"enc"}}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_1",
        \\"content":[{"type":"output_text","text":"one"}]}}
        ,
        \\{"type":"response.output_text.delta","item_id":"msg_2","output_index":2,"delta":"t"}
        ,
        \\{"type":"response.output_item.done","item":{"type":"message","id":"msg_2",
        \\"content":[{"type":"output_text","text":"two"}]}}
        ,
        \\{"type":"response.completed","response":{"model":"m","output":[{"type":"message",
        \\"id":"msg_1","content":[{"type":"output_text","text":"one"}]},{"type":"message",
        \\"id":"msg_2","content":[{"type":"output_text","text":"two"}]}]}}
        ,
    });
}

const chatgpt_options: Options = .{
    .account = "openai-chatgpt",
    .endpoint = "https://api.openai.com/v1/responses",
    .switches = .{ .chatgpt = true },
};

test "ChatGPT replays calls from any account but only its own encrypted proofs" {
    const items = [_]core.Conversation.Item{
        try proofItem("openai-codex", &.{ .id = "rs_old", .encrypted_content = "foreign" }),
        .{ .tool_call = .{ .id = "prior", .name = "read", .arguments = "{}" } },
        .{ .tool_result = .{ .call_id = "prior", .output = .{ .content = "old" } } },
        try proofItem("openai-chatgpt", &.{ .id = "rs_new", .encrypted_content = "local" }),
    };
    defer freeProofs(&items);
    var request = testRequest(&items, null);
    request.tools = &testing.tools;
    const parsed = try Rig.body(chatgpt_options, &request);
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expect(root.get("stream").?.bool and !root.get("store").?.bool);
    try std.testing.expectEqualStrings("be terse", root.get("instructions").?.string);
    try std.testing.expect(!root.contains("previous_response_id"));
    const tools = root.get("tools").?.array.items;
    try std.testing.expectEqual(1, tools.len);
    const namespace = tools[0].object;
    try std.testing.expectEqualStrings("namespace", namespace.get("type").?.string);
    try std.testing.expectEqualStrings("drinky", namespace.get("name").?.string);
    try std.testing.expect(namespace.get("description").?.string.len > 0);
    const tool = namespace.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("function", tool.get("type").?.string);
    try std.testing.expectEqualStrings("read", tool.get("name").?.string);
    try std.testing.expect(tool.contains("parameters") and !tool.contains("defer_loading"));
    const input = root.get("input").?.array.items;
    try std.testing.expectEqual(3, input.len);
    try std.testing.expectEqualStrings("drinky", input[0].object.get("namespace").?.string);
    try std.testing.expectEqualStrings("read", input[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("prior", input[0].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("prior", input[1].object.get("call_id").?.string);
    try std.testing.expect(!input[1].object.contains("namespace"));
    try std.testing.expectEqualStrings("local", input[2].object.get("encrypted_content").?.string);
}

test "ChatGPT refuses a function outside the declared namespace" {
    for ([_][]const u8{ "", "\"namespace\":\"foreign\",", "\"namespace\":null," }) |field| {
        var rig: Rig = undefined;
        rig.init(chatgpt_options);
        defer rig.deinit();
        const done = try std.testing.allocator.print(
            "{{\"type\":\"response.output_item.done\",\"item\":{{\"type\":\"function_call\"," ++
                "{s}\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read\"," ++
                "\"arguments\":\"{{}}\"}}}}",
            .{field},
        );
        defer std.testing.allocator.free(done);
        try rig.frames.feed(&.{ done, "{\"type\":\"response.completed\",\"response\":{}}" });
        try rig.frames.expect(
            "failed:unsupported_reply|-|The reply holds content that Drinky cannot keep.\n",
        );
    }
}

test "ChatGPT describes a plan limit with or without a message before and during a stream" {
    const fallback = "The Pro plan reached its usage limit. It resets in 10 minutes.";
    const cases = [_]struct { field: []const u8, text: []const u8 }{
        .{ .field = "", .text = fallback },
        .{
            .field = "\"message\":\"Limit reached\",",
            .text = "Limit reached [plan_type: pro, resets_in_seconds: 600]",
        },
        .{ .field = "\"message\":\"\",", .text = fallback },
    };
    inline for (cases) |case| {
        const payload = "{\"error\":{\"type\":\"usage_limit_reached\"," ++ case.field ++
            "\"plan_type\":\"pro\",\"resets_in_seconds\":600}}";
        const prefix = "failed:quota_exhausted|600000|";
        try Rig.expectFailure(chatgpt_options, &.{
            .status = .too_many_requests,
            .retry_after_ms = null,
            .body = payload,
        }, prefix ++ "429 Too Many Requests: " ++ case.text);
        var rig: Rig = undefined;
        rig.init(chatgpt_options);
        defer rig.deinit();
        try rig.frames.feed(&.{"{\"type\":\"response.failed\",\"response\":" ++ payload ++ "}"});
        try rig.frames.expect(prefix ++ case.text ++ "\n");
    }
}

test "ChatGPT distinguishes a usage limit from temporary failures before and during a stream" {
    const cases = [_]struct { code: []const u8, status: std.http.Status, reason: []const u8 }{
        .{
            .code = "subscription_sharing_usage_limit_exceeded",
            .status = .too_many_requests,
            .reason = "usage_limit_reached",
        },
        .{
            .code = "subscription_sharing_user_unavailable",
            .status = .service_unavailable,
            .reason = "account_unavailable",
        },
        .{
            .code = "subscription_sharing_usage_unavailable",
            .status = .service_unavailable,
            .reason = "usage_unavailable",
        },
    };
    inline for (cases) |case| {
        const payload = "{\"error\":{\"code\":\"" ++ case.code ++ "\",\"message\":\"plan\"}}";
        const prefix = "failed:" ++ case.reason ++ "|-|";
        const status = comptime std.fmt.comptimePrint("{d} {s}", .{
            @backingInt(case.status), case.status.phrase().?,
        });
        try Rig.expectFailure(chatgpt_options, &.{
            .status = case.status,
            .retry_after_ms = null,
            .body = payload,
        }, prefix ++ status ++ ": plan [code: " ++ case.code ++ "]");
        var rig: Rig = undefined;
        rig.init(chatgpt_options);
        defer rig.deinit();
        try rig.frames.feed(&.{"{\"type\":\"response.failed\",\"response\":" ++ payload ++ "}"});
        try rig.frames.expect(prefix ++ "plan [code: " ++ case.code ++ "]\n");
    }
}
