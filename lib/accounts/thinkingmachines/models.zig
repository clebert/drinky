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

    return parse(gpa, body);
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
    return model;
}

test "the list keeps sampleable Thinking Machines models with their context windows" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = capabilities }},
    };
    defer transport.deinit();
    const deadline: core.timeout.Deadline = .start(std.testing.io, 60_000);
    const models = try fetch(gpa, std.testing.io, transport.transport(), &deadline, "tml-key");
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 1), transport.requests.items.len);
    try std.testing.expectEqualStrings(
        "GET https://tinker.thinkingmachines.dev/services/tinker-prod/api/v1/" ++
            "get_server_capabilities\naccept: application/json\nx-api-key: tml-key\n\n",
        transport.requests.items[0],
    );

    try std.testing.expectEqual(@as(usize, 4), models.len);
    const mini = &models[0];
    try std.testing.expectEqualStrings("thinkingmachines/Inkling-2-Mini", mini.name());
    try std.testing.expectEqual(@as(?u64, 1_048_576), mini.context_window);
    try std.testing.expectEqual(@as(?u32, null), mini.tokens_max);
    try std.testing.expectEqual(Model.Thinking.unknown, mini.thinking);
    try std.testing.expectEqual(@as(usize, 0), mini.efforts.count());

    try std.testing.expectEqualStrings(
        "thinkingmachines/Inkling:peft:262144:sampling-nvfp4",
        models[1].name(),
    );
    try std.testing.expectEqualStrings("thinkingmachines/Inkling-Small", models[2].name());
    try std.testing.expectEqualStrings("thinkingmachines/No-Window", models[3].name());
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
    \\  {"model_name":"thinkingmachines/No-Window","sampleable":true},
    \\  {"model_name":"thinkingmachines/Inkling-Train-Only","max_context_length":65536,
    \\   "sampleable":false},
    \\  {"model_name":"thinkingmachines/Inkling-Unstated","max_context_length":65536},
    \\  {"model_name":"thinkingmachines/","max_context_length":65536,"sampleable":true},
    \\  {"model_name":"Qwen/Qwen3.5-4B","max_context_length":65536,"sampleable":true},
    \\  {"max_context_length":65536,"sampleable":true},
    \\  "not-an-object"
    \\]}
;

test "the list distinguishes a rejected key, a failed request, and invalid capabilities" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{
            .{ .status = .unauthorized },
            .{ .status = .internal_server_error },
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
    try std.testing.expectEqual(cases.len, transport.requests.items.len);
}
