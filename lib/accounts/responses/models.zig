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
    source: Source = .responses,
};

pub const Source = enum { responses, server, mistral };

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

    return parse(gpa, body, list.source);
}

fn release(models: *const []Model, args: *const std.meta.ArgsTuple(@TypeOf(request))) void {
    args[0].free(models.*);
}

fn parse(
    gpa: std.mem.Allocator,
    body: []const u8,
    source: Source,
) error{ OutOfMemory, BadModelList }![]Model {
    const envelope = try json.envelope(gpa, body, &.{
        .field = "data",
        .entries_max = paging.entries_max,
    });
    defer envelope.deinit();

    const windows = switch (source) {
        .responses => false,
        .server => true,
        .mistral => return mistralModels(gpa, envelope.entries),
    };
    var models: std.ArrayList(Model) = .empty;
    errdefer models.deinit(gpa);
    for (envelope.entries) |*value| {
        const entry = providers.json.object(value) orelse continue;
        const id = providers.json.string(entry.getPtr("id")) orelse continue;
        var model = Model.init(id) catch continue;
        if (windows) model.context_window = listedWindow(entry);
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

fn mistralModels(
    gpa: std.mem.Allocator,
    entries: []const std.json.Value,
) error{ OutOfMemory, BadModelList }![]Model {
    const Listed = struct {
        model: Model,
        sources: std.StaticBitSet(paging.entries_max) = .empty,

        fn before(listed: []const @This(), left: usize, right: usize) bool {
            return std.mem.lessThan(u8, listed[left].model.name(), listed[right].model.name());
        }
    };
    var names: std.ArrayList(Listed) = .empty;
    defer names.deinit(gpa);
    var positions: std.StringHashMapUnmanaged(?usize) = .empty;
    defer positions.deinit(gpa);
    for (entries) |*value| {
        const entry = providers.json.object(value) orelse continue;
        const id = providers.json.string(entry.getPtr("id")) orelse continue;
        var model = Model.init(id) catch continue;
        const slot = try positions.getOrPut(gpa, id);
        if (slot.found_existing) return error.BadModelList;
        slot.value_ptr.* = null;
        const capabilities = providers.json.object(entry.getPtr("capabilities")) orelse continue;
        if (providers.json.boolean(capabilities.getPtr("completion_chat")) != true or
            providers.json.boolean(capabilities.getPtr("function_calling")) != true) continue;
        model.context_window = json.positive(u64, entry.getPtr("max_context_length"));
        if (providers.json.boolean(capabilities.getPtr("reasoning"))) |supported|
            model.thinking = if (supported) .supported else .unsupported;
        slot.value_ptr.* = names.items.len;
        try names.append(gpa, .{ .model = model });
    }
    for (entries) |*value| {
        const entry = providers.json.object(value) orelse continue;
        const id = providers.json.string(entry.getPtr("id")) orelse continue;
        const position = (positions.get(id) orelse continue) orelse continue;
        const aliases = providers.json.array(entry.getPtr("aliases")) orelse continue;
        for (aliases.items) |*item| {
            const alias = providers.json.string(item) orelse continue;
            if (std.mem.eql(u8, id, alias)) continue;
            const model = Model.init(alias) catch continue;
            const slot = try positions.getOrPut(gpa, alias);
            if (!slot.found_existing) {
                if (names.items.len >= paging.entries_max) return error.BadModelList;
                slot.value_ptr.* = names.items.len;
                try names.append(gpa, .{ .model = model });
            }
            const named = &names.items[slot.value_ptr.* orelse continue];
            named.sources.set(position);
        }
    }

    var models: std.ArrayList(Model) = .empty;
    errdefer models.deinit(gpa);
    var buffer: [paging.entries_max]usize = undefined;
    for (names.items) |*named| {
        const count = named.sources.count();
        if (models.items.len + @max(count, 1) > paging.entries_max) return error.BadModelList;
        if (count == 0) {
            try models.append(gpa, named.model);
            continue;
        }
        const sources = buffer[0..count];
        var iterator = named.sources.iterator(.{});
        for (sources) |*source| source.* = iterator.next().?;
        std.sort.pdq(usize, sources, names.items, Listed.before);
        var model = named.model;
        for (sources) |source| {
            const served = &names.items[source].model;
            if (model.context_window == null) model.context_window = served.context_window;
            if (model.thinking == .unknown) model.thinking = served.thinking;
        }
        for (sources) |source| {
            model.serveAs(names.items[source].model.name()) catch unreachable;
            try models.append(gpa, model);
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
        \\    "context_length": 1024 },
        \\  { "id": "grok-4.20-0309-reasoning", "object": "model", "owned_by": "xai",
        \\    "aliases": ["grok-4.20", "grok-4.20-0309-reasoning", 7, "bad name"] },
        \\  { "object": "model", "created": 3 },
        \\  "not-an-object"
        \\] }
    , .responses);
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 5), models.len);
    try std.testing.expectEqualStrings("gpt-5.6-sol", models[0].name());
    try std.testing.expectEqual(@as(?u64, null), models[0].context_window);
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
    , .server);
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
    , .server);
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

test "Mistral lists only models that declare chat and function calls" {
    const gpa = std.testing.allocator;
    const models = try parse(gpa,
        \\{"data":[{"id":"missing"},{"id":"partial","capabilities":{"completion_chat":true}},
        \\{"id":"chat","capabilities":{"completion_chat":true,"function_calling":false}},
        \\{"id":"other","capabilities":{"completion_chat":false,"function_calling":true}},
        \\{"id":"ok","capabilities":{"completion_chat":true,"function_calling":true}}]}
    , .mistral);
    defer gpa.free(models);
    try std.testing.expectEqual(1, models.len);
    try std.testing.expectEqualStrings("ok", models[0].name());
}

test "Mistral rejects duplicate model ids in either order" {
    const eligible =
        \\{"id":"a","capabilities":{"completion_chat":true,"function_calling":true}}
    ;
    const denied =
        \\{"id":"a","aliases":["invalid"],"capabilities":{
        \\"completion_chat":true,"function_calling":false}}
    ;
    for ([_][]const u8{
        "{\"data\":[" ++ denied ++ "," ++ eligible ++ "]}",
        "{\"data\":[" ++ eligible ++ "," ++ denied ++ "]}",
    }) |body| {
        const result = parse(std.testing.allocator, body, .mistral);
        defer if (result) |models| std.testing.allocator.free(models) else |_| {};
        try std.testing.expectError(error.BadModelList, result);
    }
}

test "a Mistral list releases the model names and the alias index on allocation failure" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        parseMistral,
        .{},
    );
}

fn parseMistral(gpa: std.mem.Allocator) !void {
    const models = try parse(gpa,
        \\{"data":[{"id":"a","aliases":["b","c"],"capabilities":{
        \\"completion_chat":true,"function_calling":true}},{"id":"b","aliases":["a","c","c"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}}]}
    , .mistral);
    defer gpa.free(models);
    try std.testing.expectEqual(@as(usize, 4), models.len);
}
