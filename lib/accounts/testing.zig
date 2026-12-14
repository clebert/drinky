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
pub const openai_codex = Account.index("openai-codex").?;
pub const openai = Account.index("openai").?;
pub const xai_grok = Account.index("xai-grok").?;
pub const xai = Account.index("xai").?;
pub const openrouter = Account.index("openrouter").?;
pub const deepseek = Account.index("deepseek").?;
pub const thinkingmachines = Account.index("thinkingmachines").?;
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
        expected_state: []const u8,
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
                .expected_state = expected_state,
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
