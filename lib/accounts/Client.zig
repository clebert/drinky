const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const deepseek = @import("deepseek/root.zig");
const net = @import("net.zig");
const openrouter = @import("openrouter/root.zig");
const Servers = @import("Servers.zig");
const testing = @import("testing.zig");
const xai = @import("xai/root.zig");

const Client = @This();

gpa: std.mem.Allocator,
io: std.Io,
account: *const Account,
words: std.heap.ArenaAllocator,
routes: []Route,
active: ?*Route,
transport: ?providers.Transport,
held: ?core.Provider.Event,
served: std.ArrayList(u8),

pub const Options = struct {
    account: *const Account,
    access: Access,
    timeouts: providers.Transport.Timeouts = .{},
    codex_account_id: []const u8 = "",
    project: []const u8 = "",
    location: providers.Gemini.Location = .global,
    transport: ?providers.Transport = null,
};

pub const Access = union(enum) {
    credential: providers.Credential,
    servers: []const Server,
};

pub const Server = struct {
    name: []const u8,
    base_url: []const u8,
    efforts: providers.Responses.Efforts,
    credential: providers.Credential,
};

const Route = struct {
    server: ?[]const u8,
    credential: providers.Credential,
    dialect: Dialect,
    http: providers.Http,
    inner: providers.Provider,
};

const Dialect = union(enum) {
    responses: providers.Responses,
    messages: providers.Messages,
    gemini: providers.Gemini,

    fn dialect(self: *Dialect) providers.Dialect {
        return switch (self.*) {
            inline else => |*state| state.dialect(),
        };
    }

    fn deinit(self: *Dialect) void {
        switch (self.*) {
            inline else => |*state| state.deinit(),
        }
    }
};

const unknown_server_message = "The config names no server for the model.";

const vtable: core.Provider.VTable = .{ .open = open, .next = next, .close = close };

pub fn init(
    self: *Client,
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) error{OutOfMemory}!void {
    self.* = .{
        .gpa = gpa,
        .io = io,
        .account = options.account,
        .words = .init(gpa),
        .routes = &.{},
        .active = null,
        .transport = options.transport,
        .held = null,
        .served = .empty,
    };
    errdefer self.words.deinit();
    const arena = self.words.allocator();
    switch (options.access) {
        .credential => |credential| {
            const routes = try arena.alloc(Route, 1);
            try self.initRoute(&routes[0], options, &.{ .credential = credential });
            self.routes = routes;
        },
        .servers => |servers| {
            const routes = try arena.alloc(Route, servers.len);
            var ready: usize = 0;
            errdefer for (routes[0..ready]) |*route| deinitRoute(route);
            for (routes, servers) |*route, *server| {
                try self.initRoute(route, options, &.{
                    .credential = server.credential,
                    .server = server,
                });
                ready += 1;
            }
            self.routes = routes;
        },
    }
}

fn initRoute(
    self: *Client,
    route: *Route,
    options: *const Options,
    source: *const struct { credential: providers.Credential, server: ?*const Server = null },
) error{OutOfMemory}!void {
    const account = self.account;
    const arena = self.words.allocator();
    const name = if (source.server) |server| try arena.dupe(u8, server.name) else null;
    const dialect: Dialect = switch (account.dialect) {
        .responses => |responses| responses: {
            var efforts = providers.Responses.effort_names;
            const base_url = switch (responses.base_url) {
                .fixed => |url| url,
                .configured => configured: {
                    const server = source.server.?;
                    for (std.enums.values(core.Provider.Effort)) |level| {
                        efforts.set(level, try arena.dupe(u8, server.efforts.get(level)));
                    }
                    break :configured server.base_url;
                },
            };
            const endpoint = try arena.print("{s}/responses", .{base_url});
            const codex_account_id = if (responses.codex)
                try arena.dupe(u8, options.codex_account_id)
            else
                "";
            break :responses .{ .responses = .init(self.gpa, .{
                .account = account.id,
                .endpoint = endpoint,
                .codex_account_id = codex_account_id,
                .switches = responses.switches,
                .efforts = efforts,
            }) };
        },
        .messages => |messages| .{ .messages = .init(self.gpa, .{
            .account = account.id,
            .endpoint = try arena.print("{s}/messages", .{messages.base_url}),
            .identity = messages.identity,
            .switches = messages.switches,
        }) },
        .gemini => .{ .gemini = .init(self.gpa, .{
            .account = account.id,
            .project = options.project,
            .location = options.location,
        }) },
    };
    route.* = .{
        .server = name,
        .credential = source.credential,
        .dialect = dialect,
        .http = .init(self.gpa, self.io),
        .inner = undefined,
    };
    route.inner = .init(self.gpa, self.io, &.{
        .dialect = route.dialect.dialect(),
        .transport = self.transport orelse route.http.transport(),
        .credential = source.credential,
        .timeouts = options.timeouts,
    });
}

fn deinitRoute(route: *Route) void {
    route.inner.deinit();
    route.http.deinit();
    route.dialect.deinit();
}

pub fn deinit(self: *Client) void {
    for (self.routes) |*route| deinitRoute(route);
    self.served.deinit(self.gpa);
    self.words.deinit();
}

pub fn provider(self: *Client) core.Provider {
    return .{ .ptr = self, .vtable = &vtable };
}

fn open(ptr: *anyopaque, request: *const core.Provider.Request) core.Provider.Error!void {
    const self: *Client = @ptrCast(@alignCast(ptr));
    self.held = null;
    self.active = null;
    if (self.routes.len == 1 and self.routes[0].server == null) {
        self.active = &self.routes[0];
        return self.routes[0].inner.provider().open(request);
    }
    const server = Servers.serverOf(request.model) orelse return self.refuseRoute();
    for (self.routes) |*route| {
        if (!std.mem.eql(u8, route.server.?, server)) continue;
        self.active = route;
        var routed = request.*;
        routed.model = request.model[server.len + 1 ..];
        return route.inner.provider().open(&routed);
    }
    self.refuseRoute();
}

fn refuseRoute(self: *Client) void {
    self.held = .{ .failed = .{ .reason = .invalid_request, .message = unknown_server_message } };
}

fn next(ptr: *anyopaque) core.Provider.Error!?core.Provider.Event {
    const self: *Client = @ptrCast(@alignCast(ptr));
    if (self.held) |event| {
        self.held = null;
        return event;
    }
    const route = self.active orelse return null;
    const event = (try route.inner.provider().next()) orelse return null;
    if (event != .stopped) return event;
    const stopped: core.Provider.Event = .{ .stopped = try self.serve(route, &event.stopped) };
    const report = (try self.usage(route)) orelse return stopped;
    self.held = stopped;
    return report;
}

fn close(ptr: *anyopaque) void {
    const self: *Client = @ptrCast(@alignCast(ptr));
    self.held = null;
    const route = self.active orelse return;
    self.active = null;
    route.inner.provider().close();
}

fn serve(
    self: *Client,
    route: *const Route,
    stop: *const core.Provider.Stop,
) error{OutOfMemory}!core.Provider.Stop {
    const server = route.server orelse return stop.*;
    if (stop.model.len == 0) return stop.*;
    self.served.clearRetainingCapacity();
    try self.served.print(self.gpa, "{s}/{s}", .{ server, stop.model });
    return .{ .reason = stop.reason, .model = self.served.items };
}

fn usage(self: *Client, route: *const Route) core.Provider.Error!?core.Provider.Event {
    const url = switch (self.account.usage) {
        .none, .head => return null,
        .xai_billing, .openrouter_credits, .deepseek_balance => |url| url,
    };
    const token = (try settle(route.credential.token(self.gpa))) orelse return null;
    defer self.gpa.free(token);
    const body = (try settle(net.getJson(self.gpa, self.io, self.transport, &.{
        .url = url,
        .bearer = token,
    }))) orelse return null;
    defer self.gpa.free(body);
    return switch (self.account.usage) {
        .xai_billing => try quotaEvent(xai.quota.parse(
            self.gpa,
            body,
            std.Io.Timestamp.now(self.io, .real).toMilliseconds(),
        )),
        .openrouter_credits => try creditsEvent(openrouter.credits.parse(self.gpa, body)),
        .deepseek_balance => try creditsEvent(deepseek.balance.parse(self.gpa, body)),
        .none, .head => unreachable,
    };
}

fn quotaEvent(
    parsed: error{OutOfMemory}!?core.Provider.Quota,
) error{OutOfMemory}!?core.Provider.Event {
    const quota = try parsed orelse return null;
    return .{ .quota = quota };
}

fn creditsEvent(
    parsed: error{OutOfMemory}!?core.Provider.Credits,
) error{OutOfMemory}!?core.Provider.Event {
    const credits = try parsed orelse return null;
    return .{ .credits = credits };
}

fn settle(fetched: anytype) core.Provider.Error!@typeInfo(@TypeOf(fetched)).error_union.payload {
    return fetched catch |err| switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

test "a client of a usage source reports the pool before the stop, and a failed read reports none" {
    const gpa = std.testing.allocator;
    const account = &Account.table[testing.deepseek_api_key];
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = "{\"balance_infos\":[{\"currency\":\"USD\",\"total_balance\":\"7.14\"}]}" },
            .{ .body = providers.testing.reply_stream },
            .{ .status = .internal_server_error },
        },
    };
    defer transport.deinit();
    var credential: providers.testing.FakeCredential = .{ .tokens = &.{"sk-deepseek"} };
    var client: Client = undefined;
    try client.init(gpa, std.testing.io, &.{
        .account = account,
        .access = .{ .credential = credential.credential() },
        .transport = transport.transport(),
    });
    defer client.deinit();

    const first = try traceReply(gpa, &client);
    defer gpa.free(first);
    try std.testing.expectEqualStrings(
        \\text:done
        \\message:done
        \\usage:10/2/0/0
        \\credits:7.14/0
        \\stopped:complete|
        \\
    , first);
    try std.testing.expect(std.mem.find(
        u8,
        transport.requests.items[0],
        "POST https://api.deepseek.com/v1/responses\n",
    ) != null);
    try std.testing.expectEqualStrings(
        "GET https://api.deepseek.com/user/balance\nauthorization: Bearer sk-deepseek\n" ++
            "accept: application/json\n\n",
        transport.requests.items[1],
    );

    const second = try traceReply(gpa, &client);
    defer gpa.free(second);
    try std.testing.expectEqualStrings(
        \\text:done
        \\message:done
        \\usage:10/2/0/0
        \\stopped:complete|
        \\
    , second);
}

const HeldCredential = struct {
    io: std.Io,
    calls: u32 = 0,
    reached: std.Io.Event = .unset,
    canceled: bool = false,

    const token_vtable: providers.Credential.VTable = .{ .token = token, .renew = renew };

    fn credential(self: *HeldCredential) providers.Credential {
        return .{ .ptr = self, .vtable = &token_vtable };
    }

    fn token(ptr: *anyopaque, gpa: std.mem.Allocator) providers.Credential.Error!?[]const u8 {
        const self: *HeldCredential = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        if (self.calls == 1) return try gpa.dupe(u8, "sk-deepseek");
        self.reached.set(self.io);
        var never: std.Io.Event = .unset;
        never.wait(self.io) catch |err| {
            self.canceled = true;
            return err;
        };
        unreachable;
    }

    fn renew(ptr: *anyopaque) providers.Credential.Error!bool {
        _ = ptr;
        return false;
    }
};

fn traceReply(gpa: std.mem.Allocator, client: *Client) providers.testing.TraceError![]u8 {
    return providers.testing.trace(gpa, client.provider(), &providers.testing.empty_request);
}

test "a cancel during the usage read ends the reply without its stop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    };
    defer transport.deinit();
    var credential: HeldCredential = .{ .io = io };
    var client: Client = undefined;
    try client.init(gpa, io, &.{
        .account = &Account.table[testing.deepseek_api_key],
        .access = .{ .credential = credential.credential() },
        .transport = transport.transport(),
    });
    defer client.deinit();

    var reading = try io.concurrent(traceReply, .{ gpa, &client });
    try credential.reached.wait(io);
    const text = reading.cancel(io) catch |err| {
        try std.testing.expectEqual(error.Canceled, err);
        try std.testing.expect(credential.canceled);
        try std.testing.expectEqual(@as(u32, 2), credential.calls);
        return;
    };
    gpa.free(text);
    return error.TestExpectedCanceled;
}

test "a client without a usage source passes the stream through" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    };
    defer transport.deinit();
    var credential: providers.testing.FakeCredential = .{ .tokens = &.{"sk-openai"} };
    var client: Client = undefined;
    try client.init(gpa, std.testing.io, &.{
        .account = &Account.table[testing.openai_api_key],
        .access = .{ .credential = credential.credential() },
        .transport = transport.transport(),
    });
    defer client.deinit();

    const actual = try traceReply(gpa, &client);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(
        \\text:done
        \\message:done
        \\usage:10/2/0/0
        \\stopped:complete|
        \\
    , actual);
    try std.testing.expect(std.mem.find(
        u8,
        transport.requests.items[0],
        "POST https://api.openai.com/v1/responses\n",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        transport.requests.items[0],
        "authorization: Bearer sk-openai\n",
    ) != null);
}

test "a Thinking Machines client posts its key to Tinker and keeps unsigned thinking" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = tinker_stream }},
    };
    defer transport.deinit();
    var credential: providers.testing.FakeCredential = .{ .tokens = &.{"tml-key"} };
    var client: Client = undefined;
    try client.init(gpa, std.testing.io, &.{
        .account = &Account.table[testing.thinkingmachines_api_key],
        .access = .{ .credential = credential.credential() },
        .transport = transport.transport(),
    });
    defer client.deinit();

    const actual = try traceReply(gpa, &client);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(
        \\usage:0/0/0/0
        \\reasoning_started
        \\reasoning:hmm
        \\proof:thinkingmachines-api-key:{"thinking":"hmm","signature":"","redacted":""}
        \\text:done
        \\message:done
        \\usage:0/3/2/5
        \\stopped:complete|
        \\
    , actual);
    try std.testing.expect(std.mem.startsWith(
        u8,
        transport.requests.items[0],
        "POST https://tinker.thinkingmachines.dev/services/tinker-prod/anthropic/api/v1/" ++
            "messages\ncontent-type: application/json\nx-api-key: tml-key\n",
    ));
}

test "a server client routes by the server of the model and names the served model with it" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{ .{ .body = llama_stream }, .{ .body = providers.testing.reply_stream } },
    };
    defer transport.deinit();
    var llama_key: providers.testing.FakeCredential = .{ .tokens = &.{"none"} };
    var mlx_key: providers.testing.FakeCredential = .{ .tokens = &.{"sk-mlx"} };
    var words = providers.Responses.effort_names;
    words.set(.max, "xhigh");
    var client: Client = undefined;
    try client.init(gpa, std.testing.io, &.{
        .account = &Account.table[testing.server_key],
        .access = .{ .servers = &.{
            .{
                .name = "llama",
                .base_url = "http://studio.tailnet.ts.net:8080/v1",
                .efforts = words,
                .credential = llama_key.credential(),
            },
            .{
                .name = "mlx",
                .base_url = "http://studio.tailnet.ts.net:8000/v1",
                .efforts = providers.Responses.effort_names,
                .credential = mlx_key.credential(),
            },
        } },
        .transport = transport.transport(),
    });
    defer client.deinit();

    var request = providers.testing.empty_request;
    request.model = "llama/qwen4";
    request.effort = .max;
    const actual = try providers.testing.trace(gpa, client.provider(), &request);
    defer gpa.free(actual);
    try std.testing.expectEqualStrings(
        \\reasoning_started
        \\reasoning:Go.
        \\tool_call_started:read
        \\tool_call_arguments:{"path":"notes.txt"}
        \\proof:server-key:{"id":"rs_1","text":"","encrypted_content":"","raw_text":"Go."}
        \\tool_call:call_1|read|{"path":"notes.txt"}
        \\usage:4/47/219/0
        \\stopped:complete|llama/qwen4
        \\
    , actual);
    const sent = transport.requests.items[0];
    try std.testing.expect(std.mem.startsWith(
        u8,
        sent,
        "POST http://studio.tailnet.ts.net:8080/v1/responses\n",
    ));
    try std.testing.expect(std.mem.find(u8, sent, "authorization: Bearer none\n") != null);
    try std.testing.expect(std.mem.find(u8, sent, "\"model\":\"qwen4\"") != null);
    try std.testing.expect(std.mem.find(u8, sent, "\"effort\":\"xhigh\"") != null);
    try std.testing.expect(std.mem.find(u8, sent, "\"include\"") == null);

    request.model = "mlx/mlx-community/gemma";
    request.effort = .max;
    const second = try providers.testing.trace(gpa, client.provider(), &request);
    defer gpa.free(second);
    const routed = transport.requests.items[1];
    try std.testing.expect(std.mem.startsWith(
        u8,
        routed,
        "POST http://studio.tailnet.ts.net:8000/v1/responses\n",
    ));
    try std.testing.expect(std.mem.find(u8, routed, "authorization: Bearer sk-mlx\n") != null);
    try std.testing.expect(std.mem.find(u8, routed, "\"model\":\"mlx-community/gemma\"") != null);
    try std.testing.expect(std.mem.find(u8, routed, "\"effort\":\"max\"") != null);

    request.model = "gone/qwen4";
    const refused = try providers.testing.trace(gpa, client.provider(), &request);
    defer gpa.free(refused);
    try std.testing.expect(std.mem.startsWith(u8, refused, "failed:invalid_request"));
    try std.testing.expectEqual(@as(usize, 2), transport.requests.items.len);
}

const llama_stream = stream: {
    @setEvalBranchQuota(4096);
    break :stream frame(
        \\{"type":"response.created","response":{"id":"resp_1","object":"response",
        \\"status":"in_progress"}}
    ) ++ frame(
        \\{"type":"response.output_item.added","output_index":0,"item":{"id":"rs_1","summary":[],
        \\"type":"reasoning","content":[],"encrypted_content":"","status":"in_progress"}}
    ) ++ frame(
        \\{"type":"response.reasoning_text.delta","output_index":0,"content_index":0,
        \\"delta":"Go.","item_id":"rs_1"}
    ) ++ frame(
        \\{"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1","arguments":"",
        \\"call_id":"call_1","name":"read","type":"function_call","status":"in_progress"}}
    ) ++ frame(
        \\{"type":"response.function_call_arguments.delta","delta":"{\"path\":\"notes.txt\"}",
        \\"item_id":"fc_1","output_index":1}
    ) ++ frame(
        \\{"type":"response.output_item.done","output_index":0,"item":{"id":"rs_1","summary":[],
        \\"type":"reasoning","content":[{"text":"Go.","type":"reasoning_text"}],
        \\"encrypted_content":""}}
    ) ++ frame(
        \\{"type":"response.output_item.done","output_index":1,"item":{"id":"fc_1",
        \\"type":"function_call","status":"completed","arguments":"{\"path\":\"notes.txt\"}",
        \\"call_id":"call_1","name":"read"}}
    ) ++ frame(
        \\{"type":"response.completed","response":{"id":"resp_1","object":"response",
        \\"status":"completed","model":"qwen4","output":[{"id":"rs_1","summary":[],
        \\"type":"reasoning","content":[{"text":"Go.","type":"reasoning_text"}],
        \\"encrypted_content":""},{"id":"fc_1","type":"function_call","status":"completed",
        \\"arguments":"{\"path\":\"notes.txt\"}","call_id":"call_1","name":"read"}],
        \\"usage":{"input_tokens":223,"output_tokens":47,"total_tokens":270,
        \\"input_tokens_details":{"cached_tokens":219}}}}
    );
};

const tinker_stream = frame(
    \\{"type":"message_start","message":{"usage":{"input_tokens":0,"output_tokens":0}}}
) ++ frame(
    \\{"type":"content_block_start","index":0,"content_block":{"type":"thinking",
    \\"thinking":"","signature":""}}
) ++ frame(
    \\{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta",
    \\"thinking":"hmm"}}
) ++ frame(
    \\{"type":"content_block_stop","index":0}
) ++ frame(
    \\{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}
) ++ frame(
    \\{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"done"}}
) ++ frame(
    \\{"type":"content_block_stop","index":1}
) ++ frame(
    \\{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"input_tokens":0,
    \\"output_tokens":3,"cache_creation_input_tokens":5,"cache_read_input_tokens":2}}
) ++ frame(
    \\{"type":"message_stop"}
);

fn frame(comptime payload: []const u8) []const u8 {
    return "data: " ++ providers.testing.oneLine(payload) ++ "\n\n";
}

test "a Codex client names the account in its header and a Gemini client its project" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{ .{ .body = "data: [DONE]\n\n" }, .{ .body = "" } },
    };
    defer transport.deinit();
    var credential: providers.testing.FakeCredential = .{ .tokens = &.{"token"} };

    var codex: Client = undefined;
    try codex.init(gpa, std.testing.io, &.{
        .account = &Account.table[testing.openai_plan],
        .access = .{ .credential = credential.credential() },
        .codex_account_id = "account-1",
        .transport = transport.transport(),
    });
    defer codex.deinit();
    const codex_trace = try traceReply(gpa, &codex);
    defer gpa.free(codex_trace);
    try std.testing.expect(std.mem.startsWith(
        u8,
        transport.requests.items[0],
        "POST https://chatgpt.com/backend-api/codex/responses\n",
    ));
    try std.testing.expect(std.mem.find(
        u8,
        transport.requests.items[0],
        "chatgpt-account-id: account-1\n",
    ) != null);

    var gemini: Client = undefined;
    try gemini.init(gpa, std.testing.io, &.{
        .account = &Account.table[testing.google_cloud_key],
        .access = .{ .credential = credential.credential() },
        .project = "my-project",
        .location = .eu,
        .transport = transport.transport(),
    });
    defer gemini.deinit();
    const gemini_trace = try traceReply(gpa, &gemini);
    defer gpa.free(gemini_trace);
    try std.testing.expect(std.mem.startsWith(
        u8,
        transport.requests.items[1],
        "POST https://aiplatform.eu.rep.googleapis.com/v1/projects/my-project/locations/eu/" ++
            "publishers/google/models/model-a:streamGenerateContent?alt=sse\n",
    ));
}
