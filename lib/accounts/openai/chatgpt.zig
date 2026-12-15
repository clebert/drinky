const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const json_store = @import("../json_store.zig");
const login = @import("../oauth/login.zig");
const store = @import("../oauth/store.zig");
const wire = @import("../oauth/wire.zig");
const identity = @import("identity.zig");

pub const sign_in: store.SignIn = .registration;
pub const secret: store.Secret = .access_token;
pub const callback_port = 1455;
pub const redirect_uri = std.fmt.comptimePrint(
    "http://127.0.0.1:{d}/auth/callback",
    .{callback_port},
);

const host_key = "openai_host";
const dynamic_client = "dynamic_agent_client";
const endpoint = "https://auth.openai.com/api/accounts";
const resource = "https://api.openai.com/v1";
const plan_scope = "chatgpt.tokens.use.direct";
const scopes = "openid profile email offline_access resource.invoke " ++ plan_scope;

pub const Tokens = struct {
    access: []const u8,
    refresh: []const u8,
    expires_ms: i64,
    client_id: []const u8,
    subject: []const u8,
    scope: []const u8,

    pub fn deinit(self: *const Tokens, gpa: std.mem.Allocator) void {
        gpa.free(self.access);
        gpa.free(self.refresh);
        gpa.free(self.client_id);
        gpa.free(self.subject);
        gpa.free(self.scope);
    }

    pub fn valid(self: *const Tokens) bool {
        return issuedClient(self.client_id) and self.subject.len != 0 and granted(self.scope) and
            providers.Transport.validHeaderValue(self.access) and self.refresh.len != 0;
    }

    pub fn sameRegistration(self: *const Tokens, other: *const Tokens) bool {
        return std.mem.eql(u8, self.client_id, other.client_id) and
            std.mem.eql(u8, self.subject, other.subject);
    }
};

const Location = struct { path: []const u8, account: []const u8 };

const Grant = union(enum) {
    registration: struct { client_id: []const u8, nonce: []const u8 },
    renewal: *const Tokens,
};

fn issuedClient(client: []const u8) bool {
    if (client.len == 0 or std.mem.eql(u8, client, dynamic_client)) return false;
    for (client) |byte| if (byte <= ' ' or byte > '~') return false;
    return true;
}

fn granted(scope: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, scope, ' ');
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, plan_scope)) return true;
    }
    return false;
}

fn validHost(id: []const u8) bool {
    const pattern = "urn:uuid:xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx";
    if (id.len != pattern.len) return false;
    for (id, pattern) |byte, expected| switch (expected) {
        'x' => if (!std.ascii.isHex(byte)) return false,
        'y' => if (std.mem.findScalar(u8, "89abAB", byte) == null) return false,
        else => if (byte != expected) return false,
    };
    return true;
}

fn hostId(
    gpa: std.mem.Allocator,
    io: std.Io,
    location: *const Location,
) store.SignInError![]u8 {
    var transaction = try json_store.Transaction.begin(gpa, io, &.{
        .path = location.path,
        .key = host_key,
    }, .{});
    defer transaction.deinit();
    if (try transaction.read()) |existing| {
        var file = existing;
        defer file.deinit();
        if (file.checkedEntry(location.account) catch return error.InvalidSavedEntry) |entry| {
            _ = store.borrowEntry(Tokens, entry) catch return error.InvalidSavedEntry;
            return error.BadCredentials;
        }
        if (try file.checkedEntry(host_key)) |host| {
            const id = providers.json.string(host.getPtr("ext_agent_host_id")) orelse
                return error.CorruptStore;
            if (!validHost(id)) return error.CorruptStore;
            return gpa.dupe(u8, id);
        }
    }
    var bytes: [16]u8 = undefined;
    try io.randomSecure(&bytes);
    bytes[6] = 0x40 | (bytes[6] & 0x0f);
    bytes[8] = 0x80 | (bytes[8] & 0x3f);
    const hex = std.fmt.bytesToHex(bytes, .lower);
    const id = try gpa.print("urn:uuid:{s}-{s}-{s}-{s}-{s}", .{
        hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32],
    });
    errdefer gpa.free(id);
    try transaction.write(.{ .ext_agent_host_id = id }, .{});
    return id;
}

pub fn register(
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    context: *const login.Context,
    location: *const Location,
) store.SignInError!Tokens {
    const host = try hostId(gpa, io, location);
    defer gpa.free(host);
    var retry: ?struct {
        client_id: []const u8,
        code_hash: [std.crypto.hash.sha2.Sha256.digest_length]u8,
    } = null;
    defer if (retry) |previous| gpa.free(previous.client_id);
    for (0..2) |_| {
        try io.checkCancel();
        const pending = if (retry) |previous| previous.client_id else null;
        const pkce, const nonce = try wire.registrationSecrets(io);
        const query = try wire.formBody(gpa, &.{
            .{ .name = "client_id", .value = pending orelse dynamic_client },
            .{ .name = "agent_name_hint", .value = if (pending == null) "Drinky" else null },
            .{ .name = "ext_agent_host_id", .value = host },
            .{ .name = "response_type", .value = "code" },
            .{ .name = "redirect_uri", .value = redirect_uri },
            .{ .name = "scope", .value = scopes },
            .{ .name = "resource", .value = resource },
            .{ .name = "state", .value = &pkce.state },
            .{ .name = "nonce", .value = &nonce },
            .{ .name = "code_challenge_method", .value = "S256" },
            .{ .name = "code_challenge", .value = &pkce.challenge },
        });
        defer gpa.free(query);
        const url = try gpa.print(endpoint ++ "/authorize?{s}", .{query});
        defer gpa.free(url);
        const redirect = try login.receive(gpa, context, &.{
            .url = url,
            .port = callback_port,
            .expected = .{
                .state = &pkce.state,
                .registration = .{ .uri = redirect_uri, .client_id = pending },
            },
        });
        defer redirect.deinit(gpa);
        const state = redirect.state orelse return error.StateMismatch;
        if (!std.mem.eql(u8, state, &pkce.state)) return error.StateMismatch;
        const client = redirect.client_id orelse pending orelse return error.AuthorizationFailed;
        if (!issuedClient(client) or redirect.code.len == 0) return error.AuthorizationFailed;
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(redirect.code, &digest, .{});
        if (retry) |previous| {
            if (!std.mem.eql(u8, client, previous.client_id) or
                std.mem.eql(u8, &digest, &previous.code_hash)) return error.AuthorizationFailed;
        }
        try io.checkCancel();
        const form = try wire.formBody(gpa, &.{
            .{ .name = "grant_type", .value = "authorization_code" },
            .{ .name = "client_id", .value = client },
            .{ .name = "code", .value = redirect.code },
            .{ .name = "code_verifier", .value = &pkce.verifier },
            .{ .name = "redirect_uri", .value = redirect_uri },
            .{ .name = "resource", .value = resource },
        });
        defer gpa.free(form);
        return exchange(gpa, io, link, form, &.{
            .registration = .{ .client_id = client, .nonce = &nonce },
        }) catch |err| switch (err) {
            error.InvalidGrant => {
                if (retry != null) return error.TokenGrantRejected;
                const client_id = try gpa.dupe(u8, client);
                retry = .{ .client_id = client_id, .code_hash = digest };
                continue;
            },
            else => |other| return other,
        };
    }
    unreachable;
}

pub fn revocationForm(gpa: std.mem.Allocator, tokens: *const Tokens) error{OutOfMemory}![]u8 {
    return wire.formBody(gpa, &.{
        .{ .name = "token", .value = tokens.refresh },
        .{ .name = "token_type_hint", .value = "refresh_token" },
        .{ .name = "client_id", .value = tokens.client_id },
    });
}

const Revocation = enum { confirmed, unconfirmed, retry };

pub fn revoke(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    form: []const u8,
) error{OutOfMemory}!store.Revocation {
    for (0..2) |attempt| {
        if (attempt != 0) core.timeout.sleep(io, 200) catch return .unconfirmed;
        io.checkCancel() catch return .unconfirmed;
        const args = .{ gpa, io, transport, form };
        const result = core.timeout.run(io, 2000, postRevocation, args, null) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ConcurrencyUnavailable => return .unavailable,
                error.Timeout,
                error.ReadFailed,
                error.WriteFailed,
                error.ConnectionRefused,
                error.ConnectionResetByPeer,
                error.ConnectionTimedOut,
                error.TlsInitializationFailed,
                error.HostUnreachable,
                error.NetworkDown,
                error.NetworkUnreachable,
                error.NameServerFailure,
                error.NoAddressReturned,
                error.HttpConnectionClosing,
                error.HttpRequestTruncated,
                error.HttpChunkTruncated,
                => continue,
                else => return .unconfirmed,
            };
        switch (result) {
            .confirmed => return .confirmed,
            .unconfirmed => return .unconfirmed,
            .retry => continue,
        }
    }
    return .unconfirmed;
}

fn postRevocation(
    gpa: std.mem.Allocator,
    io: std.Io,
    transport: ?providers.Transport,
    form: []const u8,
) (providers.Transport.Error || std.Io.Reader.ShortError)!Revocation {
    var http: providers.Http = .init(gpa, io);
    defer http.deinit();
    const chosen = transport orelse http.transport();
    const reply = try chosen.open(&.{
        .url = endpoint ++ "/oauth/revoke",
        .content_type = wire.form_content_type,
        .body = form,
    });
    defer chosen.close();
    if (reply.status.class() == .server_error) return .retry;
    if (reply.status != .ok) return .unconfirmed;
    var byte: [1]u8 = undefined;
    if (try reply.body.readSliceShort(&byte) != 0) return .unconfirmed;
    if (reply.header("content-length")) |value| {
        const digits = std.mem.trim(u8, value, " \t");
        for (digits) |digit| if (!std.ascii.isDigit(digit)) return .unconfirmed;
        const length = std.fmt.parseInt(u64, digits, 10) catch return .unconfirmed;
        if (length != 0) return .retry;
    }
    return .confirmed;
}

pub fn refresh(
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    tokens: *const Tokens,
) wire.Error!Tokens {
    const form = try wire.formBody(gpa, &.{
        .{ .name = "grant_type", .value = "refresh_token" },
        .{ .name = "client_id", .value = tokens.client_id },
        .{ .name = "refresh_token", .value = tokens.refresh },
        .{ .name = "resource", .value = resource },
    });
    defer gpa.free(form);
    return exchange(gpa, io, link, form, &.{ .renewal = tokens }) catch |err| switch (err) {
        error.InvalidGrant => error.TokenGrantRejected,
        else => |other| other,
    };
}

fn exchange(
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    form: []const u8,
    grant: *const Grant,
) wire.RegistrationError!Tokens {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const body = try wire.postRegistration(scratch, io, link, &.{
        .url = endpoint ++ "/oauth/token",
        .body = form,
    });
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const object = try providers.json.parseObject(scratch, body) orelse
        return error.BadTokenResponse;
    const scope = if (object.getPtr("scope")) |value|
        providers.json.string(value) orelse return error.TokenGrantRejected
    else switch (grant.*) {
        .registration => return error.AuthorizationDenied,
        .renewal => |previous| previous.scope,
    };
    if (!granted(scope)) return switch (grant.*) {
        .registration => error.AuthorizationDenied,
        .renewal => error.TokenGrantRejected,
    };
    if (object.getPtr("token_type")) |value| {
        const kind = providers.json.string(value) orelse return error.BadTokenResponse;
        if (!std.ascii.eqlIgnoreCase(kind, "Bearer")) return error.BadTokenResponse;
    }
    if (providers.json.integer(object.getPtr("expires_in")) == null) return error.MissingExpiry;
    const reply = try wire.readReply(gpa, object, &.{ .now_ms = now_ms });
    errdefer reply.deinit(gpa);
    if (!providers.Transport.validHeaderValue(reply.access)) return error.MissingAccessToken;
    const client, const subject = switch (grant.*) {
        .registration => |attempt| verified: {
            const token = providers.json.string(object.getPtr("id_token")) orelse
                return error.BadTokenResponse;
            const id = try identity.subject(scratch, io, link, token, &.{
                .client_id = attempt.client_id,
                .nonce = attempt.nonce,
            });
            break :verified .{ attempt.client_id, id };
        },
        .renewal => |previous| .{ previous.client_id, previous.subject },
    };
    const client_owned = try gpa.dupe(u8, client);
    errdefer gpa.free(client_owned);
    const subject_owned = try gpa.dupe(u8, subject);
    errdefer gpa.free(subject_owned);
    return .{
        .access = reply.access,
        .refresh = reply.refresh,
        .expires_ms = reply.expires_ms,
        .client_id = client_owned,
        .subject = subject_owned,
        .scope = try gpa.dupe(u8, scope),
    };
}

test "a refresh without a changed scope retains the grant and releases partial credentials" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        expectRenewal,
        .{},
    );
}

fn expectRenewal(gpa: std.mem.Allocator) !void {
    var transport: providers.testing.FakeTransport = .{
        .gpa = std.testing.allocator,
        .replies = &.{.{ .body =
        \\{"access_token":"next","refresh_token":"new","expires_in":3600,"token_type":"Bearer"}
        }},
    };
    defer transport.deinit();
    const tokens = try refresh(gpa, std.testing.io, &.{
        .transport = transport.transport(),
        .timeouts = null,
    }, &.{
        .access = "old",
        .refresh = "previous",
        .expires_ms = 0,
        .client_id = "issued",
        .subject = "user",
        .scope = "openid chatgpt.tokens.use.direct",
    });
    defer tokens.deinit(gpa);
    try std.testing.expectEqualStrings("openid chatgpt.tokens.use.direct", tokens.scope);
    try std.testing.expectEqualStrings("new", tokens.refresh);
    try std.testing.expectEqualStrings("next", tokens.access);
}
