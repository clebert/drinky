const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json = @import("../json.zig");
const Model = @import("../Model.zig");
const net = @import("../net.zig");
const paging = @import("../paging.zig");

const capabilities_url = "https://tinker.thinkingmachines.dev/services/tinker-prod/api/v1/" ++
    "get_server_capabilities";
const author = "thinkingmachines/";
const body_bytes_max = 1024 * 1024;

const PriceList = struct {
    url: []const u8,
    input: []const u8,
    cache_read: []const u8,
    output: []const u8,
};

const price_lists = [_]PriceList{
    .{
        .url = "https://tinker-docs.thinkingmachines.ai/tinker/models.json",
        .input = "prefill",
        .cache_read = "cached_prefill",
        .output = "sample",
    },
    .{
        .url = "https://tinker-docs.thinkingmachines.ai/tinker/serverless.json",
        .input = "input",
        .cache_read = "cached_input",
        .output = "output",
    },
};

pub fn fetch(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    deadline: *const core.timeout.Deadline,
    key: []const u8,
) paging.Error![]Model {
    return deadline.run(io, request, .{ gpa, io, transport, key }, release);
}

fn request(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    key: []const u8,
) paging.Error![]Model {
    if (!providers.Transport.validHeaderValue(key)) return error.BadModelListCredentials;
    const body = try net.getBody(gpa, io, transport, &.{
        .method = .GET,
        .url = capabilities_url,
        .headers = &.{ net.accept_json, .{ .name = "x-api-key", .value = key } },
    }, body_bytes_max);
    defer gpa.free(body);

    const models = try parse(gpa, body);
    errdefer gpa.free(models);
    for (&price_lists) |*list| {
        const prices = net.getBody(gpa, io, transport, &.{
            .method = .GET,
            .url = list.url,
            .headers = &.{net.accept_json},
        }, body_bytes_max) catch |err| return switch (err) {
            error.ModelListUnauthorized => error.ModelListRequestFailed,
            else => |other| other,
        };
        defer gpa.free(prices);
        try applyPrices(gpa, prices, list, models);
    }
    return models;
}

fn release(models: *const []Model, args: *const std.meta.ArgsTuple(@TypeOf(request))) void {
    args[0].free(models.*);
}

fn parse(gpa: std.mem.Allocator, body: []const u8) error{ OutOfMemory, BadModelList }![]Model {
    const envelope = try json.envelope(gpa, body, &.{
        .field = "supported_models",
        .entries_max = paging.entries_max,
    });
    defer envelope.deinit();
    return json.models(gpa, envelope.entries, decode);
}

fn decode(value: *const std.json.Value) ?Model {
    const object = providers.json.object(value) orelse return null;
    const name = providers.json.string(object.getPtr("model_name")) orelse return null;
    if (!std.mem.startsWith(u8, name, author) or name.len == author.len) return null;
    if (!(providers.json.boolean(object.getPtr("sampleable")) orelse false)) return null;
    var model = Model.init(name) catch return null;
    model.context_window = json.positive(u64, object.getPtr("max_context_length"));
    model.tokens_max = json.positive(u32, object.getPtr("max_context_length"));
    model.thinking = .supported;
    model.tools = .supported;
    model.efforts = .full;
    return model;
}

fn applyPrices(
    gpa: std.mem.Allocator,
    body: []const u8,
    list: *const PriceList,
    models: []Model,
) error{ OutOfMemory, BadModelList }!void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch |err|
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadModelList,
        };
    defer parsed.deinit();
    const entries = providers.json.array(&parsed.value) orelse return error.BadModelList;
    if (entries.items.len > paging.entries_max) return error.BadModelList;
    for (entries.items) |*value| {
        const object = providers.json.object(value) orelse continue;
        const id = providers.json.string(object.getPtr("tinker_id")) orelse continue;
        for (models) |*model| {
            if (model.sameName(id)) model.price = decodePrice(object, list);
        }
    }
}

fn decodePrice(object: *const std.json.ObjectMap, list: *const PriceList) ?Model.Price {
    const input = dollars(object.getPtr(list.input)) orelse return null;
    return .{
        .input = input,
        .output = dollars(object.getPtr(list.output)) orelse return null,
        .cache_read = dollars(object.getPtr(list.cache_read)) orelse return null,
        .cache_write = input,
    };
}

fn dollars(value: ?*const std.json.Value) ?f64 {
    const text = providers.json.string(value) orelse return null;
    if (text.len == 0 or text[0] != '$') return null;
    return providers.json.amountUsd(&.{ .string = text[1..] });
}

test "the list keeps sampleable Thinking Machines models with every effort and prefill writes" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{
            .{ .body = capabilities },
            .{ .body = training_prices },
            .{ .body = serverless_prices },
        },
    };
    defer transport.deinit();
    const deadline: core.timeout.Deadline = .start(std.testing.io, 60_000);
    const models = try fetch(gpa, std.testing.io, transport.transport(), &deadline, "tml-key");
    defer gpa.free(models);

    try std.testing.expectEqualStrings(
        "GET https://tinker.thinkingmachines.dev/services/tinker-prod/api/v1/" ++
            "get_server_capabilities\naccept: application/json\nx-api-key: tml-key\n\n",
        transport.requests.items[0],
    );
    try std.testing.expectEqualStrings(
        "GET https://tinker-docs.thinkingmachines.ai/tinker/models.json\n" ++
            "accept: application/json\n\n",
        transport.requests.items[1],
    );
    try std.testing.expectEqualStrings(
        "GET https://tinker-docs.thinkingmachines.ai/tinker/serverless.json\n" ++
            "accept: application/json\n\n",
        transport.requests.items[2],
    );

    try std.testing.expectEqual(@as(usize, 4), models.len);
    const mini = &models[0];
    try std.testing.expectEqualStrings("thinkingmachines/Inkling-2-Mini", mini.name());
    try std.testing.expectEqual(@as(?u64, 1_048_576), mini.context_window);
    try std.testing.expectEqual(@as(?u32, 1_048_576), mini.tokens_max);
    try std.testing.expectEqual(Model.Thinking.supported, mini.thinking);
    try std.testing.expectEqual(Model.Tools.supported, mini.tools);
    for (std.enums.values(core.Provider.Effort)) |level| {
        try std.testing.expectEqual(level, mini.fold(level).?);
    }
    try std.testing.expectEqualDeep(@as(?Model.Price, .{
        .input = 0.15,
        .output = 0.5,
        .cache_read = 0.015,
        .cache_write = 0.15,
    }), mini.price);

    const serverless = &models[1];
    try std.testing.expectEqualStrings(
        "thinkingmachines/Inkling:peft:262144:sampling-nvfp4",
        serverless.name(),
    );
    try std.testing.expectEqualDeep(@as(?Model.Price, .{
        .input = 1,
        .output = 4.05,
        .cache_read = 0.17,
        .cache_write = 1,
    }), serverless.price);

    try std.testing.expectEqualStrings("thinkingmachines/Inkling-Small", models[2].name());
    try std.testing.expect(models[2].price == null);
    try std.testing.expectEqualStrings("thinkingmachines/Unpriced", models[3].name());
    try std.testing.expect(models[3].price == null);
    try std.testing.expectEqual(@as(?u64, null), models[3].context_window);
}

const capabilities =
    \\{"supported_models":[
    \\  {"model_name":"thinkingmachines/Inkling-2-Mini","max_context_length":1048576,
    \\   "trainable":true,"sampleable":true},
    \\  {"model_name":"thinkingmachines/Inkling:peft:262144:sampling-nvfp4",
    \\   "max_context_length":262144,"sampleable":true},
    \\  {"model_name":"thinkingmachines/Inkling-Small","max_context_length":65536,
    \\   "sampleable":true},
    \\  {"model_name":"thinkingmachines/Unpriced","sampleable":true},
    \\  {"model_name":"thinkingmachines/Inkling-Train-Only","max_context_length":65536,
    \\   "sampleable":false},
    \\  {"model_name":"thinkingmachines/Inkling-Unstated","max_context_length":65536},
    \\  {"model_name":"thinkingmachines/","max_context_length":65536,"sampleable":true},
    \\  {"model_name":"Qwen/Qwen3.5-4B","max_context_length":65536,"sampleable":true},
    \\  {"max_context_length":65536,"sampleable":true},
    \\  "not-an-object"
    \\]}
;

const training_prices =
    \\[
    \\  {"tinker_id":"thinkingmachines/Inkling-2-Mini","prefill":"$0.15",
    \\   "cached_prefill":"$0.015","sample":"$0.50","train":"$0.75"},
    \\  {"tinker_id":"thinkingmachines/Inkling-Small","prefill":"0.58",
    \\   "cached_prefill":"$0.116","sample":"$1.44"},
    \\  {"tinker_id":"Qwen/Qwen3.5-4B","prefill":"$0.33","cached_prefill":"$0.066",
    \\   "sample":"$1.005"},
    \\  {"prefill":"$9"},
    \\  7
    \\]
;

const serverless_prices =
    \\[
    \\  {"tinker_id":"thinkingmachines/Inkling:peft:262144:sampling-nvfp4","input":"$1.00",
    \\   "cached_input":"$0.17","output":"$4.05"}
    \\]
;

test "a rejected key fails as unauthorized, and a failed price list fails the list" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{
            .{ .status = .unauthorized },
            .{ .body = capabilities },
            .{ .status = .unauthorized },
            .{ .body = capabilities },
            .{ .body = "{}" },
        },
    };
    defer transport.deinit();
    const deadline: core.timeout.Deadline = .start(std.testing.io, 60_000);
    const cases = [_]paging.Error{
        error.ModelListUnauthorized,
        error.ModelListRequestFailed,
        error.BadModelList,
    };
    for (cases) |expected| {
        try std.testing.expectError(
            expected,
            fetch(gpa, std.testing.io, transport.transport(), &deadline, "tml-key"),
        );
    }
    try std.testing.expectError(
        error.BadModelListCredentials,
        fetch(gpa, std.testing.io, transport.transport(), &deadline, "tml-\r\nleak"),
    );
    try std.testing.expectEqual(@as(usize, 5), transport.requests.items.len);
}
