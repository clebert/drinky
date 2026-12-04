const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json = @import("../json.zig");
const Model = @import("../Model.zig");
const net = @import("../net.zig");
const paging = @import("../paging.zig");

const body_bytes_max = 4 * 1024 * 1024;

const List = struct {
    endpoint: []const u8,
    token: []const u8,
    windows: Windows = .ignored,
};

pub const Windows = enum { ignored, listed };

const window_fields = [_][]const u8{ "max_model_len", "context_length" };

pub fn fetch(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    deadline: *const core.timeout.Deadline,
    list: *const List,
) paging.Error![]Model {
    return deadline.run(io, request, .{ gpa, io, transport, list }, release);
}

fn request(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    list: *const List,
) paging.Error![]Model {
    if (!providers.Transport.validHeaderValue(list.token)) return error.BadModelListCredentials;
    const authorization = try gpa.print("Bearer {s}", .{list.token});
    defer gpa.free(authorization);

    const body = try net.getBody(gpa, io, transport, &.{
        .method = .GET,
        .url = list.endpoint,
        .authorization = authorization,
        .headers = &.{net.accept_json},
    }, body_bytes_max);
    defer gpa.free(body);

    return parse(gpa, body, list.windows);
}

fn release(models: *const []Model, args: *const std.meta.ArgsTuple(@TypeOf(request))) void {
    args[0].free(models.*);
}

fn parse(
    gpa: std.mem.Allocator,
    body: []const u8,
    windows: Windows,
) error{ OutOfMemory, BadModelList }![]Model {
    const envelope = try json.envelope(gpa, body, &.{
        .field = "data",
        .entries_max = paging.entries_max,
    });
    defer envelope.deinit();

    var models: std.ArrayList(Model) = .empty;
    errdefer models.deinit(gpa);
    for (envelope.entries) |*value| {
        const entry = providers.json.object(value) orelse continue;
        const id = providers.json.string(entry.getPtr("id")) orelse continue;
        var model = Model.init(id) catch continue;
        model.context_window = switch (windows) {
            .ignored => null,
            .listed => listedWindow(entry),
        };
        try models.append(gpa, model);
        if (providers.json.string(entry.getPtr("alias"))) |alias| {
            try appendAlias(gpa, &models, &model, alias);
        }
        const aliases = providers.json.array(entry.getPtr("aliases")) orelse continue;
        for (aliases.items) |*alias_value| {
            const alias = providers.json.string(alias_value) orelse continue;
            try appendAlias(gpa, &models, &model, alias);
        }
    }
    return models.toOwnedSlice(gpa);
}

fn appendAlias(
    gpa: std.mem.Allocator,
    models: *std.ArrayList(Model),
    served: *const Model,
    alias: []const u8,
) error{OutOfMemory}!void {
    if (served.sameName(alias)) return;
    var named = Model.init(alias) catch return;
    named.serveAs(served.name()) catch return;
    named.context_window = served.context_window;
    try models.append(gpa, named);
}

fn listedWindow(entry: *const std.json.ObjectMap) ?u64 {
    for (window_fields) |field| {
        if (json.positive(u64, entry.getPtr(field))) |tokens| return tokens;
    }
    const meta = providers.json.object(entry.getPtr("meta")) orelse return null;
    return json.positive(u64, meta.getPtr("n_ctx"));
}

test "an expired deadline refuses the list without a request" {
    const io = std.testing.io;
    var transport: providers.testing.FakeTransport = .{ .gpa = std.testing.allocator };
    defer transport.deinit();
    const expired: core.timeout.Deadline = .{ .at = std.Io.Clock.awake.now(io) };
    try std.testing.expectError(
        error.Timeout,
        fetch(std.testing.allocator, io, transport.transport(), &expired, &.{
            .endpoint = "https://api.openai.com/v1/models",
            .token = "sk-openai",
        }),
    );
    try std.testing.expectEqual(@as(usize, 0), transport.requests.items.len);
}

test parse {
    const gpa = std.testing.allocator;
    const models = try parse(gpa,
        \\{ "object": "list", "data": [
        \\  { "id": "gpt-5.6-sol", "object": "model", "created": 1, "owned_by": "openai" },
        \\  { "id": "text-embedding-3-large", "object": "model", "created": 2 },
        \\  { "id": "grok-imagine-image", "object": "model", "owned_by": "xai",
        \\    "context_length": 1024, "image_price": 200000000 },
        \\  { "id": "grok-4.20-0309-reasoning", "object": "model", "owned_by": "xai",
        \\    "aliases": ["grok-4.20", "grok-4.20-0309-reasoning", 7, "bad name"] },
        \\  { "object": "model", "created": 3 },
        \\  "not-an-object"
        \\] }
    , .ignored);
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 5), models.len);
    try std.testing.expectEqualStrings("gpt-5.6-sol", models[0].name());
    try std.testing.expectEqual(@as(?u64, null), models[0].context_window);
    try std.testing.expect(models[0].price == null);
    try std.testing.expectEqual(Model.Thinking.unknown, models[0].thinking);
    try std.testing.expect(models[0].fold(.high) == null);
    try std.testing.expectEqual(@as(?u64, null), models[2].context_window);
    try std.testing.expectEqualStrings("grok-4.20-0309-reasoning", models[3].name());
    try std.testing.expect(models[3].servedName() == null);
    try std.testing.expectEqualStrings("grok-4.20", models[4].name());
    try std.testing.expectEqualStrings("grok-4.20-0309-reasoning", models[4].servedName().?);
}

test "a server list takes the context window that the server lists, also for an alias" {
    const gpa = std.testing.allocator;
    const models = try parse(gpa,
        \\{ "object": "list", "data": [
        \\  { "id": "qwen4", "aliases": ["qwen4"], "owned_by": "llamacpp",
        \\    "meta": { "n_ctx": 1048576, "n_ctx_train": 2097152 } },
        \\  { "id": "Qwen3.8-27B-4bit", "model_type": "llm", "max_model_len": 262144 },
        \\  { "id": "deepseek-v4-flash", "context_length": 100000 },
        \\  { "id": "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M", "aliases": ["local/qwen"],
        \\    "max_model_len": 131072, "context_length": 131072 },
        \\  { "id": "gemma4:latest", "owned_by": "library" },
        \\  { "id": "empty", "max_model_len": 0, "meta": { "n_ctx": 4096 } }
        \\] }
    , .listed);
    defer gpa.free(models);

    const expected = [_]struct { name: []const u8, window: ?u64 }{
        .{ .name = "qwen4", .window = 1_048_576 },
        .{ .name = "Qwen3.8-27B-4bit", .window = 262_144 },
        .{ .name = "deepseek-v4-flash", .window = 100_000 },
        .{ .name = "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M", .window = 131_072 },
        .{ .name = "local/qwen", .window = 131_072 },
        .{ .name = "gemma4:latest", .window = null },
        .{ .name = "empty", .window = 4096 },
    };
    try std.testing.expectEqual(expected.len, models.len);
    for (expected, models) |case, *model| {
        try std.testing.expectEqualStrings(case.name, model.name());
        try std.testing.expectEqual(case.window, model.context_window);
    }
    try std.testing.expectEqualStrings(
        "unsloth/Qwen3.8-27B-GGUF:UD-Q4_K_M",
        models[4].servedName().?,
    );
}

test "a single alias names the model of its row, as MLX Serve lists it" {
    const gpa = std.testing.allocator;
    const models = try parse(gpa,
        \\{ "object": "list", "data": [
        \\  { "alias": "Qwen4-35B-A3B", "id": "ddalcu/Qwen4-35B-A3B-MLX-Serve-8bit",
        \\    "owned_by": "mlx-serve", "context_length": 262144, "max_model_len": 262144 },
        \\  { "alias": "same", "id": "same" },
        \\  { "alias": "bad name", "id": "kept" }
        \\] }
    , .listed);
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 4), models.len);
    try std.testing.expectEqualStrings("ddalcu/Qwen4-35B-A3B-MLX-Serve-8bit", models[0].name());
    try std.testing.expectEqualStrings("Qwen4-35B-A3B", models[1].name());
    try std.testing.expectEqualStrings(
        "ddalcu/Qwen4-35B-A3B-MLX-Serve-8bit",
        models[1].servedName().?,
    );
    try std.testing.expectEqual(@as(?u64, 262_144), models[1].context_window);
    try std.testing.expectEqualStrings("same", models[2].name());
    try std.testing.expect(models[2].servedName() == null);
    try std.testing.expectEqualStrings("kept", models[3].name());
}
