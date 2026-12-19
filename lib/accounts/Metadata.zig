const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json = @import("json.zig");
const Model = @import("Model.zig");
const net = @import("net.zig");

const Metadata = @This();

const endpoint_prefix = "https://models.dev/experimental/v2.0/providers/";
const body_bytes_max = 8 * 1024 * 1024;
const entry_count_max = 4096;

gpa: std.mem.Allocator,
entries: []Entry,

pub const FetchError = providers.Http.FetchError ||
    error{ MetadataRequestFailed, BadMetadata, Timeout, ConcurrencyUnavailable };

pub const Entry = struct {
    model: Model,
    kind: Kind,
    tools: bool,
    protocols: std.EnumSet(Protocol),

    pub fn chatWithTools(self: *const Entry) bool {
        return self.kind == .chat and self.tools;
    }

    pub fn offers(self: *const Entry, protocol: Protocol) bool {
        return self.chatWithTools() and self.protocols.contains(protocol);
    }
};

pub const Kind = enum { chat, other };

pub const Protocol = enum { messages, responses };

pub const Provider = enum {
    anthropic,
    openai,
    openai_chatgpt,
    openai_codex,
    xai,
    deepseek,
    thinkingmachines,
    mistral,

    pub fn id(self: Provider) []const u8 {
        return switch (self) {
            .anthropic => "anthropic",
            .openai => "openai",
            .openai_chatgpt => "openai-chatgpt",
            .openai_codex => "openai-codex",
            .xai => "xai",
            .deepseek => "deepseek",
            .thinkingmachines => "thinkingmachines",
            .mistral => "mistral",
        };
    }
};

pub fn deinit(self: *const Metadata) void {
    self.gpa.free(self.entries);
}

pub fn fetch(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    deadline: *const core.timeout.Deadline,
    provider: Provider,
) FetchError!Metadata {
    return deadline.run(io, request, .{ gpa, io, transport, provider }, release);
}

fn request(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    provider: Provider,
) FetchError!Metadata {
    const url = try gpa.print(endpoint_prefix ++ "{s}.json", .{provider.id()});
    defer gpa.free(url);
    const body = net.getBody(gpa, io, transport, &.{
        .method = .GET,
        .url = url,
        .user_agent = providers.Transport.client_name,
        .headers = &.{net.accept_json},
    }, body_bytes_max) catch |err| switch (err) {
        error.ModelListUnauthorized,
        error.ModelListRequestFailed,
        => return error.MetadataRequestFailed,
        else => |other| return other,
    };
    defer gpa.free(body);
    return parse(gpa, body, provider);
}

fn release(metadata: *const Metadata, _: *const std.meta.ArgsTuple(@TypeOf(request))) void {
    metadata.deinit();
}

fn parse(
    gpa: std.mem.Allocator,
    body: []const u8,
    provider: Provider,
) error{ OutOfMemory, BadMetadata }!Metadata {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = try providers.json.parseObject(arena.allocator(), body) orelse
        return error.BadMetadata;
    const listed = providers.json.object(root.getPtr("models")) orelse return error.BadMetadata;
    if (listed.count() > entry_count_max) return error.BadMetadata;

    var entries: std.ArrayList(Entry) = .empty;
    errdefer entries.deinit(gpa);
    var readable = false;
    for (listed.values()) |*value| {
        const object = providers.json.object(value) orelse continue;
        const entry = decode(object) orelse continue;
        readable = readable or switch (provider) {
            .mistral => providers.json.string(object.getPtr("type")) != null,
            .anthropic,
            .openai,
            .openai_chatgpt,
            .openai_codex,
            .xai,
            .deepseek,
            .thinkingmachines,
            => entry.kind == .chat,
        };
        try entries.append(gpa, entry);
    }
    if (!readable) return error.BadMetadata;
    return .{ .gpa = gpa, .entries = try entries.toOwnedSlice(gpa) };
}

pub fn lookup(self: *const Metadata, model: *const Model) ?*const Entry {
    for (self.entries) |*entry| {
        if (entry.model.sameName(model.name())) return entry;
    }
    const served = model.servedName() orelse return null;
    for (self.entries) |*entry| {
        if (entry.model.sameName(served)) return entry;
    }
    return null;
}

fn decode(object: *const std.json.ObjectMap) ?Entry {
    const id = providers.json.string(object.getPtr("id")) orelse return null;
    const maybe_kind = providers.json.string(object.getPtr("type"));
    const chat = if (maybe_kind) |kind| std.mem.eql(u8, kind, "chat") else false;
    var entry: Entry = .{
        .model = Model.init(id) catch return null,
        .kind = if (chat) .chat else .other,
        .tools = false,
        .protocols = .empty,
    };
    if (providers.json.object(object.getPtr("limit"))) |limit| {
        entry.model.context_window = json.positive(u64, limit.getPtr("context"));
        entry.model.tokens_max = json.positive(u32, limit.getPtr("output"));
    }
    if (providers.json.object(object.getPtr("capabilities"))) |capabilities| {
        reasoning(&entry.model, capabilities.getPtr("reasoning"));
        if (providers.json.object(capabilities.getPtr("tools"))) |tools| {
            entry.tools = providers.json.boolean(tools.getPtr("supported")) orelse false;
        }
    }
    if (providers.json.object(object.getPtr("api"))) |api| {
        for (std.enums.values(Protocol)) |protocol| {
            if (api.getPtr(@tagName(protocol)) != null) entry.protocols.insert(protocol);
        }
    }
    return entry;
}

fn reasoning(model: *Model, value: ?*const std.json.Value) void {
    const object = providers.json.object(value) orelse return;
    const supported = providers.json.boolean(object.getPtr("supported")) orelse return;
    model.thinking = if (supported) .supported else .unsupported;
    const levels = providers.json.array(object.getPtr("effort")) orelse return;
    for (levels.items) |*level| {
        const word = providers.json.string(level) orelse continue;
        model.addEffort(std.meta.stringToEnum(core.Provider.Effort, word) orelse continue);
    }
}

test "an expired deadline refuses the metadata without a request" {
    const io = std.testing.io;
    var transport: providers.testing.FakeTransport = .{ .gpa = std.testing.allocator };
    defer transport.deinit();
    const expired: core.timeout.Deadline = .{ .at = std.Io.Clock.awake.now(io) };
    try std.testing.expectError(
        error.Timeout,
        fetch(std.testing.allocator, io, transport.transport(), &expired, .anthropic),
    );
    try std.testing.expectEqual(@as(usize, 0), transport.requests.items.len);
}

test "a document yields the facts of each entry, and an entry without a type is no chat entry" {
    const gpa = std.testing.allocator;
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = sample }},
    };
    defer transport.deinit();
    var metadata = try fetch(gpa, std.testing.io, transport.transport(), &.unbounded, .xai);
    defer metadata.deinit();
    try std.testing.expect(std.mem.startsWith(
        u8,
        transport.requests.items[0],
        "GET https://models.dev/experimental/v2.0/providers/xai.json\n",
    ));
    try std.testing.expectEqual(@as(usize, 5), metadata.entries.len);

    const grok = metadata.lookup(&try Model.init("grok-4.3")).?;
    try std.testing.expectEqual(Kind.chat, grok.kind);
    try std.testing.expect(grok.tools);
    try std.testing.expect(grok.protocols.eql(.initOne(.responses)));
    try std.testing.expectEqual(@as(?u64, 1_000_000), grok.model.context_window);
    try std.testing.expectEqual(@as(?u32, 30_000), grok.model.tokens_max);
    try std.testing.expectEqual(Model.Thinking.supported, grok.model.thinking);
    const stated: std.EnumSet(core.Provider.Effort) = .initMany(&.{ .low, .xhigh });
    try std.testing.expect(grok.model.efforts.eql(stated));
    try std.testing.expect(grok.offers(.responses));
    try std.testing.expect(!grok.offers(.messages));

    const plain = metadata.lookup(&try Model.init("grok-plain")).?;
    try std.testing.expectEqual(Model.Thinking.unsupported, plain.model.thinking);
    try std.testing.expect(!plain.tools);
    try std.testing.expectEqual(@as(?u64, null), plain.model.context_window);
    try std.testing.expect(plain.protocols.eql(.initOne(.messages)));

    const image = metadata.lookup(&try Model.init("grok-imagine")).?;
    try std.testing.expectEqual(Kind.other, image.kind);
    try std.testing.expect(!image.offers(.responses));

    var alias = try Model.init("grok-latest");
    try alias.serveAs("grok-silent");
    try std.testing.expectEqual(Model.Thinking.unknown, metadata.lookup(&alias).?.model.thinking);
    const untyped = metadata.lookup(&try Model.init("grok-untyped")).?;
    try std.testing.expectEqual(Kind.other, untyped.kind);
}

const sample =
    \\{ "id": "xai", "models": {
    \\  "grok-4.3": { "id": "grok-4.3", "type": "chat", "status": "deprecated",
    \\    "capabilities": { "tools": { "supported": true },
    \\      "reasoning": { "supported": true, "effort": ["none", "low", "xhigh", "ultra"] } },
    \\    "limit": { "context": 1000000, "output": 30000 },
    \\    "api": { "chat-completions": {}, "responses": {} } },
    \\  "grok-plain": { "id": "grok-plain", "type": "chat",
    \\    "capabilities": { "tools": { "supported": false }, "reasoning": { "supported": false } },
    \\    "limit": { "context": 0 }, "api": { "messages": {} } },
    \\  "grok-imagine": { "id": "grok-imagine", "type": "image", "api": { "images": {} } },
    \\  "grok-silent": { "id": "grok-silent", "type": "chat" },
    \\  "grok-untyped": { "id": "grok-untyped" },
    \\  "grok bad": { "id": "grok bad", "type": "chat" },
    \\  "not-an-object": 7
    \\} }
;

test "an xAI document without a readable chat entry is bad metadata" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "not json",
        "[]",
        "{}",
        "{\"models\":[]}",
        "{\"models\":{}}",
        "{\"models\":{\"a\":{\"id\":\"a\",\"type\":\"image\"}}}",
        "{\"models\":{\"a\":{\"id\":\"a\",\"kind\":\"chat\"}}}",
        "{\"models\":{\"a\":{\"name\":\"a\",\"type\":\"chat\"}}}",
    }) |body| try std.testing.expectError(error.BadMetadata, parse(gpa, body, .xai));
}
