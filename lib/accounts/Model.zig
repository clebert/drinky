const std = @import("std");

const core = @import("core");

const Account = @import("Account.zig");
const testing = @import("testing.zig");

const Model = @This();

pub const name_bytes_max = 128;

name_buffer: [name_bytes_max]u8,
name_length: u8,
served_buffer: [name_bytes_max]u8,
served_length: ?u8,
efforts: std.EnumSet(core.Provider.Effort),
efforts_denied: bool,
thinking: Thinking,
context_window: ?u64,
tokens_max: ?u32,

pub const Thinking = enum {
    unknown,
    supported,
    unsupported,
};

pub fn init(id: []const u8) error{BadModelName}!Model {
    if (!validName(id)) return error.BadModelName;
    var model: Model = .{
        .name_buffer = undefined,
        .name_length = @intCast(id.len),
        .served_buffer = undefined,
        .served_length = null,
        .efforts = .empty,
        .efforts_denied = false,
        .thinking = .unknown,
        .context_window = null,
        .tokens_max = null,
    };
    @memcpy(model.name_buffer[0..id.len], id);
    return model;
}

fn validName(id: []const u8) bool {
    if (id.len == 0 or id.len > name_bytes_max) return false;
    for (id) |byte| {
        const safe = std.ascii.isAlphanumeric(byte) or
            std.mem.findScalar(u8, "-._~:/", byte) != null;
        if (!safe) return false;
    }
    return true;
}

pub fn name(self: *const Model) []const u8 {
    return self.name_buffer[0..self.name_length];
}

pub fn serveAs(self: *Model, id: []const u8) error{BadModelName}!void {
    if (!validName(id)) return error.BadModelName;
    @memcpy(self.served_buffer[0..id.len], id);
    self.served_length = @intCast(id.len);
}

pub fn prefixed(self: *const Model, prefix: []const u8) error{BadModelName}!Model {
    var buffer: [name_bytes_max]u8 = undefined;
    var result = self.*;
    const full = std.mem.print(&buffer, "{s}/{s}", .{ prefix, self.name() }) catch
        return error.BadModelName;
    if (!validName(full)) return error.BadModelName;
    @memcpy(result.name_buffer[0..full.len], full);
    result.name_length = @intCast(full.len);
    const served = self.servedName() orelse return result;
    const alias = std.mem.print(&buffer, "{s}/{s}", .{ prefix, served }) catch
        return error.BadModelName;
    try result.serveAs(alias);
    return result;
}

pub fn servedName(self: *const Model) ?[]const u8 {
    const length = self.served_length orelse return null;
    return self.served_buffer[0..length];
}

pub fn serves(self: *const Model, served: []const u8) bool {
    if (self.sameName(served)) return true;
    const alias = self.servedName() orelse return false;
    return std.mem.eql(u8, alias, served);
}

pub fn addEffort(self: *Model, level: core.Provider.Effort) void {
    self.efforts.insert(level);
}

pub fn sameName(self: *const Model, other: []const u8) bool {
    return std.mem.eql(u8, self.name(), other);
}

fn sameServedName(self: *const Model, other: *const Model) bool {
    const alias = self.servedName() orelse return other.servedName() == null;
    const other_alias = other.servedName() orelse return false;
    return std.mem.eql(u8, alias, other_alias);
}

pub fn eql(self: *const Model, other: *const Model) bool {
    return self.sameName(other.name()) and
        self.sameServedName(other) and
        self.efforts.eql(other.efforts) and
        self.efforts_denied == other.efforts_denied and
        self.thinking == other.thinking and
        std.meta.eql(self.context_window, other.context_window) and
        std.meta.eql(self.tokens_max, other.tokens_max);
}

pub fn takesEffort(self: *const Model) bool {
    return !self.efforts_denied and self.thinking != .unsupported;
}

pub fn fold(self: *const Model, level: core.Provider.Effort) ?core.Provider.Effort {
    if (!self.takesEffort()) return null;
    return self.nearest(level);
}

fn nearest(self: *const Model, level: core.Provider.Effort) ?core.Provider.Effort {
    const ladder = comptime std.enums.values(core.Provider.Effort);
    const start: usize = @backingInt(level);
    for (0..ladder.len) |distance| {
        if (start >= distance) {
            const lower = ladder[start - distance];
            if (self.efforts.contains(lower)) return lower;
        }
        const higher_index = start + distance;
        if (higher_index < ladder.len and self.efforts.contains(ladder[higher_index]))
            return ladder[higher_index];
    }
    return null;
}

pub fn outputLimitUnknown(self: *const Model, account: *const Account) bool {
    return self.tokens_max == null and account.requiresOutputLimit();
}

pub fn authorOf(model_name: []const u8) []const u8 {
    const separator = std.mem.findScalar(u8, model_name, '/') orelse return model_name;
    return model_name[0..separator];
}

pub fn withoutAuthor(model_name: []const u8) []const u8 {
    const separator = std.mem.findScalar(u8, model_name, '/') orelse return model_name;
    return model_name[separator + 1 ..];
}

test init {
    var model = try init("claude-opus-4-8");
    try std.testing.expectEqualStrings("claude-opus-4-8", model.name());
    try std.testing.expect(model.sameName("claude-opus-4-8"));
    try std.testing.expect(!model.sameName("claude-opus-5"));
    try std.testing.expectEqual(@as(?u64, null), model.context_window);
    try std.testing.expectEqual(@as(?u32, null), model.tokens_max);
    try std.testing.expectEqual(Thinking.unknown, model.thinking);
    try std.testing.expect(!model.efforts_denied);

    try std.testing.expectError(error.BadModelName, init(""));
    const over = core.text.repeat("x", name_bytes_max + 1);
    try std.testing.expectError(error.BadModelName, init(over));
    const at_max = core.text.repeat("x", name_bytes_max);
    try std.testing.expectEqualStrings(at_max, (try init(at_max)).name());
}

test "a name that a request line cannot carry names no model" {
    for ([_][]const u8{
        "claude opus",
        "claude&limit=1",
        "claude?limit=1",
        "claude#fragment",
        "claude=1",
        "claude\rx-injected: 1",
        "claude\nx-injected: 1",
        "claude\r\nx-injected: 1",
        "claude\x00opus",
        "claude%2f",
    }) |hostile| try std.testing.expectError(error.BadModelName, init(hostile));

    for ([_][]const u8{
        "claude-opus-4-8",
        "claude-haiku-4-5-20251001",
        "gpt-5.6-sol",
        "text-embedding-3-large",
        "ft:gpt-5.6-sol:org:suffix",
    }) |accepted| try std.testing.expectEqualStrings(accepted, (try init(accepted)).name());
}

test eql {
    const fetched = init("claude-opus-5") catch unreachable;
    var described = fetched;
    described.context_window = 1_000_000;

    var twin = init("claude-opus-5") catch unreachable;
    try std.testing.expect(fetched.eql(&twin));
    try std.testing.expect(!fetched.eql(&described));

    twin.tokens_max = 128_000;
    try std.testing.expect(!fetched.eql(&twin));
    twin.tokens_max = null;
    twin.addEffort(.high);
    try std.testing.expect(!fetched.eql(&twin));

    var other = init("claude-sonnet-4-6") catch unreachable;
    other.addEffort(.high);
    try std.testing.expect(!twin.eql(&other));

    var denied = init("claude-opus-5") catch unreachable;
    denied.efforts_denied = true;
    try std.testing.expect(!fetched.eql(&denied));

    var thinks = init("claude-opus-5") catch unreachable;
    thinks.thinking = .supported;
    try std.testing.expect(!fetched.eql(&thinks));

    var aliased = init("claude-opus-5") catch unreachable;
    aliased.serveAs("claude-opus-5-20260101") catch unreachable;
    try std.testing.expect(!fetched.eql(&aliased));
    try std.testing.expect(!aliased.eql(&fetched));
    var realiased = aliased;
    try std.testing.expect(aliased.eql(&realiased));
    try realiased.serveAs("claude-opus-5-20260202");
    try std.testing.expect(!aliased.eql(&realiased));
}

test "a model serves its name and its stated alias and no other name" {
    var model = try init("grok-4.20");
    try std.testing.expect(model.serves("grok-4.20"));
    try std.testing.expect(!model.serves(""));
    try std.testing.expect(!model.serves("grok-4.20-0309-reasoning"));

    try model.serveAs("grok-4.20-0309-reasoning");
    try std.testing.expectEqualStrings("grok-4.20-0309-reasoning", model.servedName().?);
    try std.testing.expect(model.serves("grok-4.20"));
    try std.testing.expect(model.serves("grok-4.20-0309-reasoning"));
    try std.testing.expect(!model.serves("grok-4.20-0309"));
}

test "a prefix names the model and its alias, and a name past the limit refuses it" {
    var model = try init("qwen");
    model.context_window = 131_072;
    try model.serveAs("unsloth/Qwen3-GGUF");
    const named = try model.prefixed("llama");
    try std.testing.expectEqualStrings("llama/qwen", named.name());
    try std.testing.expectEqualStrings("llama/unsloth/Qwen3-GGUF", named.servedName().?);
    try std.testing.expectEqual(@as(?u64, 131_072), named.context_window);

    const long = try init(core.text.repeat("x", name_bytes_max - 2));
    try std.testing.expectError(error.BadModelName, long.prefixed("ab"));
    try std.testing.expectEqual(name_bytes_max, (try long.prefixed("a")).name().len);
}

test "serveAs refuses an invalid alias and keeps the stated alias" {
    var model = try init("grok-4.20");
    try model.serveAs("grok-4.20-0309-reasoning");
    for ([_][]const u8{ "", "grok 4", core.text.repeat("x", name_bytes_max + 1) }) |invalid|
        try std.testing.expectError(error.BadModelName, model.serveAs(invalid));
    try std.testing.expectEqualStrings("grok-4.20-0309-reasoning", model.servedName().?);
}

test "a fold takes the nearest level and prefers the lower one on a tie" {
    var model = try init("folds");
    model.addEffort(.low);
    model.addEffort(.medium);
    model.addEffort(.high);

    try std.testing.expectEqual(core.Provider.Effort.high, model.fold(.high).?);
    try std.testing.expectEqual(core.Provider.Effort.high, model.fold(.max).?);
    try std.testing.expectEqual(core.Provider.Effort.high, model.fold(.xhigh).?);

    var raised = try init("raised");
    raised.addEffort(.medium);
    raised.addEffort(.high);
    try std.testing.expectEqual(core.Provider.Effort.medium, raised.fold(.low).?);

    var gapped = try init("gapped");
    gapped.addEffort(.low);
    gapped.addEffort(.max);
    try std.testing.expectEqual(core.Provider.Effort.max, gapped.fold(.xhigh).?);
    try std.testing.expectEqual(core.Provider.Effort.low, gapped.fold(.medium).?);

    var tied = try init("tied");
    tied.addEffort(.low);
    tied.addEffort(.high);
    try std.testing.expectEqual(core.Provider.Effort.low, tied.fold(.medium).?);

    for ([_]core.Provider.Effort{ .low, .high }) |named| {
        var single = try init("single");
        single.addEffort(named);
        for (comptime std.enums.values(core.Provider.Effort)) |level|
            try std.testing.expectEqual(named, single.fold(level).?);
    }

    const bare = try init("bare");
    try std.testing.expect(bare.fold(.high) == null);
    try std.testing.expect(bare.fold(.low) == null);
}

test "an unknown thinking state folds every level like a supported one" {
    var model = try init("thinks");
    model.addEffort(.low);
    model.addEffort(.max);

    for ([_]Thinking{ .supported, .unknown }) |state| {
        model.thinking = state;
        try std.testing.expectEqual(core.Provider.Effort.low, model.fold(.low).?);
        try std.testing.expectEqual(core.Provider.Effort.max, model.fold(.xhigh).?);
    }
}

test takesEffort {
    var model = try init("denies");
    model.addEffort(.high);
    try std.testing.expect(model.takesEffort());
    try std.testing.expectEqual(core.Provider.Effort.high, model.fold(.high).?);

    model.thinking = .unsupported;
    try std.testing.expect(!model.takesEffort());
    try std.testing.expect(model.fold(.high) == null);

    model.thinking = .supported;
    model.efforts_denied = true;
    try std.testing.expect(!model.takesEffort());
    try std.testing.expect(model.fold(.high) == null);
}

test outputLimitUnknown {
    var model = try init("claude-opus-5");
    try std.testing.expect(model.outputLimitUnknown(&Account.table[testing.anthropic_claude]));
    try std.testing.expect(!model.outputLimitUnknown(&Account.table[testing.openai_codex]));

    model.tokens_max = 64_000;
    for (&Account.table) |*account| try std.testing.expect(!model.outputLimitUnknown(account));
}
