const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const json_store = @import("json_store.zig");
const Model = @import("Model.zig");
const oauth = @import("oauth/root.zig");
const Registry = @import("Registry.zig");
const Servers = @import("Servers.zig");

const tmp_root = ".zig-cache/tmp/";

pub const anthropic_claude = Account.index("anthropic-claude").?;
pub const anthropic_console = Account.index("anthropic-console").?;
pub const anthropic = Account.index("anthropic").?;
pub const openai_chatgpt = Account.index("openai-chatgpt").?;
pub const openai_codex = Account.index("openai-codex").?;
pub const openai = Account.index("openai").?;
pub const xai_grok = Account.index("xai-grok").?;
pub const xai = Account.index("xai").?;
pub const openrouter = Account.index("openrouter").?;
pub const deepseek = Account.index("deepseek").?;
pub const thinkingmachines = Account.index("thinkingmachines").?;
pub const mistral = Account.index("mistral").?;
pub const server = Account.index("server").?;

const Recorder = core.testing.Recorder(Registry.Event, render);

pub const FakeBrowser = struct {
    opens: bool = false,
    launches: usize = 0,
    reaps: usize = 0,

    const vtable: oauth.login.Browser.VTable = .{ .launch = launch, .reap = reap };

    pub fn browser(self: *FakeBrowser) oauth.login.Browser {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn launch(ptr: *anyopaque, _: []const u8) error{Canceled}!bool {
        const self: *FakeBrowser = @ptrCast(@alignCast(ptr));
        self.launches += 1;
        return self.opens;
    }

    fn reap(ptr: *anyopaque) void {
        const self: *FakeBrowser = @ptrCast(@alignCast(ptr));
        self.reaps += 1;
    }
};

pub const FakeLoopback = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    port: ?u16 = null,
    refuses: bool = false,
    stall_replay: ?*std.Io.Event = null,
    replay_canceled: bool = false,
    line_buffer: [oauth.callback.paste_bytes_max]u8 = undefined,
    line_length: usize = 0,
    arrived: std.Io.Event = .unset,

    const replays_max = 16;

    const vtable: oauth.callback.Loopback.VTable = .{
        .listen = listen,
        .receive = receive,
        .close = close,
        .replay = replay,
    };

    pub fn loopback(self: *FakeLoopback) oauth.callback.Loopback {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn listening(self: *FakeLoopback) ?u16 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.port;
    }

    fn listen(ptr: *anyopaque, port: u16) std.Io.net.IpAddress.ListenError!void {
        const self: *FakeLoopback = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.port = port;
        self.arrived.reset();
    }

    fn receive(
        ptr: *anyopaque,
        gpa: std.mem.Allocator,
        expected: *const oauth.callback.Expected,
    ) oauth.callback.Loopback.ReceiveError!oauth.callback.Redirect {
        const self: *FakeLoopback = @ptrCast(@alignCast(ptr));
        for (0..replays_max) |_| {
            try self.arrived.wait(self.io);
            var request_buffer: [oauth.callback.paste_bytes_max + 16]u8 = undefined;
            const request_line = request: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                self.arrived.reset();
                const line = self.line_buffer[0..self.line_length];
                break :request std.mem.print(&request_buffer, "GET {s} HTTP/1.1", .{line}) catch
                    unreachable;
            };
            if (try oauth.callback.redirectOf(gpa, &.{
                .request_line = request_line,
                .expected = expected,
            })) |redirect| return redirect;
        }
        return error.CallbackTimeout;
    }

    fn close(ptr: *anyopaque) void {
        const self: *FakeLoopback = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.port = null;
    }

    fn replay(
        ptr: *anyopaque,
        port: u16,
        line: []const u8,
    ) oauth.callback.Loopback.ReplayError!void {
        const self: *FakeLoopback = @ptrCast(@alignCast(ptr));
        if (self.stall_replay) |started| {
            var never: std.Io.Event = .unset;
            started.set(self.io);
            never.wait(self.io) catch |err| {
                self.replay_canceled = true;
                return err;
            };
            unreachable;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.refuses or self.port != port) return error.ConnectionRefused;
        @memcpy(self.line_buffer[0..line.len], line);
        self.line_length = line.len;
        self.arrived.set(self.io);
    }
};

pub const Rig = struct {
    gpa: std.mem.Allocator,
    tmp: ?std.testing.TmpDir,
    home_buffer: [128]u8,
    environment: std.process.Environ.Map,
    transport: providers.testing.FakeTransport,
    browser: FakeBrowser,
    loopback: FakeLoopback,
    recorder: Recorder,
    registry: Registry,

    const Options = struct {
        home: ?[]const u8 = null,
        store: ?[]const u8 = null,
        keys: []const [2][]const u8 = &.{},
        variables: []const [2][]const u8 = &.{},
        replies: []const providers.testing.FakeTransport.Reply = &.{},
        transport: ?providers.Transport = null,
        timeouts: Registry.Timeouts = Registry.timeouts_default,
        servers: []const Servers.Server = &.{},
    };

    pub fn init(self: *Rig, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
        self.gpa = gpa;
        self.tmp = null;
        errdefer if (self.tmp) |*tmp| tmp.cleanup();
        std.debug.assert(options.home == null or options.store == null);
        const home = options.home orelse home: {
            self.tmp = std.testing.tmpDir(.{});
            if (options.store) |store| try writeStore(io, &self.tmp.?, store);
            break :home try tmpHome(&self.home_buffer, &self.tmp.?);
        };
        try saveKeys(gpa, io, home, options.keys);
        self.environment = .init(gpa);
        errdefer self.environment.deinit();
        for (options.variables) |variable| try self.environment.put(variable[0], variable[1]);
        self.transport = .{ .gpa = gpa, .replies = options.replies };
        errdefer self.transport.deinit();
        self.browser = .{};
        self.loopback = .{ .io = io };
        self.recorder.init(gpa, io);
        errdefer self.recorder.deinit();
        try self.registry.init(gpa, io, &.{
            .directories = .{ .working_directory = ".", .home = home },
            .environment = &self.environment,
            .sink = self.recorder.sink(),
            .timeouts = options.timeouts,
            .servers = options.servers,
            .transport = options.transport orelse self.transport.transport(),
            .browser = self.browser.browser(),
            .loopback = self.loopback.loopback(),
        });
    }

    pub fn deinit(self: *Rig) void {
        self.registry.deinit();
        self.transport.deinit();
        self.recorder.deinit();
        self.environment.deinit();
        if (self.tmp) |*tmp| tmp.cleanup();
    }

    pub fn seed(self: *Rig, account: usize, names: []const []const u8) !void {
        var models: [8]Model = undefined;
        std.debug.assert(names.len <= models.len);
        for (names, 0..) |name, index| {
            models[index] = try Model.init(name);
            models[index].context_window = 200_000;
            models[index].thinking = .supported;
            models[index].addEffort(.low);
            models[index].addEffort(.high);
        }
        try self.registry.catalog.setAccount(account, models[0..names.len], .local_and_saved);
    }
};

fn render(writer: *std.Io.Writer, event: *const Registry.Event) std.Io.Writer.Error!void {
    switch (event.*) {
        .refused => |refusal| {
            try writer.writeAll("refused:");
            try writeTarget(writer, refusal.account, &refusal.server);
            try writer.print(":{t}:{t}", .{ refusal.command, refusal.reason });
        },
        .authorization => |authorization| try writer.print("authorization:{s}:{s}", .{
            Account.table[authorization.account].id,
            authorization.url,
        }),
        .browser_launch_failed => |account| try writer.print("browser_launch_failed:{s}", .{
            Account.table[account].id,
        }),
        .paste_replayed => try writer.writeAll("paste_replayed"),
        .paste_refused => |refusal| switch (refusal) {
            .not_waiting => try writer.writeAll("paste_refused:not_waiting"),
            .not_a_redirect => |account| try writer.print(
                "paste_refused:not_a_redirect:{s}",
                .{Account.table[account].id},
            ),
            .replay_failed => |err| try writer.print("paste_refused:replay_failed:{t}", .{err}),
        },
        .login_ended => |ended| {
            const id = Account.table[ended.account].id;
            if (ended.outcome) |login| switch (login) {
                .saved => try writer.print("login_ended:{s}:saved", .{id}),
                .memory_only => try writer.print("login_ended:{s}:memory_only", .{id}),
            } else |err| try writer.print("login_ended:{s}:failed:{t}", .{ id, err });
        },
        .logout_ended => |ended| {
            const id = Account.table[ended.account].id;
            const release = ended.outcome.local catch |err| return writer.print(
                "logout_ended:{s}:failed:{t}:{t}",
                .{ id, err, ended.outcome.remote },
            );
            try writer.print("logout_ended:{s}:{t}:{t}", .{ id, release, ended.outcome.remote });
            switch (release) {
                .removed => |removed| if (removed.models_remove_error) |err|
                    try writer.print(":{t}", .{err}),
                .released_stale => {},
            }
        },
        .fetch_ended => |ended| {
            try writer.writeAll("fetch_ended:");
            try writeTarget(writer, ended.account, &ended.server);
            try renderRefresh(writer, &ended.refresh);
        },
        .key_checked => |ended| {
            try writer.writeAll("key_checked:");
            try writeTarget(writer, ended.account, &ended.server);
            const checked = ended.outcome catch |err|
                return writer.print(":failed:{t}", .{err});
            try writer.print(":{t}", .{checked.commit});
            try renderRefresh(writer, &checked.refresh);
        },
    }
}

fn writeTarget(
    writer: *std.Io.Writer,
    account: usize,
    server_name: *const ?Servers.Name,
) std.Io.Writer.Error!void {
    try writer.writeAll(Account.table[account].id);
    if (server_name.*) |*name| try writer.print("/{s}", .{name.text()});
}

fn renderRefresh(
    writer: *std.Io.Writer,
    refresh: *const Registry.Refresh,
) std.Io.Writer.Error!void {
    try writer.print(":{d}", .{refresh.count});
    if (refresh.models_error) |err| try writer.print(":{t}", .{err});
    if (refresh.models_save_error) |err| try writer.print(":save:{t}", .{err});
    if (refresh.metadata_error) |err| try writer.print(":metadata:{t}", .{err});
    if (refresh.metadata_save_error) |err| try writer.print(":metadata_save:{t}", .{err});
}

pub fn saveKeys(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    keys: []const [2][]const u8,
) !void {
    if (keys.len == 0) return;
    const path = try json_store.locate(gpa, &.{ .working_directory = ".", .home = home }, .auth);
    defer gpa.free(path);
    for (keys) |entry| {
        const account = entry[0][0 .. std.mem.findScalar(u8, entry[0], '/') orelse entry[0].len];
        std.debug.assert(Account.index(account) != null);
        try json_store.save(gpa, io, &.{ .path = path, .key = entry[0] }, .{
            .api_key = entry[1],
        }, .{});
    }
}

pub fn fakeJwt(gpa: std.mem.Allocator, claims: []const u8) ![]u8 {
    var encoded: [1024]u8 = undefined;
    const middle = std.base64.url_safe_no_pad.Encoder.encode(&encoded, claims);
    return gpa.print("e30.{s}.sig", .{middle});
}

pub fn tmpHome(buffer: []u8, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.mem.print(buffer, tmp_root ++ "{s}", .{tmp.sub_path});
}

pub fn tmpPath(buffer: []u8, tmp: *const std.testing.TmpDir, sub_path: []const u8) ![]const u8 {
    return std.mem.print(buffer, tmp_root ++ "{s}/{s}", .{ tmp.sub_path, sub_path });
}

pub fn planStore(comptime generation: []const u8) []const u8 {
    return "{ \"openai-codex\": { \"access\": \"access-" ++ generation ++
        "\", \"refresh\": \"refresh-" ++ generation ++
        "\", \"expires_ms\": 4102444800000, \"account_id\": \"account-1\" } }";
}

pub fn writeStore(io: std.Io, tmp: *const std.testing.TmpDir, data: []const u8) !void {
    var directory = try tmp.dir.createDirPathOpen(io, ".drinky", .{});
    directory.close(io);
    try tmp.dir.writeFile(io, .{ .sub_path = ".drinky/auth.json", .data = data });
}

pub fn metadataDocument(comptime id: []const u8, comptime protocol: []const u8) []const u8 {
    return "{\"models\":{\"" ++ id ++ "\":{\"id\":\"" ++ id ++ "\",\"type\":\"chat\"," ++
        "\"capabilities\":{\"tools\":{\"supported\":true}},\"limit\":{\"context\":1}," ++
        "\"api\":{\"" ++ protocol ++ "\":{}}}}}";
}

pub const ChatGpt = struct {
    const modulus =
        "sQuPlqCA4B24lFlmtGce1ltAjYIIARqd_qAnOSuRB6IjPWSPKyz6MWWQqw_50TPElpcLPHFx1ozgCN90" ++
        "SNzcEZx6ujRmIzhgQcz6lx1PVjD10eLzCnPoY_VrnlX-cKwUTjFry32ovHOwXqgzk7YMy7wylpizbGnI" ++
        "8lNtq0UGvW1dwgwpLjxRmnBy3SIrkJoWmlSqGm-x3Y78WepJAk3CicBJbhdehwK47NV4X5wNMZRL5dRs" ++
        "30cuFRmBEz1uUMGUR4QSWtgZrI_6sCqangeGFCzADwS9cTaSQ-eEtagDm-HyNpDjYB0dNO6vOJGbu38K" ++
        "vUMyj-vMO1kg4E1D0bW8jw";
    const exponent =
        "YQn2JNhKawy_S8iIq57N3y3a_vTjkD9Xk-WSOhqv_mAXMqI4erDHXWXO2oQCKHFYcjXNuc5wV-mVLifU" ++
        "I8-ya5C6D--CgBF5aPeB7mvpPVPOmMDs97C6EnfFCd8WfAlFg-pArCNu5gP_CpLk2jRxZQX9MF_4EBcX" ++
        "RgMGXFaUMCShYNB8v2Sa-otS0kradfA7wvYpCcG5pqW2tOdwODhNIGk7n66NoNTKhuWkomiH8YG1AeXx" ++
        "tMlFgxsJa6tiPq7GgOvAzDzReram8beap7WPwvAsV5HS3m6Vd02vBzWDNCU9E0vEzBSA595sjdFAj5Ry" ++
        "YUH1lr-slPC4R2orqB3TIQ";
    pub const keys =
        "{\"keys\":[{\"kid\":\"test\",\"kty\":\"RSA\",\"alg\":\"RS256\",\"use\":\"sig\"," ++
        "\"e\":\"AQAB\",\"n\":\"" ++ modulus ++ "\"}]}";

    pub fn issue(gpa: std.mem.Allocator, nonce: []const u8) ![]u8 {
        const claims = try std.json.Stringify.valueAlloc(gpa, .{
            .iss = "https://auth.openai.com",
            .aud = "issued",
            .sub = "subject",
            .exp = 4102444800,
            .nonce = nonce,
        }, .{});
        defer gpa.free(claims);
        const encoder = std.base64.url_safe_no_pad.Encoder;
        var payload: [512]u8 = undefined;
        const message = try gpa.print("eyJhbGciOiJSUzI1NiIsImtpZCI6InRlc3QifQ.{s}", .{
            encoder.encode(&payload, claims),
        });
        defer gpa.free(message);
        var block: [256]u8 = @splat(0xff);
        @memcpy(block[0..2], "\x00\x01");
        _ = try std.fmt.hexToBytes(block[204..224], "003031300d060960864801650304020105000420");
        std.crypto.hash.sha2.Sha256.hash(message, block[224..], .{});
        var bytes: [256]u8 = undefined;
        try std.base64.url_safe_no_pad.Decoder.decode(&bytes, modulus);
        const field = try std.crypto.ff.Modulus(2048).fromBytes(&bytes, .big);
        const value = try std.crypto.ff.Modulus(2048).Fe.fromBytes(field, &block, .big);
        try std.base64.url_safe_no_pad.Decoder.decode(&bytes, exponent);
        const signature = try field.powWithEncodedExponent(value, &bytes, .big);
        try signature.toBytes(&bytes, .big);
        return gpa.print("{s}.{s}", .{ message, encoder.encode(&payload, &bytes) });
    }

    pub fn saved(comptime options: struct {
        client: []const u8 = "issued",
        subject: []const u8 = "subject",
        generation: []const u8,
    }) []const u8 {
        return "{\"openai-chatgpt\":{\"client_id\":\"" ++ options.client ++
            "\",\"subject\":\"" ++ options.subject ++
            "\",\"access\":\"access-" ++ options.generation ++
            "\",\"refresh\":\"refresh-" ++ options.generation ++
            "\",\"scope\":\"chatgpt.tokens.use.direct\",\"expires_ms\":4102444800000}}";
    }
};
