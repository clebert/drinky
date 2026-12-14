const std = @import("std");

const providers = @import("providers");

const json_store = @import("json_store.zig");
const store = @import("oauth/store.zig");
const testing = @import("testing.zig");

const Key = @This();

gpa: std.mem.Allocator,
io: std.Io,
path: []const u8,
account: []const u8,
held: ?Held,
mutex: std.Io.Mutex,

pub const Options = struct {
    path: []const u8,
    account: []const u8,
};

const Held = struct { value: []const u8, storage: std.meta.Tag(store.Commit) };

const vtable: providers.Credential.VTable = .{ .token = token, .renew = renew };

pub fn init(gpa: std.mem.Allocator, io: std.Io, options: *const Options) error{OutOfMemory}!Key {
    return .{
        .gpa = gpa,
        .io = io,
        .path = try gpa.dupe(u8, options.path),
        .account = options.account,
        .held = null,
        .mutex = .init,
    };
}

pub fn deinit(self: *Key) void {
    if (self.held) |held| self.gpa.free(held.value);
    self.gpa.free(self.path);
}

pub fn load(self: *Key) store.Error!void {
    const loaded = try self.read(self.gpa) orelse return;
    self.replace(loaded, .saved);
}

fn replace(self: *Key, value: []const u8, storage: std.meta.Tag(store.Commit)) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.held) |held| self.gpa.free(held.value);
    self.held = .{ .value = value, .storage = storage };
}

pub fn signedIn(self: *Key) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.held != null;
}

pub fn holds(self: *Key, value: []const u8) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const held = self.held orelse return false;
    return std.mem.eql(u8, held.value, value);
}

pub fn copy(self: *Key, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const held = self.held orelse return null;
    return try gpa.dupe(u8, held.value);
}

pub fn lockForModels(
    self: *Key,
    attempted: ?*const providers.Credential.Token,
) store.ModelLockError!?json_store.Transaction {
    {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        const held = self.held orelse return error.NotAuthenticated;
        if (held.storage == .memory_only) return null;
    }
    return try store.lockSaved(store.ApiKey, self.gpa, self.io, &.{
        .path = self.path,
        .account = self.account,
    }, attempted);
}

pub fn stored(self: *Key, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    const maybe_read = self.read(gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return maybe_read orelse self.copy(gpa);
}

pub fn reload(self: *Key) error{OutOfMemory}!bool {
    const maybe_read = self.read(self.gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const fresh = maybe_read orelse return false;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.held) |*held| {
        if (std.mem.eql(u8, held.value, fresh)) {
            held.storage = .saved;
            self.gpa.free(fresh);
            return false;
        }
        self.gpa.free(held.value);
    }
    self.held = .{ .value = fresh, .storage = .saved };
    return true;
}

pub fn commit(self: *Key, value: []const u8) error{OutOfMemory}!store.Commit {
    const owned = try self.gpa.dupe(u8, value);
    errdefer self.gpa.free(owned);
    const committed = try self.save(value);
    self.replace(owned, committed);
    return committed;
}

fn save(self: *Key, value: []const u8) error{OutOfMemory}!store.Commit {
    const protection = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(protection);
    json_store.save(self.gpa, self.io, &.{
        .path = self.path,
        .key = self.account,
    }, store.ApiKey{ .api_key = value }, .{}) catch |err| {
        const save_error: store.Error = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CorruptStore => error.BadCredentials,
            else => |other| other,
        };
        return .{ .memory_only = .{ .path = self.path, .save_error = save_error } };
    };
    return .{ .saved = self.path };
}

pub fn remove(self: *Key) store.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    json_store.remove(self.gpa, self.io, &.{ .path = self.path, .key = self.account }) catch |err|
        switch (err) {
            error.CorruptStore => return error.BadCredentials,
            else => |other| return other,
        };
    if (self.held) |held| self.gpa.free(held.value);
    self.held = null;
}

pub fn credential(self: *Key) providers.Credential {
    return .{ .ptr = self, .vtable = &vtable };
}

fn read(self: *Key, gpa: std.mem.Allocator) store.Error!?[]u8 {
    var file = (json_store.open(self.gpa, self.io, self.path) catch |err| switch (err) {
        error.CorruptStore => return error.BadCredentials,
        else => |other| return other,
    }) orelse return null;
    defer file.deinit();
    const maybe_entry = file.checkedEntry(self.account) catch return error.BadCredentials;
    const entry = maybe_entry orelse return null;
    const value = providers.json.string(entry.getPtr("api_key")) orelse
        return error.BadCredentials;
    return try gpa.dupe(u8, value);
}

fn token(
    ptr: *anyopaque,
    gpa: std.mem.Allocator,
) providers.Credential.Error!?providers.Credential.Token {
    const self: *Key = @ptrCast(@alignCast(ptr));
    return .{ .value = try self.copy(gpa) orelse return null };
}

fn renew(_: *anyopaque, _: *const providers.Credential.Token) providers.Credential.Error!bool {
    return false;
}

test "load distinguishes absent, malformed, and valid API key entries" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    var key = try Key.init(std.testing.allocator, io, &.{ .path = path, .account = "deepseek" });
    defer key.deinit();

    try testing.writeStore(io, &tmp, "{}");
    try key.load();
    try std.testing.expect(!key.signedIn());

    try testing.writeStore(io, &tmp, "{\"deepseek\":false}");
    try std.testing.expectError(error.BadCredentials, key.load());
    try std.testing.expect(!key.signedIn());

    try testing.writeStore(io, &tmp, "{\"deepseek\":{\"api_key\":\"sk-test\"}}");
    try key.load();
    try std.testing.expect(key.holds("sk-test"));
}
