const std = @import("std");

const providers = @import("providers");

const callback = @import("../oauth/callback.zig");
const store = @import("../oauth/store.zig");
const wire = @import("../oauth/wire.zig");
const oauth = @import("oauth.zig");

const create_key_url = "https://api.anthropic.com/api/oauth/claude_cli/create_api_key";

pub const sign_in: store.SignIn = .callback;
pub const secret: store.Secret = .api_key;
pub const callback_port = 53693;

const console: oauth.Authorization = .{
    .url = "https://platform.claude.com/oauth/authorize",
    .port = callback_port,
    .scope = "org%3Acreate_api_key%20user%3Aprofile",
};

const Field = enum { access_token, raw_key };

pub fn authorizeUrl(gpa: std.mem.Allocator, pkce: *const wire.Pkce) ![]u8 {
    return oauth.authorizeUrlOf(gpa, console, pkce);
}

pub fn exchange(
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    redirect: *const callback.Redirect,
    pkce: *const wire.Pkce,
) !store.ApiKey {
    const payload = try oauth.postCode(gpa, io, link, callback_port, redirect, pkce);
    defer gpa.free(payload);
    const access = try parseField(gpa, payload, .access_token);
    defer gpa.free(access);
    return .{ .api_key = try createApiKey(gpa, io, link, access) };
}

fn createApiKey(
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *const wire.Link,
    access: []const u8,
) ![]u8 {
    const authorization = try gpa.print("Bearer {s}", .{access});
    defer gpa.free(authorization);
    const payload = try wire.postBearer(gpa, io, link, &.{
        .url = create_key_url,
        .authorization = authorization,
    });
    defer gpa.free(payload);
    return parseField(gpa, payload, .raw_key);
}

fn parseField(gpa: std.mem.Allocator, body: []const u8, field: Field) ![]u8 {
    const parsed = try wire.parseJson(gpa, body);
    defer parsed.deinit();
    const object = providers.json.object(&parsed.value) orelse return error.BadTokenResponse;
    if (providers.json.string(object.getPtr(@tagName(field)))) |text| {
        if (text.len != 0) return gpa.dupe(u8, text);
    }
    return switch (field) {
        .access_token => error.MissingAccessToken,
        .raw_key => error.MissingApiKey,
    };
}

test authorizeUrl {
    var pkce: wire.Pkce = undefined;
    @memset(&pkce.verifier, 'v');
    @memset(&pkce.challenge, 'c');
    @memset(&pkce.state, 's');
    const url = try authorizeUrl(std.testing.allocator, &pkce);
    defer std.testing.allocator.free(url);
    try std.testing.expect(std.mem.startsWith(u8, url, console.url ++ "?code=true&client_id="));
    try std.testing.expect(std.mem.find(u8, url, "state=sss") != null);
    try std.testing.expect(std.mem.find(u8, url, "vvv") == null);
    try std.testing.expect(std.mem.find(u8, url, "org%3Acreate_api_key") != null);
    try std.testing.expect(std.mem.find(u8, url, "53693") != null);
}

test parseField {
    const gpa = std.testing.allocator;
    const body = "{\"raw_key\":\"sk-ant-api03-x\"}";
    const key = try parseField(gpa, body, .raw_key);
    defer gpa.free(key);
    try std.testing.expectEqualStrings("sk-ant-api03-x", key);
    try std.testing.expectError(error.MissingAccessToken, parseField(gpa, body, .access_token));
    try std.testing.expectError(
        error.MissingApiKey,
        parseField(gpa, "{\"other\":\"y\"}", .raw_key),
    );
}
