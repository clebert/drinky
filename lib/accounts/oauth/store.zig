const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json_store = @import("../json_store.zig");
const testing = @import("../testing.zig");
const callback = @import("callback.zig");
const login = @import("login.zig");
const wire = @import("wire.zig");

const refresh_lock_default: json_store.LockOptions = .{ .wait_ms = 5 * std.time.ms_per_s };
const commit_lock_wait_ms = 2 * std.time.ms_per_s;

pub const SignInError = login.ReceiveError || wire.Error || json_store.SaveError ||
    std.Io.RandomSecureError || error{ StateMismatch, InvalidSavedEntry };

pub const Error = json_store.SaveError || error{ BadCredentials, NotAuthenticated };

pub const ModelLockError = Error || error{CredentialChanged};

pub const Commit = union(enum) {
    saved: []const u8,
    memory_only: struct {
        path: []const u8,
        save_error: Error,
    },
};

pub const Revocation = enum { not_targeted, confirmed, unconfirmed, unavailable };

pub const SignIn = enum { callback, registration, device };

pub const Secret = enum { access_token, api_key };

pub const ApiKey = struct {
    api_key: []const u8,

    fn deinit(self: ApiKey, gpa: std.mem.Allocator) void {
        gpa.free(self.api_key);
    }
};

pub const Options = struct {
    directories: json_store.Directories,
    account: []const u8,
    link: wire.Link,
};

pub const TokenError = wire.Error || Block;

const AccountFile = struct { path: []const u8, account: []const u8 };

const Block = error{
    BadCredentials,
    NotAuthenticated,
    TokenGrantRejected,
    CredentialStoreFailed,
};

fn credentialError(failure: TokenError) providers.Credential.Error {
    return switch (failure) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.CredentialStoreFailed => error.CredentialStoreFailed,
        error.InvalidClientConfiguration => error.InvalidClientConfiguration,
        error.NotAuthenticated => error.NotAuthenticated,
        error.BadCredentials,
        error.TokenGrantRejected,
        error.BadDeviceResponse,
        error.MissingApiKey,
        error.AuthorizationPending,
        error.SlowDown,
        error.AuthorizationDenied,
        error.DeviceCodeExpired,
        => error.Rejected,
        error.TokenRequestFailed,
        error.TokenServiceUnavailable,
        error.TokenResponseTooLarge,
        error.BadTokenResponse,
        error.MissingAccessToken,
        error.MissingRefreshToken,
        error.MissingExpiry,
        error.MissingAccountId,
        => error.Network,
        inline else => |cause| network: {
            comptime core.error_set.requireMember(providers.Transport.Error, cause);
            break :network error.Network;
        },
    };
}

fn openStore(gpa: std.mem.Allocator, io: std.Io, path: []const u8) Error!?json_store.File {
    return json_store.open(gpa, io, path) catch |err| switch (err) {
        error.CorruptStore => return error.BadCredentials,
        else => |other| return other,
    };
}

fn beforeGrantError(err: Error) TokenError {
    return if (err == error.StoreBusy) error.TokenServiceUnavailable else storageError(err);
}

pub fn storageError(err: Error) TokenError {
    return switch (err) {
        error.Canceled, error.OutOfMemory, error.NotAuthenticated => |known| known,
        else => error.CredentialStoreFailed,
    };
}

pub fn borrowEntry(
    comptime Tokens: type,
    entry: *const std.json.ObjectMap,
) error{BadCredentials}!Tokens {
    var tokens: Tokens = undefined;
    const info = @typeInfo(Tokens).@"struct";
    inline for (info.field_names, info.field_types) |name, field_type| {
        const value = entry.getPtr(name);
        @field(tokens, name) = if (comptime field_type == []const u8)
            providers.json.string(value) orelse return error.BadCredentials
        else
            providers.json.integer(value) orelse return error.BadCredentials;
    }
    if (@hasDecl(Tokens, "valid") and !tokens.valid()) return error.BadCredentials;
    return tokens;
}

pub fn lockSaved(
    comptime Tokens: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    location: *const AccountFile,
    attempted: ?*const providers.Credential.Token,
) ModelLockError!json_store.Transaction {
    var transaction = try json_store.Transaction.begin(gpa, io, &.{
        .path = location.path,
        .key = location.account,
    }, .{});
    errdefer transaction.deinit();
    var file = try transaction.read() orelse return error.NotAuthenticated;
    defer file.deinit();
    const entry = try file.checkedEntry(location.account) orelse return error.NotAuthenticated;
    const saved = try borrowEntry(Tokens, entry);
    const used = attempted orelse return transaction;
    if (Tokens == ApiKey) {
        if (!std.mem.eql(u8, saved.api_key, used.value)) return error.CredentialChanged;
    } else if (@hasField(Tokens, "account_id")) {
        const account_id = used.account_id orelse return error.CredentialChanged;
        if (!std.mem.eql(u8, saved.account_id, account_id)) return error.CredentialChanged;
    } else if (@hasField(Tokens, "client_id")) {
        const id = used.account_id orelse return error.CredentialChanged;
        if (!matchesModelAccount(Tokens, &saved, id)) return error.CredentialChanged;
    }
    return transaction;
}

fn matchesModelAccount(comptime Tokens: type, tokens: *const Tokens, id: []const u8) bool {
    const client, const subject = std.mem.cutScalar(u8, id, 0) orelse return false;
    return std.mem.eql(u8, tokens.client_id, client) and std.mem.eql(u8, tokens.subject, subject);
}

pub fn removeLocked(
    gpa: std.mem.Allocator,
    io: std.Io,
    location: *const AccountFile,
) Error!json_store.Transaction {
    var transaction = try json_store.Transaction.begin(gpa, io, &.{
        .path = location.path,
        .key = location.account,
    }, .{});
    errdefer transaction.deinit();
    transaction.write(null, .{}) catch |err| switch (err) {
        error.CorruptStore => return error.BadCredentials,
        else => |other| return other,
    };
    return transaction;
}

pub fn refreshLockPath(
    gpa: std.mem.Allocator,
    options: *const AccountFile,
) error{OutOfMemory}![]u8 {
    return gpa.print("{s}.{s}.lock", .{ options.path, options.account });
}

pub fn Store(comptime Flow: type) type {
    return struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        link: wire.Link,
        path: []const u8,
        account: []const u8,
        tokens: ?Tokens,
        status: Status,
        permit: std.Io.Semaphore,

        const Self = @This();

        pub const flow = Flow;

        const Tokens = switch (Flow.secret) {
            .access_token => Flow.Tokens,
            .api_key => ApiKey,
        };

        const registration = switch (Flow.sign_in) {
            .registration => true,
            .callback, .device => false,
        };

        const Attempt = struct {
            models: bool = false,
            rejected: ?*const providers.Credential.Token = null,
            failure: ?Block = null,
        };

        const Grant = union(enum) { pending, failed, received: *const Tokens };

        const Status = switch (Flow.secret) {
            .api_key => enum { ready, memory_only },
            .access_token => union(enum) { ready, renew, access_only: Denial, blocked: Denial },
        };

        const Denial = enum {
            signed_out,
            access_rejected,
            grant_rejected,
            access_unsaved,
            rotation_unsaved,

            fn cause(self: Denial) Block {
                return switch (self) {
                    .signed_out => error.NotAuthenticated,
                    .access_rejected => error.BadCredentials,
                    .grant_rejected => error.TokenGrantRejected,
                    .access_unsaved, .rotation_unsaved => error.CredentialStoreFailed,
                };
            }
        };

        const credential_vtable: providers.Credential.VTable = .{
            .token = token,
            .renew = renew,
            .reject = switch (Flow.secret) {
                .access_token => reject,
                .api_key => null,
            },
        };

        const DevicePoller = struct {
            store: *Self,
            device_code: []const u8,

            const vtable: login.Poller(Tokens).VTable = .{ .poll = poll };

            fn poller(self: *DevicePoller) login.Poller(Tokens) {
                return .{ .ptr = self, .vtable = &vtable };
            }

            fn poll(ptr: *anyopaque) wire.Error!login.Poll(Tokens) {
                const self: *DevicePoller = @ptrCast(@alignCast(ptr));
                const store = self.store;
                return Flow.poll(store.gpa, store.io, &store.link, self.device_code);
            }
        };

        pub fn init(
            gpa: std.mem.Allocator,
            io: std.Io,
            options: *const Options,
        ) error{OutOfMemory}!Self {
            return .{
                .gpa = gpa,
                .io = io,
                .link = options.link,
                .path = try json_store.locate(gpa, &options.directories, .auth),
                .account = options.account,
                .tokens = null,
                .status = .ready,
                .permit = .{ .permits = 1 },
            };
        }

        pub fn deinit(self: *Self) void {
            if (self.tokens) |tokens| tokens.deinit(self.gpa);
            self.gpa.free(self.path);
        }

        pub fn load(self: *Self) Error!bool {
            var file = (try openStore(self.gpa, self.io, self.path)) orelse return false;
            defer file.deinit();
            const entry = file.checkedEntry(self.account) catch return error.BadCredentials;
            return self.loadEntry(entry orelse return false);
        }

        pub fn reload(self: *Self) Error!void {
            self.permit.waitUncancelable(self.io);
            defer self.permit.post(self.io);
            _ = try self.load();
        }

        pub fn signedIn(self: *Self) bool {
            self.permit.waitUncancelable(self.io);
            defer self.permit.post(self.io);
            return self.tokens != null;
        }

        fn lockForRequest(self: *Self) std.Io.Cancelable!void {
            try self.io.checkCancel();
            try self.permit.wait(self.io);
        }

        fn reject(
            ptr: *anyopaque,
            attempted: *const providers.Credential.Token,
        ) std.Io.Cancelable!void {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.rejectBefore(&.unbounded, attempted);
        }

        pub fn rejectBefore(
            self: *Self,
            deadline: *const core.timeout.Deadline,
            attempted: *const providers.Credential.Token,
        ) std.Io.Cancelable!void {
            switch (comptime Flow.secret) {
                .api_key => unreachable,
                .access_token => {},
            }
            try self.io.checkCancel();
            if (deadline.expired(self.io)) return;
            const timeout: std.Io.Timeout = if (deadline.at) |at|
                .{ .deadline = .{ .clock = .awake, .raw = at } }
            else
                .none;
            self.permit.waitTimeout(self.io, timeout) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.Timeout => return,
            };
            defer self.permit.post(self.io);
            if (!deadline.expired(self.io) and self.sameAccess(attempted))
                self.invalidateAccess(.reject);
        }

        fn invalidateAccess(self: *Self, action: enum { reject, renew }) void {
            self.status = switch (self.status) {
                .access_only, .blocked => |denial| .{ .blocked = denial },
                .ready, .renew => switch (action) {
                    .reject => .{ .blocked = .access_rejected },
                    .renew => .renew,
                },
            };
        }

        pub fn credential(self: *Self) providers.Credential {
            return .{ .ptr = self, .vtable = &credential_vtable };
        }

        fn token(
            ptr: *anyopaque,
            gpa: std.mem.Allocator,
        ) providers.Credential.Error!?providers.Credential.Token {
            const self: *Self = @ptrCast(@alignCast(ptr));
            return self.accessToken(gpa) catch |err| {
                if (err == error.NotAuthenticated) return null;
                return credentialError(err);
            };
        }

        pub fn lockForModels(
            self: *Self,
            attempted: ?*const providers.Credential.Token,
        ) ModelLockError!?json_store.Transaction {
            switch (comptime Flow.secret) {
                .access_token => {},
                .api_key => {
                    try self.lockForRequest();
                    defer self.permit.post(self.io);
                    if (self.status == .memory_only) return null;
                },
            }
            return try lockSaved(Tokens, self.gpa, self.io, &.{
                .path = self.path,
                .account = self.account,
            }, attempted);
        }

        pub fn modelToken(
            self: *Self,
            deadline: *const core.timeout.Deadline,
            secrets: *std.heap.ArenaAllocator,
            rejected: ?*const providers.Credential.Token,
        ) TokenError!?providers.Credential.Token {
            var attempt: Attempt = .{ .models = true, .rejected = rejected };
            const args = .{ self, secrets.allocator(), &attempt };
            return deadline.run(self.io, acquire, args, null) catch |err| {
                if (err == error.Timeout) return attempt.failure orelse err;
                return err;
            };
        }

        pub fn accessToken(
            self: *Self,
            gpa: std.mem.Allocator,
        ) TokenError!providers.Credential.Token {
            var attempt: Attempt = .{};
            return try self.acquire(gpa, &attempt) orelse error.NotAuthenticated;
        }

        fn acquire(
            self: *Self,
            gpa: std.mem.Allocator,
            attempt: *Attempt,
        ) TokenError!?providers.Credential.Token {
            try self.lockForRequest();
            defer self.permit.post(self.io);
            if (self.tokens == null) return null;
            switch (comptime Flow.secret) {
                .api_key => return .{ .value = try gpa.dupe(u8, self.tokens.?.api_key) },
                .access_token => try self.prepare(attempt),
            }
            const tokens = &self.tokens.?;
            const value = try gpa.dupe(u8, tokens.access);
            errdefer gpa.free(value);
            return .{
                .value = value,
                .account_id = if (@hasField(Tokens, "account_id"))
                    try gpa.dupe(u8, tokens.account_id)
                else if (registration and attempt.models)
                    try gpa.print("{s}\x00{s}", .{ tokens.client_id, tokens.subject })
                else
                    null,
            };
        }

        fn renew(
            ptr: *anyopaque,
            attempted: *const providers.Credential.Token,
        ) providers.Credential.Error!bool {
            const self: *Self = @ptrCast(@alignCast(ptr));
            switch (comptime Flow.secret) {
                .api_key => return false,
                .access_token => {},
            }
            try self.lockForRequest();
            defer self.permit.post(self.io);
            if (self.tokens == null) return false;
            var attempt: Attempt = .{ .rejected = attempted };
            self.prepare(&attempt) catch |err| return credentialError(err);
            return true;
        }

        fn prepare(self: *Self, attempt: *Attempt) TokenError!void {
            if (attempt.rejected) |rejected| {
                if (self.sameAccess(rejected)) self.invalidateAccess(.renew);
            }
            if (self.status == .access_only and self.needsRefresh()) self.invalidateAccess(.renew);
            if (self.status == .blocked) {
                const loaded = self.load() catch |err| return storageError(err);
                if (!loaded) return self.status.blocked.cause();
            }
            if (self.status == .access_only or !self.needsRefresh()) return;
            const args = .{ self, &attempt.failure };
            core.timeout.run(self.io, self.window(), refresh, args, null) catch |err| {
                if (err != error.Timeout) return err;
                return attempt.failure orelse error.TokenServiceUnavailable;
            };
        }

        pub fn signIn(self: *Self, context: *const login.Context) SignInError!Commit {
            const tokens = switch (comptime Flow.sign_in) {
                .callback => try self.receiveTokens(context),
                .registration => try Flow.register(self.gpa, self.io, &self.link, context, &.{
                    .path = self.path,
                    .account = self.account,
                }),
                .device => try self.pollTokens(context),
            };
            self.permit.wait(self.io) catch |err| {
                tokens.deinit(self.gpa);
                return err;
            };
            defer self.permit.post(self.io);
            switch (comptime Flow.secret) {
                .access_token => {
                    errdefer tokens.deinit(self.gpa);
                    var transaction = try self.begin(.{ .wait_ms = commit_lock_wait_ms });
                    defer transaction.deinit();
                    if (registration) {
                        var file = try transaction.read() orelse return error.BadCredentials;
                        defer file.deinit();
                        if (try file.checkedEntry(self.account) != null)
                            return error.BadCredentials;
                    }
                    try transaction.write(tokens, .{});
                    self.replace(tokens);
                },
                .api_key => {
                    self.replace(tokens);
                    json_store.save(self.gpa, self.io, &.{
                        .path = self.path,
                        .key = self.account,
                    }, tokens, .{}) catch |err| {
                        const save_error: Error = switch (err) {
                            error.OutOfMemory => return err,
                            error.CorruptStore => error.BadCredentials,
                            else => |other| other,
                        };
                        self.status = .memory_only;
                        return .{ .memory_only = .{ .path = self.path, .save_error = save_error } };
                    };
                },
            }
            return .{ .saved = self.path };
        }

        fn registrationForLogout(
            self: *const Self,
            file: *const json_store.File,
            target: ?*const Tokens,
        ) Error!?Tokens {
            const entry = try file.checkedEntry(self.account) orelse return null;
            const saved = try borrowEntry(Tokens, entry);
            const held = target orelse if (self.tokens) |*tokens| tokens else return null;
            if (!held.sameRegistration(&saved)) return null;
            if (target != null and !std.mem.eql(u8, held.refresh, saved.refresh)) return null;
            return saved;
        }

        fn revocationTarget(self: *Self) Error!?Tokens {
            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            self.permit.waitUncancelable(self.io);
            defer self.permit.post(self.io);
            var auth = try self.begin(.{});
            defer auth.deinit();
            if (try auth.read()) |existing| {
                var file = existing;
                defer file.deinit();
                if (try self.registrationForLogout(&file, null)) |*tokens|
                    return try self.dupeTokens(tokens);
            }
            self.replace(null);
            return null;
        }

        pub fn removeRegistrationLocked(
            self: *Self,
            comptime revoke: bool,
            remote: *Revocation,
        ) Error!?json_store.Transaction {
            remote.* = .not_targeted;
            const lock: ?std.Io.File = if (revoke)
                self.refreshLock(refresh_lock_default) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                }
            else
                null;
            defer if (lock) |file| file.close(self.io);
            const selected = if (lock != null)
                try self.revocationTarget() orelse return null
            else
                null;
            const target = if (selected) |*tokens| tokens else null;
            defer if (target) |tokens| tokens.deinit(self.gpa);
            if (target) |tokens| {
                const form = try Flow.revocationForm(self.gpa, tokens);
                defer self.gpa.free(form);
                remote.* = try Flow.revoke(self.gpa, self.io, self.link.transport, form);
            } else remote.* = if (revoke) .unconfirmed else .unavailable;

            const protection = self.io.swapCancelProtection(.blocked);
            defer _ = self.io.swapCancelProtection(protection);
            self.permit.waitUncancelable(self.io);
            defer self.permit.post(self.io);
            var auth = try self.begin(.{});
            errdefer auth.deinit();
            if (try auth.read()) |existing| {
                var file = existing;
                defer file.deinit();
                if (try self.registrationForLogout(&file, target) != null) {
                    try auth.write(null, .{});
                    self.replace(null);
                    return auth;
                }
            }
            auth.deinit();
            self.replace(null);
            return null;
        }

        pub fn signOutLocked(self: *Self) Error!json_store.Transaction {
            comptime std.debug.assert(!registration);
            try self.permit.wait(self.io);
            defer self.permit.post(self.io);
            const auth = try removeLocked(self.gpa, self.io, &.{
                .path = self.path,
                .account = self.account,
            });
            self.replace(null);
            return auth;
        }

        fn replace(self: *Self, tokens: ?Tokens) void {
            if (self.tokens) |old| old.deinit(self.gpa);
            self.tokens = tokens;
            self.status = .ready;
        }

        fn matches(tokens: *const Tokens, entry: *const std.json.ObjectMap) bool {
            const info = @typeInfo(Tokens).@"struct";
            inline for (info.field_names, info.field_types) |name, field_type| {
                const value = entry.get(name) orelse return false;
                if (comptime field_type == []const u8) {
                    if (value != .string or !std.mem.eql(u8, value.string, @field(tokens, name)))
                        return false;
                } else if (value != .integer or value.integer != @field(tokens, name)) return false;
            }
            return true;
        }

        fn sameAccess(self: *const Self, candidate: *const providers.Credential.Token) bool {
            const current = if (self.tokens) |*tokens| tokens else return false;
            if (!std.mem.eql(u8, current.access, candidate.value)) return false;
            if (registration) {
                const id = candidate.account_id orelse return true;
                return matchesModelAccount(Tokens, current, id);
            }
            if (!@hasField(Tokens, "account_id")) return candidate.account_id == null;
            return std.mem.eql(u8, current.account_id, candidate.account_id orelse return false);
        }

        fn adoptWinner(self: *Self, grant: Grant) TokenError!bool {
            if (grant == .received) {
                const kept = std.mem.eql(u8, self.tokens.?.refresh, grant.received.refresh);
                self.status = .{ .blocked = if (kept) .access_unsaved else .rotation_unsaved };
            }
            const changed = self.compareAndSave(grant) catch |err| {
                if (err == error.NotAuthenticated) self.status = .{ .blocked = .signed_out };
                return if (grant == .pending) beforeGrantError(err) else storageError(err);
            };
            if (changed and self.status == .blocked) return self.status.blocked.cause();
            return changed;
        }

        fn compareAndSave(self: *Self, grant: Grant) Error!bool {
            var transaction = switch (grant) {
                .pending => try self.begin(self.refreshLockOptions()),
                .failed => {
                    var file = try json_store.open(self.gpa, self.io, self.path) orelse
                        return error.NotAuthenticated;
                    defer file.deinit();
                    return self.adoptChange(&file);
                },
                .received => try self.begin(.{ .wait_ms = commit_lock_wait_ms }),
            };
            defer transaction.deinit();
            var file = try transaction.read() orelse return error.NotAuthenticated;
            defer file.deinit();
            if (try self.adoptChange(&file)) return true;
            if (grant == .received) try transaction.write(grant.received.*, .{});
            return false;
        }

        fn adoptChange(self: *Self, file: *const json_store.File) Error!bool {
            const entry = try file.checkedEntry(self.account) orelse return error.NotAuthenticated;
            if (matches(&self.tokens.?, entry)) return false;
            _ = try self.loadEntry(entry);
            return true;
        }

        fn candidateStatus(self: *const Self, entry: *const std.json.ObjectMap) Error!?Status {
            if (self.status == .ready) return .ready;
            const same_access = self.sameAccess(&.{
                .value = providers.json.string(entry.getPtr("access")) orelse
                    return error.BadCredentials,
                .account_id = if (@hasField(Tokens, "account_id"))
                    providers.json.string(entry.getPtr("account_id")) orelse
                        return error.BadCredentials
                else
                    null,
            });
            const denial = switch (self.status) {
                .ready => unreachable,
                .renew => return if (same_access) .renew else .ready,
                .blocked, .access_only => |denial| denial,
            };
            if (denial == .signed_out) return .ready;
            const grant = providers.json.string(entry.getPtr("refresh")) orelse
                return error.BadCredentials;
            if (!std.mem.eql(u8, grant, self.tokens.?.refresh))
                return if (same_access) .renew else .ready;
            const expiry = providers.json.integer(entry.getPtr("expires_ms")) orelse
                return error.BadCredentials;
            if (same_access) return null;
            return switch (denial) {
                .access_rejected, .access_unsaved => .ready,
                .grant_rejected, .rotation_unsaved => if (self.expired(expiry))
                    null
                else
                    .{ .access_only = denial },
                .signed_out => unreachable,
            };
        }

        fn loadEntry(self: *Self, entry: *const std.json.ObjectMap) Error!bool {
            const status: Status = switch (comptime Flow.secret) {
                .api_key => .ready,
                .access_token => try self.candidateStatus(entry) orelse return false,
            };
            const tokens = try borrowEntry(Tokens, entry);
            self.replace(try self.dupeTokens(&tokens));
            self.status = status;
            return true;
        }

        fn dupeTokens(self: *const Self, borrowed: *const Tokens) error{OutOfMemory}!Tokens {
            var tokens = borrowed.*;
            const info = @typeInfo(Tokens).@"struct";
            var filled: usize = 0;
            errdefer {
                inline for (info.field_names, info.field_types, 0..) |name, field_type, index| {
                    if (comptime field_type == []const u8) {
                        if (index < filled) self.gpa.free(@field(tokens, name));
                    }
                }
            }
            inline for (info.field_names, info.field_types, 0..) |name, field_type, index| {
                if (comptime field_type == []const u8) {
                    @field(tokens, name) = try self.gpa.dupe(u8, @field(tokens, name));
                }
                filled = index + 1;
            }
            return tokens;
        }

        fn expired(self: *const Self, expires_ms: i64) bool {
            return std.Io.Timestamp.now(self.io, .real).toMilliseconds() >= expires_ms;
        }

        fn needsRefresh(self: *const Self) bool {
            return self.status == .renew or self.expired(self.tokens.?.expires_ms);
        }

        fn window(self: *const Self) u64 {
            return if (self.link.timeouts) |timeouts| timeouts.connect_ms else 0;
        }

        fn refreshLockOptions(self: *const Self) json_store.LockOptions {
            const timeout_ms = self.window();
            return if (timeout_ms == 0) refresh_lock_default else .{ .wait_ms = timeout_ms };
        }

        fn begin(
            self: *const Self,
            options: json_store.LockOptions,
        ) json_store.SaveError!json_store.Transaction {
            return json_store.Transaction.begin(self.gpa, self.io, &.{
                .path = self.path,
                .key = self.account,
            }, options);
        }

        fn refresh(self: *Self, failure: *?Block) TokenError!void {
            self.rotate() catch |err| {
                failure.* = switch (err) {
                    error.CredentialStoreFailed,
                    error.TokenGrantRejected,
                    error.NotAuthenticated,
                    error.BadCredentials,
                    => |cause| cause,
                    else => null,
                };
                return err;
            };
        }

        fn refreshLock(self: *Self, options: json_store.LockOptions) Error!std.Io.File {
            const path = try refreshLockPath(self.gpa, &.{
                .path = self.path,
                .account = self.account,
            });
            defer self.gpa.free(path);
            return json_store.lockFile(self.io, path, options);
        }

        fn rotate(self: *Self) TokenError!void {
            var lock = self.refreshLock(self.refreshLockOptions()) catch |err|
                return beforeGrantError(err);
            defer lock.close(self.io);
            _ = try self.adoptWinner(.pending);
            if (!self.needsRefresh()) return;

            try self.io.checkCancel();
            const link: wire.Link = .{ .transport = self.link.transport, .timeouts = null };
            const result = Flow.refresh(self.gpa, self.io, &link, &self.tokens.?);
            if (result) |fresh| {
                const protection = self.io.swapCancelProtection(.blocked);
                defer _ = self.io.swapCancelProtection(protection);
                errdefer fresh.deinit(self.gpa);
                if (!try self.adoptWinner(.{ .received = &fresh })) return self.replace(fresh);
                fresh.deinit(self.gpa);
            } else |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                try self.io.checkCancel();
                if (err == error.TokenGrantRejected)
                    self.status = .{ .blocked = .grant_rejected };
                if (!try self.adoptWinner(.failed)) return err;
            }
            if (self.needsRefresh()) return error.TokenServiceUnavailable;
        }

        fn receiveTokens(self: *Self, context: *const login.Context) !Tokens {
            const pkce = wire.pkce(self.io);
            const url = try Flow.authorizeUrl(self.gpa, &pkce);
            defer self.gpa.free(url);
            const redirect = try login.receive(self.gpa, context, &.{
                .url = url,
                .port = Flow.callback_port,
                .expected = .{ .state = &pkce.state },
            });
            defer redirect.deinit(self.gpa);
            const state = redirect.state orelse return error.StateMismatch;
            if (!std.mem.eql(u8, state, &pkce.state)) return error.StateMismatch;
            return Flow.exchange(self.gpa, self.io, &self.link, &redirect, &pkce);
        }

        fn pollTokens(self: *Self, context: *const login.Context) !Tokens {
            const device = try Flow.requestDevice(self.gpa, self.io, &self.link);
            defer device.deinit(self.gpa);
            var poller: DevicePoller = .{ .store = self, .device_code = device.device_code };
            return login.poll(Tokens, self.io, context, &.{
                .url = device.url(),
                .code = device.user_code,
                .interval_ms = device.interval_ms,
                .lifetime_ms = device.lifetime_ms,
                .poller = poller.poller(),
            });
        }
    };
}

test "a credential keeps uncertain token failures separate from rejected grants" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try signedInSubject(std.testing.io, &tmp, &.{
        .access = "stale",
        .refresh = "keep",
        .expires_ms = 0,
    });
    defer subject.deinit();
    const cases = [_]struct { wire.Error, providers.Credential.Error }{
        .{ error.Canceled, error.Canceled },
        .{ error.OutOfMemory, error.OutOfMemory },
        .{ error.TokenRequestFailed, error.Network },
        .{ error.TokenResponseTooLarge, error.Network },
        .{ error.BadTokenResponse, error.Network },
        .{ error.MissingAccessToken, error.Network },
        .{ error.MissingRefreshToken, error.Network },
        .{ error.MissingExpiry, error.Network },
        .{ error.MissingAccountId, error.Network },
        .{ error.TokenServiceUnavailable, error.Network },
        .{ error.ConnectionRefused, error.Network },
        .{ error.NameServerFailure, error.Network },
        .{ error.TokenGrantRejected, error.Rejected },
    };
    for (cases) |case| {
        test_refresh = .{ .fail = case[0] };
        try std.testing.expectError(case[1], subject.credential().token(gpa));
    }
}

const test_account = "test-login";
const old_token: providers.Credential.Token = .{ .value = "old" };

const TestRefresh = union(enum) {
    fail: wire.Error,
    grant,
    grant_rotated,
    hold,
};

var test_refresh: TestRefresh = .{ .fail = error.TokenGrantRejected };
var test_refresh_count: u32 = 0;
var test_refresh_entered: std.Io.Event = .unset;
var test_refresh_release: std.Io.Event = .unset;
var test_verifier: @FieldType(wire.Pkce, "verifier") = undefined;

const TestFlow = struct {
    const sign_in: SignIn = .callback;
    const secret: Secret = .access_token;

    const Tokens = struct {
        access: []const u8,
        refresh: []const u8,
        expires_ms: i64,

        fn deinit(self: *const Tokens, gpa: std.mem.Allocator) void {
            gpa.free(self.access);
            gpa.free(self.refresh);
        }
    };

    fn refresh(
        gpa: std.mem.Allocator,
        io: std.Io,
        _: *const wire.Link,
        tokens: *const Tokens,
    ) wire.Error!Tokens {
        test_refresh_count += 1;
        switch (test_refresh) {
            .fail => |failure| return failure,
            .grant => {},
            .grant_rotated => {
                if (!std.mem.eql(u8, tokens.refresh, "rotated")) return error.TokenGrantRejected;
            },
            .hold => if (test_refresh_count == 1) {
                test_refresh_entered.set(io);
                try test_refresh_release.wait(io);
            },
        }
        return testTokens(gpa, "fresh", "next", std.math.maxInt(i64));
    }
};

const KeyFlow = struct {
    const secret: Secret = .api_key;
    const sign_in: SignIn = .callback;
    const callback_port = 0;

    fn authorizeUrl(gpa: std.mem.Allocator, pkce: *const wire.Pkce) error{OutOfMemory}![]u8 {
        test_verifier = pkce.verifier;
        return gpa.dupe(u8, "https://auth.test/authorize");
    }

    fn exchange(
        gpa: std.mem.Allocator,
        io: std.Io,
        link: *const wire.Link,
        redirect: *const callback.Redirect,
        _: *const wire.Pkce,
    ) wire.Error!ApiKey {
        return .{ .api_key = try wire.post(gpa, io, link, &.{
            .url = "https://auth.test/token",
            .content_type = wire.form_content_type,
            .body = redirect.code,
        }) };
    }
};

fn testTokens(
    gpa: std.mem.Allocator,
    access: []const u8,
    refresh: []const u8,
    expires_ms: i64,
) error{OutOfMemory}!TestFlow.Tokens {
    const access_copy = try gpa.dupe(u8, access);
    errdefer gpa.free(access_copy);
    return .{
        .access = access_copy,
        .refresh = try gpa.dupe(u8, refresh),
        .expires_ms = expires_ms,
    };
}

fn testSubject(
    comptime Flow: type,
    io: std.Io,
    tmp: *const std.testing.TmpDir,
    link: wire.Link,
) !Store(Flow) {
    var home_buffer: [128]u8 = undefined;
    return Store(Flow).init(std.testing.allocator, io, &.{
        .directories = .{
            .working_directory = ".",
            .home = try testing.tmpHome(&home_buffer, tmp),
        },
        .account = test_account,
        .link = link,
    });
}

fn signedInSubject(
    io: std.Io,
    tmp: *const std.testing.TmpDir,
    tokens: *const TestFlow.Tokens,
) !Store(TestFlow) {
    try saveTokens(io, tmp, tokens);
    var subject = try testSubject(TestFlow, io, tmp, .{});
    errdefer subject.deinit();
    try std.testing.expect(try subject.load());
    return subject;
}

fn storePath(buffer: *[128]u8, tmp: *const std.testing.TmpDir) ![]const u8 {
    return testing.tmpPath(buffer, tmp, ".drinky/auth.json");
}

fn saveTokens(io: std.Io, tmp: *const std.testing.TmpDir, tokens: *const TestFlow.Tokens) !void {
    var path_buffer: [128]u8 = undefined;
    try json_store.save(std.testing.allocator, io, &.{
        .path = try storePath(&path_buffer, tmp),
        .key = test_account,
    }, tokens.*, .{});
}

fn renewOld(credential: providers.Credential) providers.Credential.Error!bool {
    return credential.renew(&old_token);
}

fn expectAccess(expected: []const u8, subject: *Store(TestFlow)) !void {
    const access = try subject.accessToken(std.testing.allocator);
    defer access.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, access.value);
}

fn expectField(
    comptime field: []const u8,
    expected: []const u8,
    subject: *Store(TestFlow),
) !void {
    try std.testing.expectEqualStrings(expected, @field(subject.tokens.?, field));
}

fn expectKey(expected: []const u8, subject: *Store(KeyFlow)) !void {
    const key = (try subject.credential().token(std.testing.allocator)).?;
    defer key.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, key.value);
}

fn expectStoredRefresh(io: std.Io, tmp: *const std.testing.TmpDir, expected: []const u8) !void {
    var path_buffer: [128]u8 = undefined;
    const path = try storePath(&path_buffer, tmp);
    var file = try json_store.open(std.testing.allocator, io, path) orelse
        return error.TestUnexpectedResult;
    defer file.deinit();
    try std.testing.expectEqualStrings(
        expected,
        file.entry(test_account).?.get("refresh").?.string,
    );
}

const ScriptedSignIn = struct {
    state: State = .matching,
    browser: testing.FakeBrowser = .{},

    const State = enum { matching, another, verifier, absent };

    const prompt_vtable: login.Prompt.VTable = .{
        .showAuthorization = showAuthorization,
        .showDeviceCode = showDeviceCode,
        .showBrowserLaunchFailed = showBrowserLaunchFailed,
    };

    const loopback_vtable: callback.Loopback.VTable = .{
        .listen = listen,
        .receive = receive,
        .close = close,
        .replay = replay,
    };

    fn context(self: *ScriptedSignIn) login.Context {
        return .{
            .prompt = .{ .ptr = self, .vtable = &prompt_vtable },
            .browser = self.browser.browser(),
            .loopback = .{ .ptr = self, .vtable = &loopback_vtable },
        };
    }

    fn showAuthorization(_: *anyopaque, _: *const login.Wait) error{OutOfMemory}!void {}

    fn showDeviceCode(_: *anyopaque, _: []const u8, _: []const u8) error{OutOfMemory}!void {
        unreachable;
    }

    fn showBrowserLaunchFailed(_: *anyopaque) void {}

    fn listen(_: *anyopaque, _: u16) std.Io.net.IpAddress.ListenError!void {}

    fn receive(
        ptr: *anyopaque,
        gpa: std.mem.Allocator,
        expected: *const callback.Expected,
    ) callback.Loopback.ReceiveError!callback.Redirect {
        const self: *ScriptedSignIn = @ptrCast(@alignCast(ptr));
        const maybe_state: ?[]const u8 = switch (self.state) {
            .matching => expected.state,
            .another => "another",
            .verifier => &test_verifier,
            .absent => null,
        };
        const pending = if (expected.registration) |attempt| attempt.client_id else null;
        var redirect: callback.Redirect = .{
            .code = try gpa.dupe(u8, if (pending == null) "code" else "new-code"),
        };
        errdefer redirect.deinit(gpa);
        if (maybe_state) |state| redirect.state = try gpa.dupe(u8, state);
        if (expected.registration != null)
            redirect.client_id = try gpa.dupe(u8, pending orelse "issued");
        return redirect;
    }

    fn close(_: *anyopaque) void {}

    fn replay(_: *anyopaque, _: u16, _: []const u8) callback.Loopback.ReplayError!void {
        unreachable;
    }
};

test "a store takes its path from the home and its entry from the id of its row" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    var path_buffer: [128]u8 = undefined;
    const path = try storePath(&path_buffer, &tmp);

    var subject = try Store(TestFlow).init(gpa, io, &.{
        .directories = .{ .working_directory = ".", .home = home },
        .account = test_account,
        .link = .{},
    });
    defer subject.deinit();
    try std.testing.expect(!try subject.load());
    try json_store.save(gpa, io, &.{
        .path = path,
        .key = "another-login",
    }, .{ .access = "a" }, .{});
    try std.testing.expect(!try subject.load());
    try json_store.save(gpa, io, &.{ .path = path, .key = test_account }, .{
        .access = "at",
        .refresh = "rt",
    }, .{});
    try std.testing.expectError(error.BadCredentials, subject.load());
    try json_store.save(gpa, io, &.{ .path = path, .key = test_account }, .{
        .access = "at",
        .refresh = "rt",
        .expires_ms = std.math.maxInt(i64),
    }, .{});
    try std.testing.expect(try subject.load());
    try expectAccess("at", &subject);
}

test "a signed-out store refuses a token or renewal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try testSubject(TestFlow, std.testing.io, &tmp, .{});
    defer subject.deinit();
    try std.testing.expect(!try subject.load());
    try std.testing.expectError(error.NotAuthenticated, subject.accessToken(std.testing.allocator));
    try std.testing.expect(!subject.signedIn());
    try std.testing.expect(try subject.credential().token(std.testing.allocator) == null);
    try std.testing.expect(!try subject.credential().renew(&old_token));
}

test "an API key store reads its key and rejects an entry without one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeStore(io, &tmp, "{\"test-login\":{\"api_key\":\"sk-x\"}}");

    var subject = try testSubject(KeyFlow, io, &tmp, .{});
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    try expectKey("sk-x", &subject);
    try std.testing.expect(!try subject.credential().renew(&.{ .value = "sk-x" }));

    try testing.writeStore(io, &tmp, "{\"test-login\":{}}");
    var missing = try testSubject(KeyFlow, io, &tmp, .{});
    defer missing.deinit();
    try std.testing.expectError(error.BadCredentials, missing.load());
    try std.testing.expect(try missing.credential().token(gpa) == null);
}

test "load ignores the marker keys that an earlier store wrote" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeStore(io, &tmp,
        \\{"test-login":
        \\  {"access":"a","refresh":"r","expires_ms":1,
        \\   "account_uuid":"account","organization_uuid":"organization"}}
    );
    var subject = try testSubject(TestFlow, io, &tmp, .{});
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    try expectField("refresh", "r", &subject);
}

test "load rejects a malformed entry even when it is not an object" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try testSubject(TestFlow, io, &tmp, .{});
    defer subject.deinit();
    for ([_][]const u8{
        \\{"test-login":{"access":"a"}}
        ,
        \\{"test-login":false}
        ,
    }) |data| {
        try testing.writeStore(io, &tmp, data);
        try std.testing.expectError(error.BadCredentials, subject.load());
        try std.testing.expect(!subject.signedIn());
    }
}

test "a callback sign-in refuses the redirect of another sign-in before the exchange" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{.{ .body = "sk-x" }},
    };
    defer transport.deinit();
    var subject = try testSubject(KeyFlow, io, &tmp, .{ .transport = transport.transport() });
    defer subject.deinit();

    for ([_]ScriptedSignIn.State{ .another, .verifier, .absent }) |state| {
        var scripted: ScriptedSignIn = .{ .state = state };
        const context = scripted.context();
        try std.testing.expectError(error.StateMismatch, subject.signIn(&context));
    }
    try std.testing.expectEqual(@as(usize, 0), transport.requests.items.len);
    try std.testing.expect(!subject.signedIn());

    var matching: ScriptedSignIn = .{};
    const context = matching.context();
    _ = try subject.signIn(&context);
    try std.testing.expectEqual(@as(usize, 1), transport.requests.items.len);
    try expectKey("sk-x", &subject);
}

test "a sign-in whose save fails keeps its key in memory, and the next sign-in saves" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeStore(io, &tmp, "not json");
    var transport: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{
        .{ .body = "k1" },
        .{ .body = "k2" },
    } };
    defer transport.deinit();
    var subject = try testSubject(KeyFlow, io, &tmp, .{ .transport = transport.transport() });
    defer subject.deinit();
    var path_buffer: [128]u8 = undefined;
    const path = try storePath(&path_buffer, &tmp);
    var scripted: ScriptedSignIn = .{};
    const context = scripted.context();

    switch (try subject.signIn(&context)) {
        .memory_only => |failure| {
            try std.testing.expectEqualStrings(path, failure.path);
            try std.testing.expectEqual(error.BadCredentials, failure.save_error);
        },
        .saved => return error.TestUnexpectedResult,
    }
    try expectKey("k1", &subject);
    try std.testing.expect(try subject.lockForModels(&.{ .value = "k1" }) == null);

    try tmp.dir.deleteFile(io, ".drinky/auth.json");
    switch (try subject.signIn(&context)) {
        .saved => |saved| try std.testing.expectEqualStrings(path, saved),
        .memory_only => return error.TestUnexpectedResult,
    }
    try expectKey("k2", &subject);
    var file = (try json_store.open(gpa, io, path)).?;
    defer file.deinit();
    try std.testing.expectEqualStrings("k2", file.entry(test_account).?.get("api_key").?.string);
}

test "Console and OAuth sign-ins save after a lock wait longer than the network window" {
    const gpa = std.testing.allocator;
    const anthropic = @import("../anthropic/root.zig");
    inline for (.{ anthropic.console, anthropic.oauth }) |flow| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var watched: WatchedIo = undefined;
        watched.init(gpa);
        defer watched.threaded.deinit();
        watched.vtable.sleep = WatchedIo.measureLockWait;
        const io = watched.io();
        try tmp.dir.createDirPath(io, ".drinky");
        const held = try tmp.dir.createFile(io, ".drinky/auth.json.lock", .{ .lock = .exclusive });
        defer held.close(io);
        const wait_ms = switch (flow.secret) {
            .api_key => 150,
            .access_token => 600,
        };
        watched.writer = .{ .file = held, .release_ms = wait_ms };
        var transport: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{
            .{ .body = "{\"access_token\":\"token\",\"refresh_token\":\"grant\"}" },
            .{ .body = "{\"raw_key\":\"sk-console\"}" },
        } };
        defer transport.deinit();
        var subject = try testSubject(flow, io, &tmp, .{
            .transport = transport.transport(),
            .timeouts = .{ .connect_ms = 100 },
        });
        defer subject.deinit();
        var scripted: ScriptedSignIn = .{};
        const commit = try subject.signIn(&scripted.context());
        try std.testing.expectEqual(wait_ms, watched.waited_ms);
        try std.testing.expect(commit == .saved);
        const token = try subject.accessToken(gpa);
        defer token.deinit(gpa);
        var file = (try json_store.open(gpa, io, subject.path)).?;
        defer file.deinit();
        const entry = file.entry(test_account).?;
        switch (flow.secret) {
            .api_key => {
                try std.testing.expectEqualStrings("sk-console", token.value);
                try std.testing.expectEqualStrings(token.value, entry.get("api_key").?.string);
            },
            .access_token => {
                try std.testing.expectEqualStrings("token", token.value);
                try std.testing.expectEqualStrings(token.value, entry.get("access").?.string);
                try std.testing.expectEqualStrings("grant", entry.get("refresh").?.string);
            },
        }
    }
}

test "a Console retry keeps the memory-only key after a 401 for each key" {
    const gpa = std.testing.allocator;
    var vtable = std.testing.io.vtable.*;
    vtable.dirRename = WatchedIo.failRename;
    var io = std.testing.io;
    io.vtable = &vtable;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeStore(io, &tmp, "{\"test-login\":{\"api_key\":\"sk-a\"}}");
    const rejected: providers.testing.FakeTransport.Reply = .{ .status = .unauthorized };
    var transport: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{
        rejected,
        .{ .body = "{\"access_token\":\"token\"}" },
        .{ .body = "{\"raw_key\":\"sk-b\"}" },
        rejected,
        rejected,
    } };
    defer transport.deinit();
    var subject = try testSubject(@import("../anthropic/root.zig").console, io, &tmp, .{
        .transport = transport.transport(),
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    var client: @import("../Client.zig") = undefined;
    try client.init(gpa, io, &.{
        .account = &@import("../Account.zig").table[testing.anthropic_console],
        .access = .{ .credential = subject.credential() },
        .transport = transport.transport(),
    });
    defer client.deinit();
    const provider = client.provider();
    for ([_][]const u8{ "sk-a", "sk-b", "sk-b" }, 0..) |key, index| {
        if (index == 1) {
            var scripted: ScriptedSignIn = .{};
            const commit = try subject.signIn(&scripted.context());
            try std.testing.expect(commit == .memory_only);
        }
        try provider.open(&providers.testing.empty_request);
        defer provider.close();
        try std.testing.expect((try provider.next()).? == .failed);
        const request = transport.requests.last().?;
        const header = "x-api-key: ";
        const start = std.mem.find(u8, request, header).? + header.len;
        try std.testing.expectEqualStrings(key, std.mem.sliceTo(request[start..], '\n'));
    }
    try std.testing.expectEqual(5, transport.requests.items.len);
}

test "a canceled or busy save keeps the previous OAuth sign-in but uses an issued Console key" {
    const gpa = std.testing.allocator;
    const anthropic = @import("../anthropic/root.zig");
    const reply: providers.testing.FakeTransport.Reply = .{
        .body = "{\"access_token\":\"a\",\"refresh_token\":\"r\"}",
    };
    inline for (.{ anthropic.console, anthropic.oauth }) |flow| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var watched: WatchedIo = undefined;
        watched.init(gpa);
        defer watched.threaded.deinit();
        const io = watched.io();
        switch (flow.secret) {
            .api_key => try testing.writeStore(io, &tmp, "{\"test-login\":{\"api_key\":\"old\"}}"),
            .access_token => try saveTokens(io, &tmp, &.{
                .access = "previous",
                .refresh = "stored",
                .expires_ms = std.math.maxInt(i64),
            }),
        }
        const held = try tmp.dir.createFile(io, ".drinky/auth.json.lock", .{ .lock = .exclusive });
        defer held.close(io);
        var transport: providers.testing.FakeTransport = .{
            .gpa = gpa,
            .replies = switch (flow.secret) {
                .access_token => &.{ reply, reply },
                .api_key => &.{
                    reply, .{ .fail = error.Canceled },
                    reply, .{ .body = "{\"raw_key\":\"issued\"}" },
                    reply, .{ .body = "{\"raw_key\":\"next\"}" },
                },
            },
        };
        defer transport.deinit();
        var subject = try testSubject(flow, io, &tmp, .{
            .transport = transport.transport(),
            .timeouts = .{ .connect_ms = 0 },
        });
        defer subject.deinit();
        try std.testing.expect(try subject.load());
        var scripted: ScriptedSignIn = .{};
        const context = scripted.context();
        switch (flow.secret) {
            .access_token => {},
            .api_key => {
                try std.testing.expectError(error.Canceled, subject.signIn(&context));
                const key = try subject.accessToken(gpa);
                defer key.deinit(gpa);
                try std.testing.expectEqualStrings("old", key.value);
            },
        }
        for ([_]json_store.SaveError{ error.Canceled, error.StoreBusy }) |failure| {
            const commit = if (failure == error.Canceled) canceled: {
                watched.vtable.sleep = WatchedIo.waitForLock;
                var future = try io.concurrent(@TypeOf(subject).signIn, .{ &subject, &context });
                try watched.blocked.wait(io);
                break :canceled future.cancel(io);
            } else busy: {
                watched.vtable.sleep = WatchedIo.measureLockWait;
                break :busy subject.signIn(&context);
            };
            const token = try subject.accessToken(gpa);
            defer token.deinit(gpa);
            switch (flow.secret) {
                .access_token => {
                    try std.testing.expectError(failure, commit);
                    try std.testing.expectEqualStrings("previous", token.value);
                    try expectStoredRefresh(io, &tmp, "stored");
                },
                .api_key => {
                    const result = try commit;
                    try std.testing.expect(result == .memory_only);
                    try std.testing.expectEqual(failure, result.memory_only.save_error);
                    try std.testing.expectEqualStrings(subject.path, result.memory_only.path);
                    const expected = if (failure == error.Canceled) "issued" else "next";
                    try std.testing.expectEqualStrings(expected, token.value);
                    var file = (try json_store.open(gpa, io, subject.path)).?;
                    defer file.deinit();
                    const stored = file.entry(test_account).?.get("api_key").?.string;
                    try std.testing.expectEqualStrings("old", stored);
                },
            }
        }
        try std.testing.expectEqual(switch (flow.secret) {
            .access_token => 2_000,
            .api_key => 490,
        }, watched.waited_ms);
    }
}

test "a live access token is returned without a refresh" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .{ .fail = error.TokenGrantRejected };
    var subject = try signedInSubject(std.testing.io, &tmp, &.{
        .access = "live",
        .refresh = "keep",
        .expires_ms = std.math.maxInt(i64),
    });
    defer subject.deinit();
    try expectAccess("live", &subject);
}

test "a refresh token rotated by another instance recovers without a restart" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .grant_rotated;
    test_refresh_count = 0;
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "stale",
        .refresh = "dead",
        .expires_ms = 0,
    });
    defer subject.deinit();
    try saveTokens(io, &tmp, &.{
        .access = "rotated_access",
        .refresh = "rotated",
        .expires_ms = 0,
    });

    try expectAccess("fresh", &subject);
    try expectField("refresh", "next", &subject);
    try expectStoredRefresh(io, &tmp, "next");
    try std.testing.expectEqual(@as(u32, 1), test_refresh_count);
}

test "a live credential from another instance is used without a refresh" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .grant;
    test_refresh_count = 0;
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "stale",
        .refresh = "dead",
        .expires_ms = 0,
    });
    defer subject.deinit();
    try saveTokens(io, &tmp, &.{
        .access = "saved_access",
        .refresh = "saved",
        .expires_ms = std.math.maxInt(i64),
    });

    try expectAccess("saved_access", &subject);
    try expectField("refresh", "saved", &subject);
    try expectStoredRefresh(io, &tmp, "saved");
    try std.testing.expectEqual(@as(u32, 0), test_refresh_count);
}

test "an uncertain refresh failure preserves the latest saved credential" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .{ .fail = error.TokenServiceUnavailable };
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "stale",
        .refresh = "dead",
        .expires_ms = 0,
    });
    defer subject.deinit();
    try saveTokens(io, &tmp, &.{ .access = "stored_access", .refresh = "stored", .expires_ms = 0 });

    try std.testing.expectError(error.TokenServiceUnavailable, subject.accessToken(gpa));
    try expectField("access", "stored_access", &subject);
    try expectField("refresh", "stored", &subject);
    try expectStoredRefresh(io, &tmp, "stored");
}

test "concurrent stores share a single refresh and let another account save its key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .hold;
    test_refresh_count = 0;
    test_refresh_entered = .unset;
    test_refresh_release = .unset;
    var first = try signedInSubject(io, &tmp, &.{
        .access = old_token.value,
        .refresh = "spent",
        .expires_ms = std.math.maxInt(i64),
    });
    defer first.deinit();
    var watched: WatchedIo = undefined;
    watched.init(std.testing.allocator);
    defer watched.threaded.deinit();
    watched.vtable.sleep = WatchedIo.waitForLock;
    var second = try testSubject(TestFlow, watched.io(), &tmp, .{
        .timeouts = .{ .connect_ms = 0 },
    });
    defer second.deinit();
    try std.testing.expect(try second.load());

    var winner = try io.concurrent(renewOld, .{first.credential()});
    defer _ = winner.cancel(io) catch {};
    try test_refresh_entered.wait(io);
    const args = .{ &watched, second.credential() };
    var contender = try watched.io().concurrent(WatchedIo.renew, args);
    defer _ = contender.cancel(watched.io()) catch {};
    try watched.blocked.wait(io);
    var clock: core.testing.ClockIo = undefined;
    clock.init(std.testing.allocator);
    defer clock.deinit();
    var home: [128]u8 = undefined;
    try testing.saveKeys(std.testing.allocator, clock.io(), try testing.tmpHome(&home, &tmp), &.{
        .{ "openai", "sk-openai" },
    });
    try std.testing.expectEqual(0, clock.sleep_count);
    test_refresh_release.set(io);
    try std.testing.expect(try winner.await(io));
    watched.resume_wait.set(io);
    const renewed = contender.await(watched.io());
    try std.testing.expectEqual(@as(u32, 1), test_refresh_count);
    try std.testing.expect(try renewed);
    try expectAccess("fresh", &first);
    try expectAccess("fresh", &second);
    try expectStoredRefresh(io, &tmp, "next");
    var file = (try json_store.open(std.testing.allocator, io, first.path)).?;
    defer file.deinit();
    const key = file.entry("openai").?.get("api_key").?.string;
    try std.testing.expectEqualStrings("sk-openai", key);
}

test "a rotating grant waits for an unrelated writer but stops at the commit limit" {
    const io = std.testing.io;
    for ([_]bool{ true, false }) |release| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var watched: WatchedIo = undefined;
        watched.init(std.testing.allocator);
        defer watched.threaded.deinit();
        watched.vtable.sleep = WatchedIo.pauseAfterHalfSecond;
        const clock = watched.io();
        try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
        var subject = try testSubject(TestFlow, clock, &tmp, .{ .timeouts = null });
        defer subject.deinit();
        try std.testing.expect(try subject.load());
        test_refresh = .hold;
        test_refresh_count = 0;
        test_refresh_entered = .unset;
        test_refresh_release = .unset;
        var request = try clock.concurrent(WatchedIo.renew, .{ &watched, subject.credential() });
        defer _ = request.cancel(clock) catch {};
        defer watched.resume_wait.set(io);
        try test_refresh_entered.wait(io);
        {
            var writer = try json_store.Transaction.begin(std.testing.allocator, io, &.{
                .path = subject.path,
                .key = "openai",
            }, .{});
            defer writer.deinit();
            try writer.write(.{ .api_key = "sk-other" }, .{});
            test_refresh_release.set(io);
            try watched.blocked.wait(io);
            if (!release) {
                watched.resume_wait.set(io);
                try std.testing.expectError(error.CredentialStoreFailed, request.await(clock));
                try std.testing.expectEqual(2_000, watched.waited_ms);
            }
        }
        if (release) {
            watched.resume_wait.set(io);
            const renewed = request.await(clock);
            try std.testing.expectEqual(500, watched.waited_ms);
            try std.testing.expect(try renewed);
            try expectAccess("fresh", &subject);
        } else {
            try std.testing.expectError(
                error.CredentialStoreFailed,
                subject.accessToken(std.testing.allocator),
            );
        }
        try std.testing.expectEqual(1, test_refresh_count);
        try expectStoredRefresh(io, &tmp, if (release) "next" else "stored");
        var file = (try json_store.open(std.testing.allocator, io, subject.path)).?;
        defer file.deinit();
        const key = file.entry("openai").?.get("api_key").?.string;
        try std.testing.expectEqualStrings("sk-other", key);
    }
}

test "a read failure after a grant rejection reports a storage error and keeps the grant blocked" {
    const StoreIo = struct {
        fn openBeforeRefresh(
            userdata: ?*anyopaque,
            dir: std.Io.Dir,
            path: []const u8,
            options: std.Io.Dir.OpenFileOptions,
        ) std.Io.File.OpenError!std.Io.File {
            if (test_refresh_count != 0) return error.AccessDenied;
            return std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirOpenFile = StoreIo.openBeforeRefresh;
    io.vtable = &vtable;
    test_refresh = .{ .fail = error.TokenGrantRejected };
    test_refresh_count = 0;
    var subject = try signedInSubject(io, &tmp, &.{
        .access = old_token.value,
        .refresh = "rejected",
        .expires_ms = 0,
    });
    defer subject.deinit();
    const credential = subject.credential();
    try std.testing.expectError(error.CredentialStoreFailed, credential.renew(&old_token));
    vtable.dirOpenFile = std.testing.io.vtable.dirOpenFile;
    try std.testing.expectError(error.Rejected, credential.token(std.testing.allocator));
    try std.testing.expectEqual(1, test_refresh_count);
}

test "a canceled refresh body read neither waits for the auth lock nor rereads the store" {
    try expectHeldWriter(.cancel);
}

test "a refresh keeps a 503 retryable while a writer holds the auth lock" {
    try expectHeldWriter(.unavailable);
}

test "a refresh recovers a saved winner after a 503 before the writer unlocks" {
    try expectHeldWriter(.winner);
}

fn expectHeldWriter(outcome: enum { cancel, unavailable, winner }) !void {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var watched: WatchedIo = undefined;
    watched.init(gpa);
    defer watched.threaded.deinit();
    watched.vtable.sleep = WatchedIo.measureLockWait;
    watched.vtable.dirOpenFile = WatchedIo.countReads;
    const io = watched.io();
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
    var reply: PausedBody = .{
        .io = io,
        .status = if (outcome == .cancel) .ok else .service_unavailable,
    };
    var subject = try testSubject(@import("../anthropic/root.zig").oauth, io, &tmp, .{
        .transport = .{ .ptr = &reply, .vtable = &PausedBody.vtable },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    var request = try io.concurrent(renewOld, .{subject.credential()});
    defer _ = request.cancel(io) catch {};
    try reply.reached.wait(io);
    var writer = try json_store.Transaction.begin(gpa, io, &.{
        .path = subject.path,
        .key = test_account,
    }, .{});
    defer writer.deinit();
    switch (outcome) {
        .cancel => {
            const reads = watched.reads;
            try std.testing.expectError(error.Canceled, request.cancel(io));
            try std.testing.expect(reply.canceled);
            try std.testing.expectEqual(reads, watched.reads);
        },
        .unavailable => {
            reply.release.set(io);
            try std.testing.expectError(error.Network, request.await(io));
        },
        .winner => {
            try writer.write(.{
                .access = "replacement",
                .refresh = "winner",
                .expires_ms = std.math.maxInt(i64),
            }, .{});
            reply.release.set(io);
            try std.testing.expect(try request.await(io));
            const token = try subject.accessToken(gpa);
            defer token.deinit(gpa);
            try std.testing.expectEqualStrings("replacement", token.value);
        },
    }
    try std.testing.expectEqual(0, watched.waited_ms);
    try std.testing.expectEqual(1, reply.requests);
}

const PausedBody = struct {
    io: std.Io,
    status: std.http.Status,
    reached: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    canceled: bool = false,
    requests: usize = 0,
    reader: std.Io.Reader = .{
        .vtable = &.{ .stream = stream },
        .buffer = &.{},
        .seek = 0,
        .end = 0,
    },

    const vtable: providers.Transport.VTable = .{ .open = open, .close = close };

    fn open(
        ptr: *anyopaque,
        _: *const providers.Transport.Request,
    ) providers.Transport.Error!providers.Transport.Reply {
        const self: *PausedBody = @ptrCast(@alignCast(ptr));
        self.requests += 1;
        return .{ .status = self.status, .headers = &.{}, .body = &self.reader };
    }

    fn stream(
        reader: *std.Io.Reader,
        _: *std.Io.Writer,
        _: std.Io.Limit,
    ) std.Io.Reader.StreamError!usize {
        const self: *PausedBody = @fieldParentPtr("reader", reader);
        self.reached.set(self.io);
        self.release.wait(self.io) catch {
            self.canceled = true;
            return error.ReadFailed;
        };
        return error.EndOfStream;
    }

    fn close(_: *anyopaque) void {}
};

test "a sign-in or sign-out wins over a grant, a rejection, or a temporary failure" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const flow = @import("../anthropic/root.zig").oauth;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    for ([_]bool{ true, false }) |sign_in| {
        for ([_]std.http.Status{ .ok, .bad_request, .service_unavailable }) |status| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
            var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
            var refresh: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{.{
                .hold = &hold,
                .status = status,
                .body = if (status == .ok)
                    \\{"access_token":"late","refresh_token":"spent"}
                else
                    \\{"error":"invalid_grant"}
                ,
            }} };
            defer refresh.deinit();
            var subject = try testSubject(flow, io, &tmp, .{ .transport = refresh.transport() });
            defer subject.deinit();
            try std.testing.expect(try subject.load());
            var login_reply: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{.{
                .body =
                \\{"access_token":"replacement","refresh_token":"winner"}
                ,
            }} };
            defer login_reply.deinit();
            var other = try testSubject(flow, clock.io(), &tmp, .{
                .transport = login_reply.transport(),
                .timeouts = null,
            });
            defer other.deinit();
            var request = try io.concurrent(renewOld, .{subject.credential()});
            defer _ = request.cancel(io) catch {};
            defer hold.released.set(io);
            try hold.reached.wait(io);
            if (sign_in) {
                var scripted: ScriptedSignIn = .{};
                _ = try other.signIn(&scripted.context());
            } else {
                var auth = try other.signOutLocked();
                auth.deinit();
            }
            hold.released.set(io);
            const renewed = request.await(io);
            if (sign_in) {
                try expectStoredRefresh(io, &tmp, "winner");
                try std.testing.expectEqual(true, renewed);
                const token = try subject.accessToken(gpa);
                defer token.deinit(gpa);
                try std.testing.expectEqualStrings("replacement", token.value);
            } else {
                try std.testing.expect(!try other.load());
                try std.testing.expectError(error.NotAuthenticated, renewed);
                try std.testing.expectError(error.NotAuthenticated, subject.accessToken(gpa));
            }
        }
    }
}

test "a concurrent change of expiry cannot revive a grant that just rotated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "old",
        .refresh = "spent",
        .expires_ms = 0,
    });
    defer subject.deinit();
    test_refresh = .hold;
    test_refresh_count = 0;
    test_refresh_entered = .unset;
    test_refresh_release = .unset;
    var request = try io.concurrent(renewOld, .{subject.credential()});
    defer _ = request.cancel(io) catch {};
    try test_refresh_entered.wait(io);
    try saveTokens(io, &tmp, &.{
        .access = "old",
        .refresh = "spent",
        .expires_ms = std.math.maxInt(i64),
    });
    test_refresh_release.set(io);
    const first = request.await(io);
    const second = subject.credential().renew(&old_token);
    try std.testing.expectEqual(1, test_refresh_count);
    try std.testing.expectError(error.CredentialStoreFailed, first);
    try std.testing.expectError(error.CredentialStoreFailed, second);
    try expectStoredRefresh(io, &tmp, "spent");
}

test "a temporary renewal failure and a new expiry do not revive a rejected access token" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .{ .fail = error.TokenServiceUnavailable };
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "revoked",
        .refresh = "live",
        .expires_ms = std.math.maxInt(i64),
    });
    defer subject.deinit();

    try std.testing.expectError(
        error.Network,
        subject.credential().renew(&.{ .value = "revoked" }),
    );
    try saveTokens(io, &tmp, &.{
        .access = "revoked",
        .refresh = "live",
        .expires_ms = std.math.maxInt(i64) - 1,
    });
    test_refresh = .grant;
    try expectAccess("fresh", &subject);
    try expectStoredRefresh(io, &tmp, "next");
}

test "a refresh saves the new credential and releases every partial allocation" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const jwt = try testing.fakeJwt(gpa, "{\"exp\":4102444800}");
    defer gpa.free(jwt);
    const body = try gpa.print("{{\"access_token\":\"{s}\",\"refresh_token\":\"next\"}}", .{jwt});
    defer gpa.free(body);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRefresh,
        .{ &tmp, body },
    );
}

fn checkRefresh(gpa: std.mem.Allocator, tmp: *const std.testing.TmpDir, body: []const u8) !void {
    const io = std.testing.io;
    try testing.writeStore(io, tmp,
        \\{"test-login":{"access":"old","refresh":"stored","expires_ms":0,"account_id":"id"}}
    );
    var transport: providers.testing.FakeTransport = .{
        .gpa = std.testing.allocator,
        .replies = &.{.{ .body = body }},
    };
    defer transport.deinit();
    var home: [128]u8 = undefined;
    var subject = try Store(@import("../openai/root.zig").oauth).init(gpa, io, &.{
        .directories = .{ .working_directory = ".", .home = try testing.tmpHome(&home, tmp) },
        .account = test_account,
        .link = .{ .transport = transport.transport() },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    const token = try subject.accessToken(gpa);
    defer token.deinit(gpa);
    try std.testing.expectEqualStrings("id", token.account_id.?);
    try expectStoredRefresh(io, tmp, "next");
}

test "ChatGPT stops before browser launch if the host or authorization lacks secure entropy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const path = try storePath(&buffer, &tmp);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkEntropyFailure,
        .{path},
    );
    var saved = try json_store.open(std.testing.allocator, std.testing.io, path);
    defer if (saved) |*file| file.deinit();
    try std.testing.expect(saved == null);
    try testing.writeStore(std.testing.io, &tmp,
        \\{"openai_host":{"ext_agent_host_id":"urn:uuid:12345678-1234-4555-8999-123456789abc"}}
    );
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkEntropyFailure,
        .{path},
    );
}

fn checkEntropyFailure(gpa: std.mem.Allocator, path: []const u8) !void {
    const chatgpt = @import("../openai/chatgpt.zig");
    const Fake = struct {
        fn canceled(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
            return error.Canceled;
        }
    };
    var table = std.testing.io.vtable.*;
    table.random = std.Io.noRandom;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    var scripted: ScriptedSignIn = .{ .state = .another };
    for ([_]std.Io.RandomSecureError{ error.EntropyUnavailable, error.Canceled }) |expected| {
        table.randomSecure = switch (expected) {
            error.EntropyUnavailable => std.Io.failingRandomSecure,
            error.Canceled => Fake.canceled,
        };
        const result = chatgpt.register(gpa, io, &.{}, &scripted.context(), &.{
            .path = path,
            .account = "openai-chatgpt",
        });
        if (result == error.OutOfMemory) return error.OutOfMemory;
        try std.testing.expectError(expected, result);
        try std.testing.expectEqual(0, scripted.browser.launches);
    }
}

test "ChatGPT registers directly or after invalid_grant and releases each partial allocation" {
    const Entropy = struct {
        fn fill(_: ?*anyopaque, bytes: []u8) std.Io.RandomSecureError!void {
            @memset(bytes, 0);
        }
    };
    var table = std.testing.io.vtable.*;
    table.randomSecure = Entropy.fill;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &table };
    const gpa = std.testing.allocator;
    _, const nonce = try wire.registrationSecrets(io);
    const token = try testing.ChatGpt.issue(gpa, &nonce);
    defer gpa.free(token);
    const body = try std.json.Stringify.valueAlloc(gpa, .{
        .access_token = "access",
        .refresh_token = "refresh",
        .expires_in = 3600,
        .scope = "chatgpt.tokens.use.direct",
        .id_token = token,
    }, .{});
    defer gpa.free(body);
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        .{ .body = body },
        .{ .body = testing.ChatGpt.keys },
    };
    for ([_][]const providers.testing.FakeTransport.Reply{ replies[1..], &replies }) |script| {
        try std.testing.checkAllAllocationFailures(
            core.testing.no_resize_allocator,
            checkRegistration,
            .{ io, script },
        );
    }
}

fn checkRegistration(
    gpa: std.mem.Allocator,
    io: std.Io,
    replies: []const providers.testing.FakeTransport.Reply,
) !void {
    const chatgpt = @import("../openai/chatgpt.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    var transport: providers.testing.FakeTransport = .{
        .gpa = std.testing.allocator,
        .replies = replies,
    };
    defer transport.deinit();
    var scripted: ScriptedSignIn = .{ .browser = .{ .opens = true } };
    const tokens = try chatgpt.register(gpa, io, &.{
        .transport = transport.transport(),
        .timeouts = null,
    }, &scripted.context(), &.{
        .path = try storePath(&buffer, &tmp),
        .account = "openai-chatgpt",
    });
    defer tokens.deinit(gpa);
    try std.testing.expect(tokens.valid());
    try std.testing.expectEqualStrings("issued", tokens.client_id);
    try std.testing.expectEqualStrings("subject", tokens.subject);
    try std.testing.expectEqual(replies.len - 1, scripted.browser.reaps);
    try std.testing.expectEqual(replies.len, transport.requests.items.len);
    try std.testing.expectEqual(0, transport.open_count);
}

test "ChatGPT logout releases partial credentials and the form on allocation failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRemoval,
        .{&tmp},
    );
}

fn checkRemoval(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir) !void {
    const io = std.testing.io;
    try testing.writeStore(io, tmp, testing.ChatGpt.saved(.{ .generation = "a" }));
    var home: [128]u8 = undefined;
    var transport: providers.testing.FakeTransport = .{ .gpa = std.testing.allocator };
    defer transport.deinit();
    var subject = try Store(@import("../openai/root.zig").chatgpt).init(gpa, io, &.{
        .directories = .{ .working_directory = ".", .home = try testing.tmpHome(&home, tmp) },
        .account = "openai-chatgpt",
        .link = .{ .transport = transport.transport() },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    var remote: Revocation = undefined;
    var auth = (try subject.removeRegistrationLocked(true, &remote)).?;
    defer auth.deinit();
    try std.testing.expectEqual(.confirmed, remote);
    try std.testing.expect(!subject.signedIn());
}

test "a committed sign-out prevents a stale refresh even if the file is absent" {
    const io = std.testing.io;
    test_refresh = .grant;
    test_refresh_count = 0;
    for ([_]bool{ false, true }) |missing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var subject = try signedInSubject(io, &tmp, &.{
            .access = "stale",
            .refresh = "old",
            .expires_ms = 0,
        });
        defer subject.deinit();
        var other = try testSubject(TestFlow, io, &tmp, .{});
        defer other.deinit();
        var auth = try other.signOutLocked();
        auth.deinit();
        if (missing) try tmp.dir.deleteFile(io, ".drinky/auth.json");
        try std.testing.expectError(
            error.NotAuthenticated,
            subject.credential().renew(&.{ .value = "stale" }),
        );
        try std.testing.expect(!try other.load());
        try std.testing.expectEqual(@as(u32, 0), test_refresh_count);
    }
}

test "a refresh with no network timer waits for a store lock that clears after 500 ms" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
    var watched: WatchedIo = undefined;
    watched.init(std.testing.allocator);
    defer watched.threaded.deinit();
    watched.vtable.sleep = WatchedIo.pauseAfterHalfSecond;
    const clock = watched.io();
    var subject = try testSubject(TestFlow, clock, &tmp, .{ .timeouts = .{ .connect_ms = 0 } });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    test_refresh = .grant;
    test_refresh_count = 0;
    const held = try tmp.dir.createFile(io, ".drinky/auth.json.lock", .{ .lock = .exclusive });
    defer held.close(io);
    var request = try clock.concurrent(WatchedIo.renew, .{ &watched, subject.credential() });
    defer _ = request.cancel(clock) catch {};
    try watched.blocked.wait(io);
    held.unlock(io);
    watched.resume_wait.set(io);
    const renewed = request.await(clock);
    try std.testing.expectEqual(500, watched.waited_ms);
    try std.testing.expect(try renewed);
    try std.testing.expectEqual(1, test_refresh_count);
    try expectStoredRefresh(io, &tmp, "next");
}

test "either pre-grant lock wait honors cancellation and permits a retry after timeout" {
    try expectLockWait(".drinky/auth.json.test-login.lock");
    try expectLockWait(".drinky/auth.json.lock");
}

fn expectLockWait(path: []const u8) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .grant;
    test_refresh_count = 0;
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
    const held = try tmp.dir.createFile(io, path, .{ .lock = .exclusive });
    defer held.close(io);
    for ([_]u64{ 0, WatchedIo.connect_ms }) |window| {
        var watched: WatchedIo = undefined;
        watched.init(std.testing.allocator);
        defer watched.threaded.deinit();
        watched.vtable.sleep = WatchedIo.waitForLock;
        var subject = try testSubject(TestFlow, watched.io(), &tmp, .{
            .timeouts = .{ .connect_ms = window },
        });
        defer subject.deinit();
        try std.testing.expect(try subject.load());
        const args = .{ &watched, subject.credential() };
        var waiting = try watched.io().concurrent(WatchedIo.renew, args);
        try watched.blocked.wait(io);
        if (window == 0) {
            try std.testing.expectError(error.Canceled, waiting.cancel(watched.io()));
        } else {
            try std.testing.expectError(error.Network, waiting.await(watched.io()));
        }
        try std.testing.expectEqual(@as(u32, 0), test_refresh_count);
        try expectStoredRefresh(io, &tmp, "stored");
    }
    var clock: WatchedIo = undefined;
    clock.init(std.testing.allocator);
    defer clock.threaded.deinit();
    clock.vtable.sleep = WatchedIo.pauseAfterHalfSecond;
    clock.resume_wait.set(io);
    var subject = try testSubject(TestFlow, clock.io(), &tmp, .{
        .timeouts = .{ .connect_ms = 0 },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    try std.testing.expectError(error.Network, subject.credential().renew(&old_token));
    try std.testing.expectEqual(5_000, clock.waited_ms);
    try std.testing.expectEqual(0, test_refresh_count);
    try expectStoredRefresh(io, &tmp, "stored");
    held.unlock(io);
    try expectAccess("fresh", &subject);
    try std.testing.expectEqual(1, test_refresh_count);
}

test "after an access rejection a different saved token can still use the same grant" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |expired| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        test_refresh = .grant;
        test_refresh_count = 0;
        var subject = try signedInSubject(io, &tmp, &.{
            .access = old_token.value,
            .refresh = "kept",
            .expires_ms = std.math.maxInt(i64),
        });
        defer subject.deinit();
        const credential = subject.credential();
        try std.testing.expect(try credential.reject(&old_token));
        try std.testing.expectError(error.Rejected, credential.token(std.testing.allocator));
        try saveTokens(io, &tmp, &.{
            .access = "replacement",
            .refresh = "kept",
            .expires_ms = if (expired) 0 else std.math.maxInt(i64),
        });
        try expectAccess(if (expired) "fresh" else "replacement", &subject);
        try std.testing.expectEqual(@intFromBool(expired), test_refresh_count);
        try expectStoredRefresh(io, &tmp, if (expired) "next" else "kept");
    }
}

test "a failed partial refresh yields to a saved live access token with the same grant" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "kept", .expires_ms = 0 });
    var transport: providers.testing.FakeTransport = .{ .gpa = gpa, .replies = &.{
        .{ .body = "{\"access_token\":\"unsaved\"}" },
        .{ .body = "{\"access_token\":\"saved\"}" },
        .{ .body = "{\"access_token\":\"later\",\"refresh_token\":\"rotated\"}" },
    } };
    defer transport.deinit();
    const flow = @import("../anthropic/root.zig").oauth;
    const link: wire.Link = .{ .transport = transport.transport() };
    var vtable = io.vtable.*;
    vtable.dirRename = WatchedIo.failRename;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var subject = try testSubject(flow, failing_io, &tmp, link);
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    try std.testing.expectError(error.CredentialStoreFailed, subject.accessToken(gpa));
    try std.testing.expectError(error.CredentialStoreFailed, subject.accessToken(gpa));
    try std.testing.expectEqual(1, transport.requests.items.len);

    var other = try testSubject(flow, io, &tmp, link);
    defer other.deinit();
    try std.testing.expect(try other.load());
    try std.testing.expect(try other.credential().renew(&old_token));
    try expectStoredRefresh(io, &tmp, "kept");
    const token = try subject.accessToken(gpa);
    defer token.deinit(gpa);
    try std.testing.expectEqualStrings("saved", token.value);
    try std.testing.expectEqual(2, transport.requests.items.len);

    vtable.dirRename = io.vtable.dirRename;
    try std.testing.expect(try subject.credential().renew(&token));
    try expectStoredRefresh(io, &tmp, "rotated");
}

test "a file repair cannot revive a rejected or spent grant but a saved replacement works" {
    try expectBlockedGrant(.grant, error.CredentialStoreFailed);
    try expectBlockedGrant(.{ .fail = error.TokenGrantRejected }, error.Rejected);
}

fn expectBlockedGrant(reply: TestRefresh, failure: providers.Credential.Error) !void {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var watched: WatchedIo = undefined;
    watched.init(std.testing.allocator);
    defer watched.threaded.deinit();
    test_refresh = reply;
    test_refresh_count = 0;
    var subject = try signedInSubject(watched.io(), &tmp, &.{
        .access = "revoked",
        .refresh = "old",
        .expires_ms = std.math.maxInt(i64),
    });
    defer subject.deinit();
    watched.vtable.dirRename = WatchedIo.failRename;
    try std.testing.expectError(failure, subject.credential().renew(&.{ .value = "revoked" }));
    watched.vtable.dirRename = watched.backend.dirRename;
    try std.testing.expectError(failure, subject.credential().token(std.testing.allocator));
    try std.testing.expectError(failure, subject.credential().renew(&.{ .value = "revoked" }));
    try std.testing.expectEqual(1, test_refresh_count);
    try expectStoredRefresh(io, &tmp, "old");

    try saveTokens(io, &tmp, &.{
        .access = "revoked",
        .refresh = "old",
        .expires_ms = std.math.maxInt(i64) - 1,
    });
    try std.testing.expectError(failure, subject.credential().token(std.testing.allocator));
    try saveTokens(io, &tmp, &.{ .access = "expired", .refresh = "old", .expires_ms = 0 });
    try std.testing.expectError(failure, subject.credential().token(std.testing.allocator));
    try saveTokens(io, &tmp, &.{
        .access = "replacement",
        .refresh = "old",
        .expires_ms = std.math.maxInt(i64),
    });
    try expectAccess("replacement", &subject);
    try std.testing.expectError(failure, subject.credential().renew(&.{ .value = "replacement" }));
    try std.testing.expectEqual(1, test_refresh_count);
    test_refresh = .grant_rotated;
    try saveTokens(io, &tmp, &.{
        .access = "replacement",
        .refresh = "rotated",
        .expires_ms = std.math.maxInt(i64),
    });
    try expectAccess("fresh", &subject);
    try std.testing.expectEqual(2, test_refresh_count);
    try expectStoredRefresh(io, &tmp, "next");
}

test "a successful token reply at cancellation commits before the caller exits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var reply: LateGrant = .{};
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
    var subject = try testSubject(@import("../anthropic/root.zig").oauth, io, &tmp, .{
        .transport = .{ .ptr = &reply, .vtable = &LateGrant.vtable },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    var future = try io.concurrent(renewOld, .{subject.credential()});
    try reply.reached.wait(io);
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try expectStoredRefresh(io, &tmp, "next");
    const token = try subject.accessToken(std.testing.allocator);
    defer token.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fresh", token.value);
}

test "a failed save of a grant at the deadline reports storage failure instead of a timeout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try saveTokens(io, &tmp, &.{ .access = "old", .refresh = "stored", .expires_ms = 0 });
    var watched: WatchedIo = undefined;
    watched.init(std.testing.allocator);
    defer watched.threaded.deinit();
    watched.vtable.sleep = WatchedIo.waitForLock;
    watched.vtable.dirRename = WatchedIo.failRename;
    var reply: LateGrant = .{ .io = watched.io() };
    var subject = try testSubject(@import("../anthropic/root.zig").oauth, watched.io(), &tmp, .{
        .transport = .{ .ptr = &reply, .vtable = &LateGrant.vtable },
        .timeouts = .{ .connect_ms = WatchedIo.connect_ms },
    });
    defer subject.deinit();
    try std.testing.expect(try subject.load());
    var future = try watched.io().concurrent(renewOld, .{subject.credential()});
    try reply.reached.wait(io);
    watched.blocked.set(io);
    try std.testing.expectError(error.CredentialStoreFailed, future.await(watched.io()));
    try expectStoredRefresh(io, &tmp, "stored");
}

test "the model fetch deadline reports a failed grant save instead of a timeout" {
    const Deadline = struct {
        clock: core.testing.StepClock,
        reply: LateGrant,

        const connect_ms = 4;

        fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
            const clock: *core.testing.StepClock = @alignCast(@fieldParentPtr(
                "threaded",
                threaded,
            ));
            const self: *@This() = @fieldParentPtr("clock", clock);
            if (timeout.duration.raw.toMilliseconds() < connect_ms)
                return self.reply.reached.wait(clock.io());
            var never: std.Io.Event = .unset;
            return never.wait(clock.io());
        }
    };
    var deadline: Deadline = undefined;
    deadline.clock.init(std.testing.allocator, 2);
    defer deadline.clock.deinit();
    deadline.clock.vtable.sleep = Deadline.sleep;
    deadline.clock.vtable.dirRename = WatchedIo.failRename;
    const io = deadline.clock.io();
    deadline.reply = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, io, &.{
        .store =
        \\{"anthropic-claude":{"access":"old","refresh":"stored","expires_ms":0}}
        ,
        .transport = .{ .ptr = &deadline.reply, .vtable = &LateGrant.vtable },
        .timeouts = .initFill(.{ .connect_ms = Deadline.connect_ms }),
    });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_claude } });
    try rig.recorder.expect("fetch_ended:anthropic-claude:0:CredentialStoreFailed");
}

const LateGrant = struct {
    io: std.Io = std.testing.io,
    reached: std.Io.Event = .unset,
    reader: std.Io.Reader = .fixed(
        \\{"access_token":"fresh","refresh_token":"next","expires_in":3600}
    ),

    const vtable: providers.Transport.VTable = .{ .open = open, .close = close };

    fn open(
        ptr: *anyopaque,
        _: *const providers.Transport.Request,
    ) providers.Transport.Error!providers.Transport.Reply {
        const self: *LateGrant = @ptrCast(@alignCast(ptr));
        const io = self.io;
        self.reached.set(io);
        var never: std.Io.Event = .unset;
        never.wait(io) catch {
            io.recancel();
            return .{ .status = .ok, .headers = &.{}, .body = &self.reader };
        };
        unreachable;
    }

    fn close(_: *anyopaque) void {}
};

threadlocal var watched_task = false;

const WatchedIo = struct {
    threaded: std.Io.Threaded,
    backend: *const std.Io.VTable,
    vtable: std.Io.VTable,
    blocked: std.Io.Event,
    resume_wait: std.Io.Event,
    waited_ms: i64,
    reads: usize,
    writer: ?struct { file: std.Io.File, release_ms: i64 },

    const connect_ms = 1234;

    fn init(self: *WatchedIo, gpa: std.mem.Allocator) void {
        self.threaded = .init(gpa, .{});
        self.backend = self.threaded.io().vtable;
        self.vtable = self.backend.*;
        self.vtable.futexWait = futexWait;
        self.blocked = .unset;
        self.resume_wait = .unset;
        self.waited_ms = 0;
        self.reads = 0;
        self.writer = null;
    }

    fn countReads(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        path: []const u8,
        options: std.Io.Dir.OpenFileOptions,
    ) std.Io.File.OpenError!std.Io.File {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *WatchedIo = @fieldParentPtr("threaded", threaded);
        self.reads += 1;
        return self.backend.dirOpenFile(userdata, dir, path, options);
    }

    fn measureLockWait(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *WatchedIo = @fieldParentPtr("threaded", threaded);
        const ms = timeout.duration.raw.toMilliseconds();
        if (ms >= 100) {
            var never: std.Io.Event = .unset;
            return never.wait(self.io());
        }
        self.waited_ms += ms;
        if (self.writer) |writer| {
            if (self.waited_ms == writer.release_ms) writer.file.unlock(self.io());
        }
    }

    fn pauseAfterHalfSecond(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *WatchedIo = @fieldParentPtr("threaded", threaded);
        self.waited_ms += timeout.duration.raw.toMilliseconds();
        if (self.waited_ms < 500) return;
        self.blocked.set(self.io());
        try self.resume_wait.wait(self.io());
    }

    fn renew(self: *WatchedIo, credential: providers.Credential) providers.Credential.Error!bool {
        defer self.blocked.set(self.io());
        return renewOld(credential);
    }

    fn next(self: *WatchedIo, provider: core.Provider) core.Provider.Error!?core.Provider.Event {
        watched_task = true;
        defer watched_task = false;
        defer self.blocked.set(self.io());
        return provider.next();
    }

    fn failRename(
        _: ?*anyopaque,
        _: std.Io.Dir,
        _: []const u8,
        _: std.Io.Dir,
        _: []const u8,
    ) std.Io.Dir.RenameError!void {
        return error.AccessDenied;
    }

    fn waitForLock(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *WatchedIo = @fieldParentPtr("threaded", threaded);
        if (timeout.duration.raw.toMilliseconds() == connect_ms)
            return self.blocked.wait(self.io());
        self.blocked.set(self.io());
        try self.resume_wait.wait(self.io());
    }

    fn io(self: *WatchedIo) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn futexWait(
        userdata: ?*anyopaque,
        ptr: *const u32,
        expected: u32,
        timeout: std.Io.Timeout,
    ) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *WatchedIo = @fieldParentPtr("threaded", threaded);
        if (watched_task) self.blocked.set(.{ .userdata = userdata, .vtable = self.backend });
        return self.backend.futexWait(userdata, ptr, expected, timeout);
    }
};

fn requestToken(
    subject: *Store(TestFlow),
    watched: bool,
) TokenError!providers.Credential.Token {
    watched_task = watched;
    defer watched_task = false;
    return subject.accessToken(std.testing.allocator);
}

test "a cancel ends a delayed 401 while another client refreshes the same credential" {
    var watched: WatchedIo = undefined;
    watched.init(std.testing.allocator);
    defer watched.threaded.deinit();
    const io = watched.io();
    const denied: providers.testing.FakeTransport.Reply = .{ .status = .unauthorized };
    var grant: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, io, &.{
        .store = testing.planStore("first"),
        .timeouts = .initFill(.{ .connect_ms = 0 }),
        .replies = &.{ denied, denied, denied, .{ .stall = &grant } },
    });
    defer rig.deinit();
    var first: @import("../Client.zig") = undefined;
    try rig.registry.open(&first, testing.openai_codex);
    defer first.deinit();
    var second: @import("../Client.zig") = undefined;
    try rig.registry.open(&second, testing.openai_codex);
    defer second.deinit();
    try testing.writeStore(io, &rig.tmp.?, testing.planStore("second"));
    try first.provider().open(&providers.testing.empty_request);
    defer first.provider().close();
    var refresh_request = try io.concurrent(core.Provider.open, .{
        second.provider(), &providers.testing.empty_request,
    });
    defer refresh_request.cancel(io) catch {};
    try grant.reached.wait(io);
    var reading = try io.concurrent(WatchedIo.next, .{ &watched, first.provider() });
    try watched.blocked.wait(io);
    try std.testing.expectError(error.Canceled, reading.cancel(io));
    try std.testing.expectError(error.Canceled, refresh_request.cancel(io));
    try std.testing.expect(grant.canceled);
}

test "a token request waits for the refresh that another task runs and refreshes nothing" {
    const gpa = std.testing.allocator;
    var watched: WatchedIo = undefined;
    watched.init(gpa);
    defer watched.threaded.deinit();
    const io = watched.io();
    test_refresh = .hold;
    test_refresh_count = 0;
    test_refresh_entered = .unset;
    test_refresh_release = .unset;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "stale",
        .refresh = "old",
        .expires_ms = 0,
    });
    defer subject.deinit();

    var first = try io.concurrent(requestToken, .{ &subject, false });
    try test_refresh_entered.wait(io);
    var second = try io.concurrent(requestToken, .{ &subject, true });
    try watched.blocked.wait(io);
    test_refresh_release.set(io);
    const first_token = try first.await(io);
    defer first_token.deinit(gpa);
    const second_token = try second.await(io);
    defer second_token.deinit(gpa);
    try std.testing.expectEqualStrings("fresh", first_token.value);
    try std.testing.expectEqualStrings("fresh", second_token.value);
    try std.testing.expectEqual(@as(u32, 1), test_refresh_count);
}

test "a cancel during a refresh releases the credential lock without a write" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    test_refresh = .hold;
    test_refresh_count = 0;
    test_refresh_entered = .unset;
    test_refresh_release = .unset;
    var subject = try signedInSubject(io, &tmp, &.{
        .access = "stale",
        .refresh = "old",
        .expires_ms = 0,
    });
    defer subject.deinit();
    var request = try io.concurrent(requestToken, .{ &subject, false });
    try test_refresh_entered.wait(io);
    try std.testing.expectError(error.Canceled, request.cancel(io));
    try expectStoredRefresh(io, &tmp, "old");
    var auth = try subject.signOutLocked();
    auth.deinit();
}
