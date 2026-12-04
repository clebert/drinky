const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const anthropic = @import("anthropic/root.zig");
const Catalog = @import("Catalog.zig");
const Client = @import("Client.zig");
const google = @import("google/root.zig");
const json_store = @import("json_store.zig");
const Key = @import("Key.zig");
const Metadata = @import("Metadata.zig");
const Model = @import("Model.zig");
const oauth = @import("oauth/root.zig");
const openai = @import("openai/root.zig");
const openrouter = @import("openrouter/root.zig");
const paging = @import("paging.zig");
const responses = @import("responses/root.zig");
const Servers = @import("Servers.zig");
const testing = @import("testing.zig");
const thinkingmachines = @import("thinkingmachines/root.zig");
const xai = @import("xai/root.zig");

const Registry = @This();

const mail_capacity: usize = 16;
const key_file_path_variable = "GOOGLE_APPLICATION_CREDENTIALS";
const key_file_location_variable = "GOOGLE_CLOUD_LOCATION";

gpa: std.mem.Allocator,
io: std.Io,
timeouts: Timeouts,
auth_path: []const u8,
servers: Servers,
transport: ?providers.Transport,
browser: ?oauth.login.Browser,
loopback: ?oauth.callback.Loopback,
opener: oauth.login.Opener,
socket: oauth.callback.Socket,
slots: [Account.table.len]Slot,
load_errors: [Account.table.len]?LoadError,
catalog: Catalog,
sink: Sink,
mailbox: core.actor.Mailbox(Mail, mail_capacity),
loop: ?std.Io.Future(void),
worker: ?Worker,

pub const LoadError = oauth.store.Error || google.Auth.InitError;

pub const FetchError = paging.Error ||
    Metadata.FetchError ||
    oauth.store.TokenError ||
    error{SignedOut};

pub const CheckError = FetchError || openrouter.key.Error;

pub const Timeouts = std.EnumArray(Account.Vendor, providers.Transport.Timeouts);

const Wait = struct {
    idle_ms: u64 = @as(providers.Transport.Timeouts, .{}).idle_ms,
    idle_note: []const u8,
};

pub const waits: std.EnumArray(Account.Vendor, Wait) = .init(.{
    .anthropic = .{
        .idle_note = "A keepalive ping is not an event and does not restart the wait.",
    },
    .openai = .{
        .idle_ms = 300_000,
        .idle_note = "The stream is silent while the model reasons privately, so the default " ++
            "matches the wait of the official client.",
    },
    .xai = .{
        .idle_ms = 300_000,
        .idle_note = "The stream can stay silent while the model reasons, so the default " ++
            "matches the OpenAI wait.",
    },
    .openrouter = .{
        .idle_ms = 300_000,
        .idle_note = "The stream can stay silent while the model reasons, so the default " ++
            "matches the OpenAI wait.",
    },
    .deepseek = .{
        .idle_ms = 300_000,
        .idle_note = "The first reasoning event can take a long time to arrive, so the " ++
            "default matches the OpenAI wait.",
    },
    .google = .{
        .idle_ms = 300_000,
        .idle_note = "The stream can stay silent while the model thinks, so the default " ++
            "matches the OpenAI wait.",
    },
    .thinkingmachines = .{
        .idle_note = "The stream sends the reasoning in small events, so the default " ++
            "is the shared wait.",
    },
    .server = .{
        .idle_ms = 600_000,
        .idle_note = "The stream can stay silent while the server processes a long prompt, " ++
            "so the default is twice the OpenAI wait.",
    },
});

pub const timeouts_default: Timeouts = timeouts: {
    var timeouts: Timeouts = undefined;
    for (std.enums.values(Account.Vendor)) |vendor| {
        timeouts.set(vendor, .{ .idle_ms = waits.get(vendor).idle_ms });
    }
    break :timeouts timeouts;
};

const Options = struct {
    directories: json_store.Directories,
    environment: *const std.process.Environ.Map,
    sink: Sink,
    timeouts: Timeouts = timeouts_default,
    servers: []const Servers.Server = &.{},
    transport: ?providers.Transport = null,
    browser: ?oauth.login.Browser = null,
    loopback: ?oauth.callback.Loopback = null,
};

pub const Sink = core.actor.Sink(Event);

pub const Target = struct {
    account: usize,
    server: ?Servers.Name = null,
};

const Command = union(enum) {
    login: usize,
    fetch: Target,
    check_key: KeyCheck,
    paste: []const u8,
    cancel,

    const KeyCheck = struct { account: usize, server: ?Servers.Name = null, key: []const u8 };

    fn dupe(self: *const Command, gpa: std.mem.Allocator) error{OutOfMemory}!Command {
        return switch (self.*) {
            .check_key => |check| .{ .check_key = .{
                .account = check.account,
                .server = check.server,
                .key = try gpa.dupe(u8, check.key),
            } },
            .paste => |line| .{ .paste = try gpa.dupe(u8, line) },
            .login, .fetch, .cancel => self.*,
        };
    }

    fn deinit(self: *const Command, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .check_key => |check| gpa.free(check.key),
            .paste => |line| gpa.free(line),
            .login, .fetch, .cancel => {},
        }
    }
};

pub const Event = union(enum) {
    refused: Refusal,
    authorization: Authorization,
    browser_launch_failed: usize,
    paste_replayed,
    paste_refused: Paste,
    login_ended: LoginEnd,
    fetch_ended: FetchEnd,
    key_checked: KeyEnd,

    pub const Refusal = struct {
        account: usize,
        server: ?Servers.Name = null,
        command: enum { login, fetch, check },
        reason: enum { busy, no_login, no_key, signed_out },
    };

    pub const Authorization = struct {
        account: usize,
        url: []const u8,
        code: ?[]const u8,
        callback_path: ?[]const u8,

        fn dupe(
            self: *const Authorization,
            gpa: std.mem.Allocator,
        ) error{OutOfMemory}!Authorization {
            const url = try gpa.dupe(u8, self.url);
            errdefer gpa.free(url);
            const code = if (self.code) |code| try gpa.dupe(u8, code) else null;
            errdefer if (code) |owned| gpa.free(owned);
            const callback_path = if (self.callback_path) |path| try gpa.dupe(u8, path) else null;
            return .{
                .account = self.account,
                .url = url,
                .code = code,
                .callback_path = callback_path,
            };
        }

        fn deinit(self: *const Authorization, gpa: std.mem.Allocator) void {
            gpa.free(self.url);
            if (self.code) |code| gpa.free(code);
            if (self.callback_path) |path| gpa.free(path);
        }
    };

    pub const Paste = union(enum) {
        not_waiting,
        not_a_redirect: usize,
        replay_failed: oauth.callback.Loopback.ReplayError,
    };

    pub const LoginEnd = struct {
        account: usize,
        outcome: oauth.store.SignInError!oauth.store.Commit,
    };

    pub const FetchEnd = struct {
        account: usize,
        server: ?Servers.Name = null,
        refresh: Refresh,
    };

    pub const KeyEnd = struct {
        account: usize,
        server: ?Servers.Name = null,
        outcome: CheckError!Checked,
    };

    pub const Checked = struct {
        commit: oauth.store.Commit,
        refresh: Refresh,
    };

    pub fn dupe(self: *const Event, gpa: std.mem.Allocator) error{OutOfMemory}!Event {
        return switch (self.*) {
            .authorization => |*authorization| .{ .authorization = try authorization.dupe(gpa) },
            .login_ended => |ended| .{ .login_ended = .{
                .account = ended.account,
                .outcome = if (ended.outcome) |login| try dupeCommit(gpa, &login) else |err| err,
            } },
            .key_checked => |ended| .{ .key_checked = .{
                .account = ended.account,
                .server = ended.server,
                .outcome = if (ended.outcome) |checked| .{
                    .commit = try dupeCommit(gpa, &checked.commit),
                    .refresh = checked.refresh,
                } else |err| err,
            } },
            .refused,
            .browser_launch_failed,
            .paste_replayed,
            .paste_refused,
            .fetch_ended,
            => self.*,
        };
    }

    pub fn deinit(self: *const Event, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .authorization => |*authorization| authorization.deinit(gpa),
            .login_ended => |ended| freeCommit(gpa, &(ended.outcome catch return)),
            .key_checked => |ended| freeCommit(gpa, &(ended.outcome catch return).commit),
            .refused,
            .browser_launch_failed,
            .paste_replayed,
            .paste_refused,
            .fetch_ended,
            => {},
        }
    }

    fn dupeCommit(
        gpa: std.mem.Allocator,
        commit: *const oauth.store.Commit,
    ) error{OutOfMemory}!oauth.store.Commit {
        return switch (commit.*) {
            .saved => |path| .{ .saved = try gpa.dupe(u8, path) },
            .memory_only => |failure| .{ .memory_only = .{
                .path = try gpa.dupe(u8, failure.path),
                .save_error = failure.save_error,
            } },
        };
    }

    fn freeCommit(gpa: std.mem.Allocator, commit: *const oauth.store.Commit) void {
        switch (commit.*) {
            .saved => |path| gpa.free(path),
            .memory_only => |failure| gpa.free(failure.path),
        }
    }
};

pub const Refresh = struct {
    count: usize = 0,
    models_error: ?FetchError = null,
    metadata_error: ?Metadata.FetchError = null,
    models_save_error: ?json_store.SaveError = null,
    metadata_save_error: ?json_store.SaveError = null,
};

const Callback = struct {
    port: u16,
    binding: oauth.callback.Binding,
};

const Slot = union(enum) {
    absent,
    key: Key,
    servers,
    login: Login,
    google: google.Auth,

    fn deinit(self: *Slot) void {
        switch (self.*) {
            .absent, .servers => {},
            .key => |*key| key.deinit(),
            .login => |*login| switch (login.*) {
                inline else => |*store| store.deinit(),
            },
            .google => |*auth| auth.deinit(),
        }
    }
};

const Login = union(Account.Login) {
    claude: oauth.Store(anthropic.oauth),
    console: oauth.Store(anthropic.console),
    chatgpt: oauth.Store(openai.oauth),
    grok: oauth.Store(xai.oauth),
    openrouter: oauth.Store(openrouter.oauth),
};

const Mail = union(enum) {
    command: Command,
    shown: Event.Authorization,
    browser_launch_failed: usize,
    login_ended: oauth.store.SignInError!oauth.store.Commit,
    fetch_ended: Refresh,
    key_checked: CheckError!Event.Checked,

    pub fn deinit(self: *const Mail, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .command => |*command| command.deinit(gpa),
            .shown => |*authorization| authorization.deinit(gpa),
            .browser_launch_failed, .login_ended, .fetch_ended, .key_checked => {},
        }
    }
};

const Worker = struct {
    kind: enum { login, fetch, check },
    target: Target,
    path_buffer: [oauth.callback.path_bytes_max]u8,
    path_length: usize,

    fn path(self: *const Worker) ?[]const u8 {
        return if (self.path_length == 0) null else self.path_buffer[0..self.path_length];
    }
};

const Prompt = struct {
    registry: *Registry,
    account: usize,

    const vtable: oauth.login.Prompt.VTable = .{
        .showAuthorization = showAuthorization,
        .showDeviceCode = showDeviceCode,
        .showBrowserLaunchFailed = showBrowserLaunchFailed,
    };

    fn prompt(self: *Prompt) oauth.login.Prompt {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn showAuthorization(
        ptr: *anyopaque,
        url: []const u8,
        callback_path: ?[]const u8,
    ) error{OutOfMemory}!void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        try self.post(&.{
            .account = self.account,
            .url = url,
            .code = null,
            .callback_path = callback_path,
        });
    }

    fn showDeviceCode(
        ptr: *anyopaque,
        url: []const u8,
        code: []const u8,
    ) error{OutOfMemory}!void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        try self.post(&.{
            .account = self.account,
            .url = url,
            .code = code,
            .callback_path = null,
        });
    }

    fn showBrowserLaunchFailed(ptr: *anyopaque) void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        self.registry.post(.{ .browser_launch_failed = self.account });
    }

    fn post(self: *Prompt, authorization: *const Event.Authorization) error{OutOfMemory}!void {
        self.registry.post(.{ .shown = try authorization.dupe(self.registry.gpa) });
    }
};

pub fn init(self: *Registry, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
    self.gpa = gpa;
    self.io = io;
    self.timeouts = options.timeouts;
    self.auth_path = try json_store.locate(gpa, &options.directories, .auth);
    errdefer gpa.free(self.auth_path);
    self.servers = .init(gpa, io, self.auth_path);
    errdefer self.servers.deinit();
    self.transport = options.transport;
    self.browser = options.browser;
    self.loopback = options.loopback;
    self.opener = .{ .io = io, .environment = options.environment };
    self.socket = .{ .io = io };
    self.sink = options.sink;
    self.loop = null;
    self.worker = null;
    self.load_errors = @splat(null);
    var loaded: usize = 0;
    errdefer for (self.slots[0..loaded]) |*slot| slot.deinit();
    for (&Account.table, &self.slots, &self.load_errors) |*row, *slot, *load_error| {
        slot.* = try self.load(row, options, load_error);
        loaded += 1;
    }
    self.catalog = try Catalog.init(gpa, io, &options.directories);
    errdefer self.catalog.deinit();
    try self.setServers(options.servers);
    self.mailbox = .init;
}

fn load(
    self: *Registry,
    row: *const Account,
    options: *const Options,
    load_error: *?LoadError,
) error{OutOfMemory}!Slot {
    const environment = options.environment;
    const link: oauth.wire.Link = .{
        .transport = self.transport,
        .timeouts = self.timeouts.get(row.vendor),
    };
    if (row.hostsServers()) return .servers;
    switch (row.credential) {
        .key => return .{ .key = try self.openKey(row, load_error) },
        .key_file => {
            const key_path = environment.get(key_file_path_variable) orelse return .absent;
            const location = environment.get(key_file_location_variable) orelse return .absent;
            const auth = google.Auth.init(self.gpa, self.io, link, &.{
                .key_path = key_path,
                .location = location,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    load_error.* = err;
                    return .absent;
                },
            };
            return .{ .google = auth };
        },
        .login => |flow| return .{ .login = try self.openLogin(flow, &.{
            .directories = options.directories,
            .account = row.id,
            .link = link,
        }, load_error) },
    }
}

fn openKey(self: *Registry, row: *const Account, load_error: *?LoadError) error{OutOfMemory}!Key {
    var key = try Key.init(self.gpa, self.io, &.{ .path = self.auth_path, .account = row.id });
    key.load() catch |err| switch (err) {
        error.OutOfMemory => {
            key.deinit();
            return error.OutOfMemory;
        },
        else => load_error.* = err,
    };
    return key;
}

fn openLogin(
    self: *Registry,
    flow: Account.Login,
    options: *const oauth.store.Options,
    load_error: *?LoadError,
) error{OutOfMemory}!Login {
    switch (flow) {
        inline else => |tag| {
            var store = try @FieldType(Login, @tagName(tag)).init(self.gpa, self.io, options);
            if (store.load()) |_| {} else |err| switch (err) {
                error.OutOfMemory => {
                    store.deinit();
                    return error.OutOfMemory;
                },
                else => load_error.* = err,
            }
            return @unionInit(Login, @tagName(tag), store);
        },
    }
}

pub fn start(self: *Registry) std.Io.ConcurrentError!void {
    self.loop = try self.io.concurrent(run, .{self});
}

pub fn deinit(self: *Registry) void {
    if (self.loop) |*loop| loop.cancel(self.io);
    self.loop = null;
    self.mailbox.close(self.io);
    self.mailbox.drain(self.io, self.gpa);
    self.catalog.deinit();
    self.servers.deinit();
    for (&self.slots) |*slot| slot.deinit();
    self.gpa.free(self.auth_path);
}

pub fn send(self: *Registry, command: *const Command) error{OutOfMemory}!void {
    const mail: Mail = .{ .command = try command.dupe(self.gpa) };
    self.mailbox.send(self.io, mail) catch mail.deinit(self.gpa);
}

pub fn setTimeouts(self: *Registry, timeouts: *const Timeouts) void {
    self.timeouts = timeouts.*;
    for (&Account.table, &self.slots) |*row, *slot| {
        const vendor_timeouts = timeouts.get(row.vendor);
        switch (slot.*) {
            .absent, .key, .servers => {},
            .google => |*auth| auth.link.timeouts = vendor_timeouts,
            .login => |*login| switch (login.*) {
                inline else => |*store| store.link.timeouts = vendor_timeouts,
            },
        }
    }
}

pub fn setServers(self: *Registry, servers: []const Servers.Server) error{OutOfMemory}!void {
    try self.servers.set(servers);
    try self.catalog.configure(servers);
}

pub fn serverEntries(self: *const Registry) []const Servers.Entry {
    return self.servers.entries.items;
}

pub fn hostsServers(self: *const Registry, index: usize) bool {
    return self.slots[index] == .servers;
}

pub fn lacksServers(self: *const Registry, index: usize) bool {
    return switch (self.slots[index]) {
        .servers => self.servers.entries.items.len == 0,
        .absent, .key, .login, .google => false,
    };
}

pub fn isAuthenticated(self: *Registry, index: usize) bool {
    return switch (self.slots[index]) {
        .absent => false,
        .key => |*key| key.signedIn(),
        .servers => self.servers.signedIn(),
        .google => true,
        .login => |*login| switch (login.*) {
            inline else => |*store| store.signedIn(),
        },
    };
}

pub fn loadError(self: *const Registry, index: usize) ?LoadError {
    return switch (self.slots[index]) {
        .servers => for (self.servers.entries.items) |*entry| {
            if (entry.load_error) |err| break err;
        } else null,
        .absent, .key, .login, .google => self.load_errors[index],
    };
}

pub fn firstAuthenticated(self: *Registry) ?usize {
    for (&Account.table, 0..) |*row, index| {
        if (row.hasLogin() and self.isAuthenticated(index)) return index;
    }
    for (&Account.table, 0..) |_, index| {
        if (self.isAuthenticated(index)) return index;
    }
    return null;
}

pub fn signedIn(self: *Registry, target: *const Target) bool {
    return switch (self.slots[target.account]) {
        .servers => {
            const key = self.keyOf(target.account, serverText(target)) orelse return false;
            return key.signedIn();
        },
        .absent, .key, .login, .google => self.isAuthenticated(target.account),
    };
}

fn serverText(target: *const Target) ?[]const u8 {
    return if (target.server) |*name| name.text() else null;
}

fn serverEntry(self: *const Registry, index: usize, name: []const u8) ?*Servers.Entry {
    return switch (self.slots[index]) {
        .servers => self.servers.find(name),
        .absent, .key, .login, .google => null,
    };
}

fn keyOf(self: *Registry, index: usize, server: ?[]const u8) ?*Key {
    return switch (self.slots[index]) {
        .key => |*key| key,
        .servers => (self.servers.find(server orelse return null) orelse return null).key(),
        .absent, .login, .google => null,
    };
}

fn credential(self: *Registry, target: *const Target) ?providers.Credential {
    if (!self.signedIn(target)) return null;
    return switch (self.slots[target.account]) {
        .absent => unreachable,
        .key => |*key| key.credential(),
        .servers => self.keyOf(target.account, serverText(target)).?.credential(),
        .login => |*login| switch (login.*) {
            inline else => |*store| store.credential(),
        },
        .google => |*auth| auth.credential(),
    };
}

pub fn open(self: *Registry, client: *Client, index: usize) error{ SignedOut, OutOfMemory }!void {
    if (self.slots[index] == .servers) return self.openServers(client, index);
    const found = self.credential(&.{ .account = index }) orelse return error.SignedOut;
    var options: Client.Options = .{
        .account = &Account.table[index],
        .access = .{ .credential = found },
        .timeouts = self.timeoutsOf(index),
        .transport = self.transport,
    };
    var maybe_account_id: ?[]const u8 = null;
    defer if (maybe_account_id) |account_id| self.gpa.free(account_id);
    switch (self.slots[index]) {
        .login => |*login| switch (login.*) {
            .chatgpt => |*store| {
                maybe_account_id = try store.copyField("account_id", self.gpa);
                options.codex_account_id = maybe_account_id orelse "";
            },
            .claude, .console, .grok, .openrouter => {},
        },
        .google => |*auth| {
            options.project = auth.project;
            options.location = auth.location;
        },
        .absent, .key, .servers => {},
    }
    try client.init(self.gpa, self.io, &options);
}

fn openServers(
    self: *Registry,
    client: *Client,
    index: usize,
) error{ SignedOut, OutOfMemory }!void {
    if (!self.isAuthenticated(index)) return error.SignedOut;
    const entries = self.servers.entries.items;
    const routes = try self.gpa.alloc(Client.Server, entries.len);
    defer self.gpa.free(routes);
    for (routes, entries) |*route, *entry| route.* = .{
        .name = entry.server.name,
        .base_url = entry.server.base_url,
        .efforts = entry.server.words(),
        .credential = entry.key().credential(),
    };
    try client.init(self.gpa, self.io, &.{
        .account = &Account.table[index],
        .access = .{ .servers = routes },
        .timeouts = self.timeoutsOf(index),
        .transport = self.transport,
    });
}

fn timeoutsOf(self: *const Registry, index: usize) providers.Transport.Timeouts {
    return self.timeouts.get(Account.table[index].vendor);
}

pub fn takesPaste(account: *const Account) bool {
    return callback(account) != null;
}

fn callback(account: *const Account) ?Callback {
    const login = switch (account.credential) {
        .login => |flow| flow,
        .key, .key_file => return null,
    };
    switch (login) {
        inline else => |tag| {
            const flow = @FieldType(Login, @tagName(tag)).flow;
            return switch (flow.sign_in) {
                .callback => |binding| .{ .port = flow.callback_port, .binding = binding },
                .device => null,
            };
        },
    }
}

pub fn logout(self: *Registry, target: *const Target) !void {
    const index = target.account;
    switch (self.slots[index]) {
        .servers => {
            const entry = self.servers.find(serverText(target).?).?;
            try entry.key().remove();
            entry.load_error = null;
            self.catalog.dropServer(entry.server.name);
        },
        .login => |*login| {
            switch (login.*) {
                inline else => |*store| try store.signOut(),
            }
            self.load_errors[index] = null;
            self.catalog.dropAccount(index);
        },
        .key => |*key| {
            try key.remove();
            self.load_errors[index] = null;
            self.catalog.dropAccount(index);
        },
        .absent, .google => return error.AccountHasNoLogout,
    }
}

pub fn invalidate(
    self: *Registry,
    index: usize,
) (oauth.store.Error || error{AccountHasNoRefreshCredential})!bool {
    const login = switch (self.slots[index]) {
        .login => |*login| login,
        .absent, .key, .servers, .google => return error.AccountHasNoRefreshCredential,
    };
    switch (login.*) {
        inline else => |*store| switch (comptime @TypeOf(store.*).flow.secret) {
            .access_token => {
                defer self.catalog.dropAccount(index);
                self.load_errors[index] = null;
                return store.invalidate();
            },
            .api_key => return error.AccountHasNoRefreshCredential,
        },
    }
}

pub fn holdsKey(self: *Registry, target: *const Target, value: []const u8) bool {
    const key = self.keyOf(target.account, serverText(target)) orelse return false;
    return key.holds(value);
}

pub fn storedKey(
    self: *Registry,
    target: *const Target,
    gpa: std.mem.Allocator,
) error{OutOfMemory}!?[]u8 {
    const key = self.keyOf(target.account, serverText(target)) orelse return null;
    return key.stored(gpa);
}

pub fn reloadKey(self: *Registry, target: *const Target) error{OutOfMemory}!bool {
    const index = target.account;
    const key = self.keyOf(index, serverText(target)) orelse return false;
    if (!try key.reload()) return false;
    switch (self.slots[index]) {
        .servers => {
            const entry = self.servers.find(serverText(target).?).?;
            entry.load_error = null;
            self.catalog.dropServer(entry.server.name);
        },
        .absent, .key, .login, .google => {
            self.load_errors[index] = null;
            self.catalog.dropAccount(index);
        },
    }
    return true;
}

pub fn reloadCredentials(self: *Registry) error{OutOfMemory}!void {
    for (&self.slots, &self.load_errors, 0..) |*slot, *load_error, index| {
        if (self.isAuthenticated(index)) continue;
        const loaded: oauth.store.Error!void = switch (slot.*) {
            .absent, .google, .servers => continue,
            .key => |*key| key.load(),
            .login => |*login| switch (login.*) {
                inline else => |*store| store.reload(),
            },
        };
        load_error.* = null;
        loaded catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => load_error.* = err,
        };
    }
    try self.servers.reload();
}

pub fn reloadModels(self: *Registry) error{OutOfMemory}!void {
    try self.catalog.reload();
}

pub fn findModel(self: *Registry, index: usize, name: []const u8) ?Model {
    const model = self.catalog.find(index, name) orelse return null;
    return if (self.servesModel(index, &model)) model else null;
}

pub fn offersModel(self: *Registry, index: usize) bool {
    switch (self.slots[index]) {
        .servers => for (self.servers.entries.items) |*entry| {
            if (entry.key().signedIn() and self.catalog.listsServer(entry.server.name)) return true;
        } else return false,
        .absent, .key, .login, .google => return !self.catalog.isEmpty(index),
    }
}

pub fn listModels(
    self: *Registry,
    index: usize,
    out: *std.ArrayList(Model),
    gpa: std.mem.Allocator,
) !void {
    const first = out.items.len;
    try self.catalog.list(index, out, gpa);
    var kept = first;
    for (out.items[first..]) |*model| {
        if (!self.servesModel(index, model)) continue;
        out.items[kept] = model.*;
        kept += 1;
    }
    out.shrinkRetainingCapacity(kept);
}

fn servesModel(self: *Registry, index: usize, model: *const Model) bool {
    return switch (self.slots[index]) {
        .servers => {
            const server = Servers.serverOf(model.name()) orelse return false;
            const entry = self.servers.find(server) orelse return false;
            return entry.key().signedIn();
        },
        .absent, .key, .login, .google => true,
    };
}

fn run(self: *Registry) void {
    self.serve() catch {};
    self.mailbox.cancel(self.io);
    self.mailbox.reap(self.io);
    self.worker = null;
    self.mailbox.drain(self.io, self.gpa);
}

fn serve(self: *Registry) core.actor.Mailbox(Mail, mail_capacity).Error!void {
    while (true) {
        switch (try self.mailbox.receive(self.io)) {
            .command => |command| self.handle(command),
            .shown => |*authorization| self.show(authorization),
            .browser_launch_failed => |account| self.emit(&.{ .browser_launch_failed = account }),
            .login_ended => |outcome| self.endLogin(outcome),
            .fetch_ended => |result| self.endFetch(result),
            .key_checked => |outcome| self.endCheck(outcome),
        }
    }
}

fn handle(self: *Registry, command: Command) void {
    switch (command) {
        .login => |index| self.startLogin(index),
        .fetch => |target| self.startFetch(&target),
        .check_key => |check| self.startCheck(check),
        .paste => |line| {
            defer self.gpa.free(line);
            self.paste(line);
        },
        .cancel => self.mailbox.cancel(self.io),
    }
}

fn startLogin(self: *Registry, index: usize) void {
    const target: Target = .{ .account = index };
    if (self.worker != null) return self.refuse(&target, .login, .busy);
    if (!Account.table[index].hasLogin()) return self.refuse(&target, .login, .no_login);
    self.startWorker(.login, &target, runLogin, .{ self, index }) catch |err|
        self.emit(&.{ .login_ended = .{ .account = index, .outcome = err } });
}

fn startFetch(self: *Registry, target: *const Target) void {
    if (self.worker != null) return self.refuse(target, .fetch, .busy);
    if (!self.signedIn(target)) return self.refuse(target, .fetch, .signed_out);
    self.startWorker(.fetch, target, runFetch, .{ self, target.* }) catch |err|
        self.emit(&.{ .fetch_ended = .{
            .account = target.account,
            .server = target.server,
            .refresh = .{ .models_error = err },
        } });
}

fn startCheck(self: *Registry, check: Command.KeyCheck) void {
    const target: Target = .{ .account = check.account, .server = check.server };
    if (self.worker != null) {
        self.gpa.free(check.key);
        return self.refuse(&target, .check, .busy);
    }
    const key = self.keyOf(check.account, serverText(&target)) orelse {
        self.gpa.free(check.key);
        return self.refuse(&target, .check, .no_key);
    };
    self.startWorker(.check, &target, runCheck, .{ self, target, key, check.key }) catch |err| {
        self.gpa.free(check.key);
        self.emit(&.{ .key_checked = .{
            .account = check.account,
            .server = check.server,
            .outcome = err,
        } });
    };
}

fn startWorker(
    self: *Registry,
    kind: @FieldType(Worker, "kind"),
    target: *const Target,
    comptime work: anytype,
    args: std.meta.ArgsTuple(@TypeOf(work)),
) std.Io.ConcurrentError!void {
    self.worker = .{
        .kind = kind,
        .target = target.*,
        .path_buffer = undefined,
        .path_length = 0,
    };
    self.mailbox.start(self.io, work, args) catch |err| {
        self.worker = null;
        return err;
    };
}

fn refuse(
    self: *Registry,
    target: *const Target,
    command: @FieldType(Event.Refusal, "command"),
    reason: @FieldType(Event.Refusal, "reason"),
) void {
    self.emit(&.{ .refused = .{
        .account = target.account,
        .server = target.server,
        .command = command,
        .reason = reason,
    } });
}

fn runLogin(self: *Registry, index: usize) Mail {
    var prompt: Prompt = .{ .registry = self, .account = index };
    const context: oauth.login.Context = .{
        .prompt = prompt.prompt(),
        .browser = self.browser orelse self.opener.browser(),
        .loopback = self.loopbackOf(),
    };
    const outcome = switch (self.slots[index]) {
        .login => |*login| switch (login.*) {
            inline else => |*store| store.signIn(&context),
        },
        .absent, .key, .servers, .google => unreachable,
    };
    if (outcome) |_| {} else |err| if (err == error.OutOfMemory) core.fatal.outOfMemory();
    return .{ .login_ended = outcome };
}

fn runFetch(self: *Registry, target: Target) Mail {
    return .{ .fetch_ended = self.refresh(&target) };
}

fn runCheck(self: *Registry, target: Target, key: *Key, candidate: []const u8) Mail {
    defer self.gpa.free(candidate);
    const checked = self.checkKey(&target, key, candidate);
    if (checked) |_| {} else |err| if (err == error.OutOfMemory) core.fatal.outOfMemory();
    return .{ .key_checked = checked };
}

fn checkKey(
    self: *Registry,
    target: *const Target,
    key: *Key,
    candidate: []const u8,
) CheckError!Event.Checked {
    const index = target.account;
    const deadline = core.timeout.Deadline.start(self.io, self.timeoutsOf(index).connect_ms);
    const row = &Account.table[index];
    const listed: ?[]Model = switch (row.model_source) {
        .public => switch (row.vendor) {
            .openrouter => public: {
                try openrouter.key.verify(self.gpa, self.io, self.transport, &deadline, candidate);
                break :public null;
            },
            .anthropic,
            .openai,
            .xai,
            .deepseek,
            .google,
            .thinkingmachines,
            .server,
            => unreachable,
        },
        .messages => try self.requestMessages(row.dialect.messages.identity, &deadline, candidate),
        .responses => try self.requestResponses(
            fixedBase(row),
            &deadline,
            candidate,
            .ignored,
        ),
        .server => try self.requestResponses(
            self.serverBase(target),
            &deadline,
            candidate,
            .listed,
        ),
        .tinker => try thinkingmachines.models.fetch(
            self.gpa,
            self.io,
            self.transport,
            &deadline,
            candidate,
        ),
        .codex, .gemini => unreachable,
    };
    defer if (listed) |models| self.gpa.free(models);
    const metadata = self.publicMetadata(index, &deadline);
    if (metadata) |fetched| {
        if (fetched) |_| {} else |err| if (err == error.Canceled) return error.Canceled;
    }
    const commit = try key.commit(candidate);
    var result: Refresh = .{};
    if (listed) |models| recordSave(&result.models_save_error, self.saveList(target, models));
    self.finishRefresh(target, metadata, &result);
    return .{ .commit = commit, .refresh = result };
}

fn serverBase(self: *const Registry, target: *const Target) []const u8 {
    return self.serverEntry(target.account, serverText(target).?).?.server.base_url;
}

fn fixedBase(row: *const Account) []const u8 {
    return switch (row.dialect.responses.base_url) {
        .fixed => |url| url,
        .configured => unreachable,
    };
}

fn saveList(
    self: *Registry,
    target: *const Target,
    models: []const Model,
) json_store.SaveError!void {
    const server = target.server orelse return self.catalog.setAccount(target.account, models);
    return self.catalog.setServer(server.text(), models);
}

fn endLogin(self: *Registry, outcome: oauth.store.SignInError!oauth.store.Commit) void {
    const target = self.reap() orelse return;
    self.emit(&.{ .login_ended = .{ .account = target.account, .outcome = outcome } });
}

fn endFetch(self: *Registry, result: Refresh) void {
    const target = self.reap() orelse return;
    self.emit(&.{ .fetch_ended = .{
        .account = target.account,
        .server = target.server,
        .refresh = result,
    } });
}

fn endCheck(self: *Registry, outcome: CheckError!Event.Checked) void {
    const target = self.reap() orelse return;
    self.emit(&.{ .key_checked = .{
        .account = target.account,
        .server = target.server,
        .outcome = outcome,
    } });
}

fn reap(self: *Registry) ?Target {
    const worker = self.worker orelse return null;
    self.mailbox.reap(self.io);
    self.worker = null;
    return worker.target;
}

fn post(self: *Registry, mail: Mail) void {
    self.mailbox.post(self.io, mail) catch |err| {
        mail.deinit(self.gpa);
        if (err == error.Canceled) self.io.recancel();
    };
}

fn show(self: *Registry, authorization: *const Event.Authorization) void {
    defer authorization.deinit(self.gpa);
    if (authorization.callback_path) |path| self.recordPath(path);
    self.emit(&.{ .authorization = authorization.* });
}

fn recordPath(self: *Registry, found: []const u8) void {
    const worker = if (self.worker) |*worker| worker else return;
    std.debug.assert(found.len <= worker.path_buffer.len);
    @memcpy(worker.path_buffer[0..found.len], found);
    worker.path_length = found.len;
}

fn paste(self: *Registry, line: []const u8) void {
    const worker = if (self.worker) |*worker|
        worker
    else
        return self.emit(&.{ .paste_refused = .not_waiting });
    if (worker.kind != .login) return self.emit(&.{ .paste_refused = .not_waiting });
    const account = worker.target.account;
    const found = callback(&Account.table[account]) orelse
        return self.emit(&.{ .paste_refused = .not_waiting });
    const accepted = switch (found.binding) {
        .state => oauth.callback.holdsStateRedirect(line),
        .path => if (worker.path()) |path|
            oauth.callback.holdsPathRedirect(&.{ .line = line, .path = path })
        else
            false,
    };
    if (!accepted) return self.emit(&.{ .paste_refused = .{ .not_a_redirect = account } });
    self.loopbackOf().replay(found.port, line) catch |err| {
        return self.emit(&.{ .paste_refused = .{ .replay_failed = err } });
    };
    self.emit(&.paste_replayed);
}

fn loopbackOf(self: *Registry) oauth.callback.Loopback {
    return self.loopback orelse self.socket.loopback();
}

fn emit(self: *Registry, event: *const Event) void {
    self.sink.emit(self.io, event);
}

fn refresh(self: *Registry, target: *const Target) Refresh {
    const index = target.account;
    const deadline = core.timeout.Deadline.start(self.io, self.timeoutsOf(index).connect_ms);
    var result: Refresh = .{};
    if (Account.table[index].model_source != .public) {
        if (self.fetchModels(target, &deadline)) |discovered| {
            defer self.gpa.free(discovered);
            recordSave(&result.models_save_error, self.saveList(target, discovered));
        } else |err| {
            if (err == error.OutOfMemory) core.fatal.outOfMemory();
            result.models_error = err;
        }
        if (isCanceled(FetchError, result.models_error)) return result;
        if (isCanceled(json_store.SaveError, result.models_save_error)) return result;
    }
    const metadata = self.publicMetadata(index, &deadline);
    self.finishRefresh(target, metadata, &result);
    return result;
}

fn publicMetadata(
    self: *Registry,
    index: usize,
    deadline: *const core.timeout.Deadline,
) ?(Metadata.FetchError!Metadata) {
    return switch (Account.table[index].model_source) {
        .server => null,
        .messages, .codex, .responses, .gemini, .tinker, .public => Metadata.fetch(
            self.gpa,
            self.io,
            self.transport,
            deadline,
        ),
    };
}

fn finishRefresh(
    self: *Registry,
    target: *const Target,
    maybe_fetched: ?(Metadata.FetchError!Metadata),
    result: *Refresh,
) void {
    const index = target.account;
    if (maybe_fetched) |fetched| {
        if (fetched) |metadata| {
            recordSave(&result.metadata_save_error, self.catalog.setMetadata(metadata));
        } else |err| {
            if (err == error.OutOfMemory) core.fatal.outOfMemory();
            if (Account.table[index].model_source == .public)
                result.models_error = err
            else
                result.metadata_error = err;
        }
    }

    var listed: std.ArrayList(Model) = .empty;
    defer listed.deinit(self.gpa);
    self.catalog.list(index, &listed, self.gpa) catch core.fatal.outOfMemory();
    const server = target.server orelse {
        result.count = listed.items.len;
        return;
    };
    for (listed.items) |*model| {
        const named = Servers.serverOf(model.name()) orelse continue;
        if (std.mem.eql(u8, named, server.text())) result.count += 1;
    }
}

fn modelsUrl(gpa: std.mem.Allocator, base_url: []const u8) error{OutOfMemory}![]u8 {
    return gpa.print("{s}/models", .{base_url});
}

fn recordSave(target: *?json_store.SaveError, outcome: json_store.SaveError!void) void {
    outcome catch |err| {
        if (err == error.OutOfMemory) core.fatal.outOfMemory();
        target.* = err;
    };
}

fn isCanceled(comptime Set: type, maybe_error: ?Set) bool {
    const err = maybe_error orelse return false;
    return err == error.Canceled;
}

fn fetchModels(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
) FetchError![]Model {
    for (0..2) |attempt| {
        if (self.requestModels(target, deadline)) |models| {
            return models;
        } else |err| {
            if (err != error.ModelListUnauthorized or attempt != 0) return err;
            const found = self.credential(target) orelse return err;
            const renewed = deadline.run(
                self.io,
                providers.Credential.renew,
                .{found},
                null,
            ) catch |failure| return switch (failure) {
                error.Rejected => error.TokenGrantRejected,
                error.Network => error.TokenServiceUnavailable,
                else => |other| other,
            };
            if (!renewed) return err;
        }
    }
    unreachable;
}

fn requestModels(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
) FetchError![]Model {
    const index = target.account;
    const row = &Account.table[index];
    const slot = &self.slots[index];
    var secrets: std.heap.ArenaAllocator = .init(self.gpa);
    defer secrets.deinit();
    const copies = secrets.allocator();
    switch (row.model_source) {
        .messages => return self.requestMessages(
            row.dialect.messages.identity,
            deadline,
            try self.fetchToken(index, deadline, copies),
        ),
        .tinker => return thinkingmachines.models.fetch(
            self.gpa,
            self.io,
            self.transport,
            deadline,
            try self.fetchToken(index, deadline, copies),
        ),
        .responses => return self.requestResponses(
            fixedBase(row),
            deadline,
            try self.fetchToken(index, deadline, copies),
            .ignored,
        ),
        .server => {
            const key = self.keyOf(index, serverText(target)).?;
            return self.requestResponses(
                self.serverBase(target),
                deadline,
                (try key.copy(copies)) orelse return error.SignedOut,
                .listed,
            );
        },
        .codex => {
            const token = try self.fetchToken(index, deadline, copies);
            const account_id = (try slot.login.chatgpt.copyField("account_id", copies)) orelse "";
            return openai.models.fetchSubscription(self.gpa, self.io, self.transport, deadline, &.{
                .token = token,
                .account_id = account_id,
            });
        },
        .gemini => return google.models.fetch(self.gpa, self.io, self.transport, deadline, &.{
            .access_token = try self.fetchToken(index, deadline, copies),
            .location = slot.google.location,
        }),
        .public => unreachable,
    }
}

fn requestMessages(
    self: *Registry,
    identity: providers.Messages.Identity,
    deadline: *const core.timeout.Deadline,
    token: []const u8,
) FetchError![]Model {
    return anthropic.models.fetch(self.gpa, self.io, self.transport, deadline, &.{
        .identity = identity,
        .token = token,
    });
}

fn requestResponses(
    self: *Registry,
    base_url: []const u8,
    deadline: *const core.timeout.Deadline,
    token: []const u8,
    windows: responses.models.Windows,
) FetchError![]Model {
    const endpoint = try modelsUrl(self.gpa, base_url);
    defer self.gpa.free(endpoint);
    return responses.models.fetch(self.gpa, self.io, self.transport, deadline, &.{
        .endpoint = endpoint,
        .token = token,
        .windows = windows,
    });
}

fn fetchToken(
    self: *Registry,
    index: usize,
    deadline: *const core.timeout.Deadline,
    copies: std.mem.Allocator,
) ![]const u8 {
    return switch (self.slots[index]) {
        .key => |*key| (try key.copy(copies)) orelse error.SignedOut,
        .login => |*login| switch (login.*) {
            inline else => |*store| switch (comptime @TypeOf(store.*).flow.secret) {
                .access_token => deadline.run(
                    self.io,
                    @TypeOf(store.*).accessToken,
                    .{ store, copies },
                    null,
                ),
                .api_key => (try store.apiKey(copies)) orelse error.SignedOut,
            },
        },
        .google => |*auth| deadline.run(self.io, google.Auth.accessToken, .{ auth, copies }, null),
        .absent, .servers => unreachable,
    };
}

test "the saved keys authenticate their accounts, and a login account comes first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    var none: testing.Rig = undefined;
    try none.init(gpa, io, &.{
        .home = home,
        .variables = &.{.{ "ANTHROPIC_API_KEY", "sk-ant" }},
    });
    defer none.deinit();
    try std.testing.expect(none.registry.firstAuthenticated() == null);

    var keys: testing.Rig = undefined;
    try keys.init(gpa, io, &.{ .home = home, .keys = &.{
        .{ "anthropic-api-key", "sk-ant" },
        .{ "openai-api-key", "sk-openai" },
    } });
    defer keys.deinit();
    try std.testing.expect(keys.registry.isAuthenticated(testing.anthropic_api_key));
    try std.testing.expect(keys.registry.isAuthenticated(testing.openai_api_key));
    try std.testing.expect(!keys.registry.isAuthenticated(testing.anthropic_plan));
    try std.testing.expect(!keys.registry.isAuthenticated(testing.xai_api_key));
    try std.testing.expect(!keys.registry.isAuthenticated(testing.google_cloud_key));
    try std.testing.expectEqual(testing.anthropic_api_key, keys.registry.firstAuthenticated().?);
    const anthropic_key: Target = .{ .account = testing.anthropic_api_key };
    try std.testing.expect(keys.registry.credential(&anthropic_key) != null);
    try std.testing.expect(keys.registry.credential(&.{ .account = testing.openai_plan }) == null);
    try expectToken("sk-ant", keys.registry.credential(&anthropic_key).?);
    try std.testing.expect(!try keys.registry.credential(&anthropic_key).?.renew());

    try testing.writeStore(io, &tmp,
        \\{ "openai-plan":
        \\    { "access": "a", "refresh": "r", "expires_ms": 4102444800000,
        \\      "account_id": "account" },
        \\  "anthropic-api-key": { "api_key": "sk-ant" } }
    );
    var signed_in: testing.Rig = undefined;
    try signed_in.init(gpa, io, &.{ .home = home });
    defer signed_in.deinit();
    try std.testing.expect(signed_in.registry.isAuthenticated(testing.openai_plan));
    try std.testing.expectEqual(testing.openai_plan, signed_in.registry.firstAuthenticated().?);
    try expectToken("a", signed_in.registry.credential(&.{ .account = testing.openai_plan }).?);
}

test "a malformed store leaves its accounts signed out, and the other accounts start" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    try testing.writeStore(io, &tmp,
        \\{ "openai-plan": { "access": "a" },
        \\  "xai-plan": { "access": "a", "refresh": "r", "expires_ms": 4102444800000 },
        \\  "xai-api-key": { "key": "xai" },
        \\  "anthropic-api-key": { "api_key": "sk-ant" } }
    );
    var entry: testing.Rig = undefined;
    try entry.init(gpa, io, &.{ .home = home });
    defer entry.deinit();
    try std.testing.expect(!entry.registry.isAuthenticated(testing.openai_plan));
    try std.testing.expectEqual(
        @as(?LoadError, error.BadCredentials),
        entry.registry.loadError(testing.openai_plan),
    );
    try std.testing.expect(entry.registry.isAuthenticated(testing.xai_plan));
    try std.testing.expect(entry.registry.loadError(testing.xai_plan) == null);
    try std.testing.expect(entry.registry.isAuthenticated(testing.anthropic_api_key));
    try std.testing.expect(!entry.registry.isAuthenticated(testing.xai_api_key));
    try std.testing.expectEqual(
        @as(?LoadError, error.BadCredentials),
        entry.registry.loadError(testing.xai_api_key),
    );
    try entry.registry.logout(&.{ .account = testing.openai_plan });
    try std.testing.expect(entry.registry.loadError(testing.openai_plan) == null);

    try testing.writeStore(io, &tmp, "not json");
    var file: testing.Rig = undefined;
    try file.init(gpa, io, &.{
        .home = home,
        .servers = &.{.{ .name = "llama", .base_url = "http://a/v1" }},
    });
    defer file.deinit();
    for (Account.table, 0..) |row, index| {
        if (row.credential == .key_file) continue;
        try std.testing.expect(!file.registry.isAuthenticated(index));
        try std.testing.expectEqual(
            @as(?LoadError, error.BadCredentials),
            file.registry.loadError(index),
        );
    }
    try std.testing.expect(file.registry.firstAuthenticated() == null);
}

test "a client opens for an authenticated account and not for a signed-out one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    var timeouts = timeouts_default;
    timeouts.set(.xai, .{ .idle_ms = 4 });
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .home = home,
        .timeouts = timeouts,
        .keys = &.{.{ "xai-api-key", "xai-key" }},
    });
    defer rig.deinit();

    var client: Client = undefined;
    try rig.registry.open(&client, testing.xai_api_key);
    defer client.deinit();
    try expectRequestLine(&rig, &client, "POST https://api.x.ai/v1/responses\n");
    try std.testing.expectEqual(@as(u64, 4), rig.registry.timeoutsOf(testing.xai_api_key).idle_ms);

    var refused: Client = undefined;
    try std.testing.expectError(
        error.SignedOut,
        rig.registry.open(
            &refused,
            testing.openai_api_key,
        ),
    );
}

test "new timeouts limit the token requests of a sign-in store and of the key file account" {
    const gpa = std.testing.allocator;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    const io = clock.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp, "{ \"openai-plan\": { \"access\": \"a\"," ++
        " \"refresh\": \"r\", \"expires_ms\": 0, \"account_id\": \"account-1\" } }");
    var key_buffer: [160]u8 = undefined;
    const key_path = try std.mem.print(&key_buffer, "{s}/key.json", .{home});
    const file = try std.json.Stringify.valueAlloc(gpa, .{
        .type = "service_account",
        .project_id = "my-project",
        .private_key = testing.private_key_pem,
        .client_email = "robot@example.iam.gserviceaccount.com",
    }, .{});
    defer gpa.free(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "key.json", .data = file });
    var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .home = home,
        .variables = &.{
            .{ "GOOGLE_APPLICATION_CREDENTIALS", key_path },
            .{ "GOOGLE_CLOUD_LOCATION", "global" },
        },
        .replies = &.{ .{ .stall = &stall }, .{ .stall = &stall } },
    });
    defer rig.deinit();

    var timeouts = timeouts_default;
    timeouts.set(.openai, .{ .connect_ms = 11 });
    timeouts.set(.google, .{ .connect_ms = 22 });
    rig.registry.setTimeouts(&timeouts);
    for ([_]usize{ testing.openai_plan, testing.google_cloud_key }) |account| {
        const held = rig.registry.credential(&.{ .account = account }).?;
        try std.testing.expectError(error.Network, held.token(gpa));
    }
    try std.testing.expectEqualSlices(u64, &.{ 11, 22 }, clock.slept());
}

test "the key file account loads from the key file and records a failed load" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    var key_buffer: [160]u8 = undefined;
    const key_path = try std.mem.print(&key_buffer, "{s}/key.json", .{home});

    var half: testing.Rig = undefined;
    try half.init(gpa, io, &.{
        .home = home,
        .variables = &.{.{ "GOOGLE_CLOUD_LOCATION", "global" }},
    });
    defer half.deinit();
    try std.testing.expect(!half.registry.isAuthenticated(testing.google_cloud_key));
    try std.testing.expect(half.registry.loadError(testing.google_cloud_key) == null);

    var missing: testing.Rig = undefined;
    try missing.init(gpa, io, &.{ .home = home, .variables = &.{
        .{ "GOOGLE_APPLICATION_CREDENTIALS", key_path },
        .{ "GOOGLE_CLOUD_LOCATION", "global" },
    } });
    defer missing.deinit();
    try std.testing.expect(!missing.registry.isAuthenticated(testing.google_cloud_key));
    try std.testing.expectEqual(
        @as(?LoadError, error.FileNotFound),
        missing.registry.loadError(testing.google_cloud_key),
    );
    try std.testing.expect(missing.registry.loadError(testing.openai_api_key) == null);
    try std.testing.expect(missing.registry.firstAuthenticated() == null);

    const file = try std.json.Stringify.valueAlloc(gpa, .{
        .type = "service_account",
        .project_id = "my-project",
        .private_key = testing.private_key_pem,
        .client_email = "robot@example.iam.gserviceaccount.com",
    }, .{});
    defer gpa.free(file);
    try tmp.dir.writeFile(io, .{ .sub_path = "key.json", .data = file });
    var ready: testing.Rig = undefined;
    try ready.init(gpa, io, &.{
        .home = home,
        .variables = &.{
            .{ "GOOGLE_APPLICATION_CREDENTIALS", key_path },
            .{ "GOOGLE_CLOUD_LOCATION", "eu" },
        },
        .replies = &.{.{ .body = "{\"access_token\":\"ya29.a\",\"expires_in\":3599}" }},
    });
    defer ready.deinit();
    try std.testing.expect(ready.registry.isAuthenticated(testing.google_cloud_key));
    try std.testing.expectEqual(testing.google_cloud_key, ready.registry.firstAuthenticated().?);
    var client: Client = undefined;
    try ready.registry.open(&client, testing.google_cloud_key);
    defer client.deinit();
    try expectRequestLine(
        &ready,
        &client,
        "POST https://aiplatform.eu.rep.googleapis.com/v1/projects/my-project/locations/eu/",
    );

    var bad_location: testing.Rig = undefined;
    try bad_location.init(gpa, io, &.{
        .home = home,
        .keys = &.{.{ "anthropic-api-key", "sk-ant" }},
        .variables = &.{
            .{ "GOOGLE_APPLICATION_CREDENTIALS", key_path },
            .{ "GOOGLE_CLOUD_LOCATION", "europe-west4" },
        },
    });
    defer bad_location.deinit();
    try std.testing.expectEqual(
        @as(?LoadError, error.BadLocation),
        bad_location.registry.loadError(testing.google_cloud_key),
    );
    try std.testing.expectEqual(
        testing.anthropic_api_key,
        bad_location.registry.firstAuthenticated().?,
    );
}

test "an account has a callback listener exactly when it has a callback login" {
    for (&Account.table) |*account| {
        const callback_login = account.hasLogin() and account.credential.login != .grok;
        try std.testing.expectEqual(callback_login, callback(account) != null);
    }
    try std.testing.expectEqual(
        @as(u16, 53692),
        callback(&Account.table[testing.anthropic_plan]).?.port,
    );
    try std.testing.expectEqual(
        @as(u16, 53693),
        callback(&Account.table[testing.anthropic_api]).?.port,
    );
    try std.testing.expectEqual(
        @as(u16, 1455),
        callback(&Account.table[testing.openai_plan]).?.port,
    );
    try std.testing.expectEqual(
        @as(u16, 53694),
        callback(&Account.table[testing.openrouter_api]).?.port,
    );
    for ([_]usize{ testing.anthropic_plan, testing.anthropic_api, testing.openai_plan }) |index| {
        try std.testing.expectEqual(
            oauth.callback.Binding.state,
            callback(&Account.table[index]).?.binding,
        );
    }
    try std.testing.expectEqual(
        oauth.callback.Binding.path,
        callback(&Account.table[testing.openrouter_api]).?.binding,
    );
}

test "logout refuses the key file, and invalidation refuses each account without a refresh token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home, .keys = &.{.{ "anthropic-api-key", "sk-ant" }} });
    defer rig.deinit();
    try std.testing.expectError(
        error.AccountHasNoLogout,
        rig.registry.logout(&.{ .account = testing.google_cloud_key }),
    );
    for ([_]usize{
        testing.anthropic_api,
        testing.anthropic_api_key,
        testing.openai_api_key,
        testing.xai_api_key,
        testing.openrouter_api,
        testing.openrouter_api_key,
        testing.deepseek_api_key,
        testing.google_cloud_key,
    }) |index| {
        try std.testing.expectError(
            error.AccountHasNoRefreshCredential,
            rig.registry.invalidate(index),
        );
    }
}

test "invalidation forgets a rejected credential when store removal fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp,
        \\{ "anthropic-plan":
        \\    { "access": "a", "refresh": "r", "expires_ms": 4102444800000 } }
    );

    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home });
    defer rig.deinit();
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_plan));
    try rig.seed(testing.anthropic_plan, &.{"claude-opus-5"});
    try std.testing.expect(rig.registry.offersModel(testing.anthropic_plan));

    try tmp.dir.writeFile(io, .{ .sub_path = ".drinky/auth.json", .data = "not json" });
    try std.testing.expectError(
        error.BadCredentials,
        rig.registry.invalidate(testing.anthropic_plan),
    );
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic_plan));
    const plan: Target = .{ .account = testing.anthropic_plan };
    try std.testing.expect(rig.registry.credential(&plan) == null);
    try std.testing.expect(!rig.registry.offersModel(testing.anthropic_plan));
}

test "Anthropic and Thinking Machines keep the shared window, and every other stream waits longer" {
    const shared: providers.Transport.Timeouts = .{};
    try std.testing.expectEqual(shared, timeouts_default.get(.anthropic));
    try std.testing.expectEqual(shared, timeouts_default.get(.thinkingmachines));
    for ([_]Account.Vendor{ .openai, .xai, .openrouter, .deepseek, .google }) |vendor| {
        try std.testing.expectEqual(shared.connect_ms, timeouts_default.get(vendor).connect_ms);
        try std.testing.expectEqual(@as(u64, 300_000), timeouts_default.get(vendor).idle_ms);
    }
    try std.testing.expectEqual(shared.connect_ms, timeouts_default.get(.server).connect_ms);
    try std.testing.expectEqual(@as(u64, 600_000), timeouts_default.get(.server).idle_ms);
}

test "the model list of a Responses account is the models sibling of its base" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { id: []const u8, url: []const u8 }{
        .{ .id = "openai-api-key", .url = "https://api.openai.com/v1/models" },
        .{ .id = "xai-plan", .url = "https://api.x.ai/v1/models" },
        .{ .id = "xai-api-key", .url = "https://api.x.ai/v1/models" },
        .{ .id = "deepseek-api-key", .url = "https://api.deepseek.com/v1/models" },
    };
    for (cases) |case| {
        const row = &Account.table[Account.index(case.id).?];
        const url = try modelsUrl(gpa, row.dialect.responses.base_url.fixed);
        defer gpa.free(url);
        try std.testing.expectEqualStrings(case.url, url);
    }
}

test "invalidation reloads a replacement without its model list and drops the account on a match" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp,
        \\{ "xai-plan":
        \\    { "access": "old_access", "refresh": "old_refresh", "expires_ms": 4102444800000 } }
    );

    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home });
    defer rig.deinit();
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_plan));
    try rig.seed(testing.xai_plan, &.{"grok-4.6"});
    try std.testing.expect(rig.registry.offersModel(testing.xai_plan));

    try tmp.dir.writeFile(io, .{
        .sub_path = ".drinky/auth.json",
        .data =
        \\{ "xai-plan":
        \\    { "access": "new_access", "refresh": "new_refresh", "expires_ms": 4102444800000 } }
        ,
    });
    try std.testing.expect(try rig.registry.invalidate(testing.xai_plan));
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_plan));
    try expectToken("new_access", rig.registry.credential(&.{ .account = testing.xai_plan }).?);
    try std.testing.expect(!rig.registry.offersModel(testing.xai_plan));

    try std.testing.expect(!try rig.registry.invalidate(testing.xai_plan));
    try std.testing.expect(!rig.registry.isAuthenticated(testing.xai_plan));
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    var file = (try json_store.open(gpa, io, store_path)).?;
    defer file.deinit();
    try std.testing.expect(file.entry("xai-plan") == null);
}

test "a logout removes the store entry and the model list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp,
        \\{ "openrouter-api": { "api_key": "sk-or-v1-x" },
        \\  "deepseek-api-key": { "api_key": "sk-deepseek" },
        \\  "anthropic-api": { "api_key": "sk-ant-api03-x" } }
    );

    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home });
    defer rig.deinit();
    try std.testing.expect(rig.registry.isAuthenticated(testing.openrouter_api));
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_api));
    const router: Target = .{ .account = testing.openrouter_api };
    try expectToken("sk-or-v1-x", rig.registry.credential(&router).?);
    try rig.seed(testing.deepseek_api_key, &.{"deepseek-v4-pro"});

    try rig.registry.logout(&.{ .account = testing.openrouter_api });
    try rig.registry.logout(&.{ .account = testing.deepseek_api_key });
    try std.testing.expect(!rig.registry.isAuthenticated(testing.openrouter_api));
    try std.testing.expect(rig.registry.credential(&router) == null);
    try std.testing.expect(!rig.registry.isAuthenticated(testing.deepseek_api_key));
    try std.testing.expect(!rig.registry.offersModel(testing.deepseek_api_key));
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_api));
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    var file = (try json_store.open(gpa, io, store_path)).?;
    defer file.deinit();
    try std.testing.expect(file.entry("openrouter-api") == null);
    try std.testing.expect(file.entry("deepseek-api-key") == null);
    try std.testing.expect(file.entry("anthropic-api") != null);
}

test "a server key check lists its server alone, saves the server key, and keeps the window" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .servers = &.{
            .{ .name = "llama", .base_url = "http://studio.tailnet.ts.net:8080/v1" },
            .{ .name = "mlx", .base_url = "http://studio.tailnet.ts.net:8000/v1" },
        },
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"qwen4\",\"meta\":{\"n_ctx\":1048576}}]}" },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.server_key;
    try std.testing.expect(!rig.registry.isAuthenticated(account));

    try rig.registry.send(&.{ .check_key = .{
        .account = account,
        .server = Servers.Name.init("llama").?,
        .key = "none",
    } });
    try rig.recorder.expect("key_checked:server-key/llama:saved:1");
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[0],
        "GET http://studio.tailnet.ts.net:8080/v1/models\nauthorization: Bearer none\n",
    ));
    const model = rig.registry.findModel(account, "llama/qwen4").?;
    try std.testing.expectEqual(@as(?u64, 1_048_576), model.context_window);
    try std.testing.expect(rig.registry.isAuthenticated(account));
    const llama: Target = .{ .account = account, .server = Servers.Name.init("llama").? };
    const mlx: Target = .{ .account = account, .server = Servers.Name.init("mlx").? };
    try std.testing.expect(rig.registry.holdsKey(&llama, "none"));
    try std.testing.expect(!rig.registry.holdsKey(&mlx, "none"));
    try std.testing.expect(!rig.registry.signedIn(&mlx));

    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &rig.tmp.?, ".drinky/auth.json");
    var file = (try json_store.open(gpa, io, store_path)).?;
    defer file.deinit();
    const saved = file.entry("server-key/llama").?;
    try std.testing.expectEqualStrings("none", saved.get("api_key").?.string);

    try rig.registry.logout(&llama);
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(rig.registry.findModel(account, "llama/qwen4") == null);
}

test "a server without a key offers none of its saved models" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "server-key/mlx", "sk-mlx" }},
        .servers = &.{
            .{ .name = "llama", .base_url = "http://a/v1" },
            .{ .name = "mlx", .base_url = "http://b/v1" },
        },
    });
    defer rig.deinit();
    const account = testing.server_key;
    try rig.registry.catalog.setServer("llama", &.{try Model.init("qwen4")});
    try std.testing.expect(rig.registry.findModel(account, "llama/qwen4") == null);
    try std.testing.expect(!rig.registry.offersModel(account));

    try rig.registry.catalog.setServer("mlx", &.{try Model.init("gemma")});
    try std.testing.expect(rig.registry.findModel(account, "mlx/gemma") != null);
    try std.testing.expect(rig.registry.offersModel(account));
    var listed: std.ArrayList(Model) = .empty;
    defer listed.deinit(gpa);
    try rig.registry.listModels(account, &listed, gpa);
    try std.testing.expectEqual(@as(usize, 1), listed.items.len);
    try std.testing.expectEqualStrings("mlx/gemma", listed.items[0].name());
}

test "a client keeps the key of a server that a config change removed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "server-key/llama", "none" }},
        .servers = &.{.{ .name = "llama", .base_url = "http://a/v1" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.server_key);
    defer client.deinit();

    try rig.registry.setServers(&.{});
    var request = providers.testing.empty_request;
    request.model = "llama/qwen4";
    const trace = try providers.testing.trace(gpa, client.provider(), &request);
    defer gpa.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        rig.transport.requests.items[0],
        "authorization: Bearer none\n",
    ) != null);
}

test "the server account lacks servers until the config names one, and then opens a client" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .keys = &.{.{ "server-key/llama", "none" }} });
    defer rig.deinit();
    const account = testing.server_key;
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(rig.registry.lacksServers(account));
    try std.testing.expect(!rig.registry.lacksServers(testing.openai_api_key));
    var client: Client = undefined;
    try std.testing.expectError(error.SignedOut, rig.registry.open(&client, account));

    try rig.registry.setServers(&.{.{ .name = "llama", .base_url = "http://127.0.0.1:11434/v1" }});
    try std.testing.expect(rig.registry.isAuthenticated(account));
    try std.testing.expect(!rig.registry.lacksServers(account));
    try rig.registry.open(&client, account);
    defer client.deinit();
    try std.testing.expectEqual(@as(usize, 1), client.routes.len);
    try std.testing.expectEqualStrings("llama", client.routes[0].server.?);
}

test "a key check saves a listed key, and a rejected key stays out of the store" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .replies = &.{
        .{ .status = .unauthorized },
        .{ .body = "{\"data\":[{\"id\":\"deepseek-v4-pro\"}]}" },
        .{ .body = "{\"data\":[{\"id\":\"deepseek/deepseek-v4-pro\",\"context_length\":1}]}" },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.deepseek_api_key;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-wrong" } });
    try rig.recorder.expect("key_checked:deepseek-api-key:failed:ModelListUnauthorized");
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &rig.tmp.?, ".drinky/auth.json");
    try std.testing.expect(try json_store.open(gpa, io, store_path) == null);

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-right" } });
    try rig.recorder.expect("key_checked:deepseek-api-key:saved:1");
    try std.testing.expect(rig.registry.holdsKey(&.{ .account = account }, "sk-right"));
    try expectToken("sk-right", rig.registry.credential(&.{ .account = account }).?);
    try std.testing.expect(rig.registry.findModel(account, "deepseek-v4-pro") != null);
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[0],
        "GET https://api.deepseek.com/v1/models\nauthorization: Bearer sk-wrong\n",
    ));
    var file = (try json_store.open(gpa, io, store_path)).?;
    defer file.deinit();
    const entry = file.entry("deepseek-api-key").?;
    try std.testing.expectEqualStrings("sk-right", entry.get("api_key").?.string);
}

test "a cancel during the metadata request of a key check leaves the key unsaved" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"data\":[{\"id\":\"deepseek-v4-pro\"}]}" },
        .{ .stall = &stall },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.deepseek_api_key;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-right" } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("key_checked:deepseek-api-key:failed:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(!rig.registry.offersModel(account));
}

test "an OpenRouter key check asks for the key and then takes the public list" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"data\":{\"label\":\"sk-or-v1-x\"}}" },
        .{ .body = "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\"," ++
            "\"context_length\":1050000,\"supported_parameters\":[\"tools\"]}]}" },
    } });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{
        .check_key = .{ .account = testing.openrouter_api_key, .key = "sk-or-v1-x" },
    });
    try rig.recorder.expect("key_checked:openrouter-api-key:saved:1");
    const requests = rig.transport.requests.items;
    try std.testing.expect(std.mem.startsWith(
        u8,
        requests[0],
        "GET https://openrouter.ai/api/v1/key\nauthorization: Bearer sk-or-v1-x\n",
    ));
    try std.testing.expect(std.mem.startsWith(
        u8,
        requests[1],
        "GET https://openrouter.ai/api/v1/models\n",
    ));
}

test "a Thinking Machines key check lists the capabilities with the price of each model" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"supported_models\":[{\"model_name\":\"thinkingmachines/Inkling\"," ++
            "\"max_context_length\":65536,\"sampleable\":true}]}" },
        .{ .body = "[{\"tinker_id\":\"thinkingmachines/Inkling\",\"prefill\":\"$1.87\"," ++
            "\"cached_prefill\":\"$0.374\",\"sample\":\"$4.68\"}]" },
        .{ .body = "[]" },
        .{ .body = "{\"data\":[]}" },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.thinkingmachines_api_key;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "tml-right" } });
    try rig.recorder.expect("key_checked:thinkingmachines-api-key:saved:1");
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[0],
        "GET https://tinker.thinkingmachines.dev/services/tinker-prod/api/v1/" ++
            "get_server_capabilities\naccept: application/json\nx-api-key: tml-right\n",
    ));
    const model = rig.registry.findModel(account, "thinkingmachines/Inkling").?;
    try std.testing.expectEqual(@as(f64, 1.87), model.price.?.input);
    try std.testing.expectEqual(@as(?u64, 65536), model.context_window);
}

test "a key reload adopts the key of another instance, and a stored key prefers the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .keys = &.{.{ "deepseek-api-key", "sk-old" }} });
    defer rig.deinit();
    const account = testing.deepseek_api_key;
    try rig.seed(account, &.{"deepseek-v4-pro"});
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);

    try std.testing.expect(!try rig.registry.reloadKey(&.{ .account = account }));
    try testing.saveKeys(gpa, io, home, &.{.{ "deepseek-api-key", "sk-new" }});
    const stored = (try rig.registry.storedKey(&.{ .account = account }, gpa)).?;
    defer gpa.free(stored);
    try std.testing.expectEqualStrings("sk-new", stored);
    try std.testing.expect(rig.registry.holdsKey(&.{ .account = account }, "sk-old"));

    try std.testing.expect(try rig.registry.reloadKey(&.{ .account = account }));
    try std.testing.expect(rig.registry.holdsKey(&.{ .account = account }, "sk-new"));
    try std.testing.expect(!rig.registry.offersModel(account));

    try testing.writeStore(io, &rig.tmp.?, "{}");
    try std.testing.expect(!try rig.registry.reloadKey(&.{ .account = account }));
    const kept = (try rig.registry.storedKey(&.{ .account = account }, gpa)).?;
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("sk-new", kept);
    const plan: Target = .{ .account = testing.anthropic_plan };
    try std.testing.expect(try rig.registry.storedKey(&plan, gpa) == null);
}

test "a reload takes new sign-ins and model lists, keeps a held key, and resets a load error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home, .keys = &.{.{ "openai-api-key", "sk-mine" }} });
    defer rig.deinit();

    var other: testing.Rig = undefined;
    try other.init(gpa, io, &.{ .home = home, .keys = &.{
        .{ "openai-api-key", "sk-other" },
        .{ "deepseek-api-key", "sk-deepseek" },
    } });
    defer other.deinit();
    try other.seed(testing.deepseek_api_key, &.{"deepseek-v4-pro"});
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    try json_store.save(gpa, io, &.{ .path = store_path, .key = "xai-plan" }, .{
        .access = "a",
        .refresh = "r",
        .expires_ms = 4102444800000,
    }, .{});
    try json_store.save(gpa, io, &.{ .path = store_path, .key = "anthropic-api-key" }, .{
        .key = "malformed",
    }, .{});

    try rig.registry.reloadCredentials();
    try std.testing.expect(rig.registry.isAuthenticated(testing.deepseek_api_key));
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_plan));
    const mine: Target = .{ .account = testing.openai_api_key };
    try std.testing.expect(rig.registry.holdsKey(&mine, "sk-mine"));
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic_api_key));
    try std.testing.expectEqual(
        @as(?LoadError, error.BadCredentials),
        rig.registry.loadError(testing.anthropic_api_key),
    );
    try testing.saveKeys(gpa, io, home, &.{.{ "anthropic-api-key", "sk-ant" }});
    try rig.registry.reloadCredentials();
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_api_key));
    try std.testing.expect(rig.registry.loadError(testing.anthropic_api_key) == null);

    try std.testing.expect(!rig.registry.offersModel(testing.deepseek_api_key));
    try rig.registry.reloadModels();
    const listed = rig.registry.findModel(testing.deepseek_api_key, "deepseek-v4-pro");
    try std.testing.expect(listed != null);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a failed cache write reports a failed save, not a failed fetch" {
    const gpa = std.testing.allocator;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    const io = clock.io();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"gpt-5.6-sol\"}]}" },
            .{ .body = "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\",\"context_length\":1050000}]}" },
        },
        .timeouts = .initFill(.{ .connect_ms = 0, .idle_ms = 0 }),
    });
    defer rig.deinit();
    try rig.tmp.?.dir.createDirPath(io, ".drinky");
    const lock_path = ".drinky/models.json.lock";
    var held = try rig.tmp.?.dir.createFile(io, lock_path, .{ .lock = .exclusive });
    defer held.close(io);
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try rig.recorder.expect("fetch_ended:openai-api-key:1:save:StoreBusy");
    try std.testing.expect(rig.registry.offersModel(testing.openai_api_key));
}

test "an expired window ends both parts of a fetch without a request" {
    const gpa = std.testing.allocator;
    var clock: core.testing.StepClock = undefined;
    clock.init(gpa, std.time.ms_per_hour);
    defer clock.deinit();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, clock.io(), &.{ .keys = &.{
        .{ "anthropic-api-key", "sk-ant" },
        .{ "openai-api-key", "sk-openai" },
    } });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_api_key } });
    try rig.recorder.expect("fetch_ended:anthropic-api-key:0:Timeout:metadata:Timeout");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try rig.recorder.expect("fetch_ended:openai-api-key:0:Timeout:metadata:Timeout");
    try std.testing.expect(!rig.registry.offersModel(testing.anthropic_api_key));
    try std.testing.expect(!rig.registry.offersModel(testing.openai_api_key));
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a canceled list ends the fetch before the metadata request" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "anthropic-api-key", "sk-ant" }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_api_key } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("fetch_ended:anthropic-api-key:0:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
}

test "a refused list still asks for the public metadata" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "anthropic-api-key", "sk-ant" }},
        .replies = &.{
            .{ .fail = error.ConnectionRefused },
            .{ .status = .internal_server_error },
        },
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_api_key } });
    try rig.recorder.expect(
        "fetch_ended:anthropic-api-key:0:ConnectionRefused:metadata:MetadataRequestFailed",
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[1],
        "GET https://openrouter.ai/api/v1/models\n",
    ));
}

test "an OpenRouter fetch runs no list request and reports a failed body as the list" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "openrouter-api-key", "sk-or" }},
        .replies = &.{
            .{ .status = .internal_server_error },
            .{ .body = "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\"," ++
                "\"context_length\":1050000,\"supported_parameters\":[\"tools\"]}]}" },
        },
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openrouter_api_key } });
    try rig.recorder.expect("fetch_ended:openrouter-api-key:0:MetadataRequestFailed");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openrouter_api_key } });
    try rig.recorder.expect("fetch_ended:openrouter-api-key:1");
    try std.testing.expect(
        rig.registry.findModel(
            testing.openrouter_api_key,
            "openai/gpt-5.6-sol",
        ) != null,
    );
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "a command without its account or its sign-in is refused" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "xai-api-key", "xai-key" }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_api_key } });
    try rig.recorder.expect("refused:anthropic-api-key:fetch:signed_out");
    try rig.registry.send(&.{ .login = testing.xai_api_key });
    try rig.recorder.expect("refused:xai-api-key:login:no_login");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai_plan, .key = "xai" } });
    try rig.recorder.expect("refused:xai-plan:check:no_key");
    try rig.registry.send(&.{ .paste = "code=a&state=b" });
    try rig.recorder.expect("paste_refused:not_waiting");
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a fetch runs as a child task that a cancel ends, and a command meanwhile is refused" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.{ .login = testing.anthropic_plan });
    try rig.recorder.expect("refused:anthropic-plan:login:busy");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try rig.recorder.expect("refused:openai-api-key:fetch:busy");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai_api_key, .key = "xai" } });
    try rig.recorder.expect("refused:xai-api-key:check:busy");
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("fetch_ended:openai-api-key:0:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expect(!rig.registry.offersModel(testing.openai_api_key));
}

test "a worker task that cannot start ends its fetch or its sign-in with the failure" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, threaded.io(), &.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try rig.recorder.expect("fetch_ended:openai-api-key:0:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .login = testing.anthropic_plan });
    try rig.recorder.expect("login_ended:anthropic-plan:failed:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai_api_key, .key = "xai" } });
    try rig.recorder.expect("key_checked:xai-api-key:failed:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_api_key } });
    try rig.recorder.expect("fetch_ended:openai-api-key:0:ConcurrencyUnavailable");
}

const token_body = "{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expires_in\":3600}";

fn pastePlanRedirect(rig: *testing.Rig) !void {
    const shown = try rig.recorder.next();
    defer rig.gpa.free(shown);
    try std.testing.expect(std.mem.startsWith(u8, shown, "authorization:anthropic-plan:https://"));
    try rig.recorder.expect("browser_launch_failed:anthropic-plan");
    const state_at = std.mem.find(u8, shown, "state=").? + "state=".len;
    const rest = shown[state_at..];
    const state = rest[0 .. std.mem.findScalar(u8, rest, '&') orelse rest.len];
    var line_buffer: [256]u8 = undefined;
    const line = try std.mem.print(
        &line_buffer,
        "http://localhost:53692/callback?code=abc&state={s}",
        .{state},
    );
    try rig.registry.send(&.{ .paste = line });
}

test "a callback sign-in completes through a pasted redirect and saves the tokens" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .replies = &.{.{ .body = token_body }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .login = testing.anthropic_plan });
    try pastePlanRedirect(&rig);
    try rig.recorder.expect("paste_replayed");
    try rig.recorder.expect("login_ended:anthropic-plan:saved");
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_plan));
    try std.testing.expect(
        std.mem.find(u8, rig.transport.requests.items[0], "\"code\":\"abc\"") != null,
    );
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
}

test "a sign-in whose store save fails keeps its tokens in memory" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .replies = &.{.{ .body = token_body }},
    });
    defer rig.deinit();
    var blocked = try rig.tmp.?.dir.createDirPathOpen(std.testing.io, ".drinky/auth.json", .{});
    blocked.close(std.testing.io);
    try rig.registry.start();

    try rig.registry.send(&.{ .login = testing.anthropic_plan });
    try pastePlanRedirect(&rig);
    try rig.recorder.expect("paste_replayed");
    try rig.recorder.expect("login_ended:anthropic-plan:memory_only");
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_plan));
}

test "a paste that the listener refuses keeps the sign-in waiting until a cancel" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{});
    defer rig.deinit();
    rig.loopback.refuses = true;
    try rig.registry.start();

    try rig.registry.send(&.{ .login = testing.anthropic_plan });
    try pastePlanRedirect(&rig);
    try rig.recorder.expect("paste_refused:replay_failed:ConnectionRefused");
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("login_ended:anthropic-plan:failed:Canceled");
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic_plan));
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a device sign-in polls until the grant and saves the tokens" {
    const gpa = std.testing.allocator;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, clock.io(), &.{
        .replies = &.{
            .{ .body = "{\"device_code\":\"dev-1\",\"user_code\":\"ABCD-EFGH\"," ++
                "\"verification_uri\":\"https://auth.x.ai/activate\"," ++
                "\"verification_uri_complete\":" ++
                "\"https://auth.x.ai/activate?user_code=ABCD-EFGH\"," ++
                "\"expires_in\":600,\"interval\":5}" },
            .{ .status = .bad_request, .body = "{\"error\":\"authorization_pending\"}" },
            .{ .body = token_body },
        },
        .timeouts = .initFill(.{ .connect_ms = 0, .idle_ms = 0 }),
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .login = testing.xai_plan });
    try rig.recorder.expect(
        "authorization:xai-plan:https://auth.x.ai/activate?user_code=ABCD-EFGH",
    );
    try rig.recorder.expect("browser_launch_failed:xai-plan");
    try rig.recorder.expect("login_ended:xai-plan:saved");
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_plan));
    try std.testing.expectEqualSlices(u64, &.{ 5_000, 5_000 }, clock.slept());
    try std.testing.expectEqual(@as(usize, 3), rig.transport.requests.items.len);
}

test "a copy of each event owns its bytes, and a failed copy leaks nothing" {
    const events = [_]Event{
        .{ .authorization = .{
            .account = 0,
            .url = "https://example.invalid/authorize",
            .code = "ABCD-1234",
            .callback_path = "/callback",
        } },
        .{ .authorization = .{ .account = 0, .url = "u", .code = null, .callback_path = null } },
        .{ .login_ended = .{ .account = 0, .outcome = error.Canceled } },
        .{ .refused = .{ .account = 0, .command = .login, .reason = .busy } },
        .{ .key_checked = .{ .account = 0, .outcome = .{
            .commit = .{ .memory_only = .{ .path = "/auth.json", .save_error = error.StoreBusy } },
            .refresh = .{ .count = 1 },
        } } },
        .{ .key_checked = .{ .account = 0, .outcome = error.ModelListUnauthorized } },
    };
    try core.testing.checkCopyAllocationFailures(Event, &events);
}

test "a copy of a login end keeps its outcome, and a failed copy leaks nothing" {
    const path = "/home/.drinky/auth.json";
    const saved: Event = .{ .login_ended = .{ .account = 3, .outcome = .{ .saved = path } } };
    const memory_only: Event = .{ .login_ended = .{ .account = 3, .outcome = .{ .memory_only = .{
        .path = path,
        .save_error = error.AccessDenied,
    } } } };
    const saved_copy = try saved.dupe(std.testing.allocator);
    defer saved_copy.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), saved_copy.login_ended.account);
    try std.testing.expectEqualStrings(path, (try saved_copy.login_ended.outcome).saved);
    const memory_only_copy = try memory_only.dupe(std.testing.allocator);
    defer memory_only_copy.deinit(std.testing.allocator);
    const failure = (try memory_only_copy.login_ended.outcome).memory_only;
    try std.testing.expectEqualStrings(path, failure.path);
    try std.testing.expectEqual(error.AccessDenied, failure.save_error);
    try core.testing.checkCopyAllocationFailures(Event, &.{ saved, memory_only });
}

fn expectRequestLine(rig: *testing.Rig, client: *Client, line: []const u8) !void {
    const reply = try providers.testing.trace(
        rig.gpa,
        client.provider(),
        &providers.testing.empty_request,
    );
    rig.gpa.free(reply);
    const requests = rig.transport.requests.items;
    try std.testing.expect(std.mem.startsWith(u8, requests[requests.len - 1], line));
}

fn expectToken(expected: []const u8, held: providers.Credential) !void {
    const token = (try held.token(std.testing.allocator)).?;
    defer std.testing.allocator.free(token);
    try std.testing.expectEqualStrings(expected, token);
}
