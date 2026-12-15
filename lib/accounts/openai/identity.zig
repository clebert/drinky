const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const wire = @import("../oauth/wire.zig");
const testing = @import("../testing.zig");

const issuer = "https://auth.openai.com";
const keys_url = issuer ++ "/.well-known/jwks.json";

const Expected = struct {
    client_id: []const u8,
    nonce: []const u8,
};

pub fn subject(
    arena: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    token: []const u8,
    expected: *const Expected,
) wire.Error![]const u8 {
    var parts = std.mem.splitScalar(u8, token, '.');
    const header = try object(arena, parts.first());
    const payload = parts.next() orelse return error.BadTokenResponse;
    const signature = try decode(arena, parts.next() orelse return error.BadTokenResponse);
    if (parts.next() != null or !matches(header.getPtr("alg"), "RS256") or header.contains("crit"))
        return error.BadTokenResponse;
    const kid = providers.json.string(header.getPtr("kid")) orelse return error.BadTokenResponse;
    if (kid.len == 0) return error.BadTokenResponse;
    const keys = try wire.get(arena, io, link, keys_url);
    const document = try providers.json.parseObject(arena, keys) orelse
        return error.BadTokenResponse;
    const key = try publicKey(arena, document, kid);
    const message = token[0..std.mem.findScalarLast(u8, token, '.').?];
    switch (signature.len) {
        inline 256, 384, 512 => |size| {
            if (key.n.bits() != size * 8) return error.BadTokenResponse;
            std.crypto.Certificate.rsa.PKCS1v1_5Signature.verify(
                size,
                signature[0..size],
                message,
                key,
                std.crypto.hash.sha2.Sha256,
            ) catch return error.BadTokenResponse;
        },
        else => return error.BadTokenResponse,
    }
    const claims = try object(arena, payload);
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    return validate(claims, expected, @divFloor(now_ms, std.time.ms_per_s));
}

fn validate(
    claims: *const std.json.ObjectMap,
    expected: *const Expected,
    now_seconds: i64,
) error{BadTokenResponse}![]const u8 {
    if (!matches(claims.getPtr("iss"), issuer) or
        !matches(claims.getPtr("nonce"), expected.nonce)) return error.BadTokenResponse;
    if (claims.contains("azp") and !matches(claims.getPtr("azp"), expected.client_id))
        return error.BadTokenResponse;
    if (!matches(claims.getPtr("aud"), expected.client_id)) {
        const audiences = providers.json.array(claims.getPtr("aud")) orelse
            return error.BadTokenResponse;
        if (audiences.items.len != 1) return error.BadTokenResponse;
        const audience = providers.json.string(&audiences.items[0]) orelse
            return error.BadTokenResponse;
        if (!std.mem.eql(u8, audience, expected.client_id)) return error.BadTokenResponse;
    }
    const expiry = providers.json.integer(claims.getPtr("exp")) orelse
        return error.BadTokenResponse;
    if (expiry <= now_seconds) return error.BadTokenResponse;
    const id = providers.json.string(claims.getPtr("sub")) orelse return error.BadTokenResponse;
    if (id.len == 0) return error.BadTokenResponse;
    return id;
}

fn publicKey(
    arena: std.mem.Allocator,
    document: *const std.json.ObjectMap,
    kid: []const u8,
) wire.Error!std.crypto.Certificate.rsa.PublicKey {
    const keys = providers.json.array(document.getPtr("keys")) orelse return error.BadTokenResponse;
    for (keys.items) |*item| {
        const key = providers.json.object(item) orelse continue;
        if (!matches(key.getPtr("kid"), kid) or !matches(key.getPtr("kty"), "RSA")) continue;
        if (key.contains("alg") and !matches(key.getPtr("alg"), "RS256")) continue;
        if (key.contains("use") and !matches(key.getPtr("use"), "sig")) continue;
        const n = providers.json.string(key.getPtr("n")) orelse return error.BadTokenResponse;
        const e = providers.json.string(key.getPtr("e")) orelse return error.BadTokenResponse;
        const modulus = try decode(arena, n);
        const exponent = try decode(arena, e);
        if (modulus.len > 512 or exponent.len > 4) return error.BadTokenResponse;
        return std.crypto.Certificate.rsa.PublicKey.fromBytes(exponent, modulus) catch
            error.BadTokenResponse;
    }
    return error.BadTokenResponse;
}

fn matches(field: ?*const std.json.Value, value: []const u8) bool {
    const actual = providers.json.string(field) orelse return false;
    return std.mem.eql(u8, actual, value);
}

fn object(arena: std.mem.Allocator, encoded: []const u8) wire.Error!*const std.json.ObjectMap {
    const bytes = try decode(arena, encoded);
    return try providers.json.parseObject(arena, bytes) orelse error.BadTokenResponse;
}

fn decode(arena: std.mem.Allocator, encoded: []const u8) wire.Error![]const u8 {
    if (encoded.len == 0) return error.BadTokenResponse;
    const decoder = std.base64.url_safe_no_pad.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return error.BadTokenResponse;
    const buffer = try arena.alloc(u8, size);
    decoder.decode(buffer, encoded) catch return error.BadTokenResponse;
    return buffer;
}

test "RS256 verifies the signed message with the matching published key only" {
    const gpa = std.testing.allocator;
    const token = try testing.ChatGpt.issue(gpa, "random");
    defer gpa.free(token);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        expectVerified,
        .{token},
    );
    var transport: providers.testing.FakeTransport = .{
        .gpa = gpa,
        .replies = &.{ .{ .body = "{\"keys\":[]}" }, .{ .body = testing.ChatGpt.keys } },
    };
    defer transport.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const link: wire.Link = .{ .transport = transport.transport(), .timeouts = null };
    const expected: Expected = .{ .client_id = "issued", .nonce = "random" };
    for (0..2) |index| {
        if (index == 1) {
            const byte = &token[token.len - 3];
            byte.* = if (byte.* == 'A') 'B' else 'A';
        }
        try std.testing.expectError(error.BadTokenResponse, subject(
            arena.allocator(),
            std.testing.io,
            &link,
            token,
            &expected,
        ));
    }
}

fn expectVerified(gpa: std.mem.Allocator, token: []const u8) !void {
    var transport: providers.testing.FakeTransport = .{
        .gpa = std.testing.allocator,
        .replies = &.{.{ .body = testing.ChatGpt.keys }},
    };
    defer transport.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const id = try subject(arena.allocator(), std.testing.io, &.{
        .transport = transport.transport(),
        .timeouts = null,
    }, token, &.{ .client_id = "issued", .nonce = "random" });
    try std.testing.expectEqualStrings("subject", id);
    try std.testing.expectEqualStrings(
        "GET https://auth.openai.com/.well-known/jwks.json\n\n",
        transport.requests.items[0],
    );
}

test "identity requires the issuer, client, nonce, unexpired time and subject" {
    const parsed = try wire.parseJson(std.testing.allocator,
        \\{"iss":"https://auth.openai.com","aud":["issued"],"exp":101,"nonce":"n","sub":"id"}
    );
    defer parsed.deinit();
    const claims = &parsed.value.object;
    const expected: Expected = .{ .client_id = "issued", .nonce = "n" };
    try std.testing.expectEqualStrings("id", try validate(claims, &expected, 100));
    try std.testing.expectError(error.BadTokenResponse, validate(claims, &expected, 101));
    for ([_][]const u8{ "iss", "aud", "nonce", "sub" }) |field| {
        const value = claims.getPtr(field).?;
        const original = value.*;
        defer value.* = original;
        value.* = .{ .string = "" };
        try std.testing.expectError(error.BadTokenResponse, validate(claims, &expected, 100));
    }
}
