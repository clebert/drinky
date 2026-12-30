const std = @import("std");
const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");
const Choice = @import("Choice.zig");
const Clients = @import("Clients.zig");
const Config = @import("Config.zig");
const Harness = @import("Harness.zig");
const Live = @import("Live.zig");
const project = @import("project.zig");
const query = @import("query.zig");
const Record = @import("Record.zig");
const reference = @import("reference.zig");
const Reports = @import("Reports.zig");
const SessionFile = @import("SessionFile.zig");
const Settings = @import("Settings.zig");
const Snapshot = @import("Snapshot.zig");
const State = @import("State.zig");
const Surface = @import("Surface.zig");
const testing = @import("testing.zig");
const Transcript = @import("Transcript.zig");
const Turns = @import("Turns.zig");
const Controller = @This();

const retry_request = "<retry_request>\nFailure: {t}\n{s}{s}{s}" ++
    "Continue from the last committed checkpoint.\n</retry_request>";

gpa: std.mem.Allocator,
io: std.Io,
sink: Sink,
mailbox: Mailbox,
harness: Harness,
account_registry: accounts.Registry,
saved: accounts.State,
session: core.Session,
clients: Clients,
choice: Choice,
unloaded_choice: ?struct {
    target: accounts.Registry.Target,
    model_name: ?[]const u8,
} = null,
offer: ?Offer = null,
turns: Turns,
working_directory: []const u8,
home_directory: []const u8,
branch_head: ?project.Head = null,
notice: ?State.Notice = null,
notice_id: u64 = 0,
revision: u64 = 0,
surface: Surface,
closing: std.atomic.Value(bool) = .init(false),
work: Work = .idle,
operation_next: u64 = 1,
paste_pending: bool = false,
response: Response = .{},
key_read: ?[]u8 = null,
found_models: std.ArrayList(accounts.Model) = .empty,
model_facts: std.ArrayList(query.Model) = .empty,
server_facts: std.ArrayList(query.Server) = .empty,
turn_facts: std.ArrayList(query.Turn) = .empty,
skill_facts: std.ArrayList(query.Skill) = .empty,
published: ?Mark = null,
startup: std.meta.Tag(Startup),
settings: Settings,
run_block: ?std.process.Environ.PosixBlock = null,
session_file: ?SessionFile = null,
resume_file: bool = false,
commands_sent: u64 = 0,
revision_seen: u64 = 0,
persist_pending: bool = false,
resumed: bool = false,
resumed_choice: bool = false,
kept: Kept = .{},
returned: std.ArrayList([]const u8) = .empty,

const Kept = struct {
    draft: std.ArrayList(u8) = .empty,
    verbose: bool = false,
    raw: bool = false,
};

const Scope = union(enum) { session, conversation, replacement: Replacement };
const Replacement = union(enum) { clear, rewind: *const Rewind };
const Rewind = union(enum) {
    turn: usize,
    joined: Turns.Join,

    fn sessionTarget(self: *const Rewind) core.Session.Rewind {
        return switch (self.*) {
            .turn => |index| .{ .turn = index },
            .joined => .last_joined,
        };
    }
};

pub const Handle = opaque {
    pub fn create(gpa: std.mem.Allocator, io: std.Io, options: *const Options) !*Handle {
        return Controller.create(gpa, io, options) catch |err| switch (err) {
            error.OutOfMemory => core.fatal.outOfMemory(),
            else => return err,
        };
    }
    pub fn submit(handle: *Handle, command_value: *const Command) Response {
        const self = controllerOf(handle);
        self.execute(command_value) catch |err| switch (err) {
            error.OutOfMemory => core.fatal.outOfMemory(),
            error.Canceled, error.SessionUnsaved => {},
        };
        switch (command_value.*) {
            .snapshot,
            .refresh_project,
            .dismiss_notice,
            .stop_command,
            .resolve_context,
            .keep_interface,
            .end_session,
            .new_conversation,
            .remove_last_prompt,
            .rewind,
            => {},
            .send_message,
            .wait_message,
            .return_messages,
            .invoke_skill,
            .select_account,
            .sign_out,
            .submit_callback,
            .submit_key,
            .fetch_models,
            .select_model,
            .set_effort,
            .retry,
            .cancel,
            .dismiss_offer,
            => self.persist_pending = true,
        }
        self.persist() catch core.fatal.outOfMemory();
        self.publish();
        return self.response;
    }
    pub fn receive(handle: *Handle, mail: Mail) void {
        const self = controllerOf(handle);
        defer mail.deinit(self.gpa);
        const applied = switch (mail) {
            .session => |*event| self.applySessionEvent(event),
            .accounts => |*event| accounts: {
                self.persist_pending = true;
                break :accounts self.applyAccountsEvent(event);
            },
        };
        applied catch |err| switch (err) {
            error.OutOfMemory => core.fatal.outOfMemory(),
        };
        self.persist() catch core.fatal.outOfMemory();
        if (mail == .session and mail.session == .checkpoint) self.confirmCheckpoint();
        self.publish();
    }
    pub fn listAccounts(handle: *Handle) [query.account_count]query.Account {
        const self = controllerOf(handle);
        if (self.work == .idle)
            self.account_registry.reloadCredentials() catch core.fatal.outOfMemory();
        return query.accountsOf(&self.account_registry, self.rememberedNames());
    }
    pub fn listServers(handle: *Handle) []const query.Server {
        const self = controllerOf(handle);
        if (self.work == .idle)
            self.account_registry.reloadCredentials() catch core.fatal.outOfMemory();
        return self.serverFacts() catch core.fatal.outOfMemory();
    }
    pub fn listModels(handle: *Handle, account: usize) []const query.Model {
        const self = controllerOf(handle);
        if (self.work == .idle)
            self.account_registry.reloadModels() catch core.fatal.outOfMemory();
        return self.modelFacts(account) catch core.fatal.outOfMemory();
    }
    pub fn effort(handle: *Handle) query.Effort {
        return query.effortOf(&controllerOf(handle).choice);
    }
    pub fn listTurns(handle: *Handle) []const query.Turn {
        const self = controllerOf(handle);
        return self.turnFacts() catch core.fatal.outOfMemory();
    }
    pub fn listSkills(handle: *Handle) []const query.Skill {
        const self = controllerOf(handle);
        return self.skillFacts() catch core.fatal.outOfMemory();
    }
    pub fn readKey(handle: *Handle, target: *const Command.Target) ?[]const u8 {
        const self = controllerOf(handle);
        return self.keyText(target) catch core.fatal.outOfMemory();
    }
    pub fn savePending(handle: *Handle) bool {
        return controllerOf(handle).persist_pending;
    }
    pub fn sessionFile(handle: *Handle) ?[]const u8 {
        const file = if (controllerOf(handle).session_file) |*file| file else return null;
        return file.path;
    }
    pub fn savedSession(handle: *Handle) std.Io.Dir.StatFileError!query.SavedSession {
        const self = controllerOf(handle);
        const file = if (self.session_file) |*file| file else return .none;
        if (file.failed or !file.has_snapshot) return .unsaved;
        const stat = std.Io.Dir.cwd().statFile(self.io, file.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return .unsaved,
            else => return err,
        };
        if (stat.kind != .file or stat.size == 0) return .unsaved;
        return .{ .saved = file.path };
    }
    pub fn resumeFile(handle: *Handle) ?[]const u8 {
        if (!controllerOf(handle).resume_file) return null;
        return sessionFile(handle);
    }
    pub fn documents(handle: *Handle) query.Documents {
        const self = controllerOf(handle);
        const harness = &self.harness;
        return .{
            .system_header = if (self.choice.account) |account|
                accounts.Account.table[account].systemHeader()
            else
                null,
            .system_prompt = harness.loaded.system,
            .user_instructions = harness.loaded.config.user_instructions.files(),
            .project_instructions = harness.loaded.project_instructions.files(),
            .skills = harness.loaded.skill_registry.items(),
            .required_skills = harness.skill_guard.rules(),
            .required_missing = harness.loaded.required_missing.items,
        };
    }
    pub fn destroy(handle: *Handle) void {
        const self = controllerOf(handle);
        self.closing.store(true, .release);
        const gpa = self.gpa;
        self.deinit();
        gpa.destroy(self);
    }
};

pub const Startup = union(enum) {
    session,
    run: struct {
        model: []const u8,
        effort: core.Provider.Effort,
        prompt: []const u8,
        mode: tools.RunMode = .normal,
    },
};
pub const Options = struct {
    directories: accounts.json_store.Directories,
    environment: *const std.process.Environ.Map,
    environ: std.process.Environ = .empty,
    startup: Startup = .session,
    frontend: Harness.Frontend,
    transport: ?providers.Transport = null,
    browser: ?accounts.oauth.login.Browser = null,
    loopback: ?accounts.oauth.callback.Loopback = null,
    sink: Sink,
    mailbox: Mailbox,
    saving: SessionFile.Request = .unresumable,
    executable: ?[]const u8 = null,
};
pub const Command = union(enum) {
    send_message: []const u8,
    wait_message: Waiting,
    return_messages: u64,
    invoke_skill: Skill,
    new_conversation,
    select_account: usize,
    sign_out: Target,
    submit_callback: Callback,
    submit_key: Key,
    fetch_models: Target,
    select_model: ModelChoice,
    set_effort: core.Provider.Effort,
    retry,
    remove_last_prompt: u64,
    rewind: u64,
    cancel: u64,
    stop_command: Stop,
    resolve_context: Resolution,
    dismiss_offer,
    dismiss_notice: u64,
    refresh_project,
    snapshot,
    keep_interface: Interface,
    end_session,

    pub const Waiting = struct { operation: u64, text: []const u8 };
    pub const Resolution = struct { operation: u64, decision: core.Session.ContextDecision };
    pub const Stop = struct { operation: u64, command_id: u64 };
    pub const Interface = struct { draft: []const u8, verbose: bool, raw: bool };
    pub const Skill = struct { name: []const u8, arguments: []const u8, line: []const u8 };
    pub const Callback = struct { operation: u64, line: []const u8 };
    pub const Target = struct { account: usize, server: ?[]const u8 = null };
    pub const Key = struct { account: usize, server: ?[]const u8 = null, value: []const u8 };
    pub const ModelChoice = struct { account: usize, model: []const u8 };
};
pub const Response = struct {
    refusal: ?Refusal = null,
    operation: ?u64 = null,
    recovered: ?[]const u8 = null,

    pub fn accepted(self: *const Response) bool {
        return self.refusal == null;
    }
};
pub const Refusal = union(enum) {
    busy,
    signed_out,
    no_model,
    unknown_target,
    stale,
    unavailable,
    skill_unreadable: SkillUnreadable,
    account_unloaded: Unloaded,
    servers_missing: usize,
    key_malformed,

    pub const SkillUnreadable = struct { name: []const u8, cause: tools.skill_file.ReadError };
    pub const Unloaded = struct {
        account: usize,
        server: ?accounts.Servers.Name = null,
        cause: accounts.oauth.store.Error,
    };
};
pub const StartupRefusal = union(enum) {
    nested,
    bash_command,
    prompt_missing,
    prompt_not_utf8,
    unknown_model: []const u8,
    account_unloaded: Refusal.Unloaded,
    signed_out: usize,
    servers_missing: usize,

    pub fn dupe(
        self: *const StartupRefusal,
        gpa: std.mem.Allocator,
    ) error{OutOfMemory}!StartupRefusal {
        return switch (self.*) {
            .unknown_model => |value| .{ .unknown_model = try gpa.dupe(u8, value) },
            .nested,
            .bash_command,
            .prompt_missing,
            .prompt_not_utf8,
            .account_unloaded,
            .signed_out,
            .servers_missing,
            => self.*,
        };
    }

    pub fn deinit(self: *const StartupRefusal, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .unknown_model => |value| gpa.free(value),
            .nested,
            .bash_command,
            .prompt_missing,
            .prompt_not_utf8,
            .account_unloaded,
            .signed_out,
            .servers_missing,
            => {},
        }
    }
};
pub const Mail = union(enum) {
    session: core.Session.Event,
    accounts: accounts.Registry.Event,

    pub fn deinit(self: *const Mail, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .session => |*event| event.deinit(gpa),
            .accounts => |*event| event.deinit(gpa),
        }
    }
};
pub const Mailbox = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        post: *const fn (ptr: *anyopaque, mail: Mail) void,
    };

    pub fn post(self: Mailbox, mail: Mail) void {
        self.vtable.post(self.ptr, mail);
    }
};
pub const Sink = core.actor.Sink(Event);

const Work = union(enum) {
    idle,
    turn: Turn,
    sign_in: SignIn,
    sign_out: struct { id: u64, account: usize, canceled: bool = false },
    fetch: Fetch,

    const Turn = struct {
        id: u64,
        waiting: usize = 0,
        context: enum { normal, paused, handoff } = .normal,
        last_join: ?Turns.Join = null,
        records_saved: usize,
        unsaved: ?[]const u8 = null,
        canceled: bool = false,
    };
    const SignIn = struct {
        id: u64,
        account: usize,
        server: ?accounts.Servers.Name = null,
        record_index: ?usize = null,
        canceled: bool = false,
    };
    const Fetch = struct {
        id: u64,
        account: usize,
        server: ?accounts.Servers.Name = null,
        canceled: bool = false,
    };

    fn view(self: *const Work) State.Work {
        return switch (self.*) {
            .idle => .idle,
            .turn => |turn| .{ .turn = .{
                .operation = turn.id,
                .waiting = turn.waiting,
                .context_paused = turn.context == .paused,
            } },
            .sign_in => |sign_in| .{ .sign_in = .{
                .operation = sign_in.id,
                .account = sign_in.account,
                .server = sign_in.server,
                .callback = accounts.Registry.takesPaste(&accounts.Account.table[sign_in.account]),
            } },
            .sign_out => |sign_out| .{ .sign_out = .{
                .operation = sign_out.id,
                .account = sign_out.account,
            } },
            .fetch => |fetch| .{ .fetch = fetch.id },
        };
    }
};

const Offer = union(enum) {
    retry: []u8,
    removal: ?Turns.Join,

    fn deinit(self: *const Offer, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .retry => |request| gpa.free(request),
            .removal => {},
        }
    }
};

const TurnStart = struct {
    text: []const u8,
    start: usize,
    prompt: ?[]const u8,
};

const Mark = struct {
    revision: u64,
    work: State.Work,
    offer: State.Offer,
};

pub const Event = union(enum) {
    snapshot: Snapshot,
    append_record: Record,
    record_text: RecordText,
    replace_record: Record,
    remove_records: []const u64,
    live: Live,
    statistics: Surface.Statistics,
    state: State,
    clear_conversation,
    paste_replayed,
    turn_ended: TurnEnd,
    messages_returned: []const []const u8,
    sign_in_ended: SignInEnd,
    fetch_ended: FetchEnd,
    no_account: ?Refusal.Unloaded,
    display: Settings.Display,
    startup_refused: StartupRefusal,
    session_moved,

    pub const RecordText = struct { id: u64, text: []const u8 };
    pub const TurnEnd = struct { outcome: core.Session.Outcome, answer: []const u8 };
    pub const SignInEnd = struct {
        operation: u64,
        account: usize,
        server: ?accounts.Servers.Name = null,
        signed_in: bool,
    };
    pub const FetchEnd = struct { operation: u64, listed: bool };

    pub fn dupe(self: *const Event, gpa: std.mem.Allocator) error{OutOfMemory}!Event {
        return switch (self.*) {
            inline .snapshot,
            .state,
            .live,
            .startup_refused,
            .append_record,
            .replace_record,
            => |*value, tag| @unionInit(Event, @tagName(tag), try value.dupe(gpa)),
            .record_text => |value| .{
                .record_text = .{ .id = value.id, .text = try gpa.dupe(u8, value.text) },
            },
            .remove_records => |ids| .{ .remove_records = try gpa.dupe(u64, ids) },
            .turn_ended => |*value| turn: {
                const answer = try gpa.dupe(u8, value.answer);
                errdefer gpa.free(answer);
                break :turn .{
                    .turn_ended = .{ .outcome = try value.outcome.dupe(gpa), .answer = answer },
                };
            },
            .messages_returned => |texts| .{
                .messages_returned = try Record.dupeData(gpa, texts),
            },
            .statistics,
            .clear_conversation,
            .paste_replayed,
            .sign_in_ended,
            .fetch_ended,
            .no_account,
            .display,
            .session_moved,
            => self.*,
        };
    }

    pub fn deinit(self: *const Event, gpa: std.mem.Allocator) void {
        switch (self.*) {
            inline .snapshot, .state, .live, .startup_refused => |*value| value.deinit(gpa),
            .append_record, .replace_record => |value| {
                var owned = value;
                owned.deinit(gpa);
            },
            .record_text => |value| gpa.free(value.text),
            .remove_records => |ids| gpa.free(ids),
            .turn_ended => |*value| {
                value.outcome.deinit(gpa);
                gpa.free(value.answer);
            },
            .messages_returned => |*texts| Record.freeData(gpa, texts),
            .statistics,
            .clear_conversation,
            .paste_replayed,
            .sign_in_ended,
            .fetch_ended,
            .no_account,
            .display,
            .session_moved,
            => {},
        }
    }
};

const surface_sink_vtable: Sink.VTable = .{ .emit = emitSurfaceEvent };
const session_sink_vtable: core.Session.Sink.VTable = .{ .emit = emitSessionEvent };
const accounts_sink_vtable: accounts.Registry.Sink.VTable = .{ .emit = emitAccountsEvent };

fn create(gpa: std.mem.Allocator, io: std.Io, options: *const Options) !*Handle {
    const self = try gpa.create(Controller);
    errdefer gpa.destroy(self);
    try self.init(gpa, io, options);
    return @ptrCast(self);
}

fn controllerOf(handle: *Handle) *Controller {
    return @ptrCast(@alignCast(handle));
}

fn emitSurfaceEvent(ptr: *anyopaque, event: *const Event) void {
    const self: *Controller = @ptrCast(@alignCast(ptr));
    self.emit(event);
}

fn emitSessionEvent(ptr: *anyopaque, event: *const core.Session.Event) void {
    const self: *Controller = @ptrCast(@alignCast(ptr));
    if (self.closing.load(.acquire)) return;
    const owned = event.dupe(self.gpa) catch core.fatal.outOfMemory();
    self.mailbox.post(.{ .session = owned });
}

fn emitAccountsEvent(ptr: *anyopaque, event: *const accounts.Registry.Event) void {
    const self: *Controller = @ptrCast(@alignCast(ptr));
    if (self.closing.load(.acquire)) return;
    const owned = event.dupe(self.gpa) catch core.fatal.outOfMemory();
    self.mailbox.post(.{ .accounts = owned });
}

fn init(self: *Controller, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
    const directories = &options.directories;
    const cwd = directories.working_directory;
    self.* = .{
        .gpa = gpa,
        .io = io,
        .sink = options.sink,
        .mailbox = options.mailbox,
        .harness = undefined,
        .account_registry = undefined,
        .saved = undefined,
        .session = undefined,
        .clients = .init(gpa),
        .choice = .{ .effort = reference.effort_default },
        .turns = .init(gpa),
        .working_directory = cwd,
        .home_directory = "",
        .surface = undefined,
        .startup = std.meta.activeTag(options.startup),
        .settings = .{},
    };
    errdefer self.turns.deinit();
    var environ = options.environ;
    if (options.startup == .run) {
        if (checkRun(options)) |*refusal| return self.refuseStartup(refusal);
        var environment = try options.environment.clone(gpa);
        defer environment.deinit();
        _ = environment.swapRemove(tools.ReportPipe.environment);
        _ = environment.swapRemove(tools.Sandbox.RunFiles.environment);
        try environment.put(reference.nested, "1");
        self.run_block = try environment.createPosixBlock(gpa, .{});
        environ = .{ .block = self.run_block.? };
    }
    errdefer if (self.run_block) |block| block.deinit(gpa);
    try self.harness.init(
        gpa,
        io,
        &.{
            .directories = directories.*,
            .environ = environ,
            .surface = if (options.startup == .run) .run else .session,
            .mode = if (options.startup == .run) options.startup.run.mode else .normal,
            .frontend = options.frontend,
            .executable = if (options.startup == .run) null else options.executable,
        },
    );
    errdefer self.harness.deinit(gpa);
    try self.openRegistry(options, &self.harness.loaded.config);
    errdefer self.account_registry.deinit();
    self.home_directory = try homeDirectory(gpa, io, directories);
    errdefer gpa.free(self.home_directory);
    if (options.startup == .session) {
        const maybe_root = self.harness.loaded.project_instructions.projectRoot();
        const maybe_checkout = if (maybe_root) |root|
            try project.mainCheckout(gpa, io, root)
        else
            null;
        defer if (maybe_checkout) |checkout| gpa.free(checkout);
        self.saved = try accounts.State.open(
            gpa,
            io,
            &.{
                .directories = directories.*,
                .project = maybe_checkout orelse maybe_root orelse cwd,
            },
        );
    }
    errdefer if (options.startup == .session) self.saved.deinit();
    self.session = self.harness.session(gpa, io, .{ .ptr = self, .vtable = &session_sink_vtable });
    errdefer self.session.deinit();
    errdefer self.clients.deinit();
    errdefer self.dropUnloadedChoice();
    const config = &self.harness.loaded.config;
    var maybe_refusal: ?StartupRefusal = null;
    if (options.startup == .session) {
        self.choice.effort = self.saved.start.effort orelse
            config.effort_default orelse reference.effort_default;
        if (!try self.applyStartupChoice(self.saved.start.account, null))
            self.adopt(self.account_registry.firstAuthenticated());
        if (self.stateAccount()) |account|
            try self.saved.seed(account, self.choice.modelName(), self.choice.effort);
    } else maybe_refusal = self.selectRun(options.startup.run.model, options.startup.run.effort);
    self.settings = .{
        .window_pages = config.window_pages,
        .verbose = config.verbose,
        .raw = config.raw,
    };
    self.surface = .init(
        gpa,
        io,
        .{ .ptr = self, .vtable = &surface_sink_vtable },
        &self.harness.tool_registry,
        self.choice,
    );
    self.surface.muted = true;
    errdefer self.surface.deinit();
    errdefer self.closing.store(true, .release);
    self.kept.verbose = self.settings.verbose;
    self.kept.raw = self.settings.raw;
    errdefer self.releaseSession();
    errdefer self.clearNotice();
    errdefer self.dropOffer();
    if (options.startup == .session) try self.openSessionFile(options.saving);
    try self.session.start();
    if (options.startup == .session) try self.account_registry.start();
    if (maybe_refusal) |*refusal| return self.refuseStartup(refusal);
    try self.sync();
    if (options.startup == .session) {
        try self.refreshBranch();
        try self.reportStart();
        self.persist_pending = true;
        try self.persist();
    }
    self.publish();
    self.surface.muted = false;
    if (options.startup == .run) try self.startRun(options);
}
fn refuseStartup(self: *Controller, refusal: *const StartupRefusal) error{StartupRefused} {
    self.sink.emit(self.io, &.{ .startup_refused = refusal.* });
    return error.StartupRefused;
}
fn checkRun(options: *const Options) ?StartupRefusal {
    if (options.environment.get(reference.nested) != null) return .nested;
    if (options.environment.get(tools.bash.marker_variable) != null) return .bash_command;
    const prompt = options.startup.run.prompt;
    if (!std.unicode.utf8ValidateSlice(prompt)) return .prompt_not_utf8;
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return .prompt_missing;
    return null;
}
fn startRun(self: *Controller, options: *const Options) !void {
    if (options.environment.get(tools.ReportPipe.environment) != null) {
        try self.createSessionFile(options.environment.get(tools.Sandbox.RunFiles.environment));
    } else try self.openSessionFile(.unresumable);
    try self.startUserTurn(options.startup.run.prompt);
    self.publish();
}
fn openRegistry(self: *Controller, options: *const Options, config: *const Config) !void {
    try self.account_registry.init(self.gpa, self.io, &.{
        .directories = options.directories,
        .environment = options.environment,
        .sink = .{ .ptr = self, .vtable = &accounts_sink_vtable },
        .timeouts = config.timeouts,
        .servers = config.servers,
        .transport = options.transport,
        .browser = options.browser,
        .loopback = options.loopback,
    });
}
fn deinit(self: *Controller) void {
    self.found_models.deinit(self.gpa);
    self.model_facts.deinit(self.gpa);
    self.server_facts.deinit(self.gpa);
    self.turn_facts.deinit(self.gpa);
    self.skill_facts.deinit(self.gpa);
    if (self.key_read) |owned| self.gpa.free(owned);
    self.releaseSession();
    if (self.notice) |*notice| notice.deinit(self.gpa);
    self.dropOffer();
    self.dropUnloadedChoice();
    self.turns.deinit();
    self.surface.deinit();
    self.session.deinit();
    self.clients.deinit();
    if (self.startup == .session) self.saved.deinit();
    self.gpa.free(self.home_directory);
    self.account_registry.deinit();
    self.harness.deinit(self.gpa);
    if (self.run_block) |block| block.deinit(self.gpa);
}
fn selectRun(self: *Controller, value: []const u8, effort: core.Provider.Effort) ?StartupRefusal {
    self.choice.effort = effort;
    const unknown: StartupRefusal = .{ .unknown_model = value };
    const slash = std.mem.findScalar(u8, value, '/') orelse return unknown;
    const account = accounts.Account.index(value[0..slash]) orelse return unknown;
    const name = value[slash + 1 ..];
    if (self.startupLoadFailure(account, name)) |failure|
        return .{ .account_unloaded = failure };
    if (!self.account_registry.isAuthenticated(account)) {
        if (self.account_registry.lacksServers(account)) return .{ .servers_missing = account };
        return .{ .signed_out = account };
    }
    const model = self.account_registry.findModel(account, name) orelse return unknown;
    self.choice.selectModel(account, &model);
    return null;
}
fn homeDirectory(
    gpa: std.mem.Allocator,
    io: std.Io,
    directories: *const accounts.json_store.Directories,
) ![]u8 {
    const resolved = try std.Io.Dir.path.resolve(
        gpa,
        &.{ directories.working_directory, directories.home },
    );
    errdefer gpa.free(resolved);
    const canonical = std.Io.Dir.realPathFileAbsoluteAlloc(io, resolved, gpa) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return resolved,
        };
    defer gpa.free(canonical);
    const owned = try gpa.dupe(u8, canonical);
    gpa.free(resolved);
    return owned;
}

fn refreshBranch(self: *Controller) error{OutOfMemory}!void {
    if (self.startup == .run) return;
    const root = self.harness.loaded.project_instructions.projectRoot() orelse
        return self.setBranch(null);
    var maybe_head = try project.head(self.gpa, self.io, root);
    self.setBranch(if (maybe_head) |*head| head else null);
}

fn setBranch(self: *Controller, maybe_head: ?*const project.Head) void {
    if (maybe_head) |head| {
        if (self.branch()) |shown| if (std.mem.eql(u8, shown, head.name())) return;
        self.branch_head = head.*;
    } else {
        if (self.branch_head == null) return;
        self.branch_head = null;
    }
    self.changed();
}

fn branch(self: *const Controller) ?[]const u8 {
    return if (self.branch_head) |*head| head.name() else null;
}

fn reportStart(self: *Controller) !void {
    try self.reportLoad();
    if (self.choice.account == null) {
        if (self.notice == null) try self.setEventNotice(&.no_account);
        self.emit(&.{ .no_account = self.unloadedAccount() });
    }
}

fn reportLoad(self: *Controller) !void {
    const loaded = &self.harness.loaded;
    var config_reports = try loaded.config.reports(self.gpa, .{
        .effort = self.choice.effort,
        .required_capped = loaded.required_capped,
    });
    defer config_reports.deinit(self.gpa);
    try self.recordReports(&config_reports);
    try self.recordReports(&loaded.sandbox_reports);
    try self.recordReports(&loaded.config.user_instructions.reports);
    try self.recordReports(&loaded.project_instructions.reports);
    try self.recordReports(&loaded.skill_registry.reports);
}

fn adoptReload(self: *Controller) !void {
    const config = &self.harness.loaded.config;
    self.account_registry.setTimeouts(&config.timeouts);
    try self.account_registry.setServers(config.servers);
    if (self.choice.account) |account| {
        if (self.choice.model) |*model| {
            self.choice.model = self.account_registry.findModel(account, model.name());
        }
    }
    self.clients.close();
    try self.refreshBranch();
    const shown = self.settings.display();
    self.settings.window_pages = config.window_pages;
    const display = self.settings.display();
    if (!std.meta.eql(shown, display)) self.emit(&.{ .display = display });
    try self.reportLoad();
}

fn applyStartupChoice(
    self: *Controller,
    maybe_account: ?usize,
    maybe_name: ?[]const u8,
) error{OutOfMemory}!bool {
    const account = maybe_account orelse return false;
    const requested = maybe_name orelse self.saved.model_names[account];
    if (self.startupLoadFailure(account, requested)) |failure| {
        try self.keepUnloadedChoice(&.{ .account = account, .server = failure.server }, requested);
        return true;
    }
    if (!self.account_registry.isAuthenticated(account)) return false;
    if (maybe_name) |name| {
        if (self.account_registry.findModel(account, name)) |model| {
            self.choice.selectModel(account, &model);
            return true;
        }
    }
    self.adopt(account);
    return true;
}

fn keepUnloadedChoice(
    self: *Controller,
    target: *const accounts.Registry.Target,
    maybe_name: ?[]const u8,
) error{OutOfMemory}!void {
    const model_name = if (maybe_name) |name| try self.gpa.dupe(u8, name) else null;
    self.dropUnloadedChoice();
    self.unloaded_choice = .{ .target = target.*, .model_name = model_name };
    self.adopt(null);
}

fn dropUnloadedChoice(self: *Controller) void {
    const choice = if (self.unloaded_choice) |*choice| choice else return;
    if (choice.model_name) |name| self.gpa.free(name);
    self.unloaded_choice = null;
}

fn startupLoadFailure(
    self: *Controller,
    account: usize,
    maybe_name: ?[]const u8,
) ?Refusal.Unloaded {
    const server = if (self.account_registry.hostsServers(account))
        accounts.Servers.serverOf(maybe_name orelse return null)
    else
        null;
    const target = self.registryTarget(account, server) orelse return null;
    return self.targetLoadFailure(&target);
}

fn targetLoadFailure(self: *Controller, target: *const accounts.Registry.Target) ?Refusal.Unloaded {
    const registry = &self.account_registry;
    if (registry.signedIn(target)) return null;
    const cause = registry.targetLoadError(target) orelse return null;
    return .{ .account = target.account, .server = target.server, .cause = cause };
}

fn unloadedAccount(self: *Controller) ?Refusal.Unloaded {
    const choice = if (self.unloaded_choice) |*choice| choice else return null;
    return self.targetLoadFailure(&choice.target);
}

const no_remembered_names: [query.account_count]?[]const u8 = @splat(null);

fn rememberedNames(self: *const Controller) *const [query.account_count]?[]const u8 {
    if (self.startup != .session) return &no_remembered_names;
    return &self.saved.model_names;
}

fn modelFacts(self: *Controller, account: usize) error{OutOfMemory}![]const query.Model {
    std.debug.assert(account < query.account_count);
    self.found_models.clearRetainingCapacity();
    self.model_facts.clearRetainingCapacity();
    try self.account_registry.listModels(account, &self.found_models, self.gpa);
    try self.model_facts.ensureTotalCapacity(self.gpa, self.found_models.items.len);
    for (self.found_models.items) |*model|
        self.model_facts.appendAssumeCapacity(query.modelOf(account, model));
    return self.model_facts.items;
}

fn turnFacts(self: *Controller) error{OutOfMemory}![]const query.Turn {
    const turns = self.turns.all();
    try self.turn_facts.resize(self.gpa, turns.len);
    var dropped = false;
    var first = turns.len;
    for (0..turns.len) |offset| {
        const index = turns.len - 1 - offset;
        dropped = dropped or turns[index].mutated;
        const prompt = turns[index].prompt orelse continue;
        first -= 1;
        self.turn_facts.items[first] = .{
            .id = turns[index].id,
            .prompt = prompt,
            .drops_mutating_turn = dropped,
        };
    }
    return self.turn_facts.items[first..];
}

fn skillFacts(self: *Controller) error{OutOfMemory}![]const query.Skill {
    const items = self.harness.loaded.skill_registry.items();
    self.skill_facts.clearRetainingCapacity();
    try self.skill_facts.ensureTotalCapacity(self.gpa, items.len);
    for (items) |*skill| self.skill_facts.appendAssumeCapacity(.{
        .name = skill.name,
        .description = skill.description,
        .user_invocable = skill.user_invocable,
    });
    return self.skill_facts.items;
}

fn keyText(self: *Controller, requested: *const Command.Target) error{OutOfMemory}!?[]const u8 {
    if (self.key_read) |owned| self.gpa.free(owned);
    self.key_read = null;
    const target = self.registryTarget(requested.account, requested.server) orelse return null;
    self.key_read = try self.account_registry.storedKey(&target, self.gpa);
    return self.key_read;
}

fn serverFacts(self: *Controller) error{OutOfMemory}![]const query.Server {
    const entries = self.account_registry.serverEntries();
    self.server_facts.clearRetainingCapacity();
    try self.server_facts.ensureTotalCapacity(self.gpa, entries.len);
    for (entries) |*entry| self.server_facts.appendAssumeCapacity(query.serverOf(entry));
    return self.server_facts.items;
}

fn registryTarget(
    self: *Controller,
    account: usize,
    server: ?[]const u8,
) ?accounts.Registry.Target {
    if (account >= query.account_count) return null;
    const hosts = self.account_registry.hostsServers(account);
    const text = server orelse return if (hosts) null else .{ .account = account };
    if (!hosts) return null;
    const name = accounts.Servers.Name.init(text) orelse return null;
    for (self.account_registry.serverEntries()) |*entry| {
        if (!std.mem.eql(u8, entry.server.name, text)) continue;
        return .{ .account = account, .server = name };
    }
    return null;
}

fn nameText(name: *const ?accounts.Servers.Name) ?[]const u8 {
    return if (name.*) |*value| value.text() else null;
}

fn sameServer(left: *const ?accounts.Servers.Name, right: *const ?accounts.Servers.Name) bool {
    const held = nameText(left) orelse return right.* == null;
    const other = nameText(right) orelse return false;
    return std.mem.eql(u8, held, other);
}

fn sync(self: *Controller) !void {
    const shown = self.surface.choice;
    self.surface.showChoice(&self.choice);
    self.clients.select(&self.account_registry, self.choice.account) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SignedOut => {
            self.adopt(null);
            self.surface.showChoice(&self.choice);
        },
    };
    if (self.choice.account != null) self.dropUnloadedChoice();
    if (!shown.eql(&self.choice)) self.changed();
    try self.configure();
    try self.recordState();
}

fn configure(self: *Controller) !void {
    const current = self.clients.current orelse return;
    const model = if (self.choice.model) |*model| model else return;
    if (self.clients.configured) |*configured| {
        if (configured.eql(&self.choice)) return;
    }
    const account_id = accounts.Account.table[current.account].id;
    const model_value = try self.gpa.print("{s}/{s}", .{ account_id, model.name() });
    defer self.gpa.free(model_value);
    const variables = tools.Context.sessionVariables(model_value, self.choice.effort);
    try self.session.send(&.{ .configure = .{
        .provider = current.client.provider(),
        .account = account_id,
        .model = model.name(),
        .effort = self.choice.fold(),
        .tokens_max = model.tokens_max,
        .context_window = model.context_window,
        .pause_on_pressure = self.startup == .session,
        .system = self.harness.loaded.system,
        .variables = &variables,
        .retry = self.harness.loaded.config.retry,
    } });
    self.clients.addSetup(&self.choice);
}

fn stateAccount(self: *const Controller) ?usize {
    if (self.unloaded_choice != null) return self.saved.start.account;
    return self.choice.account;
}

fn recordState(self: *Controller) !void {
    if (self.startup != .session or self.resumed_choice) return;
    const account = self.stateAccount() orelse return;
    self.saved.record(account, self.choice.modelName(), self.choice.effort) catch |err|
        try self.reportStateSaveFailure(err);
}

fn reportStateSaveFailure(self: *Controller, err: accounts.json_store.SaveError) !void {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StoreBusy => return self.recordEvent(&.choices_busy),
        error.CorruptStore => return self.recordEvent(&.{ .choices_corrupt = self.saved.path }),
        inline else => |cause| comptime core.error_set.requireMember(
            accounts.json_store.FileError,
            cause,
        ),
    }
    try self.recordEvent(&.{ .choices_unsaved = .{
        .path = self.saved.path,
        .cause = @errorName(err),
    } });
}

fn dropOffer(self: *Controller) void {
    const offer = self.offer orelse return;
    offer.deinit(self.gpa);
    self.offer = null;
}

fn nextOperation(self: *Controller) u64 {
    defer self.operation_next += 1;
    return self.operation_next;
}

fn refuse(self: *Controller, refusal: Refusal) void {
    self.response.refusal = refusal;
}

fn refuseBusy(self: *Controller) bool {
    if (self.work == .idle) return false;
    self.refuse(.busy);
    return true;
}

fn refusePrerequisite(self: *Controller) !bool {
    if (self.clients.configured == null or !self.clients.configured.?.eql(&self.choice))
        try self.sync();
    if (self.choice.account == null or self.clients.current == null) {
        self.refuse(if (self.unloadedAccount()) |failure|
            .{ .account_unloaded = failure }
        else
            .signed_out);
        return true;
    }
    if (self.choice.model == null) {
        self.refuse(.no_model);
        return true;
    }
    return false;
}

fn sendMessage(self: *Controller, text: []const u8) !void {
    if (self.refuseBusy()) return;
    if (try self.refusePrerequisite()) return;
    try self.startUserTurn(text);
}

fn waitMessage(self: *Controller, waiting: *const Command.Waiting) !void {
    const turn = self.targetTurn(waiting.operation) orelse return self.refuse(.stale);
    if (turn.canceled) return self.refuse(.busy);
    try self.session.putWaiting(waiting.text);
    turn.waiting += 1;
}

fn returnMessages(self: *Controller, id: u64) error{OutOfMemory}!void {
    const turn = self.targetTurn(id) orelse return self.refuse(.stale);
    if (turn.waiting == 0) return self.refuse(.stale);
    try self.returnWaiting(turn);
}

fn resolveContext(self: *Controller, resolution: Command.Resolution) !void {
    const turn = self.targetTurn(resolution.operation) orelse return self.refuse(.stale);
    if (turn.context != .paused) return self.refuse(.stale);
    try self.session.send(&.{ .resolve_context = resolution.decision });
    turn.context = switch (resolution.decision) {
        .proceed => .normal,
        .handoff => .handoff,
    };
}

fn stopCommand(self: *Controller, stop: Command.Stop) void {
    if (self.targetTurn(stop.operation) == null) return self.refuse(.stale);
    const running = self.surface.live().runningCommand() orelse return self.refuse(.stale);
    const timing = running.timing orelse return self.refuse(.stale);
    if (timing.command_id != stop.command_id or !tools.process.stopCommand(stop.command_id))
        self.refuse(.stale);
}

fn targetTurn(self: *Controller, id: u64) ?*Work.Turn {
    const turn = switch (self.work) {
        .turn => |*turn| turn,
        .idle, .sign_in, .sign_out, .fetch => return null,
    };
    return if (turn.id == id) turn else null;
}

fn returnWaiting(self: *Controller, turn: *Work.Turn) error{OutOfMemory}!void {
    const texts = try self.takeWaiting();
    turn.waiting -= texts.len;
    if (texts.len > 0) self.emit(&.{ .messages_returned = texts });
}

fn takeWaiting(self: *Controller) error{OutOfMemory}![]const []const u8 {
    var texts = self.session.takeWaiting();
    errdefer core.Session.Waiting.release(self.gpa, &texts);
    const prefix = try self.returned.addManyAt(self.gpa, 0, texts.items.len);
    @memcpy(prefix, texts.items);
    texts.deinit(self.gpa);
    return prefix;
}

fn invokeSkill(self: *Controller, skill: *const Command.Skill) !void {
    if (self.refuseBusy()) return;
    const target = self.harness.loaded.skill_registry.get(skill.name) orelse
        return self.refuse(.unknown_target);
    const content = target.invoke(self.gpa, self.io, skill.arguments) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |known| return known,
        else => return self.refuse(.{ .skill_unreadable = .{ .name = target.name, .cause = err } }),
    };
    defer self.gpa.free(content);
    if (try self.refusePrerequisite()) return;
    const start = self.surface.transcript.entries().len;
    try self.surface.appendSkillNote(&.{ .name = target.name, .source = target.path });
    if (skill.arguments.len > 0) try self.surface.appendUser(skill.arguments);
    try self.runTurn(&.{ .text = content, .start = start, .prompt = skill.line });
}

fn newConversation(self: *Controller) !void {
    if (self.refuseBusy()) return;
    var guard: tools.SkillGuard = .{ .working_directory = self.working_directory };
    var loaded = try self.harness.load(self.gpa, self.io, &guard);
    const moved = self.saveReplacement(.clear, loaded.config.session_retain) catch |err| {
        loaded.deinit(self.gpa);
        return err;
    };
    self.harness.replace(self.gpa, self.io, loaded, &guard);
    try self.sendDurable(&.clear);
    self.clearConversation();
    try self.adoptReload();
    if (moved) self.emit(&.session_moved);
    try self.sync();
}

fn clearConversation(self: *Controller) void {
    self.dropOffer();
    self.turns.truncate(0);
    self.surface.clearConversation();
}

fn selectAccount(self: *Controller, target: *const accounts.Registry.Target) !void {
    if (self.refuseBusy()) return;
    const account = target.account;
    if (account >= query.account_count) return self.refuse(.unknown_target);
    if (self.choice.isActive(account) and
        (target.server == null or sameServer(&target.server, &self.choice.server)))
        return self.setEventNotice(&.{ .account_active = account });
    try self.account_registry.reloadRegistration(account);
    if (self.account_registry.isAuthenticated(account)) {
        self.adoptSignIn(target);
        self.resumed_choice = false;
        try self.recordEvent(&.{ .use_changed = self.currentUse() });
        return self.sync();
    }
    const row = &accounts.Account.table[account];
    if (row.hasLogin()) return self.startLogin(account);
    if (self.account_registry.loadError(account)) |err|
        return self.refuse(.{ .account_unloaded = .{ .account = account, .cause = err } });
    if (self.account_registry.lacksServers(account))
        return self.refuse(.{ .servers_missing = account });
    self.refuse(.signed_out);
}

fn currentUse(self: *Controller) Record.Event.Use {
    const account = self.choice.account.?;
    if (self.choice.modelName()) |model|
        return .{ .model = .{ .account = account, .model = model } };
    return .{ .account = .{
        .account = account,
        .server = nameText(&self.choice.server),
        .step = self.stepOf(&.{ .account = account, .server = self.choice.server }),
    } };
}

fn stepOf(self: *Controller, target: *const accounts.Registry.Target) Record.Event.Step {
    return if (self.account_registry.targetOffersModel(target)) .select_model else .fetch_models;
}

fn signOut(self: *Controller, target: *const Command.Target) !void {
    if (self.refuseBusy()) return;
    const account = target.account;
    const resolved = self.registryTarget(account, target.server) orelse
        return self.refuse(.unknown_target);
    if (!self.account_registry.signedIn(&resolved))
        return self.refuse(.unknown_target);
    if (self.choice.isActive(account) and sameServer(&resolved.server, &self.choice.server))
        self.clients.close();
    const maybe_removal = self.account_registry.startLogout(&resolved) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try self.setEventNotice(&.{ .sign_out_failed = .{ .local = @errorName(err) } });
        return self.sync();
    };
    if (maybe_removal) |removal| return self.signedOut(&resolved, .{ .removed = removal }, null);
    const id = self.nextOperation();
    self.work = .{ .sign_out = .{ .id = id, .account = account } };
    self.response.operation = id;
}

fn submitKey(self: *Controller, entry: *const Command.Key) !void {
    if (self.refuseBusy()) return;
    if (entry.account >= query.account_count) return self.refuse(.unknown_target);
    switch (accounts.Account.table[entry.account].credential) {
        .key => {},
        .login => return self.refuse(.unknown_target),
    }
    if (self.account_registry.lacksServers(entry.account))
        return self.refuse(.{ .servers_missing = entry.account });
    const target = self.registryTarget(entry.account, entry.server) orelse
        return self.refuse(.unknown_target);
    const value = std.mem.trim(u8, entry.value, &std.ascii.whitespace);
    if (value.len == 0 or std.mem.findAny(u8, value, &std.ascii.whitespace) != null)
        return self.refuse(.key_malformed);
    if (self.account_registry.holdsKey(&target, value)) return self.selectAccount(&target);
    try self.account_registry.send(&.{ .check_key = .{
        .account = entry.account,
        .server = target.server,
        .key = value,
    } });
    const id = self.nextOperation();
    self.work = .{ .sign_in = .{
        .id = id,
        .account = entry.account,
        .server = target.server,
    } };
    self.response.operation = id;
}

fn submitCallback(self: *Controller, callback: *const Command.Callback) !void {
    const sign_in = self.activeSignIn() orelse return self.refuse(.stale);
    if (sign_in.id != callback.operation) return self.refuse(.stale);
    if (self.paste_pending) return self.refuse(.busy);
    self.paste_pending = true;
    errdefer self.paste_pending = false;
    try self.account_registry.send(&.{ .paste = callback.line });
}

fn fetchModels(self: *Controller, requested: *const Command.Target) !void {
    if (self.refuseBusy()) return;
    const account = requested.account;
    const target = self.registryTarget(account, requested.server) orelse
        return self.refuse(.unknown_target);
    if (!self.account_registry.signedIn(&target)) return self.refuse(.signed_out);
    try self.account_registry.send(&.{ .fetch = target });
    const id = self.nextOperation();
    self.work = .{ .fetch = .{ .id = id, .account = account, .server = target.server } };
    self.response.operation = id;
}

fn selectModel(self: *Controller, choice: *const Command.ModelChoice) !void {
    if (self.refuseBusy()) return;
    if (choice.account >= query.account_count) return self.refuse(.unknown_target);
    if (!self.account_registry.isAuthenticated(choice.account)) return self.refuse(.signed_out);
    const model = self.account_registry.findModel(choice.account, choice.model) orelse
        return self.refuse(.unknown_target);
    if (self.choice.model) |*active| {
        if (self.choice.isActive(choice.account) and active.eql(&model))
            return self.setEventNotice(&.{ .model_active = .{
                .account = choice.account,
                .model = active.name(),
            } });
    }
    self.choice.selectModel(choice.account, &model);
    self.resumed_choice = false;
    try self.recordEvent(&.{ .use_changed = self.currentUse() });
    try self.sync();
}

fn setEffort(self: *Controller, level: core.Provider.Effort) !void {
    if (self.refuseBusy()) return;
    if (self.choice.effort == level) return self.setEventNotice(&.{ .effort_active = level });
    self.choice.effort = level;
    self.resumed_choice = false;
    try self.recordEvent(&.{ .effort_changed = level });
    try self.sync();
}

fn retry(self: *Controller) !void {
    if (self.refuseBusy()) return;
    const offer = self.offer orelse return self.refuse(.stale);
    const request = switch (offer) {
        .retry => |text| text,
        .removal => return self.refuse(.stale),
    };
    if (try self.refusePrerequisite()) return;
    const start = self.surface.transcript.entries().len;
    try self.runTurn(&.{ .text = request, .start = start, .prompt = null });
}

fn removeLastPrompt(self: *Controller, id: u64) !void {
    if (self.refuseBusy()) return;
    const offer = self.offer orelse return self.refuse(.stale);
    const last = self.turns.all().len - 1;
    if (offer != .removal or self.turns.all()[last].id != id) return self.refuse(.stale);
    const target: Rewind = if (offer.removal) |point| .{ .joined = point } else .{ .turn = last };
    try self.rewind(&target, false);
}

fn rewindTo(self: *Controller, id: u64) !void {
    if (self.refuseBusy()) return;
    const index = self.turns.find(id) orelse return self.refuse(.unknown_target);
    if (self.turns.all()[index].prompt == null) return self.refuse(.unknown_target);
    try self.rewind(&.{ .turn = index }, self.harness.loaded.config.session_retain);
    try self.sync();
}

fn rewind(self: *Controller, target: *const Rewind, retain: bool) !void {
    const turns = self.turns.all();
    const text = switch (target.*) {
        .turn => |index| turns[index].prompt.?,
        .joined => turns[turns.len - 1].joined.getLast(),
    };
    try self.returned.insert(self.gpa, 0, text);
    errdefer _ = self.returned.orderedRemove(0);
    const moved = try self.saveReplacement(.{ .rewind = target }, retain);
    try self.sendDurable(&.{ .rewind = target.sessionTarget() });
    self.response.recovered = switch (target.*) {
        .turn => |index| taken: {
            self.surface.rewind(turns[index..]);
            const prompt = self.turns.takePrompt(index);
            self.turns.truncate(index);
            break :taken prompt;
        },
        .joined => |point| taken: {
            self.surface.transcript.remove(.{
                .start = point.record,
                .end = turns[turns.len - 1].range.end,
            });
            break :taken self.turns.takeJoined(point);
        },
    };
    self.dropOffer();
    if (moved) self.emit(&.session_moved);
}

fn sendDurable(self: *Controller, command: *const core.Session.Command) !void {
    try self.session.send(command);
    self.commands_sent += 1;
}

fn startUserTurn(self: *Controller, text: []const u8) !void {
    const start = self.surface.transcript.entries().len;
    try self.surface.appendUser(text);
    try self.runTurn(&.{ .text = text, .start = start, .prompt = text });
}

fn runTurn(self: *Controller, turn: *const TurnStart) !void {
    std.debug.assert(self.work == .idle);
    try self.refreshBranch();
    const id = self.nextOperation();
    try self.turns.begin(&.{ .id = id, .start = turn.start, .prompt = turn.prompt });
    errdefer self.turns.truncate(self.turns.all().len - 1);
    const command: core.Session.Command = if (turn.prompt == null)
        .{ .retry = turn.text }
    else
        .{ .prompt = turn.text };
    self.session.requireCheckpoint(self.session_file != null);
    try self.sendDurable(&command);
    self.dropOffer();
    self.surface.beginTurn();
    self.work = .{ .turn = .{
        .id = id,
        .records_saved = self.surface.transcript.entries().len,
    } };
    self.response.operation = id;
}

fn cancelWork(self: *Controller, id: u64) !void {
    switch (self.work) {
        .idle => return self.refuse(.stale),
        inline .turn, .sign_in, .sign_out, .fetch => |*work, tag| {
            if (work.id != id) return self.refuse(.stale);
            if (work.canceled) return;
            work.canceled = true;
            if (tag == .turn) {
                if (work.context == .paused) work.context = .normal;
                try self.session.send(&.cancel);
                try self.returnWaiting(work);
            } else try self.account_registry.send(&.cancel);
        },
    }
}

fn applySessionEvent(self: *Controller, event: *const core.Session.Event) !void {
    switch (event.*) {
        .setup_dropped => |provider| return self.clients.release(provider),
        .tool_started => |*call| {
            const offered = self.harness.tool_registry.offered();
            if (core.Tool.executionOf(offered, call.name).mutates()) {
                self.turns.markMutated();
                if (self.activeTurn().last_join) |*point| point.mutated_after = true;
            }
        },
        .checkpoint => |revision| {
            self.revision_seen = revision;
            self.persist_pending = true;
            switch (self.work) {
                .turn => |*turn| turn.records_saved = self.surface.transcript.entries().len,
                .idle, .sign_in, .sign_out, .fetch => {},
            }
        },
        .message_joined => |text| {
            const turn = self.activeTurn();
            turn.waiting -= 1;
            const turns = self.turns.all();
            turn.last_join = .{
                .record = self.surface.transcript.entries().len,
                .mutated_before = turns[turns.len - 1].mutated,
            };
            try self.turns.join(text);
        },
        .model_served => |*served| {
            if (self.choice.account) |account| {
                if (self.choice.usesModel(account, served.requested) and
                    self.account_registry.listsAlias(account, served)) return;
            }
        },
        .context_paused => {
            const turn = self.activeTurn();
            if (!turn.canceled) turn.context = .paused;
        },
        .turn_ended => return self.applyTurnEnd(event),
        .text_started,
        .text,
        .reasoning_started,
        .reasoning,
        .tool_call_started,
        .tool_call_arguments,
        .tool_progress,
        .tool_result,
        .committed,
        .tail_discarded,
        .usage,
        .quota,
        .credits,
        .context,
        .context_note,
        .attempt_failed,
        .skill_loaded,
        .retry_started,
        => {},
    }
    _ = try self.surface.apply(event, self.surfaceTime());
}

fn applyTurnEnd(self: *Controller, event: *const core.Session.Event) !void {
    const returned = try self.takeWaiting();
    std.debug.assert(returned.len == self.activeTurn().waiting);
    const turn = self.activeTurn().*;
    self.work = .idle;
    const outcome = try self.surface.apply(event, self.surfaceTime()) orelse unreachable;
    try self.endTurn(&outcome, &turn);
    self.persist_pending = true;
    if (turn.unsaved) |cause| if (self.session_file) |*file| try self.recordEvent(&.{
        .session_unsaved = .{ .path = file.path, .cause = cause },
    });
    if (returned.len > 0) self.emit(&.{ .messages_returned = returned });
}

fn activeTurn(self: *Controller) *Work.Turn {
    return switch (self.work) {
        .turn => |*turn| turn,
        .idle, .sign_in, .sign_out, .fetch => unreachable,
    };
}

fn activeSignIn(self: *Controller) ?*Work.SignIn {
    return switch (self.work) {
        .sign_in => |*sign_in| sign_in,
        .idle, .turn, .sign_out, .fetch => null,
    };
}

fn activeFetch(self: *Controller) ?*Work.Fetch {
    return switch (self.work) {
        .fetch => |*fetch| fetch,
        .idle, .turn, .sign_in, .sign_out => null,
    };
}

fn changed(self: *Controller) void {
    self.revision +%= 1;
}

fn endTurn(self: *Controller, outcome: *const core.Session.Outcome, turn: *const Work.Turn) !void {
    self.turns.end(self.surface.transcript.entries().len);
    try self.refreshBranch();
    if (self.startup == .run and self.session_file == null) return;
    const turns = self.turns.all();
    switch (outcome.*) {
        .stopped, .exhausted => {},
        .canceled => if (turns[turns.len - 1].prompt != null) {
            self.offer = .{ .removal = turn.last_join };
        },
        .failed => |*failure| {
            if (turn.context != .handoff) try self.offerRetry(failure);
            if (self.startup == .session and failure.reason == .unauthorized) {
                const account = self.choice.account orelse return;
                const target: accounts.Registry.Target = .{
                    .account = account,
                    .server = self.choice.server,
                };
                if (try self.rejectKey(&target)) try self.recordEvent(&.{
                    .credential_reloaded = .{
                        .account = account,
                        .server = nameText(&target.server),
                        .next = if (turn.context == .handoff) .send_message else .retry_turn,
                    },
                });
            }
        },
    }
}

fn offerRetry(self: *Controller, failure: *const core.Provider.Failure) !void {
    const detailed = failure.message.len > 0;
    const request = try self.gpa.print(retry_request, .{
        failure.reason,
        if (detailed) "Details: " else "",
        failure.message,
        if (detailed) "\n" else "",
    });
    self.offer = .{ .retry = request };
}

fn rejectKey(self: *Controller, target: *const accounts.Registry.Target) !bool {
    const account = target.account;
    if (accounts.Account.table[account].hasLogin()) return false;
    if (!try self.account_registry.reloadKey(target)) {
        try self.recordEvent(&.{ .key_rejected = .{ .account = account, .key = .saved } });
        return false;
    }
    if (self.choice.isActive(account)) {
        self.clients.close();
        try self.sync();
    }
    return true;
}

fn handOff(self: *Controller, account: usize) !Record.Event.SignedOut.Next {
    self.dropUnloadedChoice();
    const kept = self.account_registry.isAuthenticated(account);
    self.adopt(if (kept) account else self.account_registry.firstAuthenticated());
    try self.sync();
    return if (self.choice.account == null) .none else .{ .use = self.currentUse() };
}

fn adopt(self: *Controller, maybe_account: ?usize) void {
    self.choice.adopt(&self.account_registry, &self.saved.model_names, maybe_account);
}

fn applyAccountsEvent(self: *Controller, event: *const accounts.Registry.Event) !void {
    switch (event.*) {
        .refused => unreachable,
        .authorization => |*authorization| try self.recordAuthorization(authorization),
        .browser_launch_failed => |account| try self.setEventNotice(&.{
            .browser_unopened = account,
        }),
        .paste_replayed => {
            self.paste_pending = false;
            self.emit(&.paste_replayed);
        },
        .paste_refused => |refusal| {
            self.paste_pending = false;
            try self.reportPasteRefusal(refusal);
        },
        .login_ended => |*ended| try self.finishLogin(ended),
        .logout_ended => |*ended| try self.finishLogout(ended),
        .fetch_ended => |*ended| try self.finishFetch(ended),
        .key_checked => |*ended| try self.finishCheck(ended),
    }
}

fn recordAuthorization(
    self: *Controller,
    authorization: *const accounts.Registry.Event.Authorization,
) !void {
    const sign_in = self.activeSignIn() orelse return;
    if (sign_in.account != authorization.account) return;
    const prompt: Record.Authorization = .{
        .account = authorization.account,
        .url = authorization.url,
        .code = authorization.code,
    };
    if (sign_in.record_index) |index| {
        if (sign_in.canceled) return;
        self.clearNotice();
        return self.surface.transcript.replaceAuthorization(index, &prompt);
    }
    try self.surface.appendAuthorization(&prompt);
    sign_in.record_index = self.surface.transcript.entries().len - 1;
}

fn reportPasteRefusal(self: *Controller, refusal: accounts.Registry.Event.Paste) !void {
    const account = (self.activeSignIn() orelse return).account;
    switch (refusal) {
        .not_waiting => try self.setEventNotice(&.{ .callback_unexpected = account }),
        .not_a_redirect => try self.setEventNotice(&.{ .callback_invalid = account }),
        .replay_failed => |err| {
            switch (err) {
                error.ConnectionRefused => {
                    self.emit(&.paste_replayed);
                    return self.setEventNotice(&.{ .callback_received = account });
                },
                inline else => |cause| comptime core.error_set.requireMember(
                    accounts.oauth.login.NetworkError,
                    cause,
                ),
            }
            try self.setEventNotice(&.{ .callback_unreplayed = .{
                .account = account,
                .cause = @errorName(err),
            } });
        },
    }
}

fn startLogin(self: *Controller, account: usize) !void {
    std.debug.assert(self.work == .idle);
    try self.account_registry.send(&.{ .login = account });
    const id = self.nextOperation();
    self.work = .{ .sign_in = .{
        .id = id,
        .account = account,
    } };
    self.response.operation = id;
}

fn finishLogin(self: *Controller, ended: *const accounts.Registry.Event.LoginEnd) !void {
    const sign_in = (self.activeSignIn() orelse return).*;
    if (sign_in.account != ended.account) return;
    self.work = .idle;
    self.clearNotice();
    const account = sign_in.account;
    const committed = ended.outcome catch |login_error| {
        const failure: Record.Event = .{
            .sign_in_failed = .from(account, login_error),
        };
        if (sign_in.record_index) |index| {
            try self.surface.replaceEvent(index, &failure);
        } else try self.setEventNotice(&failure);
        return self.emit(&.{ .sign_in_ended = .{
            .operation = sign_in.id,
            .account = account,
            .signed_in = false,
        } });
    };
    try self.completeSignIn(&sign_in, &committed);
}

fn adoptSignIn(self: *Controller, target: *const accounts.Registry.Target) void {
    const account = target.account;
    const server = if (target.server) |*server| server else return self.adopt(account);
    const current = if (self.unloaded_choice) |*blocked|
        if (blocked.target.account == account) blocked.model_name else null
    else if (self.choice.isActive(account))
        self.choice.modelName()
    else
        null;
    self.adoptServer(server, current);
}

fn adoptServer(
    self: *Controller,
    server: *const accounts.Servers.Name,
    preferred: ?[]const u8,
) void {
    const account = accounts.Account.server_row;
    const model = for ([_]?[]const u8{ preferred, self.saved.model_names[account] }) |maybe_name| {
        const name = maybe_name orelse continue;
        const host = accounts.Servers.serverOf(name) orelse continue;
        if (!std.mem.eql(u8, host, server.text())) continue;
        if (self.account_registry.findModel(account, name)) |found| break found;
    } else null;
    self.choice = .{
        .account = account,
        .server = server.*,
        .model = model,
        .effort = self.choice.effort,
    };
}

fn completeSignIn(
    self: *Controller,
    sign_in: *const Work.SignIn,
    committed: *const accounts.oauth.store.Commit,
) !void {
    const account = sign_in.account;
    const server = nameText(&sign_in.server);
    self.adoptSignIn(&.{ .account = account, .server = sign_in.server });
    self.resumed_choice = false;
    try self.sync();
    const signed_in: Record.Event = .{ .signed_in = .{
        .account = account,
        .server = server,
        .model = self.choice.modelName(),
    } };
    if (sign_in.record_index) |index| {
        try self.surface.replaceEvent(index, &signed_in);
    } else try self.recordEvent(&signed_in);
    switch (committed.*) {
        .saved => {},
        .memory_only => |*failure| try self.recordEvent(&.{
            .credentials_unsaved = .from(account, server, failure),
        }),
    }
    self.emit(&.{ .sign_in_ended = .{
        .operation = sign_in.id,
        .account = account,
        .server = sign_in.server,
        .signed_in = true,
    } });
}

fn finishCheck(self: *Controller, ended: *const accounts.Registry.Event.KeyEnd) !void {
    const sign_in = (self.activeSignIn() orelse return).*;
    if (sign_in.account != ended.account or !sameServer(&sign_in.server, &ended.server)) return;
    self.work = .idle;
    self.clearNotice();
    const account = sign_in.account;
    const server = nameText(&sign_in.server);
    const checked = ended.outcome catch |err| {
        const failure: Record.Event = switch (err) {
            error.Canceled => .{ .key_check_canceled = account },
            error.ModelListUnauthorized, error.KeyUnauthorized => .{
                .key_rejected = .{ .account = account, .key = .new },
            },
            else => .{ .key_unchecked = .{
                .account = account,
                .server = server,
                .cause = @errorName(err),
            } },
        };
        try self.setEventNotice(&failure);
        return self.emit(&.{ .sign_in_ended = .{
            .operation = sign_in.id,
            .account = account,
            .server = sign_in.server,
            .signed_in = false,
        } });
    };
    if (!sign_in.canceled) {
        if (Record.Event.fromRefresh(account, server, &checked.refresh)) |report|
            try self.recordEvent(&report);
    }
    try self.completeSignIn(&sign_in, &checked.commit);
}

fn endFetch(self: *Controller, fetch: *const Work.Fetch, listed: bool) void {
    self.emit(&.{ .fetch_ended = .{ .operation = fetch.id, .listed = listed } });
}

fn finishFetch(self: *Controller, ended: *const accounts.Registry.Event.FetchEnd) !void {
    const fetch = (self.activeFetch() orelse return).*;
    if (fetch.account != ended.account or !sameServer(&fetch.server, &ended.server)) return;
    const server = nameText(&fetch.server);
    self.work = .idle;
    const refresh = &ended.refresh;
    if (refresh.credential_failure == null and self.choice.isActive(fetch.account)) {
        self.clients.close();
        try self.sync();
    }
    if (fetch.canceled) return self.endFetch(&fetch, false);
    if (refresh.models_error) |err| std.debug.assert(err != error.Canceled);
    if (Record.Event.fromRefresh(fetch.account, server, refresh)) |report|
        try self.recordEvent(&report);
    self.endFetch(&fetch, refresh.models_error == null);
    const err = refresh.models_error orelse return;
    if (err != error.ModelListUnauthorized or refresh.credential_failure != null) return;
    switch (accounts.Account.table[fetch.account].model_source) {
        .openrouter => return,
        .messages, .chatgpt, .codex, .responses, .tinker, .mistral, .server => {},
    }
    const target: accounts.Registry.Target = .{ .account = fetch.account, .server = fetch.server };
    if (try self.rejectKey(&target)) try self.recordEvent(&.{ .credential_reloaded = .{
        .account = fetch.account,
        .server = server,
        .next = .{ .step = self.stepOf(&target) },
    } });
}

fn finishLogout(self: *Controller, ended: *const accounts.Registry.Event.LogoutEnd) !void {
    if (self.work != .sign_out or self.work.sign_out.account != ended.account) return;
    self.work = .idle;
    const release = ended.outcome.local catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try self.recordEvent(&.{ .sign_out_failed = .{ .registration = .{
            .account = ended.account,
            .cause = @errorName(err),
            .revocation = ended.outcome.remote,
        } } });
        return self.sync();
    };
    try self.signedOut(&.{ .account = ended.account }, release, ended.outcome.remote);
}

fn signedOut(
    self: *Controller,
    target: *const accounts.Registry.Target,
    local: accounts.Registry.LogoutResult.Release,
    revocation: ?accounts.oauth.store.Revocation,
) !void {
    const account = target.account;
    const active = self.choice.isActive(account);
    const serves_choice = sameServer(&target.server, &self.choice.server);
    const selected = if (self.unloaded_choice) |*unloaded|
        std.meta.eql(unloaded.target, target.*)
    else
        active and (serves_choice or !self.account_registry.isAuthenticated(account));
    const next: Record.Event.SignedOut.Next = if (selected)
        try self.handOff(account)
    else
        .unchanged;
    try self.recordEvent(&.{ .signed_out = .{
        .account = account,
        .server = nameText(&target.server),
        .local = switch (local) {
            .removed => |removed| .{ .removed = .{
                .models_remove_error = if (removed.models_remove_error) |err|
                    @errorName(err)
                else
                    null,
            } },
            .released_stale => .released_stale,
        },
        .revocation = revocation,
        .next = next,
    } });
    switch (next) {
        .unchanged => try self.sync(),
        .none => self.emit(&.{ .no_account = null }),
        .use => {},
    }
}

fn setEventNotice(self: *Controller, event: *const Record.Event) !void {
    try self.setNotice(&.{ .event = event.* });
}

fn setNotice(self: *Controller, notice: *const State.Notice) !void {
    const owned = try notice.dupe(self.gpa);
    if (self.notice) |*previous| previous.deinit(self.gpa);
    self.notice = owned;
    self.notice_id +%= 1;
    self.changed();
}

fn clearNotice(self: *Controller) void {
    if (self.notice) |*notice| notice.deinit(self.gpa);
    self.notice = null;
    self.notice_id +%= 1;
    self.changed();
}

fn recordReports(self: *Controller, reports: *const Reports) !void {
    for (reports.events()) |*event| try self.recordEvent(event);
}

fn recordEvent(self: *Controller, event: *const Record.Event) !void {
    try self.surface.appendEvent(event);
}

fn emit(self: *Controller, event: *const Event) void {
    self.publish();
    self.sink.emit(self.io, event);
}
fn publish(self: *Controller) void {
    const value = self.currentState();
    const mark: Mark = .{ .revision = self.revision, .work = value.work, .offer = value.offer };
    const unchanged = if (self.published) |published| std.meta.eql(mark, published) else false;
    self.published = mark;
    self.surface.flush(self.sink, if (unchanged) null else &value);
}
fn currentOffer(self: *const Controller) State.Offer {
    if (self.startup == .run) return .none;
    const offer = self.offer orelse return .none;
    return switch (offer) {
        .retry => .retry,
        .removal => |join| removal: {
            const turns = self.turns.all();
            const last = &turns[turns.len - 1];
            break :removal .{ .removal = .{
                .turn = last.id,
                .mutated = if (join) |point| point.mutated_after else last.mutated,
            } };
        },
    };
}
fn currentState(self: *const Controller) State {
    return .{
        .work = self.work.view(),
        .offer = self.currentOffer(),
        .notice = self.notice,
        .notice_id = self.notice_id,
        .choice = self.choice,
        .branch = self.branch(),
    };
}
fn nowMs(self: *Controller) i64 {
    return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
}
fn surfaceTime(self: *Controller) Surface.Time {
    return .{
        .awake_ms = self.nowMs(),
        .boot_ms = std.Io.Timestamp.now(self.io, .boot).toMilliseconds(),
    };
}
fn execute(self: *Controller, value: *const Command) !void {
    self.response = .{};
    if (self.session_file == null) self.releaseReturned();
    errdefer if (self.response.refusal == null) self.refuse(.unavailable);
    switch (self.startup) {
        .run => if (value.* != .cancel and value.* != .snapshot)
            return self.refuse(.unavailable),
        .session => {
            if (value.* == .dismiss_notice and value.dismiss_notice != self.notice_id)
                return self.refuse(.stale);
            const keep_notice = value.* == .refresh_project or value.* == .snapshot or
                value.* == .keep_interface or value.* == .end_session;
            if (self.notice != null and !keep_notice) self.clearNotice();
        },
    }
    switch (value.*) {
        .refresh_project => try self.refreshBranch(),
        .snapshot => try self.sendSnapshot(),
        .keep_interface => |*interface| try self.keepInterface(interface),
        .end_session => try self.endSession(),
        .dismiss_offer => self.dropOffer(),
        .dismiss_notice => {},
        .send_message => |text| try self.sendMessage(text),
        .wait_message => |*waiting| try self.waitMessage(waiting),
        .return_messages => |id| try self.returnMessages(id),
        .invoke_skill => |*skill| try self.invokeSkill(skill),
        .new_conversation => try self.newConversation(),
        .select_account => |account| try self.selectAccount(&.{ .account = account }),
        .sign_out => |*target| try self.signOut(target),
        .submit_callback => |*callback| try self.submitCallback(callback),
        .submit_key => |*entry| try self.submitKey(entry),
        .fetch_models => |*target| try self.fetchModels(target),
        .select_model => |*choice| try self.selectModel(choice),
        .set_effort => |level| try self.setEffort(level),
        .retry => try self.retry(),
        .remove_last_prompt => |id| try self.removeLastPrompt(id),
        .rewind => |id| try self.rewindTo(id),
        .cancel => |id| try self.cancelWork(id),
        .resolve_context => |resolution| try self.resolveContext(resolution),
        .stop_command => |stop| self.stopCommand(stop),
    }
}

fn sendSnapshot(self: *Controller) !void {
    const entries = self.surface.transcript.entries();
    const records = try self.gpa.alloc(Record, entries.len);
    defer self.gpa.free(records);
    for (entries, records) |*entry, *record| record.* = entry.record;
    const value: Snapshot = .{
        .records = records,
        .live = self.surface.live(),
        .statistics = self.surface.statistics,
        .state = self.currentState(),
        .settings = self.settings,
        .working_directory = self.working_directory,
        .home_directory = self.home_directory,
        .draft = self.kept.draft.items,
        .returned = self.returned.items,
        .resumed = self.resumed,
    };
    self.sink.emit(self.io, &.{ .snapshot = value });
}

fn keepInterface(self: *Controller, interface: *const Command.Interface) !void {
    if (self.returned.items.len > 0) self.persist_pending = true;
    self.releaseReturned();
    if (std.mem.eql(u8, self.kept.draft.items, interface.draft) and
        self.kept.verbose == interface.verbose and self.kept.raw == interface.raw) return;
    self.kept.draft.clearRetainingCapacity();
    try self.kept.draft.appendSlice(self.gpa, interface.draft);
    self.kept.verbose = interface.verbose;
    self.kept.raw = interface.raw;
    self.persist_pending = true;
}

fn endSession(self: *Controller) !void {
    if (self.refuseBusy()) return;
    const retain = self.harness.loaded.config.session_retain and self.turns.all().len > 0;
    const created = retain and self.session_file == null;
    if (created) self.session_file = try self.newSessionFile(null);
    errdefer if (created) self.emit(&.session_moved);
    const file = if (self.session_file) |*file| file else return;
    const bytes = if (retain) try self.settledSession(.conversation) orelse unreachable else null;
    defer if (bytes) |data| self.gpa.free(data);
    try self.saveFile(file, bytes);
    file.close(self.io, .release);
    self.session_file = null;
}

fn saveReplacement(self: *Controller, replacement: Replacement, retain: bool) !bool {
    const keep_file = switch (replacement) {
        .clear => retain,
        .rewind => self.harness.loaded.config.session_retain,
    };
    if (!self.resume_file and !keep_file) {
        if (self.session_file) |*file| {
            try self.saveFile(file, null);
            file.close(self.io, .release);
            self.session_file = null;
        }
        return false;
    }
    const bytes = if (replacement == .rewind or self.hasDraftOrReturnedText())
        try self.settledSession(.{ .replacement = replacement }) orelse unreachable
    else
        null;
    defer if (bytes) |data| self.gpa.free(data);
    const archive = retain and self.turns.all().len != 0;
    if (!archive) {
        if (self.session_file) |*file| {
            try self.saveFile(file, bytes);
            return false;
        }
    }
    var next = try self.newSessionFile(null);
    errdefer next.close(self.io, .delete);
    if (bytes != null) try self.saveFile(&next, bytes);
    if (archive) {
        const original = try self.settledSession(.conversation) orelse unreachable;
        defer self.gpa.free(original);
        var previous = self.session_file orelse try self.newSessionFile(null);
        errdefer if (self.session_file == null) previous.close(self.io, .delete);
        try self.saveFile(&previous, original);
        previous.close(self.io, .release);
    }
    self.session_file = next;
    return true;
}

fn saveFile(self: *Controller, file: *SessionFile, bytes: ?[]const u8) !void {
    const result = if (bytes) |data| file.write(self.io, data) else file.remove(self.io);
    result catch |err| {
        try self.recordEvent(&.{ .session_unsaved = .{
            .path = file.path,
            .cause = @errorName(err),
        } });
        return error.SessionUnsaved;
    };
    file.failed = false;
}

fn releaseReturned(self: *Controller) void {
    for (self.returned.items) |text| self.gpa.free(text);
    self.returned.clearRetainingCapacity();
}

fn releaseSession(self: *Controller) void {
    if (self.session_file) |*file| file.close(self.io, .release);
    self.session_file = null;
    self.releaseReturned();
    self.returned.deinit(self.gpa);
    self.kept.draft.deinit(self.gpa);
}

fn openSessionFile(self: *Controller, request: SessionFile.Request) !void {
    self.resume_file = self.harness.loaded.config.session_resume and request != .unresumable;
    switch (request) {
        .unresumable, .resumable => try self.createSessionFile(null),
        .@"resume" => |path| return self.resumeSessionFile(path),
    }
    const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
    try SessionFile.sweep(
        self.gpa,
        self.io,
        self.home_directory,
        self.harness.loaded.config.session_retention_days,
        now_ms,
    );
}

fn createSessionFile(self: *Controller, granted_id: ?[]const u8) !void {
    if (!self.resume_file and !self.harness.loaded.config.session_retain) return;
    const run_id = switch (self.startup) {
        .session => null,
        .run => granted_id orelse &SessionFile.randomId(self.io),
    };
    self.session_file = self.newSessionFile(run_id) catch |err| switch (err) {
        error.SessionUnsaved => return,
        error.OutOfMemory, error.Canceled => return err,
    };
}

fn newSessionFile(self: *Controller, run_id: ?[]const u8) !SessionFile {
    const file = SessionFile.create(self.gpa, self.io, self.home_directory, run_id);
    return file catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |known| return known,
        else => |cause| {
            const root = try SessionFile.directory(self.gpa, self.home_directory);
            defer self.gpa.free(root);
            try self.recordEvent(&.{ .session_unsaved = .{
                .path = root,
                .cause = @errorName(cause),
            } });
            return error.SessionUnsaved;
        },
    };
}

fn resumeSessionFile(self: *Controller, path: []const u8) !void {
    const absolute = try std.Io.Dir.path.resolve(self.gpa, &.{ self.working_directory, path });
    defer self.gpa.free(absolute);
    if (try self.restoreFrom(absolute)) |reason| {
        try self.setNotice(&.{ .resume_failed = .{ .path = path, .reason = reason } });
        return self.createSessionFile(null);
    }
    self.resume_file = true;
    self.resumed = true;
    try self.setNotice(&.resumed);
}

fn restoreFrom(
    self: *Controller,
    path: []const u8,
) error{ OutOfMemory, Canceled }!?SessionFile.Failure {
    const claimed = SessionFile.claim(self.gpa, self.io, path) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |known| return known,
        error.FileNotFound => return .missing,
        else => |cause| return .{ .lock_unavailable = @errorName(cause) },
    };
    var file = claimed orelse return .{ .lock_unavailable = null };
    defer if (self.session_file == null) file.close(self.io, .release);
    var loaded = try file.load(self.gpa, self.io);
    switch (loaded) {
        .failure => |reason| return reason,
        .content => |*parsed| {
            defer parsed.deinit();
            self.restoreSession(&parsed.value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidSession => return .{ .damaged = @errorName(err) },
            };
        },
    }
    file.has_snapshot = true;
    self.session_file = file;
    return null;
}

fn restoreSession(
    self: *Controller,
    content: *const SessionFile.Content,
) core.Session.RestoreError!void {
    const last_join = try validateSession(content);
    try self.session.restore(&content.durable);
    for (content.records) |*saved| try self.surface.transcript.restore(saved);
    var id_max: u64 = 0;
    for (content.turns) |*turn| {
        try self.turns.restore(turn);
        id_max = @max(id_max, turn.id);
    }
    self.operation_next = id_max +| 1;
    try self.restoreChoice(content);
    self.surface.statistics.context_tokens = content.context_tokens;
    if (content.offer) |offer| {
        const restored: Offer = switch (offer) {
            .retry => |text| .{ .retry = try self.gpa.dupe(u8, text) },
            .removal => .{ .removal = last_join },
        };
        self.offer = restored;
    }
    try self.kept.draft.appendSlice(self.gpa, content.draft);
    try self.returned.ensureTotalCapacity(self.gpa, content.waiting.len);
    for (content.waiting) |text| self.returned.appendAssumeCapacity(try self.gpa.dupe(u8, text));
    self.kept.verbose = content.verbose;
    self.settings.verbose = content.verbose;
    self.kept.raw = content.raw;
    self.settings.raw = content.raw;
    const last = if (content.turns.len > 0) &content.turns[content.turns.len - 1] else return;
    if (!last.ended) try self.closeInterruptedTurn(content);
}

fn validateSession(content: *const SessionFile.Content) error{InvalidSession}!?Turns.Join {
    if (content.server) |server| {
        const id = content.account orelse return error.InvalidSession;
        if (accounts.Account.index(id) != accounts.Account.server_row or
            !accounts.Servers.validName(server)) return error.InvalidSession;
    }
    const turns = content.turns;
    if (turns.len != content.durable.turn_count) return error.InvalidSession;
    var position: usize = 0;
    for (turns, 0..) |*turn, index| {
        const range = turn.range;
        if (range.start < position or range.end < range.start) return error.InvalidSession;
        if (range.end > content.records.len) return error.InvalidSession;
        if (!turn.ended and (index + 1 < turns.len or range.end != range.start or
            content.durable.items.len + content.durable.pending.len == 0))
            return error.InvalidSession;
        if (turn.prompt != null and !promptsTurn(content.durable.prompts, index))
            return error.InvalidSession;
        position = range.end;
    }
    const offer = content.offer orelse return null;
    switch (offer) {
        .retry => if (content.durable.items.len + content.durable.pending.len == 0)
            return error.InvalidSession,
        .removal => {
            if (turns.len == 0) return error.InvalidSession;
            const last = &turns[turns.len - 1];
            if (!last.ended or last.prompt == null) return error.InvalidSession;
            return last.lastJoin(content.records, &content.durable);
        },
    }
    return null;
}

fn promptsTurn(prompts: []const core.Session.Prompt, turn: usize) bool {
    for (prompts) |prompt| {
        if (prompt.turn == turn) return true;
    }
    return false;
}

fn restoreChoice(self: *Controller, content: *const SessionFile.Content) error{OutOfMemory}!void {
    self.choice.effort = content.effort;
    self.resumed_choice = true;
    const id = content.account orelse return;
    if (content.server) |name| {
        const server = accounts.Servers.Name.init(name).?;
        const target: accounts.Registry.Target = .{
            .account = accounts.Account.server_row,
            .server = server,
        };
        if (!self.account_registry.signedIn(&target))
            return self.keepUnloadedChoice(&target, content.model);
        return self.adoptServer(&server, content.model);
    }
    _ = try self.applyStartupChoice(accounts.Account.index(id), content.model);
}

fn closeInterruptedTurn(self: *Controller, content: *const SessionFile.Content) !void {
    const durable = &content.durable;
    for (durable.unfinished) |id| {
        const call = callOf(durable.pending, id) orelse continue;
        const execution = tools.Registry.execution(call.name) orelse .mutating;
        if (execution.mutates()) self.turns.markMutated();
        try self.surface.appendUnknownResult(&.{
            .call = call.*,
            .output = core.Session.Durable.interrupted_output,
        }, content.awake_ms);
    }
    const failure: core.Provider.Failure = .{ .reason = .interrupted };
    const transcript = &self.surface.transcript;
    try transcript.append(&.{ .event = .{ .request_failed = .from(&failure) } }, .{});
    transcript.closeWork(&.{ .time_ms = content.awake_ms, .status = .failed });
    self.turns.end(transcript.entries().len);
    self.dropOffer();
    const interrupted = content.turns[content.turns.len - 1];
    for (content.records[interrupted.range.start..]) |*record| {
        if (record.source != .user_note) continue;
        const note = record.source.user_note;
        if (note == .context and note.context == .handoff) return;
    }
    try self.offerRetry(&failure);
}

fn callOf(items: []const core.Conversation.Item, id: []const u8) ?*const core.Tool.Call {
    for (items) |*item| switch (item.*) {
        .tool_call => |*call| if (std.mem.eql(u8, call.id, id)) return call,
        .message, .reasoning, .tool_result => {},
    };
    return null;
}

fn hasDraftOrReturnedText(self: *const Controller) bool {
    return self.kept.draft.items.len > 0 or self.returned.items.len > 0;
}

fn persist(self: *Controller) error{OutOfMemory}!void {
    if (!self.persist_pending) return;
    const file = if (self.session_file) |*file| file else {
        self.persist_pending = false;
        return;
    };
    const bytes = if (self.turns.all().len > 0 or self.hasDraftOrReturnedText())
        try self.settledSession(.session) orelse return
    else
        null;
    defer if (bytes) |data| self.gpa.free(data);
    self.persist_pending = false;
    const result = if (bytes) |data| file.write(self.io, data) else file.remove(self.io);
    result catch |err| return self.reportUnsaved(file, @errorName(err));
    file.failed = false;
}

fn confirmCheckpoint(self: *Controller) void {
    const file = if (self.session_file) |*file| file else return;
    if (self.work != .turn or self.work.turn.canceled) return;
    self.session.confirmCheckpoint(self.revision_seen, !file.failed);
}

fn settledSession(self: *Controller, scope: Scope) error{OutOfMemory}!?[]u8 {
    var locked = self.session.lockDurable();
    defer self.session.unlockDurable();
    const settled = locked.handled == self.commands_sent and locked.revision == self.revision_seen;
    if (!settled and (scope == .session or self.work != .idle)) return null;
    if (scope == .conversation and locked.handled != self.commands_sent) {
        const turns = self.turns.all().len;
        const pending: core.Session.Rewind = if (locked.durable.turn_count > turns)
            .{ .turn = turns }
        else
            .last_joined;
        locked.durable = locked.durable.before(pending);
    }
    const context_tokens = if (settled) self.surface.statistics.context_tokens else null;
    return try self.encodeSession(&locked.durable, scope, context_tokens);
}

fn reportUnsaved(self: *Controller, file: *SessionFile, cause: []const u8) error{OutOfMemory}!void {
    if (file.failed) return;
    file.failed = true;
    switch (self.work) {
        .turn => |*turn| turn.unsaved = cause,
        .idle, .sign_in, .sign_out, .fetch => try self.recordEvent(&.{
            .session_unsaved = .{ .path = file.path, .cause = cause },
        }),
    }
}

fn encodeSession(
    self: *Controller,
    durable: *const core.Session.Durable,
    scope: Scope,
    context_tokens: ?u64,
) error{OutOfMemory}![]u8 {
    const gpa = self.gpa;
    const entries = self.surface.transcript.entries();
    const clearing = scope == .replacement and scope.replacement == .clear;
    const count = if (clearing) 0 else switch (self.work) {
        .turn => |turn| @min(turn.records_saved, entries.len),
        .idle, .sign_in, .sign_out, .fetch => entries.len,
    };
    var records: std.ArrayList(Transcript.Saved) = .empty;
    defer records.deinit(gpa);
    try records.ensureTotalCapacity(gpa, count);
    const transient = switch (self.work) {
        .sign_in => |sign_in| switch (accounts.Account.table[sign_in.account].credential) {
            .key => null,
            .login => |flow| switch (flow) {
                .chatgpt => sign_in.record_index,
                .claude, .console, .codex, .grok => null,
            },
        },
        .idle, .turn, .sign_out, .fetch => null,
    };
    for (entries[0..count], 0..) |*entry, index| {
        if (index != transient) records.appendAssumeCapacity(entry.saved());
    }
    const all_turns: []const Turns.Turn = if (clearing) &.{} else self.turns.all();
    const turns = try gpa.alloc(Turns.Saved, all_turns.len);
    defer gpa.free(turns);
    for (all_turns, turns) |*turn, *saved| saved.* = turn.saved();
    const returned: []const []const u8, const draft: []const u8 = switch (scope) {
        .session, .replacement => .{ self.returned.items, self.kept.draft.items },
        .conversation => .{ &.{}, "" },
    };
    var waiting = try self.session.copyWaiting();
    const owned_count = waiting.items.len;
    defer {
        waiting.shrinkRetainingCapacity(owned_count);
        core.Session.Waiting.release(gpa, &waiting);
    }
    try waiting.appendSlice(gpa, returned);
    const account, const server, const model_name = if (self.unloaded_choice) |*choice| .{
        query.accountId(choice.target.account),
        nameText(&choice.target.server),
        choice.model_name,
    } else .{ self.choice.accountId(), nameText(&self.choice.server), self.choice.modelName() };
    var content: SessionFile.Content = .{
        .awake_ms = self.nowMs(),
        .durable = durable.*,
        .records = records.items,
        .turns = turns,
        .account = account,
        .server = server,
        .model = model_name,
        .effort = self.choice.effort,
        .context_tokens = context_tokens,
        .offer = if (self.offer) |offer| switch (offer) {
            .retry => |text| .{ .retry = text },
            .removal => .removal,
        } else null,
        .waiting = waiting.items,
        .draft = draft,
        .verbose = self.kept.verbose,
        .raw = self.kept.raw,
    };
    if (scope == .replacement) {
        content.offer = null;
        switch (scope.replacement) {
            .clear => {
                var empty: core.Conversation = .init(self.io);
                defer empty.deinit(gpa);
                content.durable = .{
                    .items = &.{},
                    .cache_key = &empty.cache_key,
                    .prompts = &.{},
                    .turn_count = 0,
                    .measured = null,
                };
                content.context_tokens = 0;
                return SessionFile.encode(gpa, &content);
            },
            .rewind => |target| {
                content.durable = durable.before(target.sessionTarget());
                switch (target.*) {
                    .turn => |turn| {
                        for (0..turns.len - turn) |offset| {
                            const range = turns[turns.len - 1 - offset].range;
                            removeSaved(&records, range);
                        }
                        content.turns = turns[0..turn];
                    },
                    .joined => |point| removeSaved(&records, turns[turns.len - 1].trim(point)),
                }
                content.records = records.items;
                content.context_tokens = if (content.turns.len == 0) 0 else null;
            },
        }
    }
    return SessionFile.encode(gpa, &content);
}

fn removeSaved(records: *std.ArrayList(Transcript.Saved), range: Transcript.Range) void {
    records.replaceRangeAssumeCapacity(range.start, range.end - range.start, &.{});
}

test "controllers own frontend text and compose it with shared instructions and reference facts" {
    const gpa = std.testing.allocator;
    const frontend_instructions = try gpa.dupe(u8, "Use the desktop window.");
    defer gpa.free(frontend_instructions);
    const frontend_reference = try gpa.dupe(u8, "## Client controls\n\nUse the toolbar.");
    defer gpa.free(frontend_reference);
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .frontend = .{
            .instructions = frontend_instructions,
            .context_warning = core.testing.contextWarning,
            .reference = frontend_reference,
        },
        .replies = &.{
            .{ .body = testing.describe_call_stream },
            .{ .body = providers.testing.reply_stream },
            .{ .body = testing.describe_call_stream },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    @memset(frontend_instructions, 'x');
    @memset(frontend_reference, 'x');
    for (0..2) |round| {
        if (round > 0) try std.testing.expect(rig.send(&.new_conversation).accepted());
        const instructions = rig.controller.documents().system_prompt;
        try testing.expectContains(instructions, "You are a coding assistant.");
        try std.testing.expectEqual(@as(?usize, null), std.mem.find(u8, instructions, "terminal"));
        try testing.expectContains(instructions, "## Frontend\n\nUse the desktop window.");
        _ = rig.send(&.{ .send_message = "Describe the harness." });
        try rig.expectTurn(.stopped);
        const snapshot = try rig.snapshot();
        defer snapshot.deinit(gpa);
        const document = for (snapshot.records) |*record| {
            if (record.content == .tool_result) break record.content.tool_result.output.content;
        } else return error.TestExpectedDocument;
        try testing.expectContains(document, "## Config file");
        try testing.expectContains(document, "## Discovery");
        try testing.expectContains(document, "## Client controls\n\nUse the toolbar.");
        for ([_][]const u8{ "/model", "/effort", "/verbose", "Ctrl+D", "purple" }) |text|
            try std.testing.expect(std.mem.find(u8, document, text) == null);
    }
}

test "session startup exposes validated settings and acknowledges unchanged project refreshes" {
    var rig: testing.Rig = undefined;
    try rig.init(
        &.{ .config = "{\"interface\":{\"verbose\":true,\"raw\":true,\"window_pages\":64}}" },
    );
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), initial.records.len);
    try std.testing.expect(initial.settings.verbose);
    try std.testing.expect(initial.settings.raw);
    try std.testing.expectEqual(@as(usize, 64), initial.settings.window_pages);
    try std.testing.expectEqualStrings("main", initial.state.branch.?);
    for (0..2) |_| try std.testing.expect(rig.send(&.refresh_project).accepted());
    try rig.tree.write(".git/HEAD", "ref: refs/heads/changed\n");
    _ = rig.send(&.refresh_project);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("changed", snapshot.state.branch.?);
}

test "a clear reads the files again, reports them, and keeps the verbose value" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = "{\"interface\":{\"verbose\":true}}",
        .files = &.{.{ "AGENTS.md", "Old project rule." }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    try std.testing.expectEqual(@as(usize, 0), rig.controller.listSkills().len);

    try rig.tree.write("AGENTS.md", "New project rule.");
    try rig.tree.write("rules.md", "New user rule.");
    try rig.tree.skill(".agents/skills/fresh", &.{ .name = "fresh", .description = "Fresh." });
    try rig.tree.write(
        ".drinky/config.json",
        "{\"user_instructions\":[{\"path\":\"../rules.md\"}]," ++
            "\"required_skills\":[{\"glob\":\"**/*.zig\",\"skill\":\"fresh\"}]," ++
            "\"bash\":{\"timeout_ms\":300000}," ++
            "\"interface\":{\"verbose\":false,\"window_pages\":12},\"mystery\":1}",
    );
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    const adopted = try rig.eventOf(.display);
    defer adopted.deinit(gpa);
    try std.testing.expectEqualDeep(Settings.Display{ .window_pages = 12 }, adopted.display);
    const cleared = try rig.snapshot();
    defer cleared.deinit(gpa);
    try std.testing.expectEqualDeep(adopted.display, cleared.settings.display());
    try std.testing.expect(cleared.settings.verbose);
    try std.testing.expectEqualStrings(
        "mystery",
        testing.eventOf(cleared.records, .config_key_unknown).?.key,
    );
    const system = rig.controller.documents().system_prompt;
    for ([_][]const u8{
        "New project rule.",
        "New user rule.",
        "<name>fresh</name>",
        "<default_bash_timeout>5m 0s</default_bash_timeout>",
    }) |text| try testing.expectContains(system, text);
    try std.testing.expect(std.mem.find(u8, system, "Old project rule.") == null);
    try std.testing.expectEqualStrings("fresh", rig.controller.listSkills()[0].name);
    const required = rig.controller.documents().required_skills;
    try std.testing.expectEqual(@as(usize, 1), required.len);
    try std.testing.expectEqualStrings("fresh", required[0].skill);
    _ = rig.send(&.{ .send_message = "Task." });
    try rig.expectTurn(.stopped);
    try testing.expectContains(rig.transport.requests.items[0], "New project rule.");
}

test "a clear applies the changed request config, and a rewind of the next turn keeps the reports" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = "{\"request\":{\"attempts_max\":1,\"delay_ms_initial\":0,\"delay_ms_max\":0}}",
        .replies = &.{
            .{ .status = .internal_server_error },
            .{ .status = .internal_server_error },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Task." });
    try rig.expectTurn(.failed);
    try rig.tree.write(".drinky/config.json", "{\"request\":{\"attempts_max\":2," ++
        "\"delay_ms_initial\":0,\"delay_ms_max\":0,\"connect_timeout_ms\":4321},\"mystery\":1}");
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    _ = rig.send(&.{ .send_message = "Next task." });
    try rig.expectTurn(.stopped);
    try std.testing.expectEqualSlices(
        u64,
        &.{ 30_000, 4321, 4321 },
        rig.transport.timeouts_ms.items,
    );
    try std.testing.expect(rig.send(&.{ .rewind = rig.controller.listTurns()[0].id }).accepted());
    const rewound = try rig.snapshot();
    defer rewound.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), rewound.records.len);
    try std.testing.expectEqualStrings(
        "mystery",
        testing.eventOf(rewound.records, .config_key_unknown).?.key,
    );
}

test "a linked worktree starts with the saved effort of its main checkout" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .files = &.{
            .{ ".git/worktrees/next/HEAD", "ref: refs/heads/next\n" },
            .{ ".git/worktrees/next/commondir", "../..\n" },
            .{ "next/.git", "gitdir: ../.git/worktrees/next\n" },
        },
        .working_directory = "next",
    });
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("next", initial.state.branch.?);
    try std.testing.expectEqual(core.Provider.Effort.high, initial.state.choice.effort);
}

test "a session query during a turn preserves the streamed text in snapshots" {
    const prefix = "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m1\"" ++
        ",\"delta\":\"partial\"}\n\n";
    var transport: testing.StreamTransport = .{
        .prefix = prefix,
        .tail = "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m1\"" ++
            ",\"delta\":\" answer\"}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"" ++
            "m1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"" ++
            "type\":\"output_text\",\"text\":\"partial answer\"}]}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
    };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .transport = transport.transport() });
    defer rig.deinit();
    defer transport.released.set(std.testing.io);
    _ = rig.send(&.{ .send_message = "Task." });
    try transport.reached.wait(std.testing.io);
    const streamed = try rig.snapshot();
    defer streamed.deinit(std.testing.allocator);
    try std.testing.expectEqual(.turn, std.meta.activeTag(streamed.state.work));
    try testing.expectUsers(streamed.records, &.{"Task."});
    try std.testing.expectEqualStrings("partial", streamed.records[1].content.model.items);
    try std.testing.expect(try rig.controller.savedSession() == .none);
    transport.released.set(std.testing.io);
    try rig.expectTurn(.stopped);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expectEqual(.idle, std.meta.activeTag(ended.state.work));
    try std.testing.expectEqualStrings("partial answer", ended.records[1].content.model.items);
}

fn expectRefusal(response: Response, expected: Refusal) !void {
    const refusal = response.refusal orelse return error.TestExpectedRefusal;
    try std.testing.expectEqualDeep(expected, refusal);
}

test "native sign-in uses the supplied browser and loopback and ends before another operation" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .authenticated = false });
    defer rig.deinit();
    const lost = try rig.eventOf(.no_account);
    lost.deinit(std.testing.allocator);
    const started = rig.send(&.{ .select_account = accounts.testing.anthropic_claude });
    try std.testing.expect(started.accepted());
    const operation = started.operation.?;
    const signing_in = try rig.snapshot();
    defer signing_in.deinit(std.testing.allocator);
    try std.testing.expectEqual(.sign_in, std.meta.activeTag(signing_in.state.work));
    const sign_in = signing_in.state.work.sign_in;
    try std.testing.expectEqual(operation, sign_in.operation);
    try std.testing.expectEqual(accounts.testing.anthropic_claude, sign_in.account);
    try std.testing.expect(sign_in.callback);
    try expectRefusal(rig.send(&.{ .send_message = "Task." }), .busy);
    try expectRefusal(rig.send(&.{ .cancel = operation + 1 }), .stale);
    try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
    try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
    const ended = try rig.eventOf(.sign_in_ended);
    try std.testing.expectEqual(operation, ended.sign_in_ended.operation);
    try std.testing.expect(!ended.sign_in_ended.signed_in);
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
    try expectRefusal(rig.send(&.{ .cancel = operation }), .stale);
}

test "the authorization record keeps its typed content and its id through the sign-in end" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .authenticated = false });
    defer rig.deinit();
    _ = rig.send(&.{ .select_account = accounts.testing.anthropic_claude });
    const callback = try rig.callbackUrl();
    defer std.testing.allocator.free(callback);
    const shown = try rig.snapshot();
    defer shown.deinit(std.testing.allocator);
    const record = for (shown.records) |*record| {
        if (record.content == .authorization) break record;
    } else return error.TestExpectedAuthorization;
    const authorization = record.content.authorization;
    try std.testing.expectEqual(accounts.testing.anthropic_claude, authorization.account);
    try testing.expectContains(authorization.url, "https://claude.ai/oauth/authorize?");
    try std.testing.expect(authorization.code == null);
    _ = rig.send(&.{ .cancel = shown.state.work.operation().? });
    const idle = try rig.state(.idle);
    idle.deinit(std.testing.allocator);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    const replaced = for (ended.records) |*entry| {
        if (entry.id == record.id) break entry;
    } else return error.TestExpectedRecord;
    try std.testing.expectEqualDeep(Record.Event{ .sign_in_failed = .{
        .account = accounts.testing.anthropic_claude,
        .reason = .canceled,
        .cause = "Canceled",
    } }, replaced.content.event);
}

test "state-dependent refusals name their reason and change nothing" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try expectRefusal(rig.send(&.{ .invoke_skill = .{
        .name = "missing",
        .arguments = "",
        .line = "/skill:missing",
    } }), .unknown_target);
    try expectRefusal(rig.send(&.{ .rewind = 1 }), .unknown_target);
    try expectRefusal(rig.send(&.retry), .stale);
    try expectRefusal(rig.send(&.{ .remove_last_prompt = 1 }), .stale);
    try expectRefusal(rig.send(&.{ .cancel = 1 }), .stale);
    try expectRefusal(
        rig.send(&.{ .sign_out = .{ .account = accounts.testing.anthropic } }),
        .unknown_target,
    );
    try expectRefusal(rig.send(&.{ .submit_key = .{
        .account = accounts.testing.openai_codex,
        .value = "sk-plan",
    } }), .unknown_target);
    for ([_][]const u8{ " \n", "sk-a b", "sk-a\tb", "sk-a\nb" }) |value| try expectRefusal(
        rig.send(&.{ .submit_key = .{ .account = accounts.testing.xai, .value = value } }),
        .key_malformed,
    );
    try expectRefusal(rig.send(&.{ .select_model = .{
        .account = accounts.testing.openai,
        .model = "unknown",
    } }), .unknown_target);
    try expectRefusal(rig.send(&.{ .select_model = .{
        .account = accounts.testing.openai_codex,
        .model = "gpt-5.6-sol",
    } }), .signed_out);
    try expectRefusal(
        rig.send(&.{ .fetch_models = .{ .account = accounts.testing.openai_codex } }),
        .signed_out,
    );
    try expectRefusal(rig.send(&.{ .select_account = accounts.testing.xai }), .signed_out);
    const unchanged = try rig.snapshot();
    defer unchanged.deinit(std.testing.allocator);
    try std.testing.expect(initial.state.choice.eql(&unchanged.state.choice));
    try std.testing.expectEqual(@as(usize, 0), unchanged.records.len);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "the server account refuses its selection without servers and opens after a clear names one" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "server/llama", "none" }} });
    defer rig.deinit();
    const account = accounts.testing.server;
    try std.testing.expect(rig.controller.listAccounts()[account].servers_missing);
    try expectRefusal(
        rig.send(&.{ .select_account = account }),
        .{ .servers_missing = account },
    );
    try expectRefusal(
        rig.send(&.{ .submit_key = .{ .account = account, .server = "llama", .value = "other" } }),
        .{ .servers_missing = account },
    );
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);

    try rig.tree.write(
        ".drinky/config.json",
        "{\"servers\":{\"llama\":{\"base_url\":\"http://127.0.0.1:8080/v1\"}}}",
    );
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    const facts = rig.controller.listAccounts();
    try std.testing.expect(!facts[account].servers_missing);
    try std.testing.expect(facts[account].servers);
    try std.testing.expect(facts[account].authenticated);
    try std.testing.expect(rig.send(&.{ .select_account = account }).accepted());
}

test "only current direct Mistral aliases suppress substitutions after a restart and a refresh" {
    const listed =
        \\{"data":[{"id":"a","aliases":["b","c"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"b","aliases":["a","c"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"c","aliases":["a","b"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"d","aliases":["b"],
        \\"capabilities":{"completion_chat":true,"function_calling":true}}]}
    ;
    const independent =
        \\{"data":[{"id":"a","capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"b","capabilities":{"completion_chat":true,"function_calling":true}},
        \\{"id":"c","capabilities":{"completion_chat":true,"function_calling":true}}]}
    ;
    const metadata =
        \\{"models":{"c":{"id":"c","type":"chat","capabilities":{"tools":{"supported":true}}}}}
    ;
    const created = "data: {\"type\":\"response.created\",\"response\":{\"model\":\"";
    const reply = "\"}}\n\n" ++ providers.testing.reply_stream;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = listed },
        .{ .body = metadata },
        .{ .body = created ++ "b" ++ reply },
        .{ .body = created ++ "c" ++ reply },
        .{ .body = created ++ "d" ++ reply },
        .{ .body = independent },
        .{ .body = metadata },
        .{ .body = created ++ "b" ++ reply },
        .{ .body = created ++ "c" ++ reply },
    } });
    defer rig.deinit();
    const account = accounts.testing.mistral;
    try std.testing.expect(rig.send(&.{ .submit_key = .{
        .account = account,
        .value = "test",
    } }).accepted());
    const ended = try rig.eventOf(.sign_in_ended);
    defer ended.deinit(std.testing.allocator);
    try std.testing.expect(ended.sign_in_ended.signed_in);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = account,
        .model = "a",
    } }).accepted());
    try rig.restart(.unresumable);
    for (0..3) |_| {
        try std.testing.expect(rig.send(&.{ .send_message = "Task." }).accepted());
        try rig.expectTurn(.stopped);
    }
    const fetch = rig.send(&.{ .fetch_models = .{ .account = account } });
    try std.testing.expect(fetch.accepted());
    try expectFetchEnd(&rig, fetch.operation.?, true);
    for (0..2) |_| {
        try std.testing.expect(rig.send(&.{ .send_message = "Task." }).accepted());
        try rig.expectTurn(.stopped);
    }
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(snapshot.state.choice.usesModel(account, "a"));
    const expected = [_][]const u8{ "d", "b", "c" };
    var count: usize = 0;
    for (snapshot.records) |*record| {
        if (record.content != .event or record.content.event != .model_substituted) continue;
        const notice = record.content.event.model_substituted;
        try std.testing.expect(count < expected.len);
        try std.testing.expectEqualStrings("a", notice.requested);
        try std.testing.expectEqualStrings(expected[count], notice.served);
        count += 1;
    }
    try std.testing.expectEqual(expected.len, count);
}

test "a key of one server signs in that server, and its sign-out keeps the model of another" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "server/mlx", "sk-mlx" }},
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}," ++
            "\"mlx\":{\"base_url\":\"http://b/v1\"}}}",
        .replies = &.{.{ .body = "{\"data\":[{\"id\":\"qwen4\"}]}" }},
    });
    defer rig.deinit();
    const account = accounts.testing.server;
    try expectRefusal(
        rig.send(&.{ .submit_key = .{ .account = account, .value = "none" } }),
        .unknown_target,
    );
    try expectRefusal(
        rig.send(&.{ .submit_key = .{ .account = account, .server = "gone", .value = "none" } }),
        .unknown_target,
    );
    try expectRefusal(rig.send(&.{ .fetch_models = .{ .account = account } }), .unknown_target);
    try expectRefusal(
        rig.send(&.{ .fetch_models = .{ .account = account, .server = "llama" } }),
        .signed_out,
    );

    const started = rig.send(&.{ .submit_key = .{
        .account = account,
        .server = "llama",
        .value = "none",
    } });
    try std.testing.expect(started.operation != null);
    const ended = try rig.eventOf(.sign_in_ended);
    defer ended.deinit(std.testing.allocator);
    try std.testing.expect(ended.sign_in_ended.signed_in);
    try std.testing.expectEqualStrings("llama", ended.sign_in_ended.server.?.text());
    try std.testing.expect(std.mem.startsWith(
        u8,
        rig.transport.requests.items[0],
        "GET http://a/v1/models\nauthorization: Bearer none\n",
    ));
    const servers = rig.controller.listServers();
    try std.testing.expectEqual(@as(usize, 2), servers.len);
    try std.testing.expect(servers[0].authenticated and servers[1].authenticated);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = account,
        .model = "llama/qwen4",
    } }).accepted());

    try std.testing.expect(rig.send(&.{ .sign_out = .{
        .account = account,
        .server = "mlx",
    } }).accepted());
    try std.testing.expect(!rig.controller.listServers()[1].authenticated);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(snapshot.state.choice.usesModel(account, "llama/qwen4"));
    const signed_out = testing.eventOf(snapshot.records, .signed_out).?;
    try std.testing.expectEqualStrings("mlx", signed_out.server.?);
    try std.testing.expect(signed_out.next == .unchanged);
}

const server_options: testing.Rig.Options = .{
    .authenticated = false,
    .selected_account = accounts.testing.server,
    .remembered = &.{.{ .account = accounts.testing.server, .name = "b/m" }},
    .saving = .resumable,
    .config =
    \\{"session":{"resume":true},"servers":{
    \\  "a":{"base_url":"http://a/v1"},"b":{"base_url":"http://b/v1"}}}
    ,
    .keys = &.{ .{ "server/a", "old" }, .{ "server/b", "other" } },
    .models = &.{},
    .files = &.{.{
        ".drinky/models.json",
        \\{"server/a":{"base_url":"http://a/v1","models":[{"name":"a/m"}]},
        \\ "server/b":{"base_url":"http://b/v1","models":[{"name":"b/m"}]}}
    }},
    .replies = &.{.{ .body = providers.testing.reply_stream }},
};

test "an unchanged key switches to the named server and reports its own model step" {
    const account = accounts.testing.server;
    for ([_]Record.Event.Step{ .fetch_models, .select_model }) |step| {
        var options = server_options;
        if (step == .fetch_models) options.files = &.{.{
            ".drinky/models.json",
            \\{"server/b":{"base_url":"http://b/v1","models":[{"name":"b/m"}]}}
        }};
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        const before = try rig.snapshot();
        defer before.deinit(std.testing.allocator);
        try std.testing.expect(before.state.choice.usesModel(account, "b/m"));
        const selected = rig.send(&.{ .submit_key = .{
            .account = account,
            .server = "a",
            .value = "old",
        } });
        try std.testing.expect(selected.accepted() and selected.operation == null);
        const after = try rig.snapshot();
        defer after.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings("a", after.state.choice.server.?.text());
        try std.testing.expectEqual(null, after.state.choice.model);
        try expectRefusal(rig.send(&.{ .send_message = "Private." }), .no_model);
        try std.testing.expectEqual(0, rig.transport.requests.items.len);
        try std.testing.expectEqualDeep(Record.Event.Use{ .account = .{
            .account = account,
            .server = "a",
            .step = step,
        } }, testing.eventOf(after.records, .use_changed).?);
        if (step == .fetch_models) continue;
        const pick: Command.ModelChoice = .{ .account = account, .model = "a/m" };
        try std.testing.expect(rig.send(&.{ .select_model = pick }).accepted());
        try std.testing.expect(rig.send(&.{ .send_message = "Private." }).accepted());
        try rig.expectTurn(.stopped);
        try expectRequest(&rig, 0, "POST http://a/v1/responses\n");
        try expectRequest(&rig, 0, "authorization: Bearer old\n");
    }
}

test "a server key reload ignores sibling models and preserves a turn retry" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.server;
    const Rejection = enum { fetch, turn };
    for (std.enums.values(Rejection)) |rejection| {
        var options = server_options;
        if (rejection == .turn) options.remembered = &.{.{ .account = account, .name = "a/m" }};
        options.replies = &.{rejected_reply};
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        const keys = [_][2][]const u8{.{ "server/a", "new" }};
        try accounts.testing.saveKeys(gpa, std.testing.io, rig.tree.root, &keys);
        switch (rejection) {
            .fetch => {
                const target: Command.Target = .{ .account = account, .server = "a" };
                const started = rig.send(&.{ .fetch_models = target });
                try expectFetchEnd(&rig, started.operation.?, false);
            },
            .turn => {
                try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
                try rig.expectTurn(.failed);
            },
        }
        const after = try rig.snapshot();
        defer after.deinit(gpa);
        const models = rig.controller.listModels(account);
        try std.testing.expectEqual(1, models.len);
        try std.testing.expectEqualStrings("b/m", models[0].name);
        try std.testing.expectEqualDeep(Record.Event.Reload{
            .account = account,
            .server = "a",
            .next = if (rejection == .turn) .retry_turn else .{ .step = .fetch_models },
        }, testing.eventOf(after.records, .credential_reloaded).?);
    }
}

test "a resume replaces a missing model only with the project default of the same server" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.server;
    var options = server_options;
    options.remembered = &.{.{ .account = account, .name = "a/old" }};
    options.files = &.{.{
        ".drinky/models.json",
        \\{"server/a":{"base_url":"http://a/v1","models":[{"name":"a/old"}]}}
    }};
    for ([_][]const u8{ "a/new", "b/m" }) |name| {
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        const before = try rig.snapshot();
        defer before.deinit(gpa);
        try std.testing.expect(before.state.choice.usesModel(account, "a/old"));
        _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft", .verbose = false, .raw = false } });
        const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
        defer gpa.free(path);
        try rig.tree.write(".drinky/models.json",
            \\{"server/a":{"base_url":"http://a/v1","models":[{"name":"a/new"}]},
            \\ "server/b":{"base_url":"http://b/v1","models":[{"name":"b/m"}]}}
        );
        var defaults = try accounts.State.open(gpa, std.testing.io, &.{
            .directories = rig.created.directories,
            .project = rig.tree.root,
        });
        defer defaults.deinit();
        try defaults.record(account, name, .high);
        for (0..2) |_| {
            try rig.restart(.{ .@"resume" = path });
            const resumed = try rig.snapshot();
            defer resumed.deinit(gpa);
            try std.testing.expect(resumed.resumed);
            try std.testing.expectEqualStrings("a", resumed.state.choice.server.?.text());
            if (std.mem.eql(u8, name, "a/new")) {
                try std.testing.expect(resumed.state.choice.usesModel(account, "a/new"));
            } else {
                try expectRefusal(rig.send(&.{ .send_message = resumed.draft }), .no_model);
                try std.testing.expectEqual(0, rig.transport.requests.items.len);
            }
        }
    }
}

test "a resume keeps the selected server without a model despite a sibling project default" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.server;
    var options = server_options;
    options.replies = &.{
        .{ .body = "{\"data\":[]}" },
        .{ .body = providers.testing.reply_stream },
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    try replaceKeyForServerA(&rig);
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .no_model);
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Private.", .verbose = false, .raw = false } });
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed);
    try std.testing.expectEqualStrings("Private.", resumed.draft);
    try std.testing.expectEqualStrings("a", resumed.state.choice.server.?.text());
    const signed_in = testing.eventOf(resumed.records, .signed_in).?;
    try std.testing.expectEqualStrings("a", signed_in.server.?);
    try std.testing.expectEqual(null, signed_in.model);
    const remembered = rig.controller.listAccounts()[account].remembered.?;
    try std.testing.expectEqualStrings("b/m", remembered.model);
    try expectRefusal(rig.send(&.{ .send_message = resumed.draft }), .no_model);
    try std.testing.expectEqual(1, rig.transport.requests.items.len);

    try rig.tree.write(".drinky/auth.json",
        \\{"server/a":false,"server/b":{"api_key":"other"}}
    );
    try rig.restart(.{ .@"resume" = path });
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .{ .account_unloaded = .{
        .account = account,
        .server = accounts.Servers.Name.init("a").?,
        .cause = error.BadCredentials,
    } });
    try rig.tree.write(".drinky/auth.json",
        \\{"server/b":{"api_key":"other"}}
    );
    try rig.restart(.{ .@"resume" = path });
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .signed_out);

    try accounts.testing.saveKeys(gpa, std.testing.io, rig.tree.root, options.keys);
    try rig.restart(.{ .@"resume" = path });
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .no_model);
    try std.testing.expectEqual(1, rig.transport.requests.items.len);
    const pick: Command.ModelChoice = .{ .account = account, .model = "b/m" };
    try std.testing.expect(rig.send(&.{ .select_model = pick }).accepted());
    try rig.restart(.{ .@"resume" = path });
    try std.testing.expect(rig.send(&.{ .send_message = "Public." }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "POST http://b/v1/responses\n");
    try expectRequest(&rig, 1, "Public.");
    try std.testing.expect(std.mem.find(u8, rig.transport.requests.items[1], "Private.") == null);
}

fn replaceKeyForServerA(rig: *testing.Rig) !void {
    const started = rig.send(&.{ .submit_key = .{
        .account = accounts.testing.server,
        .server = "a",
        .value = "replacement",
    } });
    try std.testing.expect(started.operation != null);
    const ended = (try rig.eventOf(.sign_in_ended)).sign_in_ended;
    try std.testing.expect(ended.signed_in);
    try std.testing.expectEqualStrings("a", ended.server.?.text());
    try expectRequest(rig, 0, "GET http://a/v1/models\n");
}

test "a server key replacement never selects the remembered model of another server" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.server;
    const Start = enum { blocked, active, sibling };
    const cases = [_]struct { start: Start, empty: bool = false }{
        .{ .start = .blocked },
        .{ .start = .active },
        .{ .start = .blocked, .empty = true },
        .{ .start = .sibling },
    };
    for (cases) |case| {
        const resume_a = case.start != .sibling;
        const list = if (case.empty) "{\"data\":[]}" else "{\"data\":[{\"id\":\"m\"}]}";
        var options = server_options;
        if (resume_a) options.remembered = &.{.{ .account = account, .name = "a/m" }};
        options.replies = &.{ .{ .body = list }, .{ .body = providers.testing.reply_stream } };
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        if (resume_a) {
            _ = rig.send(&.{ .keep_interface = .{
                .draft = "Private.",
                .verbose = false,
                .raw = false,
            } });
            const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
            defer gpa.free(path);
            var defaults = try accounts.State.open(gpa, std.testing.io, &.{
                .directories = rig.created.directories,
                .project = rig.tree.root,
            });
            defer defaults.deinit();
            try defaults.record(account, "b/m", .high);
            if (case.start == .blocked) try rig.tree.write(".drinky/auth.json",
                \\{"server/a":false,"server/b":{"api_key":"other"}}
            );
            try rig.restart(.{ .@"resume" = path });
        }
        const before = try rig.snapshot();
        defer before.deinit(gpa);
        switch (case.start) {
            .blocked => try std.testing.expectEqual(null, before.state.choice.account),
            .active => try std.testing.expect(before.state.choice.usesModel(account, "a/m")),
            .sibling => try std.testing.expect(before.state.choice.usesModel(account, "b/m")),
        }
        const remembered = rig.controller.listAccounts()[account].remembered.?;
        try std.testing.expectEqualStrings("b/m", remembered.model);
        try replaceKeyForServerA(&rig);
        const after = try rig.snapshot();
        defer after.deinit(gpa);
        const signed_in = testing.eventOf(after.records, .signed_in).?;
        try std.testing.expectEqualStrings("a", signed_in.server.?);
        if (case.empty or !resume_a) {
            try std.testing.expectEqual(null, signed_in.model);
            try expectRefusal(rig.send(&.{ .send_message = "Private." }), .no_model);
            try std.testing.expectEqual(1, rig.transport.requests.items.len);
            if (case.empty) continue;
            const pick: Command.ModelChoice = .{ .account = account, .model = "a/m" };
            try std.testing.expect(rig.send(&.{ .select_model = pick }).accepted());
        }
        const text = if (resume_a) after.draft else "Private.";
        try std.testing.expect(rig.send(&.{ .send_message = text }).accepted());
        try rig.expectTurn(.stopped);
        try expectRequest(&rig, 1, "POST http://a/v1/responses\n");
        try expectRequest(&rig, 1, "authorization: Bearer replacement\n");
        try expectRequest(&rig, 1, "\"model\":\"m\"");
        try expectRequest(&rig, 1, "Private.");
        if (resume_a) try std.testing.expectEqualStrings("a/m", signed_in.model.?);
    }
}

test "a clear looks up the active server model again and drops one that the new base URL lacks" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "server/llama", "none" }},
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
    });
    defer rig.deinit();
    try rig.tree.write(
        ".drinky/models.json",
        "{\"server/llama\":{\"base_url\":\"http://a/v1\"," ++
            "\"models\":[{\"name\":\"llama/qwen4\"}]}}",
    );
    const account = accounts.testing.server;
    try std.testing.expectEqual(@as(usize, 1), rig.controller.listModels(account).len);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = account,
        .model = "llama/qwen4",
    } }).accepted());
    const medium: usize = @backingInt(core.Provider.Effort.medium);
    try std.testing.expectEqual(.medium, rig.controller.effort().folds.?[medium].?);

    try rig.tree.write(
        ".drinky/config.json",
        "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"," ++
            "\"efforts\":{\"low\":\"low\",\"high\":\"high\"}}}}",
    );
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    try std.testing.expectEqual(.low, rig.controller.effort().folds.?[medium].?);

    try rig.tree.write(
        ".drinky/config.json",
        "{\"servers\":{\"llama\":{\"base_url\":\"http://b/v1\"}}}",
    );
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    try std.testing.expect(rig.controller.effort().folds == null);
}

test "a server sign-out reports a locked list and restores the remembered sibling model" {
    const account = accounts.testing.server;
    var clock: core.testing.ClockIo = undefined;
    clock.init(std.testing.allocator);
    defer clock.deinit();
    var options = server_options;
    options.io = clock.io();
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .submit_key = .{
        .account = account,
        .server = "a",
        .value = "old",
    } }).accepted());
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .no_model);
    const lock = try rig.tree.tmp.dir.createFile(std.testing.io, ".drinky/models.json.lock", .{
        .lock = .exclusive,
    });
    defer lock.close(std.testing.io);
    try std.testing.expect(rig.send(&.{ .sign_out = .{
        .account = account,
        .server = "a",
    } }).accepted());
    try std.testing.expect(!rig.controller.listServers()[0].authenticated);
    const after = try rig.snapshot();
    defer after.deinit(std.testing.allocator);
    try std.testing.expect(after.state.choice.usesModel(account, "b/m"));
    try std.testing.expectEqualStrings("b", after.state.choice.server.?.text());
    try std.testing.expectEqualDeep(Record.Event.SignedOut{
        .account = account,
        .server = "a",
        .local = .{ .removed = .{ .models_remove_error = "StoreBusy" } },
        .next = .{ .use = .{ .model = .{ .account = account, .model = "b/m" } } },
    }, testing.eventOf(after.records, .signed_out).?);
}

test "only a successful sign-out of the unloaded server removes it from the session file" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.server;
    const Logout = enum { sibling, failed, last };
    for (std.enums.values(Logout)) |logout| {
        var options = server_options;
        options.remembered = &.{.{ .account = account, .name = "a/m" }};
        options.store = "{\"server/a\":false}";
        options.keys = if (logout == .sibling) &.{.{ "server/b", "other" }} else &.{};
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        const blocked = try rig.eventOf(.no_account);
        defer blocked.deinit(gpa);
        try std.testing.expectEqualStrings("a", blocked.no_account.?.server.?.text());
        _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft", .verbose = false, .raw = false } });
        const keys = [_][2][]const u8{.{ "server/a", "new" }};
        try accounts.testing.saveKeys(gpa, std.testing.io, rig.tree.root, &keys);
        try std.testing.expect(rig.controller.listServers()[0].authenticated);
        if (logout == .failed) try rig.tree.write(".drinky/auth.json", "{");
        try std.testing.expect(rig.send(&.{ .sign_out = .{
            .account = account,
            .server = if (logout == .sibling) "b" else "a",
        } }).accepted());
        const after = try rig.snapshot();
        defer after.deinit(gpa);
        const bytes = try retainedSessionText(gpa, &rig);
        defer gpa.free(bytes);
        var loaded = try SessionFile.decode(gpa, bytes);
        defer loaded.content.deinit();
        const saved = &loaded.content.value;
        if (logout == .last) {
            try std.testing.expectEqual(null, saved.account);
            try std.testing.expectEqual(null, saved.server);
            try std.testing.expectEqual(null, saved.model);
            try std.testing.expect(testing.eventOf(after.records, .signed_out).?.next == .none);
        } else {
            try std.testing.expectEqualStrings("a", saved.server.?);
            try std.testing.expectEqualStrings("a/m", saved.model.?);
            if (logout == .failed) {
                try std.testing.expect(after.state.notice.?.event == .sign_out_failed);
            } else {
                const signed_out = testing.eventOf(after.records, .signed_out).?;
                try std.testing.expect(signed_out.next == .unchanged);
            }
        }
    }
}

test "a sign-out of the last server hands the choice to another account" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "server/llama", "none" }},
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
    });
    defer rig.deinit();
    const account = accounts.testing.server;
    try std.testing.expect(rig.send(&.{ .select_account = account }).accepted());
    const selected = try rig.snapshot();
    defer selected.deinit(std.testing.allocator);
    try std.testing.expect(selected.state.choice.isActive(account));

    try std.testing.expect(rig.send(&.{ .sign_out = .{
        .account = account,
        .server = "llama",
    } }).accepted());
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(snapshot.state.choice.isActive(accounts.testing.openai));
    const signed_out = testing.eventOf(snapshot.records, .signed_out).?;
    try std.testing.expect(signed_out.next == .use);
}

test "a sign-out of the active server keeps the account while another server has a key" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "server/llama", "none" }, .{ "server/mlx", "sk-mlx" } },
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}," ++
            "\"mlx\":{\"base_url\":\"http://b/v1\"}}}",
        .files = &.{.{
            ".drinky/models.json",
            "{\"server/llama\":{\"base_url\":\"http://a/v1\"," ++
                "\"models\":[{\"name\":\"llama/qwen4\"}]}}",
        }},
    });
    defer rig.deinit();
    const account = accounts.testing.server;
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = account,
        .model = "llama/qwen4",
    } }).accepted());

    try std.testing.expect(rig.send(&.{ .sign_out = .{
        .account = account,
        .server = "llama",
    } }).accepted());
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(snapshot.state.choice.isActive(account));
    try std.testing.expect(snapshot.state.choice.modelName() == null);
    const signed_out = testing.eventOf(snapshot.records, .signed_out).?;
    try std.testing.expectEqualStrings("llama", signed_out.server.?);
    try std.testing.expect(signed_out.next == .use);
}

test "a run on the server account without servers refuses its start" {
    try testing.Rig.expectStartupRefusal(&.{
        .keys = &.{.{ "server/llama", "none" }},
        .startup = .{ .run = .{
            .model = "server/llama/qwen4",
            .effort = .high,
            .prompt = "Task.",
        } },
    }, .{ .servers_missing = accounts.testing.server });
}

test "a run reports a key load error only for the requested server" {
    const server = accounts.testing.server;
    const malformed: StartupRefusal = .{ .account_unloaded = .{
        .account = server,
        .server = accounts.Servers.Name.init("a").?,
        .cause = error.BadCredentials,
    } };
    const cases = [_]struct { store: []const u8, refusal: StartupRefusal }{
        .{ .store = "{\"server/b\":false}", .refusal = .{ .signed_out = server } },
        .{ .store = "{\"server/a\":false}", .refusal = malformed },
        .{ .store = "{\"server/a\":{},\"server/b\":{\"api_key\":\"key\"}}", .refusal = malformed },
    };
    for (&cases) |*case| {
        try testing.Rig.expectStartupRefusal(&.{
            .authenticated = false,
            .config =
            \\{"servers":{"a":{"base_url":"http://a/v1"},"b":{"base_url":"http://b/v1"}}}
            ,
            .store = case.store,
            .startup = .{ .run = .{ .model = "server/a/m", .effort = .high, .prompt = "Task." } },
        }, case.refusal);
    }
}

test "a missing saved login permits another signed-in account at startup" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .selected_account = accounts.testing.openai_codex });
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.expect(initial.state.choice.usesModel(accounts.testing.openai, "gpt-5.6-sol"));
}

test "a server key load error blocks startup only for the remembered server" {
    const server = accounts.testing.server;
    const cases = [_]struct { model: ?[]const u8, blocked: bool, llama_signed_in: bool = false }{
        .{ .model = "llama/qwen4", .blocked = false },
        .{ .model = null, .blocked = false },
        .{ .model = "other/qwen4", .blocked = true },
        .{ .model = "other/qwen4", .blocked = true, .llama_signed_in = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .selected_account = server,
            .remembered = if (case.model) |name| &.{.{ .account = server, .name = name }} else &.{},
            .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}," ++
                "\"other\":{\"base_url\":\"http://b/v1\"}}}",
            .store = "{\"server/other\":{}}",
            .keys = if (case.llama_signed_in) &.{.{ "server/llama", "none" }} else &.{},
        });
        defer rig.deinit();
        const initial = try rig.snapshot();
        defer initial.deinit(std.testing.allocator);
        if (case.blocked) {
            try std.testing.expectEqual(null, initial.state.choice.account);
            try expectRefusal(rig.send(&.{ .send_message = "Private." }), .{
                .account_unloaded = .{
                    .account = server,
                    .server = accounts.Servers.Name.init("other").?,
                    .cause = error.BadCredentials,
                },
            });
        } else {
            try std.testing.expectEqual(accounts.testing.openai, initial.state.choice.account);
            try std.testing.expectEqualStrings("gpt-5.6-sol", initial.state.choice.modelName().?);
        }
    }
}

test "a resume keeps an invalid model name and its server error despite a new project default" {
    const gpa = std.testing.allocator;
    const server = accounts.testing.server;
    const name = "a/bad model";
    const draft = "Private.";
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .authenticated = false,
        .selected_account = server,
        .remembered = &.{.{ .account = server, .name = name }},
        .saving = .resumable,
        .config =
        \\{"session":{"resume":true},"servers":{
        \\  "a":{"base_url":"http://a/v1"},"b":{"base_url":"http://b/v1"}}}
        ,
        .store = "{\"server/a\":{}}",
        .keys = &.{.{ "server/b", "key" }},
        .models = &.{},
        .files = &.{.{
            ".drinky/models.json",
            \\{"server/b":{"base_url":"http://b/v1","models":[{"name":"b/m"}]}}
        }},
    });
    defer rig.deinit();
    const failure: Refusal.Unloaded = .{
        .account = server,
        .server = accounts.Servers.Name.init("a").?,
        .cause = error.BadCredentials,
    };
    const event = try rig.eventOf(.no_account);
    defer event.deinit(gpa);
    try std.testing.expectEqualDeep(@as(?Refusal.Unloaded, failure), event.no_account);
    try expectRefusal(rig.send(&.{ .send_message = draft }), .{ .account_unloaded = failure });
    _ = rig.send(&.{ .keep_interface = .{ .draft = draft, .verbose = false, .raw = false } });
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);

    var defaults = try accounts.State.open(gpa, std.testing.io, &.{
        .directories = rig.created.directories,
        .project = rig.tree.root,
    });
    defer defaults.deinit();
    try defaults.record(server, "b/m", .high);
    try rig.restart(.unresumable);
    const fresh = try rig.snapshot();
    defer fresh.deinit(gpa);
    try std.testing.expect(fresh.state.choice.usesModel(server, "b/m"));

    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed);
    try std.testing.expectEqualStrings(draft, resumed.draft);
    try expectRefusal(rig.send(&.{ .send_message = resumed.draft }), .{
        .account_unloaded = failure,
    });
    try std.testing.expectEqual(0, rig.transport.requests.items.len);
    const bytes = try retainedSessionText(gpa, &rig);
    defer gpa.free(bytes);
    var loaded = try SessionFile.decode(gpa, bytes);
    defer loaded.content.deinit();
    try std.testing.expectEqualDeep(@as(?[]const u8, name), loaded.content.value.model);
}

test "a failed load of the saved login blocks a turn until an explicit account selection" {
    const plan = accounts.testing.openai_codex;
    const api = accounts.testing.openai;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .selected_account = plan,
        .store = "{\"openai-codex\":{\"access\":\"incomplete\"}}",
        .models = &.{
            .{ .account = plan, .names = &.{"gpt-plan"} },
            .{ .account = api, .names = &.{"gpt-api"} },
        },
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, initial.state.choice.account);
    try std.testing.expect(initial.state.choice.model == null);
    const failure: Refusal.Unloaded = .{ .account = plan, .cause = error.BadCredentials };
    try expectRefusal(rig.send(&.{ .send_message = "Private." }), .{ .account_unloaded = failure });
    try std.testing.expectEqual(0, rig.transport.requests.items.len);

    try rig.restart(.unresumable);
    const event = try rig.eventOf(.no_account);
    try std.testing.expectEqualDeep(failure, event.no_account.?);
    const remembered = rig.controller.listAccounts()[plan].remembered.?;
    try std.testing.expectEqualStrings("gpt-plan", remembered.model);
    try std.testing.expect(rig.send(&.{ .select_account = api }).accepted());
    const selected = try rig.snapshot();
    defer selected.deinit(std.testing.allocator);
    try std.testing.expect(selected.state.choice.usesModel(api, "gpt-api"));
    try std.testing.expect(rig.send(&.{ .send_message = "Public." }).accepted());
    try rig.expectTurn(.stopped);
    try std.testing.expectEqual(1, rig.transport.requests.items.len);
}

test "an effort change keeps the saved login and model when the login fails to load" {
    const plan = accounts.testing.openai_codex;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .selected_account = plan,
        .store = "{\"openai-codex\":{}}",
        .models = &.{
            .{ .account = plan, .names = &.{"gpt-plan"} },
            .{ .account = accounts.testing.openai, .names = &.{"gpt-api"} },
        },
    });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .set_effort = .low }).accepted());
    const blocked = try rig.snapshot();
    defer blocked.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, blocked.state.choice.account);
    try std.testing.expectEqual(.low, blocked.state.choice.effort);

    var saved = try accounts.State.open(std.testing.allocator, std.testing.io, &.{
        .directories = rig.created.directories,
        .project = rig.tree.root,
    });
    defer saved.deinit();
    try std.testing.expectEqual(plan, saved.start.account);
    try std.testing.expectEqualStrings("gpt-plan", saved.model_names[plan].?);
    try std.testing.expectEqual(.low, saved.start.effort.?);
}

test "a resume keeps the saved login and model through a load failure and a repair" {
    const gpa = std.testing.allocator;
    var options = plan_options;
    options.config = testing.config_resume;
    options.saving = .resumable;
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft", .verbose = false, .raw = false } });
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    try rig.tree.write(".drinky/state.json", "{}");
    try rig.tree.write(".drinky/auth.json",
        \\{"openai-codex":{},"openai":{"api_key":"key"}}
    );
    try rig.restart(.{ .@"resume" = path });
    const blocked = try rig.snapshot();
    defer blocked.deinit(gpa);
    try std.testing.expect(blocked.resumed);
    try std.testing.expectEqual(null, blocked.state.choice.account);
    try rig.tree.write(".drinky/auth.json", accounts.testing.planStore("repaired"));
    try rig.restart(.{ .@"resume" = path });
    const repaired = try rig.snapshot();
    defer repaired.deinit(gpa);
    try std.testing.expect(repaired.state.choice.usesModel(
        accounts.testing.openai_codex,
        "gpt-5.6-sol",
    ));
}

test "resumes keep a blocked server model until repair or an explicit switch to another server" {
    const gpa = std.testing.allocator;
    const server = accounts.testing.server;
    const failure: Refusal.Unloaded = .{
        .account = server,
        .server = accounts.Servers.Name.init("llama").?,
        .cause = error.BadCredentials,
    };
    const broken =
        \\{"server/llama":false,"server/mlx":{"api_key":"sk-mlx"}}
    ;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .saving = .resumable,
        .config =
        \\{"session":{"resume":true},"servers":{
        \\  "llama":{"base_url":"http://a/v1"},"mlx":{"base_url":"http://b/v1"}}}
        ,
        .keys = &.{ .{ "server/llama", "none" }, .{ "server/mlx", "sk-mlx" } },
        .files = &.{.{
            ".drinky/models.json",
            \\{"server/llama":{"base_url":"http://a/v1","models":[{"name":"llama/qwen4"}]},
            \\ "server/mlx":{"base_url":"http://b/v1","models":[{"name":"mlx/qwen4"}]}}
        }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    var defaults = try accounts.State.open(gpa, std.testing.io, &.{
        .directories = rig.created.directories,
        .project = rig.tree.root,
    });
    defer defaults.deinit();
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = server,
        .model = "llama/qwen4",
    } }).accepted());
    var draft: []const u8 = "Draft";
    _ = rig.send(&.{ .keep_interface = .{ .draft = draft, .verbose = false, .raw = false } });
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    try defaults.record(server, "mlx/qwen4", .high);
    try rig.tree.write(".drinky/auth.json", broken);
    try rig.restart(.unresumable);
    const fresh = try rig.snapshot();
    defer fresh.deinit(gpa);
    try std.testing.expect(fresh.state.choice.usesModel(server, "mlx/qwen4"));
    for ([_][]const u8{ "First edit", "Second edit" }) |edit| {
        try rig.restart(.{ .@"resume" = path });
        const blocked = try rig.snapshot();
        defer blocked.deinit(gpa);
        try std.testing.expect(blocked.resumed);
        try std.testing.expectEqualStrings(draft, blocked.draft);
        try expectRefusal(rig.send(&.{ .send_message = "Private." }), .{
            .account_unloaded = failure,
        });
        try std.testing.expectEqual(null, blocked.state.choice.account);
        draft = edit;
        _ = rig.send(&.{ .keep_interface = .{ .draft = draft, .verbose = false, .raw = false } });
    }
    try std.testing.expectEqual(0, rig.transport.requests.items.len);
    try rig.tree.write(".drinky/auth.json",
        \\{"server/llama":{"api_key":"repaired"},"server/mlx":{"api_key":"sk-mlx"}}
    );
    try rig.restart(.{ .@"resume" = path });
    const repaired = try rig.snapshot();
    defer repaired.deinit(gpa);
    try std.testing.expectEqualStrings(draft, repaired.draft);
    try std.testing.expect(repaired.state.choice.usesModel(server, "llama/qwen4"));

    try rig.tree.write(".drinky/auth.json", broken);
    try rig.restart(.{ .@"resume" = path });
    const event = try rig.eventOf(.no_account);
    defer event.deinit(gpa);
    try std.testing.expectEqualDeep(failure, event.no_account.?);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = server,
        .model = "mlx/qwen4",
    } }).accepted());
    try std.testing.expect(rig.send(&.{ .send_message = "Public." }).accepted());
    try rig.expectTurn(.stopped);
    try std.testing.expectEqual(1, rig.transport.requests.items.len);
    try expectRequest(&rig, 0, "POST http://b/v1/responses");
    try expectRequest(&rig, 0, "Public.");
    try std.testing.expect(std.mem.find(u8, rig.transport.requests.items[0], "Private.") == null);
}

test "an account that failed to load refuses its selection and names the account and the error" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .store = "{\"xai\":{}}" });
    defer rig.deinit();
    try expectRefusal(
        rig.send(&.{ .select_account = accounts.testing.xai }),
        .{ .account_unloaded = .{
            .account = accounts.testing.xai,
            .cause = error.BadCredentials,
        } },
    );
}

test "a turn refuses send_message, and a waiting message joins after tool results or returns" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.write_call_stream, .hold = &hold },
        .{ .body = providers.testing.reply_stream },
        .{ .stall = &stall },
    } });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    const operation = rig.send(&.{ .send_message = "Task." }).operation.?;
    try hold.reached.wait(std.testing.io);
    try expectRefusal(rig.send(&.{ .send_message = "More." }), .busy);
    try std.testing.expect(sendWaiting(&rig, operation, "Also.").accepted());
    try expectRefusal(sendWaiting(&rig, operation + 1, "Other."), .stale);
    try expectWaiting(&rig, operation, 1);
    try expectRefusal(rig.send(&.{ .return_messages = operation + 1 }), .stale);
    try std.testing.expect(rig.send(&.{ .return_messages = operation }).accepted());
    try expectReturned(&rig, "Also.");
    try expectWaiting(&rig, operation, 0);
    try expectRefusal(rig.send(&.{ .return_messages = operation }), .stale);
    try std.testing.expect(sendWaiting(&rig, operation, "Again.").accepted());
    hold.released.set(std.testing.io);
    try rig.expectTurn(.stopped);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try testing.expectUsers(ended.records, &.{ "Task.", "Again." });
    try testing.expectContains(rig.transport.requests.items[1], "Again.");
    try expectRefusal(sendWaiting(&rig, operation, "Late."), .stale);

    const next = rig.send(&.{ .send_message = "Next." }).operation.?;
    try stall.reached.wait(std.testing.io);
    try std.testing.expect(sendWaiting(&rig, next, "Later.").accepted());
    rig.skip();
    try std.testing.expect(rig.send(&.{ .cancel = next }).accepted());
    const canceling = try rig.state(.turn);
    defer canceling.deinit(std.testing.allocator);
    const canceled: State.Work = .{ .turn = .{ .operation = next, .waiting = 0 } };
    try std.testing.expectEqual(canceled, canceling.work);
    try expectReturned(&rig, "Later.");
    try expectRefusal(sendWaiting(&rig, next, "Blocked."), .busy);
    try rig.expectTurn(.canceled);
    try expectRefusal(rig.send(&.{ .return_messages = next }), .stale);
}

test "a restart at the start of a mutating call recovers the pending call" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{
            .{ .body = testing.write_call_stream },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    const path = try gpa.dupe(u8, rig.controller.resumeFile().?);
    defer gpa.free(path);
    try std.testing.expect(rig.send(&.{ .send_message = "Write it." }).accepted());
    for (0..64) |_| {
        try rig.pump();
        if (rig.controller.listTurns()[0].drops_mutating_turn) break;
    } else return error.TestExpectedCall;
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.state.offer == .retry);
    try std.testing.expect(rig.controller.listTurns()[0].drops_mutating_turn);
    for (resumed.records) |*record| {
        if (record.content != .tool_result) continue;
        try std.testing.expectEqualStrings("write", record.content.tool_result.name);
        return std.testing.expect(record.content.tool_result.output.conditions.contains(.canceled));
    }
    return error.TestExpectedResult;
}

test "a mutating call cannot start if the session cannot save the pending call" {
    const io = std.testing.io;
    var vtable = io.vtable.*;
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .io = .{ .userdata = io.userdata, .vtable = &vtable },
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{
            .{ .body = testing.write_call_stream, .hold = &hold },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    defer hold.released.set(io);
    try std.testing.expect(rig.send(&.{ .send_message = "Write it." }).accepted());
    try hold.reached.wait(io);
    for (0..64) |_| {
        if (!rig.controller.savePending()) break;
        try rig.pump();
    } else return error.TestExpectedCheckpoint;
    vtable.dirRename = testing.refuseRename;
    hold.released.set(io);
    try rig.expectTurn(.stopped);
    try std.testing.expect(!rig.controller.listTurns()[0].drops_mutating_turn);
    try expectRequest(&rig, 1, "Drinky could not save the pending call");
}

test "cancel ends the wait for a pending call checkpoint without starting the tool" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{.{ .body = testing.write_call_stream }},
    });
    defer rig.deinit();
    const id = rig.send(&.{ .send_message = "Write it." }).operation.?;
    var calling = false;
    for (0..64) |_| {
        const mail = try rig.mail.getOne(std.testing.io);
        if (mail == .session and mail.session == .tool_call_started) calling = true;
        if (calling and mail == .session and mail.session == .checkpoint) {
            defer mail.deinit(std.testing.allocator);
            try std.testing.expect(rig.send(&.{ .cancel = id }).accepted());
            break;
        }
        rig.controller.receive(mail);
    } else return error.TestExpectedCheckpoint;
    try rig.expectTurn(.canceled);
    try std.testing.expect(!rig.controller.listTurns()[0].drops_mutating_turn);
}

test "a restart keeps returned messages until the client saves its draft" {
    const gpa = std.testing.allocator;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    const path = try gpa.dupe(u8, rig.controller.resumeFile().?);
    defer gpa.free(path);
    const id = rig.send(&.{ .send_message = "Task." }).operation.?;
    try stall.reached.wait(std.testing.io);
    try std.testing.expect(sendWaiting(&rig, id, "First.").accepted());
    try std.testing.expect(rig.send(&.{ .return_messages = id }).accepted());
    try std.testing.expect(sendWaiting(&rig, id, "Second.").accepted());
    try std.testing.expect(rig.send(&.{ .cancel = id }).accepted());
    try rig.expectTurn(.canceled);
    try rig.restart(.{ .@"resume" = path });
    const canceled = try rig.snapshot();
    defer canceled.deinit(gpa);
    const expected = [_][]const u8{ "Task.", "Second.", "First." };
    try std.testing.expectEqualDeep(expected[1..], canceled.returned);
    try std.testing.expect(rig.send(&.{ .remove_last_prompt = id }).accepted());
    try rig.restart(.{ .@"resume" = path });
    const recovered = try rig.snapshot();
    defer recovered.deinit(gpa);
    try std.testing.expectEqualDeep(&expected, recovered.returned);
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Edited.", .verbose = false, .raw = false } });
    try rig.restart(.{ .@"resume" = path });
    const edited = try rig.snapshot();
    defer edited.deinit(gpa);
    try std.testing.expectEqual(0, edited.returned.len);
    try std.testing.expectEqualStrings("Edited.", edited.draft);
}

fn sendWaiting(rig: *testing.Rig, operation: u64, text: []const u8) Response {
    return rig.send(&.{ .wait_message = .{ .operation = operation, .text = text } });
}

fn expectWaiting(rig: *testing.Rig, operation: u64, waiting: usize) !void {
    const current = try rig.snapshot();
    defer current.deinit(std.testing.allocator);
    const expected: State.Work = .{ .turn = .{ .operation = operation, .waiting = waiting } };
    try std.testing.expectEqual(expected, current.state.work);
}

fn expectReturned(rig: *testing.Rig, expected: []const u8) !void {
    const event = try rig.eventOf(.messages_returned);
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(1, event.messages_returned.len);
    try std.testing.expectEqualStrings(expected, event.messages_returned[0]);
}

test "model and effort changes during a turn are refused as busy and keep the choice" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .stall = &stall },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    const started = rig.send(&.{ .send_message = "Task." });
    try stall.reached.wait(std.testing.io);
    try expectRefusal(rig.send(&.{ .set_effort = .low }), .busy);
    try expectRefusal(rig.send(&.{ .select_model = .{
        .account = accounts.testing.openai,
        .model = "gpt-5.6-sol",
    } }), .busy);
    const current = try rig.snapshot();
    defer current.deinit(std.testing.allocator);
    try std.testing.expectEqual(.turn, std.meta.activeTag(current.state.work));
    try std.testing.expect(initial.state.choice.eql(&current.state.choice));
    try std.testing.expect(rig.send(&.{ .cancel = started.operation.? }).accepted());
    try expectRefusal(rig.send(&.{ .set_effort = .low }), .busy);
    try rig.expectTurn(.canceled);
    try std.testing.expect(rig.send(&.{ .send_message = "Next task." }).accepted());
    try rig.expectTurn(.stopped);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expect(initial.state.choice.eql(&ended.state.choice));
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "unchanged selections give notices, not records, and a completed turn leaves no notice" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();
    const initial = try rig.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.expectEqual(.high, initial.state.choice.effort);
    const cases = [_]struct { command: Command, notice: Record.Event }{
        .{
            .command = .{ .select_model = .{
                .account = accounts.testing.openai,
                .model = "gpt-5.6-sol",
            } },
            .notice = .{ .model_active = .{
                .account = accounts.testing.openai,
                .model = "gpt-5.6-sol",
            } },
        },
        .{
            .command = .{ .select_account = accounts.testing.openai },
            .notice = .{ .account_active = accounts.testing.openai },
        },
        .{ .command = .{ .set_effort = .high }, .notice = .{ .effort_active = .high } },
    };
    for (cases) |case| {
        errdefer std.debug.print("The {s} case failed.\n", .{@tagName(case.command)});
        try std.testing.expect(rig.send(&case.command).accepted());
        const current = try rig.snapshot();
        defer current.deinit(std.testing.allocator);
        try std.testing.expectEqualDeep(case.notice, current.state.notice.?.event);
        try std.testing.expectEqual(@as(usize, 0), current.records.len);
    }

    try std.testing.expect(rig.send(&.{ .send_message = "Task." }).accepted());
    try rig.expectTurn(.stopped);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expect(ended.state.notice == null);
}

test "model prerequisites refuse skills and retry offers" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "xai", "xai-key" }},
        .files = &.{.{
            ".agents/skills/demo/SKILL.md",
            "---\nname: demo\ndescription: Test skill.\n---\nFollow the skill.\n",
        }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .status = .bad_request, .body = "{}" },
        },
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Task." });
    try rig.expectTurn(.stopped);
    _ = rig.send(&.{ .send_message = "Task." });
    try rig.expectTurn(.failed);
    const selection = rig.send(&.{ .select_account = accounts.testing.xai });
    try std.testing.expect(selection.accepted());
    const selected = try rig.snapshot();
    defer selected.deinit(std.testing.allocator);
    try std.testing.expect(selected.state.choice.model == null);
    try std.testing.expect(selected.state.offer == .retry);
    try expectRefusal(rig.send(&.retry), .no_model);
    try expectRefusal(rig.send(&.{ .invoke_skill = .{
        .name = "demo",
        .arguments = "task",
        .line = "/skill:demo task",
    } }), .no_model);
    try expectRefusal(rig.send(&.{ .send_message = "Another task." }), .no_model);
    const unchanged = try rig.snapshot();
    defer unchanged.deinit(std.testing.allocator);
    try testing.expectUsers(unchanged.records, &.{ "Task.", "Task." });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "an empty prompt reports the refusal without returning a controller or sending a request" {
    try testing.Rig.expectStartupRefusal(&.{ .startup = .{ .run = .{
        .model = "openai/gpt-5.6-sol",
        .effort = .high,
        .prompt = "",
    } } }, .prompt_missing);
}

test "a new interactive session preserves an existing session on a random name collision" {
    try expectSessionCollision(&.session);
}

test "a standalone run preserves an existing session on a random name collision" {
    try expectSessionCollision(&.{ .run = .{
        .prompt = "New task.",
        .model = "openai/gpt-5.6-sol",
        .effort = .high,
    } });
}

fn expectSessionCollision(startup: *const Startup) !void {
    const collision = struct {
        fn random(_: ?*anyopaque, bytes: []u8) void {
            if (bytes.len == 8) @memset(bytes, 0xab) else std.testing.io.random(bytes);
        }
    };
    const io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.random = collision.random;
    const path = ".drinky/sessions/abababababababab.json";
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .io = .{ .userdata = io.userdata, .vtable = &vtable },
        .config = testing.config_retain,
        .files = &.{.{ path, "earlier session" }},
        .startup = startup.*,
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    if (startup.* == .run) try rig.expectTurn(.stopped);
    const gpa = std.testing.allocator;
    const dir = rig.tree.tmp.dir;
    const original = try dir.readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(original);
    try std.testing.expectEqualStrings("earlier session", original);
    try std.testing.expectError(error.FileNotFound, dir.access(io, path ++ ".lock", .{}));
    try std.testing.expect(rig.controller.sessionFile() == null);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(gpa);
    const failure = testing.eventOf(snapshot.records, .session_unsaved) orelse
        return error.TestExpectedRecord;
    try std.testing.expectEqualStrings(try rig.tree.path(".drinky/sessions"), failure.path);
    try std.testing.expectEqualStrings("PathAlreadyExists", failure.cause);
}

test "a retained run saves a tool result before the next reply and resumes as a session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_retain,
        .startup = .{ .run = .{
            .prompt = "Check the file.",
            .model = "openai/gpt-5.6-sol",
            .effort = .max,
        } },
        .replies = &.{
            .{ .body = testing.write_call_stream },
            .{ .body = providers.testing.reply_stream, .hold = &hold },
        },
    });
    defer rig.deinit();
    defer hold.released.set(io);
    const current = rig.controller.sessionFile() orelse return error.TestExpectedFile;
    const path = try gpa.dupe(u8, current);
    defer gpa.free(path);
    try std.testing.expect(rig.controller.resumeFile() == null);
    for (0..16) |_| {
        const event = try rig.eventOf(.append_record);
        defer event.deinit(gpa);
        if (event.append_record.content == .tool_result) break;
    } else return error.TestExpectedResult;
    try hold.reached.wait(io);
    const running = try rig.snapshot();
    defer running.deinit(gpa);
    try std.testing.expect(running.state.work == .turn);
    const bytes = try retainedSessionText(gpa, &rig);
    defer gpa.free(bytes);
    var saved = try SessionFile.decode(gpa, bytes);
    defer saved.content.deinit();
    const content = &saved.content.value;
    try std.testing.expect(!content.turns[0].ended);
    try std.testing.expectEqualStrings("Check the file.", content.turns[0].prompt.?);
    try std.testing.expectEqualStrings("write", content.durable.items[1].tool_call.name);
    try std.testing.expectEqualStrings("call_1", content.durable.items[2].tool_result.call_id);
    try std.testing.expectEqualStrings("write", content.records[1].source.tool_result.name);
    hold.released.set(io);
    try rig.expectTurn(.stopped);
    rig.created.startup = .session;
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try testing.expectUsers(resumed.records, &.{"Check the file."});
    try std.testing.expectEqual(.max, resumed.state.choice.effort);
    try std.testing.expectEqualStrings("done", resumed.records[2].content.model.items);
    try std.testing.expectEqual(@as(?u64, 12), resumed.statistics.context_tokens);
    try std.testing.expect(resumed.state.notice.? == .resumed);
}

test "only an isolated run skips discovery and omits paths but keeps the date and user text" {
    for (std.enums.values(tools.RunMode)) |mode| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .startup = .{ .run = .{
                .model = "openai/gpt-5.6-sol",
                .effort = .high,
                .prompt = "Compare /brief/path.",
                .mode = mode,
            } },
            .working_directory = "project-marker",
            .config =
            \\{"user_instructions":[{"path":"private-marker.md"}],
            \\ "required_skills":[{"glob":"**/*.marker","skill":"local"}]}
            ,
            .files = &.{
                .{ ".drinky/private-marker.md", "Keep /explicit/path and <tags>." },
                .{ "project-marker/AGENTS.md", "Project rule." },
                .{
                    ".agents/skills/global/SKILL.md",
                    "---\nname: global\ndescription: User skill.\n---\nBody.",
                },
                .{
                    "project-marker/.agents/skills/local/SKILL.md",
                    "---\nname: local\ndescription: Project skill.\n---\nBody.",
                },
            },
            .replies = &.{.{ .body = providers.testing.reply_stream }},
        });
        defer rig.deinit();
        try rig.expectTurn(.stopped);
        const documents = rig.controller.documents();
        const isolated = mode == .isolated;
        try std.testing.expectEqual(isolated, documents.project_instructions.len == 0);
        try std.testing.expectEqual(isolated, documents.skills.len == 0);
        try std.testing.expectEqual(isolated, documents.required_skills.len == 0);
        try std.testing.expectEqual(0, documents.required_missing.len);
        const request = rig.transport.requests.items[0];
        try testing.expectContains(request, "Compare /brief/path.");
        try testing.expectContains(request, "Keep /explicit/path and <tags>.");
        try testing.expectContains(request, "<current_date>");
        for ([_][]const u8{
            rig.tree.root,         "project-marker",    "private-marker.md",
            "<working_directory>", "<repository_root>", "<instruction_file path=",
            "Project rule.",       "User skill.",       "Project skill.",
            "**/*.marker",         "<required_skills>",
        }) |marker| {
            try std.testing.expectEqual(!isolated, std.mem.find(u8, request, marker) != null);
        }
    }
}

test "context_usage sees the calling reply's measurement before any warning" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.callStream("context_usage", null) },
        .{ .body = testing.callStream("context_usage", 42_123) },
        .{ .body = testing.callStream("context_usage", null) },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .send_message = "Review the changes." }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 0, "\"name\":\"context_usage\"");
    try expectRequest(&rig, 1, "Used at last measurement: unknown");
    const reading = "Used at last measurement: 42123 tokens\\nEstimated remaining: 157877 tokens";
    try expectRequest(&rig, 2, reading);
    const last = rig.transport.requests.items[3];
    try std.testing.expectEqual(2, std.mem.count(u8, last, reading));
    try std.testing.expect(std.mem.find(u8, last, "Remaining:") == null);
}

test "a critical run sends one warning and continues to run tools without a pause" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .startup = .{ .run = .{
            .model = "openai/gpt-5.6-sol",
            .effort = .high,
            .prompt = "Task.",
        } },
        .replies = &.{
            .{ .body = testing.callStream("describe_drinky", 184_000) },
            .{ .body = testing.callStream("write", 199_000) },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    const ended = try rig.turnEnd();
    defer ended.outcome.deinit(std.testing.allocator);
    defer std.testing.allocator.free(ended.answer);
    try std.testing.expect(ended.outcome == .stopped);
    try std.testing.expectEqualStrings("done", ended.answer);
    try expectRequest(&rig, 1, "Remaining: 16000");
    const last = rig.transport.requests.items[2];
    try std.testing.expectEqual(1, std.mem.count(u8, last, "Remaining:"));
    try std.testing.expectEqual(2, std.mem.count(u8, last, "\"type\":\"function_call_output\""));
}

fn awaitContextPause(rig: *testing.Rig) !u64 {
    for (0..64) |_| {
        const event = try rig.next();
        defer event.deinit(std.testing.allocator);
        if (event == .turn_ended) break;
        if (event != .state or event.state.work != .turn) continue;
        const turn = event.state.work.turn;
        if (turn.context_paused) return turn.operation;
    }
    return error.TestExpectedContextPause;
}

test "a handoff discards both sets of calls even if the model requests more tools" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.callStream("write", 184_000) },
        .{ .body = testing.callStream("write", 199_999) },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    const id = rig.send(&.{ .send_message = "Fix it." }).operation.?;
    const handoff: Command = .{ .resolve_context = .{ .operation = id, .decision = .handoff } };
    try expectRefusal(rig.send(&handoff), .stale);
    try std.testing.expectEqual(id, try awaitContextPause(&rig));
    const paused = try rig.snapshot();
    defer paused.deinit(gpa);
    try std.testing.expect(paused.state.work.turn.context_paused);
    try expectRefusal(rig.send(&.{ .resolve_context = .{
        .operation = id + 1,
        .decision = .proceed,
    } }), .stale);
    try std.testing.expect(sendWaiting(&rig, id, "Keep this.").accepted());
    try std.testing.expect(rig.send(&handoff).accepted());
    try expectRefusal(rig.send(&handoff), .stale);
    try rig.expectTurn(.failed);
    try expectReturned(&rig, "Keep this.");
    const failed = try rig.snapshot();
    defer failed.deinit(gpa);
    try std.testing.expect(failed.state.work == .idle and failed.state.offer == .none);
    try std.testing.expectEqual(0, failed.live.calls.len);
    try std.testing.expect(!rig.controller.listTurns()[0].drops_mutating_turn);
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try expectRequest(&rig, 1, "self-contained handoff addressed to the next agent");
    try expectRequest(&rig, 1, "\"name\":\"write\"");
    try std.testing.expect(std.mem.find(u8, rig.transport.requests.items[1], "Keep this.") == null);
    try std.testing.expect(rig.send(&.{ .send_message = "Follow up." }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 2, "Fix it.");
    try expectRequest(&rig, 2, "Follow up.");
    try std.testing.expect(std.mem.find(u8, rig.transport.requests.items[2], "call_1") == null);
}

test "a resume keeps context notes but a new turn still pauses and can be canceled" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{
            .{ .body = testing.callStream("read", 190_000) },
            .{ .body = providers.testing.replyStream("Next steps.") },
            .{ .body = testing.callStream("write", 199_000) },
        },
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Review." });
    const id = try awaitContextPause(&rig);
    try std.testing.expect(rig.send(&.{ .resolve_context = .{
        .operation = id,
        .decision = .handoff,
    } }).accepted());
    try rig.expectTurn(.stopped);
    const path = try gpa.dupe(u8, rig.controller.resumeFile().?);
    defer gpa.free(path);
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed and resumed.state.work == .idle);
    try std.testing.expectEqual(10_000, resumed.records[1].content.user_note.context.warning);
    try std.testing.expect(resumed.records[2].content.user_note.context == .handoff);
    _ = rig.send(&.{ .send_message = "Go on." });
    const next = try awaitContextPause(&rig);
    try std.testing.expect(rig.send(&.{ .cancel = next }).accepted());
    try expectRefusal(rig.send(&.{ .resolve_context = .{
        .operation = next,
        .decision = .proceed,
    } }), .stale);
    try rig.expectTurn(.canceled);
    try expectRequest(&rig, 2, "Next steps.");
    const canceled = try rig.snapshot();
    defer canceled.deinit(gpa);
    try std.testing.expect(!canceled.state.offer.removal.mutated);
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
}

test "a restart cannot replay an interrupted handoff as a turn with tools" {
    const gpa = std.testing.allocator;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{
            .{ .body = providers.testing.replyStream("First answer.") },
            .{ .body = testing.callStream("write", 190_000) },
            .{ .stall = &stall },
            .{ .body = testing.callStream("write", 191_000) },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Start." });
    try rig.expectTurn(.stopped);
    _ = rig.send(&.{ .send_message = "Review." });
    const id = try awaitContextPause(&rig);
    try std.testing.expect(rig.send(&.{ .resolve_context = .{
        .operation = id,
        .decision = .handoff,
    } }).accepted());
    try stall.reached.wait(std.testing.io);
    const active = try rig.snapshot();
    defer active.deinit(gpa);
    try std.testing.expect(active.records[4].content.user_note.context == .handoff);
    const path = try gpa.dupe(u8, rig.controller.resumeFile().?);
    defer gpa.free(path);
    try rig.restart(.{ .@"resume" = path });
    try std.testing.expect(stall.canceled);
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed and resumed.state.work == .idle);
    try std.testing.expect(testing.eventOf(resumed.records, .request_failed) != null);
    try std.testing.expect(resumed.state.offer == .none);
    try expectRefusal(rig.send(&.retry), .stale);
    try std.testing.expect(rig.send(&.{ .send_message = "Implement." }).accepted());
    const next = try awaitContextPause(&rig);
    const follow_up = rig.transport.requests.items[3];
    const prompt = std.mem.find(u8, follow_up, "Implement.") orelse return error.MissingPrompt;
    try testing.expectContains(follow_up[prompt..], "Remaining: 10000");
    try std.testing.expect(rig.send(&.{ .resolve_context = .{
        .operation = next,
        .decision = .proceed,
    } }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 4, "\"type\":\"function_call_output\"");
}

test "a failed handoff returns to the editor without a retry or a second pause" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.callStream("describe_drinky", 190_000) },
        .{ .status = .internal_server_error, .body = "down" },
    } });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Task." });
    const id = try awaitContextPause(&rig);
    try std.testing.expect(rig.send(&.{ .resolve_context = .{
        .operation = id,
        .decision = .handoff,
    } }).accepted());
    try rig.expectTurn(.failed);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expect(ended.state.work == .idle and ended.state.offer == .none);
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try std.testing.expect(testing.eventOf(ended.records, .request_failed) != null);
}

test "a failed run offers retry only after an interactive resume" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_retain,
        .startup = .{ .run = .{
            .model = "openai/gpt-5.6-sol",
            .effort = .high,
            .prompt = "Try this.",
            .mode = .isolated,
        } },
        .replies = &.{ rejected_reply, .{ .body = providers.testing.reply_stream } },
    });
    defer rig.deinit();
    try rig.expectTurn(.failed);
    const ended = try rig.snapshot();
    defer ended.deinit(gpa);
    try std.testing.expect(ended.state.offer == .none);
    try std.testing.expect(testing.eventOf(ended.records, .key_rejected) == null);
    try expectRefusal(rig.send(&.retry), .unavailable);
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    rig.created.startup = .session;
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.state.offer == .retry);
    try std.testing.expect(rig.send(&.retry).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "Try this.");
}

test "a run accepts only a cancel and a snapshot and offers prompt removal after resume" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_retain,
        .startup = .{ .run = .{
            .model = "openai/gpt-5.6-sol",
            .effort = .high,
            .prompt = "Task.",
            .mode = .read_only,
        } },
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    try stall.reached.wait(std.testing.io);
    const running = try rig.snapshot();
    defer running.deinit(std.testing.allocator);
    try expectRefusal(rig.send(&.{ .send_message = "More." }), .unavailable);
    try expectRefusal(
        rig.send(&.{ .select_account = accounts.testing.openai_codex }),
        .unavailable,
    );
    try cancelStalledTurn(&rig, running.state.work.operation().?, &stall);
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
    const path = try std.testing.allocator.dupe(u8, rig.controller.sessionFile().?);
    defer std.testing.allocator.free(path);
    rig.created.startup = .session;
    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(std.testing.allocator);
    try std.testing.expect(resumed.state.offer == .removal);
    const removed = rig.send(&.{ .remove_last_prompt = resumed.state.offer.removal.turn });
    try std.testing.expectEqualStrings("Task.", removed.recovered.?);
}

fn cancelStalledTurn(
    rig: *testing.Rig,
    operation: u64,
    stall: *const providers.testing.FakeTransport.Stall,
) !void {
    try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
    try rig.expectTurn(.canceled);
    try std.testing.expect(stall.canceled);
}

test "the state reaches the client only when it changes" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.replyStream("One two three.") }} });
    defer rig.deinit();
    const initial = try rig.snapshot();
    initial.deinit(std.testing.allocator);
    try std.testing.expect(rig.send(&.refresh_project).accepted());
    try std.testing.expectEqual(@as(usize, 0), rig.events.items.len - rig.taken);
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    for (rig.events.items[rig.taken..]) |*event| try std.testing.expect(event.* != .state);
    rig.skip();
    _ = rig.send(&.{ .send_message = "Task." });
    var works: [2]std.meta.Tag(State.Work) = undefined;
    var count: usize = 0;
    var texts: usize = 0;
    for (0..4096) |_| {
        const event = try rig.next();
        defer event.deinit(std.testing.allocator);
        if (event == .turn_ended) break;
        if (event == .record_text or event == .append_record) texts += 1;
        if (event != .state) continue;
        try std.testing.expect(count < works.len);
        works[count] = std.meta.activeTag(event.state.work);
        count += 1;
    } else return error.TestExpectedEnd;
    try std.testing.expect(texts > 0);
    try std.testing.expectEqualSlices(
        std.meta.Tag(State.Work),
        &.{ .turn, .idle },
        works[0..count],
    );
}

test "a new turn publishes no previous retry or removal offer" {
    const cases = [_]struct { canceled: bool, retry: bool }{
        .{ .canceled = false, .retry = false },
        .{ .canceled = false, .retry = true },
        .{ .canceled = true, .retry = false },
    };
    for (cases) |case| {
        var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
        var rig: testing.Rig = undefined;
        try rig.init(&.{ .replies = &.{
            if (case.canceled) .{ .stall = &stall } else .{ .status = .bad_request },
            .{ .body = providers.testing.reply_stream },
        } });
        defer rig.deinit();
        const first = rig.send(&.{ .send_message = "First task." });
        if (case.canceled) {
            try stall.reached.wait(std.testing.io);
            try cancelStalledTurn(&rig, first.operation.?, &stall);
        } else try rig.expectTurn(.failed);
        const offered = try rig.snapshot();
        defer offered.deinit(std.testing.allocator);
        try std.testing.expectEqual(
            if (case.canceled) State.Offer.removal else .retry,
            std.meta.activeTag(offered.state.offer),
        );
        const next: Command = if (case.retry) .retry else .{ .send_message = "Next task." };
        try std.testing.expect(rig.send(&next).accepted());
        const active = try rig.state(.turn);
        defer active.deinit(std.testing.allocator);
        try std.testing.expect(active.offer == .none);
        try rig.expectTurn(.stopped);
    }
}

test "a retry asks to continue only after a model message and reports a resend otherwise" {
    const failure: providers.testing.FakeTransport.Reply = .{ .status = .bad_request };
    const done: providers.testing.FakeTransport.Reply = .{
        .body = providers.testing.reply_stream,
    };
    const partial: providers.testing.FakeTransport.Reply = .{
        .body = "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"msg_1\"," ++
            "\"delta\":\"Partial\"}\n\n" ++
            "data: {\"type\":\"error\",\"message\":\"stopped\"}\n\n",
    };
    const continue_request = "<retry_request>\\nFailure: invalid_request\\nDetails: stopped\\n" ++
        "Continue from the last committed checkpoint.\\n</retry_request>";
    const cases = [_]struct {
        replies: []const providers.testing.FakeTransport.Reply,
        continued: bool,
    }{
        .{ .replies = &.{ failure, failure, done }, .continued = false },
        .{
            .replies = &.{ .{ .body = testing.write_call_stream }, failure, failure, done },
            .continued = false,
        },
        .{ .replies = &.{ partial, failure, done }, .continued = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{ .replies = case.replies });
        defer rig.deinit();
        _ = rig.send(&.{ .send_message = "Task." });
        try rig.expectTurn(.failed);
        try std.testing.expect(rig.send(&.retry).accepted());
        try rig.expectTurn(.failed);
        try std.testing.expect(rig.send(&.retry).accepted());
        try rig.expectTurn(.stopped);
        const requests = rig.transport.requests.items;
        try std.testing.expectEqual(case.replies.len, requests.len);
        const retried = requests.len - 2;
        try std.testing.expectEqualStrings(requests[retried], requests[retried + 1]);
        try std.testing.expectEqual(
            @as(usize, @intFromBool(case.continued)),
            std.mem.count(u8, requests[retried], continue_request),
        );
        if (!case.continued)
            try std.testing.expectEqualStrings(requests[retried - 1], requests[retried]);
        const ended = try rig.snapshot();
        defer ended.deinit(std.testing.allocator);
        var notes: usize = 0;
        var resends: usize = 0;
        for (ended.records) |*record| switch (record.content) {
            .user_note => notes += 1,
            .event => |event| resends += @intFromBool(event == .conversation_resent),
            .user, .thinking, .model, .tool_result, .authorization => {},
        };
        try std.testing.expectEqual(@as(usize, @intFromBool(case.continued)), notes);
        try std.testing.expectEqual(2 - notes, resends);
    }
}

test "a notice dismissal keeps the removal offer, and a removal recovers the line" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .stall = &stall }} });
    defer rig.deinit();
    const sent = rig.send(&.{ .send_message = "Task." });
    try std.testing.expect(sent.recovered == null);
    try stall.reached.wait(std.testing.io);
    try cancelStalledTurn(&rig, sent.operation.?, &stall);
    _ = rig.send(&.{ .set_effort = .high });
    const noticed = try rig.snapshot();
    defer noticed.deinit(std.testing.allocator);
    const offer = noticed.state.offer.removal;
    try std.testing.expect(!offer.mutated);
    try expectRefusal(
        rig.send(&.{ .dismiss_notice = noticed.state.notice_id - 1 }),
        .stale,
    );
    const kept = try rig.snapshot();
    defer kept.deinit(std.testing.allocator);
    try std.testing.expect(kept.state.notice != null);
    try std.testing.expect(rig.send(&.{ .dismiss_notice = kept.state.notice_id }).accepted());
    const dismissed = try rig.snapshot();
    defer dismissed.deinit(std.testing.allocator);
    try std.testing.expect(dismissed.state.notice == null);
    try std.testing.expectEqual(offer, dismissed.state.offer.removal);
    try expectRefusal(rig.send(&.{ .remove_last_prompt = offer.turn + 1 }), .stale);
    const removed = rig.send(&.{ .remove_last_prompt = offer.turn });
    try std.testing.expect(removed.accepted());
    try std.testing.expectEqualStrings("Task.", removed.recovered.?);
    const empty = try rig.snapshot();
    defer empty.deinit(std.testing.allocator);
    try testing.expectUsers(empty.records, &.{});
    try std.testing.expect(empty.state.offer == .none);
}

test "removal keeps earlier messages and calls, and a turn rewind still returns the first line" {
    var holds: [2]providers.testing.FakeTransport.Hold = @splat(.{ .io = std.testing.io });
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.write_call_stream, .hold = &holds[0] },
        .{ .body = providers.testing.reply_stream },
        .{ .body = testing.write_call_stream, .hold = &holds[1] },
        .{ .body = testing.describe_call_stream },
        .{ .stall = &stall },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    defer for (&holds) |*hold| hold.released.set(std.testing.io);
    const first = rig.send(&.{ .send_message = "First." }).operation.?;
    try holds[0].reached.wait(std.testing.io);
    try std.testing.expect(sendWaiting(&rig, first, "Also.").accepted());
    holds[0].released.set(std.testing.io);
    try rig.expectTurn(.stopped);
    const second = rig.send(&.{ .send_message = "Second." }).operation.?;
    try holds[1].reached.wait(std.testing.io);
    try std.testing.expect(sendWaiting(&rig, second, "Keep me.").accepted());
    try std.testing.expect(sendWaiting(&rig, second, "Edit me.").accepted());
    holds[1].released.set(std.testing.io);
    try stall.reached.wait(std.testing.io);
    try cancelStalledTurn(&rig, second, &stall);
    const canceled = try rig.snapshot();
    defer canceled.deinit(std.testing.allocator);
    const removed = rig.send(&.{ .remove_last_prompt = second });
    try std.testing.expectEqualStrings("Edit me.", removed.recovered.?);
    try std.testing.expect(!canceled.state.offer.removal.mutated);
    const kept = try rig.snapshot();
    defer kept.deinit(std.testing.allocator);
    try testing.expectUsers(kept.records, &.{ "First.", "Also.", "Second.", "Keep me." });
    try std.testing.expect(kept.state.offer == .none);
    try std.testing.expect(testing.eventOf(kept.records, .turn_canceled) == null);
    const turns = rig.controller.listTurns();
    try std.testing.expectEqual(second, turns[1].id);
    try std.testing.expect(turns[1].drops_mutating_turn);

    _ = rig.send(&.{ .send_message = "Edited." });
    try rig.expectTurn(.stopped);
    const request = rig.transport.requests.items[5];
    try testing.expectContains(request, "Keep me.");
    try testing.expectContains(request, "Edited.");
    try std.testing.expect(std.mem.find(u8, request, "Edit me.") == null);
    try std.testing.expectEqual(2, std.mem.count(u8, request, "\"type\":\"function_call_output\""));
    const rewound = rig.send(&.{ .rewind = first });
    try std.testing.expectEqualStrings("First.", rewound.recovered.?);
    try std.testing.expectEqual(0, rig.controller.listTurns().len);
}

test "a resumed removal keeps the earlier work and returns one message only after a safe save" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var vtable = io.vtable.*;
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .io = .{ .userdata = io.userdata, .vtable = &vtable },
        .config = testing.config_resume,
        .saving = .resumable,
        .replies = &.{
            .{ .body = testing.write_call_stream, .hold = &hold },
            .{ .stall = &stall },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    defer hold.released.set(io);
    const path = try gpa.dupe(u8, rig.controller.resumeFile().?);
    defer gpa.free(path);
    const id = rig.send(&.{ .send_message = "Start here." }).operation.?;
    try hold.reached.wait(io);
    try std.testing.expect(sendWaiting(&rig, id, "Adjust this.").accepted());
    rig.skip();
    hold.released.set(io);
    const joined = try rig.state(.turn);
    defer joined.deinit(gpa);
    try std.testing.expectEqual(0, joined.work.turn.waiting);
    try stall.reached.wait(io);
    try cancelStalledTurn(&rig, id, &stall);
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft", .verbose = false, .raw = false } });
    vtable.dirRename = testing.refuseOverwrite;
    const failed = rig.send(&.{ .remove_last_prompt = id });
    try std.testing.expect(!failed.accepted());
    try std.testing.expect(failed.recovered == null);
    const unchanged = try rig.snapshot();
    defer unchanged.deinit(gpa);
    try testing.expectUsers(unchanged.records, &.{ "Start here.", "Adjust this." });
    try std.testing.expectEqual(0, unchanged.returned.len);
    try std.testing.expectEqual(id, unchanged.state.offer.removal.turn);

    try rig.restart(.{ .@"resume" = path });
    const offered = try rig.snapshot();
    defer offered.deinit(gpa);
    try std.testing.expect(!offered.state.offer.removal.mutated);
    const removed = rig.send(&.{ .remove_last_prompt = id });
    try std.testing.expectEqualStrings("Adjust this.", removed.recovered.?);
    try rig.restart(.{ .@"resume" = path });
    try std.testing.expect(rig.controller.listTurns()[0].drops_mutating_turn);
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try testing.expectUsers(resumed.records, &.{"Start here."});
    try std.testing.expect(resumed.state.offer == .none);
    try std.testing.expectEqualStrings("Draft", resumed.draft);
    try std.testing.expectEqualDeep(&[_][]const u8{"Adjust this."}, resumed.returned);
    _ = rig.send(&.{ .send_message = "Replacement." });
    try rig.expectTurn(.stopped);
    const request = rig.transport.requests.items[2];
    try testing.expectContains(request, "Start here.");
    try testing.expectContains(request, "\"type\":\"function_call_output\"");
    try std.testing.expect(std.mem.find(u8, request, "Adjust this.") == null);
}

test "turn facts mark mutating work, and a rewind applies at once through a stable id" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = testing.write_call_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    for ([_][]const u8{ "First task.", "Second task." }) |line| {
        _ = rig.send(&.{ .send_message = line });
        try rig.expectTurn(.stopped);
    }
    const turns = rig.controller.listTurns();
    try std.testing.expectEqual(@as(usize, 2), turns.len);
    try std.testing.expectEqualStrings("First task.", turns[0].prompt);
    try std.testing.expect(turns[0].drops_mutating_turn);
    try std.testing.expect(!turns[1].drops_mutating_turn);
    const first_id = turns[0].id;
    const second_id = turns[1].id;
    const rewound = rig.send(&.{ .rewind = first_id });
    try std.testing.expect(rewound.accepted());
    try std.testing.expectEqualStrings("First task.", rewound.recovered.?);
    try std.testing.expectEqual(@as(usize, 0), rig.controller.listTurns().len);
    try expectRefusal(rig.send(&.{ .rewind = second_id }), .unknown_target);
    _ = rig.send(&.{ .send_message = "Third task." });
    try rig.expectTurn(.stopped);
    const later = rig.controller.listTurns();
    try std.testing.expectEqual(@as(usize, 1), later.len);
    try std.testing.expect(later[0].id != first_id and later[0].id != second_id);
    const request = rig.transport.requests.items[3];
    try std.testing.expect(std.mem.find(u8, request, "First task.") == null);
}

test "a removed skill turn recovers the exact submitted line" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .files = &.{.{
            ".agents/skills/demo/SKILL.md",
            "---\nname: demo\ndescription: Demo.\n---\nBody.\n",
        }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    const line = "/skill:demo   apply\tit  \n";
    const started = rig.send(&.{ .invoke_skill = .{
        .name = "demo",
        .arguments = "apply\tit",
        .line = line,
    } });
    try stall.reached.wait(std.testing.io);
    try cancelStalledTurn(&rig, started.operation.?, &stall);
    const prompt = rig.controller.listTurns()[0].prompt;
    try std.testing.expectEqualStrings(line, prompt);
    const turn = rig.controller.listTurns()[0].id;
    try std.testing.expectEqualStrings(
        line,
        rig.send(&.{ .remove_last_prompt = turn }).recovered.?,
    );
    try testing.expectContains(rig.transport.requests.items[0], "apply\\tit");
}

test "a skill file that left after the discovery refuses the invocation and names the error" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .files = &.{.{
        ".agents/skills/demo/SKILL.md",
        "---\nname: demo\ndescription: Demo.\n---\nBody.\n",
    }} });
    defer rig.deinit();
    try rig.tree.tmp.dir.deleteFile(std.testing.io, ".agents/skills/demo/SKILL.md");
    try expectRefusal(rig.send(&.{ .invoke_skill = .{
        .name = "demo",
        .arguments = "apply it",
        .line = "/skill:demo apply it",
    } }), .{ .skill_unreadable = .{ .name = "demo", .cause = error.FileNotFound } });
    try std.testing.expectEqual(@as(usize, 0), rig.controller.listTurns().len);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a callback paste answers at once, refuses a second paste, and reports the callback" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .authenticated = false });
    defer rig.deinit();
    const account = accounts.testing.anthropic_claude;
    const operation = rig.send(&.{ .select_account = account }).operation.?;
    const callback = try rig.callbackUrl();
    defer std.testing.allocator.free(callback);
    rig.loopback.refuses = true;
    try expectRefusal(
        rig.send(&.{ .submit_callback = .{ .operation = operation + 1, .line = callback } }),
        .stale,
    );
    const pasted = rig.send(&.{ .submit_callback = .{ .operation = operation, .line = callback } });
    try std.testing.expect(pasted.accepted());
    try expectRefusal(
        rig.send(&.{ .submit_callback = .{ .operation = operation, .line = callback } }),
        .busy,
    );
    const replayed = try rig.eventOf(.paste_replayed);
    replayed.deinit(std.testing.allocator);
}

test "a callback refusal keeps the sign-in" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .authenticated = false });
    defer rig.deinit();
    const account = accounts.testing.anthropic_claude;
    const operation = rig.send(&.{ .select_account = account }).operation.?;
    try std.testing.expect(rig.send(&.{ .submit_callback = .{
        .operation = operation,
        .line = "not a callback",
    } }).accepted());
    for (0..4096) |_| {
        const event = try rig.next();
        defer event.deinit(std.testing.allocator);
        try std.testing.expect(event != .paste_replayed);
        if (event != .state) continue;
        const notice = event.state.notice orelse continue;
        if (notice != .event or notice.event != .callback_invalid) continue;
        try std.testing.expectEqual(.sign_in, std.meta.activeTag(event.state.work));
        break;
    } else return error.TestExpectedRefusal;
    try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
}

test "account facts expose remembered models and authors of inactive accounts" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openrouter", "sk-or" }},
        .remembered = &.{.{
            .account = accounts.testing.openrouter,
            .name = "openai/gpt-gone",
        }},
        .files = &.{.{
            ".drinky/models.json",
            "{\"openrouter\":{\"models\":[" ++
                "{\"name\":\"qwen/qwen-new\",\"context_window\":1}," ++
                "{\"name\":\"openai/gpt-new\",\"context_window\":1}]}}",
        }},
    });
    defer rig.deinit();
    const facts = rig.controller.listAccounts();
    const router = facts[accounts.testing.openrouter];
    try std.testing.expectEqualStrings("openrouter", router.id);
    try std.testing.expectEqualStrings("openrouter", router.vendor);
    try std.testing.expect(router.authenticated and router.credential == .key and router.authors);
    try std.testing.expectEqualStrings("openai/gpt-gone", router.remembered.?.model);
    try std.testing.expectEqualStrings("openai", router.remembered.?.author);
    const plan = facts[accounts.testing.openai_codex];
    try std.testing.expect(!plan.authenticated and plan.credential == .login);
    try std.testing.expect(plan.remembered == null);
    const models = rig.controller.listModels(accounts.testing.openrouter);
    try std.testing.expectEqual(@as(usize, 2), models.len);
    try std.testing.expectEqualStrings("qwen/qwen-new", models[0].name);
    try std.testing.expectEqualStrings("qwen", models[0].author);
    try std.testing.expect(!models[0].output_limit_unknown);
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "the account and model lists take the saves of another instance after the work ends" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const deepseek = accounts.testing.deepseek;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .stall = &stall }} });
    defer rig.deinit();
    const started = rig.send(&.{ .send_message = "Task." });
    try stall.reached.wait(io);

    var other: accounts.testing.Rig = undefined;
    try other.init(gpa, io, &.{
        .home = rig.tree.root,
        .keys = &.{.{ "deepseek", "sk-deepseek" }},
    });
    defer other.deinit();
    try other.seed(deepseek, &.{"deepseek-v4-pro"});
    try std.testing.expect(!rig.controller.listAccounts()[deepseek].authenticated);
    try std.testing.expectEqual(@as(usize, 0), rig.controller.listModels(deepseek).len);

    try cancelStalledTurn(&rig, started.operation.?, &stall);
    try std.testing.expect(rig.controller.listAccounts()[deepseek].authenticated);
    const models = rig.controller.listModels(deepseek);
    try std.testing.expectEqual(@as(usize, 1), models.len);
    try std.testing.expectEqualStrings("deepseek-v4-pro", models[0].name);

    const selected = rig.send(&.{ .select_account = deepseek });
    try std.testing.expect(selected.accepted() and selected.operation == null);
    const chosen = try rig.snapshot();
    defer chosen.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, deepseek), chosen.state.choice.account);
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
}

test "effort facts name the requested level and the fold of each level" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    const effort = rig.controller.effort();
    try std.testing.expectEqual(core.Provider.Effort.high, effort.requested);
    try std.testing.expectEqualSlices(
        ?core.Provider.Effort,
        &.{ .low, .low, .high, .high, .high },
        &effort.folds.?,
    );
    try std.testing.expect(rig.send(&.{ .set_effort = .low }).accepted());
    try std.testing.expectEqual(core.Provider.Effort.low, rig.controller.effort().requested);
}

test "skill and document facts list complete descriptions, the system prompt, and the skills" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .files = &.{.{
        ".agents/skills/demo/SKILL.md",
        "---\nname: demo\ndescription: First sentence. Second sentence.\n---\nBody.\n",
    }} });
    defer rig.deinit();
    const skills = rig.controller.listSkills();
    try std.testing.expectEqual(@as(usize, 1), skills.len);
    try std.testing.expectEqualStrings("demo", skills[0].name);
    try std.testing.expectEqualStrings("First sentence. Second sentence.", skills[0].description);
    const documents = rig.controller.documents();
    try testing.expectContains(documents.system_prompt, "You are a coding assistant.");
    try std.testing.expectEqual(@as(usize, 1), documents.skills.len);
    try std.testing.expectEqualStrings("demo", documents.skills[0].name);
}

test "document facts name the fixed system block that the selected account sends first" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "anthropic-console", "sk-ant-api03" }},
        .models = &.{
            .{ .account = accounts.testing.openai, .names = &.{"gpt-5.6-sol"} },
            .{ .account = accounts.testing.anthropic_console, .names = &.{"claude-fable-5"} },
        },
    });
    defer rig.deinit();
    try std.testing.expect(rig.controller.documents().system_header == null);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = accounts.testing.anthropic_console,
        .model = "claude-fable-5",
    } }).accepted());
    try std.testing.expectEqualStrings(
        "You are Claude Code, Anthropic's official CLI for Claude.",
        rig.controller.documents().system_header.?,
    );
}

test "a failed resume with a blocked server choice releases every partial allocation" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write(".git", "");
    try tree.write(".drinky/broken.json", "{");
    try tree.write(".drinky/config.json",
        \\{"servers":{"a":{"base_url":"http://a/v1"}}}
    );
    try tree.write(".drinky/auth.json", "{\"server/a\":{}}");
    var defaults = try accounts.State.open(std.testing.allocator, std.testing.io, &.{
        .directories = .{ .working_directory = tree.root, .home = tree.root },
        .project = tree.root,
    });
    defer defaults.deinit();
    try defaults.record(accounts.testing.server, "a/bad model", .high);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkSessionInitialization,
        .{tree.root},
    );
}

fn checkSessionInitialization(gpa: std.mem.Allocator, directory: []const u8) !void {
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var listener: InitializationListener = .{ .gpa = gpa };
    const controller = try create(gpa, std.testing.io, &.{
        .directories = .{ .working_directory = directory, .home = directory },
        .saving = .{ .@"resume" = ".drinky/broken.json" },
        .environment = &environment,
        .frontend = .{
            .instructions = "Use the client.",
            .context_warning = core.testing.contextWarning,
            .reference = "## Client\n\nClient facts.",
        },
        .sink = listener.sink(),
        .mailbox = listener.mailbox(),
    });
    controller.destroy();
}

const InitializationListener = struct {
    gpa: std.mem.Allocator,

    const sink_vtable: Sink.VTable = .{ .emit = InitializationListener.emit };
    const mailbox_vtable: Mailbox.VTable = .{ .post = InitializationListener.post };

    fn sink(self: *InitializationListener) Sink {
        return .{ .ptr = self, .vtable = &sink_vtable };
    }
    fn mailbox(self: *InitializationListener) Mailbox {
        return .{ .ptr = self, .vtable = &mailbox_vtable };
    }
    fn emit(_: *anyopaque, _: *const Event) void {}
    fn post(ptr: *anyopaque, mail: Mail) void {
        const self: *InitializationListener = @ptrCast(@alignCast(ptr));
        mail.deinit(self.gpa);
    }
};

test "a refused run reports the unknown model without returning a controller" {
    try testing.Rig.expectStartupRefusal(&.{ .startup = .{ .run = .{
        .model = "unknown/model",
        .effort = .high,
        .prompt = "Task.",
    } } }, .{ .unknown_model = "unknown/model" });
}

test "run initialization reports a session task failure instead of a model selection refusal" {
    var tree = try testing.Tree.init();
    defer tree.deinit();
    try tree.write(".git", "");
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer environment.deinit();
    var listener: InitializationListener = .{ .gpa = std.testing.allocator };
    for ([_][]const u8{ "unknown/model", "openai/model" }) |model| {
        try std.testing.expectError(error.ConcurrencyUnavailable, Handle.create(
            std.testing.allocator,
            threaded.io(),
            &.{
                .directories = .{ .working_directory = tree.root, .home = tree.root },
                .environment = &environment,
                .frontend = testing.frontend_default,
                .startup = .{ .run = .{ .model = model, .effort = .high, .prompt = "Task." } },
                .sink = listener.sink(),
                .mailbox = listener.mailbox(),
            },
        ));
    }
}

test "snapshot event copies release every partial allocation" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "hello" });
    try rig.expectTurn(.stopped);
    _ = rig.send(&.{ .set_effort = .high });
    const owned = try rig.snapshot();
    defer owned.deinit(std.testing.allocator);
    try std.testing.expect(owned.state.notice != null);
    var borrowed: Event = .{ .snapshot = owned };
    borrowed.snapshot.draft = "Draft.";
    borrowed.snapshot.returned = &.{ "First.", "Second." };
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkSnapshotCopy,
        .{&borrowed},
    );
}

fn checkSnapshotCopy(gpa: std.mem.Allocator, event: *const Event) !void {
    const copy = try event.dupe(gpa);
    defer copy.deinit(gpa);
    try std.testing.expectEqual(event.snapshot.records.len, copy.snapshot.records.len);
    try std.testing.expectEqualStrings(
        event.snapshot.state.branch.?,
        copy.snapshot.state.branch.?,
    );
    try std.testing.expectEqualStrings(event.snapshot.draft, copy.snapshot.draft);
    try std.testing.expectEqualDeep(event.snapshot.returned, copy.snapshot.returned);
}

test "a copy of the returned messages releases every partial allocation" {
    const texts = [_][]const u8{ "Also.", "Again." };
    try core.testing.checkCopyAllocationFailures(Event, &.{.{ .messages_returned = &texts }});
}

const rejected_reply: providers.testing.FakeTransport.Reply = .{
    .status = .unauthorized,
    .body = "{\"error\":{\"message\":\"expired\"}}",
};
const plan_options: testing.Rig.Options = .{
    .authenticated = false,
    .selected_account = accounts.testing.openai_codex,
    .store = accounts.testing.planStore("first"),
    .models = &.{.{ .account = accounts.testing.openai_codex, .names = &.{"gpt-5.6-sol"} }},
};

fn planRefreshBody(gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const access = try accounts.testing.fakeJwt(gpa, "{\"exp\":4102444800}");
    defer gpa.free(access);
    return gpa.print("{{\"access_token\":\"{s}\",\"refresh_token\":\"refresh-next\"}}", .{access});
}

fn startPlanFetch(rig: *testing.Rig) !u64 {
    const response = rig.send(&.{ .fetch_models = .{ .account = accounts.testing.openai_codex } });
    try std.testing.expect(response.accepted());
    return response.operation.?;
}

fn expectFetchEnd(rig: *testing.Rig, operation: u64, listed: bool) !void {
    const ended = (try rig.eventOf(.fetch_ended)).fetch_ended;
    try std.testing.expectEqual(operation, ended.operation);
    try std.testing.expectEqual(listed, ended.listed);
}

fn expectRequest(rig: *const testing.Rig, index: usize, text: []const u8) !void {
    try testing.expectContains(rig.transport.requests.items[index], text);
}

test "a Console 401 reports no rejection of a user-entered key" {
    const account = accounts.testing.anthropic_console;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .selected_account = account,
        .keys = &.{.{ "anthropic-console", "sk-a" }},
        .models = &.{.{ .account = account, .names = &.{"claude-fable-5"} }},
        .replies = &.{rejected_reply},
    });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
    try rig.expectTurn(.failed);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    const failed = testing.eventOf(ended.records, .request_failed).?;
    try std.testing.expectEqual(.unauthorized, failed.reason);
    try std.testing.expect(testing.eventOf(ended.records, .key_rejected) == null);
}

test "xAI quota uses a fresh token and a failure keeps the reply, account, and models" {
    const Clock = struct {
        var stream: providers.testing.FakeTransport.Hold = undefined;

        fn now(userdata: ?*anyopaque, clock: std.Io.Clock) std.Io.Timestamp {
            if (clock != .real) return std.testing.io.vtable.now(userdata, clock);
            return .{ .nanoseconds = if (stream.reached.isSet()) std.time.ns_per_s else 0 };
        }
    };
    const gpa = std.testing.allocator;
    const account = accounts.testing.xai_grok;
    const Reading = enum { reported, grant_rejected, save_failed, billing_failed };
    for (std.enums.values(Reading)) |reading| {
        Clock.stream = .{ .io = std.testing.io, .released = .is_set };
        var vtable = std.testing.io.vtable.*;
        vtable.now = Clock.now;
        if (reading == .save_failed) vtable.dirRename = testing.refuseCredentialRename;
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable },
            .selected_account = account,
            .store =
            \\{"xai-grok":{"access":"first","refresh":"stored","expires_ms":1000}}
            ,
            .models = &.{.{ .account = account, .names = &.{"grok"} }},
            .replies = &.{
                .{ .hold = &Clock.stream, .body = providers.testing.reply_stream },
                if (reading == .grant_rejected)
                    .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" }
                else
                    .{ .body = "{\"access_token\":\"fresh\",\"refresh_token\":\"next\"}" },
                .{
                    .status = if (reading == .billing_failed) .service_unavailable else .ok,
                    .body = "{\"config\":{\"creditUsagePercent\":37}}",
                },
            },
        });
        defer rig.deinit();
        const dir = rig.tree.tmp.dir;
        const path = ".drinky/models.json";
        const before = try dir.readFileAlloc(std.testing.io, path, gpa, .unlimited);
        defer gpa.free(before);
        try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
        const ended = try rig.turnEnd();
        defer ended.outcome.deinit(gpa);
        defer gpa.free(ended.answer);
        try std.testing.expect(ended.outcome == .stopped);
        try std.testing.expectEqualStrings("done", ended.answer);
        const snapshot = try rig.snapshot();
        defer snapshot.deinit(gpa);
        try std.testing.expect(snapshot.state.choice.usesModel(account, "grok"));
        const models = rig.controller.listModels(account);
        try std.testing.expectEqual(1, models.len);
        try std.testing.expectEqualStrings("grok", models[0].name);
        const after = try dir.readFileAlloc(std.testing.io, path, gpa, .unlimited);
        defer gpa.free(after);
        try std.testing.expectEqualStrings(before, after);
        const requests = rig.transport.requests.items;
        switch (reading) {
            .reported, .billing_failed => {
                try std.testing.expectEqual(3, requests.len);
                try expectRequest(&rig, 2, "GET https://cli-chat-proxy.grok.com/v1/billing");
                try expectRequest(&rig, 2, "authorization: Bearer fresh\n");
            },
            .grant_rejected, .save_failed => try std.testing.expectEqual(2, requests.len),
        }
        try expectRequest(&rig, 0, "authorization: Bearer first\n");
        try expectRequest(&rig, 1, "POST https://auth.x.ai/oauth2/token\n");
        const quota = snapshot.statistics.quota;
        if (reading == .reported) {
            try std.testing.expectEqual(37, quota.?.value.primary.?.used_percent);
        } else try std.testing.expect(quota == null);
    }
}

test "a failed OAuth refresh keeps the target and its models" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_codex;
    const body = try planRefreshBody(gpa);
    defer gpa.free(body);
    const Failure = enum { signed_out, rejected, spent, unreadable };
    for (std.enums.values(Failure)) |failure| {
        var vtable = std.testing.io.vtable.*;
        if (failure == .spent) vtable.dirRename = testing.refuseCredentialRename;
        var options = plan_options;
        options.io.vtable = &vtable;
        options.authenticated = true;
        options.store = testing.expired_plan_store;
        const grant: providers.testing.FakeTransport.Reply = switch (failure) {
            .signed_out, .unreadable => .{},
            .rejected => .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
            .spent => .{ .body = body },
        };
        options.replies = &.{grant};
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        switch (failure) {
            .signed_out => try rig.tree.write(".drinky/auth.json", "{}"),
            .unreadable => try rig.tree.write(".drinky/auth.json", "not json"),
            .rejected, .spent => {},
        }
        try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
        try rig.expectTurn(.failed);
        const ended = try rig.snapshot();
        defer ended.deinit(gpa);
        try std.testing.expectEqual(account, ended.state.choice.account);
        try std.testing.expectEqualStrings("gpt-5.6-sol", ended.state.choice.modelName().?);
        try std.testing.expect(testing.eventOf(ended.records, .signed_out) == null);
        try std.testing.expectEqual(1, rig.controller.listModels(account).len);
        const failed = testing.eventOf(ended.records, .request_failed).?;
        try std.testing.expectEqual(switch (failure) {
            .spent, .unreadable => core.Provider.Failure.Reason.credential_storage,
            .rejected, .signed_out => .sign_in_required,
        }, failed.reason);
        const selection = rig.send(&.{ .select_account = account });
        try std.testing.expect(selection.accepted() and selection.operation == null);
    }
}

test "selecting the active login account keeps the resumed model for a retry" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_codex;
    var options = plan_options;
    options.config = testing.config_resume;
    options.saving = .resumable;
    options.models = &.{.{ .account = account, .names = &.{ "gpt-one", "gpt-two" } }};
    options.store = testing.expired_plan_store;
    options.replies = &.{
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        .{ .body = providers.testing.reply_stream },
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
    try rig.expectTurn(.failed);
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    var project_state = try accounts.State.open(gpa, std.testing.io, &.{
        .directories = rig.created.directories,
        .project = rig.tree.root,
    });
    defer project_state.deinit();
    try project_state.record(account, "gpt-two", .high);
    try rig.tree.write(".drinky/auth.json", accounts.testing.planStore("second"));
    try rig.restart(.{ .@"resume" = path });
    const remembered = rig.controller.listAccounts()[account].remembered.?;
    try std.testing.expectEqualStrings("gpt-two", remembered.model);
    const selection = rig.send(&.{ .select_account = account });
    try std.testing.expect(selection.accepted() and selection.operation == null);
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed);
    try std.testing.expectEqual(account, resumed.state.notice.?.event.account_active);
    try std.testing.expect(resumed.state.choice.usesModel(account, "gpt-one"));
    try std.testing.expect(rig.send(&.retry).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "\"model\":\"gpt-one\"");
    try expectRequest(&rig, 1, "authorization: Bearer access-second\n");
}

test "a fresh session can sign out and sign in after a rejected headless grant" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_codex;
    const access = try accounts.testing.fakeJwt(gpa,
        \\{"exp":4102444800,"https://api.openai.com/auth":{"chatgpt_account_id":"new-id"}}
    );
    defer gpa.free(access);
    const body = try gpa.print("{{\"access_token\":\"{s}\",\"refresh_token\":\"new\"}}", .{access});
    defer gpa.free(body);
    var options = plan_options;
    options.startup = .{ .run = .{
        .model = "openai-codex/gpt-5.6-sol",
        .effort = .high,
        .prompt = "check",
    } };
    options.store = testing.expired_plan_store;
    options.authenticated = true;
    options.selected_account = accounts.testing.openai;
    options.replies = &.{
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        .{ .body = body },
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    try rig.expectTurn(.failed);
    rig.created.startup = .session;
    try rig.restart(.unresumable);
    const initial = try rig.snapshot();
    defer initial.deinit(gpa);
    try std.testing.expectEqual(accounts.testing.openai, initial.state.choice.account);
    try std.testing.expectEqual(1, rig.controller.listModels(account).len);
    try std.testing.expect(rig.send(&.{ .sign_out = .{ .account = account } }).accepted());
    try std.testing.expectEqual(0, rig.controller.listModels(account).len);
    const selection = rig.send(&.{ .select_account = account });
    try std.testing.expect(selection.operation != null);
    const callback = try rig.callbackUrl();
    defer gpa.free(callback);
    try std.testing.expect(rig.send(&.{ .submit_callback = .{
        .operation = selection.operation.?,
        .line = callback,
    } }).accepted());
    const ended = try rig.eventOf(.sign_in_ended);
    try std.testing.expect(ended.sign_in_ended.signed_in);
    try std.testing.expectEqual(account, ended.sign_in_ended.account);
    try std.testing.expectEqual(0, rig.controller.listModels(account).len);
}

test "a model fetch renews a rejected access token once and lists the models" {
    const gpa = std.testing.allocator;
    const refresh_body = try planRefreshBody(gpa);
    defer gpa.free(refresh_body);
    var options = plan_options;
    options.replies = &.{
        rejected_reply,
        .{ .body = refresh_body },
        .{ .body = testing.plan_models_body },
        .{ .body = "{\"data\":[]}" },
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    const operation = try startPlanFetch(&rig);
    try expectFetchEnd(&rig, operation, true);
    const models = rig.controller.listModels(accounts.testing.openai_codex);
    try std.testing.expectEqualStrings("gpt-next", models[0].name);
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);
    try expectRequest(&rig, 0, "authorization: Bearer access-first\n");
    try expectRequest(&rig, 1, "\"refresh_token\":\"refresh-first\"");
    try std.testing.expect(std.mem.find(
        u8,
        rig.transport.requests.items[2],
        "authorization: Bearer access-first\n",
    ) == null);
    try expectRequest(&rig, 2, "authorization: Bearer e30.");
}

test "a model fetch replacement updates the next turn after each outcome" {
    const replacement_store =
        "{\"openai-codex\":{\"access\":\"access-second\",\"refresh\":\"refresh-second\"," ++
        "\"expires_ms\":4102444800000,\"account_id\":\"account-2\"}}";
    const models: providers.testing.FakeTransport.Reply = .{ .body = testing.plan_models_body };
    const metadata: providers.testing.FakeTransport.Reply = .{ .body = "{\"data\":[]}" };
    const turn: providers.testing.FakeTransport.Reply = .{ .body = providers.testing.reply_stream };
    const Outcome = enum { complete, failed, canceled };
    for (std.enums.values(Outcome)) |outcome| {
        var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
        var options = plan_options;
        options.replies = switch (outcome) {
            .complete => &.{ rejected_reply, models, metadata, turn },
            .failed => &.{ rejected_reply, .{ .status = .bad_request }, metadata, turn },
            .canceled => &.{ rejected_reply, .{ .stall = &stall }, turn },
        };
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        try rig.tree.write(".drinky/auth.json", replacement_store);
        const operation = try startPlanFetch(&rig);
        if (outcome == .canceled) {
            try stall.reached.wait(std.testing.io);
            try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
            try expectRefusal(rig.send(&.{ .send_message = "early" }), .busy);
        }
        try expectFetchEnd(&rig, operation, outcome == .complete);
        const snapshot = try rig.snapshot();
        defer snapshot.deinit(std.testing.allocator);
        switch (outcome) {
            .complete => try std.testing.expectEqualStrings(
                "gpt-next",
                rig.controller.listModels(accounts.testing.openai_codex)[0].name,
            ),
            .failed => try std.testing.expectEqualStrings(
                "ModelListRequestFailed",
                testing.eventOf(snapshot.records, .models_unfetched).?.cause,
            ),
            .canceled => {
                try std.testing.expect(stall.canceled);
                const records = snapshot.records;
                try std.testing.expect(testing.eventOf(records, .models_unfetched) == null);
                try std.testing.expect(testing.eventOf(snapshot.records, .models_fetched) == null);
            },
        }
        const turn_index = options.replies.len - 1;
        try std.testing.expectEqual(turn_index, rig.transport.requests.items.len);
        try expectRequest(&rig, 0, "authorization: Bearer access-first\n");
        try expectRequest(&rig, 1, "chatgpt-account-id: account-2\n");
        _ = rig.send(&.{ .send_message = "hello" });
        try rig.expectTurn(.stopped);
        const ended = try rig.snapshot();
        defer ended.deinit(std.testing.allocator);
        try std.testing.expectEqualStrings(
            "gpt-5.6-sol",
            ended.state.choice.modelName().?,
        );
        try std.testing.expectEqual(options.replies.len, rig.transport.requests.items.len);
        try expectRequest(&rig, turn_index, "authorization: Bearer access-second\n");
        try expectRequest(&rig, turn_index, "chatgpt-account-id: account-2\n");
    }
}

test "a second model list rejection stops discovery and keeps the selected model" {
    const gpa = std.testing.allocator;
    const refresh_body = try planRefreshBody(gpa);
    defer gpa.free(refresh_body);
    var options = plan_options;
    options.replies = &.{
        rejected_reply,
        .{ .body = refresh_body },
        rejected_reply,
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    const operation = try startPlanFetch(&rig);
    try expectFetchEnd(&rig, operation, false);
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
    try expectFetchEnd(&rig, try startPlanFetch(&rig), false);
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
    const ended = try rig.snapshot();
    defer ended.deinit(gpa);
    try std.testing.expectEqual(accounts.testing.openai_codex, ended.state.choice.account);
    try std.testing.expectEqualStrings("gpt-5.6-sol", ended.state.choice.modelName().?);
    try std.testing.expectEqualStrings(
        "ModelListUnauthorized",
        testing.eventOf(ended.records, .models_unfetched).?.cause,
    );
    try std.testing.expectEqual(1, rig.controller.listModels(accounts.testing.openai_codex).len);
    try std.testing.expect(rig.send(&.{ .sign_out = .{
        .account = accounts.testing.openai_codex,
    } }).accepted());
    try std.testing.expectEqual(0, rig.controller.listModels(accounts.testing.openai_codex).len);
}

test "an uncertain model-fetch refresh failure keeps the account and a later fetch recovers" {
    const gpa = std.testing.allocator;
    const refresh_body = try planRefreshBody(gpa);
    defer gpa.free(refresh_body);
    for ([_]std.http.Status{ .bad_request, .service_unavailable }) |status| {
        var options = plan_options;
        options.store = testing.expired_plan_store;
        options.replies = &.{
            .{ .status = status, .body = "{\"error\":\"unknown\"}" },
            .{ .body = "{\"data\":[]}" },
            .{ .body = refresh_body },
            .{ .body = testing.plan_models_body },
            .{ .body = "{\"data\":[]}" },
        };
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        const first = try startPlanFetch(&rig);
        try expectFetchEnd(&rig, first, false);
        const failed = try rig.snapshot();
        defer failed.deinit(gpa);
        try std.testing.expectEqual(
            @as(?usize, accounts.testing.openai_codex),
            failed.state.choice.account,
        );
        try std.testing.expect(testing.eventOf(failed.records, .models_unfetched) != null);
        const second = try startPlanFetch(&rig);
        try expectFetchEnd(&rig, second, true);
        try std.testing.expectEqualStrings(
            "gpt-next",
            rig.controller.listModels(accounts.testing.openai_codex)[0].name,
        );
        try std.testing.expectEqual(@as(usize, 5), rig.transport.requests.items.len);
    }
}

test "a rejected model fetch of another account keeps the active account usable" {
    var options = plan_options;
    options.authenticated = true;
    options.selected_account = accounts.testing.openai;
    options.store = testing.expired_plan_store;
    options.keys = &.{.{ "openai", "sk-openai" }};
    options.models = &.{
        .{ .account = accounts.testing.openai_codex, .names = &.{"gpt-5.6-sol"} },
        .{ .account = accounts.testing.openai, .names = &.{"gpt-5.6-sol"} },
    };
    options.replies = &.{
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        .{ .body = providers.testing.reply_stream },
    };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    const operation = try startPlanFetch(&rig);
    try expectFetchEnd(&rig, operation, false);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(?usize, accounts.testing.openai),
        ended.state.choice.account,
    );
    const failed = testing.eventOf(ended.records, .models_unfetched).?;
    try std.testing.expectEqual(.sign_in_required, failed.credential_failure);
    try std.testing.expectEqual(accounts.testing.openai_codex, failed.account);
    try std.testing.expectEqualStrings("TokenGrantRejected", failed.cause);
    try std.testing.expectEqual(1, rig.controller.listModels(failed.account).len);
    _ = rig.send(&.{ .send_message = "hello" });
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "authorization: Bearer sk-openai\n");
}

test "a cancel ends the credential renewal of a model fetch and keeps the account" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var options = plan_options;
    options.replies = &.{ rejected_reply, .{ .stall = &stall } };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    const operation = try startPlanFetch(&rig);
    try stall.reached.wait(std.testing.io);
    _ = rig.send(&.{ .cancel = operation });
    try expectFetchEnd(&rig, operation, false);
    try std.testing.expect(stall.canceled);
    const ended = try rig.snapshot();
    defer ended.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(?usize, accounts.testing.openai_codex),
        ended.state.choice.account,
    );
    try expectRequest(&rig, 1, "https://auth.openai.com/oauth/token\n");
}

test "a 401 from the public OpenRouter model list neither rejects nor reloads the saved key" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openrouter;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openrouter", "sk-or" }},
        .replies = &.{ rejected_reply, rejected_reply },
    });
    defer rig.deinit();

    const fetch: Command = .{ .fetch_models = .{ .account = account } };
    try expectFetchEnd(&rig, rig.send(&fetch).operation.?, false);
    const replacement = [_][2][]const u8{.{ "openrouter", "new" }};
    try accounts.testing.saveKeys(gpa, std.testing.io, rig.tree.root, &replacement);
    try expectFetchEnd(&rig, rig.send(&fetch).operation.?, false);

    const ended = try rig.snapshot();
    defer ended.deinit(gpa);
    try std.testing.expectEqualDeep(Record.Event.FetchFailure{
        .account = account,
        .cause = "ModelListUnauthorized",
    }, testing.eventOf(ended.records, .models_unfetched).?);
    try std.testing.expectEqual(null, testing.eventOf(ended.records, .key_rejected));
    try std.testing.expectEqual(null, testing.eventOf(ended.records, .credential_reloaded));
}

test "a rejected key keeps its account and yields to the key that another instance saved" {
    const key = accounts.testing.openai;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        rejected_reply,
        rejected_reply,
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "hello" });
    try rig.expectTurn(.failed);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, key), snapshot.state.choice.account);
    try std.testing.expectEqualDeep(Record.Event.Failure{
        .reason = .unauthorized,
        .details = "401 Unauthorized: expired",
    }, testing.eventOf(snapshot.records, .request_failed).?);
    try std.testing.expectEqual(Record.Event.KeyRejection{
        .account = key,
        .key = .saved,
    }, testing.eventOf(snapshot.records, .key_rejected).?);
    try std.testing.expectEqualStrings("key", rig.controller.readKey(&.{ .account = key }).?);

    try accounts.testing.saveKeys(
        std.testing.allocator,
        std.testing.io,
        rig.tree.root,
        &.{.{ "openai", "key-new" }},
    );
    _ = rig.send(&.{ .send_message = "again" });
    try rig.expectTurn(.failed);
    const reloaded = try rig.snapshot();
    defer reloaded.deinit(std.testing.allocator);
    try std.testing.expectEqual(Record.Event.Reload{
        .account = key,
        .next = .retry_turn,
    }, testing.eventOf(reloaded.records, .credential_reloaded).?);
    _ = rig.send(&.{ .send_message = "once more" });
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "authorization: Bearer key\n");
    try expectRequest(&rig, 2, "authorization: Bearer key-new\n");
}

test "a new key signs in after its check, and an unchanged key switches without a check" {
    const key = accounts.testing.xai;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = "{\"data\":[{\"id\":\"grok-4.6\"}]}" },
        .{ .body = accounts.testing.metadataDocument("grok-4.6", "responses") },
    } });
    defer rig.deinit();
    try std.testing.expect(rig.controller.readKey(&.{ .account = key }) == null);
    const started = rig.send(&.{ .submit_key = .{ .account = key, .value = " xai-new\n" } });
    const operation = started.operation.?;
    try std.testing.expect(rig.send(&.snapshot).accepted());
    const checking = (try rig.eventOf(.snapshot)).snapshot;
    defer checking.deinit(std.testing.allocator);
    try std.testing.expectEqual(State.SignIn{
        .operation = operation,
        .account = key,
        .callback = false,
    }, checking.state.work.sign_in);
    try expectRefusal(rig.send(&.{ .submit_key = .{ .account = key, .value = "x" } }), .busy);
    const ended = try rig.eventOf(.sign_in_ended);
    try std.testing.expect(ended.sign_in_ended.signed_in);
    const signed_in = try rig.snapshot();
    defer signed_in.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, key), signed_in.state.choice.account);
    try std.testing.expectEqual(key, testing.eventOf(signed_in.records, .signed_in).?.account);
    try std.testing.expectEqualStrings("xai-new", rig.controller.readKey(&.{ .account = key }).?);
    try expectRequest(&rig, 0, "authorization: Bearer xai-new\n");

    const other = accounts.testing.openai;
    try std.testing.expect(rig.send(&.{ .select_account = other }).accepted());
    const switched = rig.send(&.{ .submit_key = .{ .account = key, .value = "xai-new" } });
    try std.testing.expect(switched.accepted() and switched.operation == null);
    const reused = try rig.snapshot();
    defer reused.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?usize, key), reused.state.choice.account);
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);

    try std.testing.expect(rig.send(&.{ .sign_out = .{ .account = key } }).accepted());
    try std.testing.expect(rig.controller.readKey(&.{ .account = key }) == null);
    try std.testing.expect(!rig.controller.listAccounts()[key].authenticated);
}

test "a failed key check keeps the account signed out and names the rejection or the error" {
    const key = accounts.testing.deepseek;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .status = .unauthorized },
        .{ .status = .internal_server_error },
        .{ .stall = &stall },
    } });
    defer rig.deinit();
    const notices = [_]Record.Event{
        .{ .key_rejected = .{ .account = key, .key = .new } },
        .{ .key_unchecked = .{ .account = key, .cause = "ModelListRequestFailed" } },
        .{ .key_check_canceled = key },
    };
    for (notices, 0..) |notice, index| {
        const started = rig.send(&.{ .submit_key = .{ .account = key, .value = "sk-wrong" } });
        if (index == 2) {
            try stall.reached.wait(std.testing.io);
            try std.testing.expect(rig.send(&.{ .cancel = started.operation.? }).accepted());
        }
        const ended = try rig.eventOf(.sign_in_ended);
        try std.testing.expect(!ended.sign_in_ended.signed_in);
        const failed = try rig.snapshot();
        defer failed.deinit(std.testing.allocator);
        try std.testing.expectEqualDeep(notice, failed.state.notice.?.event);
        try std.testing.expect(!rig.controller.listAccounts()[key].authenticated);
    }
    try std.testing.expect(stall.canceled);
    try std.testing.expect(rig.controller.readKey(&.{ .account = key }) == null);
}

fn bashStream(comptime call: struct { command: []const u8, description: []const u8 }) []const u8 {
    return "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\"," ++
        "\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_1\"," ++
        "\"name\":\"bash\",\"arguments\":" ++
        "\"{\\\"command\\\":\\\"" ++ call.command ++ "\\\"," ++
        "\\\"description\\\":\\\"" ++ call.description ++ "\\\"}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
}

const choice_call_stream = bashStream(.{
    .command = "echo choice:$DRINKY_MODEL:$DRINKY_EFFORT",
    .description = "Print the choice",
});

test "requests and tools use the selected model and effort across turns" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = choice_call_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = choice_call_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .set_effort = .low }).accepted());
    _ = rig.send(&.{ .send_message = "check" });
    try rig.expectTurn(.stopped);
    try std.testing.expect(rig.send(&.{ .set_effort = .max }).accepted());
    _ = rig.send(&.{ .send_message = "again" });
    try rig.expectTurn(.stopped);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    var levels: [2]core.Provider.Effort = undefined;
    var count: usize = 0;
    for (snapshot.records) |*record| {
        if (record.content != .event or record.content.event != .effort_changed) continue;
        try std.testing.expect(count < levels.len);
        levels[count] = record.content.event.effort_changed;
        count += 1;
    }
    try std.testing.expectEqualSlices(core.Provider.Effort, &.{ .low, .max }, levels[0..count]);
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);
    try expectRequest(&rig, 0, "\"model\":\"gpt-5.6-sol\"");
    try expectRequest(&rig, 0, "\"effort\":\"low\"");
    try expectRequest(&rig, 2, "\"effort\":\"high\"");
    try expectRequest(&rig, 0, "You are a coding assistant. You run inside Drinky.");
    try expectRequest(&rig, 1, "choice:openai/gpt-5.6-sol:low");
    try expectRequest(&rig, 3, "choice:openai/gpt-5.6-sol:max");
    try expectRequest(&rig, 3, "\"text\":\"check\"");
    try expectRequest(&rig, 3, "\"text\":\"again\"");
}

test "mixed restricted subagents share four slots and keep complete and partial replies on cancel" {
    const stream = comptime stream: {
        var text: []const u8 = "";
        for (.{ "wait", "finish", "hold", "partial", "queued" }, 0..) |name, index| {
            const tool = if (index == 0 or index == 1) "readonly_subagent" else "isolated_subagent";
            const overrides = if (index == 3)
                "\\\"model\\\":\\\"openai/other\\\",\\\"effort\\\":\\\"low\\\","
            else
                "";
            text = text ++ "data: {\"type\":\"response.output_item.done\",\"item\":{" ++
                "\"id\":\"fc_" ++ name ++ "\",\"type\":\"function_call\"," ++
                "\"status\":\"completed\"," ++
                "\"call_id\":\"" ++ name ++ "\",\"name\":\"" ++ tool ++ "\"," ++
                "\"arguments\":\"{\\\"description\\\":\\\"Review\\\"," ++ overrides ++
                "\\\"prompt\\\":\\\"" ++ name ++ "\\\"}\"}}\n\n";
        }
        break :stream text ++
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = stream }} });
    defer rig.deinit();
    try tools.testing.writeReadings(&rig.tree.tmp, &.{.{ .phase = .thinking }});
    const script =
        \\#!/bin/sh
        \\case "$(cat):$*" in
        \\  'wait:run --model openai/gpt-5.6-sol --effort high --readonly'|\
        \\  'hold:run --model openai/gpt-5.6-sol --effort high --isolated')
        \\    cat "${0%/*}/readings" >"/dev/fd/$DRINKY_REPORT_FD"
        \\    kill -STOP $$ ;;
        \\  'finish:run --model openai/gpt-5.6-sol --effort high --readonly') echo Done ;;
        \\  'partial:run --model openai/other --effort low --isolated')
        \\    echo Draft; echo Limit >&2; exit 1 ;;
        \\  *) exit 1 ;;
        \\esac
        \\
    ;
    try rig.tree.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    rig.created.executable = try rig.tree.path("drinky");
    try rig.restart(.unresumable);
    const operation = rig.send(&.{ .send_message = "Compare designs." }).operation.?;
    for (0..256) |_| {
        const event = try rig.eventOf(.live);
        defer event.deinit(std.testing.allocator);
        const calls = event.live.calls;
        if (calls.len != 5) continue;
        try std.testing.expect(calls[4].phase == .pending);
        if (calls[1].phase != .finished or calls[3].phase != .finished) continue;
        for ([_]usize{ 0, 2 }) |index| {
            if (calls[index].phase != .running) break;
            const progress = calls[index].phase.running.progress orelse break;
            if (progress.subagent.phase != .thinking) break;
        } else break;
    } else return error.TestExpectedSubagents;
    const active = try rig.snapshot();
    defer active.deinit(std.testing.allocator);
    const calls = active.live.calls;
    try std.testing.expectEqual(5, calls.len);
    try std.testing.expectEqualStrings("Review", calls[3].purpose.?.task);
    try std.testing.expectEqual(.complete, calls[1].phase.finished.status);
    try std.testing.expectEqual(.partial, calls[3].phase.finished.status);
    try std.testing.expect(calls[4].phase == .pending);
    const stop: Command.Stop = .{ .operation = operation, .command_id = 1 };
    try expectRefusal(rig.send(&.{ .stop_command = stop }), .stale);
    try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
    try rig.expectTurn(.canceled);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(std.testing.allocator);
    try std.testing.expect(!rig.controller.listTurns()[0].drops_mutating_turn);
    var canceled: usize = 0;
    var completed: usize = 0;
    var partial: usize = 0;
    for (snapshot.records) |*record| {
        if (record.content != .tool_result) continue;
        const result = &record.content.tool_result;
        const prompt = result.description.subject.?.text;
        if (result.output.conditions.contains(.canceled)) {
            const note = if (std.mem.eql(u8, prompt, "queued"))
                "Drinky did not run the call"
            else
                "The subagent thought for";
            try testing.expectContains(result.output.content, note);
            canceled += 1;
        } else if (result.output.conditions.contains(.incomplete)) {
            try std.testing.expectEqualStrings("partial", prompt);
            try std.testing.expectEqualStrings(
                "Draft\n\nLimit\n[The subagent failed.]",
                result.output.content,
            );
            partial += 1;
        } else {
            try std.testing.expectEqualStrings("finish", prompt);
            try std.testing.expectEqualStrings("Done", result.output.content);
            completed += 1;
        }
    }
    try std.testing.expectEqual(3, canceled);
    try std.testing.expectEqual(1, completed);
    try std.testing.expectEqual(1, partial);
}

const sleep_call_stream = bashStream(.{
    .command = "echo armed; exec sleep 600",
    .description = "Wait for a stop",
});

test "a stop for a completed command cannot reach the next command before its mail arrives" {
    const first = bashStream(.{ .command = "echo armed", .description = "Wait for a stop" });
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{ .{ .body = first }, .{ .body = sleep_call_stream } } });
    defer rig.deinit();
    const operation = rig.send(&.{ .send_message = "check" }).operation.?;
    const stop: Command.Stop = .{
        .operation = operation,
        .command_id = try waitCommandOutput(&rig),
    };
    for (0..64) |_| {
        const mail = try rig.mail.getOne(std.testing.io);
        defer mail.deinit(std.testing.allocator);
        if (mail != .session) continue;
        if (mail.session == .turn_ended) return error.TestExpectedCommandOutput;
        if (mail.session != .tool_progress) continue;
        const progress = mail.session.tool_progress.progress;
        if (progress == .bash and progress.bash.timing.command_id != stop.command_id) break;
    } else return error.TestExpectedCommandOutput;
    try expectRefusal(rig.send(&.{ .stop_command = stop }), .stale);
}

test "a stop ends the running command alone, and the turn continues with its result" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = sleep_call_stream, .hold = &hold },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    const operation = rig.send(&.{ .send_message = "check" }).operation.?;
    try hold.reached.wait(std.testing.io);
    var stop: Command.Stop = .{ .operation = operation, .command_id = 1 };
    try expectRefusal(rig.send(&.{ .stop_command = stop }), .stale);
    hold.released.set(std.testing.io);
    stop.command_id = try waitCommandOutput(&rig);
    stop.operation += 1;
    try expectRefusal(rig.send(&.{ .stop_command = stop }), .stale);
    stop.operation = operation;
    try std.testing.expect(rig.send(&.{ .stop_command = stop }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 1, "The user stopped the command after");
}

fn waitCommandOutput(rig: *testing.Rig) !u64 {
    for (0..4096) |_| {
        const event = try rig.next();
        defer event.deinit(std.testing.allocator);
        if (event != .live) continue;
        for (event.live.calls) |*call| switch (call.phase) {
            .pending, .finished => {},
            .running => |*running| {
                const progress = running.progress orelse continue;
                switch (progress) {
                    .bash => |bash| if (bash.output_bytes > 0) return bash.timing.command_id,
                    .subagent => {},
                }
            },
        };
    }
    return error.TestExpectedCommandOutput;
}

test "a model selection switches the account and the model without a picker" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "anthropic", "sk-ant" }},
        .models = &.{
            .{ .account = accounts.testing.openai, .names = &.{"gpt-5.6-sol"} },
            .{ .account = accounts.testing.anthropic, .names = &.{"claude-fable-5"} },
        },
    });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = accounts.testing.anthropic,
        .model = "claude-fable-5",
    } }).accepted());
    const switched = try rig.snapshot();
    defer switched.deinit(std.testing.allocator);
    try std.testing.expectEqual(
        @as(?usize, accounts.testing.anthropic),
        switched.state.choice.account,
    );
    try std.testing.expectEqualStrings("claude-fable-5", switched.state.choice.modelName().?);
    try std.testing.expectEqualDeep(Record.Event.Use{ .model = .{
        .account = accounts.testing.anthropic,
        .model = "claude-fable-5",
    } }, testing.eventOf(switched.records, .use_changed).?);
}

test "a Codex retry refuses invalid headers without deleting the adopted grant" {
    const gpa = std.testing.allocator;
    inline for (.{
        \\"access":"","account_id":"id"
        ,
        \\"access":"second","account_id":"id\r\nx-injected: 1"
        ,
    }) |fields| {
        var options = plan_options;
        options.replies = &.{rejected_reply};
        var rig: testing.Rig = undefined;
        try rig.init(&options);
        defer rig.deinit();
        try rig.tree.write(
            ".drinky/auth.json",
            "{\"openai-codex\":{\"refresh\":\"new\",\"expires_ms\":4102444800000," ++
                fields ++ "}}",
        );
        try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
        try rig.expectTurn(.failed);
        try std.testing.expectEqual(1, rig.transport.requests.items.len);
        const ended = try rig.snapshot();
        defer ended.deinit(gpa);
        const failure = testing.eventOf(ended.records, .request_failed).?;
        try std.testing.expectEqual(.sign_in_required, failure.reason);
        var saved: accounts.testing.Rig = undefined;
        try saved.init(gpa, std.testing.io, &.{ .home = rig.tree.root });
        defer saved.deinit();
        try std.testing.expect(saved.registry.isAuthenticated(accounts.testing.openai_codex));
        try std.testing.expect(saved.registry.offersModel(accounts.testing.openai_codex));
    }
}

test "a late second 401 cannot remove the grant of a concurrent refresh" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_codex;
    var rejection: providers.testing.FakeTransport.Hold = .{ .io = io };
    var late = rejected_reply;
    late.hold = &rejection;
    late.body = "{\"error\":{\"code\":\"server_error\"}}";
    var options = plan_options;
    options.replies = &.{ rejected_reply, late, .{ .body = providers.testing.reply_stream } };
    var rig: testing.Rig = undefined;
    try rig.init(&options);
    defer rig.deinit();
    defer rejection.released.set(io);
    try rig.tree.write(".drinky/auth.json",
        \\{"openai-codex":{"access":"second","refresh":"new","expires_ms":4102444800000,
        \\                 "account_id":"account-2"}}
    );
    try std.testing.expect(rig.send(&.{ .send_message = "hello" }).accepted());
    try rejection.reached.wait(io);

    const body = try planRefreshBody(gpa);
    defer gpa.free(body);
    var grant: providers.testing.FakeTransport.Hold = .{ .io = io };
    var other: accounts.testing.Rig = undefined;
    try other.init(gpa, io, &.{ .home = rig.tree.root, .replies = &.{
        rejected_reply,
        .{ .body = body, .hold = &grant },
        .{ .body = testing.plan_models_body },
        .{ .body = accounts.testing.metadataDocument("gpt-next", "responses") },
    } });
    defer other.deinit();
    defer grant.released.set(io);
    try other.registry.start();
    try other.registry.send(&.{ .fetch = .{ .account = account } });
    try grant.reached.wait(io);
    rejection.released.set(io);
    try rig.expectTurn(.failed);
    try expectRequest(&rig, 0, "POST https://chatgpt.com/backend-api/codex/responses\n");
    try expectRequest(&rig, 0, "authorization: Bearer access-first\n");
    try expectRequest(&rig, 0, "chatgpt-account-id: account-1\n");
    try expectRequest(&rig, 1, "authorization: Bearer second\n");
    try expectRequest(&rig, 1, "chatgpt-account-id: account-2\n");
    grant.released.set(io);
    try other.recorder.expect("fetch_ended:openai-codex:1");
    try std.testing.expect(rig.send(&.{ .send_message = "again" }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 2, "authorization: Bearer e30.");
}

test "repeated resumes keep the transcript, conversation, choice, and interface state" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{
            .{ .body = providers.testing.replyStream("Fixed.") },
            .{ .body = providers.testing.reply_stream },
        },
        .config = testing.config_resume,
        .saving = .resumable,
    });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .set_effort = .low }).accepted());
    _ = rig.send(&.{ .send_message = "Fix the test." });
    try rig.expectTurn(.stopped);
    _ = rig.send(&.{ .keep_interface = .{
        .draft = "Next step.",
        .verbose = true,
        .raw = true,
    } });
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    const state_path = try rig.tree.path(".drinky/state.json");
    const state_before = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        state_path,
        gpa,
        .unlimited,
    );
    defer gpa.free(state_before);

    const before = try rig.snapshot();
    defer before.deinit(gpa);
    for (0..2) |_| {
        try rig.restart(.{ .@"resume" = path });
        try std.testing.expectEqualStrings(path, rig.controller.sessionFile().?);
        const resumed = try rig.snapshot();
        defer resumed.deinit(gpa);
        try std.testing.expect(resumed.resumed);
        try std.testing.expectEqualDeep(before.records, resumed.records);
        try std.testing.expect(resumed.state.notice.? == .resumed);
        try testing.expectUsers(resumed.records, &.{"Fix the test."});
        try std.testing.expectEqualStrings(path, (try rig.controller.savedSession()).saved);
        try std.testing.expectEqual(.low, testing.eventOf(resumed.records, .effort_changed).?);
        try std.testing.expectEqualStrings("Next step.", resumed.draft);
        try std.testing.expect(resumed.settings.verbose);
        try std.testing.expect(resumed.settings.raw);
        try std.testing.expectEqual(@as(?u64, 12), resumed.statistics.context_tokens);
        try std.testing.expectEqual(.low, resumed.state.choice.effort);
    }

    _ = rig.send(&.{ .send_message = "Check it." });
    try rig.expectTurn(.stopped);
    try testing.expectContains(rig.transport.requests.items[1], "Fix the test.");
    try testing.expectContains(rig.transport.requests.items[1], "Fixed.");
    try std.testing.expect(std.mem.find(u8, rig.transport.requests.items[1], path) == null);
    const state_after = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        state_path,
        gpa,
        .unlimited,
    );
    defer gpa.free(state_after);
    try std.testing.expectEqualStrings(state_before, state_after);
}

test "retain keeps each ended conversation without the draft, and only resume makes a resume file" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .config = testing.config_retain,
        .saving = .resumable,
    });
    defer rig.deinit();
    try std.testing.expect(rig.controller.resumeFile() == null);
    _ = rig.send(&.{ .send_message = "First task." });
    try rig.expectTurn(.stopped);
    const first = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(first);
    _ = rig.send(&.{ .keep_interface = .{
        .draft = "Unsent idea.",
        .verbose = false,
        .raw = false,
    } });

    try std.testing.expect(rig.send(&.new_conversation).accepted());
    const moved = try rig.eventOf(.session_moved);
    moved.deinit(gpa);
    const second = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try rig.restart(.{ .@"resume" = second });
    const cleared = try rig.snapshot();
    defer cleared.deinit(gpa);
    try std.testing.expectEqualStrings("Unsent idea.", cleared.draft);
    try testing.expectUsers(cleared.records, &.{});
    try std.testing.expectEqual(@as(?u64, 0), cleared.statistics.context_tokens);
    _ = rig.send(&.{ .send_message = "Second task." });
    try rig.expectTurn(.stopped);
    const drafted = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, second, gpa, .unlimited);
    defer gpa.free(drafted);
    try testing.expectContains(drafted, "Unsent idea.");
    _ = rig.send(&.end_session);
    try std.testing.expect(rig.controller.sessionFile() == null);

    for ([_][2][]const u8{ .{ first, "First task." }, .{ second, "Second task." } }) |saved| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, saved[0], gpa, .unlimited);
        defer gpa.free(bytes);
        try testing.expectContains(bytes, saved[1]);
        try std.testing.expect(std.mem.find(u8, bytes, "Unsent idea.") == null);
    }
}

test "a rewind moves the resume file and keeps the original without the draft only with retain" {
    const gpa = std.testing.allocator;
    const replies: [4]providers.testing.FakeTransport.Reply = @splat(.{
        .body = providers.testing.reply_stream,
    });
    const prompts = [_][]const u8{ "First.", "Second.", "Third." };
    for ([_]bool{ true, false }) |retain| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .replies = &replies,
            .config = if (retain)
                "{\"session\":{\"resume\":true,\"retain\":true}}"
            else
                testing.config_resume,
            .saving = .resumable,
        });
        defer rig.deinit();
        for (prompts) |line| {
            _ = rig.send(&.{ .send_message = line });
            try rig.expectTurn(.stopped);
        }
        _ = rig.send(&.{ .keep_interface = .{
            .draft = "Unsent.",
            .verbose = false,
            .raw = false,
        } });
        const original = try gpa.dupe(u8, rig.controller.resumeFile().?);
        defer gpa.free(original);
        const id = rig.controller.listTurns()[1].id;
        const rewound = rig.send(&.{ .rewind = id });
        try std.testing.expectEqualStrings("Second.", rewound.recovered.?);
        const current = try gpa.dupe(u8, rig.controller.resumeFile().?);
        defer gpa.free(current);
        try std.testing.expectEqual(retain, !std.mem.eql(u8, original, current));
        try std.testing.expectEqual(retain, sessionMoved(&rig));
        if (retain) {
            try rig.restart(.{ .@"resume" = current });
            const resumed = try rig.snapshot();
            defer resumed.deinit(gpa);
            try testing.expectUsers(resumed.records, &.{"First."});
            try std.testing.expectEqualStrings("Unsent.", resumed.draft);
            try std.testing.expectEqualDeep(&[_][]const u8{"Second."}, resumed.returned);
        }

        _ = rig.send(&.{ .send_message = "Replacement." });
        try rig.expectTurn(.stopped);
        try rig.restart(.{ .@"resume" = current });
        const continued = try rig.snapshot();
        defer continued.deinit(gpa);
        try testing.expectUsers(continued.records, &.{ "First.", "Replacement." });
        try std.testing.expectEqualStrings("Unsent.", continued.draft);
        if (!retain) continue;
        try rig.restart(.{ .@"resume" = original });
        const saved = try rig.snapshot();
        defer saved.deinit(gpa);
        try testing.expectUsers(saved.records, &prompts);
        try std.testing.expectEqualStrings("", saved.draft);
    }
}

fn sessionMoved(rig: *const testing.Rig) bool {
    for (rig.events.items[rig.taken..]) |*event| {
        if (event.* == .session_moved) return true;
    }
    return false;
}

test "a failed save refuses a clear or rewind without changing the session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |retain| {
        var vtable = io.vtable.*;
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .io = .{ .userdata = io.userdata, .vtable = &vtable },
            .config = if (retain)
                "{\"session\":{\"resume\":true,\"retain\":true}}"
            else
                testing.config_resume,
            .saving = .resumable,
            .replies = &.{.{ .body = providers.testing.reply_stream }},
        });
        defer rig.deinit();
        const id = rig.send(&.{ .send_message = "Keep this." }).operation.?;
        try rig.expectTurn(.stopped);
        _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft", .verbose = false, .raw = false } });
        const original = try gpa.dupe(u8, rig.controller.resumeFile().?);
        defer gpa.free(original);
        vtable.dirRename = testing.refuseOverwrite;
        for (&[_]Command{ .{ .rewind = id }, .new_conversation }) |*command| {
            const before = try rig.snapshot();
            defer before.deinit(gpa);
            const refused = rig.send(command);
            try std.testing.expect(!refused.accepted());
            try std.testing.expect(refused.recovered == null);
            try std.testing.expect(!sessionMoved(&rig));
            try std.testing.expectEqualStrings(original, rig.controller.resumeFile().?);
            const current = try rig.snapshot();
            defer current.deinit(gpa);
            try testing.expectUsers(current.records, &.{"Keep this."});
            try std.testing.expectEqualStrings("Draft", current.draft);
            const added = current.records[before.records.len..];
            const failure = testing.eventOf(added, .session_unsaved) orelse
                return error.TestExpectedRecord;
            try std.testing.expectEqualStrings(original, failure.path);
        }
        const saved = try retainedSessionText(gpa, &rig);
        defer gpa.free(saved);
        try testing.expectContains(saved, "Keep this.");
        try testing.expectContains(saved, "Draft");
        vtable.dirRename = io.vtable.dirRename;
        const retried = rig.send(&.{ .rewind = id });
        try std.testing.expectEqualStrings("Keep this.", retried.recovered.?);
    }
}

test "a failed clear keeps the conversation and the loaded instructions until a retry" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Keep this." });
    try rig.expectTurn(.stopped);
    try rig.tree.write(".drinky/config.json", testing.config_retain);
    try rig.tree.write("AGENTS.md", "New instructions.");
    try rig.tree.write(".drinky/sessions", "blocker");
    try std.testing.expect(!rig.send(&.new_conversation).accepted());
    const current = try rig.snapshot();
    defer current.deinit(gpa);
    try testing.expectUsers(current.records, &.{"Keep this."});
    try std.testing.expect(testing.eventOf(current.records, .session_unsaved) != null);
    const prompt = rig.controller.documents().system_prompt;
    try std.testing.expect(std.mem.find(u8, prompt, "New instructions.") == null);
    try rig.tree.tmp.dir.deleteFile(std.testing.io, ".drinky/sessions");
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    try testing.expectContains(rig.controller.documents().system_prompt, "New instructions.");
    const saved = try retainedSessionText(gpa, &rig);
    defer gpa.free(saved);
    try testing.expectContains(saved, "Keep this.");
}

test "two immediate rewinds retain both conversations even without program resume" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .config = testing.config_retain,
    });
    defer rig.deinit();
    const first = rig.send(&.{ .send_message = "First." }).operation.?;
    try rig.expectTurn(.stopped);
    const second = rig.send(&.{ .send_message = "Second." }).operation.?;
    try rig.expectTurn(.stopped);
    const original = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(original);
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Unsent.", .verbose = false, .raw = false } });
    try std.testing.expect(rig.send(&.{ .rewind = second }).accepted());
    const middle = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(middle);
    try std.testing.expect(rig.send(&.{ .rewind = first }).accepted());
    try std.testing.expect(rig.controller.resumeFile() == null);
    try rig.restart(.{ .@"resume" = middle });
    const shorter = try rig.snapshot();
    defer shorter.deinit(gpa);
    try testing.expectUsers(shorter.records, &.{"First."});
    try rig.restart(.{ .@"resume" = original });
    const full = try rig.snapshot();
    defer full.deinit(gpa);
    try testing.expectUsers(full.records, &.{ "First.", "Second." });
    try std.testing.expectEqualStrings("", full.draft);
}

test "a clear immediately after a removal retains only the turns before the canceled turn" {
    const gpa = std.testing.allocator;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{ .{ .body = providers.testing.reply_stream }, .{ .stall = &stall } },
        .config = testing.config_retain,
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Keep this." });
    try rig.expectTurn(.stopped);
    const id = rig.send(&.{ .send_message = "Remove this." }).operation.?;
    try stall.reached.wait(std.testing.io);
    try cancelStalledTurn(&rig, id, &stall);
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);

    try std.testing.expect(rig.send(&.{ .remove_last_prompt = id }).accepted());
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    try rig.restart(.{ .@"resume" = path });
    const saved = try rig.snapshot();
    defer saved.deinit(gpa);
    try testing.expectUsers(saved.records, &.{"Keep this."});
}

test "a clear or quit retains earlier work while removal of the last joined message is pending" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for (&[_]Command{ .new_conversation, .end_session }) |*finish| {
        var release: std.Io.Event = .unset;
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .config = testing.config_retain,
            .turn_end_release = &release,
            .replies = &.{
                .{ .body = testing.describe_call_stream, .hold = &hold },
                .{ .stall = &stall },
                .{ .body = providers.testing.reply_stream },
            },
        });
        defer rig.deinit();
        defer release.set(io);
        defer hold.released.set(io);
        const id = rig.send(&.{ .send_message = "Start here." }).operation.?;
        try hold.reached.wait(io);
        try std.testing.expect(sendWaiting(&rig, id, "Keep this.").accepted());
        try std.testing.expect(sendWaiting(&rig, id, "Remove this.").accepted());
        hold.released.set(io);
        try stall.reached.wait(io);
        try cancelStalledTurn(&rig, id, &stall);
        const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
        defer gpa.free(path);

        const removed = rig.send(&.{ .remove_last_prompt = id });
        try std.testing.expectEqualStrings("Remove this.", removed.recovered.?);
        try std.testing.expect(rig.send(finish).accepted());
        release.set(io);

        try rig.restart(.{ .@"resume" = path });
        const saved = try rig.snapshot();
        defer saved.deinit(gpa);
        try testing.expectUsers(saved.records, &.{ "Start here.", "Keep this." });
        try std.testing.expectEqual(0, saved.returned.len);
        try std.testing.expect(saved.state.offer == .none);
        _ = rig.send(&.{ .send_message = "Continue." });
        try rig.expectTurn(.stopped);
        const request = rig.transport.requests.items[2];
        try testing.expectContains(request, "Start here.");
        try testing.expectContains(request, "\"type\":\"function_call_output\"");
        try testing.expectContains(request, "Keep this.");
        try std.testing.expect(std.mem.find(u8, request, "Remove this.") == null);
    }
}

test "a failed deletion or archive refuses quit and keeps the session available for retry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |retain| {
        var vtable = io.vtable.*;
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .io = .{ .userdata = io.userdata, .vtable = &vtable },
            .config = if (retain) testing.config_retain else testing.config_resume,
            .saving = .resumable,
            .replies = &.{.{ .body = providers.testing.reply_stream }},
        });
        defer rig.deinit();
        _ = rig.send(&.{ .send_message = "Task." });
        try rig.expectTurn(.stopped);
        _ = rig.send(&.{ .keep_interface = .{
            .draft = "Private.",
            .verbose = false,
            .raw = false,
        } });
        const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
        defer gpa.free(path);
        const cwd = std.Io.Dir.cwd();
        if (retain) {
            vtable.dirRename = testing.refuseRename;
        } else {
            try cwd.deleteFile(io, path);
            try cwd.createDirPath(io, path);
        }
        try std.testing.expect(!rig.send(&.end_session).accepted());
        try std.testing.expectEqualStrings(path, rig.controller.sessionFile().?);
        const current = try rig.snapshot();
        defer current.deinit(gpa);
        try std.testing.expectEqualStrings("Private.", current.draft);
        try std.testing.expect(testing.eventOf(current.records, .session_unsaved) != null);
        vtable.dirRename = io.vtable.dirRename;
        if (!retain) try cwd.deleteTree(io, path);
        try std.testing.expect(rig.send(&.end_session).accepted());
        try std.testing.expect(rig.controller.sessionFile() == null);
        if (retain) {
            const bytes = try cwd.readFileAlloc(io, path, gpa, .unlimited);
            defer gpa.free(bytes);
            try std.testing.expect(std.mem.find(u8, bytes, "Private.") == null);
        }
    }
}

test "quit saves the conversation if storage recovers after a failed start of retention" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_retain,
        .files = &.{.{ ".drinky/sessions", "blocker" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Keep this." });
    try rig.expectTurn(.stopped);
    try std.testing.expect(rig.controller.sessionFile() == null);
    try rig.tree.tmp.dir.deleteFile(std.testing.io, ".drinky/sessions");
    try rig.tree.directory(".drinky/sessions");
    _ = rig.send(&.end_session);
    const saved = try retainedSessionText(gpa, &rig);
    defer gpa.free(saved);
    try testing.expectContains(saved, "Keep this.");
}

test "a clear that creates the missing resume file reports the move" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_resume,
        .files = &.{.{ ".drinky/sessions", "blocker" }},
        .saving = .resumable,
    });
    defer rig.deinit();
    try std.testing.expect(rig.controller.resumeFile() == null);
    try rig.tree.tmp.dir.deleteFile(std.testing.io, ".drinky/sessions");

    try std.testing.expect(rig.send(&.new_conversation).accepted());
    const moved = try rig.eventOf(.session_moved);
    moved.deinit(std.testing.allocator);
    try std.testing.expect(rig.controller.resumeFile() != null);
}

test "a clear retains or deletes the old conversation by the retain key that it reads" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    _ = rig.send(&.{ .send_message = "Kept task." });
    try rig.expectTurn(.stopped);
    try std.testing.expect(rig.controller.sessionFile() == null);

    try rig.tree.write(".drinky/config.json", testing.config_retain);
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    const kept = try retainedSessionText(gpa, &rig);
    defer gpa.free(kept);
    try testing.expectContains(kept, "Kept task.");
    _ = rig.send(&.{ .send_message = "Dropped task." });
    try rig.expectTurn(.stopped);
    const dropped = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(dropped);
    const temporary = try std.mem.concat(gpa, u8, &.{ dropped, ".tmp" });
    defer gpa.free(temporary);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = temporary, .data = "Draft." });

    try rig.tree.write(".drinky/config.json", "{}");
    try std.testing.expect(rig.send(&.new_conversation).accepted());
    try std.testing.expect(rig.controller.sessionFile() == null);
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(std.testing.io, dropped, .{}),
    );
    try std.Io.Dir.cwd().access(std.testing.io, temporary, .{});
    const still = try retainedSessionText(gpa, &rig);
    defer gpa.free(still);
    try std.testing.expectEqualStrings(kept, still);
}

fn retainedSessionText(gpa: std.mem.Allocator, rig: *testing.Rig) ![]u8 {
    const io = std.testing.io;
    var dir = try rig.tree.tmp.dir.openDir(io, ".drinky/sessions", .{ .iterate = true });
    defer dir.close(io);
    var found: ?[]u8 = null;
    errdefer if (found) |text| gpa.free(text);
    var iterator = dir.iterate();
    for (0..16) |_| {
        const entry = (try iterator.next(io)) orelse break;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;
        if (found != null) return error.TestExpectedOneSessionFile;
        found = try dir.readFileAlloc(io, entry.name, gpa, .unlimited);
    }
    return found orelse error.TestExpectedOneSessionFile;
}

test "a new conversation deletes the session file, a draft keeps it, and an end removes it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .config = testing.config_resume,
        .saving = .resumable,
    });
    defer rig.deinit();
    const path = try gpa.dupe(u8, rig.controller.sessionFile().?);
    defer gpa.free(path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    try std.testing.expect(try rig.controller.savedSession() == .unsaved);
    _ = rig.send(&.{ .send_message = "Fix the test." });
    try rig.expectTurn(.stopped);
    try std.Io.Dir.cwd().access(io, path, .{});
    try std.testing.expectEqualStrings(path, (try rig.controller.savedSession()).saved);

    _ = rig.send(&.new_conversation);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    try std.testing.expect(try rig.controller.savedSession() == .unsaved);
    _ = rig.send(&.{ .keep_interface = .{
        .draft = "Idea.",
        .verbose = false,
        .raw = false,
    } });
    for (0..16) |_| {
        if (!rig.controller.savePending()) break;
        try rig.pump();
    } else if (rig.controller.savePending()) return error.TestExpectedSave;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    var loaded = try SessionFile.decode(gpa, bytes);
    defer loaded.content.deinit();
    try std.testing.expectEqualStrings("Idea.", loaded.content.value.draft);
    try std.testing.expectEqual(@as(usize, 0), loaded.content.value.durable.items.len);

    _ = rig.send(&.end_session);
    try std.testing.expect(rig.controller.sessionFile() == null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
}

test "a restart warns before a rewind of a queued write or an unavailable subagent" {
    try expectInterruptedCall("write", true);
    try expectInterruptedCall("subagent", true);
    try expectInterruptedCall("readonly_subagent", false);
    try expectInterruptedCall("unknown", true);
}

fn expectInterruptedCall(name: []const u8, mutating: bool) !void {
    const gpa = std.testing.allocator;
    const call: core.Tool.Call = .{ .id = "call_1", .name = name, .arguments = "{}" };
    const canceled: core.Tool.Output = .{
        .content = "Drinky did not run the call because the turn ended.",
        .conditions = .initOne(.canceled),
    };
    const pending = [_]core.Conversation.Item{
        .{ .tool_call = call },
        .{ .tool_result = .{ .call_id = "call_1", .output = canceled } },
    };
    const content: SessionFile.Content = .{
        .awake_ms = 10,
        .durable = .{
            .items = &.{.{ .message = .{ .role = .user, .text = "Write it." } }},
            .pending = &pending,
            .unfinished = &.{"call_1"},
            .cache_key = "",
            .prompts = &.{.{ .item = 0, .turn = 0 }},
            .turn_count = 1,
            .measured = null,
        },
        .records = &.{.{
            .id = 1,
            .survives_discard = false,
            .work = null,
            .source = .{ .user = "Write it." },
        }},
        .turns = &.{.{
            .id = 4,
            .range = .{ .start = 0, .end = 0 },
            .prompt = "Write it.",
            .mutated = false,
            .joined = &.{},
            .ended = false,
        }},
        .account = "openai",
        .model = "gpt-5.6-sol",
        .effort = .low,
        .context_tokens = null,
        .offer = null,
        .waiting = &.{"Also this."},
        .draft = "",
        .verbose = false,
        .raw = false,
    };
    const bytes = try SessionFile.encode(gpa, &content);
    defer gpa.free(bytes);
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .files = &.{.{ ".drinky/sessions/0123456789abcdef.json", bytes }},
        .saving = .{ .@"resume" = ".drinky/sessions/0123456789abcdef.json" },
    });
    defer rig.deinit();
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.state.offer == .retry);
    try std.testing.expectEqual(.low, resumed.state.choice.effort);
    try std.testing.expectEqualStrings("Also this.", resumed.returned[0]);
    const result = for (resumed.records) |*record| {
        if (record.content == .tool_result) break record.content.tool_result;
    } else return error.TestExpectedResult;
    try std.testing.expect(result.output.conditions.contains(.canceled));
    try std.testing.expectEqual(
        core.Provider.Failure.Reason.interrupted,
        testing.eventOf(resumed.records, .request_failed).?.reason,
    );
    const turns = rig.controller.listTurns();
    try std.testing.expectEqual(@as(usize, 1), turns.len);
    try std.testing.expect(turns[0].id >= 4);

    try std.testing.expect(rig.send(&.retry).accepted());
    try rig.expectTurn(.stopped);
    const uncertain = "The call can have completed some or all of its work.";
    try testing.expectContains(result.output.content, uncertain);
    try testing.expectContains(rig.transport.requests.items[0], uncertain);
    try std.testing.expectEqual(mutating, rig.controller.listTurns()[0].drops_mutating_turn);
}

test "a missing resume path never receives a draft or replaces a neighboring file" {
    const io = std.testing.io;
    const cases = [_]struct { config: []const u8, save: bool, report: bool }{
        .{ .config = "{}", .save = false, .report = false },
        .{ .config = testing.config_retain, .save = true, .report = false },
        .{ .config = testing.config_resume, .save = true, .report = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .config = case.config,
            .files = &.{ .{ "example.json", "original" }, .{ "example.jso.tmp", "only copy" } },
            .saving = .{ .@"resume" = "example.jso" },
        });
        defer rig.deinit();
        const dir = rig.tree.tmp.dir;
        try std.testing.expectEqual(case.save, rig.controller.sessionFile() != null);
        try std.testing.expectEqual(case.report, rig.controller.resumeFile() != null);
        const started = try rig.snapshot();
        defer started.deinit(std.testing.allocator);
        try std.testing.expect(!started.resumed);
        try std.testing.expectEqual(0, started.records.len);
        const failure = started.state.notice.?.resume_failed;
        try std.testing.expect(failure.reason == .missing);
        try std.testing.expectEqualStrings("example.jso", failure.path);
        try std.testing.expect(rig.send(&.{ .keep_interface = .{
            .draft = "New draft.",
            .verbose = false,
            .raw = false,
        } }).accepted());
        if (rig.controller.sessionFile()) |path| {
            const root = try rig.tree.path(".drinky/sessions/");
            try std.testing.expect(std.mem.startsWith(u8, path, root));
            try std.Io.Dir.cwd().access(io, path, .{});
        }
        try std.testing.expectError(error.FileNotFound, dir.access(io, "example.jso", .{}));
        try std.testing.expectError(error.FileNotFound, dir.access(io, "example.jso.lock", .{}));
        try std.testing.expect(rig.send(&.end_session).accepted());
        var buffer: [32]u8 = undefined;
        const original = try dir.readFile(io, "example.json", &buffer);
        try std.testing.expectEqualStrings("original", original);
        const text = try dir.readFile(io, "example.jso.tmp", &buffer);
        try std.testing.expectEqualStrings("only copy", text);
    }
}

test "a failed resume reports the reason, preserves the file, and saves new work separately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    const cases = [_]struct { bytes: []const u8, reason: std.meta.Tag(SessionFile.Failure) }{
        .{ .bytes = "{}", .reason = .lock_unavailable },
        .{ .bytes = "private", .reason = .unreadable },
        .{ .bytes = "{\"format\":1}", .reason = .incompatible },
        .{ .bytes = "{", .reason = .damaged },
    };
    for (cases) |case| {
        var tree: testing.Tree = try .init();
        defer tree.deinit();
        try tree.write(sub_path, case.bytes);
        const path = try tree.path(sub_path);
        var held = if (case.reason == .lock_unavailable)
            try SessionFile.claim(gpa, io, path)
        else
            null;
        defer if (held) |*file| file.close(io, .release);
        var vtable = io.vtable.*;
        if (case.reason == .unreadable) vtable.dirOpenFile = refuseSessionRead;
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .io = .{ .userdata = io.userdata, .vtable = &vtable },
            .config = testing.config_resume,
            .saving = .{ .@"resume" = path },
        });
        defer rig.deinit();
        const started = try rig.snapshot();
        defer started.deinit(gpa);
        try std.testing.expect(!started.resumed);
        try std.testing.expectEqual(0, started.records.len);
        const failure = started.state.notice.?.resume_failed;
        try std.testing.expectEqualStrings(path, failure.path);
        try std.testing.expectEqual(case.reason, std.meta.activeTag(failure.reason));
        if (failure.reason == .unreadable)
            try std.testing.expectEqualStrings("AccessDenied", failure.reason.unreadable);
        try std.testing.expect(rig.send(&.{ .keep_interface = .{
            .draft = "New draft.",
            .verbose = false,
            .raw = false,
        } }).accepted());
        const fresh = rig.controller.resumeFile().?;
        try std.testing.expect(!std.mem.eql(u8, path, fresh));
        try std.Io.Dir.cwd().access(io, fresh, .{});
        try std.testing.expect(rig.send(&.end_session).accepted());
        const kept = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(kept);
        try std.testing.expectEqualStrings(case.bytes, kept);
    }
}

fn refuseSessionRead(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    if (std.mem.endsWith(u8, path, "0123456789abcdef.json")) return error.AccessDenied;
    return std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
}

test "a lock that disappears before reopen does not make the session missing" {
    try expectResumeLockFailure(.vanished);
}

test "denied lock creation does not make a readable session unreadable" {
    try expectResumeLockFailure(.denied);
}

fn expectResumeLockFailure(problem: enum { vanished, denied }) !void {
    const path = "example.json";
    const session = .{ path, "original" };
    var vtable = std.testing.io.vtable.*;
    switch (problem) {
        .vanished => vtable.dirOpenFile = removeLockBeforeOpen,
        .denied => vtable.dirCreateFile = refuseLockCreation,
    }
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable },
        .files = switch (problem) {
            .vanished => &.{ session, .{ path ++ ".lock", "" } },
            .denied => &.{session},
        },
        .saving = .{ .@"resume" = path },
    });
    defer rig.deinit();
    const started = try rig.snapshot();
    defer started.deinit(std.testing.allocator);
    const failure = started.state.notice.?.resume_failed;
    const expected: ?[]const u8 = switch (problem) {
        .vanished => null,
        .denied => "AccessDenied",
    };
    try std.testing.expectEqualDeep(expected, failure.reason.lock_unavailable);
    var buffer: [32]u8 = undefined;
    const original = try rig.tree.tmp.dir.readFile(std.testing.io, path, &buffer);
    try std.testing.expectEqualStrings("original", original);
}

fn removeLockBeforeOpen(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    if (std.mem.endsWith(u8, path, "example.json.lock"))
        dir.deleteFile(std.testing.io, path) catch unreachable;
    return std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
}

fn refuseLockCreation(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.CreateFileOptions,
) std.Io.File.OpenError!std.Io.File {
    if (std.mem.endsWith(u8, path, "example.json.lock")) return error.AccessDenied;
    return std.testing.io.vtable.dirCreateFile(userdata, dir, path, options);
}

test "a foreign file at a reserved path is not a saved session" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .config = testing.config_retain });
    defer rig.deinit();
    const path = rig.controller.sessionFile().?;
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = "other" });
    try std.testing.expect(try rig.controller.savedSession() == .unsaved);
}

test "a failed save with an older snapshot keeps the path unavailable until the next save" {
    const io = std.testing.io;
    var vtable = io.vtable.*;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .config = testing.config_retain,
        .io = .{ .userdata = io.userdata, .vtable = &vtable },
    });
    defer rig.deinit();
    const path = try std.testing.allocator.dupe(u8, rig.controller.sessionFile().?);
    defer std.testing.allocator.free(path);
    for ([_][]const u8{ "First.", "Second.", "Third." }, 0..) |draft, index| {
        if (index == 1) vtable.dirRename = testing.refuseRename;
        try std.testing.expect(rig.send(&.{ .keep_interface = .{
            .draft = draft,
            .verbose = false,
            .raw = false,
        } }).accepted());
        vtable.dirRename = io.vtable.dirRename;
        try std.Io.Dir.cwd().access(io, path, .{});
        const saved = try rig.controller.savedSession();
        if (index == 1) {
            try std.testing.expect(saved == .unsaved);
        } else try std.testing.expectEqualStrings(path, saved.saved);
    }
}

test "a failed save warns once until a save succeeds again" {
    const gpa = std.testing.allocator;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .config = testing.config_resume, .saving = .resumable });
    defer rig.deinit();
    const drafts = [_]struct { text: []const u8, directory: bool }{
        .{ .text = "A", .directory = false },
        .{ .text = "B", .directory = false },
        .{ .text = "C", .directory = true },
        .{ .text = "D", .directory = false },
    };
    for (drafts) |draft| {
        if (draft.directory)
            try rig.tree.directory(".drinky/sessions")
        else
            try rig.tree.tmp.dir.deleteTree(std.testing.io, ".drinky/sessions");
        _ = rig.send(&.{ .keep_interface = .{
            .draft = draft.text,
            .verbose = false,
            .raw = false,
        } });
        const saved = try rig.controller.savedSession();
        try std.testing.expectEqual(draft.directory, saved == .saved);
    }
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(gpa);
    var warnings: usize = 0;
    for (snapshot.records) |*record| {
        if (record.content == .event and record.content.event == .session_unsaved) warnings += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), warnings);
}

test "a resume restores a session file older than the retention" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const content = emptySessionContent("Old draft.");
    const bytes = try SessionFile.encode(gpa, &content);
    defer gpa.free(bytes);
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .files = &.{.{ sub_path, bytes }} });
    defer rig.deinit();
    const path = try rig.tree.path(sub_path);
    var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(0) } });
    file.close(io);

    try rig.restart(.{ .@"resume" = path });
    const resumed = try rig.snapshot();
    defer resumed.deinit(gpa);
    try std.testing.expect(resumed.resumed);
    try std.testing.expectEqualStrings("Old draft.", resumed.draft);
}

fn emptySessionContent(draft: []const u8) SessionFile.Content {
    return .{
        .awake_ms = 0,
        .durable = .{
            .items = &.{},
            .cache_key = "",
            .prompts = &.{},
            .turn_count = 0,
            .measured = null,
        },
        .records = &.{},
        .turns = &.{},
        .account = null,
        .model = null,
        .effort = .high,
        .context_tokens = null,
        .offer = null,
        .waiting = &.{},
        .draft = draft,
        .verbose = false,
        .raw = false,
    };
}

test "only a start without a resume deletes an old session file of another session" {
    const io = std.testing.io;
    const other_sub_path = ".drinky/sessions/fedcba9876543210.json";
    const cases = [_]struct { saving: SessionFile.Request, kept: bool }{
        .{ .saving = .unresumable, .kept = false },
        .{ .saving = .resumable, .kept = false },
        .{ .saving = .{ .@"resume" = ".drinky/sessions/0123456789abcdef.json" }, .kept = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{ .files = &.{.{ other_sub_path, "{}" }} });
        defer rig.deinit();
        var file = try rig.tree.tmp.dir.openFile(io, other_sub_path, .{ .mode = .read_write });
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(0) } });
        file.close(io);

        try rig.restart(case.saving);
        const lookup = rig.tree.tmp.dir.access(io, other_sub_path, .{});
        if (case.kept) try lookup else try std.testing.expectError(error.FileNotFound, lookup);
    }
}

test "a start creates a new session file only while the config turns resume or retain on" {
    const broken = ".drinky/sessions/0123456789abcdef.json";
    const retain = "{\"session\":{\"retain\":true}}";
    const cases = [_]struct { config: []const u8, saving: SessionFile.Request, saved: bool }{
        .{ .config = "{}", .saving = .resumable, .saved = false },
        .{ .config = "{\"session\":{\"resume\":false}}", .saving = .resumable, .saved = false },
        .{ .config = testing.config_resume, .saving = .resumable, .saved = true },
        .{ .config = testing.config_resume, .saving = .unresumable, .saved = false },
        .{ .config = retain, .saving = .unresumable, .saved = true },
        .{ .config = retain, .saving = .{ .@"resume" = broken }, .saved = true },
        .{ .config = "{}", .saving = .{ .@"resume" = broken }, .saved = false },
        .{ .config = testing.config_resume, .saving = .{ .@"resume" = broken }, .saved = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .config = case.config,
            .files = &.{.{ broken, "{" }},
            .saving = case.saving,
        });
        defer rig.deinit();
        try std.testing.expectEqual(case.saved, rig.controller.sessionFile() != null);
    }
}

test "a start without a resume deletes a session file older than the configured retention" {
    const io = std.testing.io;
    const sub_path = ".drinky/sessions/fedcba9876543210.json";
    const run: Startup = .{ .run = .{
        .model = "openai/gpt-5.6-sol",
        .effort = .high,
        .prompt = "Check.",
    } };
    const longer = "{\"session\":{\"retention_days\":30}}";
    const cases = [_]struct { startup: Startup, config: []const u8, kept: bool }{
        .{ .startup = .session, .config = "{}", .kept = false },
        .{ .startup = .session, .config = longer, .kept = true },
        .{ .startup = run, .config = testing.config_resume, .kept = false },
        .{ .startup = run, .config = longer, .kept = true },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .config = case.config,
            .files = &.{.{ sub_path, "{}" }},
            .replies = &.{.{ .body = providers.testing.reply_stream }},
        });
        defer rig.deinit();
        const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
        const age_ms = 10 * std.time.ms_per_day;
        var file = try rig.tree.tmp.dir.openFile(io, sub_path, .{ .mode = .read_write });
        try file.setTimestamps(io, .{ .modify_timestamp = .{
            .new = .fromNanoseconds(@as(i96, now_ms - age_ms) * std.time.ns_per_ms),
        } });
        file.close(io);

        rig.created.startup = case.startup;
        try rig.restart(.unresumable);
        if (case.startup == .run) {
            try rig.expectTurn(.stopped);
            try std.testing.expect(rig.controller.sessionFile() == null);
        }
        const lookup = rig.tree.tmp.dir.access(io, sub_path, .{});
        if (case.kept) try lookup else try std.testing.expectError(error.FileNotFound, lookup);
    }
}

test "a resume refuses a missing turn prompt or a missing removal target" {
    var content = emptySessionContent("");
    content.durable.items = &.{.{ .message = .{ .role = .user, .text = "Fix it." } }};
    content.durable.turn_count = 1;
    content.turns = &.{.{
        .id = 1,
        .range = .{ .start = 0, .end = 0 },
        .prompt = "Fix it.",
        .mutated = false,
        .joined = &.{},
        .ended = true,
    }};
    content.durable.prompts = &.{};
    try expectInvalidSession(&content);

    content.durable.prompts = &.{.{ .item = 0, .turn = 0 }};
    content.offer = .removal;
    var turn = content.turns[0];
    turn.joined = &.{"More."};
    turn.range.end = 1;
    content.turns = &.{turn};
    content.records = &.{.{
        .id = 1,
        .source = .{ .user = "Fix it." },
        .survives_discard = false,
        .work = null,
    }};
    try expectInvalidSession(&content);
}

fn expectInvalidSession(content: *const SessionFile.Content) !void {
    const gpa = std.testing.allocator;
    const bytes = try SessionFile.encode(gpa, content);
    defer gpa.free(bytes);
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .files = &.{.{ sub_path, bytes }}, .saving = .{ .@"resume" = sub_path } });
    defer rig.deinit();
    const started = try rig.snapshot();
    defer started.deinit(gpa);
    try std.testing.expect(!started.resumed);
    const failure = started.state.notice.?.resume_failed;
    try std.testing.expectEqualStrings("InvalidSession", failure.reason.damaged);
}

test "a resume refuses a session file whose bytes changed after the save" {
    const gpa = std.testing.allocator;
    var content = emptySessionContent("Draft.");
    content.records = &.{.{
        .id = 1,
        .survives_discard = true,
        .work = null,
        .source = .{ .user = "Fix it." },
    }};
    const saved = try SessionFile.encode(gpa, &content);
    defer gpa.free(saved);
    const id_max = std.fmt.comptimePrint("\"id\":{d},", .{std.math.maxInt(u64)});
    const damaged = try std.mem.replaceOwned(u8, gpa, saved, "\"id\":1,", id_max);
    defer gpa.free(damaged);
    try std.testing.expect(!std.mem.eql(u8, saved, damaged));
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .files = &.{.{ sub_path, damaged }}, .saving = .{ .@"resume" = sub_path } });
    defer rig.deinit();
    const started = try rig.snapshot();
    defer started.deinit(gpa);
    try std.testing.expect(!started.resumed);
    const failure = started.state.notice.?.resume_failed;
    try std.testing.expectEqualStrings("ChecksumMismatch", failure.reason.damaged);
    const kept = try rig.tree.tmp.dir.readFileAlloc(std.testing.io, sub_path, gpa, .unlimited);
    defer gpa.free(kept);
    try std.testing.expectEqualStrings(damaged, kept);
}

test "a ChatGPT turn retries a 401 with the saved user and workspace" {
    const account = accounts.testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .selected_account = account,
        .store = accounts.testing.ChatGpt.saved(.{ .generation = "a" }),
        .models = &.{.{ .account = account, .names = &.{"listed"} }},
        .replies = &.{ rejected_reply, .{ .body = providers.testing.reply_stream } },
    });
    defer rig.deinit();
    try rig.tree.write(".drinky/auth.json", accounts.testing.ChatGpt.saved(.{
        .client = "another-workspace",
        .subject = "another-user",
        .generation = "b",
    }));
    try std.testing.expect(rig.send(&.{ .send_message = "Continue." }).accepted());
    try rig.expectTurn(.stopped);
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try expectRequest(&rig, 0, "authorization: Bearer access-a\n");
    try expectRequest(&rig, 1, "authorization: Bearer access-b\n");
    try expectRequest(&rig, 1, "\"text\":\"Continue.\"");
}

test "after stale ChatGPT logout direct selection uses the latest list or starts sign-in" {
    const account = accounts.testing.openai_chatgpt;
    const Change = enum { replaced_during, replaced_before, list_changed, removed_before };
    for (std.enums.values(Change)) |change| {
        const replaced = change != .removed_before;
        const during = change == .replaced_during;
        const io = std.testing.io;
        var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .authenticated = false,
            .selected_account = account,
            .store = accounts.testing.ChatGpt.saved(.{ .generation = "a" }),
            .remembered = &.{.{ .account = account, .name = "earlier" }},
            .replies = &.{.{ .status = .bad_request, .hold = &hold }},
        });
        defer rig.deinit();
        defer hold.released.set(io);
        const command: Command = .{ .sign_out = .{ .account = account } };
        if (during) {
            try std.testing.expect(rig.send(&command).accepted());
            try hold.reached.wait(io);
        }
        try rig.tree.write(".drinky/auth.json", switch (change) {
            .replaced_before, .list_changed => accounts.testing.ChatGpt.saved(.{
                .generation = "b",
                .client = "other",
            }),
            .replaced_during => accounts.testing.ChatGpt.saved(.{
                .generation = "b",
                .subject = "other",
            }),
            .removed_before => "{}",
        });
        var other: accounts.testing.Rig = undefined;
        try other.init(std.testing.allocator, io, &.{ .home = rig.tree.root });
        defer other.deinit();
        if (replaced) try other.seed(account, &.{"earlier"});
        hold.released.set(io);
        if (!during) try std.testing.expect(rig.send(&command).accepted());
        (try rig.state(.idle)).deinit(std.testing.allocator);
        try std.testing.expectEqual(@intFromBool(during), rig.transport.requests.items.len);
        const released = try rig.snapshot();
        defer released.deinit(std.testing.allocator);
        try std.testing.expect(released.state.choice.account == null);
        const record = testing.eventOf(released.records, .signed_out).?;
        try std.testing.expectEqual(.released_stale, record.local);
        const remote: accounts.oauth.store.Revocation = if (during) .unconfirmed else .not_targeted;
        try std.testing.expectEqual(remote, record.revocation.?);
        try expectRefusal(rig.send(&.{ .send_message = "Private." }), .signed_out);
        if (change == .list_changed) {
            _ = rig.controller.listModels(accounts.testing.openai);
            try other.seed(account, &.{"latest"});
        }
        const selected = rig.send(&.{ .select_account = account });
        try std.testing.expect(selected.accepted());
        if (replaced) {
            try std.testing.expect(selected.operation == null);
            const after = try rig.snapshot();
            defer after.deinit(std.testing.allocator);
            const use = testing.eventOf(after.records, .use_changed).?;
            if (change == .list_changed) {
                try std.testing.expectEqualDeep(Record.Event.Use{ .account = .{
                    .account = account,
                    .step = .select_model,
                } }, use);
                try std.testing.expect(after.state.choice.model == null);
                try std.testing.expect(rig.send(&.{ .select_model = .{
                    .account = account,
                    .model = "latest",
                } }).accepted());
            } else {
                try std.testing.expectEqualDeep(Record.Event.Use{ .model = .{
                    .account = account,
                    .model = "earlier",
                } }, use);
                try std.testing.expect(after.state.choice.usesModel(account, "earlier"));
            }
        } else {
            std.testing.allocator.free(try rig.authorizationUrl());
            try std.testing.expect(rig.send(&.{ .cancel = selected.operation.? }).accepted());
            _ = try rig.eventOf(.sign_in_ended);
        }
    }
}

test "a corrupt or unwritable ChatGPT registration prevents a sign-out and a handoff" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_chatgpt;
    const Case = enum { confirmed, unconfirmed, corrupt };
    for (std.enums.values(Case)) |case| {
        const corrupt = case == .corrupt;
        var vtable = std.testing.io.vtable.*;
        if (!corrupt) vtable.dirRename = testing.refuseCredentialRename;
        var rig: testing.Rig = undefined;
        try rig.init(&.{
            .io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable },
            .selected_account = account,
            .store = accounts.testing.ChatGpt.saved(.{ .generation = "a" }),
            .models = &.{.{ .account = account, .names = &.{"listed"} }},
            .replies = &.{.{ .status = if (case == .unconfirmed) .bad_request else .ok }},
        });
        defer rig.deinit();
        if (corrupt) try rig.tree.write(".drinky/auth.json", "{\"openai-chatgpt\":{}}");
        try std.testing.expect(rig.send(&.{ .sign_out = .{ .account = account } }).accepted());
        (try rig.state(.idle)).deinit(gpa);
        const cause = if (corrupt) error.BadCredentials else error.AccessDenied;
        const remote: accounts.oauth.store.Revocation = switch (case) {
            .confirmed => .confirmed,
            .unconfirmed => .unconfirmed,
            .corrupt => .not_targeted,
        };
        const after = try rig.snapshot();
        defer after.deinit(gpa);
        const record = testing.eventOf(after.records, .sign_out_failed).?.registration;
        try std.testing.expectEqual(account, record.account);
        try std.testing.expectEqualStrings(@errorName(cause), record.cause);
        try std.testing.expectEqual(remote, record.revocation);
        try std.testing.expect(testing.eventOf(after.records, .signed_out) == null);
        if (!corrupt) {
            const path = try rig.tree.path(".drinky/auth.json");
            var file = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
            defer file.deinit();
            const entry = file.entry("openai-chatgpt").?;
            try std.testing.expect(std.mem.eql(u8, "refresh-a", entry.get("refresh").?.string));
        }
        try std.testing.expect(after.state.choice.usesModel(account, "listed"));
        try std.testing.expect(rig.controller.listAccounts()[account].authenticated);
        try std.testing.expectEqual(1, rig.controller.listModels(account).len);
        try std.testing.expectEqual(@intFromBool(!corrupt), rig.transport.requests.items.len);
    }
}

test "a canceled ChatGPT revocation keeps the draft, conversation and a later registration" {
    const account = accounts.testing.openai_chatgpt;
    const fallback = accounts.testing.openai;
    const io = std.testing.io;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = io };
    var rig: testing.Rig = undefined;
    try rig.init(&.{
        .selected_account = account,
        .store = accounts.testing.ChatGpt.saved(.{ .generation = "a" }),
        .models = &.{
            .{ .account = account, .names = &.{"listed"} },
            .{ .account = fallback, .names = &.{"other"} },
        },
        .replies = &.{ .{ .body = providers.testing.reply_stream }, .{ .stall = &stall } },
    });
    defer rig.deinit();
    try std.testing.expect(rig.send(&.{ .send_message = "Keep this." }).accepted());
    try rig.expectTurn(.stopped);
    const command: Command = .{ .sign_out = .{ .account = account } };
    const id = rig.send(&command).operation.?;
    try stall.reached.wait(io);
    const pending = try rig.snapshot();
    defer pending.deinit(std.testing.allocator);
    try std.testing.expectEqual(id, pending.state.work.sign_out.operation);
    try std.testing.expectEqual(account, pending.state.work.sign_out.account);
    try expectRefusal(rig.send(&command), .busy);
    try expectRefusal(rig.send(&.{ .send_message = "Busy." }), .busy);
    try expectRefusal(rig.send(&.{ .select_account = fallback }), .busy);
    try expectRefusal(rig.send(&.{ .fetch_models = .{ .account = fallback } }), .busy);
    try expectRefusal(rig.send(&.{ .cancel = id + 1 }), .stale);
    try std.testing.expect(rig.send(&.{ .keep_interface = .{
        .draft = "Draft.",
        .verbose = false,
        .raw = false,
    } }).accepted());
    const path = try rig.tree.path(".drinky/auth.json");
    {
        var auth = try accounts.json_store.Transaction.begin(std.testing.allocator, io, &.{
            .path = path,
            .key = accounts.Account.table[account].id,
        }, .{ .wait_ms = 0 });
        defer auth.deinit();
        var file = (try auth.read()).?;
        defer file.deinit();
        const entry = file.entry("openai-chatgpt") orelse return error.RemovedBeforeRevocation;
        try std.testing.expectEqualStrings("refresh-a", entry.get("refresh").?.string);
        try auth.write(.{
            .access = "replacement",
            .refresh = "next",
            .expires_ms = 4102444800000,
            .client_id = "new",
            .subject = "other",
            .scope = "chatgpt.tokens.use.direct",
        }, .{});
    }
    {
        var other: accounts.testing.Rig = undefined;
        try other.init(std.testing.allocator, io, &.{ .home = rig.tree.root });
        defer other.deinit();
        try other.seed(account, &.{"replacement"});
    }
    try std.testing.expect(rig.send(&.{ .cancel = id }).accepted());
    try std.testing.expect(rig.send(&.{ .cancel = id }).accepted());
    (try rig.state(.idle)).deinit(std.testing.allocator);
    try std.testing.expect(stall.canceled);
    try expectRefusal(rig.send(&.{ .cancel = id }), .stale);
    const after = try rig.snapshot();
    defer after.deinit(std.testing.allocator);
    const record = testing.eventOf(after.records, .signed_out).?;
    try std.testing.expectEqual(.released_stale, record.local);
    try std.testing.expectEqual(.unconfirmed, record.revocation.?);
    try std.testing.expect(after.state.choice.usesModel(fallback, "other"));
    try std.testing.expectEqualStrings("Draft.", after.draft);
    try testing.expectUsers(after.records, &.{"Keep this."});
    try std.testing.expect(rig.controller.listAccounts()[account].authenticated);
    const models = rig.controller.listModels(account);
    try std.testing.expectEqual(1, models.len);
    try std.testing.expectEqualStrings("replacement", models[0].name);
    try std.testing.expect(rig.send(&.{ .sign_out = .{ .account = fallback } }).accepted());
    const later = try rig.snapshot();
    defer later.deinit(std.testing.allocator);
    try std.testing.expect(later.state.choice.isActive(account));
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
}

const chatgpt_grant_format =
    "{{\"id_token\":\"{[id_token]s}\",\"access_token\":\"{[access_token]s}\"," ++
    "\"refresh_token\":\"refresh\",\"scope\":\"{[scope]s}\",\"expires_in\":3600}}";

test "ChatGPT signs in, lists public models, completes a tool turn and revokes the grant" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    const operation = rig.send(&.{ .select_account = account }).operation.?;
    const url = try rig.authorizationUrl();
    defer gpa.free(url);
    try testing.expectContains(url, "https://auth.openai.com/api/accounts/authorize?" ++
        "client_id=dynamic_agent_client&agent_name_hint=Drinky");
    try testing.expectContains(url, "&code_challenge_method=S256");
    try testing.expectContains(url, "&scope=openid%20profile%20email%20offline_access%20" ++
        "resource.invoke%20chatgpt.tokens.use.direct");
    const endpoint = "redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback" ++
        "&resource=https%3A%2F%2Fapi.openai.com%2Fv1";
    try testing.expectContains(url, "redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback");
    try testing.expectContains(url, "resource=https%3A%2F%2Fapi.openai.com%2Fv1");
    try std.testing.expect(std.mem.find(u8, url, "id_token_hint") == null);
    const nonce = try testing.parameter(url, "nonce");
    try std.testing.expect(!std.mem.eql(u8, nonce, try testing.parameter(url, "state")));
    const token = try accounts.testing.ChatGpt.issue(gpa, nonce);
    defer gpa.free(token);
    const grant = try gpa.print(chatgpt_grant_format, .{
        .id_token = token,
        .access_token = "access",
        .scope = "openid chatgpt.tokens.use.direct",
    });
    defer gpa.free(grant);
    const call = "\"id\":\"fc1\",\"type\":\"function_call\",\"call_id\":\"run1\"," ++
        "\"namespace\":\"drinky\",\"name\":\"describe_drinky\"";
    rig.transport.replies = &.{
        .{ .body = grant },
        .{ .body = accounts.testing.ChatGpt.keys },
        .{ .body =
        \\{"models":[{"slug":"hidden"},{"slug":"listed","visibility":"list"},
        \\ {"slug":"other","visibility":"hide"},{"slug":"extra","visibility":"list"}]}
        },
        .{ .body = accounts.testing.metadataDocument("extra", "responses") },
        .{ .body = "data: {\"type\":\"response.output_item.added\",\"item\":{" ++
            call ++ "}}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc1\"," ++
            "\"delta\":\"{}\"}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"item\":{" ++ call ++
            ",\"arguments\":\"{}\"}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"output\":[{" ++
            call ++ "}]}}\n\n" },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
    };
    const path = try rig.tree.path(".drinky/auth.json");
    var pending = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
    defer pending.deinit();
    const host = pending.entry("openai_host").?.get("ext_agent_host_id").?.string;
    try std.testing.expectEqual(45, host.len);
    try std.testing.expect(std.mem.startsWith(u8, host, "urn:uuid:"));
    try std.testing.expectEqual('4', host[23]);
    try std.testing.expect(std.mem.findScalar(u8, "89ab", host[28]) != null);
    const encoded = try testing.parameter(url, "ext_agent_host_id");
    try std.testing.expect(std.mem.endsWith(u8, encoded, host[9..]));
    try submitRegistration(&rig, operation, &.{
        .url = url,
        .fields = "code=one%2Btwo%26three&client_id=issued",
    });
    try expectSignInEnd(&rig, operation, true);
    try expectRequest(&rig, 0, "POST https://auth.openai.com/api/accounts/oauth/token\n" ++
        "content-type: application/x-www-form-urlencoded\n\n" ++
        "grant_type=authorization_code&client_id=issued&code=one%2Btwo%26three&");
    try expectRequest(&rig, 0, endpoint);
    try expectVerifier(&rig, 0, url);
    var saved = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
    defer saved.deinit();
    const entry = saved.entry("openai-chatgpt").?;
    try std.testing.expectEqualStrings("subject", entry.get("subject").?.string);
    try std.testing.expectEqualStrings("issued", entry.get("client_id").?.string);
    try std.testing.expect(!entry.contains("id_token"));
    const fetch = rig.send(&.{ .fetch_models = .{ .account = account } });
    try expectFetchEnd(&rig, fetch.operation.?, true);
    try expectRequest(&rig, 2, "GET https://api.openai.com/v1/models\n");
    const metadata = "https://models.dev/experimental/v2.0/providers/openai-chatgpt.json";
    try expectRequest(&rig, 3, "GET " ++ metadata);
    const models = rig.controller.listModels(account);
    try std.testing.expectEqual(2, models.len);
    try std.testing.expectEqualStrings("listed", models[0].name);
    try std.testing.expectEqualStrings("extra", models[1].name);
    try std.testing.expect(rig.send(&.{ .select_model = .{
        .account = account,
        .model = "listed",
    } }).accepted());
    try std.testing.expect(rig.send(&.{ .send_message = "Describe this harness." }).accepted());
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 4, "POST https://api.openai.com/v1/responses\n");
    try expectRequest(&rig, 5, "\"model\":\"listed\"");
    try expectRequest(&rig, 5, "\"namespace\":\"drinky\",\"call_id\":\"run1\"");
    try expectRequest(&rig, 5, "\"type\":\"function_call_output\",\"call_id\":\"run1\"");
    try expectRequest(&rig, 5, "Client reference facts.");
    for ([_]usize{ 2, 4, 5 }) |index| {
        try expectRequest(&rig, index, "authorization: Bearer access\n");
        const request = rig.transport.requests.items[index];
        try std.testing.expect(std.mem.find(u8, request, "chatgpt-account-id:") == null);
        try std.testing.expect(std.mem.find(u8, request, token) == null);
    }
    rig.created.startup = .{ .run = .{
        .model = "openai-chatgpt/listed",
        .effort = .high,
        .prompt = "Check.",
    } };
    try rig.restart(.unresumable);
    try rig.expectTurn(.stopped);
    try expectRequest(&rig, 6, "authorization: Bearer access\n");
    rig.created.startup = .session;
    try rig.restart(.unresumable);
    const logout = rig.send(&.{ .sign_out = .{ .account = account } });
    const active = try rig.state(.sign_out);
    defer active.deinit(gpa);
    try std.testing.expectEqual(logout.operation.?, active.work.sign_out.operation);
    (try rig.state(.idle)).deinit(gpa);
    const after = try rig.snapshot();
    defer after.deinit(gpa);
    const record = testing.eventOf(after.records, .signed_out).?;
    try std.testing.expect(record.local.removed.models_remove_error == null);
    try std.testing.expectEqual(.confirmed, record.revocation.?);
    try std.testing.expectEqual(0, rig.controller.listModels(account).len);
    var removed = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
    defer removed.deinit();
    try std.testing.expect(removed.entry("openai-chatgpt") == null);
    try std.testing.expect(removed.entry("openai") != null);
    const retained = removed.entry("openai_host").?.get("ext_agent_host_id").?.string;
    try std.testing.expectEqualStrings(host, retained);
    try std.testing.expectEqual(8, rig.transport.requests.items.len);
    try expectRequest(&rig, 7, "token=refresh&token_type_hint=refresh_token&client_id=issued");
}

fn expectVerifier(rig: *testing.Rig, index: usize, url: []const u8) !void {
    const verifier = try testing.parameter(rig.transport.requests.items[index], "code_verifier");
    var digest: [32]u8 = undefined;
    var challenge: [43]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(verifier, &digest, .{});
    try std.testing.expectEqualStrings(
        std.base64.url_safe_no_pad.Encoder.encode(&challenge, &digest),
        try testing.parameter(url, "code_challenge"),
    );
}

fn submitRegistration(
    rig: *testing.Rig,
    operation: u64,
    callback: *const struct { url: []const u8, fields: []const u8 },
) !void {
    const line = try std.testing.allocator.print(
        "http://127.0.0.1:1455/auth/callback?{s}&state={s}",
        .{ callback.fields, try testing.parameter(callback.url, "state") },
    );
    defer std.testing.allocator.free(line);
    try std.testing.expect(rig.send(&.{ .submit_callback = .{
        .operation = operation,
        .line = line,
    } }).accepted());
}

fn expectSignInEnd(rig: *testing.Rig, operation: u64, signed_in: bool) !void {
    const event = try rig.eventOf(.sign_in_ended);
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(operation, event.sign_in_ended.operation);
    try std.testing.expectEqual(signed_in, event.sign_in_ended.signed_in);
}

const invalid_grant: providers.testing.FakeTransport.Reply = .{
    .status = .bad_request,
    .body = "{\"error\":\"invalid_grant\"}",
};

fn expectFreshAuthorization(options: *const struct { first: []const u8, next: []const u8 }) !void {
    inline for (.{ "ext_agent_host_id", "redirect_uri", "scope", "resource" }) |name| {
        try std.testing.expectEqualStrings(
            try testing.parameter(options.first, name),
            try testing.parameter(options.next, name),
        );
    }
    inline for (.{ "state", "nonce", "code_challenge" }) |name| {
        try std.testing.expect(!std.mem.eql(
            u8,
            try testing.parameter(options.first, name),
            try testing.parameter(options.next, name),
        ));
    }
}

fn reauthorize(rig: *testing.Rig, operation: u64) ![]u8 {
    const gpa = std.testing.allocator;
    const first = try rig.authorizationUrl();
    defer gpa.free(first);
    const shown = try rig.snapshot();
    defer shown.deinit(gpa);
    const id = shown.records[shown.records.len - 1].id;
    try submitRegistration(rig, operation, &.{
        .url = first,
        .fields = "code=spent&client_id=issued",
    });
    const update = try rig.eventOf(.replace_record);
    defer update.deinit(gpa);
    const record = &update.replace_record;
    try std.testing.expectEqual(id, record.id);
    try std.testing.expectEqual(.authorization, std.meta.activeTag(record.content));
    const next = record.content.authorization.url;
    try testing.expectContains(next, "/authorize?client_id=issued&");
    try std.testing.expect(std.mem.find(u8, next, "agent_name_hint") == null);
    try expectFreshAuthorization(&.{ .first = first, .next = next });
    return gpa.dupe(u8, next);
}

fn expectPrivateRegistration(rig: *testing.Rig) !void {
    const gpa = std.testing.allocator;
    const saved = try retainedSessionText(gpa, rig);
    defer gpa.free(saved);
    try testing.expectContains(saved, "Draft.");
    try std.testing.expect(std.mem.find(u8, saved, "client_id") == null);
    try std.testing.expect(std.mem.find(u8, saved, "/authorize?") == null);
}

test "the session file omits a pending ChatGPT authorization" {
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .config = testing.config_retain });
    defer rig.deinit();
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft.", .verbose = false, .raw = false } });
    _ = rig.send(&.{ .select_account = accounts.testing.openai_chatgpt });
    std.testing.allocator.free(try rig.authorizationUrl());
    try expectPrivateRegistration(&rig);
}

test "invalid_grant replaces the ChatGPT authorization in one sign-in with a fresh grant" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .config = testing.config_retain, .replies = &.{invalid_grant} });
    defer rig.deinit();
    rig.browser.opens = true;
    _ = rig.send(&.{ .keep_interface = .{ .draft = "Draft.", .verbose = false, .raw = false } });
    const operation = rig.send(&.{ .select_account = account }).operation.?;
    const url = try reauthorize(&rig, operation);
    defer gpa.free(url);
    try expectPrivateRegistration(&rig);
    const token = try accounts.testing.ChatGpt.issue(gpa, try testing.parameter(url, "nonce"));
    defer gpa.free(token);
    const grant = try gpa.print(chatgpt_grant_format, .{
        .id_token = token,
        .access_token = "new",
        .scope = "chatgpt.tokens.use.direct",
    });
    defer gpa.free(grant);
    rig.transport.replies = &.{
        invalid_grant, .{ .body = grant }, .{ .body = accounts.testing.ChatGpt.keys },
    };
    try submitRegistration(&rig, operation, &.{ .url = url, .fields = "code=fresh" });
    try expectSignInEnd(&rig, operation, true);
    try expectRequest(&rig, 0, "&client_id=issued&code=spent&");
    try expectRequest(&rig, 1, "&client_id=issued&code=fresh&");
    try expectVerifier(&rig, 1, url);
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
    try std.testing.expectEqual(2, rig.browser.launches);
    try std.testing.expectEqual(2, rig.browser.reaps);
    try std.testing.expect(rig.send(&.{ .sign_out = .{ .account = account } }).accepted());
    (try rig.state(.idle)).deinit(gpa);
    try expectPrivateRegistration(&rig);
}

test "a canceled, denied, mismatched, replayed or rejected ChatGPT retry saves no registration" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { fields: ?[]const u8, requests: usize }{
        .{ .fields = null, .requests = 1 },
        .{ .fields = "error=access_denied&code=ignored", .requests = 1 },
        .{ .fields = "code=new&client_id=other", .requests = 1 },
        .{ .fields = "code=spent", .requests = 1 },
        .{ .fields = "code=new&client_id=issued", .requests = 2 },
    };
    for (cases) |case| {
        var rig: testing.Rig = undefined;
        try rig.init(&.{ .replies = &.{ invalid_grant, invalid_grant } });
        defer rig.deinit();
        const account = accounts.testing.openai_chatgpt;
        const operation = rig.send(&.{ .select_account = account }).operation.?;
        const url = try reauthorize(&rig, operation);
        defer gpa.free(url);
        if (case.fields) |fields| {
            try submitRegistration(&rig, operation, &.{ .url = url, .fields = fields });
        } else {
            try std.testing.expect(rig.send(&.{ .cancel = operation }).accepted());
        }
        try expectSignInEnd(&rig, operation, false);
        try std.testing.expectEqual(case.requests, rig.transport.requests.items.len);
        try std.testing.expectEqual(2, rig.browser.launches);
        try std.testing.expect(rig.loopback.listening() == null);
        const path = try rig.tree.path(".drinky/auth.json");
        var saved = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
        defer saved.deinit();
        try std.testing.expect(saved.entry("openai-chatgpt") == null);
        const ended = try rig.snapshot();
        defer ended.deinit(gpa);
        for (ended.records) |*record| try std.testing.expect(record.content != .authorization);
    }
}

test "a denied or invalid ChatGPT registration keeps the host and the active account" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = "{\"scope\":\"chatgpt.tokens.use.direct.extra\"}" },
        .{ .body = "{\"scope\":\"chatgpt.tokens.use.direct\",\"access_token\":\"access\"," ++
            "\"refresh_token\":\"refresh\",\"expires_in\":3600,\"id_token\":\"e30.e30.bad\"}" },
        .{ .status = .bad_request, .body = "{\"error\":\"invalid_client\"}" },
    } });
    defer rig.deinit();
    var first: ?[]const u8 = null;
    defer if (first) |held| gpa.free(held);
    for ([_][]const u8{
        "error=access_denied&code=ignored&client_id=issued",
        "code=missing",
        "code=wrong&client_id=dynamic_agent_client",
        "code=scope&client_id=issued&scope=chatgpt.tokens.use.direct",
        "code=invalid&client_id=issued",
        "code=client&client_id=issued",
    }) |fields| {
        const operation = rig.send(&.{ .select_account = account }).operation.?;
        const url = try rig.authorizationUrl();
        defer gpa.free(url);
        if (first) |held| {
            try expectFreshAuthorization(&.{ .first = held, .next = url });
        } else first = try gpa.dupe(u8, url);
        try submitRegistration(&rig, operation, &.{ .url = url, .fields = fields });
        try expectSignInEnd(&rig, operation, false);
        const snapshot = try rig.snapshot();
        defer snapshot.deinit(gpa);
        try std.testing.expectEqual(accounts.testing.openai, snapshot.state.choice.account);
        try std.testing.expect(!rig.controller.listAccounts()[account].authenticated);
    }
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
    try expectRequest(&rig, 0, "&code=scope&");
    try expectRequest(&rig, 1, "&code=invalid&");
}

test "a late ChatGPT registration cannot overwrite a concurrent sign-in" {
    const gpa = std.testing.allocator;
    const account = accounts.testing.openai_chatgpt;
    var rig: testing.Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    const operation = rig.send(&.{ .select_account = account }).operation.?;
    const url = try rig.authorizationUrl();
    defer gpa.free(url);
    const token = try accounts.testing.ChatGpt.issue(gpa, try testing.parameter(url, "nonce"));
    defer gpa.free(token);
    const grant = try gpa.print(chatgpt_grant_format, .{
        .id_token = token,
        .access_token = "late",
        .scope = "chatgpt.tokens.use.direct",
    });
    defer gpa.free(grant);
    rig.transport.replies = &.{ .{ .body = grant }, .{ .body = accounts.testing.ChatGpt.keys } };
    const path = try rig.tree.path(".drinky/auth.json");
    try accounts.json_store.save(gpa, std.testing.io, &.{
        .path = path,
        .key = "openai-chatgpt",
    }, .{
        .client_id = "winner",
        .subject = "subject",
        .access = "current",
        .refresh = "next",
        .scope = "chatgpt.tokens.use.direct",
        .expires_ms = 4102444800000,
    }, .{});
    try submitRegistration(&rig, operation, &.{
        .url = url,
        .fields = "code=valid&client_id=issued",
    });
    try expectSignInEnd(&rig, operation, false);
    var saved = (try accounts.json_store.open(gpa, std.testing.io, path)).?;
    defer saved.deinit();
    const entry = saved.entry("openai-chatgpt").?;
    try std.testing.expectEqualStrings("winner", entry.get("client_id").?.string);
    const snapshot = try rig.snapshot();
    defer snapshot.deinit(gpa);
    try std.testing.expectEqual(accounts.testing.openai, snapshot.state.choice.account);
}
