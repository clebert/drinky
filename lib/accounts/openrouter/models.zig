const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json = @import("../json.zig");
const Model = @import("../Model.zig");
const net = @import("../net.zig");
const paging = @import("../paging.zig");

const endpoint = "https://openrouter.ai/api/v1/models";
const body_bytes_max = 8 * 1024 * 1024;

pub fn fetch(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    deadline: *const core.timeout.Deadline,
) paging.Error![]Model {
    return deadline.run(io, request, .{ gpa, io, transport }, release);
}

fn request(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
) paging.Error![]Model {
    const body = try net.getBody(gpa, io, transport, &.{
        .method = .GET,
        .url = endpoint,
        .user_agent = providers.Transport.client_name,
        .headers = &.{net.accept_json},
    }, body_bytes_max);
    defer gpa.free(body);
    return parse(gpa, body);
}

fn release(models: *const []Model, args: *const std.meta.ArgsTuple(@TypeOf(request))) void {
    args[0].free(models.*);
}

fn parse(gpa: std.mem.Allocator, body: []const u8) error{ OutOfMemory, BadModelList }![]Model {
    const envelope = try json.envelope(gpa, body, &.{
        .field = "data",
        .entries_max = paging.entries_max,
    });
    defer envelope.deinit();
    return json.models(gpa, envelope.entries, decode);
}

fn decode(value: *const std.json.Value) ?Model {
    const object = providers.json.object(value) orelse return null;
    const id = providers.json.string(object.getPtr("id")) orelse return null;
    if (std.mem.findScalar(u8, id, ':') != null) return null;
    const separator = std.mem.findScalar(u8, id, '/') orelse return null;
    if (std.mem.findScalar(u8, id[separator + 1 ..], '/') != null) return null;
    const author = id[0..separator];
    const name = id[separator + 1 ..];
    if (author.len == 0 or name.len == 0) return null;
    if (author[0] == '~') return null;
    if (std.mem.eql(u8, author, "openrouter")) return null;
    if (!offersTools(object.getPtr("supported_parameters"))) return null;

    var model = Model.init(id) catch return null;
    model.serveAs(name) catch return null;
    model.context_window = json.positive(u64, object.getPtr("context_length"));
    reasoning(&model, object.getPtr("reasoning"));
    return model;
}

fn offersTools(value: ?*const std.json.Value) bool {
    const listed = providers.json.array(value) orelse return false;
    for (listed.items) |*item| {
        const parameter = providers.json.string(item) orelse continue;
        if (std.mem.eql(u8, parameter, "tools")) return true;
    }
    return false;
}

fn reasoning(model: *Model, value: ?*const std.json.Value) void {
    const object = providers.json.object(value orelse {
        model.thinking = .unsupported;
        return;
    }) orelse return;
    model.thinking = .supported;
    const levels = providers.json.array(object.getPtr("supported_efforts")) orelse return;
    for (levels.items) |*level| {
        const word = providers.json.string(level) orelse continue;
        model.addEffort(std.meta.stringToEnum(core.Provider.Effort, word) orelse continue);
    }
}

test "the list keeps its tool models in source order and drops variants" {
    const gpa = std.testing.allocator;
    const models = try parse(gpa,
        \\{ "data": [
        \\  { "id": "openai/gpt-new", "supported_parameters": ["tools"],
        \\    "context_length": 1050000,
        \\    "reasoning": { "supported_efforts": ["xhigh", "high", "none"] } },
        \\  { "id": "qwen/qwen-new", "supported_parameters": ["tools"] },
        \\  { "id": "openai/gpt-no-tools", "supported_parameters": ["temperature"] },
        \\  { "id": "openai/gpt-silent" },
        \\  { "id": "openai/gpt:free", "supported_parameters": ["tools"] },
        \\  { "id": "~openai/alias", "supported_parameters": ["tools"] },
        \\  { "id": "openrouter/auto", "supported_parameters": ["tools"] },
        \\  { "id": "openai/gpt/extra", "supported_parameters": ["tools"] },
        \\  { "id": "no-author", "supported_parameters": ["tools"] },
        \\  "not-an-object"
        \\] }
    );
    defer gpa.free(models);

    try std.testing.expectEqual(@as(usize, 2), models.len);
    const newest = &models[0];
    try std.testing.expectEqualStrings("openai/gpt-new", newest.name());
    try std.testing.expectEqualStrings("gpt-new", newest.servedName().?);
    try std.testing.expect(newest.serves("openai/gpt-new"));
    try std.testing.expectEqual(@as(?u64, 1_050_000), newest.context_window);
    try std.testing.expectEqual(Model.Thinking.supported, newest.thinking);
    const stated: std.EnumSet(core.Provider.Effort) = .initMany(&.{ .high, .xhigh });
    try std.testing.expect(newest.efforts.eql(stated));
    try std.testing.expectEqual(@as(?u32, null), newest.tokens_max);
    try std.testing.expectEqualStrings("qwen/qwen-new", models[1].name());
    try std.testing.expectEqual(Model.Thinking.unsupported, models[1].thinking);
}

test "a failed request or a malformed body fails the list" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{ .{ .status = .internal_server_error }, .{ .body = "{}" } },
    };
    defer transport.deinit();
    try std.testing.expectError(
        error.ModelListRequestFailed,
        fetch(gpa, std.testing.io, transport.transport(), &.unbounded),
    );
    try std.testing.expectError(
        error.BadModelList,
        fetch(gpa, std.testing.io, transport.transport(), &.unbounded),
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        transport.requests.items[0],
        "GET https://openrouter.ai/api/v1/models\n",
    ));
}
