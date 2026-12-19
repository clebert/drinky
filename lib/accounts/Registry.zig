const std = @import("std");

const core = @import("core");
const providers = @import("providers");

const Account = @import("Account.zig");
const anthropic = @import("anthropic/root.zig");
const Catalog = @import("Catalog.zig");
const Client = @import("Client.zig");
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
load_errors: [Account.table.len]?oauth.store.Error,
catalog: Catalog,
sink: Sink,
mailbox: core.actor.Mailbox(Mail, mail_capacity),
loop: ?std.Io.Future(void),
worker: ?Worker,

pub const FetchError = paging.Error ||
    oauth.store.TokenError ||
    error{ SignedOut, CredentialChanged };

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
    .thinkingmachines = .{
        .idle_note = "The stream sends the reasoning in small events, so the default " ++
            "is the shared wait.",
    },
    .mistral = .{
        .idle_note = "The stream sends reasoning in chunks, so the default is the shared wait.",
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
    logout: usize,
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
            .login, .logout, .fetch, .cancel => self.*,
        };
    }

    fn deinit(self: *const Command, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .check_key => |check| gpa.free(check.key),
            .paste => |line| gpa.free(line),
            .login, .logout, .fetch, .cancel => {},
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
    logout_ended: LogoutEnd,
    fetch_ended: FetchEnd,
    key_checked: KeyEnd,

    pub const Refusal = struct {
        account: usize,
        server: ?Servers.Name = null,
        command: enum { login, logout, fetch, check },
        reason: enum { busy, no_login, no_revocation, no_key, signed_out },
    };

    pub const Authorization = struct {
        account: usize,
        url: []const u8,
        code: ?[]const u8,

        fn dupe(
            self: *const Authorization,
            gpa: std.mem.Allocator,
        ) error{OutOfMemory}!Authorization {
            const url = try gpa.dupe(u8, self.url);
            errdefer gpa.free(url);
            return .{
                .account = self.account,
                .url = url,
                .code = if (self.code) |code| try gpa.dupe(u8, code) else null,
            };
        }

        fn deinit(self: *const Authorization, gpa: std.mem.Allocator) void {
            gpa.free(self.url);
            if (self.code) |code| gpa.free(code);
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

    pub const LogoutEnd = struct {
        account: usize,
        outcome: LogoutResult,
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
            .logout_ended,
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
            .logout_ended,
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

pub const LogoutResult = struct {
    local: oauth.store.Error!Release,
    remote: oauth.store.Revocation,

    pub const Release = union(enum) { removed: Removal, released_stale };

    pub const Removal = struct {
        models_remove_error: ?json_store.SaveError = null,

        fn from(outcome: json_store.SaveError!void) Removal {
            var removal: Removal = .{};
            recordSave(&removal.models_remove_error, outcome);
            return removal;
        }
    };
};

pub const Refresh = struct {
    count: usize = 0,
    models_error: ?FetchError = null,
    credential_failure: ?CredentialFailure = null,
    metadata_error: ?Metadata.FetchError = null,
    models_save_error: ?json_store.SaveError = null,
    metadata_save_error: ?json_store.SaveError = null,

    pub const CredentialFailure = enum { sign_in_required, storage };
};

const FetchedMetadata = struct {
    provider: Metadata.Provider,
    outcome: Metadata.FetchError!Metadata,
};

const Slot = union(enum) {
    key: Key,
    servers,
    login: Login,

    fn deinit(self: *Slot) void {
        switch (self.*) {
            .servers => {},
            .key => |*key| key.deinit(),
            .login => |*login| switch (login.*) {
                inline else => |*store| store.deinit(),
            },
        }
    }
};

const Login = union(Account.Login) {
    claude: oauth.Store(anthropic.oauth),
    console: oauth.Store(anthropic.console),
    chatgpt: oauth.Store(openai.chatgpt),
    codex: oauth.Store(openai.oauth),
    grok: oauth.Store(xai.oauth),
};

const Mail = union(enum) {
    command: Command,
    shown: struct {
        authorization: Event.Authorization,
        registration_state: ?@FieldType(oauth.wire.Pkce, "state"),
    },
    browser_launch_failed: usize,
    login_ended: oauth.store.SignInError!oauth.store.Commit,
    logout_ended: LogoutResult,
    fetch_ended: error{SignedOut}!Refresh,
    key_checked: CheckError!Event.Checked,

    pub fn deinit(self: *const Mail, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .command => |*command| command.deinit(gpa),
            .shown => |*shown| shown.authorization.deinit(gpa),
            .browser_launch_failed, .login_ended, .logout_ended, .fetch_ended, .key_checked => {},
        }
    }
};

const Worker = struct {
    kind: union(enum) { login: ?@FieldType(oauth.wire.Pkce, "state"), logout, fetch, check },
    target: Target,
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

    fn showAuthorization(ptr: *anyopaque, wait: *const oauth.login.Wait) error{OutOfMemory}!void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        const state = if (wait.expected.registration != null) wait.expected.state else null;
        try self.post(&.{ .account = self.account, .url = wait.url, .code = null }, state);
    }

    fn showDeviceCode(
        ptr: *anyopaque,
        url: []const u8,
        code: []const u8,
    ) error{OutOfMemory}!void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        try self.post(&.{ .account = self.account, .url = url, .code = code }, null);
    }

    fn showBrowserLaunchFailed(ptr: *anyopaque) void {
        const self: *Prompt = @ptrCast(@alignCast(ptr));
        self.registry.post(.{ .browser_launch_failed = self.account });
    }

    fn post(
        self: *Prompt,
        authorization: *const Event.Authorization,
        registration_state: ?[]const u8,
    ) error{OutOfMemory}!void {
        const length = @sizeOf(@FieldType(oauth.wire.Pkce, "state"));
        self.registry.post(.{ .shown = .{
            .authorization = try authorization.dupe(self.registry.gpa),
            .registration_state = if (registration_state) |state| state[0..length].* else null,
        } });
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
        slot.* = try self.load(row, &options.directories, load_error);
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
    directories: *const json_store.Directories,
    load_error: *?oauth.store.Error,
) error{OutOfMemory}!Slot {
    if (row.hostsServers()) return .servers;
    return switch (row.credential) {
        .key => .{ .key = try self.openKey(row, load_error) },
        .login => |flow| .{ .login = try self.openLogin(flow, &.{
            .directories = directories.*,
            .account = row.id,
            .link = .{ .transport = self.transport, .timeouts = self.timeouts.get(row.vendor) },
        }, load_error) },
    };
}

fn openKey(
    self: *Registry,
    row: *const Account,
    load_error: *?oauth.store.Error,
) error{OutOfMemory}!Key {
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
    load_error: *?oauth.store.Error,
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
        switch (slot.*) {
            .key, .servers => {},
            .login => |*login| switch (login.*) {
                inline else => |*store| store.link.timeouts = timeouts.get(row.vendor),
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
        .key, .login => false,
    };
}

pub fn isAuthenticated(self: *Registry, index: usize) bool {
    return switch (self.slots[index]) {
        .key => |*key| key.signedIn(),
        .servers => self.servers.signedIn(),
        .login => |*login| switch (login.*) {
            inline else => |*store| store.signedIn(),
        },
    };
}

pub fn loadError(self: *const Registry, index: usize) ?oauth.store.Error {
    return switch (self.slots[index]) {
        .servers => for (self.servers.entries.items) |*entry| {
            if (entry.load_error) |err| break err;
        } else null,
        .key, .login => self.load_errors[index],
    };
}

pub fn targetLoadError(self: *const Registry, target: *const Target) ?oauth.store.Error {
    const name = serverText(target) orelse return self.load_errors[target.account];
    const entry = self.serverEntry(target.account, name) orelse return null;
    return entry.load_error;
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
        .key, .login => self.isAuthenticated(target.account),
    };
}

fn serverText(target: *const Target) ?[]const u8 {
    return if (target.server) |*name| name.text() else null;
}

fn serverEntry(self: *const Registry, index: usize, name: []const u8) ?*Servers.Entry {
    return switch (self.slots[index]) {
        .servers => self.servers.find(name),
        .key, .login => null,
    };
}

fn keyOf(self: *Registry, index: usize, server: ?[]const u8) ?*Key {
    return switch (self.slots[index]) {
        .key => |*key| key,
        .servers => (self.servers.find(server orelse return null) orelse return null).key(),
        .login => null,
    };
}

fn credential(self: *Registry, target: *const Target) ?providers.Credential {
    if (!self.signedIn(target)) return null;
    return switch (self.slots[target.account]) {
        .key => |*key| key.credential(),
        .servers => self.keyOf(target.account, serverText(target)).?.credential(),
        .login => |*login| switch (login.*) {
            inline else => |*store| store.credential(),
        },
    };
}

pub fn open(self: *Registry, client: *Client, index: usize) error{ SignedOut, OutOfMemory }!void {
    if (self.slots[index] == .servers) return self.openServers(client, index);
    const found = self.credential(&.{ .account = index }) orelse return error.SignedOut;
    try client.init(self.gpa, self.io, &.{
        .account = &Account.table[index],
        .access = .{ .credential = found },
        .timeouts = self.timeoutsOf(index),
        .transport = self.transport,
    });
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

pub fn refreshes(account: *const Account) bool {
    return switch (account.credential) {
        .key => false,
        .login => |login| switch (login) {
            inline else => |tag| switch (@FieldType(Login, @tagName(tag)).flow.secret) {
                .access_token => true,
                .api_key => false,
            },
        },
    };
}

pub fn takesPaste(account: *const Account) bool {
    return callbackPort(account) != null;
}

fn callbackPort(account: *const Account) ?u16 {
    const login = switch (account.credential) {
        .login => |flow| flow,
        .key => return null,
    };
    switch (login) {
        inline else => |tag| {
            const flow = @FieldType(Login, @tagName(tag)).flow;
            return switch (flow.sign_in) {
                .callback, .registration => flow.callback_port,
                .device => null,
            };
        },
    }
}

fn registration(self: *Registry, index: usize) ?*oauth.Store(openai.chatgpt) {
    return switch (self.slots[index]) {
        .key, .servers => null,
        .login => |*login| switch (login.*) {
            .chatgpt => |*store| store,
            .claude, .console, .codex, .grok => null,
        },
    };
}

pub fn startLogout(self: *Registry, target: *const Target) oauth.store.Error!?LogoutResult.Removal {
    if (self.registration(target.account) != null) {
        try self.send(&.{ .logout = target.account });
        return null;
    }
    const index = target.account;
    var auth = switch (self.slots[index]) {
        .servers => {
            const entry = self.servers.find(serverText(target).?).?;
            var server_auth = try entry.key().removeLocked();
            defer server_auth.deinit();
            entry.load_error = null;
            return .from(self.catalog.dropServer(entry.server.name, .local_and_saved));
        },
        .login => |*login| switch (login.*) {
            .chatgpt => unreachable,
            inline else => |*store| try store.signOutLocked(),
        },
        .key => |*key| try key.removeLocked(),
    };
    defer auth.deinit();
    self.load_errors[index] = null;
    return .from(self.catalog.dropAccount(index, .local_and_saved));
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
            self.catalog.dropServer(entry.server.name, .local);
        },
        .key, .login => {
            self.load_errors[index] = null;
            self.catalog.dropAccount(index, .local);
        },
    }
    return true;
}

pub fn reloadCredentials(self: *Registry) error{OutOfMemory}!void {
    for (0..self.slots.len) |index| try self.reloadCredential(index);
    try self.servers.reload();
}

pub fn reloadRegistration(self: *Registry, index: usize) error{OutOfMemory}!void {
    const store = self.registration(index) orelse return;
    try self.reloadCredential(index);
    if (store.signedIn()) try self.reloadModels();
}

fn reloadCredential(self: *Registry, index: usize) error{OutOfMemory}!void {
    if (self.isAuthenticated(index)) return;
    const loaded: oauth.store.Error!void = switch (self.slots[index]) {
        .servers => return,
        .key => |*key| key.load(),
        .login => |*login| switch (login.*) {
            inline else => |*store| store.reload(),
        },
    };
    self.load_errors[index] = null;
    loaded catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => self.load_errors[index] = err,
    };
}

pub fn reloadModels(self: *Registry) error{OutOfMemory}!void {
    try self.catalog.reload();
}

pub fn findModel(self: *Registry, index: usize, name: []const u8) ?Model {
    const model = self.catalog.find(index, name) orelse return null;
    return if (self.servesModel(index, &model)) model else null;
}

pub fn listsAlias(self: *Registry, index: usize, pair: *const core.Session.Event.ModelServed) bool {
    return switch (Account.table[index].model_source) {
        .mistral => self.catalog.listsAlias(index, pair),
        .messages, .chatgpt, .codex, .responses, .tinker, .openrouter, .server => false,
    };
}

pub fn offersModel(self: *Registry, index: usize) bool {
    switch (self.slots[index]) {
        .servers => for (self.servers.entries.items) |*entry| {
            if (entry.key().signedIn() and self.catalog.listsServer(entry.server.name)) return true;
        } else return false,
        .key, .login => return !self.catalog.isEmpty(index),
    }
}

pub fn targetOffersModel(self: *Registry, target: *const Target) bool {
    const name = serverText(target) orelse return self.offersModel(target.account);
    return self.signedIn(target) and self.catalog.listsServer(name);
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
        .key, .login => true,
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
            .shown => |*shown| {
                defer shown.authorization.deinit(self.gpa);
                self.worker.?.kind.login = shown.registration_state;
                self.emit(&.{ .authorization = shown.authorization });
            },
            .browser_launch_failed => |account| self.emit(&.{ .browser_launch_failed = account }),
            .login_ended => |outcome| self.endLogin(outcome),
            .logout_ended => |outcome| {
                const target = self.reap() orelse continue;
                self.emit(&.{ .logout_ended = .{ .account = target.account, .outcome = outcome } });
            },
            .fetch_ended => |outcome| self.endFetch(outcome),
            .key_checked => |outcome| self.endCheck(outcome),
        }
    }
}

fn handle(self: *Registry, command: Command) void {
    switch (command) {
        .login => |index| self.startLogin(index),
        .logout => |index| self.startRevocation(index),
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
    self.startWorker(.{ .login = null }, &target, runLogin, .{ self, index }) catch |err|
        self.emit(&.{ .login_ended = .{ .account = index, .outcome = err } });
}

fn startRevocation(self: *Registry, index: usize) void {
    const target: Target = .{ .account = index };
    if (self.worker != null) return self.refuse(&target, .logout, .busy);
    const store = self.registration(index) orelse
        return self.refuse(&target, .logout, .no_revocation);
    if (!store.signedIn()) return self.refuse(&target, .logout, .signed_out);
    self.startWorker(.logout, &target, runLogout, .{ self, index, store }) catch
        self.emit(&.{ .logout_ended = .{
            .account = index,
            .outcome = self.releaseRegistration(index, store, .local),
        } });
}

fn startFetch(self: *Registry, target: *const Target) void {
    if (self.worker != null) return self.refuse(target, .fetch, .busy);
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
    comptime kind: @FieldType(Worker, "kind"),
    target: *const Target,
    comptime work: anytype,
    args: std.meta.ArgsTuple(@TypeOf(work)),
) std.Io.ConcurrentError!void {
    self.worker = .{ .kind = kind, .target = target.* };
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
        .key, .servers => unreachable,
    };
    if (outcome) |_| {} else |err| if (err == error.OutOfMemory) core.fatal.outOfMemory();
    return .{ .login_ended = outcome };
}

fn runLogout(self: *Registry, index: usize, store: *oauth.Store(openai.chatgpt)) Mail {
    return .{ .logout_ended = self.releaseRegistration(index, store, .revoke) };
}

fn releaseRegistration(
    self: *Registry,
    index: usize,
    store: *oauth.Store(openai.chatgpt),
    comptime mode: enum { local, revoke },
) LogoutResult {
    var remote: oauth.store.Revocation = undefined;
    const removal = store.removeRegistrationLocked(mode == .revoke, &remote) catch |err| {
        if (err == error.OutOfMemory) core.fatal.outOfMemory();
        return .{ .local = err, .remote = remote };
    };
    var auth = removal orelse {
        self.catalog.dropAccount(index, .forget);
        return .{ .local = .released_stale, .remote = remote };
    };
    const protection = self.io.swapCancelProtection(.blocked);
    defer _ = self.io.swapCancelProtection(protection);
    defer auth.deinit();
    const models = self.catalog.dropAccount(index, .local_and_saved);
    return .{ .local = .{ .removed = .from(models) }, .remote = remote };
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
    const attempted: providers.Credential.Token = .{ .value = candidate };
    const listed: FetchError![]Model = switch (row.model_source) {
        .openrouter => listed: {
            try openrouter.key.verify(self.gpa, self.io, self.transport, &deadline, candidate);
            break :listed openrouter.models.fetch(self.gpa, self.io, self.transport, &deadline);
        },
        .messages, .responses, .server, .tinker, .mistral => try self.requestModels(
            target,
            &deadline,
            &attempted,
        ),
        .chatgpt, .codex => unreachable,
    };
    defer if (listed) |models| self.gpa.free(models) else |_| {};
    if (listed) |_| {} else |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => {},
    }
    const metadata = self.fetchMetadata(index, &deadline);
    if (metadata) |fetched| {
        if (fetched.outcome) |_| {} else |err| if (err == error.Canceled) return error.Canceled;
    }
    const commit = try key.commit(candidate);
    var result: Refresh = .{};
    if (listed) |models| {
        self.publishModels(
            target,
            &.unbounded,
            models,
            &attempted,
            &result.models_save_error,
        ) catch |err| {
            if (err == error.OutOfMemory) return err;
            result.models_error = err;
        };
    } else |err| result.models_error = err;
    self.finishRefresh(target, metadata, &result);
    return .{ .commit = commit, .refresh = result };
}

fn serverBase(self: *const Registry, target: *const Target) []const u8 {
    return self.serverEntry(target.account, serverText(target).?).?.server.base_url;
}

fn fixedBase(row: *const Account) []const u8 {
    return switch (row.dialect) {
        .responses => |*options| switch (options.base_url) {
            .fixed => |url| url,
            .configured => unreachable,
        },
        .messages => unreachable,
    };
}

fn endLogin(self: *Registry, outcome: oauth.store.SignInError!oauth.store.Commit) void {
    const target = self.reap() orelse return;
    self.emit(&.{ .login_ended = .{ .account = target.account, .outcome = outcome } });
}

fn endFetch(self: *Registry, outcome: error{SignedOut}!Refresh) void {
    const target = self.reap() orelse return;
    const result = outcome catch return self.refuse(&target, .fetch, .signed_out);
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

fn paste(self: *Registry, line: []const u8) void {
    const worker = if (self.worker) |*worker|
        worker
    else
        return self.emit(&.{ .paste_refused = .not_waiting });
    if (worker.kind != .login) return self.emit(&.{ .paste_refused = .not_waiting });
    const account = worker.target.account;
    const port = callbackPort(&Account.table[account]) orelse
        return self.emit(&.{ .paste_refused = .not_waiting });
    const valid = if (worker.kind.login) |*state|
        oauth.callback.holdsRegistrationRedirect(&.{
            .target = line,
            .uri = openai.chatgpt.redirect_uri,
            .state = state,
        })
    else
        self.registration(account) == null and oauth.callback.holdsStateRedirect(line);
    if (!valid) return self.emit(&.{ .paste_refused = .{ .not_a_redirect = account } });
    self.loopbackOf().replay(port, line) catch |err| {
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

fn refresh(self: *Registry, target: *const Target) error{SignedOut}!Refresh {
    const index = target.account;
    const deadline = core.timeout.Deadline.start(self.io, self.timeoutsOf(index).connect_ms);
    var result: Refresh = .{};
    if (self.refreshModels(target, &deadline, &result.models_save_error)) |_| {
        if (result.models_save_error) |err| if (err == error.Canceled) return result;
    } else |err| {
        result.models_error = err;
        result.credential_failure = switch (err) {
            error.OutOfMemory => core.fatal.outOfMemory(),
            error.SignedOut => return error.SignedOut,
            error.Canceled,
            error.CredentialChanged,
            error.InvalidClientConfiguration,
            => return result,
            error.CredentialStoreFailed => .storage,
            error.TokenGrantRejected,
            error.NotAuthenticated,
            error.BadCredentials,
            => .sign_in_required,
            error.ModelListUnauthorized,
            error.BadModelListCredentials,
            => if (refreshes(&Account.table[index])) .sign_in_required else null,
            else => null,
        };
        if (result.credential_failure != null) return result;
    }
    const metadata = self.fetchMetadata(index, &deadline);
    self.finishRefresh(target, metadata, &result);
    return result;
}

fn fetchMetadata(
    self: *Registry,
    index: usize,
    deadline: *const core.timeout.Deadline,
) ?FetchedMetadata {
    const provider = Account.table[index].metadata_provider orelse return null;
    return .{
        .provider = provider,
        .outcome = Metadata.fetch(self.gpa, self.io, self.transport, deadline, provider),
    };
}

fn finishRefresh(
    self: *Registry,
    target: *const Target,
    maybe_fetched: ?FetchedMetadata,
    result: *Refresh,
) void {
    const index = target.account;
    if (maybe_fetched) |fetched| {
        if (fetched.outcome) |metadata| {
            const saved = self.catalog.setMetadata(fetched.provider, metadata);
            recordSave(&result.metadata_save_error, saved);
        } else |err| {
            if (err == error.OutOfMemory) core.fatal.outOfMemory();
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

fn publishModels(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
    models: []const Model,
    attempted: ?*const providers.Credential.Token,
    save_error: *?json_store.SaveError,
) FetchError!void {
    var auth: ?json_store.Transaction = null;
    defer if (auth) |*transaction| transaction.deinit();
    deadline.run(self.io, lockForModels, .{ self, target, attempted, &auth }, null) catch |err| {
        if (err == error.NotAuthenticated) {
            if (target.server) |*server| {
                self.catalog.dropServer(server.text(), .local);
            } else self.catalog.dropAccount(target.account, .local);
        }
        return err;
    };
    const scope: Catalog.Scope = if (auth != null) .local_and_saved else .local;
    const saved = if (target.server) |*server|
        self.catalog.setServer(server.text(), models, scope)
    else
        self.catalog.setAccount(target.account, models, scope);
    recordSave(save_error, saved);
}

fn lockForModels(
    self: *Registry,
    target: *const Target,
    attempted: ?*const providers.Credential.Token,
    auth: *?json_store.Transaction,
) (oauth.store.TokenError || error{CredentialChanged})!void {
    const locked = switch (self.slots[target.account]) {
        .key, .servers => self.keyOf(target.account, serverText(target)).?.lockForModels(attempted),
        .login => |*login| switch (login.*) {
            inline else => |*store| store.lockForModels(attempted),
        },
    };
    auth.* = locked catch |err| switch (err) {
        error.CredentialChanged => return error.CredentialChanged,
        else => |other| return oauth.store.storageError(other),
    };
}

fn refreshModels(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
    save_error: *?json_store.SaveError,
) FetchError!void {
    const row = &Account.table[target.account];
    if (row.model_source == .openrouter) {
        if (!self.signedIn(target)) return error.SignedOut;
        const models = try openrouter.models.fetch(self.gpa, self.io, self.transport, deadline);
        defer self.gpa.free(models);
        return self.publishModels(target, deadline, models, null, save_error);
    }
    var secrets: std.heap.ArenaAllocator = .init(self.gpa);
    defer secrets.deinit();
    var token = try self.fetchToken(target, deadline, &secrets, null) orelse return error.SignedOut;
    for (0..2) |attempt| {
        const models = self.requestModels(target, deadline, &token) catch |err| {
            if (!refreshes(row)) return err;
            if (err == error.ModelListUnauthorized and attempt == 0) {
                token = try self.fetchToken(target, deadline, &secrets, &token) orelse
                    return error.NotAuthenticated;
                continue;
            }
            if (err == error.ModelListUnauthorized or err == error.BadModelListCredentials) {
                switch (self.slots[target.account]) {
                    .login => |*login| switch (login.*) {
                        inline else => |*store| try store.rejectBefore(deadline, &token),
                    },
                    .key, .servers => unreachable,
                }
            }
            return err;
        };
        defer self.gpa.free(models);
        return self.publishModels(target, deadline, models, &token, save_error);
    }
    unreachable;
}

fn requestModels(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
    token: *const providers.Credential.Token,
) FetchError![]Model {
    const row = &Account.table[target.account];
    return switch (row.model_source) {
        .messages => anthropic.models.fetch(self.gpa, self.io, self.transport, deadline, &.{
            .identity = switch (row.dialect) {
                .messages => |*options| options.identity,
                .responses => unreachable,
            },
            .token = token.value,
        }),
        .tinker => thinkingmachines.models.fetch(
            self.gpa,
            self.io,
            self.transport,
            deadline,
            token.value,
        ),
        .responses => self.requestResponses(fixedBase(row), deadline, token.value, .responses),
        .mistral => self.requestResponses(fixedBase(row), deadline, token.value, .mistral),
        .server => self.requestResponses(self.serverBase(target), deadline, token.value, .server),
        .chatgpt => openai.models.fetchSubscription(self.gpa, self.io, self.transport, deadline, &.{
            .token = token.value,
            .route = .{ .chatgpt = fixedBase(row) },
        }),
        .codex => openai.models.fetchSubscription(self.gpa, self.io, self.transport, deadline, &.{
            .token = token.value,
            .route = .{ .codex = providers.Responses.codexAccountId(token) },
        }),
        .openrouter => unreachable,
    };
}

fn requestResponses(
    self: *Registry,
    base_url: []const u8,
    deadline: *const core.timeout.Deadline,
    token: []const u8,
    source: responses.models.Source,
) FetchError![]Model {
    const endpoint = try modelsUrl(self.gpa, base_url);
    defer self.gpa.free(endpoint);
    return responses.models.fetch(self.gpa, self.io, self.transport, deadline, &.{
        .endpoint = endpoint,
        .token = token,
        .source = source,
    });
}

fn fetchToken(
    self: *Registry,
    target: *const Target,
    deadline: *const core.timeout.Deadline,
    secrets: *std.heap.ArenaAllocator,
    rejected: ?*const providers.Credential.Token,
) oauth.store.TokenError!?providers.Credential.Token {
    switch (self.slots[target.account]) {
        .key, .servers => {
            const key = self.keyOf(target.account, serverText(target)) orelse return null;
            return .{ .value = try key.copy(secrets.allocator()) orelse return null };
        },
        .login => |*login| switch (login.*) {
            inline else => |*store| return store.modelToken(deadline, secrets, rejected),
        },
    }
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
        .{ "anthropic", "sk-ant" },
        .{ "openai", "sk-openai" },
    } });
    defer keys.deinit();
    try std.testing.expect(keys.registry.isAuthenticated(testing.anthropic));
    try std.testing.expect(keys.registry.isAuthenticated(testing.openai));
    try std.testing.expect(!keys.registry.isAuthenticated(testing.anthropic_claude));
    try std.testing.expect(!keys.registry.isAuthenticated(testing.xai));
    try std.testing.expectEqual(testing.anthropic, keys.registry.firstAuthenticated().?);
    const anthropic_key: Target = .{ .account = testing.anthropic };
    try std.testing.expect(keys.registry.credential(&anthropic_key) != null);
    try std.testing.expect(keys.registry.credential(&.{ .account = testing.openai_codex }) == null);
    const key = keys.registry.credential(&anthropic_key).?;
    try expectToken("sk-ant", key);
    try std.testing.expect(!try key.renew(&.{ .value = "sk-ant" }));

    try testing.writeStore(io, &tmp,
        \\{ "openai-codex":
        \\    { "access": "a", "refresh": "r", "expires_ms": 4102444800000,
        \\      "account_id": "account" },
        \\  "anthropic": { "api_key": "sk-ant" } }
    );
    var signed_in: testing.Rig = undefined;
    try signed_in.init(gpa, io, &.{ .home = home });
    defer signed_in.deinit();
    try std.testing.expect(signed_in.registry.isAuthenticated(testing.openai_codex));
    try std.testing.expectEqual(testing.openai_codex, signed_in.registry.firstAuthenticated().?);
    try expectToken("a", signed_in.registry.credential(&.{ .account = testing.openai_codex }).?);
}

fn expectLogout(registry: *Registry, target: *const Target) !void {
    const removal = (try registry.startLogout(target)).?;
    try std.testing.expect(removal.models_remove_error == null);
}

test "a malformed store leaves its accounts signed out, and the other accounts start" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);

    try testing.writeStore(io, &tmp,
        \\{ "openai-codex": { "access": "a" },
        \\  "xai-grok": { "access": "a", "refresh": "r", "expires_ms": 4102444800000 },
        \\  "xai": { "key": "xai" },
        \\  "anthropic": { "api_key": "sk-ant" } }
    );
    var entry: testing.Rig = undefined;
    try entry.init(gpa, io, &.{ .home = home });
    defer entry.deinit();
    try std.testing.expect(!entry.registry.isAuthenticated(testing.openai_codex));
    try std.testing.expectEqual(
        @as(?oauth.store.Error, error.BadCredentials),
        entry.registry.loadError(testing.openai_codex),
    );
    try std.testing.expect(entry.registry.isAuthenticated(testing.xai_grok));
    try std.testing.expect(entry.registry.loadError(testing.xai_grok) == null);
    try std.testing.expect(entry.registry.isAuthenticated(testing.anthropic));
    try std.testing.expect(!entry.registry.isAuthenticated(testing.xai));
    try std.testing.expectEqual(
        @as(?oauth.store.Error, error.BadCredentials),
        entry.registry.loadError(testing.xai),
    );
    try expectLogout(&entry.registry, &.{ .account = testing.openai_codex });
    try std.testing.expect(entry.registry.loadError(testing.openai_codex) == null);

    try testing.writeStore(io, &tmp, "not json");
    var file: testing.Rig = undefined;
    try file.init(gpa, io, &.{
        .home = home,
        .servers = &.{.{ .name = "llama", .base_url = "http://a/v1" }},
    });
    defer file.deinit();
    for (0..Account.table.len) |index| {
        try std.testing.expect(!file.registry.isAuthenticated(index));
        try std.testing.expectEqual(
            @as(?oauth.store.Error, error.BadCredentials),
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
        .keys = &.{.{ "xai", "xai-key" }},
    });
    defer rig.deinit();

    var client: Client = undefined;
    try rig.registry.open(&client, testing.xai);
    defer client.deinit();
    try expectRequestLine(&rig, &client, "POST https://api.x.ai/v1/responses\n");
    try std.testing.expectEqual(@as(u64, 4), rig.registry.timeoutsOf(testing.xai).idle_ms);

    var refused: Client = undefined;
    try std.testing.expectError(
        error.SignedOut,
        rig.registry.open(
            &refused,
            testing.openai,
        ),
    );
}

test "a delayed 401 blocks only the access token and account that the client used" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const account = testing.openai_codex;
    const denied: providers.testing.FakeTransport.Reply = .{ .status = .unauthorized };
    for ([_][]const u8{
        \\{"openai-codex":{"access":"access-third","refresh":"refresh-third",
        \\                 "expires_ms":4102444800000,"account_id":"account-2"}}
        ,
        testing.planStore("second"),
    }) |previous| {
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store = testing.planStore("first"),
            .replies = &.{ denied, denied, denied, denied },
        });
        defer rig.deinit();
        var first: Client = undefined;
        try rig.registry.open(&first, account);
        defer first.deinit();
        var second: Client = undefined;
        try rig.registry.open(&second, account);
        defer second.deinit();
        const held = rig.registry.credential(&.{ .account = account }).?;
        try testing.writeStore(io, &rig.tmp.?, previous);
        try first.provider().open(&providers.testing.empty_request);
        defer first.provider().close();
        try testing.writeStore(io, &rig.tmp.?, testing.planStore("third"));
        try second.provider().open(&providers.testing.empty_request);
        defer second.provider().close();
        try std.testing.expectEqual(4, rig.transport.requests.items.len);
        try std.testing.expect((try first.provider().next()).? == .failed);
        try expectToken("access-third", held);
        const failure = (try second.provider().next()).?.failed;
        try std.testing.expectEqual(.sign_in_required, failure.reason);
        try std.testing.expectError(error.Rejected, held.token(gpa));
    }
}

test "a delayed model list 401 neither renews nor blocks a replacement" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const target: Target = .{ .account = testing.openai_codex };
    for ([_]bool{ false, true }) |first| {
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store = testing.planStore("first"),
            .replies = &.{
                .{ .status = .unauthorized, .hold = if (first) &hold else null },
                if (first)
                    .{ .body = "{\"models\":[{\"slug\":\"model-a\"}]}" }
                else
                    .{ .status = .unauthorized, .hold = &hold },
                .{ .body = testing.metadataDocument("model-a", "responses") },
            },
        });
        defer rig.deinit();
        defer hold.released.set(io);
        const held = rig.registry.credential(&target).?;
        try testing.writeStore(io, &rig.tmp.?, testing.planStore("second"));
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = target });
        try hold.reached.wait(io);
        const token = (try held.token(gpa)).?;
        defer token.deinit(gpa);
        try testing.writeStore(io, &rig.tmp.?, testing.planStore("third"));
        try std.testing.expect(try held.renew(&token));
        hold.released.set(io);
        try rig.recorder.expect(if (first)
            "fetch_ended:openai-codex:1"
        else
            "fetch_ended:openai-codex:0:ModelListUnauthorized");
        try expectToken("access-third", held);
    }
}

test "new timeouts limit the token requests of a sign-in store" {
    const gpa = std.testing.allocator;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    const io = clock.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp, "{ \"openai-codex\": { \"access\": \"a\"," ++
        " \"refresh\": \"r\", \"expires_ms\": 0, \"account_id\": \"account-1\" } }");
    var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .home = home,
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();

    var timeouts = timeouts_default;
    timeouts.set(.openai, .{ .connect_ms = 11 });
    rig.registry.setTimeouts(&timeouts);
    const held = rig.registry.credential(&.{ .account = testing.openai_codex }).?;
    try std.testing.expectError(error.Network, held.token(gpa));
    try std.testing.expectEqualSlices(u64, &.{11}, clock.slept());
}

test "an account has a callback listener exactly when it has a callback login" {
    for (&Account.table) |*account| {
        const callback_login = switch (account.credential) {
            .key => false,
            .login => |flow| switch (flow) {
                .claude, .console, .chatgpt, .codex => true,
                .grok => false,
            },
        };
        try std.testing.expectEqual(callback_login, takesPaste(account));
    }
    try std.testing.expectEqual(
        @as(u16, 53692),
        callbackPort(&Account.table[testing.anthropic_claude]).?,
    );
    try std.testing.expectEqual(
        @as(u16, 53693),
        callbackPort(&Account.table[testing.anthropic_console]).?,
    );
    try std.testing.expectEqual(
        @as(u16, 1455),
        callbackPort(&Account.table[testing.openai_codex]).?,
    );
}

test "each vendor shares the connection timeout and sets its own idle timeout" {
    const shared: providers.Transport.Timeouts = .{};
    try std.testing.expectEqual(shared, timeouts_default.get(.anthropic));
    try std.testing.expectEqual(shared, timeouts_default.get(.thinkingmachines));
    try std.testing.expectEqual(shared, timeouts_default.get(.mistral));
    for ([_]Account.Vendor{ .openai, .xai, .openrouter, .deepseek }) |vendor| {
        try std.testing.expectEqual(shared.connect_ms, timeouts_default.get(vendor).connect_ms);
        try std.testing.expectEqual(@as(u64, 300_000), timeouts_default.get(vendor).idle_ms);
    }
    try std.testing.expectEqual(shared.connect_ms, timeouts_default.get(.server).connect_ms);
    try std.testing.expectEqual(@as(u64, 600_000), timeouts_default.get(.server).idle_ms);
}

test "the model list of a Responses account is the models sibling of its base" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { id: []const u8, url: []const u8 }{
        .{ .id = "openai", .url = "https://api.openai.com/v1/models" },
        .{ .id = "xai-grok", .url = "https://api.x.ai/v1/models" },
        .{ .id = "xai", .url = "https://api.x.ai/v1/models" },
        .{ .id = "deepseek", .url = "https://api.deepseek.com/v1/models" },
        .{ .id = "mistral", .url = "https://api.mistral.ai/v1/models" },
    };
    for (cases) |case| {
        const row = &Account.table[Account.index(case.id).?];
        const url = try modelsUrl(gpa, row.dialect.responses.base_url.fixed);
        defer gpa.free(url);
        try std.testing.expectEqualStrings(case.url, url);
    }
}

test "a logout removes the store entry and the model list" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    try testing.writeStore(io, &tmp,
        \\{ "openrouter": { "api_key": "sk-or-v1-x" },
        \\  "deepseek": { "api_key": "sk-deepseek" },
        \\  "anthropic-console": { "api_key": "sk-ant-api03-x" } }
    );

    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home });
    defer rig.deinit();
    try std.testing.expect(rig.registry.isAuthenticated(testing.openrouter));
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_console));
    const console: Target = .{ .account = testing.anthropic_console };
    try expectToken("sk-ant-api03-x", rig.registry.credential(&console).?);
    try rig.seed(testing.deepseek, &.{"deepseek-v4-pro"});

    try expectLogout(&rig.registry, &console);
    try expectLogout(&rig.registry, &.{ .account = testing.deepseek });
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic_console));
    try std.testing.expect(rig.registry.credential(&console) == null);
    try std.testing.expect(!rig.registry.isAuthenticated(testing.deepseek));
    try std.testing.expect(!rig.registry.offersModel(testing.deepseek));
    try std.testing.expect(rig.registry.isAuthenticated(testing.openrouter));
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    var file = (try json_store.open(gpa, io, store_path)).?;
    defer file.deinit();
    try std.testing.expect(file.entry("anthropic-console") == null);
    try std.testing.expect(file.entry("deepseek") == null);
    try std.testing.expect(file.entry("openrouter") != null);
}

test "a successful model fetch cannot restore a list after another instance signs out" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const servers = [_]Servers.Server{.{ .name = "llama", .base_url = "http://studio/v1" }};
    const list: providers.testing.FakeTransport.Reply = .{ .body =
        \\{"data":[{"id":"model-a","max_input_tokens":1000}]}
    };
    const metadata: providers.testing.FakeTransport.Reply = .{
        .body = testing.metadataDocument("model-a", "messages"),
    };
    inline for (.{
        testing.anthropic_claude,
        testing.anthropic_console,
        testing.anthropic,
        testing.server,
    }) |account| {
        const server = account == testing.server;
        const id = if (server) "server/llama" else Account.table[account].id;
        const target: Target = .{
            .account = account,
            .server = if (server) Servers.Name.init("llama").? else null,
        };
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        const late: providers.testing.FakeTransport.Reply = .{ .body = list.body, .hold = &hold };
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store =
            \\{"anthropic-claude":{"access":"a","refresh":"r","expires_ms":4102444800000},
            \\ "anthropic-console":{"api_key":"console"},"anthropic":{"api_key":"key"},
            \\ "server/llama":{"api_key":"none"}}
            ,
            .servers = &servers,
            .timeouts = .initFill(.{ .connect_ms = 0 }),
            .replies = if (server) &.{ list, late } else &.{ list, metadata, late, metadata },
        });
        defer rig.deinit();
        defer hold.released.set(io);
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = target });
        try rig.recorder.expect("fetch_ended:" ++ id ++ ":1");

        var home_buffer: [128]u8 = undefined;
        const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);
        var other: testing.Rig = undefined;
        try other.init(gpa, io, &.{ .home = home, .servers = &servers });
        defer other.deinit();
        try std.testing.expect(other.registry.offersModel(account));
        try rig.registry.send(&.{ .fetch = target });
        try hold.reached.wait(io);
        try expectLogout(&other.registry, &target);
        hold.released.set(io);

        const ended = try rig.recorder.next();
        defer gpa.free(ended);
        var saved = (try json_store.open(gpa, io, rig.registry.catalog.models_path)).?;
        defer saved.deinit();
        try std.testing.expect(try saved.checkedEntry(id) == null);
        try std.testing.expect(!rig.registry.offersModel(account));
        try std.testing.expectEqualStrings("fetch_ended:" ++ id ++ ":0:NotAuthenticated", ended);
    }
}

test "a late Codex model list cannot replace the list of another account ID" {
    try expectLateCodexList(.sign_in);
}

test "a late Codex model list survives token rotation for the same account ID" {
    try expectLateCodexList(.rotation);
}

fn expectLateCodexList(change: enum { sign_in, rotation }) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const account = testing.openai_codex;
    const target: Target = .{ .account = account };
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .store = testing.planStore("first"),
        .timeouts = .initFill(.{ .connect_ms = 0 }),
        .replies = &.{
            .{
                .body = "{\"models\":[{\"slug\":\"old-only\",\"context_window\":1000}]}",
                .hold = &hold,
            },
            .{ .body = testing.metadataDocument("old-only", "responses") },
        },
    });
    defer rig.deinit();
    defer hold.released.set(io);
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = target });
    try hold.reached.wait(io);
    const before = rig.transport.requests.items[0];
    try std.testing.expect(std.mem.find(u8, before, "chatgpt-account-id: account-1") != null);

    const jwt = try testing.fakeJwt(gpa, switch (change) {
        .sign_in =>
        \\{"exp":4102444800,"https://api.openai.com/auth":{"chatgpt_account_id":"account-2"}}
        ,
        .rotation => "{\"exp\":4102444800}",
    });
    defer gpa.free(jwt);
    const body = try gpa.print("{{\"access_token\":\"{s}\",\"refresh_token\":\"next\"}}", .{jwt});
    defer gpa.free(body);
    const grant: providers.testing.FakeTransport.Reply = .{ .body = body };
    const list: providers.testing.FakeTransport.Reply = .{
        .body = "{\"models\":[{\"slug\":\"new-only\",\"context_window\":1000}]}",
    };
    const metadata: providers.testing.FakeTransport.Reply = .{
        .body = testing.metadataDocument("new-only", "responses"),
    };
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);
    var other: testing.Rig = undefined;
    try other.init(gpa, io, &.{
        .home = home,
        .replies = switch (change) {
            .sign_in => &.{ grant, list, metadata },
            .rotation => &.{ .{ .status = .unauthorized }, grant, list, metadata },
        },
    });
    defer other.deinit();
    try other.registry.start();
    if (change == .sign_in) {
        try other.registry.send(&.{ .login = account });
        try pasteRedirect(&other, account);
        try other.recorder.expect("paste_replayed");
        try other.recorder.expect("login_ended:openai-codex:saved");
    }
    try other.registry.send(&.{ .fetch = target });
    try other.recorder.expect("fetch_ended:openai-codex:1");
    try std.testing.expect(other.registry.findModel(account, "new-only") != null);
    hold.released.set(io);
    const ended = try rig.recorder.next();
    defer gpa.free(ended);

    var reopened: testing.Rig = undefined;
    try reopened.init(gpa, io, &.{ .home = home });
    defer reopened.deinit();
    var saved: std.ArrayList(Model) = .empty;
    defer saved.deinit(gpa);
    try reopened.registry.listModels(account, &saved, gpa);
    try std.testing.expectEqual(1, saved.items.len);
    const local = rig.registry.findModel(account, "old-only");
    switch (change) {
        .sign_in => {
            try std.testing.expectEqualStrings("new-only", saved.items[0].name());
            try std.testing.expect(local == null);
            const expected = "fetch_ended:openai-codex:0:CredentialChanged";
            try std.testing.expectEqualStrings(expected, ended);
            try std.testing.expectEqual(1, rig.transport.requests.items.len);
        },
        .rotation => {
            try std.testing.expectEqualStrings("old-only", saved.items[0].name());
            try std.testing.expect(local != null);
            try std.testing.expectEqualStrings("fetch_ended:openai-codex:1", ended);
        },
    }
}

test "a late model list for an old API key cannot replace the list of a new key" {
    try expectLateList(.saved, &.{ testing.server, testing.anthropic, testing.anthropic_console });
}

test "a late model list for a memory-only key stays local after a repair" {
    try expectLateList(.memory_only, &.{ testing.server, testing.anthropic_console });
}

const replacement_servers = [_]Servers.Server{.{ .name = "llama", .base_url = "http://studio/v1" }};
const old_list = "{\"data\":[{\"id\":\"old-only\",\"max_input_tokens\":1000}]}";

fn replacementTarget(account: usize) Target {
    return .{
        .account = account,
        .server = if (account == testing.server) Servers.Name.init("llama").? else null,
    };
}

fn expectLateList(
    comptime storage: std.meta.Tag(oauth.store.Commit),
    comptime accounts: []const usize,
) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    inline for (accounts) |account| {
        const server = account == testing.server;
        const id = if (server) "server/llama" else Account.table[account].id;
        const prefix = if (server) "llama/" else "";
        const target = replacementTarget(account);
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        const late: providers.testing.FakeTransport.Reply = .{ .body = old_list, .hold = &hold };
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store = if (storage == .memory_only) "not json" else null,
            .keys = if (storage == .saved) &.{.{ id, "old-key" }} else &.{},
            .servers = &replacement_servers,
            .timeouts = .initFill(.{ .connect_ms = 0 }),
            .replies = if (storage == .saved) &.{late} else if (server) &.{
                .{ .body = "{\"data\":[]}" }, late,
            } else &.{
                .{ .body = token_body },
                .{ .body = "{\"raw_key\":\"old-key\"}" },
                late,
                .{ .body = testing.metadataDocument("old-only", "messages") },
            },
        });
        defer rig.deinit();
        defer hold.released.set(io);
        try rig.registry.start();
        if (storage == .memory_only) {
            if (server) {
                try rig.registry.send(&.{ .check_key = .{
                    .account = account,
                    .server = target.server,
                    .key = "old-key",
                } });
                try rig.recorder.expect("key_checked:" ++ id ++ ":memory_only:0");
            } else {
                try rig.registry.send(&.{ .login = account });
                try pasteRedirect(&rig, account);
                try rig.recorder.expect("paste_replayed");
                try rig.recorder.expect("login_ended:" ++ id ++ ":memory_only");
            }
        }
        try rig.registry.send(&.{ .fetch = target });
        try hold.reached.wait(io);
        const before = rig.transport.requests.last().?;
        try std.testing.expect(std.mem.find(u8, before, "old-key") != null);
        if (storage == .memory_only) try testing.writeStore(io, &rig.tmp.?, "{}");
        var home_buffer: [128]u8 = undefined;
        const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);
        try publishReplacement(account, home, if (storage == .saved) .logout_first else .no_key);
        hold.released.set(io);
        const ended = try rig.recorder.next();
        defer gpa.free(ended);
        try expectReplacement(account, home);
        if (storage == .memory_only) try rig.registry.reloadModels();
        const local = rig.registry.findModel(account, prefix ++ "old-only");
        switch (storage) {
            .saved => {
                try std.testing.expect(local == null);
                const expected = "fetch_ended:" ++ id ++ ":0:CredentialChanged";
                try std.testing.expectEqualStrings(expected, ended);
            },
            .memory_only => {
                try std.testing.expect(local != null);
                try std.testing.expectEqualStrings("fetch_ended:" ++ id ++ ":1", ended);
            },
        }
    }
}

fn publishReplacement(
    comptime account: usize,
    home: []const u8,
    previous: enum { logout_first, checked, no_key },
) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const target = replacementTarget(account);
    const id = if (account == testing.server) "server/llama" else Account.table[account].id;
    var other: testing.Rig = undefined;
    try other.init(gpa, io, &.{
        .home = home,
        .servers = &replacement_servers,
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"new-only\",\"max_input_tokens\":1000}]}" },
            .{ .body = testing.metadataDocument("new-only", "messages") },
        },
    });
    defer other.deinit();
    try other.registry.start();
    switch (previous) {
        .logout_first => try expectLogout(&other.registry, &target),
        .checked => try std.testing.expect(other.registry.holdsKey(&target, "old-key")),
        .no_key => try std.testing.expect(!other.registry.signedIn(&target)),
    }
    if (account == testing.anthropic_console) {
        try testing.saveKeys(gpa, io, home, &.{.{ id, "new-key" }});
        try other.registry.reloadCredentials();
        try other.registry.send(&.{ .fetch = target });
        try other.recorder.expect("fetch_ended:" ++ id ++ ":1");
    } else {
        try other.registry.send(&.{ .check_key = .{
            .account = account,
            .server = target.server,
            .key = "new-key",
        } });
        try other.recorder.expect("key_checked:" ++ id ++ ":saved:1");
    }
    const after = other.transport.requests.items[0];
    try std.testing.expect(std.mem.find(u8, after, "new-key") != null);
    try expectReplacement(account, home);
}

fn expectReplacement(comptime account: usize, home: []const u8) !void {
    const prefix = if (account == testing.server) "llama/" else "";
    var reopened: testing.Rig = undefined;
    try reopened.init(std.testing.allocator, std.testing.io, &.{
        .home = home,
        .servers = &replacement_servers,
    });
    defer reopened.deinit();
    const target = replacementTarget(account);
    try expectToken("new-key", reopened.registry.credential(&target).?);
    try std.testing.expect(reopened.registry.findModel(account, prefix ++ "new-only") != null);
    try std.testing.expect(reopened.registry.findModel(account, prefix ++ "old-only") == null);
}

test "a key check cannot overwrite the list of a later commit" {
    try expectReplacementAfterCommit(.check, &.{ testing.server, testing.anthropic });
}

test "logout cannot delete a list that another instance saves after sign-out" {
    try expectReplacementAfterCommit(.logout, &.{
        testing.anthropic,
        testing.anthropic_console,
        testing.server,
    });
}

const PauseAfterAuth = struct {
    var auth_handle: ?std.Io.File.Handle = null;
    var reached: std.Io.Event = .unset;
    var released: std.Io.Event = .unset;

    fn create(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        path: []const u8,
        options: std.Io.Dir.CreateFileOptions,
    ) std.Io.File.OpenError!std.Io.File {
        const file = try std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
        if (std.mem.endsWith(u8, path, "auth.json.lock")) auth_handle = file.handle;
        return file;
    }

    fn close(userdata: ?*anyopaque, files: []const std.Io.File) void {
        const io = std.testing.io;
        io.vtable.fileClose(userdata, files);
        for (files) |file| {
            if (file.handle != auth_handle) continue;
            auth_handle = null;
            reached.set(io);
            released.waitUncancelable(io);
        }
    }
};

fn expectReplacementAfterCommit(
    comptime operation: enum { check, logout },
    comptime accounts: []const usize,
) !void {
    inline for (accounts) |account| {
        var io = std.testing.io;
        var vtable = io.vtable.*;
        io.vtable = &vtable;
        const id = if (account == testing.server) "server/llama" else Account.table[account].id;
        const target = replacementTarget(account);
        var rig: testing.Rig = undefined;
        try rig.init(std.testing.allocator, io, &.{
            .keys = &.{.{ id, "first" }},
            .servers = &replacement_servers,
            .replies = &.{
                .{ .body = old_list },
                .{ .body = testing.metadataDocument("old-only", "messages") },
            },
        });
        defer rig.deinit();
        var home_buffer: [128]u8 = undefined;
        const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);
        try rig.registry.start();
        if (operation == .logout) {
            try rig.registry.send(&.{ .fetch = target });
            try rig.recorder.expect("fetch_ended:" ++ id ++ ":1");
        }
        PauseAfterAuth.reached.reset();
        PauseAfterAuth.released.reset();
        vtable.dirCreateFile = PauseAfterAuth.create;
        vtable.fileClose = PauseAfterAuth.close;
        var logout_task: ?std.Io.Future(oauth.store.Error!?LogoutResult.Removal) = null;
        defer if (logout_task) |*task| {
            _ = task.cancel(io) catch null;
        };
        defer PauseAfterAuth.released.set(io);
        switch (operation) {
            .check => try rig.registry.send(&.{ .check_key = .{
                .account = account,
                .server = target.server,
                .key = "old-key",
            } }),
            .logout => logout_task = try io.concurrent(startLogout, .{ &rig.registry, &target }),
        }
        try PauseAfterAuth.reached.wait(io);
        try publishReplacement(account, home, if (operation == .check) .checked else .no_key);
        PauseAfterAuth.released.set(io);
        if (logout_task) |*task| {
            try std.testing.expect((try task.await(io)).?.models_remove_error == null);
            try std.testing.expect(!rig.registry.signedIn(&target));
        } else try rig.recorder.expect("key_checked:" ++ id ++ ":saved:0:CredentialChanged");
        try std.testing.expect(!rig.registry.offersModel(account));
        try expectReplacement(account, home);
    }
}

test "a corrupt or unreadable credential stops publication without a sign-out" {
    const io = std.testing.io;
    for ([_]?[]const u8{
        "not json",
        "{\"openai-codex\":false}",
        "{\"openai-codex\":{}}",
        null,
    }) |maybe_data| {
        var rig: testing.Rig = undefined;
        try rig.init(std.testing.allocator, io, &.{
            .store = testing.planStore("first"),
            .replies = &.{
                .{ .body = "{\"models\":[{\"slug\":\"new\"}]}" },
                .{ .body = testing.metadataDocument("new", "responses") },
            },
        });
        defer rig.deinit();
        try rig.seed(testing.openai_codex, &.{"kept"});
        if (maybe_data) |data| {
            try testing.writeStore(io, &rig.tmp.?, data);
        } else {
            try rig.tmp.?.dir.deleteFile(io, ".drinky/auth.json");
            try rig.tmp.?.dir.createDirPath(io, ".drinky/auth.json");
        }
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_codex } });
        try rig.recorder.expect("fetch_ended:openai-codex:0:CredentialStoreFailed");
        try std.testing.expect(rig.registry.findModel(testing.openai_codex, "kept") != null);
    }
}

test "a server can fetch its models with a memory-only key" {
    const target: Target = .{ .account = testing.server, .server = Servers.Name.init("llama").? };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .store = "not json",
        .servers = &.{.{ .name = "llama", .base_url = "http://studio/v1" }},
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"first\"}]}" },
            .{ .body = "{\"data\":[{\"id\":\"second\"}]}" },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .check_key = .{
        .account = target.account,
        .server = target.server,
        .key = "none",
    } });
    try rig.recorder.expect("key_checked:server/llama:memory_only:1");
    try std.testing.expect(rig.registry.findModel(target.account, "llama/first") != null);
    var saved = try json_store.open(rig.gpa, std.testing.io, rig.registry.catalog.models_path);
    defer if (saved) |*file| file.deinit();
    try std.testing.expect(saved == null);
    try rig.registry.send(&.{ .fetch = target });
    try rig.recorder.expect("fetch_ended:server/llama:1");
    try std.testing.expect(rig.registry.findModel(target.account, "llama/second") != null);
}

test "a server key check lists one server and preserves old credentials through logout" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .store =
        \\{ "server-key/llama": { "api_key": "old-server" },
        \\  "deepseek-api-key": { "api_key": "old-key" },
        \\  "openai-plan": { "access": "a", "refresh": "r", "expires_ms": 4102444800000,
        \\    "account_id": "account" } }
        ,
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
    const account = testing.server;
    try std.testing.expect(rig.registry.firstAuthenticated() == null);

    try rig.registry.send(&.{ .check_key = .{
        .account = account,
        .server = Servers.Name.init("llama").?,
        .key = "none",
    } });
    try rig.recorder.expect("key_checked:server/llama:saved:1");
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
    const saved = file.entry("server/llama").?;
    try std.testing.expectEqualStrings("none", saved.get("api_key").?.string);

    try expectLogout(&rig.registry, &llama);
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(rig.registry.findModel(account, "llama/qwen4") == null);
    var after = (try json_store.open(gpa, io, store_path)).?;
    defer after.deinit();
    try std.testing.expect(after.entry("server/llama") == null);
    const old_server = after.entry("server-key/llama").?;
    try std.testing.expectEqualStrings("old-server", old_server.get("api_key").?.string);
    const old_key = after.entry("deepseek-api-key").?;
    try std.testing.expectEqualStrings("old-key", old_key.get("api_key").?.string);
    const old_login = after.entry("openai-plan").?;
    try std.testing.expectEqualStrings("r", old_login.get("refresh").?.string);
}

test "a server without a key offers none of its saved models" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "server/mlx", "sk-mlx" }},
        .servers = &.{
            .{ .name = "llama", .base_url = "http://a/v1" },
            .{ .name = "mlx", .base_url = "http://b/v1" },
        },
    });
    defer rig.deinit();
    const account = testing.server;
    try rig.registry.catalog.setServer("llama", &.{try Model.init("qwen4")}, .local_and_saved);
    try std.testing.expect(rig.registry.findModel(account, "llama/qwen4") == null);
    try std.testing.expect(!rig.registry.offersModel(account));

    try rig.registry.catalog.setServer("mlx", &.{try Model.init("gemma")}, .local_and_saved);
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
        .keys = &.{.{ "server/llama", "none" }},
        .servers = &.{.{ .name = "llama", .base_url = "http://a/v1" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.server);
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
    try rig.init(gpa, io, &.{ .keys = &.{.{ "server/llama", "none" }} });
    defer rig.deinit();
    const account = testing.server;
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(rig.registry.lacksServers(account));
    try std.testing.expect(!rig.registry.lacksServers(testing.openai));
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
        .{ .body = testing.metadataDocument("deepseek-v4-pro", "responses") },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.deepseek;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-wrong" } });
    try rig.recorder.expect("key_checked:deepseek:failed:ModelListUnauthorized");
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &rig.tmp.?, ".drinky/auth.json");
    try std.testing.expect(try json_store.open(gpa, io, store_path) == null);

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-right" } });
    try rig.recorder.expect("key_checked:deepseek:saved:1");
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
    const entry = file.entry("deepseek").?;
    try std.testing.expectEqualStrings("sk-right", entry.get("api_key").?.string);
}

test "a checked Mistral key and the Nano aliases keep their capabilities after a restart" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .replies = &.{
        .{ .status = .unauthorized },
        .{ .body = nano_list },
        .{ .body = nano_metadata },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.mistral;
    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "wrong" } });
    try rig.recorder.expect("key_checked:mistral:failed:ModelListUnauthorized");
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "checked" } });
    try rig.recorder.expect("key_checked:mistral:saved:2");
    const requests = rig.transport.requests.items;
    try std.testing.expect(std.mem.startsWith(
        u8,
        requests[1],
        "GET https://api.mistral.ai/v1/models\nauthorization: Bearer checked\n",
    ));
    try std.testing.expect(std.mem.startsWith(
        u8,
        requests[2],
        "GET https://models.dev/experimental/v2.0/providers/mistral.json\n",
    ));
    try std.testing.expect(std.mem.find(u8, requests[2], "checked") == null);

    var saved: testing.Rig = undefined;
    try saved.init(gpa, io, &.{
        .home = try testing.tmpHome(&rig.home_buffer, &rig.tmp.?),
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer saved.deinit();
    const target: Target = .{ .account = account };
    try std.testing.expect(saved.registry.holdsKey(&target, "checked"));
    const versioned = saved.registry.findModel(account, "mistral-5-0-nano").?;
    const alias = saved.registry.findModel(account, "mistral-5-nano").?;
    try std.testing.expect(saved.registry.listsAlias(account, &.{
        .requested = alias.name(),
        .served = versioned.name(),
    }));
    try std.testing.expect(saved.registry.listsAlias(account, &.{
        .requested = versioned.name(),
        .served = alias.name(),
    }));
    for ([_]*const Model{ &versioned, &alias }) |model| {
        try std.testing.expect(model.servedName() == null);
        try std.testing.expectEqual(@as(?u64, 1_048_576), model.context_window);
        try std.testing.expectEqual(@as(?u32, 256_000), model.tokens_max);
        try std.testing.expect(model.efforts.eql(.initMany(&.{ .low, .high, .max })));
        try std.testing.expectEqual(core.Provider.Effort.low, model.fold(.medium).?);
        try std.testing.expectEqual(core.Provider.Effort.high, model.fold(.xhigh).?);
        try std.testing.expectEqual(core.Provider.Effort.max, model.fold(.max).?);
    }
    var client: Client = undefined;
    try saved.registry.open(&client, account);
    defer client.deinit();
    var request = providers.testing.empty_request;
    request.model = versioned.name();
    request.effort = versioned.fold(.max);
    gpa.free(try providers.testing.trace(gpa, client.provider(), &request));
    const sent = saved.transport.requests.items[0];
    try std.testing.expect(std.mem.find(u8, sent, "\"model\":\"mistral-5-0-nano\"") != null);
    try std.testing.expect(std.mem.find(u8, sent, "\"effort\":\"max\"") != null);

    try expectLogout(&saved.registry, &target);
    try saved.registry.reloadCredentials();
    try saved.registry.reloadModels();
    try std.testing.expect(!saved.registry.isAuthenticated(account));
    try std.testing.expect(!saved.registry.offersModel(account));
}

const nano_list =
    \\{"data":[
    \\{"id":"mistral-5-nano","aliases":["mistral-5-0-nano"],"max_context_length":1048576,
    \\"capabilities":{"completion_chat":true,"function_calling":true,"reasoning":true}},
    \\{"id":"mistral-5-0-nano","aliases":["mistral-5-nano"],"max_context_length":1048576,
    \\"capabilities":{"completion_chat":true,"function_calling":true,"reasoning":true}}]}
;

const nano_metadata =
    \\{"models":{"mistral-5-nano":{"id":"mistral-5-nano","type":"chat",
    \\"limit":{"context":1048576,"output":256000},"capabilities":{"tools":{"supported":true},
    \\"reasoning":{"supported":true,"effort":["low","high","max"]}},
    \\"api":{"chat-completions":{}}}}}
;

test "Mistral requires chat and tools but no public protocol and prefers exact metadata" {
    const listed =
        \\{"data":[
        \\{"id":"base","aliases":["base","exact","exact","bad name","no-tools"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"fresh","capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"no-tools","capabilities":{"completion_chat":true,"function_calling":false}},
        \\{"id":"no-chat","capabilities":{"completion_chat":false,"function_calling":true}},
        \\{"id":"unstated"},
        \\{"id":"plain","max_context_length":8192,"capabilities":{"completion_chat":true,
        \\"function_calling":true,"reasoning":false}},
        \\{"id":"image","capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"denied","capabilities":{"completion_chat":true,"function_calling":true}}]}
    ;
    const metadata =
        \\{"models":{"base":{"id":"base","type":"chat","limit":{"context":4096},
        \\"capabilities":{"tools":{"supported":true},"reasoning":{"supported":true,
        \\"effort":["low","high","max"]}}},
        \\"exact":{"id":"exact","type":"chat","api":{"responses":{}},
        \\"capabilities":{"tools":{"supported":true},"reasoning":{"supported":true,
        \\"effort":["none","high","unknown"]}}},
        \\"plain":{"id":"plain","type":"chat","limit":{"context":4096},
        \\"capabilities":{"tools":{"supported":true},"reasoning":{"supported":true,
        \\"effort":["high"]}}},
        \\"unstated":{"id":"unstated","type":"chat","api":{"chat-completions":{}},
        \\"capabilities":{"tools":{"supported":true}}},
        \\"image":{"id":"image","type":"image","capabilities":{"tools":{"supported":true}}},
        \\"denied":{"id":"denied","type":"chat","capabilities":{"tools":{"supported":false}}}}}
    ;
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "mistral", "test" }},
        .replies = &.{ .{ .body = listed }, .{ .body = metadata } },
    });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.mistral;
    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    try rig.recorder.expect("fetch_ended:mistral:4");
    const base = rig.registry.findModel(account, "base").?;
    try std.testing.expectEqual(@as(?u64, 4096), base.context_window);
    const exact = rig.registry.findModel(account, "exact").?;
    try std.testing.expect(rig.registry.listsAlias(account, &.{
        .requested = exact.name(),
        .served = base.name(),
    }));
    try std.testing.expect(exact.efforts.eql(.initOne(.high)));
    const fresh = rig.registry.findModel(account, "fresh").?;
    try std.testing.expect(fresh.fold(.high) == null);
    const plain = rig.registry.findModel(account, "plain").?;
    try std.testing.expectEqual(@as(?u64, 8192), plain.context_window);
    try std.testing.expect(plain.fold(.high) == null);
}

test "Mistral keeps direct alias metadata across list permutations and reloads" {
    const capabilities =
        \\"capabilities":{"completion_chat":true,"function_calling":true}}
    ;
    const a =
        \\{"id":"a","aliases":["b","c","indirect"],
    ++ capabilities;
    const b =
        \\{"id":"b","aliases":["a","c"],"max_context_length":8192,
    ++ capabilities;
    const c =
        \\{"id":"c","aliases":["a","b"],"max_context_length":4096,
    ++ capabilities;
    const metadata =
        \\{"models":{"c":{"id":"c","type":"chat","capabilities":{"tools":{"supported":true},
        \\"reasoning":{"supported":true,"effort":["high"]}}}}}
    ;
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "mistral", "test" }},
        .replies = &.{
            .{ .body = "{\"data\":[" ++ a ++ "," ++ b ++ "," ++ c ++ "]}" },
            .{ .body = metadata },
            .{ .body = "{\"data\":[" ++ c ++ "," ++ b ++ "," ++ a ++ "]}" },
            .{ .body = metadata },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.mistral;
    for (0..2) |_| {
        try rig.registry.send(&.{ .fetch = .{ .account = account } });
        try rig.recorder.expect("fetch_ended:mistral:4");
        for ([_]bool{ false, true }) |reload| {
            if (reload) try rig.registry.reloadModels();
            const windows = [_]?u64{ 8192, 8192, 4096 };
            for ([_][]const u8{ "a", "b", "c" }, windows) |name, window| {
                const model = rig.registry.findModel(account, name).?;
                try std.testing.expect(model.efforts.eql(.initOne(.high)));
                try std.testing.expectEqual(window, model.context_window);
            }
            const indirect = rig.registry.findModel(account, "indirect").?;
            try std.testing.expect(indirect.fold(.high) == null);
            try std.testing.expect(indirect.context_window == null);
        }
    }
}

test "an explicit non-chat type rules out a Mistral model even without a public chat entry" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "mistral", "test" }},
        .replies = &.{
            .{ .body = nano_list },
            .{ .body =
            \\{"models":{"mistral-5-nano":{"id":"mistral-5-nano","type":"image"}}}
            },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = testing.mistral } });
    try rig.recorder.expect("fetch_ended:mistral:0");
}

test "Nano replays plain reasoning, a fragmented call and its result through Responses" {
    @setEvalBranchQuota(4096);
    const reasoning = comptime providers.testing.oneLine(
        \\{"id":"rs_1","type":"reasoning","status":"completed","summary":[],
        \\"content":[{"type":"reasoning_text","text":"check file"}]}
    );
    const call = comptime providers.testing.oneLine(
        \\{"id":"fc_1","type":"function_call","status":"completed","call_id":"A1234567z",
        \\"name":"read","arguments":"{\"path\":\"a\"}"}
    );
    const message = comptime providers.testing.oneLine(
        \\{"id":"msg_1","type":"message","status":"completed","role":"assistant",
        \\"content":[{"type":"output_text","text":"All done."}]}
    );
    const done =
        \\data: {"type":"response.output_item.done","output_index":
    ;
    const completed = comptime providers.testing.oneLine(
        \\data: {"type":"response.completed","response":{"status":"completed",
        \\"model":"mistral-5-0-nano","output":[
    );
    const first = comptime providers.testing.oneLine(
        \\data: {"type":"response.output_item.added","output_index":0,
        \\"item":{"id":"rs_1","type":"reasoning","status":"in_progress","summary":[]}}
    ) ++ "\n\n" ++
        \\data: {"type":"response.reasoning_text.delta","item_id":"rs_1","delta":"check"}
        \\
        \\data: {"type":"response.reasoning_text.delta","item_id":"rs_1","delta":" file"}
        \\
        \\
    ++ providers.testing.oneLine(
        \\data: {"type":"response.output_item.added","output_index":1,"item":{"id":"fc_1",
        \\"type":"function_call","call_id":"A1234567z","name":"read","arguments":""}}
    ) ++ "\n\n" ++ providers.testing.oneLine(
        \\data: {"type":"response.function_call_arguments.delta","item_id":"fc_1",
        \\"output_index":1,"delta":"{\"path\":"}
    ) ++ "\n\n" ++ providers.testing.oneLine(
        \\data: {"type":"response.function_call_arguments.delta","item_id":"fc_1",
        \\"output_index":1,"delta":"\"a\"}"}
    ) ++ "\n\n" ++
        done ++ "0,\"item\":" ++ reasoning ++ "}\n\n" ++
        done ++ "1,\"item\":" ++ call ++ "}\n\n" ++
        completed ++ reasoning ++ "," ++ call ++ "]," ++
        "\"usage\":{\"input_tokens\":100,\"input_tokens_details\":{\"cached_tokens\":60}," ++
        "\"output_tokens\":20}}}\n\n";
    const second = comptime
        \\data: {"type":"response.output_item.added","item":{"id":"msg_1","type":"message"}}
        \\
        \\data: {"type":"response.output_text.delta","item_id":"msg_1","delta":"All "}
        \\
        \\data: {"type":"response.output_text.delta","item_id":"msg_1","delta":"done."}
        \\
        \\
    ++ done ++ "0,\"item\":" ++ message ++ "}\n\n" ++
        completed ++ message ++ "],\"usage\":{\"input_tokens\":130,\"output_tokens\":3}}}\n\n";
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "mistral", "test" }},
        .replies = &.{
            .{ .body = nano_list }, .{ .body = nano_metadata },
            .{ .body = first },     .{ .body = second },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.mistral;
    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    try rig.recorder.expect("fetch_ended:mistral:2");
    const model = rig.registry.findModel(account, "mistral-5-nano").?;
    var client: Client = undefined;
    try rig.registry.open(&client, account);
    defer client.deinit();
    var harness: core.testing.Harness = undefined;
    try harness.init(gpa, io, &.{ .offered = &providers.testing.tools });
    defer harness.deinit();
    try harness.session.send(&.{ .configure = .{
        .provider = client.provider(),
        .account = Account.table[account].id,
        .model = model.name(),
        .effort = model.fold(.xhigh),
        .tokens_max = model.tokens_max,
        .system = "System.",
        .variables = &.{},
        .retry = harness.retry,
    } });
    try harness.expect("setup_dropped");
    try harness.expect("context:0");
    const trace = try harness.turn("Read a.");
    try std.testing.expect(std.mem.endsWith(u8, trace, "turn_ended:complete"));
    for ([_][]const u8{
        "reasoning_started\nreasoning:check\nreasoning: file\ntool_call_started:read",
        "tool_call_arguments:{\"path\":\ntool_call_arguments:\"a\"}",
        "usage:40/20/60/0",
        "model_served:mistral-5-nano>mistral-5-0-nano",
        "tool_result:A1234567z:done",
        "text:All \ntext:done.",
        "usage:130/3/0/0",
    }) |line| try std.testing.expect(std.mem.find(u8, trace, line) != null);
    try std.testing.expectEqual(@as(usize, 1), harness.runner.calls.items.len);
    try std.testing.expectEqualStrings("read:{\"path\":\"a\"}", harness.runner.calls.items[0]);
    const requests = rig.transport.requests.items;
    try std.testing.expectEqual(@as(usize, 4), requests.len);
    for (requests[2..]) |request| {
        for ([_][]const u8{
            "POST https://api.mistral.ai/v1/responses\n",
            "authorization: Bearer test\n",
            "accept: text/event-stream\n",
            "\"model\":\"mistral-5-nano\"",
            "\"reasoning\":{\"effort\":\"high\"",
            "\"stream\":true",
            "\"store\":false",
            "\"tools\":[{\"type\":\"function\",\"name\":\"read\"",
            "\"instructions\":\"System.\"",
        }) |part| try std.testing.expect(std.mem.find(u8, request, part) != null);
        try std.testing.expect(std.mem.find(u8, request, "encrypted_content") == null);
    }
    const replay = providers.testing.oneLine(
        \\{"type":"reasoning","id":"rs_1","summary":[],
        \\"content":[{"type":"reasoning_text","text":"check file"}]},
        \\{"type":"function_call","call_id":"A1234567z","name":"read",
        \\"arguments":"{\"path\":\"a\"}"},
        \\{"type":"function_call_output","call_id":"A1234567z","output":"done"}
    );
    try std.testing.expect(std.mem.find(u8, requests[3], replay) != null);
}

test "a DeepSeek key check offers the reasoning levels that DeepSeek states" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = deepseek_list },
        .{ .body = deepseek_metadata },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.deepseek;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-deepseek" } });
    try rig.recorder.expect("key_checked:deepseek:saved:2");
    const pro = rig.registry.findModel(account, "deepseek-v4-pro").?;
    const stated: std.EnumSet(core.Provider.Effort) = .initMany(&.{ .low, .high, .max });
    try std.testing.expect(pro.efforts.eql(stated));
    try std.testing.expectEqual(core.Provider.Effort.max, pro.fold(.max).?);
}

const deepseek_list =
    \\{"object":"list","data":[{"id":"deepseek-flash","object":"model","owned_by":"deepseek",
    \\"name":"DeepSeek-V4.1-Flash","context_window":1048576,"max_output_tokens":393216,
    \\"effort":{"supported_levels":["low","high","max"],"default_level":"high"}},
    \\{"id":"deepseek-v4-pro","object":"model","owned_by":"deepseek","name":"DeepSeek-V4-Pro",
    \\"context_window":1048576,"max_output_tokens":393216,
    \\"effort":{"supported_levels":["low","high","max"],"default_level":"high"}}]}
;

const deepseek_metadata =
    \\{"id":"deepseek","name":"DeepSeek","models":{"deepseek-flash":{"id":"deepseek-flash",
    \\"type":"chat","name":"DeepSeek V4.1 Flash 1017",
    \\"capabilities":{"tools":{"supported":true},"reasoning":{"supported":true,
    \\"effort":["low","high","max"]}},"limit":{"context":1048576,"output":393216},
    \\"api":{"chat-completions":{"base_url":"https://api.deepseek.com"},
    \\"messages":{"base_url":"https://api.deepseek.com/anthropic/v1"},
    \\"responses":{"base_url":"https://api.deepseek.com"}}},
    \\"deepseek-v4-pro":{"id":"deepseek-v4-pro","type":"chat","name":"DeepSeek V4 Pro",
    \\"capabilities":{"tools":{"supported":true},"reasoning":{"supported":true,
    \\"effort":["low","high","max"]}},"limit":{"context":1048576,"output":393216},
    \\"api":{"chat-completions":{"base_url":"https://api.deepseek.com"},
    \\"messages":{"base_url":"https://api.deepseek.com/anthropic/v1"},
    \\"responses":{"base_url":"https://api.deepseek.com"}}}}}
;

test "a document without a chat entry fails the metadata and keeps the saved models" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "deepseek", "sk-deepseek" }},
        .replies = &.{
            .{ .body = deepseek_list },
            .{ .body = deepseek_metadata },
            .{ .body = deepseek_list },
            .{ .body = "{\"id\":\"deepseek\",\"models\":{\"deepseek-v4-pro\":" ++
                "{\"id\":\"deepseek-v4-pro\",\"kind\":\"chat\"}}}" },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.deepseek;

    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    try rig.recorder.expect("fetch_ended:deepseek:2");
    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    try rig.recorder.expect("fetch_ended:deepseek:2:metadata:BadMetadata");
    const pro = rig.registry.findModel(account, "deepseek-v4-pro").?;
    try std.testing.expectEqual(core.Provider.Effort.max, pro.fold(.max).?);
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
    const account = testing.deepseek;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-right" } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("key_checked:deepseek:failed:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expect(!rig.registry.isAuthenticated(account));
    try std.testing.expect(!rig.registry.offersModel(account));
}

test "an OpenRouter key check asks for the key and then takes the OpenRouter list" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"data\":{\"label\":\"sk-or-v1-x\"}}" },
        .{ .body = "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\"," ++
            "\"context_length\":1050000,\"supported_parameters\":[\"tools\"]}]}" },
    } });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{
        .check_key = .{ .account = testing.openrouter, .key = "sk-or-v1-x" },
    });
    try rig.recorder.expect("key_checked:openrouter:saved:1");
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

test "an OpenRouter key check saves a verified key after a failed list but not after a cancel" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"data\":{\"label\":\"sk-or-v1-x\"}}" },
        .{ .stall = &stall },
        .{ .body = "{\"data\":{\"label\":\"sk-or-v1-x\"}}" },
        .{ .status = .internal_server_error },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.openrouter;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-or-v1-x" } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("key_checked:openrouter:failed:Canceled");
    try std.testing.expect(!rig.registry.isAuthenticated(account));

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "sk-or-v1-x" } });
    try rig.recorder.expect("key_checked:openrouter:saved:0:ModelListRequestFailed");
    try std.testing.expect(rig.registry.holdsKey(&.{ .account = account }, "sk-or-v1-x"));
}

test "OpenRouter uses the saved key to read credits before the reply stops" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, std.testing.io, &.{
        .keys = &.{.{ "openrouter", "sk-or" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = "{\"data\":{\"total_credits\":10,\"total_usage\":2.5}}" },
        },
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.openrouter);
    defer client.deinit();
    const reply = try providers.testing.trace(
        gpa,
        client.provider(),
        &providers.testing.empty_request,
    );
    defer gpa.free(reply);
    try std.testing.expect(std.mem.endsWith(u8, reply, "credits:10/2.5\nstopped:complete|\n"));
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[1],
        "GET https://openrouter.ai/api/v1/credits\nauthorization: Bearer sk-or\n",
    ));
}

test "a Thinking Machines key check keeps the window of the capabilities and fills the rest" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{
        .{ .body = "{\"supported_models\":[{\"model_name\":\"thinkingmachines/Inkling\"," ++
            "\"max_context_length\":65536,\"sampleable\":true}]}" },
        .{ .body = "{\"models\":{\"thinkingmachines/Inkling\":{" ++
            "\"id\":\"thinkingmachines/Inkling\",\"type\":\"chat\",\"capabilities\":{" ++
            "\"tools\":{\"supported\":true}," ++
            "\"reasoning\":{\"supported\":true,\"effort\":[\"low\",\"max\"]}}," ++
            "\"limit\":{\"context\":1,\"output\":32768},\"api\":{\"messages\":{}}}}}" },
    } });
    defer rig.deinit();
    try rig.registry.start();
    const account = testing.thinkingmachines;

    try rig.registry.send(&.{ .check_key = .{ .account = account, .key = "tml-right" } });
    try rig.recorder.expect("key_checked:thinkingmachines:saved:1");
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[0],
        "GET https://tinker.thinkingmachines.dev/services/tinker-prod/api/v1/" ++
            "get_server_capabilities\naccept: application/json\nx-api-key: tml-right\n",
    ));
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[1],
        "GET https://models.dev/experimental/v2.0/providers/thinkingmachines.json\n",
    ));
    const model = rig.registry.findModel(account, "thinkingmachines/Inkling").?;
    try std.testing.expectEqual(@as(?u64, 65_536), model.context_window);
    try std.testing.expectEqual(@as(?u32, 32_768), model.tokens_max);
    try std.testing.expectEqual(Model.Thinking.supported, model.thinking);
    const stated: std.EnumSet(core.Provider.Effort) = .initMany(&.{ .low, .max });
    try std.testing.expect(model.efforts.eql(stated));
}

test "a key reload adopts the key of another instance, and a stored key prefers the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .keys = &.{.{ "deepseek", "sk-old" }} });
    defer rig.deinit();
    const account = testing.deepseek;
    try rig.seed(account, &.{"deepseek-v4-pro"});
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);

    try std.testing.expect(!try rig.registry.reloadKey(&.{ .account = account }));
    try testing.saveKeys(gpa, io, home, &.{.{ "deepseek", "sk-new" }});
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
    const plan: Target = .{ .account = testing.anthropic_claude };
    try std.testing.expect(try rig.registry.storedKey(&plan, gpa) == null);
}

test "a key reload after a late 401 keeps the replacement model list until sign-out" {
    try expectLateKeyReload(.saved);
}

test "a key reload after a late 401 ignores the old model list until a fresh fetch" {
    try expectLateKeyReload(.busy);
}

fn expectLateKeyReload(cache: enum { saved, busy }) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    const servers = [_]Servers.Server{.{ .name = "llama", .base_url = "http://studio/v1" }};
    const list: providers.testing.FakeTransport.Reply = .{
        .body = "{\"data\":[{\"id\":\"new-only\"}]}",
    };
    const metadata: providers.testing.FakeTransport.Reply = .{
        .body = testing.metadataDocument("new-only", "responses"),
    };
    inline for (.{ testing.deepseek, testing.server }) |account| {
        const server = account == testing.server;
        const id = if (server) "server/llama" else Account.table[account].id;
        const target: Target = .{
            .account = account,
            .server = if (server) Servers.Name.init("llama").? else null,
        };
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        const late: providers.testing.FakeTransport.Reply = .{
            .status = .unauthorized,
            .hold = &hold,
        };
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .keys = &.{ .{ id, "old-key" }, .{ "openai", "kept-key" } },
            .servers = &servers,
            .replies = if (server) &.{ late, list } else &.{ late, metadata, list, metadata },
        });
        defer rig.deinit();
        defer hold.released.set(io);
        try rig.seed(testing.openai, &.{"kept"});
        if (server) {
            try rig.registry.catalog.setServer(
                "llama",
                &.{try Model.init("old-only")},
                .local_and_saved,
            );
        } else {
            try rig.seed(account, &.{"old-only"});
        }
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = target });
        try hold.reached.wait(io);

        var home_buffer: [128]u8 = undefined;
        const home = try testing.tmpHome(&home_buffer, &rig.tmp.?);
        var other: testing.Rig = undefined;
        try other.init(gpa, clock.io(), &.{
            .home = home,
            .servers = &servers,
            .timeouts = .initFill(.{ .connect_ms = 0 }),
            .replies = &.{ list, metadata },
        });
        defer other.deinit();
        try other.registry.start();
        {
            const lock_path = ".drinky/models.json.lock";
            const held = if (cache == .busy)
                try rig.tmp.?.dir.createFile(io, lock_path, .{ .lock = .exclusive })
            else
                null;
            defer if (held) |file| file.close(io);
            try other.registry.send(&.{ .check_key = .{
                .account = account,
                .server = target.server,
                .key = "new-key",
            } });
            try other.recorder.expect(if (cache == .busy)
                "key_checked:" ++ id ++ ":saved:1:save:StoreBusy"
            else
                "key_checked:" ++ id ++ ":saved:1");
        }

        hold.released.set(io);
        try rig.recorder.expect("fetch_ended:" ++ id ++ ":1:ModelListUnauthorized");
        try std.testing.expect(try rig.registry.reloadKey(&target));
        try std.testing.expect(rig.registry.holdsKey(&target, "new-key"));
        try std.testing.expect(!rig.registry.offersModel(account));
        try std.testing.expect(rig.registry.findModel(testing.openai, "kept") != null);

        var reopened: testing.Rig = undefined;
        try reopened.init(gpa, io, &.{ .home = home, .servers = &servers });
        defer reopened.deinit();
        const prefix = if (server) "llama/" else "";
        const saved = if (cache == .busy) prefix ++ "old-only" else prefix ++ "new-only";
        try std.testing.expect(reopened.registry.findModel(account, saved) != null);
        try std.testing.expect(reopened.registry.findModel(testing.openai, "kept") != null);

        if (cache == .busy) {
            try rig.registry.reloadModels();
            try std.testing.expect(!rig.registry.offersModel(account));
            try rig.registry.send(&.{ .fetch = target });
            try rig.recorder.expect("fetch_ended:" ++ id ++ ":1");
            try std.testing.expect(rig.registry.findModel(account, prefix ++ "new-only") != null);
            try expectLogout(&rig.registry, &target);
        } else try expectLogout(&reopened.registry, &target);
        try rig.registry.reloadModels();
        try std.testing.expect(!rig.registry.offersModel(account));
        var file = (try json_store.open(gpa, io, rig.registry.catalog.models_path)).?;
        defer file.deinit();
        try std.testing.expect(try file.checkedEntry(id) == null);
    }
}

test "a reload takes new sign-ins and model lists, keeps a held key, and resets a load error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var home_buffer: [128]u8 = undefined;
    const home = try testing.tmpHome(&home_buffer, &tmp);
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{ .home = home, .keys = &.{.{ "openai", "sk-mine" }} });
    defer rig.deinit();

    var other: testing.Rig = undefined;
    try other.init(gpa, io, &.{ .home = home, .keys = &.{
        .{ "openai", "sk-other" },
        .{ "deepseek", "sk-deepseek" },
    } });
    defer other.deinit();
    try other.seed(testing.deepseek, &.{"deepseek-v4-pro"});
    var path_buffer: [160]u8 = undefined;
    const store_path = try testing.tmpPath(&path_buffer, &tmp, ".drinky/auth.json");
    try json_store.save(gpa, io, &.{ .path = store_path, .key = "xai-grok" }, .{
        .access = "a",
        .refresh = "r",
        .expires_ms = 4102444800000,
    }, .{});
    try json_store.save(gpa, io, &.{ .path = store_path, .key = "anthropic" }, .{
        .key = "malformed",
    }, .{});

    try rig.registry.reloadCredentials();
    try std.testing.expect(rig.registry.isAuthenticated(testing.deepseek));
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_grok));
    const mine: Target = .{ .account = testing.openai };
    try std.testing.expect(rig.registry.holdsKey(&mine, "sk-mine"));
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic));
    try std.testing.expectEqual(
        @as(?oauth.store.Error, error.BadCredentials),
        rig.registry.loadError(testing.anthropic),
    );
    try testing.saveKeys(gpa, io, home, &.{.{ "anthropic", "sk-ant" }});
    try rig.registry.reloadCredentials();
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic));
    try std.testing.expect(rig.registry.loadError(testing.anthropic) == null);

    try std.testing.expect(!rig.registry.offersModel(testing.deepseek));
    try rig.registry.reloadModels();
    const listed = rig.registry.findModel(testing.deepseek, "deepseek-v4-pro");
    try std.testing.expect(listed != null);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a locked model list blocks the save and removal but not the fetch or logout" {
    const gpa = std.testing.allocator;
    var clock: core.testing.ClockIo = undefined;
    clock.init(gpa);
    defer clock.deinit();
    const io = clock.io();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"gpt-5.6-sol\"}]}" },
            .{ .body = testing.metadataDocument("gpt-5.6-sol", "responses") },
        },
        .timeouts = .initFill(.{ .connect_ms = 0, .idle_ms = 0 }),
    });
    defer rig.deinit();
    const target: Target = .{ .account = testing.openai };
    try rig.seed(target.account, &.{"old"});
    const lock_path = ".drinky/models.json.lock";
    const held = try rig.tmp.?.dir.createFile(io, lock_path, .{ .lock = .exclusive });
    defer held.close(io);
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = target });
    try rig.recorder.expect("fetch_ended:openai:1:save:StoreBusy");
    try rig.registry.reloadModels();
    try std.testing.expect(rig.registry.findModel(target.account, "gpt-5.6-sol") != null);

    const removal = (try rig.registry.startLogout(&target)).?;
    try std.testing.expectEqual(error.StoreBusy, removal.models_remove_error.?);
    try rig.registry.reloadCredentials();
    try rig.registry.reloadModels();
    try std.testing.expect(!rig.registry.signedIn(&target));
    try std.testing.expect(!rig.registry.offersModel(target.account));
}

test "an expired window ends both parts of a fetch without a request" {
    const gpa = std.testing.allocator;
    var clock: core.testing.StepClock = undefined;
    clock.init(gpa, std.time.ms_per_hour);
    defer clock.deinit();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, clock.io(), &.{ .keys = &.{
        .{ "anthropic", "sk-ant" },
        .{ "openai", "sk-openai" },
    } });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic } });
    try rig.recorder.expect("fetch_ended:anthropic:0:Timeout:metadata:Timeout");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai } });
    try rig.recorder.expect("fetch_ended:openai:0:Timeout:metadata:Timeout");
    try std.testing.expect(!rig.registry.offersModel(testing.anthropic));
    try std.testing.expect(!rig.registry.offersModel(testing.openai));
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a model fetch times out before another client finishes a rejected refresh" {
    try expectFetchDeadline(.stalled);
}

test "a final model list 401 keeps its result at the fetch deadline during another refresh" {
    try expectFetchDeadline(.rejected);
}

fn expectFetchDeadline(outcome: enum { stalled, rejected }) !void {
    const Deadline = struct {
        clock: core.testing.StepClock,
        expire: std.Io.Event,
        grant: providers.testing.FakeTransport.Hold,
        credential_lock: *const u32,

        const connect_ms = 1000;

        fn from(userdata: ?*anyopaque) *@This() {
            const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
            const clock: *core.testing.StepClock = @alignCast(@fieldParentPtr(
                "threaded",
                threaded,
            ));
            return @fieldParentPtr("clock", clock);
        }

        fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            const self = from(userdata);
            if (timeout.duration.raw.toMilliseconds() < connect_ms)
                return self.expire.wait(self.clock.io());
            var never: std.Io.Event = .unset;
            return never.wait(self.clock.io());
        }

        fn wait(
            userdata: ?*anyopaque,
            ptr: *const u32,
            expected: u32,
            timeout: std.Io.Timeout,
        ) std.Io.Cancelable!void {
            const self = from(userdata);
            if (ptr == self.credential_lock) {
                if (timeout.toTimestamp(self.clock.io())) |end| {
                    self.clock.now_ns = end.raw.nanoseconds;
                    return;
                }
                self.finishGrant();
            }
            const backend = self.clock.threaded.io();
            return backend.vtable.futexWait(userdata, ptr, expected, timeout);
        }

        fn finishGrant(self: *@This()) void {
            self.clock.now_ns = 1800 * std.time.ns_per_ms;
            self.grant.released.set(self.clock.io());
        }
    };
    var deadline: Deadline = undefined;
    deadline.expire = .unset;
    deadline.clock.init(std.testing.allocator, 2);
    defer deadline.clock.deinit();
    deadline.clock.vtable.sleep = Deadline.sleep;
    const io = deadline.clock.io();
    deadline.grant = .{ .io = io };
    var list: providers.testing.FakeTransport.Stall = .{ .io = io };
    var retry: providers.testing.FakeTransport.Hold = .{ .io = io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .status = .unauthorized },
        switch (outcome) {
            .stalled => .{ .stall = &list },
            .rejected => .{ .status = .unauthorized, .hold = &retry },
        },
        .{ .status = .unauthorized },
        .{
            .hold = &deadline.grant,
            .status = .bad_request,
            .body = "{\"error\":\"invalid_grant\"}",
        },
    };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, io, &.{
        .store = testing.planStore("first"),
        .timeouts = .initFill(.{ .connect_ms = Deadline.connect_ms }),
        .replies = if (outcome == .stalled) replies[1..] else &replies,
    });
    defer rig.deinit();
    defer retry.released.set(io);
    if (outcome == .rejected) try testing.writeStore(io, &rig.tmp.?, testing.planStore("second"));
    const account = testing.openai_codex;
    const permit = &rig.registry.slots[account].login.codex.permit;
    deadline.credential_lock = &permit.cond.epoch.raw;
    deadline.clock.vtable.futexWait = Deadline.wait;
    var client: Client = undefined;
    try rig.registry.open(&client, account);
    defer client.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    switch (outcome) {
        .stalled => try list.reached.wait(io),
        .rejected => try retry.reached.wait(io),
    }
    deadline.clock.step_ns = 0;
    deadline.clock.now_ns = 900 * std.time.ns_per_ms;
    var request = try io.concurrent(core.Provider.open, .{
        client.provider(), &providers.testing.empty_request,
    });
    defer request.cancel(io) catch {};
    defer deadline.grant.released.set(io);
    try deadline.grant.reached.wait(io);
    switch (outcome) {
        .stalled => {
            deadline.clock.now_ns = Deadline.connect_ms * std.time.ns_per_ms;
            deadline.expire.set(io);
            try rig.recorder.expect("fetch_ended:openai-codex:0:Timeout:metadata:Timeout");
            try std.testing.expect(list.canceled);
        },
        .rejected => {
            deadline.clock.now_ns = 950 * std.time.ns_per_ms;
            retry.released.set(io);
            try rig.recorder.expect("fetch_ended:openai-codex:0:ModelListUnauthorized");
            const end_ms = std.Io.Clock.awake.now(io).toMilliseconds();
            try std.testing.expectEqual(Deadline.connect_ms, end_ms);
        },
    }
    try std.testing.expect(!deadline.grant.released.isSet());
    deadline.finishGrant();
    try request.await(io);
    defer client.provider().close();
    try std.testing.expectEqual(.sign_in_required, (try client.provider().next()).?.failed.reason);
}

test "a cancel ends a model fetch that starts before or during a client refresh" {
    const io = std.testing.io;
    var list: providers.testing.FakeTransport.Stall = .{ .io = io };
    var grant: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, io, &.{
        .store = testing.planStore("first"),
        .timeouts = .initFill(.{ .connect_ms = 0 }),
        .replies = &.{ .{ .stall = &list }, .{ .status = .unauthorized }, .{ .stall = &grant } },
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.openai_codex);
    defer client.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_codex } });
    try list.reached.wait(io);
    var refresh_request = try io.concurrent(core.Provider.open, .{
        client.provider(), &providers.testing.empty_request,
    });
    defer refresh_request.cancel(io) catch {};
    try grant.reached.wait(io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("fetch_ended:openai-codex:0:Canceled");
    try std.testing.expect(list.canceled);

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_codex } });
    try rig.registry.send(&.cancel);
    try core.timeout.run(io, 5_000, @TypeOf(rig.recorder).expect, .{
        &rig.recorder, "fetch_ended:openai-codex:0:Canceled",
    }, null);
    try std.testing.expectError(error.Canceled, refresh_request.cancel(io));
    try std.testing.expect(grant.canceled);
}

test "a canceled list ends the fetch before the metadata request" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "anthropic", "sk-ant" }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("fetch_ended:anthropic:0:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
}

test "a 401 for a key or Console keeps the saved models and still requests metadata" {
    inline for (.{ testing.anthropic, testing.anthropic_console }) |account| {
        const id = Account.table[account].id;
        var rig: testing.Rig = undefined;
        try rig.init(std.testing.allocator, std.testing.io, &.{
            .keys = &.{.{ id, "sk-ant" }},
            .replies = &.{
                .{ .status = .unauthorized },
                .{ .status = .service_unavailable },
            },
        });
        defer rig.deinit();
        try rig.seed(account, &.{"claude-fable-5"});
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = .{ .account = account } });
        try rig.recorder.expect("fetch_ended:" ++ id ++
            ":1:ModelListUnauthorized:metadata:MetadataRequestFailed");
        try std.testing.expect(rig.registry.isAuthenticated(account));
    }
}

test "a refused list still asks for the metadata of the provider" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "anthropic", "sk-ant" }},
        .replies = &.{
            .{ .fail = error.ConnectionRefused },
            .{ .status = .internal_server_error },
        },
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic } });
    try rig.recorder.expect(
        "fetch_ended:anthropic:0:ConnectionRefused:metadata:MetadataRequestFailed",
    );
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[1],
        "GET https://models.dev/experimental/v2.0/providers/anthropic.json\n",
    ));
}

test "OpenRouter fetches its public list after a key change and asks for no metadata" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "openrouter", "sk-or" }},
        .replies = &.{
            .{ .status = .internal_server_error },
            .{ .body = "{\"data\":[{\"id\":\"openai/gpt-5.6-sol\"," ++
                "\"context_length\":1050000,\"supported_parameters\":[\"tools\"]}]}" },
        },
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openrouter } });
    try rig.recorder.expect("fetch_ended:openrouter:0:ModelListRequestFailed");
    try testing.writeStore(std.testing.io, &rig.tmp.?,
        \\{"openrouter":{"api_key":"replacement"}}
    );
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openrouter } });
    try rig.recorder.expect("fetch_ended:openrouter:1");
    try std.testing.expect(
        rig.registry.findModel(
            testing.openrouter,
            "openai/gpt-5.6-sol",
        ) != null,
    );
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "a command without its account or its sign-in is refused" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "xai", "xai-key" }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic } });
    try rig.recorder.expect("refused:anthropic:fetch:signed_out");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai_codex } });
    try rig.recorder.expect("refused:openai-codex:fetch:signed_out");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openrouter } });
    try rig.recorder.expect("refused:openrouter:fetch:signed_out");
    try rig.registry.send(&.{ .fetch = .{
        .account = testing.server,
        .server = Servers.Name.init("llama").?,
    } });
    try rig.recorder.expect("refused:server/llama:fetch:signed_out");
    try rig.registry.send(&.{ .login = testing.xai });
    try rig.recorder.expect("refused:xai:login:no_login");
    try rig.registry.send(&.{ .logout = testing.xai });
    try rig.recorder.expect("refused:xai:logout:no_revocation");
    try rig.registry.send(&.{ .logout = testing.openai_chatgpt });
    try rig.recorder.expect("refused:openai-chatgpt:logout:signed_out");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai_grok, .key = "xai" } });
    try rig.recorder.expect("refused:xai-grok:check:no_key");
    try rig.registry.send(&.{ .paste = "code=a&state=b" });
    try rig.recorder.expect("paste_refused:not_waiting");
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a renewal that detects a sign-out ends the fetch with NotAuthenticated" {
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, io, &.{ .store =
        \\{"anthropic-claude":{"access":"old","refresh":"stored","expires_ms":0}}
    });
    defer rig.deinit();
    try testing.writeStore(io, &rig.tmp.?, "{}");
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.anthropic_claude } });
    try rig.recorder.expect("fetch_ended:anthropic-claude:0:NotAuthenticated");
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a fetch runs as a child task that a cancel ends, and a command meanwhile is refused" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    try rig.registry.start();

    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai } });
    try stall.reached.wait(std.testing.io);
    try rig.registry.send(&.{ .login = testing.anthropic_claude });
    try rig.recorder.expect("refused:anthropic-claude:login:busy");
    try rig.registry.send(&.{ .logout = testing.openai_chatgpt });
    try rig.recorder.expect("refused:openai-chatgpt:logout:busy");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai } });
    try rig.recorder.expect("refused:openai:fetch:busy");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai, .key = "xai" } });
    try rig.recorder.expect("refused:xai:check:busy");
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("fetch_ended:openai:0:Canceled");
    try std.testing.expect(stall.canceled);
    try std.testing.expect(!rig.registry.offersModel(testing.openai));
}

test "a failure to start the logout worker, timer or request leaves revocation unavailable" {
    const gpa = std.testing.allocator;
    for (1..4) |limit| {
        var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(limit) });
        defer threaded.deinit();
        var rig: testing.Rig = undefined;
        try rig.init(gpa, threaded.io(), &.{
            .store = testing.ChatGpt.saved(.{ .generation = "old" }),
        });
        defer rig.deinit();
        if (limit == 1) try rig.tmp.?.dir.writeFile(threaded.io(), .{
            .sub_path = ".drinky/models.json",
            .data = "not json",
        });
        try rig.registry.start();
        try rig.registry.send(&.{ .logout = testing.openai_chatgpt });
        try rig.recorder.expect(if (limit == 1)
            "logout_ended:openai-chatgpt:removed:unavailable:CorruptStore"
        else
            "logout_ended:openai-chatgpt:removed:unavailable");
        try rig.registry.reloadCredentials();
        try std.testing.expect(!rig.registry.isAuthenticated(testing.openai_chatgpt));
        try std.testing.expectEqual(0, rig.transport.requests.items.len);
    }
}

test "a worker startup failure ends the operation" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(1) });
    defer threaded.deinit();
    var rig: testing.Rig = undefined;
    try rig.init(gpa, threaded.io(), &.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai } });
    try rig.recorder.expect("fetch_ended:openai:0:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .login = testing.anthropic_claude });
    try rig.recorder.expect("login_ended:anthropic-claude:failed:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .check_key = .{ .account = testing.xai, .key = "xai" } });
    try rig.recorder.expect("key_checked:xai:failed:ConcurrencyUnavailable");
    try rig.registry.send(&.{ .fetch = .{ .account = testing.openai } });
    try rig.recorder.expect("fetch_ended:openai:0:ConcurrencyUnavailable");
}

const token_body = "{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expires_in\":3600}";

fn callbackUrl(rig: *testing.Rig, comptime account: usize) ![]u8 {
    const id = Account.table[account].id;
    const shown = try rig.recorder.next();
    errdefer rig.gpa.free(shown);
    try std.testing.expect(std.mem.startsWith(u8, shown, "authorization:" ++ id ++ ":https://"));
    try rig.recorder.expect("browser_launch_failed:" ++ id);
    return shown;
}

fn parameter(url: []const u8, comptime name: []const u8) []const u8 {
    const prefix = name ++ "=";
    const offset = std.mem.find(u8, url, prefix).? + prefix.len;
    return url[offset .. std.mem.findScalarPos(u8, url, offset, '&') orelse url.len];
}

fn pasteRedirect(rig: *testing.Rig, comptime account: usize) !void {
    const url = try callbackUrl(rig, account);
    defer rig.gpa.free(url);
    var line_buffer: [256]u8 = undefined;
    const line = try std.mem.print(
        &line_buffer,
        "http://localhost:{d}/callback?code=abc&state={s}",
        .{ callbackPort(&Account.table[account]).?, parameter(url, "state") },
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

    try rig.registry.send(&.{ .login = testing.anthropic_claude });
    try pasteRedirect(&rig, testing.anthropic_claude);
    try rig.recorder.expect("paste_replayed");
    try rig.recorder.expect("login_ended:anthropic-claude:saved");
    try std.testing.expect(rig.registry.isAuthenticated(testing.anthropic_claude));
    try std.testing.expect(
        std.mem.find(u8, rig.transport.requests.items[0], "\"code\":\"abc\"") != null,
    );
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
}

test "a pasted ChatGPT callback accepts escaped field names and values" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{ .replies = &.{.{ .body = "{}" }} });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .login = testing.openai_chatgpt });
    const url = try callbackUrl(&rig, testing.openai_chatgpt);
    defer rig.gpa.free(url);
    try pasteChatGpt(&rig, url);
    try rig.recorder.expect("login_ended:openai-chatgpt:failed:AuthorizationDenied");
    const request = rig.transport.requests.items[0];
    try std.testing.expect(std.mem.find(u8, request, "&code=a%2Bb&") != null);
}

fn pasteChatGpt(rig: *testing.Rig, url: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const line = try std.mem.print(
        &buffer,
        "http://127.0.0.1:1455/auth/callback?st%61te={s}&c%6Fde=a%2Bb&client%5Fid=issued",
        .{parameter(url, "state")},
    );
    try rig.registry.send(&.{ .paste = line });
    try rig.recorder.expect("paste_replayed");
}

test "a paste that the listener refuses keeps the sign-in waiting until a cancel" {
    var rig: testing.Rig = undefined;
    try rig.init(std.testing.allocator, std.testing.io, &.{});
    defer rig.deinit();
    rig.loopback.refuses = true;
    try rig.registry.start();

    try rig.registry.send(&.{ .login = testing.anthropic_claude });
    try pasteRedirect(&rig, testing.anthropic_claude);
    try rig.recorder.expect("paste_refused:replay_failed:ConnectionRefused");
    try rig.registry.send(&.cancel);
    try rig.recorder.expect("login_ended:anthropic-claude:failed:Canceled");
    try std.testing.expect(!rig.registry.isAuthenticated(testing.anthropic_claude));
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

    try rig.registry.send(&.{ .login = testing.xai_grok });
    try rig.recorder.expect(
        "authorization:xai-grok:https://auth.x.ai/activate?user_code=ABCD-EFGH",
    );
    try rig.recorder.expect("browser_launch_failed:xai-grok");
    try rig.recorder.expect("login_ended:xai-grok:saved");
    try std.testing.expect(rig.registry.isAuthenticated(testing.xai_grok));
    try std.testing.expectEqualSlices(u64, &.{ 5_000, 5_000 }, clock.slept());
    try std.testing.expectEqual(@as(usize, 3), rig.transport.requests.items.len);
}

test "a copy of each event owns its bytes, and a failed copy leaks nothing" {
    const events = [_]Event{
        .{ .authorization = .{
            .account = 0,
            .url = "https://example.invalid/authorize",
            .code = "ABCD-1234",
        } },
        .{ .authorization = .{ .account = 0, .url = "u", .code = null } },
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
    defer token.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(expected, token.value);
}

const rotation =
    \\{"access_token":"access-new","refresh_token":"new+grant","expires_in":3600,
    \\ "scope":"chatgpt.tokens.use.direct offline_access"}
;

test "ChatGPT renews through the issued client, saves the replacement and reports head quota" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .store = testing.ChatGpt.saved(.{ .generation = "a+b&c" }),
        .replies = &.{
            .{ .status = .unauthorized },
            .{ .body = rotation },
            .{ .body = providers.testing.reply_stream, .headers = &.{
                .{ .name = "x-codex-primary-used-percent", .value = "23" },
                .{ .name = "x-codex-primary-window-minutes", .value = "300" },
            } },
        },
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.openai_chatgpt);
    defer client.deinit();
    const trace = try providers.testing.trace(
        gpa,
        client.provider(),
        &providers.testing.empty_request,
    );
    defer gpa.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "quota:23/300m") != null);
    try std.testing.expect(std.mem.find(u8, trace, "stopped:complete") != null);
    const requests = rig.transport.requests.items;
    try std.testing.expectEqual(3, requests.len);
    try std.testing.expectEqualStrings(
        "POST https://auth.openai.com/api/accounts/oauth/token\n" ++
            "content-type: application/x-www-form-urlencoded\n\n" ++
            "grant_type=refresh_token&client_id=issued&refresh_token=refresh-a%2Bb%26c" ++
            "&resource=https%3A%2F%2Fapi.openai.com%2Fv1",
        requests[1],
    );
    const bearer = "authorization: Bearer access-new";
    try std.testing.expect(std.mem.find(u8, requests[2], bearer) != null);
    var file = (try json_store.open(gpa, io, rig.registry.auth_path)).?;
    defer file.deinit();
    const saved = file.entry("openai-chatgpt").?;
    try std.testing.expectEqualStrings("new+grant", saved.get("refresh").?.string);
    try std.testing.expectEqualStrings("issued", saved.get("client_id").?.string);
    try std.testing.expectEqualStrings("subject", saved.get("subject").?.string);
    try std.testing.expectEqualStrings(
        "chatgpt.tokens.use.direct offline_access",
        saved.get("scope").?.string,
    );
}

const invalid_user: providers.testing.FakeTransport.Reply = .{
    .status = .unauthorized,
    .headers = &.{.{ .name = "x-request-id", .value = "original" }},
    .body =
    \\{"error":{"code":"subscription_sharing_invalid_user","message":"User invalid."}}
    ,
};

const invalid_user_detail = "401 Unauthorized: User invalid. " ++
    "[code: subscription_sharing_invalid_user, request ID: original]\n";

test "ChatGPT keeps the 401 details and the grant when the client configuration fails" {
    const gpa = std.testing.allocator;
    const account = testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, std.testing.io, &.{
        .store = testing.ChatGpt.saved(.{ .generation = "old" }),
        .replies = &.{
            invalid_user,
            .{ .status = .bad_request, .body =
            \\{"error":"invalid_client","error_description":"secret"}
            },
            .{ .body = rotation },
        },
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, account);
    defer client.deinit();
    const trace = try providers.testing.trace(
        gpa,
        client.provider(),
        &providers.testing.empty_request,
    );
    defer gpa.free(trace);
    try std.testing.expectEqualStrings(
        "failed:client_configuration|-|" ++ invalid_user_detail,
        trace,
    );
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try expectToken("access-new", rig.registry.credential(&.{ .account = account }).?);
}

test "ChatGPT keeps the 401 details for sign-in after a rejected renewal" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, std.testing.io, &.{
        .store = testing.ChatGpt.saved(.{ .generation = "old" }),
        .replies = &.{
            invalid_user,
            .{
                .status = .bad_request,
                .headers = &.{.{ .name = "x-request-id", .value = "renewal" }},
                .body =
                \\{"error":"invalid_grant","error_description":"secret"}
                ,
            },
        },
    });
    defer rig.deinit();
    var client: Client = undefined;
    try rig.registry.open(&client, testing.openai_chatgpt);
    defer client.deinit();
    const trace = try providers.testing.trace(
        gpa,
        client.provider(),
        &providers.testing.empty_request,
    );
    defer gpa.free(trace);
    try std.testing.expectEqualStrings("failed:sign_in_required|-|" ++ invalid_user_detail, trace);
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
}

test "a rejected ChatGPT grant stops requests until a saved replacement" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const target: Target = .{ .account = testing.openai_chatgpt };
    for ([_]providers.testing.FakeTransport.Reply{
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_refresh_token\"}" },
        .{ .status = .unauthorized, .body = "{\"error\":{\"code\":\"token_expired\"}}" },
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        .{ .body = "{\"access_token\":\"another\",\"scope\":\"openid\"}" },
    }) |denied| {
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store = testing.ChatGpt.saved(.{ .generation = "old" }),
            .replies = &.{denied},
        });
        defer rig.deinit();
        const held = rig.registry.credential(&target).?;
        const attempted = (try held.token(gpa)).?;
        defer attempted.deinit(gpa);
        try std.testing.expectError(error.Rejected, held.renew(&attempted));
        try std.testing.expectError(error.Rejected, held.token(gpa));
        const replacement = testing.ChatGpt.saved(.{ .client = "b", .generation = "new" });
        try testing.writeStore(io, &rig.tmp.?, replacement);
        try expectToken("access-new", held);
        try std.testing.expectEqual(1, rig.transport.requests.items.len);
    }
}

test "a ChatGPT fetch publishes only for the login that made the successful request" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const account = testing.openai_chatgpt;
    const target: Target = .{ .account = account };
    const list = "{\"models\":[{\"slug\":\"late\",\"visibility\":\"list\"}]}";
    const metadata: providers.testing.FakeTransport.Reply = .{
        .body = testing.metadataDocument("late", "responses"),
    };
    const Change = enum { client, subject, rotation, retry };
    for (std.enums.values(Change)) |change| {
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        var rig: testing.Rig = undefined;
        try rig.init(gpa, io, &.{
            .store = testing.ChatGpt.saved(.{ .generation = "old" }),
            .timeouts = .initFill(.{ .connect_ms = 0 }),
            .replies = if (change == .retry) &.{
                .{ .status = .unauthorized, .hold = &hold }, .{ .body = list }, metadata,
            } else &.{ .{ .body = list, .hold = &hold }, metadata },
        });
        defer rig.deinit();
        defer hold.released.set(io);
        const held = rig.registry.credential(&target).?;
        const attempted = (try held.token(gpa)).?;
        defer attempted.deinit(gpa);
        try rig.registry.start();
        try rig.registry.send(&.{ .fetch = target });
        try hold.reached.wait(io);
        try testing.writeStore(io, &rig.tmp.?, switch (change) {
            .client, .retry => testing.ChatGpt.saved(.{ .client = "b", .generation = "new" }),
            .subject => testing.ChatGpt.saved(.{ .subject = "b", .generation = "new" }),
            .rotation => testing.ChatGpt.saved(.{ .generation = "new" }),
        });
        var buffer: [128]u8 = undefined;
        const home = try testing.tmpHome(&buffer, &rig.tmp.?);
        var other: testing.Rig = undefined;
        try other.init(gpa, io, &.{ .home = home });
        defer other.deinit();
        try other.seed(account, &.{"current"});
        if (change == .client or change == .rotation) {
            try std.testing.expect(try held.renew(&attempted));
            try expectToken("access-new", held);
        }
        hold.released.set(io);
        const publishes = change == .rotation or change == .retry;
        try rig.recorder.expect(if (publishes)
            "fetch_ended:openai-chatgpt:1"
        else
            "fetch_ended:openai-chatgpt:0:CredentialChanged");
        if (change == .retry) {
            const retry = rig.transport.requests.items[1];
            try std.testing.expect(std.mem.find(u8, retry, "Bearer access-new") != null);
        }
        try rig.registry.reloadModels();
        const expected = if (publishes) "late" else "current";
        try std.testing.expect(rig.registry.findModel(account, expected) != null);
    }
}

test "ChatGPT logout targets the latest token but preserves a new grant during revocation" {
    try expectConcurrentLogout(.revoke);
    try expectConcurrentLogout(.cancel);
    try expectConcurrentLogout(.sign_in);
}

fn expectConcurrentLogout(comptime action: enum { revoke, cancel, sign_in }) !void {
    const Clock = struct {
        var wait: providers.testing.FakeTransport.Hold = undefined;

        fn sleep(_: ?*anyopaque, _: std.Io.Timeout) std.Io.Cancelable!void {
            if (!wait.reached.isSet()) {
                wait.reached.set(wait.io);
                return wait.released.wait(wait.io);
            }
            if (action == .cancel) return wait.io.checkCancel();
            var never: std.Io.Event = .unset;
            return never.wait(wait.io);
        }
    };
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    Clock.wait = .{ .io = io };
    var vtable = io.vtable.*;
    vtable.sleep = Clock.sleep;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, .{ .userdata = io.userdata, .vtable = &vtable }, &.{
        .store = if (action == .sign_in)
            testing.ChatGpt.saved(.{ .generation = "a" })
        else
            testing.ChatGpt.saved(.{ .generation = "old", .client = "id&x" }),
    });
    defer rig.deinit();
    try rig.registry.start();
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var other: testing.Rig = undefined;
    var buffer: [128]u8 = undefined;
    try other.init(gpa, io, &.{
        .home = try testing.tmpHome(&buffer, &rig.tmp.?),
        .replies = &.{.{ .body = if (action == .sign_in) "" else rotation, .hold = &hold }},
    });
    defer other.deinit();
    const target: Target = .{ .account = testing.openai_chatgpt };
    if (action == .sign_in) {
        defer hold.released.set(io);
        try other.registry.start();
        try other.registry.send(&.{ .logout = target.account });
        try hold.reached.wait(io);
        try rig.registry.send(&.{ .logout = target.account });
        try Clock.wait.reached.wait(io);
        try rig.registry.send(&.cancel);
        try rig.recorder.expect("logout_ended:openai-chatgpt:removed:unconfirmed");
        try std.testing.expectEqual(0, rig.transport.requests.items.len);
        try signInAgain(&rig);
        try rig.seed(target.account, &.{"replacement"});
        hold.released.set(io);
        const ended = try other.recorder.next();
        defer gpa.free(ended);
        try std.testing.expectEqual(1, other.transport.requests.items.len);
        try std.testing.expect(std.mem.endsWith(
            u8,
            other.transport.requests.items[0],
            "token=refresh-a&token_type_hint=refresh_token&client_id=issued",
        ));
        try std.testing.expect(!other.registry.signedIn(&target));
        try other.registry.reloadModels();
        try std.testing.expect(other.registry.findModel(target.account, "replacement") != null);
        var saved = (try json_store.open(gpa, io, other.registry.auth_path)).?;
        defer saved.deinit();
        const entry = saved.entry("openai-chatgpt").?;
        try std.testing.expectEqualStrings("refresh-b", entry.get("refresh").?.string);
        try std.testing.expectEqualStrings(
            "logout_ended:openai-chatgpt:released_stale:confirmed",
            ended,
        );
        return;
    }
    const held = other.registry.credential(&target).?;
    const attempted = (try held.token(gpa)).?;
    defer attempted.deinit(gpa);
    var renewal = try io.concurrent(providers.Credential.renew, .{ held, &attempted });
    defer _ = renewal.cancel(io) catch {};
    defer hold.released.set(io);
    try hold.reached.wait(io);
    if (action == .cancel) try rig.seed(target.account, &.{"old"});
    try std.testing.expect(try rig.registry.startLogout(&target) == null);
    try Clock.wait.reached.wait(io);
    if (action == .cancel) {
        const lock = try rig.tmp.?.dir.createFile(io, ".drinky/models.json.lock", .{
            .lock = .exclusive,
        });
        defer lock.close(io);
        try rig.registry.send(&.cancel);
        try rig.recorder.expect("logout_ended:openai-chatgpt:removed:unconfirmed:StoreBusy");
        try rig.registry.reloadModels();
        try std.testing.expect(!rig.registry.offersModel(target.account));
        try std.testing.expectEqual(0, rig.transport.requests.items.len);
        hold.released.set(io);
        try std.testing.expectError(error.NotAuthenticated, renewal.await(io));
        try rig.registry.reloadCredentials();
        try std.testing.expect(!rig.registry.signedIn(&target));
        return;
    }
    hold.released.set(io);
    try std.testing.expect(try renewal.await(io));
    Clock.wait.released.set(io);
    try rig.recorder.expect("logout_ended:openai-chatgpt:removed:confirmed");
    try std.testing.expectEqual(1, rig.transport.requests.items.len);
    try std.testing.expectEqualStrings(
        "POST https://auth.openai.com/api/accounts/oauth/revoke\n" ++
            "content-type: application/x-www-form-urlencoded\n\n" ++
            "token=new%2Bgrant&token_type_hint=refresh_token&client_id=id%26x",
        rig.transport.requests.items[0],
    );
    const rotated = try held.token(gpa) orelse return error.TestExpectedToken;
    defer rotated.deinit(gpa);
    try std.testing.expectEqualStrings("access-new", rotated.value);
    try std.testing.expectError(error.NotAuthenticated, held.renew(&rotated));
}

fn signInAgain(rig: *testing.Rig) !void {
    try rig.registry.send(&.{ .login = testing.openai_chatgpt });
    const url = try callbackUrl(rig, testing.openai_chatgpt);
    defer rig.gpa.free(url);
    const token = try testing.ChatGpt.issue(rig.gpa, parameter(url, "nonce"));
    defer rig.gpa.free(token);
    const grant = try rig.gpa.print(
        "{{\"id_token\":\"{s}\",\"access_token\":\"access-b\",\"refresh_token\":\"refresh-b\"," ++
            "\"scope\":\"chatgpt.tokens.use.direct\",\"expires_in\":3600}}",
        .{token},
    );
    defer rig.gpa.free(grant);
    rig.transport.replies = &.{ .{ .body = grant }, .{ .body = testing.ChatGpt.keys } };
    defer rig.transport.replies = &.{};
    try pasteChatGpt(rig, url);
    try rig.recorder.expect("login_ended:openai-chatgpt:saved");
}

test "ChatGPT logout requires an empty 200 and retries only a network or server failure once" {
    const Clock = struct {
        var backoffs: usize = 0;
        var stalled: ?*providers.testing.FakeTransport.Stall = null;

        fn sleep(_: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
            if (timeout.duration.raw.toMilliseconds() == 200) {
                backoffs += 1;
                return;
            }
            if (stalled) |stall| return stall.reached.wait(stall.io);
            var never: std.Io.Event = .unset;
            return never.wait(std.testing.io);
        }
    };
    const unavailable: providers.testing.FakeTransport.Reply = .{ .status = .service_unavailable };
    const reset: providers.testing.FakeTransport.Reply = .{ .fail = error.ConnectionResetByPeer };
    var reader: std.Io.Reader = .failing;
    const unreadable: providers.testing.FakeTransport.Reply = .{ .reader = &reader };
    const truncated: providers.testing.FakeTransport.Reply = .{
        .headers = &.{.{ .name = "Content-Length", .value = "1" }},
    };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const cases = [_]struct {
        replies: []const providers.testing.FakeTransport.Reply,
        confirmed: bool,
    }{
        .{ .replies = &.{.{ .fail = error.TooManyHttpRedirects }}, .confirmed = false },
        .{ .replies = &.{.{ .fail = error.HttpHeadersInvalid }}, .confirmed = false },
        .{ .replies = &.{.{ .fail = error.InvalidHostName }}, .confirmed = false },
        .{ .replies = &.{.{ .fail = error.Canceled }}, .confirmed = false },
        .{ .replies = &.{.{ .status = .found }}, .confirmed = false },
        .{ .replies = &.{ truncated, truncated }, .confirmed = false },
        .{ .replies = &.{.{
            .headers = &.{.{ .name = "content-length", .value = "0" }},
        }}, .confirmed = true },
        .{ .replies = &.{.{
            .headers = &.{.{ .name = "content-length", .value = "0" }},
            .body = "x",
        }}, .confirmed = false },
        .{ .replies = &.{.{
            .headers = &.{.{ .name = "content-length", .value = "+0" }},
        }}, .confirmed = false },
        .{ .replies = &.{ unreadable, unreadable }, .confirmed = false },
        .{ .replies = &.{.{ .body = "<html>Sign in</html>" }}, .confirmed = false },
        .{ .replies = &.{ unavailable, .{} }, .confirmed = true },
        .{ .replies = &.{ .{ .fail = error.TlsInitializationFailed }, .{} }, .confirmed = true },
        .{ .replies = &.{ reset, unavailable }, .confirmed = false },
        .{ .replies = &.{.{ .status = .bad_request }}, .confirmed = false },
        .{ .replies = &.{.{ .status = .no_content }}, .confirmed = false },
        .{ .replies = &.{ .{ .stall = &stall }, reset }, .confirmed = false },
    };
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = Clock.sleep;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    for (cases) |case| {
        Clock.backoffs = 0;
        Clock.stalled = case.replies[0].stall;
        var rig: testing.Rig = undefined;
        const account = testing.openai_chatgpt;
        try rig.init(std.testing.allocator, io, &.{
            .store = testing.ChatGpt.saved(.{ .generation = "a" }),
            .replies = case.replies,
            .timeouts = .initFill(.{ .connect_ms = 0 }),
        });
        defer rig.deinit();
        try rig.seed(account, &.{"old"});
        try rig.registry.start();
        try std.testing.expect(try rig.registry.startLogout(&.{ .account = account }) == null);
        try rig.recorder.expect(if (case.confirmed)
            "logout_ended:openai-chatgpt:removed:confirmed"
        else
            "logout_ended:openai-chatgpt:removed:unconfirmed");
        try std.testing.expectEqual(case.replies.len, rig.transport.requests.items.len);
        try std.testing.expectEqual(case.replies.len - 1, Clock.backoffs);
        try std.testing.expectEqual(0, rig.transport.open_count);
        try rig.registry.reloadCredentials();
        try rig.registry.reloadModels();
        try std.testing.expect(!rig.registry.isAuthenticated(account));
        try std.testing.expect(!rig.registry.offersModel(account));
    }
    try std.testing.expect(stall.canceled);
}

test "a late ChatGPT refresh adopts the saved login without overwriting its grant" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const target: Target = .{ .account = testing.openai_chatgpt };
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(gpa, io, &.{
        .store = testing.ChatGpt.saved(.{ .generation = "old" }),
        .timeouts = .initFill(.{ .connect_ms = 0 }),
        .replies = &.{.{ .body = rotation, .hold = &hold }},
    });
    defer rig.deinit();
    const held = rig.registry.credential(&target).?;
    const attempted = (try held.token(gpa)).?;
    defer attempted.deinit(gpa);
    var future = try io.concurrent(providers.Credential.renew, .{ held, &attempted });
    defer _ = future.cancel(io) catch {};
    defer hold.released.set(io);
    try hold.reached.wait(io);
    try testing.writeStore(io, &rig.tmp.?, testing.ChatGpt.saved(.{
        .client = "b",
        .generation = "winner",
    }));
    hold.released.set(io);
    try std.testing.expect(try future.await(io));
    try expectToken("access-winner", held);
    var saved = (try json_store.open(gpa, io, rig.registry.auth_path)).?;
    defer saved.deinit();
    const entry = saved.entry("openai-chatgpt").?;
    try std.testing.expectEqualStrings("refresh-winner", entry.get("refresh").?.string);
}

test "the ChatGPT list keeps provider facts and uses public metadata only to fill gaps" {
    const gpa = std.testing.allocator;
    const account = testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(gpa, std.testing.io, &.{
        .store = testing.ChatGpt.saved(.{ .generation = "first" }),
        .replies = &.{
            .{ .body =
            \\{"models":[{"slug":"first","visibility":"list","max_context_window":8000,
            \\ "supported_reasoning_levels":[{"effort":"medium"}]},
            \\ {"slug":"second","visibility":"list"},{"visibility":"list"}]}
            },
            .{ .body =
            \\{"models":{"first":{"type":"chat","id":"first","limit":{"context":100}},
            \\ "second":{"type":"chat","id":"second","limit":{"context":3000},
            \\ "capabilities":{"reasoning":{"supported":true,"effort":["high"]}}}}}
            },
        },
    });
    defer rig.deinit();
    try rig.registry.start();
    try rig.registry.send(&.{ .fetch = .{ .account = account } });
    try rig.recorder.expect("fetch_ended:openai-chatgpt:2");
    const first = rig.registry.findModel(account, "first").?;
    const second = rig.registry.findModel(account, "second").?;
    try std.testing.expectEqual(8000, first.context_window.?);
    try std.testing.expectEqual(.medium, first.fold(.high).?);
    try std.testing.expectEqual(3000, second.context_window.?);
    try std.testing.expectEqual(.high, second.fold(.low).?);
}
