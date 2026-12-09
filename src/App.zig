const std = @import("std");
const application = @import("application");
const reference = @import("reference.zig");
const terminal = @import("terminal");
const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");
const command = @import("command.zig");
const describe = @import("describe.zig");
const command_line = @import("command_line.zig");
const Flow = @import("Flow.zig");
const format = @import("format.zig");
const Herdr = @import("Herdr.zig");
const mcp = @import("mcp/root.zig");
const program_resume = @import("program_resume.zig");
const Screen = @import("Screen.zig");
const sources = @import("sources.zig");
const testing = @import("testing.zig");
const ui = @import("ui/root.zig");
const wording = @import("wording.zig");
const App = @This();
const turn_cancel_notice = "Press Esc again to cancel the turn. The draft stays.";
const clear_notice = "Press Ctrl+C again to clear the editor.";
const turn_message_notice =
    "Drinky sends no message until the canceled turn ends. The draft stays.";
const fetch_message_notice = "Drinky sends no message while a model fetch runs. The draft stays.";
const fetch_cancel_notice = "You canceled the model fetch.";
const access_failure = "Drinky could not turn on MCP access because of error {s}.";
const login_callback_controls = "Enter: Replay callback URL · Esc: Cancel";
const key_controls = "Enter: Save key · Esc: Cancel";
const cancel_controls = "Esc: Cancel";
const retry_caption: ui.Caption = .{
    .title = "Failed turn",
    .controls = "Ctrl+N: Try again · Esc: Dismiss",
    .rows_max = Screen.editor_caption_rows_max,
};
const removal_caption: ui.Caption = .{
    .title = "Canceled turn",
    .controls = "Ctrl+N: Remove and edit · Esc: Keep turn",
    .rows_max = Screen.editor_caption_rows_max,
};
const gist_removal_caption: ui.Caption = .{
    .title = removal_caption.title,
    .controls = "Ctrl+N: Remove and review · Esc: Keep turn",
    .rows_max = Screen.editor_caption_rows_max,
};
const waiting_controls = "Ctrl+N: Edit · Esc: Cancel turn";
const command_controls = "Ctrl+K: Stop · Esc: Cancel turn";
const command_waiting_controls = "Ctrl+K: Stop · Ctrl+N: Edit · Esc: Cancel turn";
const command_prefix = "Command: ";
const command_fallback = "bash";
const command_name_bytes_max = 128;
const duration_bytes_max = 24;
const command_title_bytes_max = command_prefix.len + command_name_bytes_max +
    3 * ui.paint.separator.len + "Time: ".len + "Timeout: ".len + 2 * duration_bytes_max +
    work_title_bytes_max;
const intro_text = blk: {
    var line: []const u8 = "";
    for (reference.key_hints) |hint| line = line ++ hint ++ ui.paint.separator;
    break :blk line ++ reference.line(.help) ++ ": Commands";
};
const escape_wait_ms = 50;
const sign_in_prefix = "Sign in: ";
const fetch_prefix = "Model fetch: ";
const waiting_prefix = "Waiting messages: ";
const work_title_bytes_max = @max(
    sign_in_prefix.len + target_bytes_max,
    fetch_prefix.len + target_bytes_max,
    waiting_prefix.len + std.fmt.count("{d}", .{std.math.maxInt(usize)}),
);
const target_bytes_max = bytes: {
    var longest: usize = 0;
    for (0..application.query.account_count) |account| {
        longest = @max(longest, application.query.accountId(account).len);
    }
    break :bytes longest + "/".len + application.support.config.server_name_bytes_max;
};
const queue_capacity = 256;
const pending_max = 4;
const draft_delay_ms = 1000;
const executable_failure = "Drinky could not find the path of its executable because of error " ++
    "{s}. The model cannot start a subagent.";
const executable_resume_failure = " A restart of the terminal cannot resume this session.";

gpa: std.mem.Allocator,
io: std.Io,
device: terminal.Device,
controller: *application.Controller,
screen: Screen,
input: terminal.Input,
work: application.State.Work = .idle,
offer: application.State.Offer = .none,
running: bool = false,
dirty: bool = false,
ctrl_c_ms_last: i64 = -reference.repeat_window_ms,
ctrl_d_ms_last: i64 = -reference.repeat_window_ms,
waiting_end_ms: i64 = -reference.repeat_window_ms,
escape: ?PendingEscape = null,
queue: std.Io.Queue(UiEvent),
queue_buffer: [queue_capacity]UiEvent = undefined,
queue_closing: std.atomic.Value(bool) = .init(false),
input_future: ?std.Io.Future(void) = null,
resize_future: ?std.Io.Future(void) = null,
tick: ?Tick = null,
ticks_started: u64 = 0,
painted_boot_ms: i64 = 0,
frame_grid: FrameGrid = .reset(0),
herdr: Herdr,
program_status: ?ProgramStatus = null,
unseen: ?Unseen = null,
confirmation: ?Confirmation = null,
flow: ?Flow = null,
key_step: ?KeyStep = null,
preview: ?Preview = null,
command_result: ?u64 = null,
pending: [pending_max]Transition = undefined,
pending_count: usize = 0,
edits: u64 = 0,
paste_edits: ?u64 = null,
working_directory: []const u8,
home_directory: []const u8 = "",
directory_label: []const u8 = "",
project_row: bool,
work_title: [work_title_bytes_max]u8 = undefined,
work_title_length: usize = 0,
command_title: [command_title_bytes_max]u8 = undefined,
endpoint: mcp.Endpoint,
serving_remote: bool = false,
resume_owner: ?ResumeOwner = null,
quitting: bool = false,
kept: ?Kept = null,
draft_due: ?DraftDue = null,

const Options = struct {
    working_directory: []const u8,
    home: []const u8,
    mcp_directory: []const u8,
    device: terminal.Device,
    environment: *const std.process.Environ.Map,
    environ: std.process.Environ = .empty,
    herdr: ?Herdr.Endpoint = null,
    transport: ?application.Transport = null,
    browser: ?application.Browser = null,
    loopback: ?application.Loopback = null,
    saving: application.Saving = .off,
    resume_owner: ?ResumeOwner = null,
    executable: ?[]const u8 = null,
    executable_error: ?ExecutableError = null,
};
pub const ExecutableError = struct {
    cause: []const u8,
    resume_lost: bool,
};
pub const ResumeOwner = struct {
    token: []const u8,
    executable: [:0]const u8,
};
const UiEvent = union(enum) {
    keys: []u8,
    mail: application.Mail,
    remote: *mcp.Endpoint.Request,
    tick: u64,
    resize,
    fn deinit(self: *const UiEvent, gpa: std.mem.Allocator, io: std.Io) void {
        switch (self.*) {
            .keys => |bytes| gpa.free(bytes),
            .mail => |*mail| mail.deinit(gpa),
            .remote => |request| request.release(gpa, io),
            .tick, .resize => {},
        }
    }
};
const Tick = struct {
    id: u64,
    future: std.Io.Future(void),
    purpose: Purpose,

    const Purpose = enum { frame, wake };
};

const idle_wake_ms_max = std.time.ms_per_min;

const FrameGrid = struct {
    deadline_ns: i96,

    const interval_ns = ui.paint.frame_ms * std.time.ns_per_ms;

    fn reset(now_ns: i96) FrameGrid {
        return .{ .deadline_ns = now_ns };
    }

    fn advance(self: *FrameGrid, now_ns: i96) void {
        const next_ns = self.deadline_ns + interval_ns;
        self.deadline_ns = if (next_ns <= now_ns) now_ns else next_ns;
    }
};

const Mode = union(enum) {
    prompt,
    turn: u64,
    fetch: application.State.Fetch,
    picker,
    picker_fetch,
    page,
    sign_in: application.State.SignIn,
    key: usize,
};

const KeyStep = struct { account: usize, server: ?application.ServerName, draft: ui.Editor };

const ShownCommand = struct {
    text: []const u8,
    timing: application.ToolProgress.Timing,
};

const Origin = enum { line, help };

const PendingEscape = struct { deadline_ms: i64, mode: Mode };

const Exit = enum { escape, ctrl_c, ctrl_d };

const Preview = struct { id: application.GistId, row: usize };

const GistsView = union(enum) { open: Origin, reopen: usize };

const ProgramStatus = enum {
    idle,
    working,
    done,
    sign_in,
    failed,

    fn sequence(self: ProgramStatus) []const u8 {
        return switch (self) {
            .idle => report("idle"),
            .working => report("working"),
            .done => report("done"),
            .sign_in => report("blocked:kind=auth"),
            .failed => report("error"),
        };
    }

    fn report(comptime state: []const u8) []const u8 {
        return terminal.escape.program_status_set ++ "state=" ++ state ++ ":app=drinky" ++
            terminal.escape.string_end;
    }
};

const Unseen = enum { done, failed };

const KeepTiming = union(enum) { at_once, after_typing: i64 };

const Kept = struct { hash: u64, edits: u64 };

const DraftDue = struct { edits: u64, deadline_ms: i64 };

fn nextDraftDue(maybe_due: ?DraftDue, edits: u64, now_ms: i64) DraftDue {
    if (maybe_due) |due| if (due.edits == edits) return due;
    return .{ .edits = edits, .deadline_ms = now_ms + draft_delay_ms };
}

const CheckedStep = enum { model, logout, rewind };

const Transition = union(enum) {
    sign_in: application.Event.SignInEnd,
    fetch: application.Event.FetchEnd,
    no_account,
    remote_clear,
};

const Confirmation = union(enum) {
    message,
    quit,
    clear,
    retry,
    removal: u64,
    rewind: u64,
    delete_gist: application.GistId,
    remove_key: usize,
    cancel,

    fn confirms(self: Confirmation, event: *const terminal.Input.Key) bool {
        return switch (self) {
            .message, .rewind, .remove_key => event.* == .enter,
            .delete_gist => event.* == .backspace,
            .quit => event.* == .ctrl and event.ctrl == 'd',
            .clear => event.* == .ctrl and event.ctrl == 'c',
            .retry, .removal => event.* == .ctrl and event.ctrl == 'n',
            .cancel => event.* == .escape,
        };
    }
};

const sink_vtable: application.Sink.VTable = .{ .emit = emitApplicationEvent };
const mailbox_vtable: application.Mailbox.VTable = .{ .post = postMail };
const host_vtable: mcp.Endpoint.Host.VTable = .{ .post = postRemote };

fn emitApplicationEvent(ptr: *anyopaque, event: *const application.Event) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.dirty = true;
    self.applyEvent(event) catch |err| switch (err) {
        error.OutOfMemory => application.support.outOfMemory(),
    };
}
fn postMail(ptr: *anyopaque, mail: application.Mail) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.keep(.{ .mail = mail });
}
fn postRemote(ptr: *anyopaque, request: *mcp.Endpoint.Request) mcp.Endpoint.Host.PostError!void {
    const self: *App = @ptrCast(@alignCast(ptr));
    if (self.queue_closing.load(.acquire)) return error.Closed;
    const count = self.queue.putUncancelable(self.io, &.{.{ .remote = request }}, 0) catch
        return error.Closed;
    if (count == 0) return error.Full;
}
fn keep(self: *App, event: UiEvent) void {
    if (self.queue_closing.load(.acquire)) return event.deinit(self.gpa, self.io);
    self.queue.putOneUncancelable(self.io, event) catch {
        event.deinit(self.gpa, self.io);
        std.debug.assert(self.queue_closing.load(.acquire));
    };
}

fn randomSeed(io: std.Io) u64 {
    var bytes: [@sizeOf(u64)]u8 = undefined;
    io.random(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

pub fn init(self: *App, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
    self.* = .{
        .gpa = gpa,
        .io = io,
        .device = options.device,
        .controller = undefined,
        .screen = .init(
            gpa,
            options.device.writer(),
            application.reference.effort_default,
            randomSeed(io),
        ),
        .input = .init(gpa),
        .queue = undefined,
        .herdr = .init(io),
        .working_directory = options.working_directory,
        .project_row = !paneShowsProject(options),
        .resume_owner = options.resume_owner,
        .endpoint = .init(gpa, io, options.mcp_directory, .{ .ptr = self, .vtable = &host_vtable }),
    };
    self.screen.verbose = (application.Settings{}).verbose;
    self.screen.intro = intro_text;
    self.queue = .init(&self.queue_buffer);
    errdefer self.screen.deinit();
    errdefer self.input.deinit();
    const document = try describe.compose(gpa);
    defer gpa.free(document);
    const frontend: application.Frontend = .{
        .instructions = describe.terminal_instructions,
        .reference = document,
    };
    self.controller = try application.Controller.create(gpa, io, &.{
        .directories = .{ .working_directory = options.working_directory, .home = options.home },
        .environment = options.environment,
        .environ = options.environ,
        .startup = .session,
        .frontend = frontend,
        .transport = options.transport,
        .browser = options.browser,
        .loopback = options.loopback,
        .sink = .{ .ptr = self, .vtable = &sink_vtable },
        .mailbox = .{ .ptr = self, .vtable = &mailbox_vtable },
        .saving = options.saving,
        .executable = options.executable,
    });
    errdefer {
        self.stopQueue();
        self.endpoint.deinit();
        self.closeFlow();
        self.controller.destroy();
        self.drainQueue();
        self.gpa.free(self.home_directory);
        self.gpa.free(self.directory_label);
    }
    errdefer self.herdr.deinit();
    if (options.executable_error) |failure| {
        const text = if (failure.resume_lost)
            try gpa.print(executable_failure ++ executable_resume_failure, .{failure.cause})
        else
            try gpa.print(executable_failure, .{failure.cause});
        defer gpa.free(text);
        try self.screen.addStartupFailure(text);
    }
    self.herdr.start(options.herdr) catch |err| {
        const text = try gpa.print(
            "Drinky could not start the state reports to Herdr because of error {s}.",
            .{@errorName(err)},
        );
        defer gpa.free(text);
        try self.screen.addStartupFailure(text);
    };
    _ = self.controller.submit(&.snapshot);
    try self.settle();
}
fn paneShowsProject(options: *const Options) bool {
    if (options.herdr != null) return true;
    const program = options.environment.get("TERM_PROGRAM") orelse return false;
    return std.mem.eql(u8, program, "rex");
}
pub fn deinit(self: *App) void {
    self.stopQueue();
    self.endpoint.deinit();
    self.closeFlow();
    self.closeKeyStep();
    self.controller.destroy();
    self.closeQueue();
    self.herdr.deinit();
    self.gpa.free(self.home_directory);
    self.gpa.free(self.directory_label);
    self.screen.deinit();
    self.input.deinit();
}
pub fn run(self: *App) !void {
    defer self.prepareTerminalExit();
    try self.refresh();
    try self.reportProgramStatus();
    try self.reportResume();
    try self.keepInterface(.at_once);
    self.frame_grid = .reset(self.nowNs());

    self.running = true;
    defer self.stopTasks();
    self.input_future = try self.io.concurrent(readInput, .{self});
    self.resize_future = try self.io.concurrent(readResize, .{self});

    try self.runLoop();
}

fn prepareTerminalExit(self: *App) void {
    self.endSession();
    self.device.setAlternateScreen(false) catch return;
    self.screen.parkCursor() catch {};
    if (self.program_status == null) return;
    const writer = self.device.writer();
    writer.writeAll(terminal.escape.program_status_reset) catch return;
    writer.flush() catch {};
}

fn reportResume(self: *App) !void {
    const owner = self.resume_owner orelse return;
    const path = self.controller.sessionFile() orelse return self.clearResume();
    const writer = self.device.writer();
    try program_resume.writeReport(writer, &self.resumeOwner(&owner), &.{
        .argv = &.{ owner.executable, command_line.resume_flag, path },
        .cwd = self.working_directory,
    });
    try writer.flush();
}

fn resumeOwner(self: *App, owner: *const ResumeOwner) program_resume.Owner {
    return .{
        .token = owner.token,
        .pid = std.posix.system.getpid(),
        .time_s = std.Io.Timestamp.now(self.io, .real).toSeconds(),
    };
}

fn endSession(self: *App) void {
    if (!self.quitting) {
        self.keepInterface(.at_once) catch application.support.outOfMemory();
        return;
    }
    _ = self.controller.submit(&.end_session);
    self.clearResume() catch {};
}

fn clearResume(self: *App) std.Io.Writer.Error!void {
    const owner = self.resume_owner orelse return;
    const writer = self.device.writer();
    try program_resume.writeClear(writer, &self.resumeOwner(&owner));
    try writer.flush();
}

fn keepInterface(self: *App, timing: KeepTiming) !void {
    if (self.controller.sessionFile() == null) return;
    if (self.work == .sign_in) {
        self.draft_due = null;
        return;
    }
    const editor = if (self.key_step) |*step| &step.draft else &self.screen.editor;
    var hasher: std.hash.Wyhash = .init(0);
    hasher.update(editor.visible());
    std.hash.autoHash(&hasher, .{ self.screen.verbose, self.endpoint.published() != null });
    const hash = hasher.final();
    const typed = if (self.kept) |kept| typed: {
        if (kept.hash == hash) {
            self.draft_due = null;
            return;
        }
        break :typed kept.edits != self.edits;
    } else false;
    switch (timing) {
        .at_once => {},
        .after_typing => |now_ms| if (typed) {
            const due = nextDraftDue(self.draft_due, self.edits, now_ms);
            self.draft_due = due;
            if (now_ms < due.deadline_ms) return;
        },
    }
    const draft = try editor.expanded();
    defer self.gpa.free(draft);
    _ = self.controller.submit(&.{ .keep_interface = .{
        .draft = draft,
        .verbose = self.screen.verbose,
        .mcp_access = self.endpoint.published() != null,
    } });
    self.kept = .{ .hash = hash, .edits = self.edits };
    self.draft_due = null;
}

fn reportProgramStatus(self: *App) !void {
    const status = self.programStatus();
    if (self.program_status == status) return;
    const writer = self.device.writer();
    try writer.writeAll(status.sequence());
    try writer.flush();
    self.program_status = status;
}

fn programStatus(self: *const App) ProgramStatus {
    return switch (self.work) {
        .turn, .aside, .fetch => .working,
        .sign_in => .sign_in,
        .idle => if (self.unseen) |unseen| switch (unseen) {
            .done => .done,
            .failed => .failed,
        } else .idle,
    };
}

fn unseenOfTurn(ended: *const application.Event.TurnEnd) ?Unseen {
    return switch (ended.outcome) {
        .stopped => |reason| switch (reason) {
            .complete => .done,
            .truncated => .failed,
        },
        .exhausted, .failed => .failed,
        .canceled => null,
    };
}

fn unseenOfAside(phase: *const application.State.Result.Phase) Unseen {
    return switch (phase.*) {
        .generating => unreachable,
        .complete => .done,
        .incomplete => .failed,
    };
}

fn stopTasks(self: *App) void {
    self.stopQueue();
    self.cancelFuture(&self.input_future);
    self.cancelFuture(&self.resize_future);
    self.cancelTick();
}

fn stopQueue(self: *App) void {
    self.queue_closing.store(true, .release);
    self.queue.close(self.io);
}

fn closeQueue(self: *App) void {
    self.stopQueue();
    self.drainQueue();
}

fn cancelFuture(self: *App, maybe_future: *?std.Io.Future(void)) void {
    if (maybe_future.*) |*future| {
        future.cancel(self.io);
        maybe_future.* = null;
    }
}

fn drainQueue(self: *App) void {
    var batch: [queue_capacity]UiEvent = undefined;
    while (true) {
        const count = self.queue.get(self.io, &batch, 0) catch break;
        if (count == 0) break;
        for (batch[0..count]) |event| event.deinit(self.gpa, self.io);
    }
}

fn runLoop(self: *App) !void {
    var batch: [queue_capacity]UiEvent = undefined;
    while (self.running) {
        const count = self.queue.get(self.io, &batch, 1) catch |err| switch (err) {
            error.Closed, error.Canceled => break,
        };
        const ticked = try self.applyBatch(batch[0..count]);
        try self.flushEscape();
        self.herdr.sync(if (self.working())
            .working
        else if (self.offer == .retry) .blocked else .idle);
        try self.reportProgramStatus();
        try self.keepInterface(.{ .after_typing = self.nowMs() });
        if (ticked) {
            const woke = self.awaitTick() == .wake;
            self.expireNotice();
            const activity_changed = self.screen.advanceFrame(self.nowMs());
            if (self.dirty or woke or activity_changed) {
                try self.refresh();
                self.dirty = false;
            }
        }
        const waiting = self.dirty or
            self.screen.animating() or
            self.escape != null or
            self.draft_due != null;
        if (waiting) {
            if (self.tick) |*tick| if (tick.purpose == .wake) self.cancelTick();
            if (self.tick == null) try self.armTick();
        } else if (self.tick == null) try self.armWake();
    }
}

fn expireNotice(self: *App) void {
    const expiry_ms = self.screen.noticeExpiryMs() orelse return;
    if (self.nowBootMs() < expiry_ms) return;
    self.screen.clearNotice();
    if (self.confirmation == null)
        _ = self.controller.submit(&.{ .dismiss_notice = self.screen.notice_id });
    self.dirty = true;
}

fn working(self: *const App) bool {
    return self.work == .turn or self.work == .aside;
}

fn armTick(self: *App) !void {
    self.frame_grid.advance(self.nowNs());
    const deadline = std.Io.Timestamp.fromNanoseconds(self.frame_grid.deadline_ns);
    try self.startTick(deadline.withClock(.awake), .frame);
}

fn armWake(self: *App) !void {
    var maybe_expiry_ms = self.screen.readingExpiryMs(self.painted_boot_ms);
    if (self.screen.noticeExpiryMs()) |notice_ms|
        maybe_expiry_ms = @min(maybe_expiry_ms orelse notice_ms, notice_ms);
    const expiry_ms = maybe_expiry_ms orelse return;
    const now = std.Io.Timestamp.now(self.io, .boot);
    const wait_ms = std.math.clamp(expiry_ms - now.toMilliseconds(), 0, idle_wake_ms_max);
    const deadline = now.addDuration(.fromMilliseconds(wait_ms));
    try self.startTick(deadline.withClock(.boot), .wake);
}

fn startTick(self: *App, deadline: std.Io.Clock.Timestamp, purpose: Tick.Purpose) !void {
    const id = self.ticks_started;
    self.ticks_started += 1;
    const future = self.io.concurrent(frameTimer, .{ self, deadline, id }) catch |err| {
        _ = self.controller.submit(&.{ .dismiss_notice = self.screen.notice_id });
        try self.reportNotice(
            .failure,
            "Drinky could not start the frame timer because of error {s}.",
            .{@errorName(err)},
        );
        try self.refresh();
        self.dirty = false;
        self.frame_grid = .reset(self.nowNs());
        return;
    };
    self.tick = .{ .id = id, .future = future, .purpose = purpose };
}

fn awaitTick(self: *App) Tick.Purpose {
    const tick = &self.tick.?;
    tick.future.await(self.io);
    const purpose = tick.purpose;
    self.tick = null;
    return purpose;
}

fn cancelTick(self: *App) void {
    if (self.tick) |*tick| tick.future.cancel(self.io);
    self.tick = null;
}

fn frameTimer(self: *App, deadline: std.Io.Clock.Timestamp, id: u64) void {
    deadline.wait(self.io) catch return;
    self.queue.putOne(self.io, .{ .tick = id }) catch {};
}

fn readResize(self: *App) void {
    while (true) {
        self.device.waitResize() catch return;
        self.queue.putOne(self.io, .resize) catch return;
    }
}

fn readInput(self: *App) void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const count = self.device.read(&buffer) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                self.stopQueue();
                return;
            },
        };
        const copy = self.gpa.dupe(u8, buffer[0..count]) catch application.support.outOfMemory();
        self.queue.putOne(self.io, .{ .keys = copy }) catch {
            self.gpa.free(copy);
            return;
        };
    }
}

fn handleKeys(self: *App, bytes: []const u8) !void {
    try self.input.feed(bytes);
    while (self.input.next()) |event| {
        const before = std.meta.activeTag(self.mode());
        try self.handleKey(&event);
        try self.settle();
        if (before != std.meta.activeTag(self.mode()) and exitOf(&event) != null) {
            while (self.input.next()) |_| {}
            break;
        }
    }
    self.escape = if (self.input.pendingEscape())
        .{ .deadline_ms = self.nowMs() + escape_wait_ms, .mode = self.mode() }
    else
        null;
}

fn exitOf(event: *const terminal.Input.Key) ?Exit {
    return switch (event.*) {
        .escape => .escape,
        .ctrl => |letter| switch (letter) {
            'c' => .ctrl_c,
            'd' => .ctrl_d,
            else => null,
        },
        .char,
        .paste,
        .enter,
        .shift_enter,
        .tab,
        .backspace,
        .left,
        .right,
        .up,
        .down,
        .page_up,
        .page_down,
        .home,
        .end,
        .wheel_up,
        .wheel_down,
        .unknown,
        => null,
    };
}

fn flushEscape(self: *App) !void {
    const pending = self.escape orelse return;
    if (self.nowMs() < pending.deadline_ms) return;
    self.escape = null;
    if (!self.input.takeEscape()) return;
    if (!std.meta.eql(pending.mode, self.mode())) return;
    self.dirty = true;
    try self.handleKey(&.escape);
    try self.settle();
}

fn mode(self: *const App) Mode {
    if (self.screen.widget == .page) return .page;
    if (self.flow) |*flow| return if (flow.fetch == null) .picker else .picker_fetch;
    return switch (self.work) {
        .idle => if (self.key_step) |*step| .{ .key = step.account } else .prompt,
        .turn => |turn| .{ .turn = turn.operation },
        .fetch => |fetch| .{ .fetch = fetch },
        .sign_in => |sign_in| .{ .sign_in = sign_in },
        .aside => .page,
    };
}

fn armed(self: *const App, expected: Confirmation) bool {
    const current = self.confirmation orelse return false;
    return std.meta.eql(current, expected);
}

fn disarm(self: *App, event: *const terminal.Input.Key) void {
    const confirmation = self.confirmation orelse return;
    if (!confirmation.confirms(event)) self.confirmation = null;
}

fn confirm(self: *App, confirmation: Confirmation, notice: ui.Message) void {
    self.screen.confirm(switch (confirmation) {
        .message => .message,
        .retry => .retry,
        .removal => .removal,
        .rewind => .rewind,
        .delete_gist => .delete_gist,
        .remove_key => .remove_key,
        .quit, .clear, .cancel => unreachable,
    }, notice);
    self.confirmation = confirmation;
}

fn confirmTurn(self: *App, confirmation: Confirmation) !void {
    self.confirm(confirmation, try ui.Message.print(self.gpa, .warning, "", .{}));
}

fn draftEmpty(self: *const App) bool {
    return self.screen.editor.visible().len == 0;
}

fn clearDraft(self: *App) void {
    self.screen.editor.clear();
}

fn prependDraft(self: *App, text: []const u8) !void {
    try self.screen.editor.prependText(text);
}

fn returnDraft(self: *App, texts: []const []const u8) error{OutOfMemory}!void {
    for (0..texts.len) |offset| {
        self.prependDraft(texts[texts.len - 1 - offset]) catch |err| switch (err) {
            error.OutOfMemory, error.Overflow => return error.OutOfMemory,
            error.PasteAtomSplit => unreachable,
        };
    }
}

fn editKey(self: *App, event: *const terminal.Input.Key) !bool {
    const editor = &self.screen.editor;
    switch (event.*) {
        .char => |codepoint| try editor.insertCodepoint(codepoint),
        .paste => |paste| try editor.paste(paste.bytes, paste.final),
        .backspace => editor.backspace(),
        .left => editor.moveLeft(),
        .right => editor.moveRight(),
        .up => editor.moveUp(self.screen.columns),
        .down => editor.moveDown(self.screen.columns),
        .home => editor.moveHome(),
        .end => editor.moveEnd(),
        .shift_enter => try editor.insert("\n"),
        .ctrl => |letter| switch (letter) {
            'j' => try editor.insert("\n"),
            else => return false,
        },
        .enter,
        .tab,
        .escape,
        .page_up,
        .page_down,
        .wheel_up,
        .wheel_down,
        .unknown,
        => return false,
    }
    self.edits +%= 1;
    return true;
}

fn clearOrQuit(self: *App) void {
    const now = self.nowMs();
    if (now - self.ctrl_c_ms_last < reference.repeat_window_ms) {
        self.quit();
    } else {
        self.clearDraft();
        self.ctrl_c_ms_last = now;
    }
}

fn quit(self: *App) void {
    self.running = false;
    self.quitting = true;
}

fn quitOrWarn(self: *App) !void {
    const draft = !self.draftEmpty();
    const recent_exit = self.nowMs() - self.ctrl_d_ms_last < reference.repeat_window_ms;
    if (self.armed(.quit) or (!draft and !recent_exit)) {
        self.quit();
        return;
    }
    if (draft) {
        try self.reportNotice(
            .warning,
            "Press Ctrl+D again to quit. The quit discards the draft.",
            .{},
        );
    } else {
        try self.reportNotice(.warning, "Press Ctrl+D again to quit.", .{});
    }
    self.confirmation = .quit;
}

fn refresh(self: *App) !void {
    const size: terminal.View.Size = self.device.size() orelse
        .{ .columns = self.screen.columns, .rows = self.screen.rows };
    try self.device.setAlternateScreen(self.mode() == .page);
    try self.device.setMouseReport(self.mode() == .picker);
    const time = self.screenTime();
    try self.screen.paint(size, time, &self.caption(time.awake_ms));
    self.painted_boot_ms = time.boot_ms;
}

fn screenTime(self: *App) Screen.Time {
    return .{ .awake_ms = self.nowMs(), .boot_ms = self.nowBootMs() };
}

fn nowMs(self: *App) i64 {
    return std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
}

fn nowBootMs(self: *App) i64 {
    return std.Io.Timestamp.now(self.io, .boot).toMilliseconds();
}

fn nowNs(self: *App) i96 {
    return std.Io.Timestamp.now(self.io, .awake).toNanoseconds();
}

fn caption(self: *App, now_ms: i64) ?ui.Caption {
    return switch (self.mode()) {
        .sign_in => |sign_in| .{
            .title = self.work_title[0..self.work_title_length],
            .controls = if (sign_in.callback) login_callback_controls else cancel_controls,
            .rows_max = Screen.editor_caption_rows_max,
        },
        .fetch => .{
            .title = self.work_title[0..self.work_title_length],
            .controls = cancel_controls,
            .rows_max = Screen.editor_caption_rows_max,
        },
        .key => .{
            .title = self.work_title[0..self.work_title_length],
            .controls = key_controls,
            .rows_max = Screen.editor_caption_rows_max,
        },
        .prompt => switch (self.offer) {
            .none => null,
            .retry => retry_caption,
            .removal => |removal| switch (removal.prompt) {
                .line => removal_caption,
                .gist => gist_removal_caption,
            },
        },
        .turn => self.turnCaption(now_ms),
        .picker, .picker_fetch, .page => null,
    };
}
fn turnCaption(self: *App, now_ms: i64) ?ui.Caption {
    const waiting = waitingOf(&self.work) > 0;
    const waiting_title = self.work_title[0..self.work_title_length];
    const shown = self.shownCommand(now_ms) orelse return if (waiting) .{
        .title = waiting_title,
        .controls = waiting_controls,
        .rows_max = Screen.editor_caption_rows_max,
    } else null;
    var writer: std.Io.Writer = .fixed(&self.command_title);
    if (waiting) writer.print("{s}{s}", .{ waiting_title, ui.paint.separator }) catch unreachable;
    writeCommandTitle(&writer, &shown, now_ms) catch unreachable;
    return .{
        .title = writer.buffered(),
        .controls = if (waiting) command_waiting_controls else command_controls,
        .rows_max = Screen.editor_caption_rows_max,
    };
}
fn shownCommand(self: *const App, now_ms: i64) ?ShownCommand {
    switch (self.mode()) {
        .turn => {},
        .prompt, .fetch, .picker, .picker_fetch, .page, .sign_in, .key => return null,
    }
    const running = self.screen.runningCommand() orelse return null;
    const timing = running.timing orelse return null;
    if (now_ms - timing.started_ms < reference.command_caption_delay_ms) return null;
    return .{ .text = running.text, .timing = timing };
}
fn writeCommandTitle(
    writer: *std.Io.Writer,
    shown: *const ShownCommand,
    now_ms: i64,
) std.Io.Writer.Error!void {
    var name_buffer: [command_name_bytes_max]u8 = undefined;
    const name = format.mainCommand(&name_buffer, shown.text) orelse command_fallback;
    var time_buffer: [duration_bytes_max]u8 = undefined;
    const time = format.durationSeconds(&time_buffer, now_ms - shown.timing.started_ms);
    const left_ms = @max(shown.timing.deadline_ms - now_ms, 0);
    const left_seconds = @divCeil(left_ms, std.time.ms_per_s);
    var timeout_buffer: [duration_bytes_max]u8 = undefined;
    const timeout = format.durationSeconds(&timeout_buffer, left_seconds * std.time.ms_per_s);
    try writer.print("{s}{s}{s}Time: {s}{s}Timeout: {s}", .{
        command_prefix,
        name,
        ui.paint.separator,
        time,
        ui.paint.separator,
        timeout,
    });
}
fn waitingOf(work: *const application.State.Work) usize {
    return switch (work.*) {
        .turn => |turn| turn.waiting,
        .idle, .aside, .sign_in, .fetch => 0,
    };
}
fn applyBatch(self: *App, events: []const UiEvent) !bool {
    var applied_count: usize = 0;
    errdefer for (events[applied_count..]) |*event| event.deinit(self.gpa, self.io);
    var ticked = false;
    for (events) |event| {
        applied_count += 1;
        switch (event) {
            .tick => |id| if (self.tick) |*tick| {
                ticked = ticked or tick.id == id;
            },
            .resize => self.dirty = true,
            .keys => |bytes| {
                defer self.gpa.free(bytes);
                self.dirty = true;
                self.unseen = null;
                _ = self.controller.submit(&.refresh_project);
                try self.handleKeys(bytes);
            },
            .mail => |mail| {
                self.controller.receive(mail);
                try self.settle();
            },
            .remote => |request| {
                defer request.release(self.gpa, self.io);
                self.dirty = true;
                try self.serveRemote(request);
            },
        }
    }
    return ticked;
}
fn serveRemote(self: *App, request: *mcp.Endpoint.Request) !void {
    const instance = self.endpoint.published() orelse return;
    if (!self.endpoint.admit(request)) return;
    self.serving_remote = true;
    defer self.serving_remote = false;
    const reply = try mcp.catalog.answer(self.gpa, &.{
        .controller = self.controller,
        .instance = instance,
        .working_directory = self.working_directory,
        .interaction = switch (self.mode()) {
            .picker, .picker_fetch, .page, .sign_in, .key => true,
            .prompt, .turn, .fetch => false,
        },
    }, request.line);
    request.deliver(self.gpa, self.io, reply);
    try self.settle();
}
fn applyEvent(self: *App, event: *const application.Event) !void {
    if (Screen.changeOf(event)) |*change| try self.screen.applyChange(change);
    switch (event.*) {
        .snapshot => |*snapshot| try self.applySnapshot(snapshot),
        .state => |*value| {
            self.adopt(value);
            try self.screen.applyState(value);
        },
        .paste_replayed => if (self.paste_edits == self.edits) self.clearDraft(),
        .sign_in_ended => |ended| self.postpone(.{ .sign_in = ended }),
        .fetch_ended => |ended| self.postpone(.{ .fetch = ended }),
        .no_account => self.postpone(.no_account),
        .clear_conversation => if (self.serving_remote) self.postpone(.remote_clear),
        .turn_ended => |*ended| self.unseen = unseenOfTurn(ended),
        .messages_returned => |texts| try self.returnDraft(texts),
        .append_record,
        .record_text,
        .replace_record,
        .remove_records,
        .live,
        .statistics,
        .display,
        .charge,
        .startup_refused,
        => {},
    }
}
fn postpone(self: *App, transition: Transition) void {
    for (self.pending[0..self.pending_count]) |held| {
        if (std.meta.eql(held, transition)) return;
    }
    std.debug.assert(self.pending_count < pending_max);
    self.pending[self.pending_count] = transition;
    self.pending_count += 1;
}
fn settle(self: *App) !void {
    var index: usize = 0;
    while (index < self.pending_count) : (index += 1) {
        switch (self.pending[index]) {
            .sign_in => |*ended| if (ended.signed_in) {
                self.closeKeyStep();
                try self.startFlow(Flow.forAccount(&self.controller.listAccounts(), ended.account));
                const server = serverText(&ended.server) orelse continue;
                const flow = if (self.flow) |*flow| flow else continue;
                try flow.setServer(server);
                try self.openStep(.{ .server_models = ended.account });
            },
            .fetch => |ended| try self.finishFetch(&ended),
            .no_account => {
                self.closeKeyStep();
                self.closeFlow();
                try self.startFlow(.login);
            },
            .remote_clear => try self.reportNotice(
                .information,
                "An MCP client cleared the conversation.",
                .{},
            ),
        }
    }
    self.pending_count = 0;
}
fn finishFetch(self: *App, ended: *const application.Event.FetchEnd) !void {
    const flow = if (self.flow) |*flow| flow else return self.reportFetch(ended);
    const fetch = flow.fetch orelse return self.reportFetch(ended);
    if (fetch.operation != ended.operation) return;
    flow.fetch = null;
    if (!fetch.canceled) {
        if (ended.outcome == .listed) return self.showStep(flow.step, .{});
        return self.closeFlow();
    }
    try self.showStep(flow.step, .{});
    try self.reportNotice(.information, fetch_cancel_notice, .{});
}
fn reportFetch(self: *App, ended: *const application.Event.FetchEnd) !void {
    switch (ended.outcome) {
        .listed => try self.reportNotice(
            .information,
            "Drinky fetched the model list of {f}.",
            .{format.Target{ .account = ended.account, .server = serverText(&ended.server) }},
        ),
        .canceled, .failed => {},
    }
}
fn applySnapshot(self: *App, snapshot: *const application.Snapshot) !void {
    const initialize_roots = self.home_directory.len == 0;
    const home = if (initialize_roots)
        try self.gpa.dupe(u8, snapshot.home_directory)
    else
        self.home_directory;
    errdefer if (initialize_roots) self.gpa.free(home);
    const label = if (initialize_roots)
        try ui.status.directoryLabel(
            self.gpa,
            &.{ .path = self.working_directory, .home = home },
        )
    else
        self.directory_label;
    errdefer if (initialize_roots) self.gpa.free(label);
    if (initialize_roots) {
        self.screen.verbose = snapshot.settings.verbose;
        if (snapshot.settings.mcp_access) try self.startAccess();
    }
    try self.screen.restore(snapshot);
    if (initialize_roots) try self.restoreDraft(snapshot);
    self.home_directory = home;
    self.directory_label = label;
    self.screen.display_roots = .{
        .working_directory = self.working_directory,
        .home_directory = home,
    };
    self.screen.directory_shown = if (self.project_row) self.directory_label else "";
    self.adopt(&snapshot.state);
}
fn restoreDraft(self: *App, snapshot: *const application.Snapshot) error{OutOfMemory}!void {
    if (snapshot.resumed) self.screen.repaint_transcript = true;
    if (snapshot.draft.len > 0) self.screen.setDraft(snapshot.draft) catch |err| switch (err) {
        error.OutOfMemory, error.Overflow => return error.OutOfMemory,
        error.PasteAtomSplit => unreachable,
    };
    try self.returnDraft(snapshot.returned);
}

fn adopt(self: *App, value: *const application.State) void {
    if (value.notice_id != self.screen.notice_id) self.confirmation = null;
    if (value.work.operation() != self.work.operation() and self.confirmation != null) {
        self.confirmation = null;
        self.screen.clearNotice();
    }
    if (self.work == .aside and value.work != .aside) {
        self.unseen = if (value.result) |*result| unseenOfAside(&result.phase) else null;
    }
    if (waitingOf(&self.work) > 0 and waitingOf(&value.work) == 0)
        self.waiting_end_ms = self.nowMs();
    self.work = value.work;
    self.offer = value.offer;
    switch (value.work) {
        .sign_in => |*sign_in| self.setSignInTitle(sign_in.account, serverText(&sign_in.server)),
        .fetch => |*fetch| {
            const title = std.fmt.bufPrint(
                &self.work_title,
                fetch_prefix ++ "{f}",
                .{format.Target{ .account = fetch.account, .server = serverText(&fetch.server) }},
            ) catch unreachable;
            self.work_title_length = title.len;
        },
        .turn => |turn| {
            const title = if (turn.waiting == 1)
                std.fmt.bufPrint(&self.work_title, "Waiting message", .{})
            else
                std.fmt.bufPrint(&self.work_title, waiting_prefix ++ "{d}", .{turn.waiting});
            self.work_title_length = (title catch unreachable).len;
        },
        .idle, .aside => {},
    }
}
fn setSignInTitle(self: *App, account: usize, server: ?[]const u8) void {
    const title = std.fmt.bufPrint(
        &self.work_title,
        sign_in_prefix ++ "{f}",
        .{format.Target{ .account = account, .server = server }},
    ) catch unreachable;
    self.work_title_length = title.len;
}
fn send(self: *App, value: *const application.Command) !application.Response {
    const response = self.controller.submit(value);
    const refusal = response.refusal orelse return response;
    const message = try wording.refusal(self.gpa, value, &refusal) orelse return response;
    defer message.deinit(self.gpa);
    try self.showMessage(&message);
    return response;
}
fn submit(self: *App) !void {
    switch (self.mode()) {
        .key => |account| return self.submitKey(account),
        .prompt, .turn, .fetch, .picker, .picker_fetch, .page, .sign_in => {},
    }
    const confirmed = self.armed(.message);
    self.confirmation = null;
    if (self.screen.editor.blank()) return;
    const text = try self.screen.editor.expanded();
    defer self.gpa.free(text);
    switch (self.mode()) {
        .sign_in => |sign_in| {
            if (self.key_step != null) return;
            const response = try self.send(&.{ .submit_callback = .{
                .operation = sign_in.operation,
                .line = text,
            } });
            if (response.accepted()) self.paste_edits = self.edits;
        },
        .turn => if (confirmed)
            try self.sendMessage(text)
        else
            try self.submitDuringWork(text, .turn),
        .fetch => try self.submitDuringWork(text, .fetch),
        .prompt => if (confirmed) try self.sendMessage(text) else try self.submitLine(text),
        .picker, .picker_fetch, .page, .key => unreachable,
    }
}
fn submitKey(self: *App, account: usize) !void {
    const confirmed = self.armed(.{ .remove_key = account });
    self.confirmation = null;
    const server = serverText(&self.key_step.?.server);
    if (self.screen.editor.blank()) {
        if (!self.keySaved(account, server)) return;
        if (!confirmed) return self.confirmTurn(.{ .remove_key = account });
        const removal: application.Command = .{
            .sign_out = .{ .account = account, .server = server },
        };
        if ((try self.send(&removal)).accepted()) self.closeKeyStep();
        return;
    }
    const text = try self.screen.editor.expanded();
    defer self.gpa.free(text);
    const response = try self.send(&.{ .submit_key = .{
        .account = account,
        .server = server,
        .value = text,
    } });
    if (response.accepted() and response.operation == null) self.closeKeyStep();
}
fn keySaved(self: *App, account: usize, server: ?[]const u8) bool {
    const name = server orelse return self.controller.listAccounts()[account].authenticated;
    for (self.controller.listServers()) |*listed| {
        if (std.mem.eql(u8, listed.name, name)) return listed.authenticated;
    }
    return false;
}
fn openKeyStep(self: *App, account: usize, server: ?application.ServerName) !void {
    var editor = ui.Editor.init(self.gpa);
    errdefer editor.deinit();
    const target: application.Command.Target = .{
        .account = account,
        .server = serverText(&server),
    };
    try editor.insert(self.controller.readKey(&target) orelse "");
    self.key_step = .{ .account = account, .server = server, .draft = self.screen.editor };
    self.screen.editor = editor;
    self.setSignInTitle(account, serverText(&self.key_step.?.server));
}
fn serverText(server: *const ?application.ServerName) ?[]const u8 {
    return if (server.*) |*name| name.text() else null;
}
fn closeKeyStep(self: *App) void {
    const step = self.key_step orelse return;
    self.key_step = null;
    self.screen.editor.deinit();
    self.screen.editor = step.draft;
}
fn cancelKeyStep(self: *App, account: usize) !void {
    const server = self.key_step.?.server;
    self.closeKeyStep();
    var failure: application.Record.Event.SignInFailure = .from(account, error.Canceled);
    failure.server = serverText(&server);
    const message = try wording.event(self.gpa, &.{ .sign_in_failed = failure });
    defer message.deinit(self.gpa);
    try self.showMessage(&message);
}
fn submitLine(self: *App, line: []const u8) !void {
    const command_name = command.name(line) orelse return self.sendMessage(line);
    if (try command.check(self.gpa, line, self.controller.listSkills())) |message|
        return self.confirm(.message, message);
    const tail = command.tail(line, command_name);
    if (command.skillName(command_name)) |skill| {
        const response = try self.send(&.{ .invoke_skill = .{
            .name = skill,
            .arguments = tail,
            .line = line,
        } });
        if (response.accepted()) self.clearDraft();
        return;
    }
    try self.runCommand(command.lookup(command_name).?, tail, .line);
}
fn submitDuringWork(self: *App, line: []const u8, work: command.Work) !void {
    const skills = self.controller.listSkills();
    switch (work) {
        .turn => if (try command.check(self.gpa, line, skills)) |message|
            return self.confirm(.message, message),
        .fetch => {},
    }
    if (try command.checkDuringWork(self.gpa, line, skills, work)) |message| {
        defer message.deinit(self.gpa);
        return self.showMessage(&message);
    }
    const command_name = command.name(line) orelse return self.sendMessage(line);
    try self.runCommand(command.lookup(command_name).?, command.tail(line, command_name), .line);
}
fn sendMessage(self: *App, line: []const u8) !void {
    const value: application.Command = switch (self.mode()) {
        .turn => |operation| .{ .wait_message = .{ .operation = operation, .text = line } },
        .prompt, .fetch, .picker, .picker_fetch, .page, .sign_in, .key => .{ .send_message = line },
    };
    const response = try self.send(&value);
    const refusal = response.refusal orelse return self.clearDraft();
    if (refusal != .busy) return;
    switch (self.mode()) {
        .turn => try self.reportNotice(.information, turn_message_notice, .{}),
        .fetch => try self.reportNotice(.information, fetch_message_notice, .{}),
        .prompt, .picker, .picker_fetch, .page, .sign_in, .key => {},
    }
}
fn runCommand(
    self: *App,
    value: reference.Command,
    tail: []const u8,
    origin: Origin,
) !void {
    switch (value) {
        .effort => try self.openCommandStep(.effort, origin),
        .help => try self.openCommandStep(.help, origin),
        .login => try self.openCommandStep(.login, origin),
        .logout => try self.openCheckedStep(.logout, origin),
        .model => try self.openCheckedStep(.model, origin),
        .rewind => try self.openCheckedStep(.rewind, origin),
        .skill => {
            if (self.controller.listSkills().len > 0) return self.openCommandStep(.skill, origin);
            self.closeFlow();
            try self.reportNotice(.warning, "Drinky found no skill.", .{});
        },
        .gist => {
            self.closeFlow();
            self.command_result = (try self.send(&.{ .prepare_gist = tail })).operation;
            if (origin == .help) try self.screen.setDraft(reference.line(.gist));
        },
        .gists => try self.presentGists(.{ .open = origin }),
        .new => {
            self.closeFlow();
            const accepted = (try self.send(&.new_conversation)).accepted();
            if (accepted and origin == .line) self.clearDraft();
        },
        .sources => {
            self.closeFlow();
            const page = try sources.compose(self.gpa, &.{
                .documents = &self.controller.documents(),
                .roots = self.screen.display_roots,
            });
            defer self.gpa.free(page);
            try self.screen.openPage(&.{ .title = "Sources", .content = page });
            if (origin == .line) self.clearDraft();
        },
        .system => {
            self.closeFlow();
            const documents = self.controller.documents();
            const page = if (documents.system_header) |header|
                try std.mem.concat(self.gpa, u8, &.{ header, "\n\n", documents.system_prompt })
            else
                try self.gpa.dupe(u8, documents.system_prompt);
            defer self.gpa.free(page);
            try self.screen.openPage(&.{ .title = "System prompt", .content = page });
            if (origin == .line) self.clearDraft();
        },
        .verbose => {
            self.closeFlow();
            try self.toggleVerbose();
            if (origin == .line) self.clearDraft();
        },
        .mcp => {
            self.closeFlow();
            try self.toggleAccess();
            if (origin == .line) self.clearDraft();
        },
    }
}
fn openCommandStep(self: *App, step: Flow.Step, origin: Origin) !void {
    switch (origin) {
        .line => {
            try self.startFlow(step);
            self.clearDraft();
        },
        .help => try self.openStep(step),
    }
}
fn presentGists(self: *App, view: GistsView) !void {
    const gists = self.controller.listGists();
    const listed = switch (gists.listing) {
        .listed => |listed| listed,
        .unreadable => |cause| {
            self.closeFlow();
            return self.reportNotice(
                .failure,
                "Drinky could not read the gists in {s} because of error {t}.",
                .{ gists.directory, cause },
            );
        },
    };
    const directory = try self.gpa.dupe(u8, gists.directory);
    defer self.gpa.free(directory);
    const unreadable = listed.unreadable;
    const invalid = listed.invalid;
    const scan_limit = listed.scan_limit;
    if (listed.entries.len == 0) self.closeFlow() else switch (view) {
        .open => |origin| try self.openCommandStep(.gists, origin),
        .reopen => |row| try self.showStep(.gists, .{ .cursor = row }),
    }
    if (scan_limit) |limit| return self.reportNotice(
        .warning,
        "Drinky stopped the scan of {s} after {d} entries. The list can miss newer gists.",
        .{ directory, limit },
    );
    if (unreadable > 0 and invalid > 0) return self.reportNotice(
        .warning,
        "Drinky could not read {d} gist{s} and found {d} invalid gist{s} in {s}.",
        .{
            unreadable,
            application.support.pluralSuffix(unreadable),
            invalid,
            application.support.pluralSuffix(invalid),
            directory,
        },
    );
    if (unreadable > 0) return self.reportNotice(
        .warning,
        "Drinky could not read {d} gist{s} in {s}.",
        .{ unreadable, application.support.pluralSuffix(unreadable), directory },
    );
    if (invalid > 0) return self.reportNotice(
        .warning,
        "Drinky found {d} invalid gist{s} in {s}.",
        .{ invalid, application.support.pluralSuffix(invalid), directory },
    );
    if (self.flow == null) try self.reportNotice(.warning, "Drinky found no gist.", .{});
}
fn openCheckedStep(self: *App, checked: CheckedStep, origin: Origin) !void {
    if (self.work != .idle) return self.closeFlow();
    const step: Flow.Step = switch (checked) {
        .model => .vendor,
        .logout => .logout,
        .rewind => .rewind,
    };
    const missing = self.missingTarget(checked) orelse return self.openCommandStep(step, origin);
    self.closeFlow();
    try self.showMessage(&missing);
}
fn missingTarget(self: *App, checked: CheckedStep) ?ui.Message {
    const facts = self.controller.listAccounts();
    return switch (checked) {
        .model => for (&facts) |*fact| {
            if (fact.authenticated) break null;
        } else .{
            .severity = .failure,
            .content = "Sign in to an account before you select a model.",
        },
        .logout => for (&facts) |*fact| {
            if (Flow.signsOut(fact)) break null;
        } else .{ .severity = .failure, .content = "No accounts are signed in." },
        .rewind => if (self.controller.listTurns().len > 0)
            null
        else
            .{ .severity = .warning, .content = "No prompts are in the conversation." },
    };
}
fn toggleVerbose(self: *App) !void {
    self.screen.setVerbose(!self.screen.verbose);
    try self.reportNotice(
        .information,
        "Verbose output is {s}.",
        .{if (self.screen.verbose) "on" else "off"},
    );
}
fn toggleAccess(self: *App) !void {
    defer self.screen.mcp_access = self.endpoint.published() != null;
    if (self.endpoint.published() != null) {
        self.endpoint.disable() catch |err| return self.reportNotice(
            .failure,
            "MCP access is off. Drinky could not remove the entry of this instance because " ++
                "of error {s}.",
            .{@errorName(err)},
        );
        return self.reportNotice(.information, "MCP access is off.", .{});
    }
    self.endpoint.enable() catch |err|
        return self.reportNotice(.failure, access_failure, .{@errorName(err)});
    try self.reportNotice(.information, "MCP access is on.", .{});
}
fn startAccess(self: *App) !void {
    self.endpoint.enable() catch |err| {
        const text = try self.gpa.print(access_failure, .{@errorName(err)});
        defer self.gpa.free(text);
        return self.screen.addStartupFailure(text);
    };
    self.screen.mcp_access = true;
}
fn startFlow(self: *App, step: Flow.Step) !void {
    self.closeFlow();
    self.flow = .init(self.gpa, self.io);
    try self.showStep(Flow.resolve(self.controller, step), .{});
}
fn openStep(self: *App, step: Flow.Step) !void {
    const flow = &self.flow.?;
    const resolved = Flow.resolve(self.controller, step);
    if (!std.meta.eql(flow.step, resolved)) flow.push(self.screen.activePicker().?.cursor().?);
    try self.showStep(resolved, .{});
}
fn showStep(self: *App, step: Flow.Step, options: struct { cursor: ?usize = null }) !void {
    const flow = &self.flow.?;
    const shown = try flow.show(self.controller, &self.screen.choice, step);
    if (shown.options.len == 0) return self.closeFlow();
    try self.screen.openPicker(&.{
        .title = shown.title,
        .options = shown.options,
        .current = shown.current,
        .preselected = shown.preselected,
        .cursor = options.cursor,
        .depth = flow.depth,
        .deletes = shown.deletes,
    });
}
fn closeFlow(self: *App) void {
    const flow = if (self.flow) |*flow| flow else return;
    flow.deinit();
    self.flow = null;
    self.screen.closePicker();
}
fn cancelFlow(self: *App) !void {
    const message = self.flow.?.step.cancellation();
    self.closeFlow();
    try self.reportNotice(.information, "{s}", .{message});
}
fn backFlow(self: *App) !void {
    const entry = self.flow.?.back() orelse return self.cancelFlow();
    try self.showStep(Flow.resolve(self.controller, entry.step), .{ .cursor = entry.cursor });
}
fn selectRow(self: *App) !void {
    const flow = &self.flow.?;
    const item = flow.target(self.screen.activePicker().?.cursor().?);
    switch (item) {
        .command => |value| try self.runCommand(value, "", .help),
        .vendor => |account| try self.openStep(.{ .account = account }),
        .account => |account| {
            try self.openStep(Flow.forAccount(&self.controller.listAccounts(), account));
        },
        .fetch => |fetch| {
            const response = try self.send(&.{ .fetch_models = .{
                .account = fetch.account,
                .server = fetch.server,
            } });
            const operation = response.operation orelse return;
            flow.fetch = .{ .operation = operation };
            try self.screen.beginPickerWait(Flow.fetch_wait_text);
        },
        .author => |named| {
            try flow.setAuthor(named.name);
            try self.openStep(.{ .author_models = named.account });
        },
        .server => |pick| switch (pick.purpose) {
            .models => {
                try flow.setServer(pick.name);
                try self.openStep(.{ .server_models = pick.account });
            },
            .sign_in => {
                const server = application.ServerName.init(pick.name).?;
                self.closeFlow();
                try self.openKeyStep(pick.account, server);
            },
            .sign_out => {
                const server = application.ServerName.init(pick.name).?;
                self.closeFlow();
                _ = try self.send(&.{ .sign_out = .{
                    .account = pick.account,
                    .server = server.text(),
                } });
            },
        },
        .model => |named| {
            const name = try self.gpa.dupe(u8, named.name);
            defer self.gpa.free(name);
            self.closeFlow();
            _ = try self.send(&.{ .select_model = .{ .account = named.account, .model = name } });
        },
        .effort => |level| {
            self.closeFlow();
            _ = try self.send(&.{ .set_effort = level });
        },
        .sign_in => |account| {
            const fact = self.controller.listAccounts()[account];
            if (fact.servers and !fact.servers_missing)
                return self.openStep(.{ .servers = .{ .account = account, .purpose = .sign_in } });
            self.closeFlow();
            switch (fact.credential) {
                .key => if (fact.servers_missing) {
                    _ = try self.send(&.{ .select_account = account });
                } else try self.openKeyStep(account, null),
                .login, .key_file => _ = try self.send(&.{ .select_account = account }),
            }
        },
        .sign_out => |account| {
            if (self.controller.listAccounts()[account].servers)
                return self.openStep(.{ .servers = .{ .account = account, .purpose = .sign_out } });
            self.closeFlow();
            _ = try self.send(&.{ .sign_out = .{ .account = account } });
        },
        .skill => |name| {
            const line = try self.gpa.print(
                "{s}{s} ",
                .{ "/" ++ reference.skill_prefix, name },
            );
            defer self.gpa.free(line);
            self.closeFlow();
            try self.screen.setDraft(line);
        },
        .turn => |turn| {
            if (turn.mutated and !self.armed(.{ .rewind = turn.id }))
                return self.confirmTurn(.{ .rewind = turn.id });
            self.confirmation = null;
            self.closeFlow();
            const response = try self.send(&.{ .rewind = turn.id });
            if (response.recovered) |text| try self.prependDraft(text);
        },
        .gist => |id| try self.openPreview(&id, self.screen.activePicker().?.cursor().?),
    }
}
fn openPreview(self: *App, id: *const application.GistId, row: usize) !void {
    const read = self.controller.readGist(id);
    const message = switch (read) {
        .text => |text| {
            self.screen.closePicker();
            try self.screen.openPage(&.{ .title = "Gist", .content = text, .action = .apply });
            self.preview = .{ .id = id.*, .row = row };
            return;
        },
        .invalid => |path| try wording.gistInvalid(self.gpa, path),
        .failed => |*failure| try wording.gistUnread(self.gpa, failure),
    };
    defer message.deinit(self.gpa);
    try self.presentGists(.{ .reopen = row });
    try self.showMessage(&message);
}
fn closePreview(self: *App) !void {
    const row = self.preview.?.row;
    self.preview = null;
    self.screen.closePage();
    try self.presentGists(.{ .reopen = row });
}
fn applyPreview(self: *App) !void {
    const preview = self.preview.?;
    self.preview = null;
    self.screen.closePage();
    const value: application.Command = .{ .apply_gist = preview.id };
    const response = self.controller.submit(&value);
    const refusal = if (response.refusal) |*refusal| refusal else return self.closeFlow();
    const maybe_message = try wording.refusal(self.gpa, &value, refusal);
    defer if (maybe_message) |message| message.deinit(self.gpa);
    try self.presentGists(.{ .reopen = preview.row });
    if (maybe_message) |*message| try self.showMessage(message);
}
fn deleteRow(self: *App) !void {
    const flow = &self.flow.?;
    const row = self.screen.activePicker().?.cursor().?;
    const id = switch (flow.target(row)) {
        .gist => |id| id,
        .command,
        .vendor,
        .account,
        .fetch,
        .author,
        .server,
        .model,
        .effort,
        .sign_in,
        .sign_out,
        .skill,
        .turn,
        => return,
    };
    if (!self.armed(.{ .delete_gist = id })) return self.confirmTurn(.{ .delete_gist = id });
    self.confirmation = null;
    if (!(try self.send(&.{ .delete_gist = id })).accepted()) return;
    try self.presentGists(.{ .reopen = row });
    try self.reportNotice(.information, "Drinky deleted the gist.", .{});
}
fn afterWaiting(self: *App) bool {
    return self.nowMs() - self.waiting_end_ms < reference.repeat_window_ms;
}
fn takeOffer(self: *App) !void {
    const after_waiting = self.afterWaiting();
    switch (self.offer) {
        .none => {},
        .retry => {
            if (after_waiting and !self.armed(.retry)) return self.confirmTurn(.retry);
            self.confirmation = null;
            _ = try self.send(&.retry);
        },
        .removal => |removal| {
            const warns = removal.mutated or after_waiting;
            if (warns and !self.armed(.{ .removal = removal.turn }))
                return self.confirmTurn(.{ .removal = removal.turn });
            self.confirmation = null;
            const response = try self.send(&.{ .remove_canceled_turn = removal.turn });
            try self.returnDraft(response.joined);
            if (response.recovered) |text| try self.prependDraft(text);
        },
    }
}
fn returnMessages(self: *App, operation: u64) !void {
    if (waitingOf(&self.work) == 0) return;
    _ = try self.send(&.{ .return_messages = operation });
}
fn cancelWork(self: *App, operation: u64) !void {
    _ = try self.send(&.{ .cancel = operation });
}
fn cancelFetch(self: *App) !void {
    const fetch = &self.flow.?.fetch.?;
    if (fetch.canceled) return;
    fetch.canceled = true;
    _ = try self.send(&.{ .cancel = fetch.operation });
}
fn closePage(self: *App) !void {
    const shown = self.screen.result_page orelse return self.screen.closePage();
    if (shown.phase == .generating) {
        _ = try self.send(&.{ .cancel = shown.id });
        return;
    }
    _ = try self.send(&.{ .discard_result = shown.id });
}
fn saveResult(self: *App) !void {
    const id = self.screen.result_page.?.id;
    if (!try self.submitOnPage(&.{ .save_result = id })) return;
    self.clearCommandLine(id);
    try self.reportNotice(.information, "Drinky saved the gist.", .{});
}
fn applyResult(self: *App) !void {
    const id = self.screen.result_page.?.id;
    if (!try self.submitOnPage(&.{ .apply_result = id })) return;
    self.clearCommandLine(id);
}
fn clearCommandLine(self: *App, result: u64) void {
    if (self.command_result == result) self.clearDraft();
}
fn submitOnPage(self: *App, value: *const application.Command) !bool {
    const response = self.controller.submit(value);
    const refusal = if (response.refusal) |*refusal| refusal else return true;
    const message = try wording.refusal(self.gpa, value, refusal) orelse return false;
    defer message.deinit(self.gpa);
    const page = self.screen.activePage() orelse return false;
    try page.setNotice(&message);
    return false;
}
fn handleExit(self: *App, exit: Exit, notice_shown: bool) !void {
    const current = self.mode();
    if (exit == .ctrl_d and current != .prompt) self.ctrl_d_ms_last = self.nowMs();
    const editing = switch (current) {
        .prompt, .turn, .fetch, .sign_in, .key => true,
        .picker, .picker_fetch, .page => false,
    };
    if (exit == .ctrl_c and editing and !self.draftEmpty()) {
        if (self.afterWaiting() and !self.armed(.clear)) {
            try self.reportNotice(.warning, clear_notice, .{});
            self.confirmation = .clear;
            return;
        }
        self.confirmation = null;
        if (current == .prompt) self.clearOrQuit() else self.clearDraft();
        return;
    }
    if (exit == .escape) switch (current) {
        .turn => |operation| {
            if (notice_shown and !self.armed(.cancel)) return;
            if (!self.draftEmpty() and !self.armed(.cancel)) {
                try self.reportNotice(.warning, turn_cancel_notice, .{});
                self.confirmation = .cancel;
                return;
            }
            return self.cancelWork(operation);
        },
        .prompt, .fetch, .picker, .picker_fetch, .page, .sign_in, .key => {},
    };
    switch (current) {
        .prompt => switch (exit) {
            .escape => _ = try self.send(&.dismiss_offer),
            .ctrl_c => self.clearOrQuit(),
            .ctrl_d => try self.quitOrWarn(),
        },
        .picker => try self.backFlow(),
        .picker_fetch => try self.cancelFetch(),
        .fetch => |fetch| if ((try self.send(&.{ .cancel = fetch.operation })).accepted()) {
            try self.reportNotice(.information, fetch_cancel_notice, .{});
        },
        .turn => |operation| try self.cancelWork(operation),
        .sign_in => |sign_in| try self.cancelWork(sign_in.operation),
        .key => |account| try self.cancelKeyStep(account),
        .page => if (self.preview != null) try self.closePreview() else try self.closePage(),
    }
}
fn handleKey(self: *App, event: *const terminal.Input.Key) !void {
    const wheel = event.* == .wheel_up or event.* == .wheel_down;
    if (wheel and self.mode() != .picker) return;
    self.disarm(event);
    const notice_shown = self.screen.notice != null;
    self.screen.clearNotice();
    if (notice_shown and self.confirmation == null)
        _ = self.controller.submit(&.{ .dismiss_notice = self.screen.notice_id });
    if (exitOf(event)) |exit| return self.handleExit(exit, notice_shown);
    switch (self.mode()) {
        .prompt, .turn, .fetch, .sign_in, .key => {
            if (try self.editKey(event)) return;
            switch (event.*) {
                .enter => try self.submit(),
                .ctrl => |letter| switch (letter) {
                    'n' => switch (self.mode()) {
                        .prompt => try self.takeOffer(),
                        .turn => |operation| try self.returnMessages(operation),
                        .fetch, .sign_in, .key => {},
                        .picker, .picker_fetch, .page => unreachable,
                    },
                    'k' => switch (self.mode()) {
                        .turn => |operation| if (self.shownCommand(self.nowMs()) != null) {
                            _ = try self.send(&.{ .stop_command = operation });
                        },
                        .prompt, .fetch, .sign_in, .key => {},
                        .picker, .picker_fetch, .page => unreachable,
                    },
                    else => {},
                },
                .char,
                .paste,
                .shift_enter,
                .tab,
                .backspace,
                .left,
                .right,
                .up,
                .down,
                .page_up,
                .page_down,
                .home,
                .end,
                .wheel_up,
                .wheel_down,
                .unknown,
                => {},
                .escape => unreachable,
            }
        },
        .picker => {
            const picker = self.screen.activePicker().?;
            switch (event.*) {
                .up => try picker.moveUp(),
                .down => try picker.moveDown(),
                .wheel_up => try picker.rotateUp(),
                .wheel_down => try picker.rotateDown(),
                .enter => try self.selectRow(),
                .backspace => try self.deleteRow(),
                .escape => unreachable,
                .char,
                .ctrl,
                .paste,
                .shift_enter,
                .tab,
                .left,
                .right,
                .page_up,
                .page_down,
                .home,
                .end,
                .unknown,
                => {},
            }
        },
        .picker_fetch => {},
        .page => {
            const page = self.screen.activePage() orelse return;
            const size: terminal.View.Size = .{
                .columns = self.screen.columns,
                .rows = self.screen.rows,
            };
            switch (event.*) {
                .enter => switch (page.action) {
                    .save => try self.saveResult(),
                    .close, .discard, .apply => {},
                },
                .up => page.moveUp(size),
                .down => page.moveDown(size),
                .page_up => page.pageUp(size),
                .page_down => page.pageDown(size),
                .home => page.moveHome(),
                .end => page.moveEnd(size),
                .char => |codepoint| switch (codepoint) {
                    'm', 'M' => page.toggleSource(size),
                    'a', 'A' => switch (page.action) {
                        .save => try self.applyResult(),
                        .apply => try self.applyPreview(),
                        .close, .discard => {},
                    },
                    else => {},
                },
                .escape => unreachable,
                .ctrl,
                .paste,
                .shift_enter,
                .tab,
                .backspace,
                .left,
                .right,
                .wheel_up,
                .wheel_down,
                .unknown,
                => {},
            }
        },
    }
}
fn reportNotice(
    self: *App,
    severity: ui.Message.Severity,
    comptime template: []const u8,
    args: anytype,
) !void {
    const notice = try ui.Message.print(self.gpa, severity, template, args);
    if (self.armed(.message)) self.confirmation = null;
    self.screen.setNotice(notice);
}
fn showMessage(self: *App, message: *const ui.Message) !void {
    try self.reportNotice(message.severity, "{s}", .{message.content});
}
test "the startup failures stay in the transcript with the branch and the notice across snapshots" {
    for ([_]bool{ false, true }) |resume_lost| try checkStartupFailures(resume_lost);
}

fn checkStartupFailures(resume_lost: bool) !void {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{ .concurrent_limit = .limited(2) });
    defer threaded.deinit();
    const io = threaded.io();
    var tree = try application.testing.Tree.init();
    defer tree.deinit();
    try tree.write(".git/HEAD", "ref: refs/heads/main\n");
    try tree.write(".drinky/config.json", "{\"interface\":{\"mcp_access\":true}}");
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var device: terminal.testing.FakeDevice = undefined;
    try device.init(gpa, io, .{ .columns = 80, .rows = 24 });
    defer device.deinit();
    var app: App = undefined;
    try app.init(gpa, io, &.{
        .working_directory = tree.root,
        .home = tree.root,
        .mcp_directory = try tree.path(".git/HEAD/mcp"),
        .environment = &environment,
        .device = device.device(),
        .herdr = .{ .socket_path = "/unused", .pane_id = "p1" },
        .executable_error = .{ .cause = "FileNotFound", .resume_lost = resume_lost },
    });
    defer app.deinit();
    const executable = "Drinky could not find the path of its executable because of error " ++
        "FileNotFound. The model cannot start a subagent.";
    const failures = [_][]const u8{
        if (resume_lost)
            executable ++ " A restart of the terminal cannot resume this session."
        else
            executable,
        "Drinky could not start the state reports to Herdr because of error " ++
            "ConcurrencyUnavailable.",
        "Drinky could not turn on MCP access because of error NotDir.",
    };
    for (0..2) |_| {
        const blocks = app.screen.transcript.block_list.items;
        try std.testing.expect(blocks.len > failures.len);
        for (failures, blocks[1..][0..failures.len]) |text, *block| {
            const event = &block.content.event;
            try std.testing.expectEqual(.failure, event.severity);
            try std.testing.expectEqualStrings(text, event.text.items);
        }
        try std.testing.expectEqualStrings(
            "Select an account to sign in.",
            app.screen.notice.?.content,
        );
        try std.testing.expect(!app.screen.mcp_access);
        try std.testing.expectEqualStrings("main", app.screen.branch().?);
        _ = app.controller.submit(&.snapshot);
    }
}

test "the status line leaves out the project in a Herdr or Rex pane and shows it elsewhere" {
    var herdr: testing.FakeHerdr = undefined;
    try herdr.init(std.testing.allocator, std.testing.io);
    defer herdr.deinit();
    var serving = try std.testing.io.concurrent(testing.FakeHerdr.serve, .{ &herdr, 8 });
    defer _ = serving.cancel(std.testing.io) catch {};
    const cases = [_]struct { []const u8, ?Herdr.Endpoint, bool }{
        .{ "rex", null, false },
        .{ "Apple_Terminal", herdr.endpoint(), false },
        .{ "Apple_Terminal", null, true },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .variables = &.{.{ "TERM_PROGRAM", case[0] }},
            .model = "gpt-5.6-sol",
            .herdr = case[1],
        });
        defer rig.deinit();
        try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});
        const place = "~" ++ ui.paint.separator;
        try std.testing.expectEqual(case[2], try rig.seesAll(&.{.{ .status = place }}));
    }
}

test "startup keeps shell scrollback, and a verbosity toggle clears it" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "key" }},
        .model = "gpt-5.6-sol",
        .history = core.text.repeat("Shell history line.\r\n", 60),
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});
    try rig.expectSees(&.{.{ .text = "Shell history line." }});
    const output = try rig.device.outputBytes(std.testing.allocator);
    defer std.testing.allocator.free(output);
    try std.testing.expect(std.mem.find(u8, output, "\x1b[3J") == null);

    try rig.keys("/verbose\r");
    try rig.waitFor(&.{
        .{ .status = "Verbose output is on." },
        .{ .absent = "Shell history line." },
    });
}

test "terminal turns use frontend instructions and append replies to the transcript" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});

    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .editor = "" },
        .{ .status = "(12/400k)" },
    });
    try rig.keys("again\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done", "again", "done" } },
        .{ .activity = false },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
    try expectRequested(
        &rig,
        "## Frontend\\n\\nDrinky renders your answer as Markdown in a terminal",
    );
    try expectRequested(&rig, "keep it short");
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, rig.lastRequest(), "You run inside Drinky"),
    );
}

const sign_in_titles = blk: {
    var titles: [accounts.Account.table.len][]const u8 = undefined;
    for (&accounts.Account.table, 0..) |*row, index| titles[index] = "Sign in: " ++ row.id;
    break :blk titles;
};

const removal_warning = "Press Ctrl+N again to remove the canceled turn. Tool changes stay.";
const rewind_warning = "Press Enter again to rewind. Tool changes stay.";

const Rig = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]const u8,
    mcp_buffer: [128]u8,
    mcp_directory: []const u8,
    environment: std.process.Environ.Map,
    transport: providers.testing.FakeTransport,
    browser: accounts.testing.FakeBrowser,
    loopback: accounts.testing.FakeLoopback,
    clock: testing.Clock,
    device: terminal.testing.FakeDevice,
    app: App,
    run_future: ?std.Io.Future(RunResult),
    app_live: bool,
    delivery_thread: std.atomic.Value(std.Thread.Id),
    queue_waiting: std.Io.Event,

    const RunResult = @typeInfo(@TypeOf(App.run)).@"fn".return_type.?;

    const Sight = union(enum) {
        text: []const u8,
        absent: []const u8,
        line: []const u8,
        rows: []const []const u8,
        status: []const u8,
        editor: []const u8,
        alternate_screen: bool,
        mouse_report: bool,
        activity: bool,
    };

    const Options = struct {
        allocator: std.mem.Allocator = std.testing.allocator,
        start: bool = true,
        history: []const u8 = "",
        variables: []const [2][]const u8 = &.{},
        keys: []const [2][]const u8 = &.{},
        store: ?[]const u8 = null,
        config: ?[]const u8 = null,
        files: []const [2][]const u8 = &.{},
        replies: []const providers.testing.FakeTransport.Reply = &.{},
        transport: ?providers.Transport = null,
        model: ?[]const u8 = null,
        model_accounts: []const usize = &.{accounts.testing.openai_api_key},
        window: terminal.View.Size = .{ .columns = 160, .rows = 40 },
        herdr: ?Herdr.Endpoint = null,
        saving: application.Saving = .off,
        resume_owner: ?ResumeOwner = null,
    };

    const frame_interval_ms = @divExact(FrameGrid.interval_ns, std.time.ns_per_ms);
    const resize_frames_max = 1024;
    const change_frames_max = 32;

    fn init(self: *Rig, options: *const Rig.Options) !void {
        const gpa = std.testing.allocator;
        self.clock.init(gpa);
        errdefer self.clock.deinit();
        self.delivery_thread = .init(0);
        self.queue_waiting = .unset;
        self.clock.vtable.futexWaitUncancelable = waitUncancelable;
        const io = self.clock.io();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "" });
        self.directory = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.directory);
        self.environment = .init(gpa);
        errdefer self.environment.deinit();
        for (options.variables) |variable| try self.environment.put(variable[0], variable[1]);
        if (options.store) |data| try accounts.testing.writeStore(io, &self.tmp, data);
        try accounts.testing.saveKeys(gpa, io, self.directory, options.keys);
        try self.writeConfig(options);
        if (options.model) |name| try self.writeModel(name, options.model_accounts);
        for (options.files) |file| {
            const parent_path = std.Io.Dir.path.dirname(file[0]).?;
            var parent = try self.tmp.dir.createDirPathOpen(io, parent_path, .{});
            parent.close(io);
            try self.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        }
        self.transport = .{ .gpa = gpa, .replies = options.replies };
        errdefer self.transport.deinit();
        self.browser = .{};
        self.loopback = .{ .io = io };
        try self.device.init(gpa, io, options.window);
        errdefer self.device.deinit();
        try self.device.device().writer().writeAll(options.history);
        try self.device.device().writer().flush();

        self.mcp_directory = try accounts.testing.tmpPath(&self.mcp_buffer, &self.tmp, "mcp");
        try self.app.init(options.allocator, io, &.{
            .working_directory = self.directory,
            .home = self.directory,
            .mcp_directory = self.mcp_directory,
            .device = self.device.device(),
            .environment = &self.environment,
            .herdr = options.herdr,
            .transport = options.transport orelse self.transport.transport(),
            .browser = self.browser.browser(),
            .loopback = self.loopback.loopback(),
            .saving = options.saving,
            .resume_owner = options.resume_owner,
        });
        errdefer self.app.deinit();
        self.app_live = true;
        self.run_future = if (options.start) try io.concurrent(runThenStop, .{self}) else null;
    }

    fn waitUncancelable(userdata: ?*anyopaque, pointer: *const u32, expected: u32) void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const clock: *testing.Clock = @fieldParentPtr("threaded", threaded);
        const self: *Rig = @alignCast(@fieldParentPtr("clock", clock));
        if (self.delivery_thread.load(.acquire) == std.Thread.getCurrentId())
            self.queue_waiting.set(std.testing.io);
        threaded.io().futexWaitUncancelable(u32, pointer, expected);
    }

    fn writeConfig(self: *Rig, options: *const Rig.Options) !void {
        const io = std.testing.io;
        var directory = try self.tmp.dir.createDirPathOpen(io, ".drinky", .{});
        defer directory.close(io);
        const data = options.config orelse
            ("{\"request\":{\"attempts_max\":2,\"delay_ms_initial\":0,\"delay_ms_max\":0}," ++
                "\"interface\":{\"animation\":\"orbit\"}}");
        try directory.writeFile(io, .{ .sub_path = "config.json", .data = data });
    }

    fn writeModel(self: *Rig, name: []const u8, model_accounts: []const usize) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var lists: std.Io.Writer.Allocating = .init(gpa);
        defer lists.deinit();
        var names: std.Io.Writer.Allocating = .init(gpa);
        defer names.deinit();
        for (model_accounts, 0..) |account, index| {
            const separator = if (index == 0) "" else ",";
            const id = accounts.Account.table[account].id;
            try lists.writer.print(
                "{s}\"{s}\":{{\"models\":[{{\"name\":\"{s}\",\"context_window\":400000," ++
                    "\"tokens_max\":32000,\"thinking\":\"supported\",\"efforts\":\"low,high\"}}]}}",
                .{ separator, id, name },
            );
            try names.writer.print("{s}\"{s}\":\"{s}\"", .{ separator, id, name });
        }
        const lists_data = try gpa.print("{{{s}}}", .{lists.written()});
        defer gpa.free(lists_data);
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".drinky/models.json", .data = lists_data });
        const state_data = try gpa.print(
            "{{{f}:{{\"models\":{{{s}}}}}}}",
            .{ std.json.fmt(self.directory, .{}), names.written() },
        );
        defer gpa.free(state_data);
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".drinky/state.json", .data = state_data });
    }

    fn deinit(self: *Rig) void {
        if (self.run_future) |*future| {
            self.device.close();
            future.await(self.clock.io()) catch {};
        }
        if (self.app_live) self.app.deinit();
        self.device.deinit();
        self.transport.deinit();
        self.environment.deinit();
        std.testing.allocator.free(self.directory);
        self.tmp.cleanup();
        self.clock.deinit();
    }

    fn runThenStop(self: *Rig) RunResult {
        defer self.device.stop();
        return self.app.run();
    }

    fn finish(self: *Rig) !void {
        try self.device.waitStop();
        defer self.run_future = null;
        try self.run_future.?.await(self.clock.io());
    }

    fn keys(self: *Rig, bytes: []const u8) !void {
        try self.device.press(bytes);
    }

    fn keyFrame(self: *Rig, bytes: []const u8) !void {
        const slept = self.clock.sleepCount();
        const painted = self.device.frameCount();
        try self.keys(bytes);
        self.advanceTo(try self.clock.waitSleep(slept));
        try self.device.waitFrame(painted);
    }

    fn advanceTo(self: *Rig, deadline_ms: i64) void {
        const now_ms = std.Io.Timestamp.now(self.clock.io(), .awake).toMilliseconds();
        self.clock.advance(@intCast(@max(0, deadline_ms - now_ms)));
    }

    fn waitWake(self: *Rig) !i64 {
        for (0..change_frames_max) |_| {
            const slept = self.clock.sleepCount();
            const deadline_ms = self.clock.sleepDeadlineMs();
            const now_ms = std.Io.Timestamp.now(self.clock.io(), .awake).toMilliseconds();
            if (deadline_ms - now_ms > frame_interval_ms) return deadline_ms;
            self.advanceTo(deadline_ms);
            _ = try self.clock.waitSleep(slept);
        }
        return error.TestExpectedWake;
    }

    fn advanceToWake(self: *Rig) !void {
        self.advanceTo(try self.waitWake());
    }

    fn waitFor(self: *Rig, sights: []const Sight) !void {
        const started = std.Io.Timestamp.now(std.testing.io, .awake);
        self.paintUntil(sights) catch |err| {
            const elapsed = started.durationTo(std.Io.Timestamp.now(std.testing.io, .awake));
            std.debug.print(
                "the wait ended with error {t} after {d} ms.\n",
                .{ err, elapsed.toMilliseconds() },
            );
            self.printMiss(sights);
            return err;
        };
    }

    fn expectSees(self: *Rig, sights: []const Sight) !void {
        if (try self.seesAll(sights)) return;
        self.printMiss(sights);
        return error.TestExpectedSight;
    }

    fn paintUntil(self: *Rig, sights: []const Sight) !void {
        for (0..resize_frames_max + change_frames_max) |frame| {
            const seen = self.device.frameCount();
            if (try self.seesAll(sights)) return;
            if (frame < resize_frames_max) try self.device.resize(self.device.window);
            self.clock.advance(frame_interval_ms);
            try self.device.waitFrame(seen);
        }
        if (try self.seesAll(sights)) return;
        return error.TestFrameNotReached;
    }

    fn seesAll(self: *Rig, sights: []const Sight) !bool {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const snapshot = try self.device.snapshot(arena.allocator());
        for (sights) |*sight| {
            if (!sees(&snapshot, sight)) return false;
        }
        return true;
    }

    fn printMiss(self: *Rig, sights: []const Sight) void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const snapshot = self.device.snapshot(arena.allocator()) catch return;
        std.debug.print("no frame shows every sight:\n", .{});
        for (sights) |*sight| {
            const mark = if (sees(&snapshot, sight)) "  " else "✗ ";
            switch (sight.*) {
                .text => |needle| std.debug.print("{s}text \"{s}\"\n", .{ mark, needle }),
                .absent => |needle| std.debug.print("{s}absent \"{s}\"\n", .{ mark, needle }),
                .line => |line| std.debug.print("{s}line \"{s}\"\n", .{ mark, line }),
                .rows => |needles| for (needles) |needle| {
                    std.debug.print("{s}row \"{s}\"\n", .{ mark, needle });
                },
                .status => |needle| std.debug.print("{s}status \"{s}\"\n", .{ mark, needle }),
                .editor => |text| std.debug.print("{s}editor \"{s}\"\n", .{ mark, text }),
                .alternate_screen => |enabled| {
                    std.debug.print("{s}alternate screen {}\n", .{ mark, enabled });
                },
                .mouse_report => |enabled| {
                    std.debug.print("{s}mouse report {}\n", .{ mark, enabled });
                },
                .activity => |active| std.debug.print("{s}activity {}\n", .{ mark, active }),
            }
        }
        if (snapshot.alternate) std.debug.print("(alternate screen)\n", .{});
        for (snapshot.rows) |row| std.debug.print("|{s}\n", .{row});
    }

    fn lastRequest(self: *const Rig) []const u8 {
        return self.transport.requests.last().?;
    }

    fn startLoginOf(self: *Rig, account: usize) !void {
        const gpa = std.testing.allocator;
        const id = accounts.Account.table[account].id;
        try self.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
        for (0..account) |_| try self.keys("\x1b[B");
        const cursor = try gpa.print(" > {s}", .{id});
        defer gpa.free(cursor);
        try self.waitFor(&.{.{ .line = cursor }});
        try self.keys("\r");
        const lead = try gpa.print(authorization_lead ++ "{s}:", .{id});
        defer gpa.free(lead);
        const caption_row = try gpa.print("{s} · ", .{sign_in_titles[account]});
        defer gpa.free(caption_row);
        const browser_notice = try gpa.print(
            "Drinky could not open the browser for the sign-in to {s}.",
            .{id},
        );
        defer gpa.free(browser_notice);
        try self.waitFor(&.{
            .{ .text = lead },
            .{ .text = caption_row },
            .{ .status = browser_notice },
        });
    }

    fn authorizationUrl(self: *Rig) ![]u8 {
        const gpa = std.testing.allocator;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const snapshot = try self.device.snapshot(arena.allocator());
        const start = rowWith(snapshot.rows, "https://") orelse return error.TestExpectedUrl;
        var url: std.ArrayList(u8) = .empty;
        errdefer url.deinit(gpa);
        for (snapshot.rows[start..]) |row| {
            const part = trimmed(row);
            if (part.len == 0) break;
            try url.appendSlice(gpa, part);
        }
        return url.toOwnedSlice(gpa);
    }
};

fn sees(snapshot: *const terminal.testing.FakeDevice.Snapshot, sight: *const Rig.Sight) bool {
    const rows = snapshot.rows;
    return switch (sight.*) {
        .text => |needle| rowWith(rows, needle) != null,
        .absent => |needle| rowWith(rows, needle) == null,
        .line => |line| for (rows) |row| {
            if (std.mem.eql(u8, trimmed(row), line)) break true;
        } else false,
        .rows => |needles| rowsInOrder(rows, needles),
        .status => |needle| statusHolds(rows, needle),
        .editor => |text| editorHolds(rows, text),
        .alternate_screen => |enabled| snapshot.alternate == enabled,
        .mouse_report => |enabled| snapshot.mouse_report == enabled,
        .activity => |active| (rowWith(rows, "━") != null) == active,
    };
}

fn rowWith(rows: []const []const u8, needle: []const u8) ?usize {
    for (rows, 0..) |row, index| {
        if (std.mem.find(u8, row, needle) != null) return index;
    }
    return null;
}

fn rowsInOrder(rows: []const []const u8, needles: []const []const u8) bool {
    var start: usize = 0;
    for (needles) |needle| {
        const found = rowWith(rows[start..], needle) orelse return false;
        start += found + 1;
    }
    return true;
}

fn trimmed(row: []const u8) []const u8 {
    return std.mem.trimEnd(u8, row, " ");
}

fn borderAbove(rows: []const []const u8, end: usize) ?usize {
    var index = end;
    while (index > 0) {
        index -= 1;
        for ([_][]const u8{ "─", "━" }) |glyph| {
            if (std.mem.startsWith(u8, rows[index], glyph)) return index;
        }
    }
    return null;
}

fn statusHolds(rows: []const []const u8, needle: []const u8) bool {
    const bottom = borderAbove(rows, rows.len) orelse return false;
    var buffer: [4096]u8 = undefined;
    var status: std.Io.Writer = .fixed(&buffer);
    for (rows[bottom + 1 ..], 0..) |row, index| {
        if (index > 0) status.writeByte(' ') catch return false;
        status.writeAll(trimmed(row)) catch return false;
    }
    return std.mem.find(u8, status.buffered(), needle) != null;
}

fn editorHolds(rows: []const []const u8, text: []const u8) bool {
    const bottom = borderAbove(rows, rows.len) orelse return false;
    const top = borderAbove(rows, bottom) orelse return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (rows[top + 1 .. bottom]) |row| {
        const line = lines.next() orelse return false;
        if (!std.mem.eql(u8, trimmed(row), line)) return false;
    }
    return lines.next() == null;
}

fn expectRequested(rig: *const Rig, needle: []const u8) !void {
    if (std.mem.find(u8, rig.lastRequest(), needle) != null) return;
    std.debug.print("the last request holds no {s}:\n{s}\n", .{ needle, rig.lastRequest() });
    return error.TestExpectedNeedle;
}

const retry_caption_row = retry_caption.title ++ " · " ++ retry_caption.controls;
const removal_caption_row = removal_caption.title ++ " · " ++ removal_caption.controls;
const canceled_turn_event = "You canceled the turn.";
const resent_event = "ℹ Drinky sent the conversation again.";
const overloaded_event = "⚠ The provider is overloaded. Details: 500 Internal Server Error: down";

test "a failed turn ends at the prompt with its event, and the message stays" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{ failed_reply, failed_reply },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "ℹ Attempt 1 failed.", overloaded_event } },
        .{ .activity = false },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "normal shutdown releases a full terminal queue and ignores late mail" {
    var rig: Rig = undefined;
    try rig.init(&.{ .start = false });
    defer rig.deinit();
    const io = std.testing.io;
    const mailbox: application.Mailbox = .{ .ptr = &rig.app, .vtable = &mailbox_vtable };
    for (0..rig.app.queue.capacity()) |_| mailbox.post(.{ .session = .committed });
    var future = try io.concurrent(postBlockedMail, .{&rig});
    defer future.cancel(io);
    try rig.queue_waiting.wait(io);
    rig.app.deinit();
    rig.app_live = false;
    future.await(io);
    mailbox.post(.{ .accounts = .paste_replayed });
    try std.testing.expectError(error.Closed, rig.app.queue.getOne(io));
}

fn postBlockedMail(rig: *Rig) void {
    rig.delivery_thread.store(std.Thread.getCurrentId(), .release);
    defer rig.delivery_thread.store(0, .release);
    const mailbox: application.Mailbox = .{ .ptr = &rig.app, .vtable = &mailbox_vtable };
    mailbox.post(.{ .session = .committed });
}

const failed_reply: providers.testing.FakeTransport.Reply = .{
    .status = .internal_server_error,
    .body = "{\"error\":{\"message\":\"down\"}}",
};

test "a failed turn or retry offers a retry that Esc dismisses and Ctrl+N sends with the draft" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            failed_reply,
            failed_reply,
            failed_reply,
            failed_reply,
            failed_reply,
            failed_reply,
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .text = retry_caption_row }, .{ .activity = false } });
    try rig.keys("draft\x1b");
    try rig.waitFor(&.{ .{ .absent = retry_caption_row }, .{ .editor = "draft" } });
    try rig.keys("\x03second\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "second", overloaded_event } },
        .{ .text = retry_caption_row },
        .{ .activity = false },
    });
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);

    try rig.keys("draft\x0e");
    try rig.waitFor(&.{
        .{ .rows = &.{ "second", overloaded_event, resent_event, overloaded_event } },
        .{ .text = retry_caption_row },
        .{ .activity = false },
        .{ .editor = "draft" },
    });
    try std.testing.expectEqual(@as(usize, 6), rig.transport.requests.items.len);
    try rig.keys("\x0e");
    try rig.waitFor(&.{
        .{ .rows = &.{ resent_event, resent_event, "done" } },
        .{ .absent = retry_caption_row },
        .{ .activity = false },
        .{ .editor = "draft" },
    });
    try std.testing.expectEqual(@as(usize, 7), rig.transport.requests.items.len);
}

test "Ctrl+N removes a canceled turn, keeps the later events, and returns its line to the editor" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .stall = &stall },
        .{ .body = providers.testing.reply_stream },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("fix it\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{ .{ .text = removal_caption_row }, .{ .activity = false } });
    try rig.keys("/effort\r");
    try rig.waitFor(&.{.{ .text = effort_picker }});
    try rig.keys("\x1b[A\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "fix it", canceled_turn_event, "Drinky set the effort level to " } },
        .{ .text = removal_caption_row },
    });

    try rig.keys("\x0e");
    try rig.waitFor(&.{
        .{ .absent = removal_caption_row },
        .{ .absent = canceled_turn_event },
        .{ .text = "Drinky set the effort level to " },
        .{ .editor = "fix it" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "Drinky set the effort level to ", "fix it", "done" } },
        .{ .activity = false },
    });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rig.lastRequest(), "fix it"));
}

test "Ctrl+N warns before it removes a mutating canceled turn, and returns each joined message" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = application.testing.write_call_stream, .hold = &hold },
        .{ .stall = &stall },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);

    try rig.keys("fix it\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("also\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    hold.released.set(std.testing.io);
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{ .{ .rows = &.{ "fix it", "also" } }, .{ .absent = "Waiting message" } });
    try rig.keys("later\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .text = removal_caption_row },
        .{ .activity = false },
        .{ .editor = "later" },
    });
    try rig.keys("\x0e");
    try rig.waitFor(&.{.{ .status = removal_warning }});
    try rig.keys("\nx\x0e");
    try rig.waitFor(&.{
        .{ .status = removal_warning },
        .{ .editor = "later\nx" },
        .{ .text = canceled_turn_event },
    });
    try rig.keys("\x0e");
    try rig.waitFor(&.{
        .{ .absent = canceled_turn_event },
        .{ .absent = removal_caption_row },
        .{ .editor = "fix it\nalso\nlater\nx" },
    });
}

test "a canceled retry offers no removal, and a new turn and /new drop the offer" {
    var stalls: [3]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    const replies = [_]providers.testing.FakeTransport.Reply{
        failed_reply,
        failed_reply,
        .{ .stall = &stalls[0] },
        .{ .stall = &stalls[1] },
        .{ .body = providers.testing.reply_stream },
        .{ .stall = &stalls[2] },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("first\r");
    try rig.waitFor(&.{ .{ .text = retry_caption_row }, .{ .activity = false } });
    try rig.keys("\x0e");
    try stalls[0].reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .rows = &.{ resent_event, canceled_turn_event } },
        .{ .activity = false },
        .{ .absent = removal_caption_row },
        .{ .absent = retry_caption_row },
    });

    try rig.keys("second\r");
    try stalls[1].reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .rows = &.{ "second", canceled_turn_event } },
        .{ .text = removal_caption_row },
    });
    try rig.keys("third\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "third", "done" } },
        .{ .activity = false },
        .{ .absent = removal_caption_row },
    });

    try rig.keys("fourth\r");
    try stalls[2].reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .rows = &.{ "fourth", canceled_turn_event } },
        .{ .text = removal_caption_row },
    });
    try rig.keys("/new\r");
    try rig.waitFor(&.{ .{ .absent = "fourth" }, .{ .absent = removal_caption_row } });
}

test "Ctrl+N returns the command line of a canceled skill turn" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{.{ .stall = &stall }};
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{
            ".agents/skills/demo/SKILL.md",
            "---\nname: demo\ndescription: Demo.\n---\nBody.\n",
        }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("/skill:demo apply it\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{ .{ .text = removal_caption_row }, .{ .activity = false } });
    try rig.keys("\x0e");
    try rig.waitFor(&.{
        .{ .absent = canceled_turn_event },
        .{ .absent = removal_caption_row },
        .{ .editor = "/skill:demo apply it" },
    });
}

const rewind_picker = "Prompt · ↑/↓";
const effort_event = "Drinky set the effort level to ";

test "/rewind returns the chosen prompt to the editor and drops its turn and every later turn" {
    const replies: [4]providers.testing.FakeTransport.Reply =
        @splat(.{ .body = providers.testing.reply_stream });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("first\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "first", "done" } }, .{ .activity = false } });
    try rig.keys("second\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "first", "second", "done" } }, .{ .activity = false } });
    try rig.keys("/effort\r");
    try rig.waitFor(&.{.{ .text = effort_picker }});
    try rig.keys("\x1b[A\r");
    try rig.waitFor(&.{.{ .text = effort_event }});
    try rig.keys("third\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "second", "done", effort_event, "third", "done" } },
        .{ .activity = false },
    });

    try rig.keys("/rewind\r");
    try rig.waitFor(&.{
        .{ .text = rewind_picker },
        .{ .rows = &.{ "   first", "   second", " > third" } },
    });
    try rig.keys("\x1b[A\r");
    try rig.waitFor(&.{
        .{ .absent = rewind_picker },
        .{ .absent = "third" },
        .{ .rows = &.{ "first", "done", effort_event } },
        .{ .editor = "second" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "first", "done", effort_event, "second", "done" } },
        .{ .activity = false },
    });
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);
    try expectRequested(&rig, "\"text\":\"first\"");
    const request = rig.lastRequest();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, request, "\"text\":\"second\""));
    try std.testing.expect(std.mem.find(u8, request, "\"text\":\"third\"") == null);
}

test "/rewind warns before it drops a turn that ran a mutating tool" {
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = application.testing.write_call_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("fix it\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "fix it", "done" } }, .{ .activity = false } });
    try rig.keys("next\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "fix it", "next", "done" } }, .{ .activity = false } });

    try rig.keys("/rewind\r");
    try rig.waitFor(&.{.{ .text = rewind_picker }});
    try rig.keys("\x1b[A\r");
    try rig.waitFor(&.{ .{ .status = rewind_warning }, .{ .line = " > fix it" } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .absent = rewind_picker },
        .{ .status = "You canceled the prompt selection." },
        .{ .rows = &.{ "fix it", "next", "done" } },
    });

    try rig.keys("/rewind\r");
    try rig.waitFor(&.{.{ .text = rewind_picker }});
    try rig.keys("\x1b[A\r");
    try rig.waitFor(&.{ .{ .status = rewind_warning }, .{ .line = " > fix it" } });
    try rig.keys("\x1b[B\x1b[A");
    try rig.waitFor(&.{ .{ .absent = rewind_warning }, .{ .line = " > fix it" } });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .status = rewind_warning }, .{ .text = rewind_picker } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = rewind_picker },
        .{ .absent = "next" },
        .{ .editor = "fix it" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "fix it", "done" } }, .{ .activity = false } });
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);
    try expectRequested(&rig, "\"text\":\"fix it\"");
    try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "\"text\":\"next\"") == null);
}

test "a signed-out submit and a submit without a model are refused with a notice" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{.{ .status = "You canceled the sign-in selection." }});
    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .status = "Sign in with /login before you send a message." },
        .{ .editor = "hello" },
    });

    var keyed: Rig = undefined;
    try keyed.init(&.{ .keys = &.{.{ "openai-api-key", "sk-openai" }} });
    defer keyed.deinit();
    try keyed.waitFor(&.{.{ .status = "Model: openai-api-key/none" }});
    try keyed.keys("hello\r");
    try keyed.waitFor(&.{
        .{ .status = "Select a model with /model before you send a message." },
        .{ .editor = "hello" },
    });
}

const effort_picker = "Effort · ↑/↓";

test "a slash command opens its picker, a pick applies, and Esc leaves with a notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("/effort\r");
    try rig.waitFor(&.{.{ .text = effort_picker }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .absent = effort_picker },
        .{ .status = "You canceled the effort selection." },
    });

    try rig.keys("/effort\r");
    try rig.waitFor(&.{ .{ .text = effort_picker }, .{ .text = " > xhigh" } });
    try rig.keys(core.text.repeat("\x1b[A", 3) ++ "\x1b[B" ++ "\x1b[A");
    try rig.waitFor(&.{.{ .text = " > low" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = effort_picker },
        .{ .status = "Effort: low" },
        .{ .text = "Drinky set the effort level to low." },
    });
    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "hello", "done" } }, .{ .activity = false } });
    try expectRequested(&rig, "\"effort\":\"low\"");
}

test "an idle screen repaints each minute and hides the cache rate when its reading expires" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .status = "Cache: 0%" },
    });
    const wakes = @divExact(reference.reading_age_ms_max, idle_wake_ms_max);
    for (1..wakes + 1) |wake| {
        const painted = rig.device.frameCount();
        try rig.advanceToWake();
        try rig.device.waitFrame(painted);
        const shown = try rig.seesAll(&.{.{ .status = "Cache: 0%" }});
        try std.testing.expectEqual(wake < wakes, shown);
    }
    try rig.expectSees(&.{.{ .status = "Context: " }});
}

test "a reading that expires while a draft waits for its save leaves the idle screen" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
        .config = application.testing.config_resume,
        .saving = .new,
    });
    defer rig.deinit();
    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .status = "Cache: 0%" },
    });
    for (1..@divExact(reference.reading_age_ms_max, idle_wake_ms_max)) |_| {
        const painted = rig.device.frameCount();
        try rig.advanceToWake();
        try rig.device.waitFrame(painted);
    }
    const expiry_ms = try rig.waitWake();
    rig.advanceTo(expiry_ms - @divExact(draft_delay_ms, 2));
    try rig.keys("x");
    try rig.waitFor(&.{ .{ .editor = "x" }, .{ .status = "Cache: 0%" } });
    var painted = rig.device.frameCount();
    rig.advanceTo(expiry_ms + draft_delay_ms);
    for (0..Rig.change_frames_max) |_| {
        rig.device.waitFrame(painted) catch |err| switch (err) {
            error.TestDeviceTimeout => break,
            error.TestDeviceStopped => return err,
        };
        painted = rig.device.frameCount();
        if (try rig.seesAll(&.{ .{ .absent = "Cache:" }, .{ .editor = "x" } })) break;
    }
    try rig.expectSees(&.{ .{ .absent = "Cache:" }, .{ .editor = "x" } });
}

test "a tick of a timer that no longer runs does not hold back the next repaint" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .status = "Cache: 0%" },
    });
    _ = try rig.waitWake();
    errdefer rig.clock.advance(reference.reading_age_ms_max);
    try rig.app.queue.putOne(rig.clock.io(), .{ .tick = 0 });
    try rig.keys("next");
    try rig.waitFor(&.{.{ .editor = "next" }});
}

test "an information notice of the terminal or the controller hides after five seconds" {
    const cases = [_]struct { key: []const u8, notice: []const u8 }{
        .{ .key = "\x1b", .notice = "You canceled the effort selection." },
        .{ .key = "\r", .notice = "The effort level is already xhigh." },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("/effort\r");
        try rig.waitFor(&.{.{ .text = effort_picker }});
        try rig.keys(case.key);
        try rig.waitFor(&.{.{ .status = case.notice }});
        const shown_ms = std.Io.Timestamp.now(rig.clock.io(), .awake).toMilliseconds();
        const expiry_ms = try rig.waitWake();
        try std.testing.expectEqual(shown_ms + reference.information_age_ms_max, expiry_ms);
        const painted = rig.device.frameCount();
        rig.advanceTo(expiry_ms);
        try rig.device.waitFrame(painted);
        try rig.expectSees(&.{ .{ .absent = case.notice }, .{ .status = "Effort: xhigh" } });
        try rig.keys("\x04");
        try rig.finish();
        try std.testing.expect(rig.app.controller.state().notice == null);
    }
}

const sleep_call_stream =
    "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\"," ++
    "\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_1\"," ++
    "\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 600\\\"}\"}}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";

test "the caption offers a stop of a long command, and Ctrl+K stops only the command" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = sleep_call_stream },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    try rig.keys("check\r");
    try rig.waitFor(&.{.{ .text = "Work: agent runs bash $ sleep" }});
    try rig.keys("Also.\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " ++ waiting_controls }});
    rig.clock.advance(reference.command_caption_delay_ms - Rig.frame_interval_ms);
    const title = "Waiting message · " ++ command_prefix ++ "sleep · Time: ";
    try rig.waitFor(&.{.{ .text = title }});
    try rig.expectSees(&.{.{ .text = " · " ++ command_waiting_controls }});
    try rig.device.resize(.{ .columns = 48, .rows = 30 });
    try rig.waitFor(&.{ .{ .line = command_waiting_controls }, .{ .text = title } });
    try rig.keys("\x0b");
    try rig.waitFor(&.{
        .{ .text = "done" },
        .{ .activity = false },
        .{ .absent = command_prefix },
    });
    try expectRequested(&rig, "The user stopped the command after ");
    try expectRequested(&rig, "Also.");
}

test "a command title names the main command, its time, and the rounded-up time to its limit" {
    const timing: application.ToolProgress.Timing = .{
        .started_ms = 1_000,
        .deadline_ms = 121_000,
    };
    const cases = [_]struct { text: []const u8, now_ms: i64, expected: []const u8 }{
        .{
            .text = "cd lib && zig build test --summary all",
            .now_ms = 43_400,
            .expected = "Command: zig build test · Time: 42s · Timeout: 1m 18s",
        },
        .{
            .text = "cd lib",
            .now_ms = 6_000,
            .expected = "Command: bash · Time: 5s · Timeout: 1m 55s",
        },
        .{
            .text = "sleep 600",
            .now_ms = 120_001,
            .expected = "Command: sleep · Time: 1m 59s · Timeout: 1s",
        },
        .{
            .text = "sleep 600",
            .now_ms = 125_000,
            .expected = "Command: sleep · Time: 2m 4s · Timeout: 0s",
        },
    };
    for (cases) |case| {
        var buffer: [command_title_bytes_max]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeCommandTitle(&writer, &.{ .text = case.text, .timing = timing }, case.now_ms);
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "a picker turns on mouse reports, rotates on a wheel step, and ends the reports on Esc" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .mouse_report = false }});

    try rig.keys("/effort\r");
    try rig.waitFor(&.{ .{ .mouse_report = true }, .{ .text = " > xhigh" } });
    try rig.keys("\x1b[<64;1;1M\x1b[<0;1;1M\x1b[<64;1;1M");
    try rig.waitFor(&.{.{ .rows = &.{ "   xhigh", "   max", "   low", " > medium", "   high" } }});
    try rig.keys("\x1b[<65;1;1M");
    try rig.waitFor(&.{.{ .rows = &.{ "   max", "   low", "   medium", " > high", "   xhigh" } }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .mouse_report = false }, .{ .absent = effort_picker } });
}

test "a wheel step after the picker closes keeps the notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/effort\r");
    try rig.waitFor(&.{.{ .text = effort_picker }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .status = "You canceled the effort selection." }});
    _ = try rig.waitWake();

    try rig.keyFrame("\x1b[<64;1;1M\x1b[<65;1;1M");
    try rig.expectSees(&.{.{ .status = "You canceled the effort selection." }});
}

test "a pending callback submission cancels the active sign-in" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.startLoginOf(accounts.testing.anthropic_plan);
    try rig.keys("not a callback\r\x04");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-plan." },
        .{ .editor = "not a callback" },
    });
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
}

test "a lone Esc waits 50 ms and repaints without a resize" {
    for ([_]i64{ 49, 50 }) |elapsed_ms| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("/effort\r");
        try rig.waitFor(&.{.{ .text = effort_picker }});
        try rig.keyFrame("\x00");

        rig.clock.advance(@intCast(4 * Rig.frame_interval_ms - elapsed_ms));
        const started_ms = std.Io.Timestamp.now(rig.clock.io(), .awake).toMilliseconds();
        var slept = rig.clock.sleepCount();
        try rig.keys("\x1b");
        var deadline_ms = try rig.clock.waitSleep(slept);
        for (0..3) |_| {
            slept = rig.clock.sleepCount();
            rig.advanceTo(deadline_ms);
            deadline_ms = try rig.clock.waitSleep(slept);
            try rig.expectSees(&.{.{ .text = effort_picker }});
        }
        try std.testing.expectEqual(elapsed_ms, deadline_ms - started_ms);

        slept = rig.clock.sleepCount();
        const painted = rig.device.frameCount();
        rig.advanceTo(deadline_ms);
        if (elapsed_ms == 49) {
            deadline_ms = try rig.clock.waitSleep(slept);
            try rig.expectSees(&.{.{ .text = effort_picker }});
            rig.advanceTo(deadline_ms);
        }
        try rig.device.waitFrame(painted);
        try rig.waitFor(&.{
            .{ .absent = effort_picker },
            .{ .status = "You canceled the effort selection." },
        });
    }
}

test "an arrow sequence split within the Esc delay stays one key" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/effort\r");
    try rig.waitFor(&.{ .{ .text = effort_picker }, .{ .text = " > xhigh" } });
    try rig.keyFrame("\x00");

    var slept = rig.clock.sleepCount();
    try rig.keys("\x1b");
    var deadline_ms = try rig.clock.waitSleep(slept);
    slept = rig.clock.sleepCount();
    const painted = rig.device.frameCount();
    rig.advanceTo(deadline_ms);
    try rig.device.waitFrame(painted);
    deadline_ms = try rig.clock.waitSleep(slept);
    try rig.expectSees(&.{ .{ .text = effort_picker }, .{ .text = " > xhigh" } });

    const moved = rig.device.frameCount();
    try rig.keys("[A");
    rig.advanceTo(deadline_ms);
    try rig.device.waitFrame(moved);
    try rig.expectSees(&.{ .{ .text = effort_picker }, .{ .text = " > high" } });
    rig.clock.advance(50);
    try rig.keyFrame("\x00");
    try rig.expectSees(&.{ .{ .text = effort_picker }, .{ .text = " > high" } });
}

test "Ctrl+C and Ctrl+D in a picker end its command with its notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    for ([_][]const u8{ "\x03", "\x04" }) |exit_key| {
        try rig.keys("/effort\r");
        try rig.waitFor(&.{.{ .text = effort_picker }});
        try rig.keys(exit_key);
        try rig.waitFor(&.{
            .{ .absent = effort_picker },
            .{ .status = "You canceled the effort selection." },
        });
    }
    try rig.keys("x");
    try rig.waitFor(&.{.{ .editor = "x" }});
}

const refusal_offer = "Enter: Send as a message";

test "a refused command line reaches the model on the next Enter" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("/nope\r");
    try rig.waitFor(&.{
        .{ .status = refusal_offer ++ " · Drinky does not recognize the command" },
        .{ .editor = "/nope" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "/nope", "done" } }, .{ .activity = false } });
    try expectRequested(&rig, "\"text\":\"/nope\"");
}

test "a dismissed command confirmation stays absent after a terminal snapshot" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "key" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    try rig.keys("x");
    try rig.waitFor(&.{ .{ .editor = "/nopex" }, .{ .absent = refusal_offer } });
    try rig.keys("\x03\x04");
    try rig.finish();
    _ = rig.app.controller.submit(&.snapshot);
    try rig.app.screen.paint(rig.device.window, .{ .awake_ms = 0, .boot_ms = 0 }, &null);
    try rig.expectSees(&.{.{ .absent = refusal_offer }});
}

test "a command that its state refuses keeps its line" {
    const cases = [_]struct { line: []const u8, refusal: []const u8 }{
        .{ .line = "/model", .refusal = "Sign in to an account" },
        .{ .line = "/logout", .refusal = "No accounts are signed in." },
        .{ .line = "/skill", .refusal = "Drinky found no skill." },
        .{ .line = "/rewind", .refusal = "No prompts are in the conversation." },
    };
    for (&cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{});
        defer rig.deinit();
        try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
        try rig.keys("\x03");
        try rig.waitFor(&.{.{ .status = "You canceled the sign-in selection." }});
        try rig.keys(case.line);
        try rig.keys("\r");
        try rig.waitFor(&.{ .{ .status = case.refusal }, .{ .editor = case.line } });
    }
}

test "/new clears the conversation, and the next request starts fresh" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("first\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "first", "done" } },
        .{ .activity = false },
        .{ .status = "(12/400k)" },
    });

    try rig.keys("/new\r");
    try rig.waitFor(&.{
        .{ .absent = "first" },
        .{ .absent = "done" },
        .{ .text = "/help: Commands" },
        .{ .status = "(0/400k)" },
    });
    try rig.keys("/rewind\r");
    try rig.waitFor(&.{
        .{ .status = "No prompts are in the conversation." },
        .{ .editor = "/rewind" },
    });

    try rig.keys("\x03second\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "second", "done" } }, .{ .activity = false } });
    try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "\"text\":\"first\"") == null);
    try expectRequested(&rig, "\"text\":\"second\"");
}

test "startup verbosity selects thinking text or summaries at the terminal boundary" {
    const body = "data: {\"type\":\"response.reasoning_summary_text.delta\"," ++
        "\"item_id\":\"rs_1\",\"summary_index\":0,\"delta\":\"visible thinking\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"item\":" ++
        "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"summary\":[{\"type\":\"summary_text\"," ++
        "\"text\":\"visible thinking\"}],\"encrypted_content\":\"proof\"}}\n\n" ++
        providers.testing.reply_stream;
    const cases = [_]struct { config: []const u8, verbose: bool }{
        .{ .config = "{\"interface\":{\"animation\":\"orbit\"}}", .verbose = false },
        .{
            .config = "{\"interface\":{\"verbose\":true,\"animation\":\"orbit\"}}",
            .verbose = true,
        },
        .{
            .config = "{\"interface\":{\"verbose\":false,\"animation\":\"orbit\"}}",
            .verbose = false,
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .config = case.config,
            .replies = &.{.{ .body = body }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("hello\r");
        const shown = if (case.verbose) "visible thinking" else "Work: complete";
        const hidden = if (case.verbose) "Work: " else "visible thinking";
        try rig.waitFor(&.{
            .{ .rows = &.{ "hello", shown, "done" } },
            .{ .absent = hidden },
            .{ .activity = false },
        });
        try rig.keys("/verbose\r");
        try rig.waitFor(&.{
            .{ .rows = &.{ "hello", hidden, "done" } },
            .{ .absent = shown },
            .{ .editor = "" },
            .{ .activity = false },
        });
        try rig.keys("/rewind\r");
        try rig.waitFor(&.{.{ .text = rewind_picker }});
        try rig.keys("\r");
        try rig.waitFor(&.{
            .{ .absent = "visible thinking" },
            .{ .absent = "Work: " },
            .{ .absent = "done" },
            .{ .editor = "hello" },
        });
        try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
    }
}

test "verbose uses the startup config and toggles during a turn without sending a message" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"interface\":{\"verbose\":false,\"animation\":\"orbit\"}}",
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("/verbose\r");
    try rig.waitFor(&.{ .{ .status = "Verbose output is on." }, .{ .editor = "" } });
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("/verbose\r");
    try rig.waitFor(&.{
        .{ .status = "Verbose output is off." },
        .{ .editor = "" },
        .{ .activity = true },
    });
    try rig.keys("/verbose\r");
    try rig.waitFor(&.{
        .{ .status = "Verbose output is on." },
        .{ .editor = "" },
        .{ .activity = true },
    });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .rows = &.{ "hello", "done" } }, .{ .activity = false } });
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
    try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "\"text\":\"/verbose\"") == null);
    const configured = try rig.tmp.dir.readFileAlloc(
        rig.clock.io(),
        ".drinky/config.json",
        std.testing.allocator,
        .limited(4096),
    );
    defer std.testing.allocator.free(configured);
    try std.testing.expectEqualStrings(
        "{\"interface\":{\"verbose\":false,\"animation\":\"orbit\"}}",
        configured,
    );
}

test "command lines during a turn get a notice, and a second Enter sends a refused line" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("/verbose extra\r");
    try rig.waitFor(&.{
        .{ .status = "The command /verbose takes no argument." },
        .{ .editor = "/verbose extra" },
        .{ .activity = true },
    });
    try rig.keys("\x03/model\r");
    try rig.waitFor(&.{
        .{ .status = "The command /model cannot run while a turn runs." },
        .{ .editor = "/model" },
        .{ .activity = true },
    });
    try rig.keys("\x03/\r");
    try rig.waitFor(&.{
        .{ .status = "Commands during a turn: /mcp, /verbose." },
        .{ .editor = "/" },
        .{ .activity = true },
    });
    try rig.keys("\x03/nope\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = "Waiting message · " }, .{ .editor = "" } });
}

test "a waiting message returns on Ctrl+N or at the turn end, and Ctrl+D with the draft warns" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = providers.testing.reply_stream, .hold = &hold },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("more\r");
    try rig.waitFor(&.{
        .{ .text = "Waiting message · " ++ waiting_controls },
        .{ .editor = "" },
        .{ .activity = true },
    });
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .absent = "Waiting message" }, .{ .editor = "more" } });
    try rig.keys("\ragain\r");
    try rig.waitFor(&.{
        .{ .text = "Waiting messages: 2 · " ++ waiting_controls },
        .{ .editor = "" },
    });
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .absent = "Waiting message" },
        .{ .editor = "more\nagain\ndraft" },
    });
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);

    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = "Press Ctrl+D again to quit. The quit discards the draft." }});
    try rig.keys("\x04");
    try rig.finish();
}

const quit_warning = "Press Ctrl+D again to quit.";

test "a Ctrl+D that ends a turn or closes a page warns before the next Ctrl+D quits" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = providers.testing.reply_stream, .hold = &hold },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("\x04x");
    try rig.waitFor(&.{ .{ .editor = "x" }, .{ .activity = true } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .activity = false }, .{ .editor = "x" } });
    try rig.keys("\x7f");
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = quit_warning }});
    try rig.keys("\x03");

    try rig.keys("/system\r");
    try rig.waitFor(&.{.{ .alternate_screen = true }});
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .alternate_screen = false }});
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = quit_warning }});
    try rig.keys("\x04");
    try rig.finish();
}

test "a notice that replaces the send offer of a refused command line withdraws the offer" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = "Press Ctrl+D again to quit." }});
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "/nope", "done" } }, .{ .activity = false } });
    try expectRequested(&rig, "\"text\":\"/nope\"");
}

const authorization_lead = "Open this URL to authorize the sign-in to ";
const denied_login_event = "The provider did not authorize Drinky. Start the sign-in again.";
const anthropic_plan_caption = "Sign in: anthropic-plan · ";

fn urlParameter(url: []const u8, comptime name: []const u8) ![]const u8 {
    const start = (std.mem.find(u8, url, "&" ++ name ++ "=") orelse
        return error.TestExpectedParameter) + name.len + 2;
    const end = std.mem.findScalarPos(u8, url, start, '&') orelse url.len;
    return url[start..end];
}

test "a sign-in shows its URL, and a pasted callback line reaches its listener" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();

    try rig.startLoginOf(anthropic_plan);
    try rig.waitFor(&.{.{ .rows = &.{
        "ℹ Open this URL to authorize the sign-in to anthropic-plan:",
        "https://claude.ai/oauth/authorize?",
        "paste the callback URL from its address bar and press Enter.",
    } }});

    const wrong_line = "http://localhost:53692/callback?error=access_denied&state=unknown";
    try rig.keys(wrong_line);
    try rig.waitFor(&.{.{ .editor = wrong_line }});
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .text = anthropic_plan_caption } });

    const url = try rig.authorizationUrl();
    defer std.testing.allocator.free(url);
    const line = try std.testing.allocator.print(
        "http://localhost:53692/callback?error=access_denied&state={s}\r",
        .{try urlParameter(url, "state")},
    );
    defer std.testing.allocator.free(line);
    try rig.keys(line);
    try rig.waitFor(&.{
        .{ .text = denied_login_event },
        .{ .absent = anthropic_plan_caption },
        .{ .editor = "" },
    });
}

test "a sign-in with a callback path takes a pasted line of that path alone" {
    const openrouter_login = accounts.Account.index("openrouter-api").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();

    try rig.startLoginOf(openrouter_login);
    try rig.waitFor(&.{.{ .rows = &.{
        "ℹ Open this URL to authorize the sign-in to openrouter-api:",
        "https://openrouter.ai/auth?callback_url=",
    } }});
    const url = try rig.authorizationUrl();
    defer std.testing.allocator.free(url);
    const encoded_prefix = "localhost%3A53694%2F";
    const path_start = std.mem.find(u8, url, encoded_prefix).? + encoded_prefix.len;
    const after_prefix = url[path_start..];
    const hex_end = std.mem.findNone(u8, after_prefix, "0123456789abcdef") orelse
        after_prefix.len;
    const callback_hex = after_prefix[0..hex_end];

    try rig.keys("http://localhost:53694/elsewhere?error=access_denied\r");
    try rig.waitFor(&.{
        .{ .status = "The line is not the callback URL for the sign-in to openrouter-api." },
        .{ .text = "Sign in: openrouter-api · " },
    });

    const line = try std.testing.allocator.print(
        "\x03http://localhost:53694/{s}?error=access_denied\r",
        .{callback_hex},
    );
    defer std.testing.allocator.free(line);
    try rig.keys(line);
    try rig.waitFor(&.{
        .{ .text = denied_login_event },
        .{ .absent = "Sign in: openrouter-api · " },
    });
}

test "a completed sign-in reports a memory-only save and opens the model step" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{
        .replies = &.{.{
            .body = "{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expires_in\":3600}",
        }},
        .window = .{ .columns = 400, .rows = 40 },
    });
    defer rig.deinit();
    var blocked = try rig.tmp.dir.createDirPathOpen(std.testing.io, ".drinky/auth.json", .{});
    blocked.close(std.testing.io);

    try rig.startLoginOf(anthropic_plan);
    const url = try rig.authorizationUrl();
    defer std.testing.allocator.free(url);
    const line = try std.testing.allocator.print(
        "http://localhost:53692/callback?code=abc&state={s}\r",
        .{try urlParameter(url, "state")},
    );
    defer std.testing.allocator.free(line);
    try rig.keys(line);
    try rig.waitFor(&.{
        .{ .text = "Drinky signed in to anthropic-plan." },
        .{ .text = "Drinky could not save the credentials for anthropic-plan to " },
        .{ .text = "The sign-in stays active until Drinky exits." },
        .{ .text = "Model: anthropic-plan · ↑/↓" },
    });
}

test "a paste after the listener closed clears the editor with a notice" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    rig.loopback.refuses = true;

    try rig.startLoginOf(anthropic_plan);
    try rig.keys("http://localhost:53692/callback?code=abc&state=any\r");
    try rig.waitFor(&.{
        .{ .status = "Drinky already received the response for the sign-in to anthropic-plan." },
        .{ .editor = "" },
        .{ .text = anthropic_plan_caption },
    });
}

test "an edit after a pasted callback keeps the draft when the callback arrives" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    rig.loopback.refuses = true;

    try rig.startLoginOf(anthropic_plan);
    const callback = "http://localhost:53692/callback?code=abc&state=any";
    try rig.keys(callback ++ "\rx");
    try rig.waitFor(&.{
        .{ .status = "Drinky already received the response for the sign-in to anthropic-plan." },
        .{ .editor = callback ++ "x" },
    });
}

test "Esc with a draft warns before it cancels the turn, and Ctrl+D cancels at once" {
    var stalls: [2]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .stall = &stalls[0] },
        .{ .stall = &stalls[1] },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try stalls[0].reached.wait(std.testing.io);
    try rig.keys("draft\x1b");
    try rig.waitFor(&.{
        .{ .status = turn_cancel_notice },
        .{ .editor = "draft" },
        .{ .activity = true },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", canceled_turn_event } },
        .{ .activity = false },
        .{ .editor = "draft" },
    });
    try std.testing.expect(stalls[0].canceled);

    try rig.keys("\r");
    try stalls[1].reached.wait(std.testing.io);
    try rig.keys("more\x04");
    try rig.waitFor(&.{
        .{ .rows = &.{ "draft", canceled_turn_event } },
        .{ .activity = false },
        .{ .editor = "more" },
    });
    try std.testing.expect(stalls[1].canceled);
}

test "Esc in a turn clears another notice first, and Ctrl+C clears a draft before it cancels" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{.{ .stall = &stall }};
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .status = "Model: openai-api-key/" }, .{ .activity = true } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .status = turn_cancel_notice }});
    try rig.keys("x\x1b");
    try rig.waitFor(&.{ .{ .status = turn_cancel_notice }, .{ .editor = "/nopex" } });

    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .activity = true } });
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .text = canceled_turn_event }, .{ .activity = false } });
    try std.testing.expect(stall.canceled);
}

test "a cancel returns the waiting message, and Ctrl+N warns first right after that end" {
    var stalls = [_]providers.testing.FakeTransport.Stall{
        .{ .io = std.testing.io },
        .{ .io = std.testing.io },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{ .{ .stall = &stalls[0] }, .{ .stall = &stalls[1] } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try stalls[0].reached.wait(std.testing.io);
    try rig.keys("more\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = canceled_turn_event },
        .{ .text = removal_caption_row },
        .{ .editor = "more" },
        .{ .activity = false },
    });
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .status = removal_warning }, .{ .editor = "more" } });
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .absent = canceled_turn_event }, .{ .editor = "hello\nmore" } });

    try rig.keys("\r");
    try stalls[1].reached.wait(std.testing.io);
    try rig.keys("next\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .text = removal_caption_row }, .{ .editor = "next" } });
    rig.clock.advance(reference.repeat_window_ms);
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .absent = canceled_turn_event }, .{ .editor = "hello\nmore\nnext" } });
}

test "Ctrl+N warns before it retries a failed turn right after the waiting caption closes" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .status = failed_reply.status, .body = failed_reply.body, .hold = &hold },
            failed_reply,
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);

    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("more\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{
        .{ .text = retry_caption_row },
        .{ .editor = "more" },
        .{ .activity = false },
    });
    try rig.keys("\x0e");
    try rig.waitFor(&.{
        .{ .status = "Press Ctrl+N again to try the turn again." },
        .{ .text = retry_caption_row },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false }, .{ .editor = "more" } });
    try std.testing.expectEqual(@as(usize, 3), rig.transport.requests.items.len);
}

test "Ctrl+C warns before it clears messages that a cancel or the turn end just returned" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .stall = &stall },
            .{ .body = providers.testing.reply_stream, .hold = &hold },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    const clear_warning = "Press Ctrl+C again to clear the editor.";

    try rig.keys("hello\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("more\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "more" }, .{ .activity = false } });
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .status = clear_warning }, .{ .editor = "more" } });
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .activity = false } });

    try rig.keys("again\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("later\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .activity = false }, .{ .editor = "later" } });
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .status = clear_warning }, .{ .editor = "later" } });
}

test "Esc and Ctrl+D cancel a sign-in and keep the draft" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    for ([_][]const u8{ "\x1b", "\x04" }) |exit_key| {
        var rig: Rig = undefined;
        try rig.init(&.{});
        defer rig.deinit();
        try rig.startLoginOf(anthropic_plan);
        try rig.keys("draft");
        try rig.keys(exit_key);
        try rig.waitFor(&.{
            .{ .text = "You canceled the sign-in to anthropic-plan." },
            .{ .absent = anthropic_plan_caption },
            .{ .editor = "draft" },
        });
    }
}

test "Ctrl+C in a sign-in clears the draft first and cancels at an empty editor" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.startLoginOf(anthropic_plan);
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .text = anthropic_plan_caption } });
    try rig.keys("\x03");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-plan." },
        .{ .absent = anthropic_plan_caption },
    });
}

test "exit keys during a slow cancel cannot block the end of the turn" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = providers.testing.reply_stream, .hold = &hold },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys(core.text.repeat("\x04", 65) ++ "x");
    try rig.waitFor(&.{ .{ .editor = "x" }, .{ .activity = true } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .activity = false }, .{ .editor = "x" } });
}

const xai_key_caption = "Sign in: xai-api-key · Enter: Save key · Esc: Cancel";

fn openXaiKeyStep(rig: *Rig) !void {
    try rig.keys("/login\r");
    try rig.waitFor(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .text = " > openai-api-key" } });
    try rig.keys("\x1b[B\x1b[B\r");
    try rig.waitFor(&.{ .{ .absent = "Sign in · ↑/↓" }, .{ .text = xai_key_caption } });
}

test "the login picker opens the key step with the saved key, and an unchanged key switches" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai-api-key", "sk-openai" }, .{ "xai-api-key", "xai" } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.waitFor(&.{.{ .editor = "xai" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
        .{ .status = "Model: xai-api-key/none" },
        .{ .text = "Drinky now uses xai-api-key. " ++
            "Fetch the model list of xai-api-key with /model." },
    });
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a sign-in to a server opens the model list of that server" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = "{\"data\":[{\"id\":\"qwen4\"}]}" }},
    });
    defer rig.deinit();
    try rig.keys("/login\r");
    try rig.waitFor(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .text = " > openai-api-key" } });
    const steps = accounts.testing.server_key - accounts.testing.openai_api_key;
    try rig.keys(core.text.repeat("\x1b[B", steps) ++ "\r");
    try rig.waitFor(&.{.{ .text = "Server: server-key · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "Sign in: server-key/llama" }});
    try rig.keys("none\r");
    try rig.waitFor(&.{
        .{ .text = "Model: server-key/llama · ↑/↓" },
        .{ .text = "llama/qwen4" },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .text = "Server: server-key · ↑/↓" }});
}

test "a pick of the server account without servers names the key until a key press" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai-api-key", "sk-openai" }, .{ "server-key/llama", "none" } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/login\r");
    try rig.waitFor(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .text = " > openai-api-key" } });
    const steps = accounts.testing.server_key - accounts.testing.openai_api_key;
    try rig.keys(core.text.repeat("\x1b[B", steps) ++ "\r");
    const hint = "Set servers in ~/.drinky/config.json. Then run /new to use server-key.";
    try rig.waitFor(&.{
        .{ .absent = "Sign in · ↑/↓" },
        .{ .absent = "Sign in: server-key" },
        .{ .text = hint },
    });
    rig.clock.advance(reference.information_age_ms_max);
    const painted = rig.device.frameCount();
    try rig.device.resize(rig.device.window);
    rig.clock.advance(Rig.frame_interval_ms);
    try rig.device.waitFrame(painted);
    try rig.expectSees(&.{.{ .status = "⚠ " ++ hint }});
}

test "a pick of the server account lists its servers and opens the key step of the picked one" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai-api-key", "sk-openai" }, .{ "server-key/llama", "none" } },
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}," ++
            "\"mlx\":{\"base_url\":\"http://b/v1\"}}}",
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/login\r");
    try rig.waitFor(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .text = " > openai-api-key" } });
    const steps = accounts.testing.server_key - accounts.testing.openai_api_key;
    try rig.keys(core.text.repeat("\x1b[B", steps) ++ "\r");
    try rig.waitFor(&.{
        .{ .text = "Server: server-key · ↑/↓" },
        .{ .text = " > llama" },
        .{ .text = "Signed in" },
        .{ .text = "mlx" },
    });
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{ .{ .text = "Sign in: server-key/mlx" }, .{ .editor = "" } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .absent = "Sign in: server-key/mlx" },
        .{ .status = "You canceled the sign-in to server-key/mlx." },
    });
}

test "the key step keeps the draft aside and returns it when the step ends" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = accounts.testing.planStore("first"),
        .model = "gpt-5.6-sol",
        .model_accounts = &.{accounts.testing.openai_plan},
        .replies = &.{
            .{ .status = .unauthorized, .body = "{\"error\":{}}", .hold = &hold },
            .{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" },
        },
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.waitFor(&.{.{ .status = "Model: openai-plan/gpt-5.6-sol" }});
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("draft");
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys(core.text.repeat("\x1b[B", accounts.testing.xai_api_key) ++ "\r");
    try rig.waitFor(&.{ .{ .text = xai_key_caption }, .{ .editor = "" } });
    try rig.keys("xai\x1b");
    try rig.waitFor(&.{ .{ .absent = xai_key_caption }, .{ .editor = "draft" } });
}

test "the key step checks a new key, keeps a refused key, and closes on Esc" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{ .{ .stall = &stall }, .{ .status = .unauthorized } },
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = xai_key_caption }, .{ .editor = "" } });
    try rig.keys("xai-bad\r");
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .text = "Sign in: xai-api-key · Esc: Cancel" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .status = "You canceled the key check." },
        .{ .text = xai_key_caption },
        .{ .editor = "xai-bad" },
    });
    try std.testing.expect(stall.canceled);
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .status = "The provider rejected the key." },
        .{ .text = xai_key_caption },
        .{ .editor = "xai-bad" },
    });
    try rig.keys(" x\r");
    try rig.waitFor(&.{
        .{ .status = "Remove the spaces, tabs, and line breaks from the key." },
        .{ .editor = "xai-bad x" },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .status = "You canceled the sign-in to xai-api-key." },
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
    try testing.expectContains(rig.transport.requests.items[1], "Bearer xai-bad\n");
}

test "a checked key signs in and opens the model step" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"grok-4.6\"}]}" },
            .{ .body = "{\"data\":[{\"id\":\"x-ai/grok-4.6\",\"context_length\":1}]}" },
        },
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.keys("xai-new\r");
    try rig.waitFor(&.{
        .{ .absent = xai_key_caption },
        .{ .text = "Model: xai-api-key · ↑/↓" },
        .{ .text = "Drinky signed in to xai-api-key." },
    });
}

test "an empty key step warns first and then removes the saved key" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai-api-key", "sk-openai" }, .{ "xai-api-key", "xai" } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.waitFor(&.{.{ .editor = "xai" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .text = xai_key_caption } });
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .status = "Press Enter again to remove the saved key." }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = "Drinky signed out of xai-api-key." },
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
    });
    try std.testing.expect(!rig.app.controller.listAccounts()[accounts.testing.xai_api_key]
        .authenticated);
}

test "the start reports each dropped config value and each notice" {
    const rule = "{\"glob\":\"*.md\",\"skill\":\"docs\"}";
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"default_effort\":\"turbo\",\"bash\":{\"timeout_ms\":1}," ++
            "\"interface\":{\"window_pages\":0,\"gauge_percent_warning\":90," ++
            "\"gauge_percent_error\":10,\"animation\":\"bounce\"}," ++
            "\"session\":{\"retention_days\":0}," ++
            "\"user_instructions\":[{\"path\":\"missing.md\"}]," ++
            "\"required_skills\":[" ++ core.text.repeat(rule ++ ",", tools.SkillGuard.rules_max) ++
            rule ++ "]," ++
            "\"mystery\":1}",
        .files = &.{
            .{ ".agents/skills/broken/SKILL.md", "no front matter" },
            .{
                ".agents/skills/docs/SKILL.md",
                "---\nname: docs\ndescription: Docs.\n---\nBody.\n",
            },
        },
        .window = .{ .columns = 400, .rows = 60 },
    });
    defer rig.deinit();
    try rig.waitFor(&.{
        .{ .absent = "↑/↓: Move" },
        .{ .text = "Drinky ignored the configured default effort level \"turbo\" because Drinky " ++
            "does not know that level. Drinky uses the effort level \"xhigh\"." },
        .{ .text = "Drinky ignored the configured animation \"bounce\" because Drinky does not " ++
            "know that animation. Drinky uses the animation \"orbit\"." },
        .{ .text = "Drinky ignored the configured command timeout 1 because" },
        .{ .text = "Drinky ignored the configured window page count 0 because the count must " ++
            "be from 1 to 64. Drinky uses the default count of 8 pages." },
        .{ .text = "Drinky ignored the gauge shares 90 and 10." },
        .{ .text = "Drinky ignored the configured session retention of 0 days because the " ++
            "retention must be from 1 to 365 days. Drinky uses the default retention of 7 days." },
        .{ .text = "Drinky ignored the unknown config key \"mystery\" in " },
        .{ .text = "missing.md" },
        .{ .text = "because the YAML front matter is missing." },
        .{ .text = "Drinky used only the first 64 required skills in " },
    });

    var corrupt: Rig = undefined;
    try corrupt.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{ not json",
        .window = .{ .columns = 400, .rows = 40 },
    });
    defer corrupt.deinit();
    try corrupt.waitFor(&.{
        .{ .text = "Drinky could not read the config file " },
        .{ .text = "Drinky uses the default value of each key." },
    });
}

test "the start escapes a control character in an unknown config key" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"\\u001b[2J\":1}",
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "Drinky ignored the unknown config key \"\\x1b[2J\" in " }});
}

test "the start reports an unknown key and a skipped directory of the sandbox file" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{
            ".drinky/sandbox.json",
            "{\"writable_directories\":[\"cargo\"],\"mystery\":1}",
        }},
        .window = .{ .columns = 400, .rows = 40 },
    });
    defer rig.deinit();
    try rig.waitFor(&.{
        .{ .text = "Drinky ignored the unknown key \"mystery\" in the sandbox file " },
        .{ .text = "Drinky ignored the writable directory \"cargo\" in " },
        .{ .text = "because the path must start with / or ~/." },
    });
}

test "a start without an account opens the sign-in picker with a notice" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.waitFor(&.{
        .{ .text = "Sign in · ↑/↓" },
        .{ .status = "Select an account to sign in." },
    });
}

test "an exit key that closes a page drops the rest of its read" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai-api-key", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("/system\r");
    try rig.waitFor(&.{.{ .alternate_screen = true }});
    try rig.keys("\x04abc");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .editor = "" } });
    try rig.keys("abc");
    try rig.waitFor(&.{.{ .editor = "abc" }});
}

test "Ctrl+C clears the draft, and a second Ctrl+C at once quits" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai-api-key", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("\x03");
    try rig.finish();
}

const model_picker = "Model: openai-api-key · ↑/↓";

test "each exit ends a model fetch at its step, and an exit at the first step closes the picker" {
    var stalls: [3]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .stall = &stalls[0] },
            .{ .stall = &stalls[1] },
            .{ .stall = &stalls[2] },
        },
    });
    defer rig.deinit();

    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = model_picker }});
    for ([_][]const u8{ "\x1b", "\x03", "\x04" }, &stalls) |exit, *stall| {
        try rig.keys("\r");
        try stall.reached.wait(std.testing.io);
        try rig.waitFor(&.{
            .{ .absent = model_picker },
            .{ .text = Flow.fetch_wait_text },
        });
        try rig.keys(exit);
        try rig.waitFor(&.{
            .{ .text = model_picker },
            .{ .absent = Flow.fetch_wait_text },
            .{ .status = "You canceled the model fetch." },
        });
        try std.testing.expect(stall.canceled);
    }
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .absent = "Model: openai-api-key · " },
        .{ .status = "You canceled the model selection." },
    });
}

test "help keeps its command position across nested steps and fetch cancellations" {
    var stalls: [2]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{ .{ .stall = &stalls[0] }, .{ .stall = &stalls[1] } },
    });
    defer rig.deinit();
    const help_caption = "Command · ↑/↓: Move · Enter: Select · Esc: Cancel";
    const model_caption = "Model: openai-api-key · ↑/↓: Move · Enter: Select · Esc: Back";
    try rig.keys("/help\r");
    try rig.waitFor(&.{.{ .text = help_caption }});
    try rig.keys(core.text.repeat("\x1b[B", 6));
    try rig.waitFor(&.{.{ .text = " > /model" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = model_caption }});
    for (&stalls) |*stall| {
        try rig.keys("\r");
        try stall.reached.wait(std.testing.io);
        try rig.waitFor(&.{.{ .text = Flow.fetch_wait_text }});
        try rig.keys("\x1b");
        try rig.waitFor(&.{
            .{ .text = model_caption },
            .{ .status = "You canceled the model fetch." },
        });
        try std.testing.expect(stall.canceled);
    }
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .text = help_caption }, .{ .text = " > /model" } });
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "Model: openai-api-key · ↑/↓" }});
    for ([_][]const u8{ "\x03", "\x04" }) |exit| {
        try rig.keys(exit);
        try rig.waitFor(&.{ .{ .text = help_caption }, .{ .text = " > /model" } });
        try rig.keys("\r");
        try rig.waitFor(&.{.{ .text = "Model: openai-api-key · ↑/↓" }});
    }
}

test "a completed model fetch reopens its step with the fetched models" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = accounts.testing.planStore("first"),
        .replies = &.{
            .{ .body = application.testing.plan_models_body },
            .{ .body = "{\"data\":[]}" },
        },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-plan/none" }});
    try rig.keys("/model\r");
    try rig.waitFor(&.{
        .{ .text = "Model: openai-plan · ↑/↓" },
        .{ .line = " > Fetch the model list" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = "Model: openai-plan · ↑/↓" },
        .{ .rows = &.{ " > Refresh the model list", "   gpt-next" } },
    });
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{
        .{ .absent = "Model: openai-plan · ↑/↓" },
        .{ .status = "Model: openai-plan/gpt-next" },
        .{ .text = "Drinky now uses openai-plan/gpt-next." },
    });
}

test "a model fetch that signs out the last account opens the sign-in picker" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = application.testing.expired_plan_store,
        .replies = &.{
            .{
                .status = .unauthorized,
                .body = "{\"error\":{\"code\":\"refresh_token_reused\"}}",
            },
            .{ .body = "{\"data\":[]}" },
        },
    });
    defer rig.deinit();
    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = "Model: openai-plan · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = "Sign in · ↑/↓" },
        .{ .text = "Drinky signed out of openai-plan. Select an account to sign in." },
        .{ .status = "Model: signed out" },
    });
}

test "Esc on the models of an author returns to the author step at that author" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openrouter-api-key", "sk-or" }},
        .files = &.{.{
            ".drinky/metadata.json",
            "{\"openrouter\":{\"models\":[" ++
                "{\"name\":\"qwen/qwen-new\",\"context_window\":1,\"tools\":\"supported\"}," ++
                "{\"name\":\"openai/gpt-new\",\"context_window\":1,\"tools\":\"supported\"}," ++
                "{\"name\":\"openai/gpt-old\",\"context_window\":1,\"tools\":\"supported\"}]}}",
        }},
    });
    defer rig.deinit();

    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = "Author: openrouter-api-key · " }});
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{.{ .text = "Model: openrouter-api-key · " }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = "Author: openrouter-api-key · " },
        .{ .text = " > openai · " },
    });
}

test "/logout signs out of the chosen account and hands the session to the next one" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .store = accounts.testing.planStore("first"),
        .model = "gpt-5.6-sol",
        .model_accounts = &.{ accounts.testing.openai_plan, accounts.testing.openai_api_key },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-plan/gpt-5.6-sol" }});

    try rig.keys("/logout\r");
    try rig.waitFor(&.{.{ .text = "Sign out · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = "Sign out · ↑/↓" },
        .{ .status = "Model: openai-api-key/gpt-5.6-sol" },
        .{ .text = "Drinky signed out of openai-plan. " ++
            "Drinky now uses openai-api-key/gpt-5.6-sol." },
    });
}

const system_lead = "You are a coding assistant.";

test "a page on the alternate screen scrolls, toggles the source, and closes on Esc" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"user_instructions\":[{\"path\":\"long.md\"}]}",
        .files = &.{.{
            ".drinky/long.md",
            core.text.repeat("Keep this line.\n\n", 40) ++ "Last line.\n",
        }},
    });
    defer rig.deinit();
    try rig.keys("/system\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = "System prompt · Esc: Close · M: Source" },
        .{ .text = system_lead },
    });

    try rig.keys(core.text.repeat("\x1b[B", 3));
    try rig.waitFor(&.{.{ .absent = system_lead }});
    try rig.keys("\x1b[A");
    try rig.waitFor(&.{.{ .text = system_lead }});
    try rig.keys("\x1b[6~");
    try rig.waitFor(&.{.{ .absent = system_lead }});
    try rig.keys("\x1b[5~");
    try rig.waitFor(&.{.{ .text = system_lead }});
    try rig.keys("\x1b[4~");
    try rig.waitFor(&.{ .{ .text = "Last line." }, .{ .absent = system_lead } });
    try rig.keys("\x1b[H");
    try rig.waitFor(&.{ .{ .text = system_lead }, .{ .absent = "Last line." } });

    try rig.keys("m");
    try rig.waitFor(&.{.{ .text = "M: Render" }});
    try rig.keys("M");
    try rig.waitFor(&.{.{ .text = "M: Source" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .text = "/help: Commands" },
        .{ .absent = "System prompt" },
    });
}

test "the system prompt page shows the fixed system block of the account above the prompt" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "anthropic-api", "sk-ant-api03" }},
        .model = "claude-fable-5",
        .model_accounts = &.{accounts.testing.anthropic_api},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: anthropic-api/claude-fable-5" }});
    try rig.keys("/system\r");
    try rig.waitFor(&.{
        .{ .text = "System prompt · Esc: Close" },
        .{ .rows = &.{ "You are Claude Code, Anthropic's official CLI for Claude.", system_lead } },
    });
}

const gist_wait_caption = "Gist · Esc: Discard";
const gist_page_caption = "Gist · Enter: Save · A: Apply · Esc: Discard";
const gist_preview_caption = "Gist · A: Apply · Esc: Back";
const gist_picker = "Gist · ↑/↓: Move · Enter: Select · Backspace: Delete · Esc: Cancel";
const wait_line = "Work: agent waits for the model · Time: 0s";

const partial_failure_stream = "data: {\"type\":\"response.output_text.delta\"," ++
    "\"item_id\":\"msg_1\",\"delta\":\"partial\"}\n" ++
    "\n" ++
    "data: {\"type\":\"error\",\"code\":\"server_error\",\"message\":\"**down**\"}\n" ++
    "\n";

test "incomplete page replies use the transcript failure symbol and color" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = cut_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gist\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = testing.truncated_text },
    });
    const output = try rig.device.outputBytes(gpa);
    defer gpa.free(output);
    try testing.expectContains(output, "\x1b[31m⚠ " ++ testing.truncated_text);
}

test "a failed attempt adds its note below the wait line of the gist until Esc" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .config = "{\"request\":{\"attempts_max\":2,\"delay_ms_initial\":60000," ++
            "\"delay_ms_max\":60000},\"interface\":{\"animation\":\"orbit\"}}",
        .replies = &.{ .{ .body = providers.testing.reply_stream }, failed_reply },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "hello", "done" } }, .{ .activity = false } });
    try rig.keys("/gist\r");
    try rig.waitFor(&.{
        .{ .text = gist_wait_caption },
        .{ .text = wait_line },
        .{ .text = "Attempt 1 failed. The provider is overloaded. Drinky tries again in " },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .alternate_screen = false }});
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "/gist after a sign-out asks for a sign-in and sends no request" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = accounts.testing.planStore("first"),
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
        .model_accounts = &.{accounts.testing.openai_plan},
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "hello", "done" } }, .{ .activity = false } });
    try rig.keys("/logout\r");
    try rig.waitFor(&.{.{ .text = "Sign out · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = "Sign in · ↑/↓" }});
    try rig.keys("/gist\r");
    try rig.waitFor(&.{
        .{ .status = "Sign in with /login before you write a gist." },
        .{ .editor = "/gist" },
        .{ .alternate_screen = false },
    });
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
}

test "Herdr hears working while /gist streams and idle after the page closes" {
    const gpa = std.testing.allocator;
    var herdr: testing.FakeHerdr = undefined;
    try herdr.init(gpa, std.testing.io);
    defer herdr.deinit();
    var serving = try std.testing.io.concurrent(testing.FakeHerdr.serve, .{ &herdr, 16 });
    defer _ = serving.cancel(std.testing.io) catch {};
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = providers.testing.reply_stream, .hold = &hold },
        .{ .stall = &stall },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
        .herdr = herdr.endpoint(),
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try expectHerdrState(&herdr, "working");
    hold.released.set(std.testing.io);
    try expectHerdrState(&herdr, "idle");
    try rig.keys("/gist\r");
    try stall.reached.wait(std.testing.io);
    try expectHerdrState(&herdr, "working");
    try rig.waitFor(&.{.{ .text = gist_wait_caption }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .alternate_screen = false }});
    try expectHerdrState(&herdr, "idle");
}

test "/gist restores its command after a discard and saves the gist with Enter" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("First gist.\\nBody.") },
            .{ .body = providers.testing.replyStream("Resume the task.\\nKeep the tests.") },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("Original task.\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "Original task.", "done" } }, .{ .activity = false } });
    try rig.keys("/gist Keep the constraints.\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = gist_page_caption },
        .{ .text = "First gist." },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .editor = "/gist Keep the constraints." },
        .{ .rows = &.{ "Original task.", "done" } },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = "Resume the task." }, .{ .text = gist_page_caption } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .status = "Drinky saved the gist." },
        .{ .rows = &.{ "Original task.", "done" } },
        .{ .editor = "" },
    });
    try std.testing.expectEqual(@as(usize, 3), rig.transport.requests.items.len);
    try rig.keys("/gists\r");
    try rig.waitFor(&.{ .{ .text = gist_picker }, .{ .line = " > Resume the task. (0m)" } });
}

test "/gists previews a gist, applies it with A, and a rewind returns it to the gist page" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{ ".drinky/gists/0123456789ab.md", "# Resume the task\nKeep the tests." }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("Continued.") },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Original task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gists\r");
    try rig.waitFor(&.{ .{ .text = gist_picker }, .{ .line = " > Resume the task (0m)" } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = gist_preview_caption },
        .{ .text = "Keep the tests." },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .text = gist_picker },
        .{ .line = " > Resume the task (0m)" },
        .{ .rows = &.{ "Original task.", "done" } },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = gist_preview_caption }});
    try rig.keys("\ra");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .rows = &.{ "→ Gist: Resume the task", "Keep the tests.", "Continued." } },
        .{ .absent = "Original task." },
        .{ .absent = gist_picker },
        .{ .activity = false },
    });
    try expectRequested(
        &rig,
        "\"text\":\"<gist>\\n# Resume the task\\nKeep the tests.\\n</gist>\"",
    );
    try rig.keys("/rewind\r");
    try rig.waitFor(&.{ .{ .text = rewind_picker }, .{ .line = " > Gist: Resume the task" } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = gist_page_caption },
        .{ .text = "Keep the tests." },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .editor = "" },
        .{ .absent = "Gist: Resume the task" },
        .{ .absent = "Continued." },
    });
}

test "/gists hides invalid and unreadable gists, counts them, and deletes after a warning" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{
            .{ ".drinky/gists/aaaaaaaaaaaa.md", " \n" },
            .{ ".drinky/gists/dddddddddddd.md", "Title\x00Body." },
            .{ ".drinky/gists/bbbbbbbbbbbb.md/unreadable", "" },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/gists\r");
    try rig.waitFor(&.{
        .{ .status = "Drinky could not read 1 gist and found 2 invalid gists in " },
        .{ .editor = "/gists" },
        .{ .absent = gist_picker },
    });
    try rig.tmp.dir.deleteTree(std.testing.io, ".drinky/gists/bbbbbbbbbbbb.md");
    try rig.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".drinky/gists/0123456789ab.md",
        .data = "Kept gist\nBody.",
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = gist_picker },
        .{ .line = " > Kept gist (0m)" },
        .{ .status = "Drinky found 2 invalid gists in " },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = gist_preview_caption }});
    for ([_][]const u8{ "\x03", "\x04" }) |exit| {
        try rig.keys(exit);
        try rig.waitFor(&.{
            .{ .alternate_screen = false },
            .{ .text = gist_picker },
            .{ .line = " > Kept gist (0m)" },
        });
        try rig.keys("\r");
        try rig.waitFor(&.{.{ .text = gist_preview_caption }});
    }
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .line = " > Kept gist (0m)" } });
    try rig.keys("\x7f");
    try rig.waitFor(&.{.{ .status = "Press Backspace again to delete the gist." }});
    try rig.keys("\x7f");
    try rig.waitFor(&.{
        .{ .status = "Drinky deleted the gist." },
        .{ .absent = gist_picker },
        .{ .editor = "" },
    });
}

test "/gists titles a full list with the listed count and the count of all gist files" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{ ".drinky/gists/0000000000ff.md", "Gist" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    for (1..101) |number| {
        var buffer: [32]u8 = undefined;
        const sub_path = try std.mem.print(&buffer, ".drinky/gists/{x:0>12}.md", .{number});
        try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = "Gist" });
    }
    try rig.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".drinky/gists/000000000000.md",
        .data = " \n",
    });
    try rig.keys("/gists\r");
    try rig.waitFor(&.{
        .{ .text = "Gist: newest 100 of 102 files · ↑/↓: Move" },
        .{ .status = "Drinky found 1 invalid gist in " },
    });
    try rig.keys("\x7f\x7f");
    try rig.waitFor(&.{
        .{ .status = "Drinky deleted the gist." },
        .{ .text = gist_picker },
    });
}

test "a list that /gists cannot read again after a preview closes with its failure" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{ ".drinky/gists/0123456789ab.md", "Kept gist\nBody." }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/gists\r");
    try rig.waitFor(&.{.{ .line = " > Kept gist (0m)" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = gist_preview_caption }});
    try rig.tmp.dir.deleteTree(std.testing.io, ".drinky/gists");
    try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".drinky/gists", .data = "" });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .status = "Drinky could not read the gists in " },
        .{ .status = "because of error NotDir." },
        .{ .absent = gist_picker },
    });
}

test "a failed save keeps the page and shows its failure on the page" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .files = &.{.{ ".drinky/gists", "blocked" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("Kept gist.\\nBody.") },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gist\r");
    try rig.waitFor(&.{ .{ .text = gist_page_caption }, .{ .text = "Kept gist." } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = gist_page_caption },
        .{ .text = "Kept gist." },
        .{ .text = "because of error NotDir." },
    });
}

test "a gist from the command picker restores its command after a discard" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("Gist text.\\nBody.") },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/help\r");
    try rig.waitFor(&.{.{ .text = "Command ·" }});
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{.{ .text = "Gist · Enter: Save" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .editor = "/gist" } });
}

test "gist exits cancel generation without saving it or losing the command" {
    for ([_][]const u8{ "\x1b", "\x03", "\x04" }) |exit| {
        var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .replies = &.{
                .{ .body = providers.testing.reply_stream },
                .{ .stall = &stall },
                .{ .body = providers.testing.replyStream("Next answer.") },
            },
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("Original task.\r");
        try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
        try rig.keys("/gist Keep the goal.\r");
        try stall.reached.wait(std.testing.io);
        try rig.waitFor(&.{
            .{ .text = gist_wait_caption },
            .{ .absent = "Enter: Save" },
        });
        try rig.keys("\r");
        try rig.keys(exit);
        try rig.waitFor(&.{
            .{ .alternate_screen = false },
            .{ .editor = "/gist Keep the goal." },
            .{ .rows = &.{ "Original task.", "done" } },
        });
        try std.testing.expect(stall.canceled);
        try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
        try rig.keys("\x03Next prompt.\r");
        try rig.waitFor(&.{ .{ .text = "Next answer." }, .{ .activity = false } });
        try expectRequested(&rig, "Original task.");
        try expectRequested(&rig, "Next prompt.");
        try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "Keep the goal.") == null);
    }
}

test "a failed, truncated, or non-text gist cannot save, and its command survives" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = partial_failure_stream },
            .{ .body = cut_stream },
            .{ .body = providers.testing.replyStream("Title\\u0000Body.") },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Original task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gist Keep checks.\r");
    try rig.waitFor(&.{
        .{ .text = "The provider is overloaded." },
        .{ .absent = "Enter: Save" },
    });
    try rig.keys("\rM");
    try rig.waitFor(&.{ .{ .text = "M: Render" }, .{ .text = "partial" } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .editor = "/gist Keep checks." } });
    try rig.keys("\r");
    try rig.waitFor(
        &.{ .{ .text = testing.truncated_text }, .{ .absent = "Enter: Save" } },
    );
    try rig.keys("\r\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .editor = "/gist Keep checks." },
        .{ .rows = &.{ "Original task.", "done" } },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = "The reply of the model is not valid text. Drinky cannot save it." },
        .{ .text = gist_wait_caption },
        .{ .absent = "Enter: Save" },
    });
    try rig.keys("\ra\x1b");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .editor = "/gist Keep checks." },
        .{ .rows = &.{ "Original task.", "done" } },
    });
    try std.testing.expectEqual(@as(usize, 4), rig.transport.requests.items.len);
}

test "the removal of a canceled gist turn returns the gist to its page and keeps the draft" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("Resume this task.\\nBody.") },
            .{ .stall = &stall },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("Original task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gist\r");
    try rig.waitFor(&.{.{ .text = gist_page_caption }});
    try expectRequested(&rig, "\"text\":\"Write the gist.\"");
    try rig.keys("a");
    try stall.reached.wait(std.testing.io);
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = "Canceled turn · Ctrl+N: Remove and review · Esc: Keep turn" },
        .{ .editor = "" },
    });
    try rig.keys("Draft.\x0e");
    try rig.waitFor(&.{
        .{ .alternate_screen = true },
        .{ .text = gist_page_caption },
        .{ .text = "Resume this task." },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .alternate_screen = false },
        .{ .status = "Drinky saved the gist." },
        .{ .editor = "Draft." },
        .{ .absent = "Gist: Resume this task." },
        .{ .absent = "Original task." },
        .{ .absent = "Canceled turn" },
    });
}

test "a gist without a conversation refuses and keeps its command" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/gist Keep tests.\r");
    try rig.waitFor(&.{
        .{ .status = "No conversation is available for a gist." },
        .{ .editor = "/gist Keep tests." },
        .{ .alternate_screen = false },
    });
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

const cut_stream = "data: {\"type\":\"response.output_text.delta\"," ++
    "\"item_id\":\"msg_1\",\"delta\":\"cut\"}\n" ++
    "\n" ++
    "data: {\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\"}}\n" ++
    "\n";

test "Herdr hears working during a turn, blocked at a retry offer, and idle after Esc" {
    const gpa = std.testing.allocator;
    var herdr: testing.FakeHerdr = undefined;
    try herdr.init(gpa, std.testing.io);
    defer herdr.deinit();
    var serving = try std.testing.io.concurrent(testing.FakeHerdr.serve, .{ &herdr, 16 });
    defer _ = serving.cancel(std.testing.io) catch {};
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var held_failure = failed_reply;
    held_failure.hold = &hold;
    const replies = [_]providers.testing.FakeTransport.Reply{ held_failure, failed_reply };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
        .herdr = herdr.endpoint(),
    });
    defer rig.deinit();

    try expectHerdrState(&herdr, "idle");
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try expectHerdrState(&herdr, "working");
    hold.released.set(std.testing.io);
    try expectHerdrState(&herdr, "blocked");
    try rig.waitFor(&.{.{ .text = retry_caption_row }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = retry_caption_row }});
    try expectHerdrState(&herdr, "idle");
}

fn expectHerdrState(herdr: *testing.FakeHerdr, comptime state: []const u8) !void {
    const lines_max = 8;
    for (0..lines_max) |_| {
        const line = herdr.take() catch |err| {
            std.debug.print("Herdr heard no state \"{s}\": {s}\n", .{ state, @errorName(err) });
            return err;
        };
        defer std.testing.allocator.free(line);
        if (std.mem.find(u8, line, "\"state\":\"" ++ state ++ "\"") != null) return;
    }
    std.debug.print("Herdr heard {d} lines without the state \"{s}\"\n", .{ lines_max, state });
    return error.TestExpectedHerdrState;
}

const idle_status = "state=idle:app=drinky";
const working_status = "state=working:app=drinky";

test "the terminal hears working during a turn, done until a key, and a clear at exit" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    const done_status = "state=done:app=drinky";
    try expectProgramStatuses(&rig, &.{ idle_status, working_status, done_status });
    try rig.keys("\x7f\x04");
    try rig.finish();
    try expectProgramStatuses(
        &rig,
        &.{ idle_status, working_status, done_status, idle_status, "state=clear" },
    );
}

test "the terminal hears error after a failed turn and idle after a key or a cancel" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        failed_reply,
        failed_reply,
        .{ .stall = &stall },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try rig.waitFor(&.{ .{ .text = retry_caption_row }, .{ .activity = false } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = retry_caption_row }});
    try rig.keys("again\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("\x04");
    try rig.waitFor(&.{ .{ .text = removal_caption_row }, .{ .activity = false } });
    try expectProgramStatuses(&rig, &.{
        idle_status,
        working_status,
        "state=error:app=drinky",
        idle_status,
        working_status,
        idle_status,
    });
}

test "the terminal hears a block on auth while a sign-in waits" {
    const anthropic_plan = accounts.Account.index("anthropic-plan").?;
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();

    try rig.startLoginOf(anthropic_plan);
    try rig.waitFor(&.{.{ .text = anthropic_plan_caption }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = anthropic_plan_caption }});
    try expectProgramStatuses(
        &rig,
        &.{ idle_status, "state=blocked:kind=auth:app=drinky", idle_status },
    );
}

test "the terminal hears working while a model fetch runs" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();

    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = model_picker }});
    try rig.keys("\r");
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .text = Flow.fetch_wait_text }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .status = "You canceled the model fetch." }});
    try expectProgramStatuses(&rig, &.{ idle_status, working_status, idle_status });
}

test "the terminal hears done after a complete gist and error after a cut one" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.replyStream("Resume the task.\\nBody.") },
            .{ .body = cut_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("Task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/gist\r");
    try rig.waitFor(&.{.{ .text = "Gist · Enter: Save" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .editor = "/gist" } });
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = testing.truncated_text }});
    const done_status = "state=done:app=drinky";
    try expectProgramStatuses(&rig, &.{
        idle_status,
        working_status,
        done_status,
        working_status,
        done_status,
        idle_status,
        working_status,
        "state=error:app=drinky",
    });
}

test "a complete reply leaves done, a failure or a limit leaves error, and a cancel leaves none" {
    const cases = [_]struct { core.Session.Outcome, ?Unseen }{
        .{ .{ .stopped = .complete }, .done },
        .{ .{ .stopped = .truncated }, .failed },
        .{ .exhausted, .failed },
        .{ .{ .failed = .{ .reason = .network } }, .failed },
        .{ .canceled, null },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case[1], unseenOfTurn(&.{ .outcome = case[0], .answer = "" }));
    }
}

fn expectProgramStatuses(rig: *Rig, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const output = try rig.device.outputBytes(gpa);
    defer gpa.free(output);
    var reports: std.ArrayList([]const u8) = .empty;
    defer reports.deinit(gpa);
    var rest = output;
    while (std.mem.find(u8, rest, terminal.escape.program_status_set)) |start| {
        const body = rest[start + terminal.escape.program_status_set.len ..];
        const end = std.mem.find(u8, body, terminal.escape.string_end) orelse
            return error.TestUnterminatedProgramStatus;
        try reports.append(gpa, body[0..end]);
        rest = body[end..];
    }
    try std.testing.expectEqualDeep(expected, reports.items);
}

const test_owner: ResumeOwner = .{
    .token = "dummy-token-replace-me",
    .executable = "/usr/local/bin/drinky",
};

fn resumeReports(gpa: std.mem.Allocator, rig: *Rig) !std.ArrayList([]u8) {
    const output = try rig.device.outputBytes(gpa);
    defer gpa.free(output);
    var reports: std.ArrayList([]u8) = .empty;
    errdefer {
        for (reports.items) |report| gpa.free(report);
        reports.deinit(gpa);
    }
    var rest = output;
    while (std.mem.find(u8, rest, terminal.escape.program_resume_set)) |start| {
        const body = rest[start + terminal.escape.program_resume_set.len ..];
        const end = std.mem.find(u8, body, terminal.escape.string_end) orelse
            return error.TestUnterminatedResumeReport;
        try reports.append(gpa, try gpa.dupe(u8, body[0..end]));
        rest = body[end..];
    }
    return reports;
}

fn reportedArgument(gpa: std.mem.Allocator, report: []const u8, index: usize) ![]u8 {
    const start = (std.mem.find(u8, report, ":argv=") orelse return error.TestExpectedArgv) +
        ":argv=".len;
    const end = std.mem.findScalarPos(u8, report, start, ':') orelse report.len;
    var arguments = std.mem.splitScalar(u8, report[start..end], ',');
    for (0..index) |_| _ = arguments.next();
    const encoded = arguments.next() orelse return error.TestExpectedArgument;
    const decoder = std.base64.standard.Decoder;
    const decoded = try gpa.alloc(u8, try decoder.calcSizeForSlice(encoded));
    errdefer gpa.free(decoded);
    try decoder.decode(decoded, encoded);
    return decoded;
}

fn releaseReports(gpa: std.mem.Allocator, reports: *std.ArrayList([]u8)) void {
    for (reports.items) |report| gpa.free(report);
    reports.deinit(gpa);
}

test "a resume token reports the resume command, and an explicit quit clears it and the file" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .config = application.testing.config_resume,
        .saving = .new,
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    try rig.keys("Task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    var started = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &started);
    try std.testing.expectEqual(@as(usize, 1), started.items.len);
    const executable = try reportedArgument(gpa, started.items[0], 0);
    defer gpa.free(executable);
    try std.testing.expectEqualStrings(test_owner.executable, executable);
    const flag = try reportedArgument(gpa, started.items[0], 1);
    defer gpa.free(flag);
    try std.testing.expectEqualStrings(command_line.resume_flag, flag);
    const path = try reportedArgument(gpa, started.items[0], 2);
    defer gpa.free(path);
    try std.Io.Dir.cwd().access(std.testing.io, path, .{});

    try rig.keys("\x04");
    try rig.finish();
    var ended = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &ended);
    try std.testing.expectEqual(@as(usize, 2), ended.items.len);
    try testing.expectContains(ended.items[1], ":clear=1:");
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(std.testing.io, path, .{}),
    );
}

test "a closed input keeps the session and its draft, and a resume repaints and returns it" {
    const gpa = std.testing.allocator;
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    const saved = saved: {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "sk-openai" }},
            .model = "gpt-5.6-sol",
            .replies = &.{.{ .body = providers.testing.reply_stream }},
            .config = application.testing.config_resume,
            .saving = .new,
            .resume_owner = test_owner,
        });
        defer rig.deinit();
        try rig.keys("Task.\r");
        try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
        try rig.keys("Draft.");
        try rig.waitFor(&.{.{ .editor = "Draft." }});
        rig.device.close();
        try rig.finish();
        var reports = try resumeReports(gpa, &rig);
        defer releaseReports(gpa, &reports);
        try std.testing.expectEqual(@as(usize, 1), reports.items.len);
        const path = try reportedArgument(gpa, reports.items[0], 2);
        defer gpa.free(path);
        break :saved try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .unlimited);
    };
    defer gpa.free(saved);

    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .history = "Shell history line.\r\n",
        .files = &.{.{ sub_path, saved }},
        .saving = .{ .@"resume" = sub_path },
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    try rig.waitFor(&.{
        .{ .rows = &.{ "Task.", "done", "Drinky resumed the session." } },
        .{ .editor = "Draft." },
        .{ .absent = "Shell history line." },
    });
    var reports = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &reports);
    const path = try reportedArgument(gpa, reports.items[0], 2);
    defer gpa.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, sub_path));
}

test "a typed draft is due one second after the last key press" {
    const first = nextDraftDue(null, 1, 100);
    try std.testing.expectEqual(@as(i64, 100 + draft_delay_ms), first.deadline_ms);
    try std.testing.expectEqualDeep(first, nextDraftDue(first, 1, 600));
    const later = nextDraftDue(first, 2, 700);
    try std.testing.expectEqual(@as(i64, 700 + draft_delay_ms), later.deadline_ms);
}

test "Ctrl+D at an empty prompt ends the run" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai-api-key", "sk-openai" }} });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "/help: Commands" }});
    try rig.keys("\x04");
    try rig.finish();
}

test "a closed input ends the run and leaves the alternate screen" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai-api-key", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("/system\r");
    try rig.waitFor(&.{.{ .alternate_screen = true }});
    rig.device.close();
    try rig.finish();
    try rig.expectSees(&.{.{ .alternate_screen = false }});
}

test "a resize repaints the frame at the new width" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .window = .{ .columns = 80, .rows = 24 },
    });
    defer rig.deinit();
    try rig.waitFor(&.{ .{ .text = "Drinky · Enter: Send" }, .{ .absent = "/help: Commands" } });
    try rig.device.resize(.{ .columns = 120, .rows = 24 });
    try rig.waitFor(&.{.{ .text = intro_text }});
}

test "paste labels keep their sequence across an immediate new draft" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "key" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});
    const paste = terminal.escape.paste_begin ++ core.text.repeat("a", 1001) ++
        terminal.escape.paste_end;
    try rig.keys(paste ++ "\r" ++ paste);
    try rig.waitFor(&.{.{ .text = "[Paste #2: 1001 bytes]" }});
}

test "Ctrl+D in the same input as a sign-in selection cancels it and guards the next quit" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys("\r\x04");
    try rig.waitFor(&.{
        .{ .absent = anthropic_plan_caption },
        .{ .text = "You canceled the sign-in to anthropic-plan." },
        .{ .editor = "" },
    });
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = "Press Ctrl+D again to quit." }});
    try rig.keys("\x04");
    try rig.finish();
}

test "Ctrl+D during a sign-in cancels it instead of the terminal" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.startLoginOf(accounts.testing.anthropic_plan);
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-plan." },
        .{ .editor = "" },
    });
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .status = "Press Ctrl+D again to quit." }});
}

test "exits after page and turn responses use the authoritative state" {
    for ([_]bool{ false, true }) |turn| {
        var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai-api-key", "key" }},
            .model = "gpt-5.6-sol",
            .replies = &.{.{ .stall = &stall }},
        });
        defer rig.deinit();
        try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});
        try rig.keys(if (turn) "Task.\r" else "/system\r");
        if (turn) {
            try stall.reached.wait(std.testing.io);
            try rig.waitFor(&.{.{ .activity = true }});
        } else try rig.waitFor(&.{.{ .alternate_screen = true }});
        try rig.keys("\x04");
        try rig.waitFor(&.{
            .{ .alternate_screen = false },
            .{ .activity = false },
            .{ .editor = "" },
        });
        if (turn) try std.testing.expect(stall.canceled);
        try rig.keys("\x04");
        try rig.waitFor(&.{.{ .status = "Press Ctrl+D again to quit." }});
    }
}

test "a frame timer task failure withdraws the send as message confirmation" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "key" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-api-key/gpt-5.6-sol" }});
    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    rig.clock.refuse_concurrency.store(true, .release);
    try rig.device.resize(.{ .columns = 120, .rows = 30 });
    try rig.waitFor(&.{.{ .status = "Drinky could not start the frame timer" }});
    rig.clock.refuse_concurrency.store(false, .release);
    try rig.keyFrame("\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

const access_on = "MCP access is on.";

test "/mcp publishes the instance, and a second gateway reads the outcome of a remote turn" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const sent = try remote.target("send_message", &instance, ",\"text\":\"Task.\"");
    defer sent.deinit();
    try std.testing.expect(!sent.failed);
    const operation = (try mcp.testing.member(sent.content, "operation")).string;
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    var restarted: mcp.testing.Client = undefined;
    restarted.init(rig.mcp_directory);
    defer restarted.deinit();
    try std.testing.expectEqualStrings(&instance, &try restarted.instance(rig.directory));
    const rest = try std.testing.allocator.print(",\"operation\":\"{s}\"", .{operation});
    defer std.testing.allocator.free(rest);
    const ended = try restarted.target("get_operation", &instance, rest);
    defer ended.deinit();
    const status = try mcp.testing.member(ended.content, "status");
    try std.testing.expectEqualStrings("ended", status.string);
    try std.testing.expectEqualStrings(
        "complete",
        (try mcp.testing.member(ended.content, "outcome")).string,
    );
    try std.testing.expectEqualStrings("done", try ended.text("answer"));
    const turns = try restarted.target("list_turns", &instance, "");
    defer turns.deinit();
    const turn = (try mcp.testing.member(turns.content, "turns")).array.items[0];
    try std.testing.expectEqualStrings("Task.", (try mcp.testing.member(turn, "prompt")).string);
    const turn_operation = try mcp.testing.member(turn, "operation");
    try std.testing.expectEqualStrings(operation, turn_operation.string);
}

test "remote reads keep the notice and the draft, and a second message is refused as busy" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const initial = try remote.target("get_state", &instance, "");
    defer initial.deinit();
    const effort = (try mcp.testing.member(initial.content, "effort")).string;
    const rest = try std.testing.allocator.print(",\"effort\":\"{s}\"", .{effort});
    defer std.testing.allocator.free(rest);
    const unchanged = try remote.target("set_effort", &instance, rest);
    defer unchanged.deinit();
    try std.testing.expect(!unchanged.failed);
    var notices: [2][]const u8 = undefined;
    var reads: [2]mcp.testing.Client.Called = undefined;
    for (&notices, &reads) |*notice, *read| {
        read.* = try remote.target("get_state", &instance, "");
        const shown = try mcp.testing.member(read.content, "notice");
        notice.* = (try mcp.testing.member(shown, "text")).string;
    }
    defer for (&reads) |*read| read.deinit();
    try std.testing.expectEqualStrings(notices[0], notices[1]);
    try rig.waitFor(&.{ .{ .status = notices[0] }, .{ .editor = "draft" } });
    const sent = try remote.target("send_message", &instance, ",\"text\":\"Task.\"");
    defer sent.deinit();
    try std.testing.expect(!sent.failed);
    try hold.reached.wait(std.testing.io);
    const refused = try remote.target("send_message", &instance, ",\"text\":\"More.\"");
    defer refused.deinit();
    try std.testing.expect(refused.failed);
    const refusal = try mcp.testing.member(refused.content, "refusal");
    try std.testing.expectEqualStrings("busy", refusal.string);
    try rig.waitFor(&.{ .{ .activity = true }, .{ .editor = "draft" } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false }, .{ .editor = "draft" } });
}

test "the end of access keeps the accepted turn and revokes the instance id" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const sent = try remote.target("send_message", &instance, ",\"text\":\"Task.\"");
    defer sent.deinit();
    try hold.reached.wait(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{ .{ .status = "MCP access is off." }, .{ .activity = true } });
    const revoked = try remote.target("get_state", &instance, "");
    defer revoked.deinit();
    try std.testing.expectEqualStrings(
        "unknown_instance",
        (try mcp.testing.member(revoked.content, "failure")).string,
    );
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    try std.testing.expect(!std.mem.eql(u8, &instance, &try remote.instance(rig.directory)));
}

test "an Esc warning of an ended turn does not cancel a later remote turn at once" {
    var holds: [2]providers.testing.FakeTransport.Hold = @splat(.{ .io = std.testing.io });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream, .hold = &holds[0] },
            .{ .body = providers.testing.reply_stream, .hold = &holds[1] },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer for (&holds) |*hold| hold.released.set(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("Task.\r");
    try holds[0].reached.wait(std.testing.io);
    try rig.keys("draft");
    try rig.waitFor(&.{ .{ .editor = "draft" }, .{ .activity = true } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .status = turn_cancel_notice }});
    holds[0].released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    const sent = try remote.target("send_message", &instance, ",\"text\":\"More.\"");
    defer sent.deinit();
    try holds[1].reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .activity = true }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .status = turn_cancel_notice }, .{ .activity = true } });
}

test "a remote turn withdraws a quit warning and its confirmation" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("draft\x04");
    const draft_quit_warning = "Press Ctrl+D again to quit. The quit discards the draft.";
    try rig.waitFor(&.{.{ .status = draft_quit_warning }});
    const sent = try remote.target("send_message", &instance, ",\"text\":\"Task.\"");
    defer sent.deinit();
    try hold.reached.wait(std.testing.io);
    try rig.waitFor(&.{ .{ .activity = true }, .{ .absent = draft_quit_warning } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false }, .{ .editor = "draft" } });
}

test "a remote notice that replaces a quit warning withdraws its confirmation" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const draft_quit_warning = "Press Ctrl+D again to quit. The quit discards the draft.";
    try rig.keys("draft\x04");
    try rig.waitFor(&.{.{ .status = draft_quit_warning }});
    const unchanged = try remote.target("set_effort", &instance, ",\"effort\":\"xhigh\"");
    defer unchanged.deinit();
    try std.testing.expect(!unchanged.failed);
    try rig.waitFor(&.{ .{ .absent = draft_quit_warning }, .{ .editor = "draft" } });
    try rig.keys("\x04");
    try rig.waitFor(&.{ .{ .status = draft_quit_warning }, .{ .editor = "draft" } });
}

test "an Esc at the prompt does not reach a remote turn that starts within its wait" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("draft");
    try rig.waitFor(&.{ .{ .absent = access_on }, .{ .editor = "draft" } });
    try rig.keys("\x1b");
    const sent = try remote.target("send_message", &instance, ",\"text\":\"Task.\"");
    defer sent.deinit();
    try std.testing.expect(!sent.failed);
    try hold.reached.wait(std.testing.io);
    const painted = rig.device.frameCount();
    rig.clock.advance(escape_wait_ms * 2);
    try rig.device.waitFrame(painted);
    try rig.expectSees(&.{ .{ .absent = turn_cancel_notice }, .{ .editor = "draft" } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
}

test "remote changes fail while the terminal shows a picker, and remote reads still work" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("/help\r");
    try rig.waitFor(&.{.{ .text = "Command · ↑/↓" }});
    for ([_][]const u8{ ",\"text\":\"Task.\"", ",\"effort\":\"low\"" }, 0..) |rest, index| {
        const refused = if (index == 0)
            try remote.target("send_message", &instance, rest)
        else
            try remote.target("set_effort", &instance, rest);
        defer refused.deinit();
        try std.testing.expectEqualStrings("terminal_interaction", try refused.text("failure"));
    }
    const read = try remote.target("get_state", &instance, "");
    defer read.deinit();
    try std.testing.expectEqualStrings("xhigh", try read.text("effort"));
    try rig.waitFor(&.{.{ .text = "Command · ↑/↓" }});
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a remote fetch of a server names the server in its notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai-api-key", "sk-openai" }, .{ "server-key/llama", "none" } },
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = "{\"data\":[{\"id\":\"qwen4\"}]}" }},
    });
    defer rig.deinit();
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const target = ",\"account\":\"server-key\",\"server\":\"llama\"";
    const listed = try remote.target("fetch_models", &instance, target);
    defer listed.deinit();
    try rig.waitFor(&.{.{ .status = "Drinky fetched the model list of server-key/llama." }});
}

test "a remote model fetch shows its caption, refuses messages, and reports its end" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = accounts.testing.planStore("first"),
        .replies = &.{
            .{ .stall = &stall },
            .{ .body = application.testing.plan_models_body },
            .{ .body = "{\"data\":[]}" },
            .{ .status = .bad_request },
            .{ .body = "{\"data\":[]}" },
        },
    });
    defer rig.deinit();
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    const account = ",\"account\":\"openai-plan\"";
    const canceled = try remote.target("fetch_models", &instance, account);
    defer canceled.deinit();
    try stall.reached.wait(std.testing.io);
    const fetch_caption = "Model fetch: openai-plan · Esc: Cancel";
    try rig.keys("draft\r");
    try rig.waitFor(&.{
        .{ .text = fetch_caption },
        .{ .status = fetch_message_notice },
        .{ .editor = "draft" },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .absent = fetch_caption },
        .{ .status = fetch_cancel_notice },
        .{ .editor = "draft" },
    });
    try std.testing.expect(stall.canceled);
    try expectFetchOutcome(&remote, &instance, try canceled.text("operation"), &.{
        .outcome = "canceled",
    });
    const listed = try remote.target("fetch_models", &instance, account);
    defer listed.deinit();
    try rig.waitFor(&.{
        .{ .status = "Drinky fetched the model list of openai-plan." },
        .{ .editor = "draft" },
    });
    try expectFetchOutcome(&remote, &instance, try listed.text("operation"), &.{
        .outcome = "listed",
    });
    const models = try remote.target("list_models", &instance, account);
    defer models.deinit();
    const first = (try mcp.testing.member(models.content, "models")).array.items[0];
    try std.testing.expectEqualStrings("gpt-next", (try mcp.testing.member(first, "model")).string);
    const failed = try remote.target("fetch_models", &instance, account);
    defer failed.deinit();
    try rig.waitFor(&.{
        .{ .absent = fetch_caption },
        .{ .text = "Drinky could not fetch the model list of openai-plan" },
    });
    try expectFetchOutcome(&remote, &instance, try failed.text("operation"), &.{
        .outcome = "failed",
        .cause = "ModelListRequestFailed",
    });
}

fn expectFetchOutcome(
    remote: *mcp.testing.Client,
    instance: *const mcp.discovery.Id,
    operation: []const u8,
    expected: *const struct { outcome: []const u8, cause: ?[]const u8 = null },
) !void {
    const rest = try std.testing.allocator.print(",\"operation\":\"{s}\"", .{operation});
    defer std.testing.allocator.free(rest);
    const ended = try remote.target("get_operation", instance, rest);
    defer ended.deinit();
    try std.testing.expectEqualStrings("ended", try ended.text("status"));
    try std.testing.expectEqualStrings(expected.outcome, try ended.text("outcome"));
    const cause = expected.cause orelse
        return std.testing.expectError(error.TestExpectedMember, ended.text("cause"));
    try std.testing.expectEqualStrings(cause, try ended.text("cause"));
}

test "a remote clear keeps the draft and names the MCP client, and a terminal clear does not" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    const remote_clear_notice = "An MCP client cleared the conversation.";
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("First task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("/new\r");
    try rig.waitFor(&.{ .{ .absent = "done" }, .{ .absent = remote_clear_notice } });
    try rig.keys("Second task.\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    try rig.keys("draft");
    const cleared = try remote.target("new_conversation", &instance, "");
    defer cleared.deinit();
    try std.testing.expect(!cleared.failed);
    try rig.waitFor(&.{
        .{ .absent = "done" },
        .{ .status = remote_clear_notice },
        .{ .editor = "draft" },
    });
    const turns = try remote.target("list_turns", &instance, "");
    defer turns.deinit();
    const listed = (try mcp.testing.member(turns.content, "turns")).array.items;
    try std.testing.expectEqual(@as(usize, 0), listed.len);
}

test "the status line shows MCP access while it is on and keeps it across a snapshot" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai-api-key", "key" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    const model_label = "Model: openai-api-key/gpt-5.6-sol";
    const access_label = "MCP: on · " ++ model_label;
    try rig.waitFor(&.{ .{ .status = model_label }, .{ .absent = "MCP:" } });
    try rig.keys("/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    try rig.keys("x");
    try rig.waitFor(&.{ .{ .status = access_label }, .{ .editor = "x" } });
    try rig.keys("\x7f/mcp\r");
    try rig.waitFor(&.{.{ .status = "MCP access is off." }});
    try rig.keys("x");
    try rig.waitFor(&.{ .{ .status = model_label }, .{ .absent = "MCP:" } });
    try rig.keys("\x7f/mcp\r");
    try rig.waitFor(&.{.{ .status = access_on }});
    try rig.keys("\x04");
    try rig.finish();
    _ = rig.app.controller.submit(&.snapshot);
    try rig.app.screen.paint(rig.device.window, .{ .awake_ms = 0, .boot_ms = 0 }, &null);
    try rig.expectSees(&.{.{ .status = access_label }});
}

test "the startup config turns on MCP access, keeps the sign-in notice, and /mcp turns it off" {
    var rig: Rig = undefined;
    try rig.init(&.{ .config = "{\"interface\":{\"mcp_access\":true}}" });
    defer rig.deinit();
    try rig.waitFor(&.{
        .{ .text = "Sign in · ↑/↓" },
        .{ .status = "Select an account to sign in." },
    });
    var remote: mcp.testing.Client = undefined;
    remote.init(rig.mcp_directory);
    defer remote.deinit();
    const instance = try remote.instance(rig.directory);
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = "Sign in · ↑/↓" }});
    try rig.keys("x");
    try rig.waitFor(&.{ .{ .status = "MCP: on · " }, .{ .editor = "x" } });
    try rig.keys("\x7f/mcp\r");
    try rig.waitFor(&.{.{ .status = "MCP access is off." }});
    const revoked = try remote.target("get_state", &instance, "");
    defer revoked.deinit();
    try std.testing.expectEqualStrings(
        "unknown_instance",
        (try mcp.testing.member(revoked.content, "failure")).string,
    );
}
