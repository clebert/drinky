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
const fetch_cancel_notice = "You canceled the model fetch.";
const login_callback_controls = "Enter: Replay callback URL · Esc: Cancel";
const key_controls = "Enter: Save key · Esc: Cancel";
const cancel_controls = "Esc: Cancel";
const context_caption: ui.Caption = .{
    .title = "Turn paused: context can overflow",
    .controls = reference.context_controls,
    .separate_controls = true,
};
const retry_caption: ui.Caption = .{
    .title = "Failed turn",
    .controls = "Ctrl+N: Try again · Esc: Dismiss",
    .rows_max = Screen.editor_caption_rows_max,
};
const removal_caption: ui.Caption = .{
    .title = "Canceled turn",
    .controls = "Ctrl+N: Edit last prompt · Esc: Keep turn",
    .rows_max = Screen.editor_caption_rows_max,
};
const edit_hint = "Ctrl+N: Edit";
const cancel_hint = "Esc: Cancel turn";
const waiting_controls = edit_hint ++ ui.paint.separator ++ cancel_hint;
const intro_text = blk: {
    var line: []const u8 = "";
    for (reference.key_hints) |hint| line = line ++ hint ++ ui.paint.separator;
    break :blk line ++ reference.line(.help) ++ ": Commands";
};
const escape_wait_ms = 50;
const sign_in_prefix = "Sign in: ";
const sign_out_prefix = "Sign out: ";
const waiting_prefix = "Waiting messages: ";
const work_title_bytes_max = @max(
    @max(sign_in_prefix.len, sign_out_prefix.len) + target_bytes_max,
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
input_context: InputContext = .{},
input_mutex: std.Io.Mutex = .init,
partial_target: InputTarget = .none,
work: application.State.Work = .idle,
offer: application.State.Offer = .none,
dirty: bool = false,
ctrl_c_ms_last: ?i64 = null,
ctrl_d_ms_last: i64 = -reference.repeat_window_ms,
waiting_end_ms: i64 = -reference.repeat_window_ms,
escape: ?PendingEscape = null,
queue: std.Io.Queue(UiEvent),
queue_buffer: [queue_capacity]UiEvent = undefined,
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
resume_owner: ?ResumeOwner = null,
quitting: bool = false,
kept: ?Kept = null,
draft_due: ?DraftDue = null,

const Options = struct {
    working_directory: []const u8,
    home: []const u8,
    device: terminal.Device,
    environment: *const std.process.Environ.Map,
    environ: std.process.Environ = .empty,
    herdr: ?Herdr.Endpoint = null,
    transport: ?application.Transport = null,
    browser: ?application.Browser = null,
    loopback: ?application.Loopback = null,
    saving: application.Saving = .unresumable,
    draft: ?[]const u8 = null,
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
const Batch = enum { idle, ticked, disconnected };

const InputTarget = union(enum) { none, command: u64, pause: u64 };
const InputContext = struct { epoch: u64 = 0, target: InputTarget = .none };

const UiEvent = union(enum) {
    keys: struct { bytes: []u8, context: InputContext },
    mail: application.Mail,
    tick: u64,
    resize,
    disconnected,
    fn deinit(self: *const UiEvent, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .keys => |keys| gpa.free(keys.bytes),
            .mail => |*mail| mail.deinit(gpa),
            .tick, .resize, .disconnected => {},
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
    picker,
    picker_fetch,
    page,
    sign_in: application.State.SignIn,
    sign_out: u64,
    key: usize,
};

const KeyStep = struct { account: usize, server: ?application.ServerName, draft: ui.Editor };

const Origin = enum { line, help };

const PendingEscape = struct { deadline_ms: i64, mode: Mode };

const Exit = enum { escape, ctrl_c, ctrl_d };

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

const Kept = struct { draft_hash: u64, verbose: bool, raw: bool, edits: u64 };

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
    resume_moved,
};

const Confirmation = union(enum) {
    message,
    quit,
    clear,
    retry,
    removal: u64,
    rewind: u64,
    remove_key: usize,
    cancel,

    fn confirms(self: Confirmation, event: *const terminal.Input.Key) bool {
        return switch (self) {
            .message, .rewind, .remove_key => event.* == .enter,
            .quit => event.* == .ctrl and event.ctrl == 'd',
            .clear => event.* == .ctrl and event.ctrl == 'c',
            .retry, .removal => event.* == .ctrl and event.ctrl == 'n',
            .cancel => event.* == .escape,
        };
    }
};

const sink_vtable: application.Sink.VTable = .{ .emit = emitApplicationEvent };
const mailbox_vtable: application.Mailbox.VTable = .{ .post = postMail };

fn emitApplicationEvent(ptr: *anyopaque, event: *const application.Event) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.dirty = true;
    self.applyEvent(event) catch |err| switch (err) {
        error.OutOfMemory => application.support.outOfMemory(),
    };
}
fn postMail(ptr: *anyopaque, mail: application.Mail) void {
    const self: *App = @ptrCast(@alignCast(ptr));
    self.queue.putOneUncancelable(self.io, .{ .mail = mail }) catch mail.deinit(self.gpa);
}

pub fn init(self: *App, gpa: std.mem.Allocator, io: std.Io, options: *const Options) !void {
    self.* = .{
        .gpa = gpa,
        .io = io,
        .device = options.device,
        .controller = undefined,
        .screen = .init(gpa, options.device.writer(), application.reference.effort_default),
        .input = .init(gpa),
        .queue = undefined,
        .herdr = .init(io),
        .working_directory = options.working_directory,
        .project_row = !paneShowsProject(options),
        .resume_owner = options.resume_owner,
    };
    self.screen.verbose = (application.Settings{}).verbose;
    self.screen.intro = intro_text;
    self.queue = .init(&self.queue_buffer);
    errdefer self.screen.deinit();
    errdefer self.input.deinit();
    const frontend: application.Frontend = .{
        .instructions = describe.terminal_instructions,
        .reference = describe.document,
        .context_warning = wording.contextWarning,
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
        self.queue.close(self.io);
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
    if (options.draft) |draft| {
        self.screen.setDraft(draft) catch |err| switch (err) {
            error.OutOfMemory, error.Overflow => return error.OutOfMemory,
            error.PasteAtomSplit => unreachable,
        };
    }
    _ = self.controller.submit(&.snapshot);
    try self.settle();
}
fn paneShowsProject(options: *const Options) bool {
    if (options.herdr != null) return true;
    const program = options.environment.get("TERM_PROGRAM") orelse return false;
    return std.mem.eql(u8, program, "rex");
}
pub fn deinit(self: *App) void {
    self.queue.close(self.io);
    self.closeFlow();
    self.closeKeyStep();
    self.controller.destroy();
    self.drainQueue();
    self.herdr.deinit();
    self.gpa.free(self.home_directory);
    self.gpa.free(self.directory_label);
    self.screen.deinit();
    self.input.deinit();
}
pub fn run(self: *App) !void {
    defer self.stopTasks();
    defer self.prepareTerminalExit();
    try self.keepInterface(.at_once);
    try self.refresh();
    try self.reportProgramStatus();
    try self.reportResume();
    self.frame_grid = .reset(self.nowNs());

    self.input_future = try self.io.concurrent(readInput, .{self});
    self.resize_future = try self.io.concurrent(readResize, .{self});
    try self.armWake();
    try self.runLoop();
}

fn prepareTerminalExit(self: *App) void {
    if (self.quitting) {
        self.clearResume() catch {};
    } else {
        self.keepInterface(.at_once) catch application.support.outOfMemory();
        while (self.controller.savePending()) {
            self.finishEvent(self.queue.getOne(self.io) catch break);
        }
    }
    self.device.setAlternateScreen(false) catch return;
    self.screen.parkCursor() catch {};
    if (self.program_status == null) return;
    const writer = self.device.writer();
    writer.writeAll(terminal.escape.program_status_reset) catch return;
    writer.flush() catch {};
}

fn reportResume(self: *App) !void {
    const owner = self.resume_owner orelse return;
    const path = self.controller.resumeFile() orelse return self.clearResume();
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

fn clearResume(self: *App) std.Io.Writer.Error!void {
    const owner = self.resume_owner orelse return;
    const writer = self.device.writer();
    try program_resume.writeClear(writer, &self.resumeOwner(&owner));
    try writer.flush();
}

fn keepInterface(self: *App, timing: KeepTiming) !void {
    if (self.controller.sessionFile() == null or self.work == .sign_in) {
        self.draft_due = null;
        return;
    }
    const editor = if (self.key_step) |*step| &step.draft else &self.screen.editor;
    const hash = editor.draftHash();
    const verbose = self.screen.verbose;
    const raw = self.screen.raw;
    const typed = if (self.kept) |kept| typed: {
        if (kept.draft_hash == hash and kept.verbose == verbose and kept.raw == raw) {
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
    const draft = try editor.expanded(.draft);
    defer self.gpa.free(draft);
    _ = self.controller.submit(&.{ .keep_interface = .{
        .draft = draft,
        .verbose = verbose,
        .raw = raw,
    } });
    self.kept = .{ .draft_hash = hash, .verbose = verbose, .raw = raw, .edits = self.edits };
    self.draft_due = null;
}

fn reportProgramStatus(self: *App) !void {
    const status = self.programStatus();
    self.herdr.sync(switch (status) {
        .working => .working,
        .sign_in => .blocked,
        .idle, .done, .failed => if (self.offer == .retry) .blocked else .idle,
    });
    if (self.program_status == status) return;
    const writer = self.device.writer();
    try writer.writeAll(status.sequence());
    try writer.flush();
    self.program_status = status;
}

fn programStatus(self: *const App) ProgramStatus {
    return switch (self.work) {
        .turn, .sign_out, .fetch => .working,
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

fn stopTasks(self: *App) void {
    self.queue.close(self.io);
    if (self.input_future != null) self.device.stopInput();
    self.cancelFuture(&self.input_future);
    self.cancelFuture(&self.resize_future);
    self.cancelTick();
}

fn cancelFuture(self: *App, maybe_future: *?std.Io.Future(void)) void {
    if (maybe_future.*) |*future| {
        future.cancel(self.io);
        maybe_future.* = null;
    }
}

fn drainQueue(self: *App) void {
    while (true) {
        const event = self.queue.getOneUncancelable(self.io) catch return;
        event.deinit(self.gpa);
    }
}

fn runLoop(self: *App) !void {
    var batch: [queue_capacity]UiEvent = undefined;
    while (true) {
        const count = self.queue.get(self.io, &batch, 1) catch |err| switch (err) {
            error.Closed, error.Canceled => break,
        };
        const result = try self.applyBatch(batch[0..count]);
        if (result == .disconnected) return;
        if (!self.quitting) try self.flushEscape();
        try self.reportProgramStatus();
        if (self.quitting) return;
        try self.keepInterface(.{ .after_typing = self.nowMs() });
        if (result == .ticked) {
            const woke = self.awaitTick() == .wake;
            self.expireNotice();
            const activity_changed = self.screen.advanceFrame();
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
        self.confirmation = null;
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

fn replaceInputContext(self: *App, context: InputContext) void {
    self.input_mutex.lockUncancelable(self.io);
    defer self.input_mutex.unlock(self.io);
    self.input_context = context;
}

fn readInput(self: *App) void {
    var buffer: [4096]u8 = undefined;
    while (true) {
        const event = self.readKeys(&buffer) catch |err| switch (err) {
            error.Canceled => return,
            else => {
                self.queue.putOne(self.io, .disconnected) catch {};
                return;
            },
        };
        self.queue.putOne(self.io, event) catch {
            event.deinit(self.gpa);
            return;
        };
    }
}

fn readKeys(self: *App, buffer: []u8) std.Io.File.ReadStreamingError!UiEvent {
    try self.device.waitInput();
    try self.input_mutex.lock(self.io);
    defer self.input_mutex.unlock(self.io);
    const count = try self.device.read(buffer);
    return self.keyEvent(buffer[0..count]) catch application.support.outOfMemory();
}

fn keyEvent(self: *const App, bytes: []const u8) error{OutOfMemory}!UiEvent {
    return .{ .keys = .{ .bytes = try self.gpa.dupe(u8, bytes), .context = self.input_context } };
}

fn handleKeys(self: *App, keys: *const @FieldType(UiEvent, "keys")) !void {
    const shown = keys.context.target;
    var target: InputTarget = if (self.input.hasPending() and
        !std.meta.eql(self.partial_target, shown)) .none else shown;
    try self.input.feed(keys.bytes);
    while (self.input.next()) |event| {
        const before = std.meta.activeTag(self.mode());
        try self.handleKey(&event, target);
        target = shown;
        if (self.quitting) return;
        try self.settle();
        if (before != std.meta.activeTag(self.mode()) and exitOf(&event) != null) {
            while (self.input.next()) |_| {}
            self.input.discardPendingPaste();
            break;
        }
    }
    self.partial_target = target;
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
    try self.handleKey(&.escape, .none);
    try self.settle();
}

fn mode(self: *const App) Mode {
    if (self.screen.widget == .page) return .page;
    if (self.flow) |*flow| return if (flow.fetch == null) .picker else .picker_fetch;
    return switch (self.work) {
        .idle => if (self.key_step) |*step| .{ .key = step.account } else .prompt,
        .turn => |turn| .{ .turn = turn.operation },
        .fetch => unreachable,
        .sign_in => |sign_in| .{ .sign_in = sign_in },
        .sign_out => |sign_out| .{ .sign_out = sign_out.operation },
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
    self.kept = null;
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
        .up => editor.moveUp(Screen.normalizedSize(self.windowSize()).columns),
        .down => editor.moveDown(Screen.normalizedSize(self.windowSize()).columns),
        .home => editor.moveHome(),
        .end => editor.moveEnd(),
        .shift_enter => try editor.insert("\n"),
        .tab => {
            const current = self.mode();
            if (current != .prompt and current != .turn) return false;
            const line = editor.visible();
            if (editor.caret != line.len) return false;
            const suffix = command.completionSuffix(line, current == .turn) orelse return false;
            try editor.insert(suffix);
        },
        .ctrl => |letter| switch (letter) {
            'j' => try editor.insert("\n"),
            else => return false,
        },
        .enter,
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
    if (self.ctrl_c_ms_last) |last| {
        if (now - last < reference.repeat_window_ms) return self.quit();
    }
    self.clearDraft();
    self.ctrl_c_ms_last = now;
}

fn quit(self: *App) void {
    self.ctrl_c_ms_last = null;
    self.confirmation = null;
    self.quitting = true;
}

fn quitOrWarn(self: *App) !void {
    const draft = !self.draftEmpty();
    const recent_exit = self.nowMs() - self.ctrl_d_ms_last < reference.repeat_window_ms;
    if (self.armed(.quit) or (!draft and !recent_exit)) return self.quit();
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

fn windowSize(self: *const App) terminal.View.Size {
    return self.device.size() orelse .{ .columns = self.screen.columns, .rows = self.screen.rows };
}

fn refresh(self: *App) !void {
    const size = self.windowSize();
    try self.device.setAlternateScreen(self.mode() == .page);
    try self.device.setMouseReport(self.mode() == .picker);
    const time = self.screenTime();
    try self.screen.paint(size, time, &self.caption());
    self.painted_boot_ms = time.boot_ms;
    const target: InputTarget = if (self.pausedTurn()) |operation|
        .{ .pause = operation }
    else if (self.screen.shownCommandId()) |id|
        .{ .command = id }
    else
        .none;
    if (!std.meta.eql(target, self.input_context.target)) self.replaceInputContext(.{
        .epoch = self.input_context.epoch,
        .target = target,
    });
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

fn caption(self: *App) ?ui.Caption {
    return switch (self.mode()) {
        .sign_in => |sign_in| .{
            .title = self.work_title[0..self.work_title_length],
            .controls = if (sign_in.callback) login_callback_controls else cancel_controls,
            .rows_max = Screen.editor_caption_rows_max,
        },
        .sign_out => .{
            .title = self.work_title[0..self.work_title_length],
            .controls = reference.sign_out_controls,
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
            .removal => removal_caption,
        },
        .turn => self.turnCaption(),
        .picker, .picker_fetch, .page => null,
    };
}
fn pausedTurn(self: *const App) ?u64 {
    if (self.work != .turn or !self.work.turn.context_paused) return null;
    return self.work.turn.operation;
}
fn turnCaption(self: *App) ?ui.Caption {
    if (self.pausedTurn() != null) return context_caption;
    if (waitingOf(&self.work) == 0) return null;
    return .{
        .title = self.work_title[0..self.work_title_length],
        .controls = waiting_controls,
        .rows_max = Screen.editor_caption_rows_max,
    };
}
fn waitingOf(work: *const application.State.Work) usize {
    return switch (work.*) {
        .turn => |turn| turn.waiting,
        .idle, .sign_in, .sign_out, .fetch => 0,
    };
}

fn finishEvent(self: *App, event: UiEvent) void {
    if (event == .mail) self.controller.receive(event.mail) else event.deinit(self.gpa);
}

fn applyBatch(self: *App, events: []const UiEvent) !Batch {
    var applied_count: usize = 0;
    errdefer for (events[applied_count..]) |event| self.finishEvent(event);
    var result: Batch = .idle;
    for (events) |event| {
        applied_count += 1;
        switch (event) {
            .tick => |id| if (self.tick) |*tick| {
                if (tick.id == id and result != .disconnected) result = .ticked;
            },
            .resize => self.dirty = true,
            .disconnected => result = .disconnected,
            .keys => |*keys| {
                defer self.gpa.free(keys.bytes);
                if (self.quitting or keys.context.epoch != self.input_context.epoch) {
                    try self.input.feed(keys.bytes);
                    self.input.discard();
                    continue;
                }
                self.dirty = true;
                self.unseen = null;
                _ = self.controller.submit(&.refresh_project);
                try self.handleKeys(keys);
            },
            .mail => |mail| {
                self.controller.receive(mail);
                try self.settle();
            },
        }
    }
    if (self.quitting and !self.controller.submit(&.end_session).accepted()) {
        self.quitting = false;
        self.replaceInputContext(.{ .epoch = self.input_context.epoch +% 1 });
        self.input.discard();
        self.escape = null;
        try self.settle();
        try self.reportNotice(
            .failure,
            "Drinky could not quit. Check the session file and try again.",
            .{},
        );
    }
    return result;
}
fn applyEvent(self: *App, event: *const application.Event) !void {
    try self.screen.applyEvent(event);
    switch (event.*) {
        .snapshot => |*snapshot| try self.applySnapshot(snapshot),
        .state => |*value| {
            self.adopt(value);
            try self.screen.applyState(value);
        },
        .paste_replayed => if (self.paste_edits == self.edits) self.clearDraft(),
        .sign_in_ended => |ended| self.postpone(.{ .sign_in = ended }),
        .fetch_ended => |ended| self.postpone(.{ .fetch = ended }),
        .no_account => |*failure| {
            if (failure.*) |*unloaded| {
                const message = try wording.accountUnloaded(self.gpa, unloaded, .session);
                defer message.deinit(self.gpa);
                try self.screen.addStartupFailure(message.content);
            }
            self.postpone(.no_account);
        },
        .session_moved => self.postpone(.resume_moved),
        .turn_ended => |*ended| self.unseen = unseenOfTurn(ended),
        .messages_returned => |texts| try self.returnDraft(texts),
        .clear_conversation,
        .append_record,
        .record_text,
        .replace_record,
        .remove_records,
        .live,
        .statistics,
        .display,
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
            .resume_moved => try self.reportResume(),
        }
    }
    self.pending_count = 0;
}
fn finishFetch(self: *App, ended: *const application.Event.FetchEnd) !void {
    const flow = if (self.flow) |*flow| flow else return;
    const fetch = flow.fetch orelse return;
    if (fetch.operation != ended.operation) return;
    flow.fetch = null;
    if (!fetch.canceled) {
        if (ended.listed) return self.showStep(flow.step, &.{});
        return self.closeFlow();
    }
    try self.showStep(flow.step, &.{});
    try self.reportNotice(.information, fetch_cancel_notice, .{});
}
fn applySnapshot(self: *App, snapshot: *const application.Snapshot) !void {
    try self.screen.restore(snapshot);
    if (self.home_directory.len == 0) {
        self.screen.verbose = snapshot.settings.verbose;
        self.screen.raw = snapshot.settings.raw;
        try self.restoreDraft(snapshot);

        const home = try self.gpa.dupe(u8, snapshot.home_directory);
        errdefer self.gpa.free(home);
        if (self.project_row) {
            self.directory_label = try ui.status.directoryLabel(self.gpa, &.{
                .path = self.working_directory,
                .home = home,
            });
            self.screen.directory_shown = self.directory_label;
        }
        self.home_directory = home;
        self.screen.display_roots = .{
            .working_directory = self.working_directory,
            .home_directory = home,
        };
    }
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
    if (waitingOf(&self.work) > 0 and waitingOf(&value.work) == 0)
        self.waiting_end_ms = self.nowMs();
    self.work = value.work;
    self.offer = value.offer;
    switch (value.work) {
        .sign_in => |*sign_in| self.setAccountTitle(
            sign_in_prefix,
            sign_in.account,
            serverText(&sign_in.server),
        ),
        .sign_out => |sign_out| self.setAccountTitle(sign_out_prefix, sign_out.account, null),
        .turn => |turn| {
            const title = if (turn.waiting == 1)
                std.fmt.bufPrint(&self.work_title, "Waiting message", .{})
            else
                std.fmt.bufPrint(&self.work_title, waiting_prefix ++ "{d}", .{turn.waiting});
            self.work_title_length = (title catch unreachable).len;
        },
        .idle, .fetch => {},
    }
}
fn setAccountTitle(
    self: *App,
    comptime prefix: []const u8,
    account: usize,
    server: ?[]const u8,
) void {
    const title = std.fmt.bufPrint(
        &self.work_title,
        prefix ++ "{f}",
        .{format.Target{ .account = account, .server = server }},
    ) catch unreachable;
    self.work_title_length = title.len;
}
fn send(self: *App, value: *const application.Command) !application.Response {
    const response = self.controller.submit(value);
    const refusal = response.refusal orelse return response;
    const message = try wording.refusal(self.gpa, value, &refusal) orelse return response;
    self.showMessage(message);
    return response;
}
fn submit(self: *App) !void {
    const current = self.mode();
    switch (current) {
        .key => |account| return self.submitKey(account),
        .prompt, .turn, .picker, .picker_fetch, .page, .sign_in, .sign_out => {},
    }
    const confirmed = self.armed(.message);
    self.confirmation = null;
    if (self.screen.editor.blank()) return;
    const text = try self.screen.editor.expanded(.submission);
    defer self.gpa.free(text);
    switch (current) {
        .sign_in => |sign_in| {
            const response = try self.send(&.{ .submit_callback = .{
                .operation = sign_in.operation,
                .line = text,
            } });
            if (response.accepted()) self.paste_edits = self.edits;
        },
        .prompt, .turn => if (confirmed)
            try self.sendMessage(text)
        else
            try self.submitLine(text, current == .turn),
        .picker, .picker_fetch, .page, .sign_out, .key => unreachable,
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
    const text = try self.screen.editor.expanded(.submission);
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
    self.setAccountTitle(sign_in_prefix, account, serverText(&self.key_step.?.server));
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
    self.showMessage(try wording.event(self.gpa, &.{ .sign_in_failed = failure }));
}
fn submitLine(self: *App, line: []const u8, during_turn: bool) !void {
    const input = command.parse(line) orelse return self.sendMessage(line);
    switch (try input.resolve(self.gpa, self.controller.listSkills(), during_turn)) {
        .command => |value| try self.runCommand(value, .line),
        .skill => |skill| {
            const response = try self.send(&.{ .invoke_skill = skill });
            if (response.accepted()) self.clearDraft();
        },
        .invalid => |message| self.confirm(.message, message),
        .unavailable, .help => |message| self.showMessage(message),
    }
}
fn sendMessage(self: *App, line: []const u8) !void {
    const value: application.Command = switch (self.mode()) {
        .turn => |operation| .{ .wait_message = .{ .operation = operation, .text = line } },
        .prompt, .picker, .picker_fetch, .page, .sign_in, .key => .{ .send_message = line },
        .sign_out => unreachable,
    };
    const response = try self.send(&value);
    const refusal = response.refusal orelse return self.clearDraft();
    if (refusal == .busy) try self.reportNotice(.information, turn_message_notice, .{});
}
fn runCommand(self: *App, value: reference.Command, origin: Origin) !void {
    switch (value) {
        .effort => try self.openCommandStep(.effort, origin),
        .help => try self.openCommandStep(.help, origin),
        .login => try self.openCommandStep(.login, origin),
        .logout => try self.openCheckedStep(.logout, origin),
        .model => try self.openCheckedStep(.model, origin),
        .rewind => try self.openCheckedStep(.rewind, origin),
        .skill => {
            const skills = self.controller.listSkills();
            for (skills) |*skill| {
                if (skill.user_invocable) return self.openCommandStep(.skill, origin);
            }
            self.closeFlow();
            const message = if (skills.len == 0)
                "Drinky found no skill."
            else
                "No skill appears in the picker. Use /skill:name instead.";
            try self.reportNotice(.warning, "{s}", .{message});
        },
        .new => {
            self.closeFlow();
            const accepted = (try self.send(&.new_conversation)).accepted();
            if (accepted and origin == .line) self.clearDraft();
        },
        .raw => {
            self.closeFlow();
            self.screen.toggleRaw();
            try self.reportNotice(
                .information,
                "Raw scrollback is {s}.",
                .{if (self.screen.raw) "on" else "off"},
            );
            if (origin == .line) self.clearDraft();
        },
        .session => {
            self.closeFlow();
            if (origin == .line) self.clearDraft();
            var notice = try self.copySessionCommand();
            notice.survives_turn_end = true;
            self.showMessage(notice);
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
            const maybe_combined = if (documents.system_header) |header|
                try std.mem.concat(self.gpa, u8, &.{ header, "\n\n", documents.system_prompt })
            else
                null;
            defer if (maybe_combined) |combined| self.gpa.free(combined);
            const page = maybe_combined orelse documents.system_prompt;
            try self.screen.openPage(&.{ .title = "System prompt", .content = page });
            if (origin == .line) self.clearDraft();
        },
        .verbose => {
            self.closeFlow();
            try self.toggleVerbose();
            if (origin == .line) self.clearDraft();
        },
    }
}
fn openCommandStep(self: *App, step: Flow.Step, origin: Origin) !void {
    switch (origin) {
        .line => {
            try self.startFlow(step);
            if (self.flow != null) self.clearDraft();
        },
        .help => try self.openStep(step),
    }
}
fn openCheckedStep(self: *App, checked: CheckedStep, origin: Origin) !void {
    if (self.work != .idle) return self.closeFlow();
    const step: Flow.Step = switch (checked) {
        .model => .vendor,
        .logout => .logout,
        .rewind => .rewind,
    };
    try self.openCommandStep(step, origin);
    if (self.flow != null) return;
    switch (checked) {
        .model => try self.reportNotice(
            .failure,
            "Sign in to an account before you select a model.",
            .{},
        ),
        .logout => try self.reportNotice(.failure, "No accounts are signed in.", .{}),
        .rewind => try self.reportNotice(.warning, "No prompts are in the conversation.", .{}),
    }
}
fn copySessionCommand(self: *App) !ui.Message {
    try self.keepInterface(.at_once);
    const session = self.controller.savedSession() catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => |cause| return ui.Message.print(
            self.gpa,
            .warning,
            "Drinky could not check the session file because of error {s}.",
            .{@errorName(cause)},
        ),
    };
    const path = switch (session) {
        .none => return ui.Message.print(self.gpa, .information, "This session has no file.", .{}),
        .unsaved => return ui.Message.print(
            self.gpa,
            .warning,
            "Drinky has not saved the current state of this session.",
            .{},
        ),
        .saved => |path| path,
    };
    var line: std.Io.Writer.Allocating = .init(self.gpa);
    defer line.deinit();
    command_line.writeResume(self.gpa, &line.writer, path) catch return error.OutOfMemory;
    const writer = self.device.writer();
    terminal.escape.copyToClipboard(writer, line.written()) catch return ui.Message.print(
        self.gpa,
        .warning,
        "Drinky could not copy the resume command.",
        .{},
    );
    return ui.Message.print(self.gpa, .information, "Drinky copied the resume command.", .{});
}
fn toggleVerbose(self: *App) !void {
    self.screen.setVerbose(!self.screen.verbose);
    try self.reportNotice(
        .information,
        "Verbose output is {s}.",
        .{if (self.screen.verbose) "on" else "off"},
    );
}
fn startFlow(self: *App, step: Flow.Step) !void {
    self.closeFlow();
    self.flow = .init(self.gpa);
    try self.showStep(Flow.resolve(self.controller, step), &.{});
}
fn openStep(self: *App, step: Flow.Step) !void {
    const flow = &self.flow.?;
    const resolved = Flow.resolve(self.controller, step);
    if (!std.meta.eql(flow.step, resolved)) flow.push(self.screen.activePicker().?.position());
    try self.showStep(resolved, &.{});
}
fn showStep(
    self: *App,
    step: Flow.Step,
    options: *const struct { position: ?ui.Picker.Position = null },
) !void {
    const flow = &self.flow.?;
    const shown = try flow.show(self.controller, &self.screen.choice, step);
    if (shown.options.len == 0) return self.closeFlow();
    try self.screen.openPicker(&.{
        .title = shown.title,
        .options = shown.options,
        .current = shown.current,
        .preselected = shown.preselected,
        .position = options.position,
        .can_step_back = flow.depth > 0,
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
    try self.showStep(Flow.resolve(self.controller, entry.step), &.{ .position = entry.position });
}
fn selectRow(self: *App) !void {
    const flow = &self.flow.?;
    const item = flow.target(self.screen.activePicker().?.cursor().?);
    switch (item) {
        .command => |value| try self.runCommand(value, .help),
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
        .model => |row| {
            defer self.closeFlow();
            _ = try self.send(&.{ .select_model = .{ .account = row.account, .model = row.name } });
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
                .login => _ = try self.send(&.{ .select_account = account }),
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
    }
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
            const response = try self.send(&.{ .remove_last_prompt = removal.turn });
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
fn handleExit(self: *App, exit: Exit, notice_shown: bool) !void {
    const current = self.mode();
    if (exit == .ctrl_d and current != .prompt) self.ctrl_d_ms_last = self.nowMs();
    const editing = switch (current) {
        .prompt, .turn, .sign_out, .key => true,
        .sign_in => self.key_step == null,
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
    if (exit == .escape and current == .turn and !self.armed(.cancel)) {
        if (notice_shown) return;
        if (!self.draftEmpty()) {
            try self.reportNotice(.warning, turn_cancel_notice, .{});
            self.confirmation = .cancel;
            return;
        }
    }
    switch (current) {
        .prompt => switch (exit) {
            .escape => _ = try self.send(&.dismiss_offer),
            .ctrl_c => self.clearOrQuit(),
            .ctrl_d => try self.quitOrWarn(),
        },
        .picker => try self.backFlow(),
        .picker_fetch => try self.cancelFetch(),
        .turn, .sign_out => |operation| try self.cancelWork(operation),
        .sign_in => |sign_in| try self.cancelWork(sign_in.operation),
        .key => |account| try self.cancelKeyStep(account),
        .page => self.screen.closePage(),
    }
}
fn handleKey(self: *App, event: *const terminal.Input.Key, target: InputTarget) !void {
    if (exitOf(event) != .ctrl_c or self.mode() != .prompt) self.ctrl_c_ms_last = null;
    const wheel = event.* == .wheel_up or event.* == .wheel_down;
    if (wheel and self.mode() != .picker) return;
    self.disarm(event);
    const notice_shown = self.screen.notice != null;
    self.screen.clearNotice();
    if (notice_shown and self.confirmation == null)
        _ = self.controller.submit(&.{ .dismiss_notice = self.screen.notice_id });
    if (exitOf(event)) |exit| return self.handleExit(exit, notice_shown);
    if (self.work == .sign_in and self.key_step != null) return;
    switch (self.mode()) {
        .prompt, .turn, .sign_in, .key => {
            if (try self.editKey(event)) return;
            switch (event.*) {
                .enter => try self.submit(),
                .ctrl => |letter| switch (letter) {
                    'n' => switch (self.mode()) {
                        .prompt => try self.takeOffer(),
                        .turn => |operation| try self.returnMessages(operation),
                        .sign_in, .key => {},
                        .picker, .picker_fetch, .page, .sign_out => unreachable,
                    },
                    'r', 't' => if (target == .pause and self.pausedTurn() == target.pause) {
                        _ = try self.send(&.{ .resolve_context = .{
                            .operation = target.pause,
                            .decision = if (letter == 'r') .proceed else .handoff,
                        } });
                    },
                    'k' => switch (self.mode()) {
                        .turn => |operation| if (target == .command) {
                            const id = target.command;
                            if (self.screen.shownCommandId() != id) return;
                            _ = try self.send(&.{ .stop_command = .{
                                .operation = operation,
                                .command_id = id,
                            } });
                        },
                        .prompt, .sign_in, .key => {},
                        .picker, .picker_fetch, .page, .sign_out => unreachable,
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
                .escape => unreachable,
                .char,
                .ctrl,
                .paste,
                .shift_enter,
                .tab,
                .backspace,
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
        .sign_out => _ = try self.editKey(event),
        .picker_fetch => {},
        .page => {
            const page = self.screen.activePage() orelse return;
            const size: terminal.View.Size = .{
                .columns = self.screen.columns,
                .rows = self.screen.rows,
            };
            switch (event.*) {
                .up => page.moveUp(size),
                .down => page.moveDown(size),
                .page_up => page.pageUp(size),
                .page_down => page.pageDown(size),
                .home => page.moveHome(),
                .end => page.moveEnd(size),
                .char => |codepoint| switch (codepoint) {
                    'm', 'M' => page.toggleSource(size),
                    else => {},
                },
                .escape => unreachable,
                .enter,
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
    self.showMessage(try ui.Message.print(self.gpa, severity, template, args));
}
fn showMessage(self: *App, message: ui.Message) void {
    if (self.armed(.message)) self.confirmation = null;
    self.screen.setNotice(message);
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
    var environment: std.process.Environ.Map = .init(gpa);
    defer environment.deinit();
    var device: terminal.testing.FakeDevice = undefined;
    try device.init(gpa, io, .{ .columns = 80, .rows = 24 });
    defer device.deinit();
    var app: App = undefined;
    try app.init(gpa, io, &.{
        .working_directory = tree.root,
        .home = tree.root,
        .environment = &environment,
        .device = device.device(),
        .herdr = .{ .socket_path = "/unused", .pane_id = "p1" },
        .executable_error = .{ .cause = "FileNotFound", .resume_lost = resume_lost },
    });
    defer app.deinit();
    const executable = "⚠ Drinky could not find the path of its executable because of error " ++
        "FileNotFound. The model cannot start a subagent.";
    const failures = [_][]const u8{
        if (resume_lost)
            executable ++ " A restart of the terminal cannot resume this session."
        else
            executable,
        "⚠ Drinky could not start the state reports to Herdr because of error " ++
            "ConcurrencyUnavailable.",
    };
    for (0..2) |_| {
        const blocks = app.screen.transcript.block_list.items;
        try std.testing.expect(blocks.len > failures.len);
        for (failures, blocks[1..][0..failures.len]) |text, *block| {
            const event = &block.content.event;
            try std.testing.expectEqual(.@"error", event.role);
            try std.testing.expectEqualStrings(text, event.text);
        }
        try std.testing.expectEqualStrings(
            "Select an account to sign in.",
            app.screen.notice.?.content,
        );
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
            .keys = &.{.{ "openai", "sk-openai" }},
            .variables = &.{.{ "TERM_PROGRAM", case[0] }},
            .model = "gpt-5.6-sol",
            .herdr = case[1],
        });
        defer rig.deinit();
        try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
        const place = "~" ++ ui.paint.separator;
        try std.testing.expectEqual(case[2], try rig.seesAll(&.{.{ .status = place }}));
    }
}

test "startup keeps shell scrollback, and a verbosity toggle clears it" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .history = core.text.repeat("Shell history line.\r\n", 60),
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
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

test "a wrapped startup warning keeps the full message and the shell history" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .config = "{\"interface\":{\"window_pages\":1},\"mystery\":1}",
        .window = .{ .columns = 40, .rows = 6 },
        .history = "$ seq 5\r\n1\r\n2\r\n3\r\n4\r\n5\r\n$ drinky\r\n",
    });
    defer rig.deinit();
    try rig.device.waitFrame(0);

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const output = try rig.device.outputBytes(gpa);
    const text = try terminal.testing.plainText(gpa, output);
    const warning = try gpa.print(
        "⚠ Drinky ignored the unknown config key \"mystery\" in {s}/.drinky/config.json.",
        .{rig.directory},
    );
    try testing.expectContains(text, warning);
    try rig.expectSees(&.{.{ .rows = &.{ "$ seq 5", "$ drinky", "⚠ Drinky ignored" } }});
}

test "raw scrollback preserves source lines, shows the tool state, and keeps the work summary" {
    const prompt = "How can a narrow terminal display this prompt without changing its text?";
    const paragraph = "**This sentence must stay on one source line when the terminal wraps it.**";
    const call = "read {\"path\":\"sample/file.md\",\"offset\":1}";
    const thinking = "**Read the example**";
    const stream = "data: {\"type\":\"response.reasoning_summary_text.delta\"," ++
        "\"item_id\":\"rs_1\",\"summary_index\":0,\"delta\":\"" ++ thinking ++ "\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"item\":{" ++
        "\"id\":\"fc_1\",\"type\":\"function_call\",\"status\":\"completed\"," ++
        "\"call_id\":\"call_1\"," ++
        "\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"sample/file.md\\\"," ++
        "\\\"offset\\\":1}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .window = .{ .columns = 64, .rows = 30 },
        .replies = &.{ .{ .body = stream }, .{
            .body = providers.testing.replyStream(paragraph ++ "\\n\\n- final item"),
        } },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
    try rig.keys(prompt ++ "\r");
    try rig.waitFor(&.{ .{ .text = "final item" }, .{ .activity = false } });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const rows = (try rig.device.snapshot(arena.allocator())).rows;
    const index = rowWith(rows, "Work · Total: ") orelse return error.TestExpectedSummary;
    const summary = trimmed(rows[index]);
    try std.testing.expect(std.mem.endsWith(u8, summary, " · Tools: 1"));

    try rig.keysUntilIdle("/raw\r");
    try rig.expectSees(&.{
        .{ .status = "Raw scrollback is on." },
        .{ .text = "**This sentence" },
        .{ .line = summary },
        .{ .absent = thinking },
        .{ .absent = call },
        .{ .editor = "" },
    });
    const quiet = try rig.device.outputBytes(gpa);
    defer gpa.free(quiet);
    const raw = quiet[std.mem.findLast(u8, quiet, terminal.escape.screen_reset).?..];
    const plain = try terminal.testing.plainText(gpa, raw);
    defer gpa.free(plain);
    try std.testing.expect(std.mem.find(u8, raw, "\x1b[35mHow can") != null);
    try std.testing.expect(std.mem.find(u8, plain, "\r\n" ++ prompt ++ "\r\n") != null);
    try std.testing.expect(std.mem.find(u8, plain, paragraph ++ "\r\n\r\n- final item") != null);

    try rig.keys("/verbose\r");
    try rig.waitFor(&.{
        .{ .line = thinking },
        .{ .line = "Tool: read (failed) · File: sample/file.md" },
        .{ .line = call },
        .{ .text = "Error: Drinky could not read sample/file.md" },
    });
    const verbose = try rig.device.outputBytes(gpa);
    defer gpa.free(verbose);
    try std.testing.expect(std.mem.find(u8, verbose, "\x1b[2;39m\x1b[3m" ++ thinking) != null);

    try rig.keys("/raw\r");
    try rig.waitFor(&.{ .{ .status = "Raw scrollback is off." }, .{ .absent = call } });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
}

test "terminal turns use frontend instructions and append replies to the transcript" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});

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

const removal_warning = "Press Ctrl+N again to remove the last prompt. Tool changes stay.";
const rewind_warning = "Press Enter again to rewind. Tool changes stay.";

const Rig = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]const u8,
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
    loop_thread: std.atomic.Value(std.Thread.Id),
    loop_waits: std.atomic.Value(u32),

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

    const LoopState = union(enum) {
        busy,
        idle,
        frame: i64,
    };

    const Options = struct {
        start: bool = true,
        history: []const u8 = "",
        variables: []const [2][]const u8 = &.{},
        keys: []const [2][]const u8 = &.{},
        store: ?[]const u8 = null,
        config: ?[]const u8 = null,
        files: []const [2][]const u8 = &.{},
        replies: []const providers.testing.FakeTransport.Reply = &.{},
        model: ?[]const u8 = null,
        model_accounts: []const usize = &.{accounts.testing.openai},
        window: terminal.View.Size = .{ .columns = 160, .rows = 40 },
        herdr: ?Herdr.Endpoint = null,
        saving: application.Saving = .unresumable,
        draft: ?[]const u8 = null,
        resume_owner: ?ResumeOwner = null,
    };

    const frame_interval_ms = @divExact(FrameGrid.interval_ns, std.time.ns_per_ms);
    const resize_frames_max = 1024;
    const change_frames_max = 32;
    const idle_ms_max = 5_000;

    fn init(self: *Rig, options: *const Rig.Options) !void {
        const gpa = std.testing.allocator;
        self.clock.init(gpa);
        errdefer self.clock.deinit();
        self.delivery_thread = .init(0);
        self.queue_waiting = .unset;
        self.loop_thread = .init(0);
        self.loop_waits = .init(0);
        self.clock.vtable.futexWaitUncancelable = waitUncancelable;
        self.clock.vtable.futexWait = waitCancelable;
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
            try self.tmp.dir.createDirPath(io, parent_path);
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

        try self.app.init(gpa, io, &.{
            .working_directory = self.directory,
            .home = self.directory,
            .device = self.device.device(),
            .environment = &self.environment,
            .herdr = options.herdr,
            .transport = self.transport.transport(),
            .browser = self.browser.browser(),
            .loopback = self.loopback.loopback(),
            .saving = options.saving,
            .draft = options.draft,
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

    fn waitCancelable(
        userdata: ?*anyopaque,
        pointer: *const u32,
        expected: u32,
        timeout: std.Io.Timeout,
    ) std.Io.Cancelable!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const clock: *testing.Clock = @fieldParentPtr("threaded", threaded);
        const self: *Rig = @alignCast(@fieldParentPtr("clock", clock));
        if (self.loop_thread.load(.acquire) == std.Thread.getCurrentId()) {
            _ = self.loop_waits.fetchAdd(1, .release);
            threaded.io().futexWake(u32, &self.loop_waits.raw, std.math.maxInt(u32));
        }
        return threaded.io().futexWaitTimeout(u32, pointer, expected, timeout);
    }

    fn writeConfig(self: *Rig, options: *const Rig.Options) !void {
        const io = std.testing.io;
        var directory = try self.tmp.dir.createDirPathOpen(io, ".drinky", .{});
        defer directory.close(io);
        const data = options.config orelse
            "{\"request\":{\"attempts_max\":2,\"delay_ms_initial\":0,\"delay_ms_max\":0}}";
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
        self.loop_thread.store(std.Thread.getCurrentId(), .release);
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

    fn keysUntilIdle(self: *Rig, bytes: []const u8) !void {
        try self.keys(bytes);
        try self.untilIdle();
    }

    fn untilIdle(self: *Rig) !void {
        try application.support.timeout(std.testing.io, idle_ms_max, waitIdle, .{self}, null);
    }

    fn waitIdle(self: *Rig) std.Io.Cancelable!void {
        while (true) {
            const observed = self.loop_waits.load(.acquire);
            switch (self.loopState()) {
                .busy => {},
                .idle => return,
                .frame => |deadline_ms| self.advanceTo(deadline_ms),
            }
            try std.testing.io.futexWait(u32, &self.loop_waits.raw, observed);
        }
    }

    fn loopState(self: *Rig) LoopState {
        const queue = &self.app.queue.type_erased;
        const io = self.clock.io();
        queue.mutex.lockUncancelable(io);
        defer queue.mutex.unlock(io);
        if (queue.getters.first == null) return .busy;
        const tick = self.app.tick orelse return .idle;
        const deadline_ns = self.app.frame_grid.deadline_ns;
        return switch (tick.purpose) {
            .wake => .idle,
            .frame => .{ .frame = @intCast(@divFloor(deadline_ns, std.time.ns_per_ms)) },
        };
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
        const caption_row = try gpa.print("Sign in: {s} · ", .{id});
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

test "Ctrl+R updates the context warning, runs calls and suppresses pauses for one turn" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .window = .{ .columns = 100, .rows = 35 },
        .replies = &.{
            .{ .body = application.testing.callStream("read", 352_000) },
            .{ .body = application.testing.callStream("write", 384_000) },
            .{ .body = application.testing.callStream("read", 395_000) },
            .{ .body = providers.testing.replyStream("Finished.") },
            .{ .body = application.testing.callStream("write", 390_000) },
        },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
    try rig.keys("Fix it.\r\x12");
    const warning = "Approximately 48,000 tokens remain in the context window.";
    const updated = "Approximately 16,000 tokens remain in the context window.";
    try rig.waitFor(&.{
        .{ .line = "→ " ++ warning },
        .{ .line = "Turn paused: context can overflow" },
        .{ .line = "Ctrl+R: Continue · Ctrl+T: Handoff · Esc: Cancel turn" },
        .{ .activity = false },
    });
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try expectRequested(&rig, warning);
    try rig.keys("\x12\x14");
    try rig.waitFor(&.{
        .{ .rows = &.{ warning, updated, "Finished." } },
        .{ .activity = false },
        .{ .absent = context_caption.title },
    });
    try std.testing.expectEqual(4, rig.transport.requests.items.len);
    try testing.expectContains(rig.transport.requests.items[2], updated);
    try std.testing.expectEqual(2, std.mem.count(u8, rig.lastRequest(), "Approximately"));
    const result = "\"type\":\"function_call_output\"";
    try std.testing.expectEqual(3, std.mem.count(u8, rig.lastRequest(), result));
    try rig.keys("Next.\r");
    try rig.waitFor(&.{.{ .line = context_caption.title }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = canceled_turn_event },
        .{ .text = removal_caption_row },
        .{ .absent = context_caption.title },
    });
    try std.testing.expectEqual(5, rig.transport.requests.items.len);
}

test "Ctrl+T displays the handoff and preserves the draft and ordinary follow-up" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .window = .{ .columns = 34, .rows = 30 },
        .replies = &.{
            .{ .body = application.testing.callStream("write", 390_000) },
            .{ .body = providers.testing.replyStream("Next agent: check main.zig.") },
            .{ .body = application.testing.write_call_stream },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("Review main.\rFollow up.");
    try rig.waitFor(&.{
        .{ .rows = &.{ context_caption.title, "Ctrl+R: Continue", "Esc: Cancel turn" } },
        .{ .text = "Ctrl+T: Handoff" },
        .{ .editor = "Follow up." },
    });
    try rig.keys("\x14");
    try rig.waitFor(&.{
        .{ .text = "Next agent: check main.zig." },
        .{ .absent = context_caption.title },
        .{ .activity = false },
        .{ .editor = "Follow up." },
    });
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try expectRequested(&rig, "Review main.");
    try expectRequested(&rig, "original goal, user decisions, constraints, completed work");
    try expectRequested(&rig, "relevant files, verification results, outstanding questions");
    try expectRequested(&rig, "and next steps");
    try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "call_1") == null);
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .line = "done" }, .{ .activity = false } });
    try std.testing.expectEqual(4, rig.transport.requests.items.len);
    try expectRequested(&rig, "Next agent: check main.zig.");
    try expectRequested(&rig, "Follow up.");
    try expectRequested(&rig, "\"type\":\"function_call_output\"");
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "ℹ Attempt 1 failed.", overloaded_event } },
        .{ .text = retry_caption_row },
        .{ .activity = false },
        .{ .editor = "" },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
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
        .keys = &.{.{ "openai", "sk-openai" }},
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

test "after Esc, Ctrl+N returns only the last joined message before the waiting text and draft" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = application.testing.describe_call_stream, .hold = &hold },
        .{ .body = application.testing.write_call_stream },
        .{ .stall = &stall },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);

    try rig.keys("fix it\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("also\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("use blue\r");
    try rig.waitFor(&.{.{ .text = "Waiting messages: 2" }});
    hold.released.set(std.testing.io);
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{
        .{ .rows = &.{ "fix it", "also", "use blue" } },
        .{ .absent = "Waiting message" },
    });
    try rig.keys("later\r");
    try rig.waitFor(&.{.{ .text = "Waiting message · " }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = removal_caption_row },
        .{ .activity = false },
        .{ .editor = "later" },
    });
    try std.testing.expect(stall.canceled);
    rig.clock.advance(reference.repeat_window_ms);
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
        .{ .rows = &.{ "fix it", "also" } },
        .{ .editor = "use blue\nlater\nx" },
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
        .keys = &.{.{ "openai", "sk-openai" }},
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

const demo_skill = [2][]const u8{
    ".agents/skills/demo/SKILL.md",
    "---\nname: demo\ndescription: Demo.\n---\nBody.\n",
};

test "a skill hidden from the picker stays in sources, required rules and explicit invocations" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .config =
        \\{"required_skills":[{"glob":"**/*.zig","skill":"demo"}]}
        ,
        .files = &.{.{
            ".agents/skills/demo/SKILL.md",
            "---\nname: demo\ndescription: Demo.\nuser-invocable: false\n---\nDemo instructions.\n",
        }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();

    try rig.keys("/sources\r");
    try rig.waitFor(&.{.{ .rows = &.{ "demo · Scope:", "**/*.zig · Skill: demo · File:" } }});
    try rig.keys("\x04");
    try rig.waitFor(&.{.{ .alternate_screen = false }});

    try rig.keys("/skill\r");
    try rig.waitFor(&.{
        .{ .status = "No skill appears in the picker. Use /skill:name instead." },
        .{ .editor = "/skill" },
    });
    try rig.keys(":demo apply it\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "Skill: demo", "apply it", "done" } },
        .{ .activity = false },
    });
    try expectRequested(&rig, "<name>demo</name>");
    try expectRequested(&rig, "<required_skill pattern=");
    try expectRequested(&rig, "Demo instructions.\\n\\napply it");
}

test "Ctrl+N returns the command line of a canceled skill turn" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{.{ .stall = &stall }};
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .files = &.{demo_skill},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
    try keyed.init(&.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer keyed.deinit();
    try keyed.waitFor(&.{.{ .status = "Model: openai/none" }});
    try keyed.keys("hello\r");
    try keyed.waitFor(&.{
        .{ .status = "Select a model with /model before you send a message." },
        .{ .editor = "hello" },
    });
}

const effort_picker = "Effort · ↑/↓";

test "Tab completes only a unique command prefix at the end of the draft and keeps it editable" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "key" }},
        .files = &.{demo_skill},
    });
    defer rig.deinit();
    const cases = [_]struct { keys: []const u8, draft: []const u8 }{
        .{ .keys = "/ef\t", .draft = "/effort" },
        .{ .keys = "/sk\t:demo", .draft = "/skill:demo" },
        .{ .keys = "/ne\t", .draft = "/new" },
        .{ .keys = "/\t", .draft = "/" },
        .{ .keys = "/s\t", .draft = "/s" },
        .{ .keys = "/r\t", .draft = "/r" },
        .{ .keys = "/nope\t", .draft = "/nope" },
        .{ .keys = "/effort\t", .draft = "/effort" },
        .{ .keys = "/skill:\t", .draft = "/skill:" },
        .{ .keys = "/skill:de\t", .draft = "/skill:de" },
        .{ .keys = "/ef high\t", .draft = "/ef high" },
        .{ .keys = "text /ef\t", .draft = "text /ef" },
        .{ .keys = " /n\t", .draft = " /n" },
        .{ .keys = "draft\n/n\t", .draft = "draft\n/n" },
        .{ .keys = "/ef\x1b[D\t!", .draft = "/e!f" },
    };
    for (cases) |case| {
        _ = try rig.app.applyBatch(&.{try rig.app.keyEvent(case.keys)});
        try std.testing.expectEqualStrings(case.draft, rig.app.screen.editor.visible());
        _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x03")});
    }
}

test "prefixes use the existing command paths" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("/eff\r");
    try rig.waitFor(&.{.{ .text = effort_picker }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .absent = effort_picker }, .{ .editor = "" } });

    try rig.keys("/n\r");
    try rig.waitFor(&.{
        .{ .status = refusal_offer ++ " · Drinky does not recognize the command /n." },
        .{ .editor = "/n" },
        .{ .absent = "Command · ↑/↓" },
    });
    try rig.keys("e\r");
    try rig.waitFor(&.{
        .{ .status = refusal_offer ++ " · Drinky does not recognize the command /ne." },
        .{ .editor = "/ne" },
    });
}

test "a slash command opens its picker, a pick applies, and Esc leaves with a notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try completeTurnWithCacheReading(&rig);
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

fn completeTurnWithCacheReading(rig: *Rig) !void {
    try rig.keys("hello\r");
    try rig.waitFor(&.{
        .{ .rows = &.{ "hello", "done" } },
        .{ .activity = false },
        .{ .status = "Cache: 0%" },
    });
}

test "a reading that expires while a draft waits for its save leaves the idle screen" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
        .config = application.testing.config_resume,
        .saving = .resumable,
    });
    defer rig.deinit();
    try completeTurnWithCacheReading(&rig);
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
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try completeTurnWithCacheReading(&rig);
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
            .keys = &.{.{ "openai", "sk-openai" }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("/effort\r");
        try rig.waitFor(&.{.{ .text = effort_picker }});
        try rig.keys(case.key);
        try rig.waitFor(&.{.{ .status = case.notice }});
        try expectNoticeExpiry(&rig, case.notice);
        try rig.expectSees(&.{.{ .status = "Effort: xhigh" }});
        try rig.keys("\x04");
        try rig.finish();
        _ = rig.app.controller.submit(&.snapshot);
        try std.testing.expect(rig.app.screen.notice == null);
    }
}

const sleep_call_stream =
    "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\"," ++
    "\"type\":\"function_call\",\"status\":\"completed\",\"call_id\":\"call_1\"," ++
    "\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"sleep 600\\\"," ++
    "\\\"description\\\":\\\"Wait ten minutes\\\"}\"}}\n\n" ++
    "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";

fn expectMutedPaint(rig: *Rig, offset: *usize, expected: []const []const u8) !void {
    const output = try rig.device.outputBytes(std.testing.allocator);
    defer std.testing.allocator.free(output);
    const painted = output[offset.*..];
    try ui.testing.expectShows(painted, expected);
    try ui.testing.expectHides(painted, &.{ "\x1b[22;36mCtrl+", "\x1b[22;36mEsc:" });
    offset.* = output.len;
}

test "the Bash row offers a stop after a short delay, and Ctrl+K stops only the command" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = sleep_call_stream },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    try rig.keys("check\r");
    try rig.waitFor(&.{.{ .text = "Work: agent runs bash" }});
    try rig.expectSees(&.{
        .{ .absent = reference.stop_command_hint },
        .{ .absent = "Wait ten minutes" },
    });
    const accent = "\x1b[22;36m";
    const muted = "\x1b[2;39m";
    const reset = "\x1b[0m";
    const next_row = reset ++ "\r\n" ++ muted;
    const hint = ui.paint.separator ++ reference.stop_command_hint;
    var offset: usize = 0;
    rig.clock.advance(reference.command_stop_delay_ms - Rig.frame_interval_ms);
    try rig.waitFor(&.{
        .{ .text = "Bash: Wait ten minutes" },
        .{ .text = reference.stop_command_hint },
        .{ .absent = cancel_hint },
    });
    try expectMutedPaint(&rig, &offset, &.{reference.stop_command_hint});

    try rig.keys("Also.\r");
    try rig.waitFor(&.{.{ .line = "Waiting message" ++ ui.paint.separator ++ waiting_controls }});
    try expectMutedPaint(&rig, &offset, &.{
        accent ++ "Waiting message" ++ reset ++ muted ++ ui.paint.separator ++ waiting_controls,
    });

    try rig.device.resize(.{ .columns = 40, .rows = 30 });
    try rig.waitFor(&.{
        .{ .line = "Bash: Wait ten minutes" ++ hint },
        .{ .line = "Waiting message" },
        .{ .line = waiting_controls },
    });
    try expectMutedPaint(&rig, &offset, &.{
        accent ++ "Waiting message" ++ next_row ++ waiting_controls,
        muted ++ hint,
    });

    try rig.keys("And this.\r");
    try rig.waitFor(&.{
        .{ .line = "Waiting messages: 2" },
        .{ .line = waiting_controls },
    });
    try expectMutedPaint(&rig, &offset, &.{
        accent ++ "Waiting messages: 2" ++ next_row ++ waiting_controls,
    });

    try rig.device.resize(.{ .columns = 28, .rows = 30 });
    try rig.waitFor(&.{
        .{ .line = "Bash: Wait t…" ++ hint },
        .{ .line = "Waiting messages: 2" },
        .{ .line = edit_hint },
        .{ .line = cancel_hint },
    });
    try expectMutedPaint(&rig, &offset, &.{
        accent ++ "Waiting messages: 2" ++ next_row ++ edit_hint ++ next_row ++ cancel_hint,
    });

    try rig.device.resize(.{ .columns = 24, .rows = 30 });
    try rig.waitFor(&.{.{ .line = "Bash: Wa…" ++ hint }});

    try rig.device.resize(.{ .columns = 20, .rows = 30 });
    try rig.waitFor(&.{.{ .line = "Bash · Ctrl+K: Stop" }});
    try expectMutedPaint(&rig, &offset, &.{ muted ++ hint, "Bash" ++ reset ++ muted ++ hint });

    try rig.device.resize(.{ .columns = 18, .rows = 30 });
    try rig.waitFor(&.{.{ .line = "Bash: Wait ten mi…" }});
    try rig.expectSees(&.{.{ .absent = "Ctrl+K" }});

    try rig.keys("\x0b");
    try rig.waitFor(&.{
        .{ .text = "done" },
        .{ .activity = false },
        .{ .absent = "Ctrl+K" },
    });
    try expectRequested(&rig, "The user stopped the command after ");
    try expectRequested(&rig, "Also.");
}

test "a queued Ctrl+K cannot stop a command first shown after the read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    const first = try std.mem.replaceOwned(
        u8,
        allocator,
        sleep_call_stream,
        "sleep 600",
        "echo ready; kill -STOP $$",
    );
    const script = try allocator.print("cd .zig-cache/tmp/{s} && mkfifo gate && echo ready && " ++
        "read -r word <gate && echo $word", .{rig.tmp.sub_path});
    const second = try std.mem.replaceOwned(u8, allocator, sleep_call_stream, "sleep 600", script);
    rig.transport.replies = &.{
        .{ .body = first }, .{ .body = second }, .{ .body = providers.testing.reply_stream },
    };
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("check\r")});
    try waitBashOutput(&rig);
    try rig.app.refresh();
    const previous = rig.app.screen.shownCommandId().?;
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x0b")});
    try waitBashOutput(&rig);
    const io = rig.clock.io();
    rig.app.input_future = try io.concurrent(readInput, .{&rig.app});
    defer rig.app.stopTasks();
    try rig.keys("x\x0b\x1b[10");
    try rig.app.refresh();
    try std.testing.expect(rig.app.screen.shownCommandId().? != previous);
    try rig.keys("7;5uy");
    var queued: [queue_capacity]UiEvent = undefined;
    const count = try rig.app.queue.get(io, &queued, 0);
    _ = try rig.app.applyBatch(queued[0..count]);
    try std.testing.expectEqualStrings("xy", rig.app.screen.editor.visible());
    const gate = try rig.tmp.dir.openFile(std.testing.io, "gate", .{ .mode = .read_write });
    defer gate.close(std.testing.io);
    try gate.writeStreamingAll(std.testing.io, "completed\n");
    for (0..queue_capacity) |_| {
        if (rig.app.work == .idle) break;
        _ = try rig.app.applyBatch(&.{try rig.app.queue.getOne(rig.clock.io())});
    } else return error.TestExpectedTurnEnd;
    try expectRequested(&rig, "ready\\ncompleted");
}

fn waitBashOutput(rig: *Rig) !void {
    for (0..queue_capacity) |_| {
        const event = try rig.app.queue.getOne(rig.clock.io());
        const ready = event == .mail and event.mail == .session and
            event.mail.session == .tool_progress and
            event.mail.session.tool_progress.progress == .bash and
            event.mail.session.tool_progress.progress.bash.output_bytes > 0;
        _ = try rig.app.applyBatch(&.{event});
        if (rig.app.work == .idle) return error.TestExpectedCommand;
        if (ready) {
            rig.clock.advance(reference.command_stop_delay_ms);
            return;
        }
    }
    return error.TestExpectedCommand;
}

test "a picker rotates on wheel steps, Esc stops mouse reports, and later steps keep the notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .mouse_report = false }});

    try rig.keys("/effort\r");
    try rig.waitFor(&.{
        .{ .mouse_report = true },
        .{ .text = effort_picker },
        .{ .text = " > xhigh" },
    });
    try rig.keys("\x1b[<64;1;1M\x1b[<0;1;1M\x1b[<64;1;1M");
    try rig.waitFor(&.{.{ .rows = &.{ "   xhigh", "   max", "   low", " > medium", "   high" } }});
    try rig.keys("\x1b[<65;1;1M");
    try rig.waitFor(&.{.{ .rows = &.{ "   max", "   low", "   medium", " > high", "   xhigh" } }});

    const notice = "You canceled the effort selection.";
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .mouse_report = false },
        .{ .absent = effort_picker },
        .{ .status = notice },
    });
    try rig.keysUntilIdle("\x1b[<64;1;1M\x1b[<65;1;1M");
    try rig.expectSees(&.{.{ .status = notice }});
}

test "a pending callback submission cancels the active sign-in" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.startLoginOf(accounts.testing.anthropic_claude);
    try rig.keys("not a callback\r\x04");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-claude." },
        .{ .editor = "not a callback" },
    });
    try std.testing.expectEqual(@as(?u16, null), rig.loopback.listening());
}

test "a lone Esc waits 50 ms and repaints without a resize" {
    for ([_]i64{ 49, 50 }) |elapsed_ms| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai", "sk-openai" }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("/effort\r");
        try rig.waitFor(&.{.{ .text = effort_picker }});
        try rig.keysUntilIdle("\x00");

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
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try rig.keys("/effort\r");
    try rig.waitFor(&.{ .{ .text = effort_picker }, .{ .text = " > xhigh" } });
    try rig.keysUntilIdle("\x00");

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
    try rig.keysUntilIdle("\x00");
    try rig.expectSees(&.{ .{ .text = effort_picker }, .{ .text = " > high" } });
}

test "Ctrl+C and Ctrl+D in a picker end its command with its notice" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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

test "ambiguous prefixes keep the unknown command confirmation" {
    try expectCommandSentOnSecondEnter("/s");
}

test "a refused command line reaches the model on the next Enter" {
    try expectCommandSentOnSecondEnter("/nope");
}

fn expectCommandSentOnSecondEnter(comptime line: []const u8) !void {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys(line ++ "\r");
    try rig.waitFor(&.{
        .{ .status = refusal_offer ++ " · Drinky does not recognize the command " ++ line ++ "." },
        .{ .editor = line },
        .{ .absent = "Command · ↑/↓" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .rows = &.{ line, "done" } }, .{ .activity = false } });
    try expectRequested(&rig, "\"text\":\"" ++ line ++ "\"");
}

test "a dismissed command confirmation stays absent after a terminal snapshot" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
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

test "Tab completes /n and only Enter clears the conversation for the next request" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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

    try rig.keys("/n\t");
    try rig.waitFor(&.{
        .{ .editor = "/new" },
        .{ .rows = &.{ "first", "done" } },
        .{ .activity = false },
    });
    try rig.keys("\r");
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
        .{ .config = "{}", .verbose = false },
        .{ .config = "{\"interface\":{\"verbose\":true}}", .verbose = true },
        .{ .config = "{\"interface\":{\"verbose\":false}}", .verbose = false },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai", "sk-openai" }},
            .config = case.config,
            .replies = &.{.{ .body = body }},
            .model = "gpt-5.6-sol",
        });
        defer rig.deinit();
        try rig.keys("hello\r");
        const summary = "Work · Total: ";
        const shown = if (case.verbose) "visible thinking" else summary;
        const hidden = if (case.verbose) summary else "visible thinking";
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
            .{ .absent = "Work" },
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
        .keys = &.{.{ "openai", "sk-openai" }},
        .config = "{\"interface\":{\"verbose\":false}}",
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
        "{\"interface\":{\"verbose\":false}}",
        configured,
    );
}

test "during-turn prefixes reuse command draft handling" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);

    try rig.keys("/n\te\t");
    try rig.waitFor(&.{ .{ .editor = "/ne" }, .{ .activity = true } });
    try rig.keys("\x03/r\t");
    try rig.waitFor(&.{ .{ .editor = "/raw" }, .{ .activity = true } });
    try rig.keys("\x03/r\r");
    try rig.waitFor(&.{
        .{ .status = "Raw scrollback is on." },
        .{ .editor = "" },
        .{ .activity = true },
    });
    try rig.keys("/v\r");
    try rig.waitFor(&.{ .{ .status = "Verbose output is on." }, .{ .editor = "" } });
    try rig.keys("/h\r");
    try rig.waitFor(&.{
        .{ .status = "Commands during a turn: /raw, /session, /verbose." },
        .{ .editor = "/h" },
        .{ .activity = true },
    });
    try rig.keys("\x03");
    try rig.waitFor(&.{.{ .editor = "" }});

    try rig.keys("/effort\r");
    try rig.waitFor(&.{
        .{ .status = "The command /effort cannot run while a turn runs." },
        .{ .editor = "/effort" },
        .{ .absent = refusal_offer },
        .{ .activity = true },
    });
    try rig.keys("\x03/eff\r");
    try rig.waitFor(&.{
        .{ .status = refusal_offer },
        .{ .editor = "/eff" },
        .{ .activity = true },
    });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .activity = false }, .{ .editor = "/eff" } });
}

test "local commands run during a turn, and a second Enter sends an unknown command" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
    try rig.keys("\x03/s\t");
    try rig.waitFor(&.{ .{ .editor = "/session" }, .{ .activity = true } });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .status = "ℹ This session has no file." },
        .{ .editor = "" },
        .{ .activity = true },
    });
    try rig.keys("/\r");
    try rig.waitFor(&.{
        .{ .status = "Commands during a turn: /raw, /session, /verbose." },
        .{ .editor = "/" },
        .{ .activity = true },
    });
    try rig.keys("\x03/raw\r");
    try rig.waitFor(&.{
        .{ .status = "Raw scrollback is on." },
        .{ .editor = "" },
        .{ .activity = true },
    });
    try rig.keys("/nope\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = "Waiting message · " }, .{ .editor = "" } });
}

test "a refused line during a turn is not sent as a message after the turn ends" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{
            .{ .body = providers.testing.reply_stream, .hold = &hold },
            .{ .body = providers.testing.reply_stream },
        },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    try rig.keys("hello\r");
    try hold.reached.wait(std.testing.io);
    try rig.keys("/nope\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{
        .{ .text = "done" },
        .{ .activity = false },
        .{ .absent = refusal_offer },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
}

test "a waiting message returns on Ctrl+N or at the turn end, and Ctrl+D with the draft warns" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    const replies = [_]providers.testing.FakeTransport.Reply{
        .{ .body = providers.testing.reply_stream, .hold = &hold },
    };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
const anthropic_plan_caption = "Sign in: anthropic-claude · ";

fn urlParameter(url: []const u8, comptime name: []const u8) ![]const u8 {
    const start = (std.mem.find(u8, url, "&" ++ name ++ "=") orelse
        return error.TestExpectedParameter) + name.len + 2;
    const end = std.mem.findScalarPos(u8, url, start, '&') orelse url.len;
    return url[start..end];
}

test "a sign-in shows its URL, and a pasted callback line reaches its listener" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();

    try rig.startLoginOf(accounts.testing.anthropic_claude);
    try rig.waitFor(&.{.{ .rows = &.{
        "ℹ Open this URL to authorize the sign-in to anthropic-claude:",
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

test "ChatGPT sign-in explains how to repair an invalid entry and preserves the file" {
    const store = "{\"openai-chatgpt\":{}}";
    var rig: Rig = undefined;
    try rig.init(&.{ .store = store, .window = .{ .columns = 220, .rows = 40 } });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys(core.text.repeat("\x1b[B", accounts.testing.openai_chatgpt) ++ "\r");
    try rig.waitFor(&.{.{
        .text = "The openai-chatgpt entry in ~/.drinky/auth.json is invalid. " ++
            "Close all Drinky instances before you edit the file. Back up the file. " ++
            "Rename only that key to an unused name. Reopen Drinky and retry /login.",
    }});
    var buffer: [store.len + 1]u8 = undefined;
    const saved = try rig.tmp.dir.readFile(std.testing.io, ".drinky/auth.json", &buffer);
    try std.testing.expectEqualStrings(store, saved);
}

test "ChatGPT keeps a stray paste in the editor and accepts a matching denial" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{ .window = .{ .columns = 200, .rows = 40 } });
    defer rig.deinit();
    try rig.startLoginOf(accounts.testing.openai_chatgpt);
    const url = try rig.authorizationUrl();
    defer gpa.free(url);
    const state = try urlParameter(url, "state");
    const query = try gpa.print("code=a&client_id=b&state={s}", .{state});
    defer gpa.free(query);
    for ([_][]const u8{ query, "/auth/callback?code=a&client_id=b&state=other" }) |line| {
        try rig.keys(line);
        try rig.waitFor(&.{.{ .editor = line }});
        try rig.keys("\r");
        try rig.waitFor(&.{
            .{ .status = "The line is not the callback URL for the sign-in to openai-chatgpt." },
            .{ .editor = line },
        });
        try rig.keys("\x03");
        try rig.waitFor(&.{.{ .editor = "" }});
    }
    const denial = try gpa.print("/auth/callback?error=access_denied&state={s}\r", .{state});
    defer gpa.free(denial);
    try rig.keys(denial);
    try rig.waitFor(&.{ .{ .text = denied_login_event }, .{ .editor = "" } });
}

test "an unsaved OAuth login reports a failure and opens no model step" {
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

    try rig.startLoginOf(accounts.testing.anthropic_claude);
    const url = try rig.authorizationUrl();
    defer std.testing.allocator.free(url);
    const line = try std.testing.allocator.print(
        "http://localhost:53692/callback?code=abc&state={s}\r",
        .{try urlParameter(url, "state")},
    );
    defer std.testing.allocator.free(line);
    try rig.keys(line);
    try rig.waitFor(&.{
        .{ .text = "Drinky could not sign in because of error " },
        .{ .absent = "Drinky signed in to anthropic-claude." },
        .{ .absent = "The sign-in stays active until Drinky exits." },
        .{ .absent = "Model: anthropic-claude · ↑/↓" },
    });
}

test "a paste after the listener closed clears the editor with a notice" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    rig.loopback.refuses = true;

    try rig.startLoginOf(accounts.testing.anthropic_claude);
    try rig.keys("http://localhost:53692/callback?code=abc&state=any\r");
    try rig.waitFor(&.{
        .{ .status = "Drinky already received the response for the sign-in to anthropic-claude." },
        .{ .editor = "" },
        .{ .text = anthropic_plan_caption },
    });
}

test "an edit after a pasted callback keeps the draft when the callback arrives" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    rig.loopback.refuses = true;

    try rig.startLoginOf(accounts.testing.anthropic_claude);
    const callback = "http://localhost:53692/callback?code=abc&state=any";
    try rig.keys(callback ++ "\rx");
    try rig.waitFor(&.{
        .{ .status = "Drinky already received the response for the sign-in to anthropic-claude." },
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();

    try rig.keys("hello\r");
    try stall.reached.wait(std.testing.io);
    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .status = "Model: openai/" }, .{ .activity = true } });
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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
    for ([_][]const u8{ "\x1b", "\x04" }) |exit_key| {
        var rig: Rig = undefined;
        try rig.init(&.{});
        defer rig.deinit();
        try rig.startLoginOf(accounts.testing.anthropic_claude);
        try rig.keys("draft");
        try rig.keys(exit_key);
        try rig.waitFor(&.{
            .{ .text = "You canceled the sign-in to anthropic-claude." },
            .{ .absent = anthropic_plan_caption },
            .{ .editor = "draft" },
        });
    }
}

test "Ctrl+C in a sign-in clears the draft first and cancels at an empty editor" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.startLoginOf(accounts.testing.anthropic_claude);
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{ .{ .editor = "" }, .{ .text = anthropic_plan_caption } });
    try rig.keys("\x03");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-claude." },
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
        .keys = &.{.{ "openai", "sk-openai" }},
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

fn pickLoginFromOpenAi(rig: *Rig, comptime account: usize) !void {
    try rig.keys("/login\r");
    try rig.waitFor(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .text = " > openai" } });
    const steps = account - accounts.testing.openai;
    try rig.keys(core.text.repeat("\x1b[B", steps) ++ "\r");
}

const xai_key_caption = "Sign in: xai · Enter: Save key · Esc: Cancel";

fn openXaiKeyStep(rig: *Rig) !void {
    try pickLoginFromOpenAi(rig, accounts.testing.xai);
    try rig.waitFor(&.{ .{ .absent = "Sign in · ↑/↓" }, .{ .text = xai_key_caption } });
}

test "the login picker opens the key step with the saved key, and an unchanged key switches" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai", "sk-openai" }, .{ "xai", "xai" } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.waitFor(&.{.{ .editor = "xai" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
        .{ .status = "Model: xai/none" },
        .{ .text = "Drinky now uses xai. " ++
            "Fetch the model list of xai with /model." },
    });
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

test "a sign-in to a server opens the model list of that server" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}}}",
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = "{\"data\":[{\"id\":\"qwen4\"}]}" }},
    });
    defer rig.deinit();
    try pickLoginFromOpenAi(&rig, accounts.testing.server);
    try rig.waitFor(&.{.{ .text = "Server: server · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "Sign in: server/llama" }});
    try rig.keys("none\r");
    try rig.waitFor(&.{
        .{ .text = "Model: server/llama · ↑/↓" },
        .{ .text = "llama/qwen4" },
    });
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .text = "Server: server · ↑/↓" }});
}

test "a pick of the server account without servers names the key until a key press" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai", "sk-openai" }, .{ "server/llama", "none" } },
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try pickLoginFromOpenAi(&rig, accounts.testing.server);
    const hint = "Set servers in ~/.drinky/config.json. Then run /new to use server.";
    try rig.waitFor(&.{
        .{ .absent = "Sign in · ↑/↓" },
        .{ .absent = "Sign in: server" },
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
        .keys = &.{ .{ "openai", "sk-openai" }, .{ "server/llama", "none" } },
        .config = "{\"servers\":{\"llama\":{\"base_url\":\"http://a/v1\"}," ++
            "\"mlx\":{\"base_url\":\"http://b/v1\"}}}",
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    try pickLoginFromOpenAi(&rig, accounts.testing.server);
    try rig.waitFor(&.{
        .{ .text = "Server: server · ↑/↓" },
        .{ .text = " > llama" },
        .{ .text = "Signed in" },
        .{ .text = "mlx" },
    });
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{ .{ .text = "Sign in: server/mlx" }, .{ .editor = "" } });
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .absent = "Sign in: server/mlx" },
        .{ .status = "You canceled the sign-in to server/mlx." },
    });
}

test "a second 401 stops the turn and Ctrl+N uses the credential saved before that 401" {
    const io = std.testing.io;
    var first: providers.testing.FakeTransport.Hold = .{ .io = io };
    var second: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = accounts.testing.planStore("first"),
        .model = "gpt-5.6-sol",
        .model_accounts = &.{accounts.testing.openai_codex},
        .replies = &.{
            .{ .status = .unauthorized, .body = "{\"error\":{}}", .hold = &first },
            .{ .status = .unauthorized, .body = "{\"error\":{}}", .hold = &second },
            .{ .body = providers.testing.reply_stream },
        },
    });
    defer rig.deinit();
    defer first.released.set(io);
    defer second.released.set(io);
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/gpt-5.6-sol" }});
    try rig.keys("hello\r");
    try first.reached.wait(io);
    try expectRequested(&rig, "authorization: Bearer access-first\n");
    try accounts.testing.writeStore(io, &rig.tmp, accounts.testing.planStore("second"));
    first.released.set(io);
    try second.reached.wait(io);
    try expectRequested(&rig, "authorization: Bearer access-second\n");
    try accounts.testing.writeStore(io, &rig.tmp, accounts.testing.planStore("third"));
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    second.released.set(io);
    try rig.waitFor(&.{
        .{ .status = "Model: openai-codex/gpt-5.6-sol" },
        .{ .editor = "draft" },
        .{ .text = retry_caption_row },
        .{ .activity = false },
    });
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try rig.expectSees(&.{.{ .text = "Retry to check for a saved replacement." }});
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .rows = &.{ resent_event, "done" } }, .{ .activity = false } });
    try std.testing.expectEqual(3, rig.transport.requests.items.len);
    try expectRequested(&rig, "authorization: Bearer access-third\n");
}

test "a corrupt credential store requires repair before a failed turn can continue" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = application.testing.expired_plan_store,
        .model = "gpt-5.6-sol",
        .model_accounts = &.{accounts.testing.openai_codex},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .window = .{ .columns = 240, .rows = 40 },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/gpt-5.6-sol" }});
    try accounts.testing.writeStore(std.testing.io, &rig.tmp, "not json");
    try rig.keys("hello\r");
    try rig.waitFor(&.{.{ .text = retry_caption_row }});
    try rig.expectSees(&.{
        .{ .text = "Check that ~/.drinky/auth.json is a valid JSON object" },
        .{ .text = "that Drinky can read and write." },
    });
    try std.testing.expectEqual(0, rig.transport.requests.items.len);
    try accounts.testing.writeStore(std.testing.io, &rig.tmp, accounts.testing.planStore("second"));
    try rig.keys("\x0e");
    try rig.waitFor(&.{ .{ .rows = &.{ "hello", "done" } }, .{ .activity = false } });
    try expectRequested(&rig, "authorization: Bearer access-second");
}

test "the key step keeps the draft aside and returns it when the step ends" {
    var rig: Rig = undefined;
    try rig.init(&.{ .draft = "draft" });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "Sign in · ↑/↓" }});
    try rig.keys(core.text.repeat("\x1b[B", accounts.testing.xai) ++ "\r");
    try rig.waitFor(&.{ .{ .text = xai_key_caption }, .{ .editor = "" } });
    try rig.keys("/ef\t");
    try rig.waitFor(&.{.{ .editor = "/ef" }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{ .{ .absent = xai_key_caption }, .{ .editor = "draft" } });
}

test "the key check locks edits, and the key step keeps a refused key until Esc" {
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{ .{ .stall = &stall }, .{ .status = .unauthorized } },
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = xai_key_caption }, .{ .editor = "" } });
    try rig.keys("xai-bad\rmore");
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .text = "Sign in: xai · Esc: Cancel" }});
    try rig.expectSees(&.{.{ .editor = "xai-bad" }});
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
        .{ .status = "You canceled the sign-in to xai." },
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
    });
    try std.testing.expectEqual(@as(usize, 2), rig.transport.requests.items.len);
    try testing.expectContains(rig.transport.requests.items[1], "Bearer xai-bad\n");
}

test "a checked key signs in and opens the model step" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = "{\"data\":[{\"id\":\"grok-4.6\"}]}" },
            .{ .body = accounts.testing.metadataDocument("grok-4.6", "responses") },
        },
    });
    defer rig.deinit();
    try openXaiKeyStep(&rig);
    try rig.keys("xai-new\r");
    try rig.waitFor(&.{
        .{ .absent = xai_key_caption },
        .{ .text = "Model: xai · ↑/↓" },
        .{ .text = "Drinky signed in to xai." },
    });
}

test "an empty key step warns first and then removes the saved key" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{ .{ "openai", "sk-openai" }, .{ "xai", "xai" } },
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
        .{ .text = "Drinky signed out of xai." },
        .{ .absent = xai_key_caption },
        .{ .editor = "" },
    });
    try std.testing.expect(!rig.app.controller.listAccounts()[accounts.testing.xai]
        .authenticated);
}

test "the start reports each dropped config value and each notice" {
    const rule = "{\"glob\":\"*.md\",\"skill\":\"docs\"}";
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .config = "{\"default_effort\":\"turbo\",\"bash\":{\"timeout_ms\":1}," ++
            "\"interface\":{\"window_pages\":0}," ++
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
        .{ .text = "Drinky ignored the configured command timeout 1 because" },
        .{ .text = "Drinky ignored the configured window page count 0 because the count must " ++
            "be from 1 to 64. Drinky uses the default count of 8 pages." },
        .{ .text = "Drinky ignored the configured session retention of 0 days because the " ++
            "retention must be from 1 to 365 days. Drinky uses the default retention of 7 days." },
        .{ .text = "Drinky ignored the unknown config key \"mystery\" in " },
        .{ .text = "missing.md" },
        .{ .text = "because the YAML front matter is missing." },
        .{ .text = "Drinky used only the first 64 required skills in " },
    });

    var corrupt: Rig = undefined;
    try corrupt.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
    for ([_]usize{ 160, 40 }) |columns| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai", "sk-openai" }},
            .config = "{\"\\u001b[2J\":1}",
            .window = .{ .columns = columns, .rows = 40 },
        });
        defer rig.deinit();
        try rig.device.waitFrame(0);

        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const output = try rig.device.outputBytes(arena.allocator());
        const text = try terminal.testing.plainText(arena.allocator(), output);
        try testing.expectContains(text, "Drinky ignored the unknown config key \"\\x1b[2J\" in ");
        try std.testing.expect(std.mem.find(u8, output, "\x1b[2J") == null);
    }
}

test "the start reports an unknown key and a skipped directory of the sandbox file" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
    try rig.init(&.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("/system\r");
    try rig.waitFor(&.{.{ .alternate_screen = true }});
    try rig.keys("\x04abc");
    try rig.waitFor(&.{ .{ .alternate_screen = false }, .{ .editor = "" } });
    try rig.keys("abc");
    try rig.waitFor(&.{.{ .editor = "abc" }});
}

test "a page exit drops a split paste but preserves other split keys" {
    const cases = [_]struct { exit_read: []const u8, next_read: []const u8, draft: []const u8 }{
        .{
            .exit_read = "\x04" ++ terminal.escape.paste_begin ++ "pa",
            .next_read = "ste" ++ terminal.escape.paste_end ++ "x",
            .draft = "x",
        },
        .{ .exit_read = "\x04\x1bO", .next_read = "Dx", .draft = "x" },
        .{ .exit_read = "\x04\xc3", .next_read = "\xa9x", .draft = "éx" },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{ .start = false, .keys = &.{.{ "openai", "sk-openai" }} });
        defer rig.deinit();
        const app = &rig.app;
        _ = try app.applyBatch(&.{try app.keyEvent("/system\r")});
        try std.testing.expect(app.screen.activePage() != null);
        _ = try app.applyBatch(&.{try app.keyEvent(case.exit_read)});
        try std.testing.expect(app.screen.activePage() == null);
        _ = try app.applyBatch(&.{try app.keyEvent(case.next_read)});
        try std.testing.expectEqualStrings(case.draft, app.screen.editor.visible());
    }
}

test "an edit between two quick presses of Ctrl+C prevents a quit" {
    var rig: Rig = undefined;
    try rig.init(&.{ .start = false, .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("first\x03next\x03")});
    try std.testing.expect(!rig.app.quitting);
    try std.testing.expect(rig.app.draftEmpty());
}

test "Ctrl+C clears the draft, and a second Ctrl+C at once quits" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("draft");
    try rig.waitFor(&.{.{ .editor = "draft" }});
    try rig.keys("\x03");
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("\x03");
    try rig.finish();
}

const model_picker = "Model: openai · ↑/↓";

test "each exit ends a model fetch at its step, and an exit at the first step closes the picker" {
    var stalls: [3]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .{ .absent = "Model: openai · " },
        .{ .status = "You canceled the model selection." },
    });
}

test "a step back after a snapshot restores the scrolled and rotated command list" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "key" }},
        .window = .{ .columns = 80, .rows = 24 },
    });
    defer rig.deinit();
    const app = &rig.app;
    _ = try app.applyBatch(&.{try app.keyEvent("/help\r\x1b[A")});
    try app.refresh();
    const to_login = "\x1b[A" ++ core.text.repeat("\x1b[<65;1;1M", 3);
    _ = try app.applyBatch(&.{try app.keyEvent(to_login)});
    try app.refresh();
    try rig.expectSees(&.{.{ .text = " > /login" }});
    const parent = app.screen.activePicker().?.position();
    try std.testing.expect(parent.scroll > 0 and parent.rotation > 0);

    _ = try app.applyBatch(&.{try app.keyEvent("\r")});
    try std.testing.expect(app.controller.submit(&.snapshot).accepted());
    try app.refresh();
    try rig.expectSees(&.{.{ .text = "Sign in · ↑/↓" }});
    _ = try app.applyBatch(&.{try app.keyEvent("\x03")});
    try app.refresh();
    try std.testing.expectEqual(parent, app.screen.activePicker().?.position());
}

test "help keeps its command position across nested steps and fetch cancellations" {
    var stalls: [2]providers.testing.FakeTransport.Stall = @splat(.{ .io = std.testing.io });
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{ .{ .stall = &stalls[0] }, .{ .stall = &stalls[1] } },
    });
    defer rig.deinit();
    const help_caption = "Command · ↑/↓: Move · Enter: Select · Esc: Cancel";
    const model_caption = "Model: openai · ↑/↓: Move · Enter: Select · Esc: Back";
    try rig.keys("/help\r");
    try rig.waitFor(&.{.{ .text = help_caption }});
    try rig.keys(core.text.repeat("\x1b[B", 3));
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
    for ([_][]const u8{ "\x1b", "\x03", "\x04" }) |exit| {
        try rig.keys(exit);
        try rig.waitFor(&.{ .{ .text = help_caption }, .{ .text = " > /model" } });
        try rig.keys("\r");
        try rig.waitFor(&.{.{ .text = "Model: openai · ↑/↓" }});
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
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/none" }});
    try rig.keys("/model\r");
    try rig.waitFor(&.{
        .{ .text = "Model: openai-codex · ↑/↓" },
        .{ .line = " > Fetch the model list" },
    });
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .text = "Model: openai-codex · ↑/↓" },
        .{ .rows = &.{ " > Refresh the model list", "   gpt-next" } },
    });
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{
        .{ .absent = "Model: openai-codex · ↑/↓" },
        .{ .status = "Model: openai-codex/gpt-next" },
        .{ .text = "Drinky now uses openai-codex/gpt-next." },
    });
}

test "a model fetch reports a corrupt credential store before sign-in" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = application.testing.expired_plan_store,
        .window = .{ .columns = 240, .rows = 40 },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/none" }});
    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = "Model: openai-codex · ↑/↓" }});
    try accounts.testing.writeStore(std.testing.io, &rig.tmp, "not json");
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "error CredentialStoreFailed." }});
    try std.testing.expectEqual(0, rig.transport.requests.items.len);
    try rig.expectSees(&.{.{ .text = "Check that ~/.drinky/auth.json is a valid JSON object" }});
}

test "a rejected model fetch suggests a retry and keeps the account until sign-out" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = application.testing.expired_plan_store,
        .replies = &.{
            .{
                .status = .unauthorized,
                .body = "{\"error\":{\"code\":\"refresh_token_reused\"}}",
            },
        },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/none" }});
    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = "Model: openai-codex · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{.{ .text = "error TokenGrantRejected." }});
    try rig.expectSees(&.{
        .{ .text = "Retry to check for a saved replacement." },
        .{ .text = "/logout and then /login" },
        .{ .status = "Model: openai-codex/none" },
        .{ .absent = "Sign in · ↑/↓" },
    });
    try rig.keys("/logout\r");
    try rig.waitFor(&.{.{ .text = "Sign out · ↑/↓" }});
    try rig.keys("\r");
    try rig.startLoginOf(accounts.testing.openai_codex);
}

test "Esc on the models of an author returns to the author step at that author" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openrouter", "sk-or" }},
        .files = &.{.{
            ".drinky/models.json",
            "{\"openrouter\":{\"models\":[" ++
                "{\"name\":\"qwen/qwen-new\",\"context_window\":1}," ++
                "{\"name\":\"openai/gpt-new\",\"context_window\":1}," ++
                "{\"name\":\"openai/gpt-old\",\"context_window\":1}]}}",
        }},
    });
    defer rig.deinit();

    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = "Author: openrouter · " }});
    try rig.keys("\x1b[B\r");
    try rig.waitFor(&.{.{ .text = "Model: openrouter · " }});
    try rig.keys("\x1b");
    try rig.waitFor(&.{
        .{ .text = "Author: openrouter · " },
        .{ .text = " > openai · " },
    });
}

test "typing as logout ends keeps the revocation warning and any list removal warning" {
    try expectLogoutBatch(.removed, .bad_request);
    try expectLogoutBatch(.released_stale, .bad_request);
}

test "typing in the batch that ends logout keeps the local failure and the revocation result" {
    try expectLogoutBatch(.failed, .bad_request);
    try expectLogoutBatch(.failed, .ok);
}

fn expectLogoutBatch(
    local: enum { removed, released_stale, failed },
    status: std.http.Status,
) !void {
    const account = accounts.testing.openai_chatgpt;
    const io = std.testing.io;
    var hold: providers.testing.FakeTransport.Hold = .{ .io = io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .store = accounts.testing.ChatGpt.saved(.{ .generation = "old" }),
        .keys = &.{.{ "openai", "fallback" }},
        .files = &.{.{ ".drinky/models.json", "not json" }},
        .replies = &.{.{ .status = status, .hold = &hold }},
    });
    defer rig.deinit();
    defer hold.released.set(io);
    if (local == .failed) rig.clock.vtable.dirRename = application.testing.refuseCredentialRename;
    const response = try rig.app.send(&.{ .sign_out = .{ .account = account } });
    try std.testing.expect(response.operation != null);
    try hold.reached.wait(io);
    const path = try std.testing.allocator.print("{s}/.drinky/auth.json", .{rig.directory});
    defer std.testing.allocator.free(path);
    if (local == .released_stale) {
        try accounts.json_store.remove(std.testing.allocator, io, &.{
            .path = path,
            .key = accounts.Account.table[account].id,
        });
    }
    hold.released.set(io);
    _ = try rig.app.applyBatch(&.{
        try rig.app.queue.getOne(rig.clock.io()),
        try rig.app.keyEvent("x"),
    });
    try std.testing.expect(rig.app.work == .idle);
    try rig.app.refresh();
    try rig.expectSees(&.{.{ .editor = "x" }});
    const removed = "Drinky signed out of openai-chatgpt.";
    const cleanup = "Drinky could not remove the saved model list of openai-chatgpt " ++
        "because of error CorruptStore.";
    if (local != .removed) try rig.expectSees(&.{.{ .absent = cleanup }});
    switch (local) {
        .removed => {
            var auth = (try accounts.json_store.open(std.testing.allocator, io, path)).?;
            defer auth.deinit();
            try std.testing.expect(try auth.checkedEntry("openai-chatgpt") == null);
            try rig.expectSees(&.{
                .{ .text = removed ++ " Drinky now uses openai." },
                .{ .text = cleanup },
            });
        },
        .released_stale => try rig.expectSees(&.{
            .{ .text = "This instance released only the old registration for openai-chatgpt." },
            .{ .absent = removed },
        }),
        .failed => try rig.expectSees(&.{
            .{ .status = "Model: openai-chatgpt/none" },
            .{ .text = "could not remove the local registration for openai-chatgpt" },
            .{ .text = "because of error AccessDenied." },
            .{ .absent = removed },
        }),
    }
    const warning = "Drinky cannot confirm revocation.";
    const disconnect = "You can disconnect in ChatGPT Settings.";
    if (status == .ok) {
        try rig.expectSees(&.{
            .{ .text = "Drinky confirmed revocation." },
            .{ .absent = warning },
            .{ .absent = disconnect },
        });
    } else try rig.expectSees(&.{ .{ .text = warning }, .{ .text = disconnect } });
}

test "Ctrl+C clears the draft before it stops revocation and Esc and Ctrl+D keep the draft" {
    const logout_caption = "Sign out: openai-chatgpt · Esc: Stop remote revocation";
    for ([_][]const u8{ "\x1b", "\x03", "\x04" }) |exit| {
        const clear = exit[0] == '\x03';
        var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
        var rig: Rig = undefined;
        try rig.init(&.{
            .store = accounts.testing.ChatGpt.saved(.{ .generation = "old" }),
            .window = .{ .columns = 80, .rows = 30 },
            .replies = &.{.{ .stall = &stall }},
        });
        defer rig.deinit();
        try rig.waitFor(&.{.{ .status = "Model: openai-chatgpt/none" }});
        try rig.keys("/logout\r");
        try rig.waitFor(&.{.{ .text = "Sign out · ↑/↓" }});
        try rig.keys("\r");
        try stall.reached.wait(std.testing.io);
        try rig.waitFor(&.{.{ .text = logout_caption }});
        try rig.keys("Draft.");
        try rig.waitFor(&.{.{ .editor = "Draft." }});
        if (clear) {
            try rig.keys(exit);
            try rig.waitFor(&.{ .{ .editor = "" }, .{ .text = logout_caption } });
        }
        try rig.keys(exit);
        try rig.waitFor(&.{
            .{ .text = "Sign in · ↑/↓" },
            .{ .text = "Drinky cannot confirm revocation." },
            .{ .text = "You can disconnect in ChatGPT Settings." },
        });
        try std.testing.expect(stall.canceled);
        try rig.keys("\x1b");
        try rig.waitFor(&.{
            .{ .absent = "Sign in · ↑/↓" },
            .{ .editor = if (clear) "" else "Draft." },
        });
    }
}

test "/logout signs out of the chosen account and hands the session to the next one" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .store = accounts.testing.planStore("first"),
        .model = "gpt-5.6-sol",
        .model_accounts = &.{ accounts.testing.openai_codex, accounts.testing.openai },
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai-codex/gpt-5.6-sol" }});

    try rig.keys("/logout\r");
    try rig.waitFor(&.{.{ .text = "Sign out · ↑/↓" }});
    try rig.keys("\r");
    try rig.waitFor(&.{
        .{ .absent = "Sign out · ↑/↓" },
        .{ .status = "Model: openai/gpt-5.6-sol" },
        .{ .text = "Drinky signed out of openai-codex. " ++
            "Drinky now uses openai/gpt-5.6-sol." },
    });
}

const system_lead = "You are a coding assistant.";

test "a page on the alternate screen scrolls, toggles the source, and closes on Esc" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "anthropic-console", "sk-ant-api03" }},
        .model = "claude-fable-5",
        .model_accounts = &.{accounts.testing.anthropic_console},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: anthropic-console/claude-fable-5" }});
    try rig.keys("/system\r");
    try rig.waitFor(&.{
        .{ .text = "System prompt · Esc: Close" },
        .{ .rows = &.{ "You are Claude Code, Anthropic's official CLI for Claude.", system_lead } },
    });
}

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
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &replies,
        .model = "gpt-5.6-sol",
        .herdr = herdr.endpoint(),
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);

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
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "sk-openai" }},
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

test "Rex and Herdr report blocked while a sign-in waits" {
    const anthropic_plan = accounts.Account.index("anthropic-claude").?;
    var herdr: testing.FakeHerdr = undefined;
    try herdr.init(std.testing.allocator, std.testing.io);
    defer herdr.deinit();
    var serving = try std.testing.io.concurrent(testing.FakeHerdr.serve, .{ &herdr, 8 });
    defer _ = serving.cancel(std.testing.io) catch {};
    var rig: Rig = undefined;
    try rig.init(&.{ .herdr = herdr.endpoint() });
    defer rig.deinit();

    try expectHerdrState(&herdr, "idle");
    try rig.startLoginOf(anthropic_plan);
    try rig.waitFor(&.{.{ .text = anthropic_plan_caption }});
    try expectHerdrState(&herdr, "blocked");
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .absent = anthropic_plan_caption }});
    try expectHerdrState(&herdr, "idle");
    try expectProgramStatuses(
        &rig,
        &.{ idle_status, "state=blocked:kind=auth:app=drinky", idle_status },
    );
}

test "Rex and Herdr report working while a model fetch runs" {
    var herdr: testing.FakeHerdr = undefined;
    try herdr.init(std.testing.allocator, std.testing.io);
    defer herdr.deinit();
    var serving = try std.testing.io.concurrent(testing.FakeHerdr.serve, .{ &herdr, 8 });
    defer _ = serving.cancel(std.testing.io) catch {};
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .replies = &.{.{ .stall = &stall }},
        .herdr = herdr.endpoint(),
    });
    defer rig.deinit();

    try expectHerdrState(&herdr, "idle");
    try rig.keys("/model\r");
    try rig.waitFor(&.{.{ .text = model_picker }});
    try rig.keys("\r");
    try stall.reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .text = Flow.fetch_wait_text }});
    try expectHerdrState(&herdr, "working");
    try rig.keys("\x1b");
    try rig.waitFor(&.{.{ .status = "You canceled the model fetch." }});
    try expectHerdrState(&herdr, "idle");
    try expectProgramStatuses(&rig, &.{ idle_status, working_status, idle_status });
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
    var reports = try readReports(gpa, rig, .status);
    defer releaseReports(gpa, &reports);
    try std.testing.expectEqualDeep(expected, reports.items);
}

const test_owner: ResumeOwner = .{
    .token = "dummy-token-replace-me",
    .executable = "/usr/local/bin/drinky",
};

fn resumeReports(gpa: std.mem.Allocator, rig: *Rig) !Reports {
    return readReports(gpa, rig, .@"resume");
}

const Reports = struct { output: []const u8, items: []const []const u8 };

fn readReports(
    gpa: std.mem.Allocator,
    rig: *Rig,
    comptime kind: enum { status, @"resume", clipboard },
) !Reports {
    const prefix, const unterminated = switch (kind) {
        .clipboard => .{ "\x1b]52;c;", error.TestUnterminatedClipboardWrite },
        .status => .{ terminal.escape.program_status_set, error.TestUnterminatedProgramStatus },
        .@"resume" => .{ terminal.escape.program_resume_set, error.TestUnterminatedResumeReport },
    };
    const output = try rig.device.outputBytes(gpa);
    errdefer gpa.free(output);
    var items: std.ArrayList([]const u8) = .empty;
    errdefer items.deinit(gpa);
    var rest = output;
    while (std.mem.find(u8, rest, prefix)) |start| {
        const body = rest[start + prefix.len ..];
        const end = std.mem.find(u8, body, terminal.escape.string_end) orelse return unterminated;
        try items.append(gpa, body[0..end]);
        rest = body[end..];
    }
    return .{ .output = output, .items = try items.toOwnedSlice(gpa) };
}

fn releaseReports(gpa: std.mem.Allocator, reports: *Reports) void {
    gpa.free(reports.items);
    gpa.free(reports.output);
}

fn reportedArgument(gpa: std.mem.Allocator, report: []const u8, index: usize) ![]u8 {
    const start = (std.mem.find(u8, report, ":argv=") orelse return error.TestExpectedArgv) +
        ":argv=".len;
    const end = std.mem.findScalarPos(u8, report, start, ':') orelse report.len;
    var arguments = std.mem.splitScalar(u8, report[start..end], ',');
    for (0..index) |_| _ = arguments.next();
    return decodeReportText(gpa, arguments.next() orelse return error.TestExpectedArgument);
}

fn decodeReportText(gpa: std.mem.Allocator, encoded: []const u8) ![]u8 {
    const decoder = std.base64.standard.Decoder;
    const decoded = try gpa.alloc(u8, try decoder.calcSizeForSlice(encoded));
    errdefer gpa.free(decoded);
    try decoder.decode(decoded, encoded);
    return decoded;
}

test "/session leaves the clipboard alone without a file or with only the command as a draft" {
    const gpa = std.testing.allocator;
    for ([_]bool{ false, true }) |saving| {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai", "sk-openai" }},
            .config = if (saving) application.testing.config_resume else null,
            .saving = .resumable,
            .resume_owner = test_owner,
            .draft = "/session",
        });
        defer rig.deinit();
        try rig.untilIdle();
        try rig.expectSees(&.{.{ .editor = "/session" }});
        if (saving) {
            var reports = try resumeReports(gpa, &rig);
            defer releaseReports(gpa, &reports);
            const path = try reportedArgument(gpa, reports.items[0], 2);
            defer gpa.free(path);
            try std.Io.Dir.cwd().access(std.testing.io, path, .{});
        }
        try rig.keysUntilIdle("\r");
        const notice = if (saving)
            "⚠ Drinky has not saved the current state of this session."
        else
            "ℹ This session has no file.";
        try rig.expectSees(&.{ .{ .status = notice }, .{ .editor = "" } });
        if (saving) {
            rig.clock.advance(10_000);
            try rig.device.resize(rig.device.window);
            try rig.untilIdle();
            try rig.expectSees(&.{.{ .status = notice }});
            try rig.keysUntilIdle("x");
        } else try expectNoticeExpiry(&rig, notice);
        try rig.expectSees(&.{.{ .absent = notice }});
        const output = try rig.device.outputBytes(gpa);
        defer gpa.free(output);
        try std.testing.expect(std.mem.find(u8, output, "\x1b]52;") == null);
    }
}

fn expectNoticeExpiry(rig: *Rig, notice: []const u8) !void {
    const shown_ms = std.Io.Timestamp.now(rig.clock.io(), .boot).toMilliseconds();
    const expiry_ms = try rig.waitWake();
    try std.testing.expectEqual(shown_ms + reference.information_age_ms_max, expiry_ms);
    const painted = rig.device.frameCount();
    rig.advanceTo(expiry_ms);
    try rig.device.waitFrame(painted);
    try rig.expectSees(&.{.{ .absent = notice }});
}

test "/session copies the current command during a turn and after a retained rewind" {
    const gpa = std.testing.allocator;
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = providers.testing.reply_stream, .hold = &hold },
            .{ .body = providers.testing.reply_stream },
        },
        .config = "{\"session\":{\"resume\":true,\"retain\":true}}",
        .saving = .resumable,
        .resume_owner = test_owner,
        .window = .{ .columns = 72, .rows = 30 },
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    const copied = "ℹ Drinky copied the resume command.";
    try rig.waitFor(&.{.{ .editor = "" }});
    try rig.keys("First.\r");
    try hold.reached.wait(std.testing.io);
    try rig.waitFor(&.{.{ .activity = true }});
    try rig.keys("/session\r");
    try rig.waitFor(&.{ .{ .status = copied }, .{ .editor = "" }, .{ .activity = true } });
    hold.released.set(std.testing.io);
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false }, .{ .editor = "" } });
    try rig.expectSees(&.{.{ .status = copied }});
    try rig.keys("/raw\r");
    try rig.waitFor(&.{.{ .status = "Raw scrollback is on." }});
    try rig.keysUntilIdle("/session\r");
    try rig.expectSees(&.{.{ .status = copied }});
    try expectNoticeExpiry(&rig, copied);
    try rig.keys("Second.\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "Second.", "done" } }, .{ .activity = false } });
    try rig.keys("/rewind\r");
    try rig.waitFor(&.{ .{ .text = rewind_picker }, .{ .text = " > Second." } });
    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .editor = "Second." }, .{ .absent = rewind_picker } });
    try rig.keys("\x03/session\r");
    try rig.waitFor(&.{
        .{ .status = copied },
        .{ .editor = "" },
        .{ .absent = "drinky --resume" },
    });
    rig.device.close();
    try rig.finish();
    try std.testing.expectEqual(2, rig.transport.requests.items.len);
    try std.testing.expect(std.mem.find(u8, rig.lastRequest(), "\"text\":\"/session\"") == null);

    var reports = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &reports);
    try std.testing.expectEqual(2, reports.items.len);
    const original = try reportedArgument(gpa, reports.items[0], 2);
    defer gpa.free(original);
    const current = rig.app.controller.sessionFile().?;
    try std.testing.expect(!std.mem.eql(u8, original, current));
    var writes = try readReports(gpa, &rig, .clipboard);
    defer releaseReports(gpa, &writes);
    try std.testing.expectEqual(3, writes.items.len);
    for (writes.items, [_][]const u8{ original, original, current }) |encoded, path| {
        const text = try decodeReportText(gpa, encoded);
        defer gpa.free(text);
        var expected: std.Io.Writer.Allocating = .init(gpa);
        defer expected.deinit();
        command_line.writeResume(gpa, &expected.writer, path) catch return error.OutOfMemory;
        try std.testing.expectEqualStrings(expected.written(), text);
    }
}

test "a failed clipboard flush leaves the turn running and no command for the next flush" {
    var hold: providers.testing.FakeTransport.Hold = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .config = application.testing.config_retain,
        .replies = &.{.{ .body = providers.testing.reply_stream, .hold = &hold }},
    });
    defer rig.deinit();
    defer hold.released.set(std.testing.io);
    const app = &rig.app;
    _ = try app.applyBatch(&.{try app.keyEvent("Work.\r")});
    try hold.reached.wait(std.testing.io);
    for (0..queue_capacity) |_| {
        if (!app.controller.savePending()) break;
        _ = try app.applyBatch(&.{try app.queue.getOne(app.io)});
    } else return error.TestExpectedSave;
    try std.testing.expect(try app.controller.savedSession() == .saved);
    {
        const output = rig.device.output;
        defer rig.device.output = output;
        var buffer: [16384]u8 = undefined;
        rig.device.output = .failing;
        rig.device.output.buffer = &buffer;
        _ = try app.applyBatch(&.{try app.keyEvent("/session\r")});
        try std.testing.expectEqual(0, rig.device.output.buffered().len);
    }
    try app.refresh();
    try rig.expectSees(&.{
        .{ .activity = true },
        .{ .status = "⚠ Drinky could not copy the resume command." },
    });
    hold.released.set(std.testing.io);
    for (0..queue_capacity) |_| {
        if (app.work == .idle) break;
        _ = try app.applyBatch(&.{try app.queue.getOne(app.io)});
    } else return error.TestExpectedTurnEnd;
    try app.refresh();
    try rig.expectSees(&.{ .{ .text = "done" }, .{ .activity = false } });
}

test "a resume token reports the resume command, and an explicit quit clears it and the file" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .config = application.testing.config_resume,
        .saving = .resumable,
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

test "a retained session reports the new file after /new, and a quit clears it and keeps both" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{
            .{ .body = providers.testing.reply_stream },
            .{ .body = providers.testing.reply_stream },
        },
        .config = "{\"request\":{\"delay_ms_initial\":0,\"delay_ms_max\":0}," ++
            "\"session\":{\"resume\":true,\"retain\":true}}",
        .saving = .resumable,
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    try rig.keys("first\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "first", "done" } }, .{ .activity = false } });
    try rig.keys("/new\r");
    try rig.waitFor(&.{ .{ .absent = "first" }, .{ .text = "/help: Commands" } });
    try rig.keys("second\r");
    try rig.waitFor(&.{ .{ .rows = &.{ "second", "done" } }, .{ .activity = false } });
    try rig.keys("\x04");
    try rig.finish();

    var reports = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &reports);
    try std.testing.expectEqual(@as(usize, 3), reports.items.len);
    const first = try reportedArgument(gpa, reports.items[0], 2);
    defer gpa.free(first);
    const second = try reportedArgument(gpa, reports.items[1], 2);
    defer gpa.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    try testing.expectContains(reports.items[2], ":clear=1:");
    for ([_][]const u8{ first, second }) |path|
        try std.Io.Dir.cwd().access(std.testing.io, path, .{});
}

test "a disconnect before the first checkpoint keeps the prompt and the waiting message" {
    const gpa = std.testing.allocator;
    var stall: providers.testing.FakeTransport.Stall = .{ .io = std.testing.io };
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .config = application.testing.config_resume,
        .saving = .resumable,
        .replies = &.{.{ .stall = &stall }},
    });
    defer rig.deinit();
    defer rig.app.stopTasks();
    try rig.app.queue.putOne(rig.clock.io(), try rig.app.keyEvent("Task.\rAlso this.\r"));
    rig.device.close();
    rig.app.readInput();
    try rig.app.runLoop();
    rig.app.prepareTerminalExit();
    const path = rig.app.controller.resumeFile().?;
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .unlimited);
    defer gpa.free(saved);
    var resumed: Rig = undefined;
    try resumed.init(&.{
        .start = false,
        .files = &.{.{ ".drinky/copy.json", saved }},
        .saving = .{ .@"resume" = ".drinky/copy.json" },
    });
    defer resumed.deinit();
    try std.testing.expectEqualStrings("Task.", resumed.app.controller.listTurns()[0].prompt);
    try std.testing.expectEqualStrings("Also this.", resumed.app.screen.editor.visible());
    try std.testing.expect(resumed.app.offer == .retry);
}

test "a closed input keeps the session, its draft, and raw scrollback for a resume" {
    const gpa = std.testing.allocator;
    const sub_path = ".drinky/sessions/0123456789abcdef.json";
    const saved = saved: {
        var rig: Rig = undefined;
        try rig.init(&.{
            .keys = &.{.{ "openai", "sk-openai" }},
            .model = "gpt-5.6-sol",
            .replies = &.{.{ .body = providers.testing.reply_stream }},
            .config = application.testing.config_resume,
            .saving = .resumable,
            .resume_owner = test_owner,
        });
        defer rig.deinit();
        try rig.keys("Task.\r");
        try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
        try rig.keys("/raw\r");
        try rig.waitFor(&.{ .{ .status = "Raw scrollback is on." }, .{ .editor = "" } });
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
        .keys = &.{.{ "openai", "sk-openai" }},
        .history = "Shell history line.\r\n",
        .files = &.{.{ sub_path, saved }},
        .saving = .{ .@"resume" = sub_path },
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    try rig.untilIdle();
    try rig.expectSees(&.{
        .{ .rows = &.{ "Task.", "done" } },
        .{ .status = "ℹ Drinky resumed the session." },
        .{ .editor = "Draft." },
        .{ .absent = "Shell history line." },
    });
    const expiry_ms = try rig.waitWake();
    try std.testing.expectEqual(5_000, expiry_ms);
    const painted = rig.device.frameCount();
    rig.advanceTo(expiry_ms);
    try rig.device.waitFrame(painted);
    try rig.expectSees(&.{
        .{ .absent = "Drinky resumed the session." },
        .{ .status = "Model: openai/none" },
        .{ .editor = "Draft." },
    });
    const output = try rig.device.outputBytes(gpa);
    defer gpa.free(output);
    try std.testing.expect(std.mem.find(u8, output, "\x1b[35mTask.") != null);
    var reports = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &reports);
    const path = try reportedArgument(gpa, reports.items[0], 2);
    defer gpa.free(path);
    try std.testing.expect(std.mem.endsWith(u8, path, sub_path));
}

test "a failed restart warns over the sign-in picker until input and reports a fresh path" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .config = application.testing.config_resume,
        .saving = .{ .@"resume" = ".drinky/sessions/0123456789abcdef.json" },
        .resume_owner = test_owner,
        .window = .{ .columns = 72, .rows = 30 },
    });
    defer rig.deinit();
    const warning = "⚠ Resume failed: the file is missing. Drinky started a new session.";
    try rig.untilIdle();
    try rig.expectSees(&.{ .{ .text = "Sign in · ↑/↓" }, .{ .status = warning } });
    rig.clock.advance(10_000);
    try rig.device.resize(rig.device.window);
    try rig.untilIdle();
    try rig.expectSees(&.{.{ .status = warning }});
    try rig.keysUntilIdle("\x1b[B");
    try rig.expectSees(&.{ .{ .absent = "Resume failed" }, .{ .text = "Sign in · ↑/↓" } });
    var reports = try resumeReports(gpa, &rig);
    defer releaseReports(gpa, &reports);
    const path = try reportedArgument(gpa, reports.items[0], 2);
    defer gpa.free(path);
    try std.testing.expect(!std.mem.endsWith(u8, path, "0123456789abcdef.json"));
}

test "a startup draft stays editable and sends only after Enter" {
    const draft = "  Improve /help\nλ  ";
    const submitted = "Improve /help\nλ  !";
    var rig: Rig = undefined;
    try rig.init(&.{
        .draft = draft,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();

    try rig.untilIdle();
    try rig.expectSees(&.{.{ .editor = "  Improve /help\nλ" }});
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);

    try rig.keysUntilIdle("!");
    try rig.expectSees(&.{.{ .editor = draft ++ "!" }});
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);

    try rig.keys("\r");
    try rig.waitFor(&.{ .{ .text = "done" }, .{ .activity = false } });
    rig.device.close();
    try rig.finish();
    try std.testing.expectEqual(@as(usize, 1), rig.transport.requests.items.len);
    try std.testing.expectEqualStrings(submitted, rig.app.controller.listTurns()[0].prompt);
}

test "a startup draft save failure reaches the idle display" {
    const draft = "Improve Markdown rendering in the terminal.";
    const notice = "Drinky could not save the session";
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .draft = draft,
        .keys = &.{.{ "openai", "sk-openai" }},
        .config = application.testing.config_resume,
        .saving = .resumable,
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    const path = try gpa.dupe(u8, rig.app.controller.resumeFile().?);
    defer gpa.free(path);
    try std.testing.expectEqualStrings(draft, rig.app.screen.editor.visible());
    try std.testing.expectEqual(@as(usize, 0), rig.app.controller.listTurns().len);

    rig.clock.vtable.dirRename = application.testing.refuseRename;
    rig.run_future = try rig.clock.io().concurrent(Rig.runThenStop, .{&rig});
    try rig.device.waitFrame(0);
    try rig.untilIdle();
    try rig.expectSees(&.{
        .{ .editor = draft },
        .{ .text = notice },
        .{ .activity = false },
    });
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(std.testing.io, path, .{}),
    );

    rig.device.close();
    try rig.finish();
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
    try std.testing.expectEqual(@as(usize, 0), rig.app.controller.listTurns().len);
    try std.testing.expectEqualStrings(draft, rig.app.screen.editor.visible());
    try std.testing.expectEqualStrings(path, rig.app.controller.sessionFile().?);
}

test "a resumed draft keeps its leading spaces and trailing line break" {
    var rig: Rig = undefined;
    try rig.init(&.{ .start = false, .config = application.testing.config_retain });
    defer rig.deinit();
    const draft = "  hello\n";
    try rig.app.screen.setDraft(draft);
    try rig.app.keepInterface(.at_once);
    try expectResumedDraft(&rig.app, draft);
}

test "a literal replacement for a paste marker resumes without the old payload" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{ .start = false, .config = application.testing.config_retain });
    defer rig.deinit();
    const editor = &rig.app.screen.editor;
    try editor.paste(core.text.repeat("line\n", 10) ++ "end", true);
    try rig.app.keepInterface(.at_once);
    const label = try gpa.dupe(u8, editor.visible());
    defer gpa.free(label);
    editor.backspace();
    try editor.insert(label);
    try rig.app.keepInterface(.at_once);
    try expectResumedDraft(&rig.app, label);
}

fn expectResumedDraft(app: *App, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const path = app.controller.sessionFile().?;
    const saved = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .unlimited);
    defer gpa.free(saved);
    const copy = ".drinky/sessions/0123456789abcdef.json";
    var resumed: Rig = undefined;
    try resumed.init(&.{
        .start = false,
        .files = &.{.{ copy, saved }},
        .saving = .{ .@"resume" = copy },
    });
    defer resumed.deinit();
    try std.testing.expectEqualStrings(expected, resumed.app.screen.editor.visible());
}

test "a typed draft is due one second after the last key press" {
    const first = nextDraftDue(null, 1, 100);
    try std.testing.expectEqual(@as(i64, 100 + draft_delay_ms), first.deadline_ms);
    try std.testing.expectEqualDeep(first, nextDraftDue(first, 1, 600));
    const later = nextDraftDue(first, 2, 700);
    try std.testing.expectEqual(@as(i64, 700 + draft_delay_ms), later.deadline_ms);
}

test "/new cancels the draft deadline when it drops the session file" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "key" }},
        .config = application.testing.config_retain,
    });
    defer rig.deinit();
    const app = &rig.app;
    try app.keepInterface(.at_once);
    try rig.writeConfig(&.{ .config = "{\"session\":{\"retain\":false}}" });

    _ = try app.applyBatch(&.{try app.keyEvent("/new")});
    try app.keepInterface(.{ .after_typing = app.nowMs() });
    try std.testing.expect(app.draft_due != null);

    _ = try app.applyBatch(&.{try app.keyEvent("\r")});
    try app.keepInterface(.{ .after_typing = app.nowMs() });
    try std.testing.expect(app.controller.sessionFile() == null);
    try std.testing.expect(app.draft_due == null);
}

test "a refused quit reports a newly available resume path before the next input" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
        .config = "{\"session\":{\"resume\":true,\"retain\":true}}",
        .files = &.{.{ ".drinky/sessions", "blocker" }},
        .replies = &.{.{ .body = providers.testing.reply_stream }},
        .saving = .resumable,
        .resume_owner = test_owner,
    });
    defer rig.deinit();
    try rig.app.reportResume();
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("Task.\r")});
    for (0..queue_capacity) |_| {
        if (rig.app.work == .idle) break;
        _ = try rig.app.applyBatch(&.{try rig.app.queue.getOne(rig.clock.io())});
    } else return error.TestExpectedTurnEnd;
    try std.testing.expect(rig.app.controller.resumeFile() == null);
    try rig.tmp.dir.deleteFile(std.testing.io, ".drinky/sessions");
    const rename = rig.clock.vtable.dirRename;
    rig.clock.vtable.dirRename = application.testing.refuseRename;
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x04")});
    rig.clock.vtable.dirRename = rename;
    try std.testing.expect(!rig.app.quitting);
    const path = rig.app.controller.resumeFile().?;
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        expectResumeAfterRefusedQuit,
        .{ &rig, path },
    );
}

fn expectResumeAfterRefusedQuit(gpa: std.mem.Allocator, rig: *Rig, path: []const u8) !void {
    var reports = try resumeReports(gpa, rig);
    defer releaseReports(gpa, &reports);
    try std.testing.expectEqual(2, reports.items.len);
    try testing.expectContains(reports.items[0], ":clear=1:");
    const reported = try reportedArgument(gpa, reports.items[1], 2);
    defer gpa.free(reported);
    try std.testing.expectEqualStrings(path, reported);
}

test "a refused quit keeps the prompt and the draft until storage recovers" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .config = application.testing.config_resume,
        .saving = .resumable,
    });
    defer rig.deinit();
    const gpa = std.testing.allocator;
    const path = try gpa.dupe(u8, rig.app.controller.resumeFile().?);
    defer gpa.free(path);
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(std.testing.io, path);
    _ = try rig.app.applyBatch(&.{
        try rig.app.keyEvent("private\x04\x04more"),
        try rig.app.keyEvent("later"),
    });
    try std.testing.expect(!rig.app.quitting);
    try rig.app.refresh();
    try rig.expectSees(&.{ .{ .editor = "private" }, .{ .text = "Drinky could not save" } });
    try cwd.deleteTree(std.testing.io, path);
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x04\x04")});
    try std.testing.expect(rig.app.quitting);
}

const refused_quit_options: Rig.Options = .{
    .start = false,
    .keys = &.{.{ "openai", "sk-openai" }},
    .model = "gpt-5.6-sol",
    .config = application.testing.config_resume,
    .saving = .resumable,
    .replies = &.{.{ .body = providers.testing.reply_stream }},
};

test "a refused quit ignores Enter read during deletion and accepts the next edit" {
    const Refusal = struct {
        fn delete(
            userdata: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
        ) std.Io.Dir.DeleteFileError!void {
            const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
            const clock: *testing.Clock = @fieldParentPtr("threaded", threaded);
            const rig: *Rig = @alignCast(@fieldParentPtr("clock", clock));
            rig.keys("\r") catch unreachable;
            return error.AccessDenied;
        }
    };
    var rig: Rig = undefined;
    try rig.init(&refused_quit_options);
    defer rig.deinit();
    const io = rig.clock.io();
    rig.app.input_future = try io.concurrent(readInput, .{&rig.app});
    defer rig.app.stopTasks();
    {
        const delete = rig.clock.vtable.dirDeleteFile;
        defer rig.clock.vtable.dirDeleteFile = delete;
        rig.clock.vtable.dirDeleteFile = Refusal.delete;
        rig.clock.refuse_concurrency.store(true, .release);
        defer rig.clock.refuse_concurrency.store(false, .release);
        _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("private\x04\x04")});
    }
    try std.testing.expect(!rig.app.quitting);
    try rig.keys("x");
    rig.device.close();
    try rig.app.runLoop();
    try std.testing.expectEqual(0, rig.app.controller.listTurns().len);
    try std.testing.expectEqualStrings("privatex", rig.app.screen.editor.visible());
}

test "a read that returns late after a refused quit cannot submit the draft" {
    const Delayed = struct {
        var deleting: std.Io.Event = .unset;
        var acquired: std.Io.Event = .unset;
        var resume_read: std.Io.Event = .unset;

        fn waitInput(ptr: *anyopaque) std.Io.File.ReadStreamingError!void {
            const device: *terminal.testing.FakeDevice = @ptrCast(@alignCast(ptr));
            if (acquired.isSet()) return device.device().waitInput();
            try deleting.wait(device.io);
        }

        fn wait(userdata: ?*anyopaque, pointer: *const u32, expected: u32) void {
            if (acquired.isSet()) resume_read.set(std.testing.io);
            Rig.waitUncancelable(userdata, pointer, expected);
        }

        fn read(ptr: *anyopaque, buffer: []u8) std.Io.File.ReadStreamingError!usize {
            const device: *terminal.testing.FakeDevice = @ptrCast(@alignCast(ptr));
            if (acquired.isSet()) return device.device().read(buffer);
            buffer[0] = '\r';
            acquired.set(device.io);
            resume_read.wait(device.io) catch device.io.recancel();
            return 1;
        }

        fn delete(
            _: ?*anyopaque,
            _: std.Io.Dir,
            _: []const u8,
        ) std.Io.Dir.DeleteFileError!void {
            deleting.set(std.testing.io);
            try acquired.wait(std.testing.io);
            return error.AccessDenied;
        }
    };
    var rig: Rig = undefined;
    try rig.init(&refused_quit_options);
    defer rig.deinit();
    var device = rig.app.device.vtable.*;
    device.waitInput = Delayed.waitInput;
    device.read = Delayed.read;
    rig.app.device.vtable = &device;
    rig.clock.vtable.futexWaitUncancelable = Delayed.wait;
    rig.clock.vtable.dirDeleteFile = Delayed.delete;
    rig.app.input_future = try rig.clock.io().concurrent(readInput, .{&rig.app});
    defer rig.app.stopTasks();
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("private\x04\x04")});
    try std.testing.expect(!rig.app.quitting);
    Delayed.resume_read.set(std.testing.io);
    try rig.keys("x");
    rig.device.close();
    try rig.app.runLoop();
    try std.testing.expectEqual(0, rig.app.controller.listTurns().len);
    try std.testing.expectEqualStrings("privatex", rig.app.screen.editor.visible());
}

test "a refused quit cannot turn a split paste into a submission" {
    var rig: Rig = undefined;
    try rig.init(&refused_quit_options);
    defer rig.deinit();
    try std.Io.Dir.cwd().createDirPath(std.testing.io, rig.app.controller.resumeFile().?);
    const first = "private\x04\x04" ++ terminal.escape.paste_begin ++ "pasted";
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent(first)});
    try std.testing.expect(!rig.app.quitting);
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\rtext" ++ terminal.escape.paste_end)});
    try std.testing.expectEqual(0, rig.app.controller.listTurns().len);
    try std.testing.expectEqualStrings("private", rig.app.screen.editor.visible());
}

test "a confirmed quit ignores Enter in the same read and later keys in the batch" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "sk-openai" }},
        .model = "gpt-5.6-sol",
    });
    defer rig.deinit();
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("private\x04")});
    try std.testing.expect(rig.app.armed(.quit));
    _ = try rig.app.applyBatch(&.{
        try rig.app.keyEvent("\x04\r"),
        try rig.app.keyEvent("later\r"),
    });
    try std.testing.expect(rig.app.quitting);
    try std.testing.expectEqual(0, rig.app.controller.listTurns().len);
}

test "Ctrl+D at an empty prompt ends the run" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .text = "/help: Commands" }});
    try rig.keys("\x04");
    try rig.finish();
}

test "a closed input ends the run and leaves the alternate screen" {
    var rig: Rig = undefined;
    try rig.init(&.{ .keys = &.{.{ "openai", "sk-openai" }} });
    defer rig.deinit();
    try rig.keys("/system\r");
    try rig.waitFor(&.{.{ .alternate_screen = true }});
    rig.device.close();
    try rig.finish();
    try rig.expectSees(&.{.{ .alternate_screen = false }});
}

test "vertical movement uses the resized width before the next frame" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .start = false,
        .keys = &.{.{ "openai", "key" }},
        .window = .{ .columns = 8, .rows = 24 },
    });
    defer rig.deinit();
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("abcdef")});
    try rig.app.refresh();
    rig.device.window.columns = 4;
    _ = try rig.app.applyBatch(&.{
        .resize,
        try rig.app.keyEvent("\x1b[Ax"),
    });
    try std.testing.expectEqualStrings("abxcdef", rig.app.screen.editor.visible());

    rig.device.window.columns = 0;
    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x1b[By")});
    try std.testing.expectEqualStrings("abxcydef", rig.app.screen.editor.visible());
}

test "a resize repaints the frame at the new width" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "sk-openai" }},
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
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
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
        .{ .text = "You canceled the sign-in to anthropic-claude." },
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
    try rig.startLoginOf(accounts.testing.anthropic_claude);
    try rig.keys("\x04");
    try rig.waitFor(&.{
        .{ .text = "You canceled the sign-in to anthropic-claude." },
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
            .keys = &.{.{ "openai", "key" }},
            .model = "gpt-5.6-sol",
            .replies = &.{.{ .stall = &stall }},
        });
        defer rig.deinit();
        try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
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

test "Ctrl+D warns again after a frame timer failure replaces the quit warning" {
    var rig: Rig = undefined;
    try rig.init(&.{ .start = false, .keys = &.{.{ "openai", "key" }}, .draft = "draft" });
    defer rig.deinit();

    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x04")});
    rig.clock.refuse_concurrency.store(true, .release);
    try rig.app.armTick();
    rig.clock.refuse_concurrency.store(false, .release);
    try rig.expectSees(&.{.{ .status = "Drinky could not start the frame timer" }});

    _ = try rig.app.applyBatch(&.{try rig.app.keyEvent("\x04")});
    try std.testing.expect(!rig.app.quitting);
    try rig.app.refresh();
    try rig.expectSees(&.{ .{ .status = quit_warning }, .{ .editor = "draft" } });
}

test "a frame timer task failure withdraws the send as message confirmation" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{.{ "openai", "key" }},
        .model = "gpt-5.6-sol",
        .replies = &.{.{ .body = providers.testing.reply_stream }},
    });
    defer rig.deinit();
    try rig.waitFor(&.{.{ .status = "Model: openai/gpt-5.6-sol" }});
    try rig.keys("/nope\r");
    try rig.waitFor(&.{.{ .status = refusal_offer }});
    rig.clock.refuse_concurrency.store(true, .release);
    try rig.device.resize(.{ .columns = 120, .rows = 30 });
    try rig.waitFor(&.{.{ .status = "Drinky could not start the frame timer" }});
    rig.clock.refuse_concurrency.store(false, .release);
    try rig.keysUntilIdle("\r");
    try rig.waitFor(&.{ .{ .status = refusal_offer }, .{ .editor = "/nope" } });
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}
