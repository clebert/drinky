const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const Key = @import("Key.zig");
const store = @import("oauth/store.zig");
const testing = @import("testing.zig");

const Servers = @This();

gpa: std.mem.Allocator,
io: std.Io,
auth_path: []const u8,
entries: std.ArrayList(Entry),
holders: std.ArrayList(*Held),

pub const name_bytes_max = 32;
pub const id_bytes_max = account_id.len + "/".len + name_bytes_max;

const account_id = Account.table[Account.server_row].id;

pub const Server = struct {
    name: []const u8,
    base_url: []const u8,
    efforts: Efforts = .initFill(null),

    pub const Efforts = std.EnumArray(core.Provider.Effort, ?[]const u8);

    pub fn levels(self: *const Server) std.EnumSet(core.Provider.Effort) {
        var mapped: std.EnumSet(core.Provider.Effort) = .empty;
        for (std.enums.values(core.Provider.Effort)) |level| {
            if (self.efforts.get(level) != null) mapped.insert(level);
        }
        return if (mapped.count() == 0) .full else mapped;
    }

    pub fn words(self: *const Server) providers.Responses.Efforts {
        var named = providers.Responses.effort_names;
        for (std.enums.values(core.Provider.Effort)) |level| {
            if (self.efforts.get(level)) |word| named.set(level, word);
        }
        return named;
    }

    fn copy(self: *const Server, arena: std.mem.Allocator) error{OutOfMemory}!Server {
        var copied: Server = .{
            .name = try arena.dupe(u8, self.name),
            .base_url = try arena.dupe(u8, self.base_url),
        };
        for (std.enums.values(core.Provider.Effort)) |level| {
            const word = self.efforts.get(level) orelse continue;
            copied.efforts.set(level, try arena.dupe(u8, word));
        }
        return copied;
    }
};

pub const Name = struct {
    buffer: [name_bytes_max]u8,
    length: u8,

    pub fn init(name: []const u8) ?Name {
        if (!validName(name)) return null;
        var result: Name = .{ .buffer = @splat(0), .length = @intCast(name.len) };
        @memcpy(result.buffer[0..name.len], name);
        return result;
    }

    pub fn text(self: *const Name) []const u8 {
        return self.buffer[0..self.length];
    }
};

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    server: Server,
    held: *Held,
    load_error: ?store.Error,

    pub fn key(self: *const Entry) *Key {
        return &self.held.key;
    }
};

const Held = struct {
    key: Key,
    id: []u8,

    fn create(
        gpa: std.mem.Allocator,
        io: std.Io,
        options: *const struct { auth_path: []const u8, name: []const u8 },
    ) error{OutOfMemory}!*Held {
        const held = try gpa.create(Held);
        errdefer gpa.destroy(held);
        var id_buffer: [id_bytes_max]u8 = undefined;
        held.id = try gpa.dupe(u8, entryId(&id_buffer, options.name));
        errdefer gpa.free(held.id);
        held.key = try Key.init(gpa, io, &.{ .path = options.auth_path, .account = held.id });
        return held;
    }

    fn destroy(self: *Held, gpa: std.mem.Allocator) void {
        self.key.deinit();
        gpa.free(self.id);
        gpa.destroy(self);
    }
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > name_bytes_max) return false;
    for (name) |byte| {
        const safe = std.ascii.isAlphanumeric(byte) or
            std.mem.findScalar(u8, "-._~:", byte) != null;
        if (!safe) return false;
    }
    return true;
}

pub fn entryId(buffer: *[id_bytes_max]u8, name: []const u8) []const u8 {
    std.debug.assert(validName(name));
    return std.mem.print(buffer, "{s}/{s}", .{ account_id, name }) catch unreachable;
}

pub fn serverOf(model_name: []const u8) ?[]const u8 {
    const slash = std.mem.findScalar(u8, model_name, '/') orelse return null;
    return model_name[0..slash];
}

pub fn init(gpa: std.mem.Allocator, io: std.Io, auth_path: []const u8) Servers {
    return .{
        .gpa = gpa,
        .io = io,
        .auth_path = auth_path,
        .entries = .empty,
        .holders = .empty,
    };
}

pub fn deinit(self: *Servers) void {
    for (self.entries.items) |*entry| entry.arena.deinit();
    self.entries.deinit(self.gpa);
    self.destroyHoldersFrom(0);
    self.holders.deinit(self.gpa);
}

fn destroyHoldersFrom(self: *Servers, first: usize) void {
    for (self.holders.items[first..]) |held| held.destroy(self.gpa);
    self.holders.shrinkRetainingCapacity(first);
}

pub fn set(self: *Servers, servers: []const Server) error{OutOfMemory}!void {
    var next: std.ArrayList(Entry) = try .initCapacity(self.gpa, servers.len);
    defer next.deinit(self.gpa);
    const first_new = self.holders.items.len;
    errdefer {
        for (next.items) |*entry| entry.arena.deinit();
        self.destroyHoldersFrom(first_new);
    }
    for (servers) |*server| {
        std.debug.assert(validName(server.name));
        for (next.items) |*earlier|
            std.debug.assert(!std.mem.eql(u8, earlier.server.name, server.name));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena.deinit();
        const copied = try server.copy(arena.allocator());
        const entry: Entry = if (self.find(server.name)) |kept| .{
            .arena = arena,
            .server = copied,
            .held = kept.held,
            .load_error = kept.load_error,
        } else created: {
            try self.holders.ensureUnusedCapacity(self.gpa, 1);
            const held = try Held.create(self.gpa, self.io, &.{
                .auth_path = self.auth_path,
                .name = server.name,
            });
            self.holders.appendAssumeCapacity(held);
            var load_error: ?store.Error = null;
            held.key.load() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => load_error = err,
            };
            break :created .{
                .arena = arena,
                .server = copied,
                .held = held,
                .load_error = load_error,
            };
        };
        next.appendAssumeCapacity(entry);
    }
    try self.entries.ensureTotalCapacity(self.gpa, next.items.len);
    for (self.entries.items) |*entry| entry.arena.deinit();
    self.entries.clearRetainingCapacity();
    self.entries.appendSliceAssumeCapacity(next.items);
}

pub fn find(self: *const Servers, name: []const u8) ?*Entry {
    for (self.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.server.name, name)) return entry;
    }
    return null;
}

pub fn signedIn(self: *const Servers) bool {
    for (self.entries.items) |*entry| {
        if (entry.key().signedIn()) return true;
    }
    return false;
}

pub fn reload(self: *Servers) error{OutOfMemory}!void {
    for (self.entries.items) |*entry| {
        if (entry.key().signedIn()) continue;
        entry.load_error = null;
        entry.key().load() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => entry.load_error = err,
        };
    }
}

test "a server name takes the characters of a model name without a slash, up to its limit" {
    for ([_][]const u8{ "llama", "mlx_2", "studio.lan", "x~y:z" }) |name|
        try std.testing.expect(validName(name));
    const over = core.text.repeat("x", name_bytes_max + 1);
    for ([_][]const u8{ "", "ll/ama", "a b", "a?b", over }) |name|
        try std.testing.expect(!validName(name));
    try std.testing.expect(validName(core.text.repeat("x", name_bytes_max)));
    try std.testing.expectEqualStrings("llama", Name.init("llama").?.text());
    try std.testing.expect(Name.init("ll/ama") == null);
}

test "a server without effort words offers every level, and one with words only those" {
    const unmapped: Server = .{ .name = "llama", .base_url = "http://a/v1" };
    try std.testing.expect(unmapped.levels().eql(.full));
    try std.testing.expectEqualStrings("medium", unmapped.words().get(.medium));

    var mapped: Server = .{ .name = "llama", .base_url = "http://a/v1" };
    mapped.efforts.set(.low, "low");
    mapped.efforts.set(.max, "xhigh");
    const levels = mapped.levels();
    try std.testing.expectEqual(@as(usize, 2), levels.count());
    try std.testing.expect(levels.contains(.low) and levels.contains(.max));
    try std.testing.expectEqualStrings("xhigh", mapped.words().get(.max));
}

test "a set keeps the key of a remaining server and loads the key of a new one" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkServerUpdate,
        .{},
    );
}

fn checkServerUpdate(gpa: std.mem.Allocator) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeStore(io, &tmp, "{\"server/mlx\":{\"api_key\":\"sk-mlx\"}}");
    var path_buffer: [128]u8 = undefined;
    const auth_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    var servers = Servers.init(gpa, io, auth_path);
    defer servers.deinit();

    const initial: Server = .{ .name = "llama", .base_url = "http://a/v1" };
    try servers.set(&.{initial});
    const llama = servers.find("llama").?.key();
    try std.testing.expect(!servers.signedIn());
    _ = try llama.commit("none");

    servers.set(&.{
        .{ .name = "mlx", .base_url = "http://b/v1" },
        .{ .name = "llama", .base_url = "http://c/v1" },
    }) catch |err| {
        const kept = servers.find("llama").?;
        try std.testing.expectEqual(llama, kept.key());
        try std.testing.expectEqualStrings(initial.base_url, kept.server.base_url);
        try std.testing.expect(llama.holds("none"));
        try std.testing.expect(servers.find("mlx") == null);
        return err;
    };
    try std.testing.expectEqual(llama, servers.find("llama").?.key());
    try std.testing.expectEqualStrings("http://c/v1", servers.find("llama").?.server.base_url);
    try std.testing.expect(servers.find("mlx").?.key().holds("sk-mlx"));
    try std.testing.expectEqualStrings("mlx", servers.entries.items[0].server.name);

    try servers.set(&.{});
    try std.testing.expect(servers.find("llama") == null);
    try std.testing.expect(!servers.signedIn());
    try servers.set(&.{initial});
    try std.testing.expect(servers.find("llama").?.key() != llama);
    try std.testing.expect(llama.holds("none"));
}
