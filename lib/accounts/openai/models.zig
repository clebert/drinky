const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json = @import("../json.zig");
const Model = @import("../Model.zig");
const net = @import("../net.zig");
const paging = @import("../paging.zig");

const client_version = "99.0.0";
const codex_endpoint = "https://chatgpt.com/backend-api/codex/models?client_version=" ++
    client_version;
const body_bytes_max = 4 * 1024 * 1024;

const Subscription = struct {
    token: []const u8,
    route: union(enum) { codex: ?[]const u8, chatgpt: []const u8 },
};

pub fn fetchSubscription(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    deadline: *const core.timeout.Deadline,
    subscription: *const Subscription,
) paging.Error![]Model {
    return deadline.run(
        io,
        requestSubscription,
        .{ gpa, io, transport, subscription },
        releaseSubscription,
    );
}

fn requestSubscription(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    subscription: *const Subscription,
) paging.Error![]Model {
    if (!validSubscriptionCredentials(subscription))
        return error.BadModelListCredentials;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var list: providers.Transport.Request = .{
        .method = .GET,
        .url = switch (subscription.route) {
            .codex => codex_endpoint,
            .chatgpt => |base| try arena.allocator().print("{s}/models", .{base}),
        },
        .headers = &.{net.accept_json},
    };
    try providers.Responses.identify(arena.allocator(), &list, &.{
        .token = subscription.token,
        .codex_account_id = switch (subscription.route) {
            .codex => |id| id,
            .chatgpt => null,
        },
    });
    const body = try net.getBody(gpa, io, transport, &list, body_bytes_max);
    defer gpa.free(body);

    return switch (subscription.route) {
        .codex => parseSubscription(gpa, body, decodeSubscription),
        .chatgpt => parseSubscription(gpa, body, decodeListed),
    };
}

fn releaseSubscription(
    models: *const []Model,
    args: *const std.meta.ArgsTuple(@TypeOf(requestSubscription)),
) void {
    args[0].free(models.*);
}

fn validSubscriptionCredentials(subscription: *const Subscription) bool {
    if (!providers.Transport.validHeaderValue(subscription.token)) return false;
    const id = switch (subscription.route) {
        .codex => |account_id| account_id orelse return true,
        .chatgpt => return true,
    };
    return providers.Transport.validHeaderValue(id);
}

fn parseSubscription(
    gpa: std.mem.Allocator,
    body: []const u8,
    comptime decode: fn (*const std.json.Value) ?Model,
) error{ OutOfMemory, BadModelList }![]Model {
    const envelope = try json.envelope(gpa, body, &.{
        .field = "models",
        .entries_max = paging.entries_max,
    });
    defer envelope.deinit();
    return json.models(gpa, envelope.entries, decode);
}

fn decodeListed(value: *const std.json.Value) ?Model {
    const object = providers.json.object(value) orelse return null;
    if (providers.json.string(object.getPtr("visibility")) == null) return null;
    return decodeSubscription(value);
}

fn decodeSubscription(value: *const std.json.Value) ?Model {
    const object = providers.json.object(value) orelse return null;
    if (hidden(object.getPtr("visibility"))) return null;
    const slug = providers.json.string(object.getPtr("slug")) orelse return null;
    var model = Model.init(slug) catch return null;

    model.context_window = json.positive(u64, object.getPtr("max_context_window")) orelse
        json.positive(u64, object.getPtr("context_window"));

    const levels = providers.json.array(object.getPtr("supported_reasoning_levels")) orelse
        return model;
    for (levels.items) |*entry| {
        const level = providers.json.object(entry) orelse continue;
        const name = providers.json.string(level.getPtr("effort")) orelse continue;
        model.addEffort(std.meta.stringToEnum(core.Provider.Effort, name) orelse continue);
    }
    return model;
}

fn hidden(value: ?*const std.json.Value) bool {
    const visibility = providers.json.string(value) orelse return false;
    return !std.mem.eql(u8, visibility, "list");
}

test "an expired deadline refuses the list without a request" {
    const io = std.testing.io;
    var transport: providers.testing.FakeTransport = .{ .gpa = std.testing.allocator };
    defer transport.deinit();
    const expired: core.timeout.Deadline = .{ .at = std.Io.Clock.awake.now(io) };
    try std.testing.expectError(
        error.Timeout,
        fetchSubscription(std.testing.allocator, io, transport.transport(), &expired, &.{
            .token = "token",
            .route = .{ .codex = "account" },
        }),
    );
    try std.testing.expectEqual(@as(usize, 0), transport.requests.items.len);
}

const codex_sample =
    \\{ "models": [
    \\  { "slug": "gpt-5.6-sol", "display_name": "GPT-5.6-Sol", "visibility": "list",
    \\    "context_window": 272000, "max_context_window": 872000,
    \\    "default_reasoning_level": "low",
    \\    "supported_reasoning_levels": [
    \\      { "effort": "low", "description": "Fast responses" },
    \\      { "effort": "medium", "description": "Balances speed and depth" },
    \\      { "effort": "high", "description": "Greater depth" },
    \\      { "effort": "xhigh", "description": "Extra high depth" },
    \\      { "effort": "max", "description": "Maximum depth" },
    \\      { "effort": "ultra", "description": "Maximum with delegation" } ] },
    \\  { "slug": "gpt-5.4", "visibility": "list",
    \\    "context_window": null, "max_context_window": 1000000,
    \\    "supported_reasoning_levels": [ { "effort": "none" }, { "effort": "low" },
    \\                                    { "effort": "high" } ] },
    \\  { "slug": "gpt-default", "context_window": 272000 },
    \\  { "slug": "gpt-reserve", "visibility": "hide",
    \\    "context_window": 272000, "max_context_window": 872000 }
    \\] }
;

test "the Codex list asks as a client version above the minimum of every model" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = codex_sample }},
    };
    defer transport.deinit();

    const models = try fetchSubscription(
        gpa,
        std.testing.io,
        transport.transport(),
        &.unbounded,
        &.{ .token = "token", .route = .{ .codex = null } },
    );
    defer gpa.free(models);
    var lines = std.mem.splitScalar(u8, transport.requests.items[0], '\n');
    try std.testing.expectEqualStrings(
        "GET https://chatgpt.com/backend-api/codex/models?client_version=99.0.0",
        lines.first(),
    );
}

test "the Codex list sends the Codex identity and omits the account headers without one" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{ .{ .body = codex_sample }, .{ .body = codex_sample } },
    };
    defer transport.deinit();

    const named = try fetchSubscription(gpa, std.testing.io, transport.transport(), &.unbounded, &.{
        .token = "token",
        .route = .{ .codex = "account" },
    });
    defer gpa.free(named);
    try std.testing.expectEqualStrings(
        "GET " ++ codex_endpoint ++ "\nauthorization: Bearer token\nuser-agent: drinky\n" ++
            "accept: application/json\nchatgpt-account-id: account\noriginator: drinky\n\n",
        transport.requests.items[0],
    );

    const anonymous = try fetchSubscription(
        gpa,
        std.testing.io,
        transport.transport(),
        &.unbounded,
        &.{ .token = "token", .route = .{ .codex = null } },
    );
    defer gpa.free(anonymous);
    try std.testing.expectEqualStrings(
        "GET " ++ codex_endpoint ++ "\nauthorization: Bearer token\nuser-agent: drinky\n" ++
            "accept: application/json\n\n",
        transport.requests.items[1],
    );
}

test "the Codex guard accepts an absent account ID but rejects an empty header value" {
    const cases = [_]struct { subscription: Subscription, valid: bool }{
        .{ .subscription = .{ .token = "token", .route = .{ .codex = "account" } }, .valid = true },
        .{ .subscription = .{ .token = "token", .route = .{ .codex = null } }, .valid = true },
        .{ .subscription = .{ .token = "token", .route = .{ .codex = "" } }, .valid = false },
        .{ .subscription = .{ .token = "", .route = .{ .codex = "account" } }, .valid = false },
        .{
            .subscription = .{
                .token = "token\r\nx-injected: 1",
                .route = .{ .codex = "account" },
            },
            .valid = false,
        },
        .{
            .subscription = .{ .token = "token", .route = .{ .codex = "account\nx-injected: 1" } },
            .valid = false,
        },
    };
    for (&cases) |*case| {
        try std.testing.expectEqual(case.valid, validSubscriptionCredentials(&case.subscription));
    }
}

test "the Codex list prefers the maximum context window and keeps supported efforts" {
    const gpa = std.testing.allocator;
    const models = try parseSubscription(gpa, codex_sample, decodeSubscription);
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 3), models.len);
    try std.testing.expectEqualStrings("gpt-5.6-sol", models[0].name());
    try std.testing.expectEqualStrings("gpt-5.4", models[1].name());
    try std.testing.expectEqualStrings("gpt-default", models[2].name());

    try std.testing.expectEqual(@as(?u64, 872_000), models[0].context_window);
    try std.testing.expectEqual(@as(?u64, 1_000_000), models[1].context_window);
    try std.testing.expectEqual(@as(?u64, 272_000), models[2].context_window);

    const sol = models[0];
    try std.testing.expectEqual(@as(usize, 5), sol.efforts.count());
    try std.testing.expect(sol.efforts.contains(.low));
    try std.testing.expect(sol.efforts.contains(.max));
    try std.testing.expectEqual(Model.Thinking.unknown, sol.thinking);
    try std.testing.expectEqual(@as(?u32, null), sol.tokens_max);

    try std.testing.expectEqual(core.Provider.Effort.high, models[1].fold(.max).?);
    try std.testing.expectEqual(@as(usize, 2), models[1].efforts.count());
}

test "a malformed entry is skipped" {
    const gpa = std.testing.allocator;
    const models = try parseSubscription(gpa,
        \\{ "models": [ { "slug": "kept" }, { "display_name": "no slug" }, 7 ] }
    , decodeSubscription);
    defer gpa.free(models);
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("kept", models[0].name());
    try std.testing.expectEqual(@as(?u64, null), models[0].context_window);
}

test "a row that the Codex picker hides stays out of the list" {
    const gpa = std.testing.allocator;
    const models = try parseSubscription(gpa,
        \\{ "models": [ { "slug": "listed", "visibility": "list" },
        \\  { "slug": "unlisted", "visibility": "none" },
        \\  { "slug": "hidden", "visibility": "hide" }, { "slug": "unstated" } ] }
    , decodeSubscription);
    defer gpa.free(models);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("listed", models[0].name());
    try std.testing.expectEqualStrings("unstated", models[1].name());
}
