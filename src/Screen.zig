const std = @import("std");
const application = @import("application");
const format = @import("format.zig");

const accounts = @import("accounts");
const core = @import("core");
const terminal = @import("terminal");

const Flow = @import("Flow.zig");
const layout = @import("layout.zig");
const reference = @import("reference.zig");
const testing = @import("testing.zig");
const tool_line = @import("tool_line.zig");
const Transcript = @import("Transcript.zig");
const ui = @import("ui/root.zig");
const wording = @import("wording.zig");

const Screen = @This();

pub const editor_caption_rows_max: usize = 3;
const picker_positions_max = 8;
const retry_note = "Drinky asked the model to continue from the committed work.";

gpa: std.mem.Allocator,
transcript: Transcript,
notice: ?ui.Message,
editor: ui.Editor,
view: terminal.View,
page_view: terminal.View,
widget: Widget,
columns: usize,
rows: usize,
statistics: application.Statistics,
choice: application.Choice,
directory_shown: []const u8,
mcp_access: bool = false,
branch_buffer: [application.branch_bytes_max]u8,
branch_length: ?usize,
window_pages: usize,
gauge: application.Settings.Gauge,
animation: ui.paint.Animation,
seed: u64,
display_roots: format.Roots,
intro: []const u8 = "",
startup_failures: std.ArrayList([]const u8) = .empty,
verbose: bool = true,
repaint_transcript: bool = false,
page_wait: ?PageWait = null,
result_page: ?ResultPage = null,
confirmation: ?ui.status.Confirmation = null,
notice_id: u64 = 0,
notice_shown_ms: ?i64 = null,
picker_depth: usize = 0,
picker_positions: [picker_positions_max]ui.Picker.Position = undefined,

pub const Time = struct {
    awake_ms: i64,
    boot_ms: i64,
};

const PageWait = struct {
    started_ms: i64,
    thinking: bool = false,
    shown: ?ui.Page.Wait = null,

    fn at(self: *const PageWait, now_ms: i64) ui.Page.Wait {
        return .{
            .elapsed_ms = wholeSeconds(now_ms - self.started_ms),
            .thinking = self.thinking,
        };
    }

    fn outdated(self: *const PageWait, now_ms: i64) bool {
        const shown = self.shown orelse return true;
        return !std.meta.eql(shown, self.at(now_ms));
    }

    fn wholeSeconds(milliseconds: i64) i64 {
        return @divFloor(@max(milliseconds, 0), std.time.ms_per_s) * std.time.ms_per_s;
    }
};

pub const ResultPage = struct {
    id: u64,
    phase: std.meta.Tag(application.State.Result.Phase),
};

pub const PickerOptions = struct {
    title: []const u8,
    options: []const ui.Picker.Option,
    current: ?usize = null,
    preselected: ?usize = null,
    cursor: ?usize = null,
    depth: usize = 0,
    deletes: bool = false,
};

pub const Change = union(enum) {
    append_record: *const application.Record,
    record_text: application.Event.RecordText,
    replace_record: *const application.Record,
    remove_records: []const u64,
    live: *const application.Live,
    statistics: application.Statistics,
    display: application.Settings.Display,
    clear_conversation,
};

pub const Widget = union(enum) {
    prompt,
    turn: Turn,
    picking: ui.Picker,
    page: ui.Page,
};

pub const Turn = struct {
    calls: std.ArrayList(application.Live.Call),
    thinking: bool,
    work_line: std.ArrayList(u8),
    work_layout: ui.Block.Work.Layout,
    work_hash: ?u64,
    work_track: layout.Track,

    const WorkOptions = struct {
        now_ms: i64,
        open: ?Transcript.Run,
        verbose: bool,
        thresholds: application.Settings.Gauge,
    };

    const empty: Turn = .{
        .calls = .empty,
        .thinking = false,
        .work_line = .empty,
        .work_layout = .{},
        .work_hash = null,
        .work_track = .{},
    };

    fn deinit(self: *Turn, gpa: std.mem.Allocator) void {
        self.releaseCalls(gpa);
        self.calls.deinit(gpa);
        self.work_line.deinit(gpa);
    }

    fn releaseCalls(self: *Turn, gpa: std.mem.Allocator) void {
        for (self.calls.items) |*call| call.deinit(gpa);
        self.calls.clearRetainingCapacity();
    }

    fn work(self: *Turn, gpa: std.mem.Allocator, options: *const WorkOptions) !?layout.Work {
        const box = try self.workBox(gpa, options) orelse {
            self.work_hash = null;
            return null;
        };
        const hash = std.hash.Wyhash.hash(0, box.text);
        if (self.work_hash) |previous| {
            self.work_track.changed = previous != hash;
        } else self.work_track = .{ .changed = true };
        self.work_hash = hash;
        return .{ .box = box, .track = &self.work_track };
    }

    fn workBox(self: *Turn, gpa: std.mem.Allocator, options: *const WorkOptions) !?ui.paint.Box {
        if (options.verbose and self.calls.items.len == 0) return null;
        var started_ms: ?i64 = if (options.open) |run| run.started_ms else null;
        for (self.calls.items) |*call| {
            started_ms = @min(started_ms orelse call.opened_ms, call.opened_ms);
        }
        const elapsed_ms = options.now_ms - (started_ms orelse return null);
        const names = try gpa.alloc([]const u8, self.calls.items.len);
        defer gpa.free(names);
        const live: application.Live = .{
            .calls = self.calls.items,
            .thinking = self.thinking and !options.verbose,
        };
        const open: ui.Block.Work.Summary.Open = if (self.runningSubagent()) |subagent| .{
            .actor = .{ .subagent = .{
                .context = subagent.context,
                .thresholds = options.thresholds,
            } },
            .phase = subagent.phase,
        } else .{
            .actor = .agent,
            .phase = live.activity(names) orelse .waiting,
        };
        const summary: ui.Block.Work.Summary = .{
            .elapsed_ms = elapsed_ms,
            .state = .{ .open = open },
        };
        self.work_line.clearRetainingCapacity();
        var out: std.Io.Writer.Allocating = .fromArrayList(gpa, &self.work_line);
        defer self.work_line = out.toArrayList();
        summary.write(&out.writer, &self.work_layout) catch return error.OutOfMemory;
        return ui.Block.Work.box(out.written(), &self.work_layout, null);
    }

    fn runningSubagent(self: *const Turn) ?*const application.ToolProgress.Subagent {
        for (self.calls.items) |*call| switch (call.phase) {
            .pending => {},
            .running => |*running| {
                const progress = if (running.progress) |*progress| progress else continue;
                switch (progress.*) {
                    .subagent => |*subagent| return subagent,
                    .bash => {},
                }
            },
        };
        return null;
    }
};

pub fn init(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    effort: application.Effort,
    seed: u64,
) Screen {
    var self: Screen = .{
        .gpa = gpa,
        .transcript = .init(gpa),
        .notice = null,
        .editor = ui.Editor.init(gpa),
        .view = terminal.View.init(gpa, writer),
        .page_view = terminal.View.init(gpa, writer),
        .widget = .prompt,
        .columns = 80,
        .rows = 24,
        .statistics = .{},
        .choice = .{ .effort = effort },
        .directory_shown = "",
        .branch_buffer = undefined,
        .branch_length = null,
        .window_pages = application.Settings.window_pages_default,
        .gauge = .{},
        .animation = .init((application.Settings{}).animation, seed),
        .seed = seed,
        .display_roots = .{},
    };
    self.page_view.preserveScrollback();
    return self;
}

pub fn deinit(self: *Screen) void {
    self.freeStartupFailures();
    self.deinitWidget();
    self.clearNotice();
    self.transcript.deinit();
    self.page_view.deinit();
    self.view.deinit();
    self.editor.deinit();
}

pub fn setVerbose(self: *Screen, verbose: bool) void {
    if (self.verbose == verbose) return;
    self.verbose = verbose;
    self.repaint_transcript = true;
}

pub fn clearNotice(self: *Screen) void {
    self.confirmation = null;
    self.notice_shown_ms = null;
    if (self.notice) |notice| {
        notice.deinit(self.gpa);
        self.notice = null;
    }
}

pub fn setNotice(self: *Screen, notice: ui.Message) void {
    self.clearNotice();
    self.notice = notice;
}

pub fn confirm(
    self: *Screen,
    confirmation: ui.status.Confirmation,
    notice: ui.Message,
) void {
    self.setNotice(notice);
    self.confirmation = confirmation;
}

fn deinitWidget(self: *Screen) void {
    switch (self.widget) {
        .prompt => {},
        .turn => |*turn| turn.deinit(self.gpa),
        .picking => |*picker| picker.deinit(),
        .page => |*page| page.deinit(),
    }
}

pub fn changeOf(event: *const application.Event) ?Change {
    return switch (event.*) {
        .append_record => |*record| .{ .append_record = record },
        .record_text => |text| .{ .record_text = text },
        .replace_record => |*record| .{ .replace_record = record },
        .remove_records => |ids| .{ .remove_records = ids },
        .live => |*live| .{ .live = live },
        .statistics => |statistics| .{ .statistics = statistics },
        .display => |display| .{ .display = display },
        .clear_conversation => .clear_conversation,
        .snapshot,
        .state,
        .paste_replayed,
        .turn_ended,
        .messages_returned,
        .sign_in_ended,
        .fetch_ended,
        .no_account,
        .charge,
        .startup_refused,
        => null,
    };
}

pub fn applyChange(self: *Screen, change: *const Change) !void {
    switch (change.*) {
        .append_record => |record| {
            var block = try self.blockFrom(record);
            errdefer block.deinit(self.gpa);
            try self.transcript.block_list.append(self.gpa, block);
        },
        .record_text => |value| {
            const block = &self.transcript.block_list.items[self.transcript.find(value.id).?];
            try block.appendText(self.gpa, value.text);
        },
        .replace_record => |record| {
            const index = self.transcript.find(record.id).?;
            self.transcript.replace(index, try self.blockFrom(record));
        },
        .remove_records => |ids| {
            self.transcript.remove(ids);
            if (self.widget != .turn) self.view.resetScreen();
        },
        .live => |live| try self.showLive(live),
        .statistics => |statistics| self.statistics = statistics,
        .display => |*display| self.adoptDisplay(display),
        .clear_conversation => try self.clearConversation(),
    }
    if (self.activeTurn() != null) self.animation.markProgress();
}

fn blockFrom(self: *Screen, record: *const application.Record) !ui.Block {
    var block: ui.Block = switch (record.content) {
        .user => |text| try .init(self.gpa, &.{ .user = text.items }),
        .user_note => |*note| switch (note.*) {
            .skill => |*skill| try self.skillBlock(skill),
            .gist => |*gist| try self.gistBlock(gist),
            .retry => try .init(self.gpa, &.{ .user_note = .{ .text = retry_note } }),
        },
        .model => |text| try .init(self.gpa, &.{ .model = text.items }),
        .thinking => |text| try .init(self.gpa, &.{ .thinking = text.items }),
        .event => |*event| event: {
            const message = try wording.event(self.gpa, event);
            defer message.deinit(self.gpa);
            break :event try .init(self.gpa, &.{ .event = .{
                .text = message.content,
                .severity = message.severity,
            } });
        },
        .tool_result => |*result| try self.toolBlock(result),
        .authorization => |*authorization| try authorizationBlock(self.gpa, authorization),
    };
    block.record_id = record.id;
    if (record.work) |work| block.work = .{
        .started_ms = work.started_ms,
        .end = if (work.end) |end| .{ .time_ms = end.time_ms, .status = end.status } else null,
    };
    return block;
}

fn authorizationBlock(
    gpa: std.mem.Allocator,
    authorization: *const application.Record.Authorization,
) !ui.Block {
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    const link = writeAuthorization(&text, authorization) catch return error.OutOfMemory;
    return .init(gpa, &.{ .event = .{
        .text = text.written(),
        .severity = .information,
        .link = link,
    } });
}

fn writeAuthorization(
    text: *std.Io.Writer.Allocating,
    authorization: *const application.Record.Authorization,
) std.Io.Writer.Error!ui.paint.Box.Range {
    const writer = &text.writer;
    try writer.print(
        "Open this URL to authorize the sign-in to {s}:\n\n",
        .{application.query.accountId(authorization.account)},
    );
    const start = text.written().len;
    try writer.writeAll(authorization.url);
    const link: ui.paint.Box.Range = .{ .start = start, .end = text.written().len };
    if (authorization.code) |code| {
        try writer.print("\n\nEnter this code if the page asks for one: {s}", .{code});
    } else {
        try writer.writeAll("\n\nIf the browser shows an error, paste the callback URL from " ++
            "its address bar and press Enter.");
    }
    return link;
}

fn skillBlock(self: *Screen, skill: *const application.SkillLoaded) !ui.Block {
    const path = try format.path(self.gpa, skill.source, &self.display_roots);
    defer self.gpa.free(path);
    const name = try self.gpa.dupe(u8, skill.name);
    defer self.gpa.free(name);
    const shown_name = format.singleLine(name);
    const text = try self.gpa.print("Skill: {s} · File: {s}", .{
        shown_name,
        format.singleLine(path),
    });
    defer self.gpa.free(text);
    return .init(self.gpa, &.{ .user_note = .{
        .text = text,
        .metadata = .{
            .identity = .{ .end = "Skill: ".len + shown_name.len },
            .fields = &.{.{ .end = text.len }},
        },
    } });
}

fn gistBlock(self: *Screen, gist: *const application.Record.Note.Gist) !ui.Block {
    const text = try format.gistLabel(self.gpa, gist.title);
    defer self.gpa.free(text);
    return .init(self.gpa, &.{ .user_note = .{ .text = text } });
}

fn toolBlock(self: *Screen, result: *const application.Record.Result) !ui.Block {
    const subject = try tool_line.subject(self.gpa, &result.description, &self.display_roots);
    defer self.gpa.free(subject);
    const line = try tool_line.render(self.gpa, &.{
        .name = result.name,
        .subject = subject,
        .subject_kind = if (result.description.subject) |value| value.kind else null,
        .output = &result.output,
        .elapsed_ms = result.elapsed_ms,
        .agent = result.agent,
    });
    defer line.deinit(self.gpa);
    return .init(self.gpa, &.{ .tool_result = .{
        .text = line.text,
        .metadata = line.metadata,
        .input = line.input,
        .started_ms = result.started_ms,
    } });
}

fn showLive(self: *Screen, live: *const application.Live) !void {
    const turn = self.activeTurn() orelse {
        std.debug.assert(live.calls.len == 0 and !live.thinking);
        return;
    };
    var calls: std.ArrayList(application.Live.Call) = .empty;
    errdefer {
        for (calls.items) |*call| call.deinit(self.gpa);
        calls.deinit(self.gpa);
    }
    try calls.ensureTotalCapacity(self.gpa, live.calls.len);
    for (live.calls) |*call|
        calls.appendAssumeCapacity(try call.dupe(self.gpa));
    turn.releaseCalls(self.gpa);
    turn.calls.deinit(self.gpa);
    turn.calls = calls;
    turn.thinking = live.thinking;
}

fn clearConversation(self: *Screen) !void {
    std.debug.assert(self.widget == .prompt);
    self.clearNotice();
    self.freeStartupFailures();
    self.transcript.truncate(0);
    try self.appendIntro();
    self.view.resetScreen();
    self.animation.reset();
}

pub fn addStartupFailure(self: *Screen, text: []const u8) error{OutOfMemory}!void {
    const owned = try self.gpa.dupe(u8, text);
    errdefer self.gpa.free(owned);
    try self.startup_failures.append(self.gpa, owned);
}

fn freeStartupFailures(self: *Screen) void {
    for (self.startup_failures.items) |text| self.gpa.free(text);
    self.startup_failures.deinit(self.gpa);
    self.startup_failures = .empty;
}

fn appendIntro(self: *Screen) !void {
    try self.transcript.append(&.{ .intro = self.intro });
    for (self.startup_failures.items) |failure|
        try self.transcript.append(&.{ .event = .{ .text = failure, .severity = .failure } });
}

fn beginTurn(self: *Screen) void {
    std.debug.assert(self.widget == .prompt);
    self.widget = .{ .turn = .empty };
    self.animation.restart();
}

fn endTurn(self: *Screen) void {
    if (self.activeTurn()) |turn| turn.deinit(self.gpa);
    self.clearNotice();
    self.widget = .prompt;
}

pub fn applyState(self: *Screen, value: *const application.State) !void {
    self.choice = value.choice;
    self.setBranch(value.branch);
    if (value.work == .turn) {
        if (self.widget != .turn) {
            self.leaveWidget();
            self.beginTurn();
        }
    } else if (self.widget == .turn) self.endTurn();
    try self.showResult(if (value.result) |*result| result else null);
    if (value.notice_id != self.notice_id) {
        const notice = if (value.notice) |*event| try wording.event(self.gpa, event) else null;
        self.notice_id = value.notice_id;
        if (notice) |message| self.setNotice(message) else self.clearNotice();
    }
}

fn leaveWidget(self: *Screen) void {
    switch (self.widget) {
        .prompt => {},
        .turn => self.endTurn(),
        .picking => self.closePicker(),
        .page => self.closePage(),
    }
}

fn showResult(self: *Screen, maybe_result: ?*const application.State.Result) !void {
    const result = maybe_result orelse {
        if (self.result_page != null) self.closePage();
        return;
    };
    if (self.result_page == null or self.result_page.?.id != result.id) {
        self.leaveWidget();
        try self.openPage(&.{ .title = "Gist", .content = "" });
    }
    self.result_page = .{ .id = result.id, .phase = result.phase };
    const page = self.activePage().?;
    const shown_text = page.text();
    if (result.text.len > shown_text.len) try page.append(result.text[shown_text.len..]);
    page.action = switch (result.phase) {
        .complete => .save,
        .generating, .incomplete => .discard,
    };
    switch (result.phase) {
        .generating => |*generating| try self.showGenerating(page, generating),
        .complete => self.endPageWait(page),
        .incomplete => |notice| {
            self.endPageWait(page);
            const message = switch (notice) {
                .truncated => try wording.event(self.gpa, &.reply_truncated),
                .not_text => try wording.replyNotText(self.gpa),
                .failed => |failure| try wording.event(self.gpa, &.{ .request_failed = failure }),
            };
            defer message.deinit(self.gpa);
            if (!sameMessage(&page.notice, &message)) try page.setNotice(&message);
        },
    }
}

fn endPageWait(self: *Screen, page: *ui.Page) void {
    self.page_wait = null;
    page.endWait();
}

fn showGenerating(
    self: *Screen,
    page: *ui.Page,
    generating: *const application.State.Result.Generating,
) !void {
    if (generating.retry) |attempt| {
        const message = try wording.event(self.gpa, &.{ .attempt_failed = attempt });
        defer message.deinit(self.gpa);
        if (!sameMessage(&page.retry, &message)) try page.setRetry(&message);
    }
    if (self.page_wait == null) self.page_wait = .{ .started_ms = generating.started_ms };
    const wait = &self.page_wait.?;
    wait.thinking = generating.thinking;
}

fn sameMessage(maybe_shown: *const ?ui.Message, message: *const ui.Message) bool {
    const shown = maybe_shown.* orelse return false;
    return shown.severity == message.severity and std.mem.eql(u8, shown.content, message.content);
}

pub fn setDraft(self: *Screen, text: []const u8) !void {
    var editor = ui.Editor.init(self.gpa);
    errdefer editor.deinit();
    try editor.insert(text);
    self.editor.deinit();
    self.editor = editor;
}

pub fn openPicker(self: *Screen, options: *const PickerOptions) !void {
    const step = self.stepPosition(options.depth);
    const picker = try ui.Picker.init(self.gpa, options.title, options.options, &.{
        .current = options.current,
        .preselected = options.preselected,
        .position = if (options.cursor) |cursor| .{
            .cursor = cursor,
            .scroll = step.scroll,
            .rotation = step.rotation,
        } else null,
        .can_step_back = options.depth > 0,
        .deletes = options.deletes,
    });
    self.leaveWidget();
    self.widget = .{ .picking = picker };
    self.picker_depth = options.depth;
}

fn stepPosition(self: *Screen, depth: usize) ui.Picker.Position {
    const previous = self.activePicker() orelse return .{};
    if (depth > self.picker_depth) {
        if (self.picker_depth < picker_positions_max)
            self.picker_positions[self.picker_depth] = previous.position();
        return .{};
    }
    if (depth < self.picker_depth and depth < picker_positions_max)
        return self.picker_positions[depth];
    return .{};
}

pub fn closePicker(self: *Screen) void {
    switch (self.widget) {
        .picking => |*picker| {
            picker.deinit();
            self.widget = .prompt;
        },
        .prompt, .turn, .page => {},
    }
}

pub fn beginPickerWait(self: *Screen, text: []const u8) !void {
    try self.widget.picking.beginWait(text);
    self.animation.restart();
}

pub fn openPage(self: *Screen, options: *const ui.Page.Options) !void {
    std.debug.assert(self.widget == .prompt);
    var page = try ui.Page.init(self.gpa, options);
    page.reflow(.{ .columns = self.columns, .rows = self.rows });
    self.page_view.forget();
    self.page_view.resetScreen();
    self.widget = .{ .page = page };
}

fn pageWaiting(self: *const Screen, page: *const ui.Page) bool {
    return self.page_wait != null and page.text().len == 0 and page.notice == null;
}

fn showPageWait(self: *Screen, page: *ui.Page, now_ms: i64) void {
    if (!self.pageWaiting(page)) return;
    const wait = &self.page_wait.?;
    if (!wait.outdated(now_ms)) return;
    const shown = wait.at(now_ms);
    page.refreshWait(&shown);
    wait.shown = shown;
}

pub fn closePage(self: *Screen) void {
    self.page_wait = null;
    self.result_page = null;
    switch (self.widget) {
        .page => |*page| {
            page.deinit();
            self.widget = .prompt;
        },
        .prompt, .turn, .picking => {},
    }
}

fn setBranch(self: *Screen, maybe_name: ?[]const u8) void {
    if (self.branch()) |shown| if (maybe_name) |name| if (std.mem.eql(u8, shown, name)) return;
    self.branch_length = if (maybe_name) |name| length: {
        std.debug.assert(name.len <= self.branch_buffer.len);
        @memcpy(self.branch_buffer[0..name.len], name);
        break :length name.len;
    } else null;
}

pub fn branch(self: *const Screen) ?[]const u8 {
    const length = self.branch_length orelse return null;
    return self.branch_buffer[0..length];
}

fn adoptDisplay(self: *Screen, display: *const application.Settings.Display) void {
    self.window_pages = display.window_pages;
    self.gauge = display.gauge;
    self.animation.restyle(display.animation, self.seed);
}

pub fn restore(self: *Screen, snapshot: *const application.Snapshot) !void {
    const state = &snapshot.state;
    var restored = Screen.init(self.gpa, self.view.writer, state.choice.effort, self.seed);
    errdefer restored.deinit();
    restored.intro = self.intro;
    restored.startup_failures = self.startup_failures;
    self.startup_failures = .empty;
    restored.repaint_transcript = self.repaint_transcript or
        self.transcript.block_list.items.len > 0;
    restored.verbose = self.verbose;
    restored.animation = self.animation;
    const display = snapshot.settings.display();
    restored.adoptDisplay(&display);
    restored.display_roots = .{
        .working_directory = snapshot.working_directory,
        .home_directory = snapshot.home_directory,
    };
    restored.directory_shown = self.directory_shown;
    restored.mcp_access = self.mcp_access;
    restored.statistics = snapshot.statistics;
    restored.picker_positions = self.picker_positions;
    restored.picker_depth = self.picker_depth;
    try restored.appendIntro();
    try restored.transcript.block_list.ensureUnusedCapacity(self.gpa, snapshot.records.len);
    for (snapshot.records) |*record|
        restored.transcript.block_list.appendAssumeCapacity(try restored.blockFrom(record));
    try restored.applyState(state);
    if (state.work == .turn) try restored.showLive(&snapshot.live);
    if (restored.result_page) |shown| {
        const page = restored.activePage().?;
        if (self.result_page) |previous| if (previous.id == shown.id) {
            page.restorePosition(self.activePage().?);
        };
    }
    const local = switch (self.widget) {
        .picking => true,
        .page => self.result_page == null,
        .prompt, .turn => false,
    };
    if (self.notice != null and self.notice_id == state.notice_id) {
        restored.clearNotice();
        restored.notice = self.notice;
        restored.confirmation = self.confirmation;
        restored.notice_shown_ms = self.notice_shown_ms;
        self.notice = null;
    }
    if (local and restored.widget == .prompt) {
        restored.widget = self.widget;
        self.widget = .prompt;
        std.mem.swap(terminal.View, &self.page_view, &restored.page_view);
    }
    const editor = self.editor;
    self.editor = restored.editor;
    restored.editor = editor;
    std.mem.swap(terminal.View, &self.view, &restored.view);
    const roots = self.display_roots;
    self.deinit();
    self.* = restored;
    self.display_roots = roots;
}

pub fn paint(
    self: *Screen,
    window_size: terminal.View.Size,
    time: Time,
    caption: *const ?ui.Caption,
) !void {
    const size: terminal.View.Size = .{
        .columns = @max(window_size.columns, 1),
        .rows = @max(window_size.rows, 1),
    };
    self.columns = size.columns;
    self.rows = size.rows;
    switch (self.widget) {
        .page => |*page| {
            self.showPageWait(page, time.awake_ms);
            page.reflow(size);
            const scene: layout.Scene = .{ .page = page };
            try layout.project(self.gpa, &self.page_view, size, &scene);
            return;
        },
        .prompt, .turn, .picking => {},
    }

    self.transcript.present(self.verbose);
    if (self.notice != null and self.notice_shown_ms == null) self.notice_shown_ms = time.boot_ms;
    const status = self.statusInfo(time.boot_ms);

    const tail: layout.Tail = switch (self.widget) {
        .prompt => prompt: {
            self.editor.reflow(size, layout.editorRows(size.rows));
            break :prompt .{
                .prompt = .{
                    .caption = caption.*,
                    .editor = &self.editor,
                },
            };
        },
        .turn => |*turn| turn: {
            self.editor.reflow(size, layout.editorRows(size.rows));
            const shown = self.editor.shownRows(size, layout.editorRows(size.rows));
            self.animation.fit(&.{
                .columns = size.columns,
                .top_label_end = ui.paint.hiddenLabelEnd(&.{
                    .edge = .top,
                    .more = shown.hidden_above,
                    .columns = size.columns,
                }),
                .bottom_label_end = ui.paint.hiddenLabelEnd(&.{
                    .edge = .bottom,
                    .more = shown.hidden_below,
                    .columns = size.columns,
                }),
            });
            const work = try turn.work(self.gpa, &.{
                .now_ms = time.awake_ms,
                .open = self.transcript.openWork(),
                .verbose = self.verbose,
                .thresholds = self.gauge,
            });
            break :turn .{
                .turn = .{
                    .work = work,
                    .activity = self.animation.activity(&.{ .grows = true }),
                    .caption = caption.*,
                    .editor = &self.editor,
                },
            };
        },
        .picking => |*picker| picking: {
            try picker.reflow(size, layout.pickerRows(size.rows));
            const activity: ?ui.paint.Activity = if (picker.waiting()) activity: {
                self.animation.fit(&.{ .columns = size.columns });
                break :activity self.animation.activity(&.{ .grows = false });
            } else null;
            break :picking .{ .picking = .{ .picker = picker, .activity = activity } };
        },
        .page => unreachable,
    };
    const scene: layout.Scene = .{ .conversation = .{
        .window_pages = self.window_pages,
        .repaint = self.repaint_transcript,
        .transcript = self.transcript.block_list.items,
        .tail = tail,
        .status = &status,
    } };
    try layout.project(self.gpa, &self.view, size, &scene);
    self.repaint_transcript = false;
}

fn statusInfo(self: *const Screen, boot_ms: i64) ui.status.Info {
    const statistics = &self.statistics;
    return .{
        .directory = self.directory_shown,
        .branch = self.branch(),
        .context_tokens = statistics.context_tokens,
        .cache = if (fresh(application.Usage, &statistics.cache, boot_ms)) |reading|
            reading.value
        else
            null,
        .cost = statistics.cost,
        .context_window = if (self.choice.model) |found| found.context_window else null,
        .model = if (self.choice.model) |*found| found.name() else null,
        .effort = @tagName(self.choice.effort),
        .account = self.choice.accountId(),
        .quota = if (fresh(application.Quota, &statistics.quota, boot_ms)) |reading|
            .{ .windows = reading.value, .age_ms = boot_ms - reading.seen_ms }
        else
            null,
        .credits = if (fresh(application.Credits, &statistics.credits, boot_ms)) |reading|
            reading.value
        else
            null,
        .mcp_access = self.mcp_access,
        .gauge = self.gauge,
        .notice = self.notice,
        .confirmation = self.confirmation,
    };
}

fn fresh(
    comptime Value: type,
    maybe_reading: *const ?application.Statistics.Reading(Value),
    boot_ms: i64,
) ?*const application.Statistics.Reading(Value) {
    const reading = if (maybe_reading.*) |*reading| reading else return null;
    return if (boot_ms - reading.seen_ms < reference.reading_age_ms_max) reading else null;
}

pub fn readingExpiryMs(self: *const Screen, painted_ms: i64) ?i64 {
    const statistics = &self.statistics;
    var earliest_ms: ?i64 = null;
    inline for (.{ &statistics.cache, &statistics.quota, &statistics.credits }) |maybe_reading| {
        if (maybe_reading.*) |*reading| {
            const expiry_ms = reading.seen_ms + reference.reading_age_ms_max;
            if (expiry_ms > painted_ms) earliest_ms = @min(earliest_ms orelse expiry_ms, expiry_ms);
        }
    }
    return earliest_ms;
}

pub fn noticeExpiryMs(self: *const Screen) ?i64 {
    const notice = self.notice orelse return null;
    if (notice.severity != .information or self.confirmation != null) return null;
    const shown_ms = self.notice_shown_ms orelse return null;
    return shown_ms + reference.information_age_ms_max;
}

pub fn parkCursor(self: *Screen) !void {
    try self.view.parkCursor();
}

pub fn advanceFrame(self: *Screen, now_ms: i64) bool {
    var activity_changed = false;
    switch (self.widget) {
        .turn => {
            self.animation.advance();
            activity_changed = true;
        },
        .picking => |*picker| if (picker.waiting()) {
            self.animation.advance();
            activity_changed = true;
        },
        .page => |*page| if (self.pageWaiting(page)) {
            activity_changed = self.page_wait.?.outdated(now_ms);
        },
        .prompt => {},
    }
    return activity_changed;
}

pub fn animating(self: *const Screen) bool {
    return switch (self.widget) {
        .turn => true,
        .picking => |*picker| picker.waiting(),
        .page => |*page| self.pageWaiting(page),
        .prompt => false,
    };
}

pub fn runningCommand(self: *const Screen) ?application.ToolProgress.Command {
    const turn = switch (self.widget) {
        .turn => |*turn| turn,
        .prompt, .picking, .page => return null,
    };
    const live: application.Live = .{ .calls = turn.calls.items };
    return live.runningCommand();
}

pub fn activePicker(self: *Screen) ?*ui.Picker {
    return switch (self.widget) {
        .picking => |*picker| picker,
        .prompt, .turn, .page => null,
    };
}

pub fn activePage(self: *Screen) ?*ui.Page {
    return switch (self.widget) {
        .page => |*page| page,
        .prompt, .turn, .picking => null,
    };
}

fn activeTurn(self: *Screen) ?*Turn {
    return switch (self.widget) {
        .turn => |*turn| turn,
        .prompt, .picking, .page => null,
    };
}

test "a turn streams reasoning and text into blocks, commits them, and ends at the prompt" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try std.testing.expect(rig.screen.widget == .turn);

    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "weigh " });
    try rig.apply(&.{ .reasoning = "it" });
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "hel" });
    try rig.apply(&.{ .text = "lo" });
    try rig.apply(&.{ .usage = .{ .input = 1_000_000, .output = 1_000_000 } });
    try rig.apply(&.{ .context = 2_000_000 });
    try rig.expectKinds(&.{ .user, .thinking, .model });
    try std.testing.expectEqualStrings("weigh it", rig.blocks()[1].content.thinking.items);
    try std.testing.expectEqualStrings("hello", rig.blocks()[2].content.model.items);
    try std.testing.expectApproxEqAbs(@as(f64, 18), rig.screen.statusInfo(0).cost, 1e-9);

    try rig.apply(&.committed);
    try std.testing.expectApproxEqAbs(@as(f64, 18), rig.screen.statusInfo(0).cost, 1e-9);
    try std.testing.expectEqual(@as(?u64, 2_000_000), rig.screen.statusInfo(0).context_tokens);

    try rig.end(&.{ .stopped = .complete });
    try rig.expectKinds(&.{ .user, .thinking, .model });
    const painted = try rig.paintPlain(80);
    defer std.testing.allocator.free(painted);
    try testing.expectContains(painted, "hello");
    try testing.expectContains(painted, "weigh it");
}

fn testModel() accounts.Model {
    var model = accounts.Model.init("claude-sonnet-4-6") catch unreachable;
    model.context_window = 1_000_000;
    model.thinking = .supported;
    model.addEffort(.low);
    model.addEffort(.high);
    model.price = .{ .input = 3, .output = 15, .cache_read = 0.3, .cache_write = 3.75 };
    return model;
}

const Rig = struct {
    out: std.Io.Writer.Allocating,
    screen: Screen,
    reduction: application.testing.Reduction,
    time: Time,

    fn init(self: *Rig) void {
        self.initWith(std.testing.allocator, null);
    }

    fn initWith(self: *Rig, gpa: std.mem.Allocator, writer: ?*std.Io.Writer) void {
        self.out = .init(gpa);
        self.screen = Screen.init(gpa, writer orelse &self.out.writer, .high, 1);
        const choice: application.Choice = .{
            .account = accounts.testing.anthropic_plan,
            .model = testModel(),
            .effort = .high,
        };
        self.screen.choice = choice;
        self.reduction.init(std.testing.allocator, choice);
        self.time = .{ .awake_ms = 0, .boot_ms = 0 };
    }

    fn deinit(self: *Rig) void {
        self.reduction.deinit();
        self.screen.deinit();
        self.out.deinit();
    }

    fn selectAnimation(self: *Rig, animation: application.Settings.Animation) !void {
        try self.screen.restore(&.{
            .records = &.{},
            .statistics = .{},
            .state = .{ .choice = self.screen.choice },
            .settings = .{ .animation = animation },
            .working_directory = "/work",
            .home_directory = "/home",
        });
    }

    fn forward(self: *Rig) error{OutOfMemory}!void {
        defer self.reduction.clear();
        for (self.reduction.events.items) |*event| try self.mirror(event);
    }

    fn choose(self: *Rig, choice: *const application.Choice) error{OutOfMemory}!void {
        self.reduction.surface.showChoice(choice);
        self.reduction.flush();
        try self.forward();
    }

    fn start(self: *Rig, text: []const u8) error{OutOfMemory}!void {
        try self.reduction.start(text);
        try self.forward();
    }

    fn addUser(self: *Rig, text: []const u8) error{OutOfMemory}!void {
        try self.reduction.surface.appendUser(text);
        self.reduction.flush();
        try self.forward();
    }

    fn addSkill(self: *Rig, skill: *const application.SkillLoaded) error{OutOfMemory}!void {
        try self.reduction.surface.appendSkillNote(skill);
        self.reduction.flush();
        try self.forward();
    }

    fn step(self: *Rig, event: *const core.Session.Event) error{OutOfMemory}!?core.Session.Outcome {
        const outcome = try self.reduction.apply(event, .{
            .awake_ms = self.time.awake_ms,
            .boot_ms = self.time.boot_ms,
        });
        try self.forward();
        return outcome;
    }

    fn mirror(self: *Rig, event: *const application.Event) !void {
        if (changeOf(event)) |*change| try self.screen.applyChange(change);
        if (event.* == .state) try self.screen.applyState(&self.shown(&event.state));
    }

    fn shown(self: *const Rig, value: *const application.State) application.State {
        var result = value.*;
        result.branch = self.screen.branch();
        return result;
    }

    fn showResult(self: *Rig, result: *const application.State.Result) !void {
        try self.screen.applyState(&self.shown(&.{
            .work = if (result.phase == .generating) .{ .aside = result.id } else .idle,
            .result = result.*,
            .notice_id = self.screen.notice_id,
            .choice = self.screen.choice,
        }));
    }

    fn setRetry(self: *Rig, text: []const u8) !void {
        try self.screen.activePage().?.setRetry(&.{ .content = text, .severity = .information });
    }

    fn apply(self: *Rig, event: *const core.Session.Event) !void {
        try std.testing.expect(try self.step(event) == null);
    }

    fn end(self: *Rig, outcome: *const core.Session.Outcome) !void {
        const ended = try self.step(&.{ .turn_ended = outcome.* }) orelse
            return error.TestExpectedTurnEnd;
        try std.testing.expectEqual(std.meta.activeTag(outcome.*), std.meta.activeTag(ended));
        try std.testing.expect(self.screen.widget == .prompt);
    }

    fn blocks(self: *const Rig) []const ui.Block {
        return self.screen.transcript.block_list.items;
    }

    fn expectKinds(self: *const Rig, expected: []const ui.Block.Kind) !void {
        const actual = self.blocks();
        try std.testing.expectEqual(expected.len, actual.len);
        for (expected, actual) |kind, block| {
            try std.testing.expectEqual(kind, std.meta.activeTag(block.content));
        }
    }

    fn eventText(self: *const Rig, index: usize) []const u8 {
        return self.blocks()[index].content.event.text.items;
    }

    fn paintInto(self: *Rig, emulator: *terminal.testing.Emulator, size: terminal.View.Size) !void {
        self.out.clearRetainingCapacity();
        try self.screen.paint(size, self.time, &no_caption);
        try emulator.feed(self.out.written());
    }

    fn paintPlain(self: *Rig, columns: usize) ![]u8 {
        self.out.clearRetainingCapacity();
        try self.screen.paint(.{ .columns = columns, .rows = 24 }, self.time, &no_caption);
        return terminal.testing.plainText(std.testing.allocator, self.out.written());
    }
};

const no_caption: ?ui.Caption = null;
const overloaded_attempt: application.Record.Event.Attempt = .{
    .attempt = 1,
    .reason = .overloaded,
    .details = null,
    .delay_ms = 0,
};

test "tool metadata removes whole segments after a call" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "read",
        .name = "read",
        .arguments = "{\"path\":\"a very long path with a · separator.zig\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try rig.apply(&.{ .tool_started = call });
    var output: core.Tool.Output = .{};
    output.measures.put(.lines, 120);
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    for ([_]usize{ 40, 60 }) |columns| {
        const narrow = try rig.paintPlain(columns);
        defer gpa.free(narrow);
        try testing.expectContains(narrow, "Tool: read (complete)");
        try std.testing.expect(std.mem.find(u8, narrow, "File:") == null);
        try std.testing.expect(std.mem.find(u8, narrow, "Lines:") == null);
        try std.testing.expect(std.mem.find(u8, narrow, "Time:") == null);
        try std.testing.expectEqual(
            @as(usize, 1),
            rig.blocks()[1].rows(columns),
        );
    }
    const wide = try rig.paintPlain(120);
    defer gpa.free(wide);
    try testing.expectContains(wide, "Tool: read (complete) · File: " ++
        "a very long path with a · separator.zig · Lines: 120");
}

test "a completed verbose command keeps its source lines in the gutter" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "bash",
        .name = "bash",
        .arguments = "{\"command\":\"cat <<'EOF'\\n  first\\n\\n" ++
            "a long command line that must wrap and keep its final-word\\nEOF\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_started = call });
    var output: core.Tool.Output = .{};
    output.measures.put(.duration_ms, 3_000);
    output.measures.put(.exit_code, 0);
    output.measures.put(.lines, 1);
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const painted = try rig.paintPlain(48);
    defer gpa.free(painted);
    var rows = std.mem.splitSequence(u8, painted, "\r\n");
    while (rows.next()) |row| {
        if (std.mem.startsWith(u8, row, "Tool: bash (complete)")) break;
    } else return error.TestUnexpectedResult;
    const expected = [_][]const u8{
        "$ cat <<'EOF'",
        "    first",
        "",
        "  a long command line that must wrap and keep",
        "↪ its final-word",
        "  EOF",
    };
    for (expected) |line| {
        try std.testing.expectEqualStrings(line, std.mem.trimEnd(u8, rows.next().?, " "));
    }
}

test "a running tool uses the final call name instead of the streamed name" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    try rig.apply(&.{ .tool_call_started = "partial" });
    try rig.apply(&.{ .tool_started = .{
        .id = "call",
        .name = "write",
        .arguments = "{\"path\":\"a.zig\",\"content\":\"text\"}",
    } });
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try expectSummary(
        painted,
        "Work: agent runs write · Time: 0s",
    );
    try std.testing.expect(std.mem.find(u8, painted, "partial") == null);
}

test "a canceled call shows the time that it ran, and a call that never ran shows none" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const grep: core.Tool.Call = .{
        .id = "grep",
        .name = "grep",
        .arguments = "{\"pattern\":\"needle\"}",
    };
    const read: core.Tool.Call = .{
        .id = "read",
        .name = "read",
        .arguments = "{\"path\":\"a.zig\"}",
    };
    try rig.apply(&.{ .tool_call_started = grep.name });
    try rig.apply(&.{ .tool_call_started = read.name });
    try rig.apply(&.{ .tool_started = grep });
    rig.time.awake_ms += 4_200;
    for ([_]core.Tool.Call{ grep, read }) |call| {
        try rig.apply(&.{ .tool_result = .{
            .call = call,
            .output = .{ .content = "x", .conditions = .initOne(.canceled) },
        } });
    }
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try testing.expectContains(painted, "Tool: grep (canceled) · Time: 4.2s · Pattern: needle");
    try testing.expectContains(painted, "Tool: read (canceled) · File: a.zig");
    try std.testing.expect(std.mem.find(u8, painted, "Tool: read (canceled) · Time") == null);
}

test "a search that stops early reads as partial and puts its limit before its counts" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "grep",
        .name = "grep",
        .arguments = "{\"pattern\":\"needle\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_started = call });
    var output: core.Tool.Output = .{};
    output.measures.put(.duration_ms, 500);
    output.measures.put(.matches, 8);
    output.conditions.insert(.time_limit_reached);
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const wide = try rig.paintPlain(120);
    defer gpa.free(wide);
    try testing.expectContains(wide, "Tool: grep (partial) · Time: 500ms · Pattern: needle · " ++
        "Stopped: time limit · Matches: 8");
    const narrow = try rig.paintPlain(25);
    defer gpa.free(narrow);
    try testing.expectContains(narrow, "Tool: grep (partial)");
    try std.testing.expect(std.mem.find(u8, narrow, "Stopped:") == null);
}

test "omitted find matches keep a complete outcome without a condition" {
    var output: core.Tool.Output = .{};
    output.measures.put(.duration_ms, 0);
    output.measures.put(.matches, 1);
    output.measures.put(.matches_omitted, 1);
    try expectCompleteResult(&.{
        .id = "find",
        .name = "find",
        .arguments = "{\"pattern\":\"*.zig\",\"limit\":1}",
    }, &output);
}

test "a partial read window keeps a complete outcome without a condition" {
    var output: core.Tool.Output = .{};
    output.measures.put(.lines, 50);
    output.measures.put(.line_first, 1);
    output.measures.put(.lines_total, 300);
    try expectCompleteResult(&.{
        .id = "read",
        .name = "read",
        .arguments = "{\"path\":\"a.zig\"}",
    }, &output);
}

fn expectCompleteResult(call: *const core.Tool.Call, output: *const core.Tool.Output) !void {
    const gpa = std.testing.allocator;
    const expected = try gpa.print("Tool: {s} (complete)", .{call.name});
    defer gpa.free(expected);
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_started = call.* });
    try rig.apply(&.{ .tool_result = .{ .call = call.*, .output = output.* } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const narrow = try rig.paintPlain(25);
    defer gpa.free(narrow);
    try testing.expectContains(narrow, expected);
    try std.testing.expect(std.mem.find(u8, narrow, "Lines:") == null);
    try std.testing.expect(std.mem.find(u8, narrow, "Matches:") == null);
}

fn expectSummary(painted: []const u8, expected: []const u8) !void {
    var lines = std.mem.splitScalar(u8, painted, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, "\r "), expected)) return;
    }
    std.debug.print("expected the row \"{s}\" in:\n{s}\n", .{ expected, painted });
    return error.TestExpectedSummary;
}

fn checkWorkAllocations(gpa: std.mem.Allocator) error{OutOfMemory}!void {
    var rig: Rig = undefined;
    rig.initWith(gpa, null);
    defer rig.deinit();
    const screen = &rig.screen;
    screen.setVerbose(!screen.verbose);
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "call",
        .name = "read",
        .arguments = "{\"path\":\"src/App.zig\"}",
    };
    var output: core.Tool.Output = .{ .content = "text" };
    output.measures.put(.lines, 1);
    const events = [_]core.Session.Event{
        .reasoning_started,
        .{ .reasoning = "first" },
        .reasoning_started,
        .{ .reasoning = "discard" },
        .{ .tail_discarded = 1 },
        .reasoning_started,
        .{ .reasoning = "second" },
        .{ .tool_call_started = "read" },
        .{ .tool_call_arguments = call.arguments },
        .{ .tool_started = call },
        .{ .tool_result = .{ .call = call, .output = output } },
        .committed,
        .{ .turn_ended = .{ .stopped = .complete } },
    };
    rig.time = .{ .awake_ms = 2_000, .boot_ms = 2_000 };
    for (&events) |*event| _ = try rig.step(event);
    try rig.start("next");
    const canceled = [_]core.Session.Event{
        .reasoning_started,
        .{ .reasoning = "partial" },
        .{ .tail_discarded = 1 },
        .{ .turn_ended = .canceled },
    };
    rig.time = .{ .awake_ms = 4_000, .boot_ms = 4_000 };
    for (&canceled) |*event| _ = try rig.step(event);
    screen.setVerbose(!screen.verbose);
}

test "work summaries and tool events free each partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkWorkAllocations,
        .{},
    );
}

test "tool commands and metadata release each partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkToolAllocations,
        .{},
    );
}

fn checkToolAllocations(gpa: std.mem.Allocator) !void {
    var output_buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output_buffer.deinit();
    var rig: Rig = undefined;
    rig.initWith(gpa, &output_buffer.writer);
    defer rig.deinit();
    const screen = &rig.screen;
    screen.setVerbose(!screen.verbose);
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "bash",
        .name = "bash",
        .arguments = "{\"command\":\"printf first\\n  printf a-long-final-word\"}",
    };
    const events = [_]core.Session.Event{
        .{ .tool_call_started = "bash" },
        .{ .tool_call_arguments = call.arguments },
        .{ .tool_call_started = "read" },
        .{ .tool_started = call },
    };
    for (&events) |*event| _ = try rig.step(event);
    for ([_]usize{ 80, 20 }) |columns| {
        rig.time.awake_ms += 1_000;
        try screen.paint(.{ .columns = columns, .rows = 24 }, rig.time, &no_caption);
    }
    var output: core.Tool.Output = .{};
    output.measures.put(.duration_ms, 2_000);
    output.measures.put(.exit_code, 0);
    output.conditions.insert(.output_truncated);
    _ = try rig.step(&.{ .tool_result = .{ .call = call, .output = output } });
    const read: core.Tool.Call = .{
        .id = "read",
        .name = "read",
        .arguments = "{\"path\":\"a · b.zig\"}",
    };
    _ = try rig.step(&.{ .tool_started = read });
    var failure: core.Tool.Output = .{ .content = "Drinky could not read the complete file." };
    failure.conditions.insert(.path_missing);
    _ = try rig.step(&.{ .tool_result = .{ .call = read, .output = failure } });
    const grep: core.Tool.Call = .{
        .id = "grep",
        .name = "grep",
        .arguments = "{\"pattern\":\"needle\"}",
    };
    _ = try rig.step(&.{ .tool_call_started = grep.name });
    _ = try rig.step(&.{ .tool_started = grep });
    var partial: core.Tool.Output = .{};
    partial.conditions.insert(.time_limit_reached);
    partial.conditions.insert(.match_limit_reached);
    partial.conditions.insert(.byte_limit_reached);
    partial.conditions.insert(.incomplete);
    _ = try rig.step(&.{ .tool_result = .{ .call = grep, .output = partial } });
    try rig.addSkill(&.{ .name = "zig-style", .source = "a · b/SKILL.md" });
    screen.setVerbose(!screen.verbose);
    try screen.paint(.{ .columns = 30, .rows = 24 }, rig.time, &no_caption);
}

test "a device write failure stays distinct from an allocation failure" {
    var writer: std.Io.Writer = .failing;
    var screen = Screen.init(std.testing.allocator, &writer, .high, 1);
    defer screen.deinit();
    try std.testing.expectError(
        error.WriteFailed,
        screen.paint(.{ .columns = 80, .rows = 24 }, .{ .awake_ms = 0, .boot_ms = 0 }, &no_caption),
    );
}

test "a work row in a small window keeps its current measurements and final status" {
    const gpa = std.testing.allocator;
    const size: terminal.View.Size = .{ .columns = 80, .rows = 2 };
    var device: terminal.testing.FakeDevice = undefined;
    try device.init(gpa, std.testing.io, size);
    defer device.deinit();
    var rig: Rig = undefined;
    rig.initWith(gpa, device.device().writer());
    defer rig.deinit();
    const screen = &rig.screen;
    screen.window_pages = 1;
    screen.setVerbose(!screen.verbose);
    try rig.start("prompt");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "abc" });
    try screen.paint(size, rig.time, &no_caption);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const first = try device.snapshot(arena.allocator());
    try expectSummary(
        try std.mem.join(arena.allocator(), "\n", first.rows),
        "Work: agent thinks · Time: 0s",
    );
    rig.time.awake_ms = 3_000;
    try rig.apply(&.{ .reasoning = "def" });
    try screen.paint(size, rig.time, &no_caption);
    const active = try device.snapshot(arena.allocator());
    const active_rows = try std.mem.join(arena.allocator(), "\n", active.rows);
    try expectSummary(
        active_rows,
        "Work: agent thinks · Time: 3s",
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active_rows, "Work: "));
    rig.time.awake_ms = 4_000;
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    try screen.paint(size, rig.time, &no_caption);
    const complete = try device.snapshot(arena.allocator());
    const complete_rows = try std.mem.join(arena.allocator(), "\n", complete.rows);
    try expectSummary(
        complete_rows,
        "Work: complete · Time: 4s · Tool calls: 0",
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, complete_rows, "Work: "));
}

test "a work update inside the frame keeps all history above the visible screen" {
    const gpa = std.testing.allocator;
    const size: terminal.View.Size = .{ .columns = 80, .rows = 8 };
    var device: terminal.testing.FakeDevice = undefined;
    try device.init(gpa, std.testing.io, size);
    defer device.deinit();
    var rig: Rig = undefined;
    rig.initWith(gpa, device.device().writer());
    defer rig.deinit();
    const screen = &rig.screen;
    for (0..99) |index| {
        const text = try gpa.print("message-{d}", .{index});
        defer gpa.free(text);
        try rig.addUser(text);
    }
    try screen.setDraft("line1\nline2\nline3\nline4\nline5");
    try rig.start("message-99");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "abc" });
    screen.setVerbose(!screen.verbose);
    try screen.paint(size, rig.time, &no_caption);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const first = try device.snapshot(arena.allocator());
    var first_count: usize = 0;
    for (first.rows) |row| first_count += @intFromBool(std.mem.startsWith(u8, row, "message-"));
    try std.testing.expectEqual(@as(usize, 100), first_count);
    rig.time.awake_ms = 3_000;
    try rig.apply(&.{ .reasoning = "def" });
    try screen.paint(size, rig.time, &no_caption);
    const active = try device.snapshot(arena.allocator());
    var active_count: usize = 0;
    for (active.rows) |row| {
        active_count += @intFromBool(std.mem.startsWith(u8, row, "message-"));
    }
    try std.testing.expectEqual(@as(usize, 100), active_count);
    try expectSummary(
        try std.mem.join(arena.allocator(), "\n", active.rows),
        "Work: agent thinks · Time: 3s",
    );
}

test "a verbose work end above the window keeps the scrollback" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.window_pages = 1;
    try rig.start("prompt");
    try rig.apply(&.reasoning_started);
    var reasoning = try ui.testing.numberedLines(gpa, 40);
    defer reasoning.deinit(gpa);
    try rig.apply(&.{ .reasoning = reasoning.items });
    const before = try rig.paintPlain(80);
    defer gpa.free(before);
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    const after = try rig.paintPlain(80);
    defer gpa.free(after);
    try testing.expectContains(after, "answer");
    try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[3J") == null);
}

test "a tool call taller than the window keeps the scrollback while it runs and when it ends" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try std.testing.expect(rig.screen.verbose);
    try rig.start("prompt");
    var arguments: std.Io.Writer.Allocating = .init(gpa);
    defer arguments.deinit();
    try arguments.writer.writeAll("{\"command\":\"");
    for (0..40) |index| try arguments.writer.print("echo {d}\\n", .{index});
    try arguments.writer.writeAll("\"}");
    const call: core.Tool.Call = .{
        .id = "bash",
        .name = "bash",
        .arguments = arguments.written(),
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try rig.apply(&.{ .tool_started = call });
    var emulator = try terminal.testing.Emulator.init(gpa, 80);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 80, .rows = 24 };
    emulator.resize(size.rows);
    for (0..3) |second| {
        rig.time.awake_ms = @intCast(second * std.time.ms_per_s);
        try rig.paintInto(&emulator, size);
        try std.testing.expect(
            std.mem.find(u8, rig.out.written(), terminal.escape.screen_reset) == null,
        );
    }
    var output: core.Tool.Output = .{};
    output.measures.put(.duration_ms, 3_000);
    output.measures.put(.exit_code, 0);
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
    try rig.paintInto(&emulator, size);
    try std.testing.expect(
        std.mem.find(u8, rig.out.written(), terminal.escape.screen_reset) == null,
    );
    var command_rows: usize = 0;
    for (emulator.document.items) |row| {
        const text = std.mem.trimEnd(u8, row.items, " ");
        command_rows += @intFromBool(std.mem.startsWith(u8, text, "$ echo ") or
            std.mem.startsWith(u8, text, "  echo "));
    }
    try std.testing.expectEqual(@as(usize, 40), command_rows);
}

test "the smallest window keeps one draft row inside the animated editor frame" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.screen.setDraft("1\n2\n3\n4\n5\n6\n7");
    try rig.start("prompt");
    var emulator = try terminal.testing.Emulator.init(gpa, 80);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 80, .rows = 4 };
    emulator.resize(size.rows);
    try rig.paintInto(&emulator, size);
    for (0..40) |_| {
        _ = rig.screen.advanceFrame(0);
        try rig.paintInto(&emulator, size);
        try std.testing.expect(
            std.mem.find(u8, rig.out.written(), terminal.escape.screen_reset) == null,
        );
    }
    const top = emulator.document.items[emulator.screen_top].items;
    try std.testing.expect(std.mem.find(u8, top, "─") != null or
        std.mem.find(u8, top, "━") != null);
    const caret = emulator.document.items[emulator.screen_top + 1].items;
    try std.testing.expectEqualStrings("7", std.mem.trim(u8, caret, " "));
}

test "a tall draft in a short window keeps the scrollback while the turn streams and runs a tool" {
    const gpa = std.testing.allocator;
    for ([_]bool{ true, false }) |verbose| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(verbose);
        try rig.screen.setDraft("1\n2\n3\n4\n5\n6\n7");
        try rig.start("prompt");
        try rig.apply(&.reasoning_started);
        var emulator = try terminal.testing.Emulator.init(gpa, 80);
        defer emulator.deinit();
        const size: terminal.View.Size = .{ .columns = 80, .rows = 8 };
        emulator.resize(size.rows);
        try rig.paintInto(&emulator, size);
        const call: core.Tool.Call = .{
            .id = "bash",
            .name = "bash",
            .arguments = "{\"command\":\"zig build\"}",
        };
        for (0..8) |step| {
            if (step < 4) try rig.apply(&.{ .reasoning = "word " });
            if (step == 4) {
                try rig.apply(&.{ .tool_call_started = call.name });
                try rig.apply(&.{ .tool_started = call });
            }
            rig.time.awake_ms += std.time.ms_per_s;
            _ = rig.screen.advanceFrame(rig.time.awake_ms);
            try rig.paintInto(&emulator, size);
            try std.testing.expect(
                std.mem.find(u8, rig.out.written(), terminal.escape.screen_reset) == null,
            );
        }
    }
}

test "a verbosity toggle repaints the complete transcript beyond the window limit" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.window_pages = 1;
    for (0..60) |index| {
        const text = try gpa.print("message-{d}", .{index});
        defer gpa.free(text);
        try rig.addUser(text);
    }
    const recent = try rig.paintPlain(80);
    defer gpa.free(recent);
    try std.testing.expect(std.mem.find(u8, recent, "message-0") == null);
    for (0..2) |_| {
        rig.screen.setVerbose(!rig.screen.verbose);
        const repainted = try rig.paintPlain(80);
        defer gpa.free(repainted);
        try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, repainted, "message-"));
        try testing.expectContains(repainted, "message-0");
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[3J") != null);
        const unchanged = try rig.paintPlain(80);
        defer gpa.free(unchanged);
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[3J") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), rig.screen.window_pages);
}

test "a work summary joins consecutive thinking blocks and keeps their text and final timer" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    try rig.apply(&.reasoning_started);
    rig.time.awake_ms = 2_000;
    const empty = try rig.paintPlain(80);
    defer gpa.free(empty);
    try expectSummary(
        empty,
        "Work: agent thinks · Time: 2s",
    );
    try testing.expectContains(rig.out.written(), "\x1b[36m\x1b[2mWork: agent thinks\x1b[0m");
    try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[36;7m") == null);

    try rig.apply(&.{ .reasoning = "alpha" });
    rig.time.awake_ms = 3_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "βeta" });
    rig.time.awake_ms = 6_000;
    rig.screen.setVerbose(!rig.screen.verbose);
    rig.screen.setVerbose(!rig.screen.verbose);
    const active = try rig.paintPlain(80);
    defer gpa.free(active);
    try expectSummary(
        active,
        "Work: agent thinks · Time: 6s",
    );
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, active, "Work: "));
    try std.testing.expect(std.mem.find(u8, active, "alpha") == null);
    try std.testing.expect(std.mem.find(u8, active, "βeta") == null);

    rig.time.awake_ms = 7_000;
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    rig.time.awake_ms = 90_000;
    rig.screen.setVerbose(!rig.screen.verbose);
    rig.screen.setVerbose(!rig.screen.verbose);
    const complete = try rig.paintPlain(80);
    defer gpa.free(complete);
    try expectSummary(complete, "Work: complete · Time: 7s · Tool calls: 0");
    try testing.expectContains(complete, "answer");

    rig.screen.setVerbose(!rig.screen.verbose);
    const full = try rig.paintPlain(80);
    defer gpa.free(full);
    try testing.expectContains(full, "alpha");
    try testing.expectContains(full, "βeta");
    try std.testing.expect(std.mem.find(u8, full, "Work: ") == null);
}

test "verbose on adds no rows for thinking without visible text" {
    const gpa = std.testing.allocator;
    var expected: ?[]u8 = null;
    defer if (expected) |text| gpa.free(text);
    for ([_]?[]const u8{ null, "", " \n" }) |maybe_thinking| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.start("prompt");
        if (maybe_thinking) |thinking| {
            try rig.apply(&.reasoning_started);
            try rig.apply(&.{ .reasoning = thinking });
        }
        try rig.apply(&.text_started);
        try rig.apply(&.{ .text = "answer" });
        try rig.apply(&.committed);
        try rig.end(&.{ .stopped = .complete });
        const painted = try rig.paintPlain(80);
        if (expected) |text| {
            defer gpa.free(painted);
            try std.testing.expectEqualStrings(text, painted);
        } else {
            expected = painted;
        }
    }
}

test "work reports each terminal outcome and freezes its measurements" {
    const outcomes = [_]core.Session.Outcome{
        .{ .stopped = .complete },
        .canceled,
        .{ .failed = .{ .reason = .empty_reply } },
        .exhausted,
        .{ .stopped = .truncated },
    };
    const statuses = [_][]const u8{ "complete", "canceled", "failed", "failed", "truncated" };
    const colors = [_][]const u8{ "\x1b[32m", "\x1b[33m", "\x1b[31m", "\x1b[31m", "\x1b[33m" };
    for (&outcomes, statuses, colors) |*outcome, status, color| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        rig.time.awake_ms = 1_000;
        try rig.apply(&.reasoning_started);
        try rig.apply(&.{ .reasoning = "abc" });
        rig.time.awake_ms = 4_000;
        if (outcome.* == .stopped and outcome.stopped == .complete) {
            try rig.apply(&.committed);
        } else {
            try rig.apply(&.{ .tail_discarded = 1 });
        }
        rig.time.awake_ms = 10_000;
        try rig.end(outcome);
        rig.time.awake_ms = 50_000;
        const painted = try rig.paintPlain(80);
        defer std.testing.allocator.free(painted);
        const expected = try std.testing.allocator.print(
            "Work: {s} · Time: 9s · Tool calls: 0",
            .{status},
        );
        defer std.testing.allocator.free(expected);
        try expectSummary(painted, expected);
        const colored = try std.testing.allocator.print(
            "{s}\x1b[2mWork: {s}\x1b[0m",
            .{ color, status },
        );
        defer std.testing.allocator.free(colored);
        try testing.expectContains(rig.out.written(), colored);
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[32;7m") == null);
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[31;7m") == null);
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[36;7m") == null);
        rig.screen.setVerbose(!rig.screen.verbose);
        const thinking = try rig.paintPlain(80);
        defer std.testing.allocator.free(thinking);
        try testing.expectContains(thinking, "abc");
        try std.testing.expect(std.mem.find(u8, thinking, "Work: ") == null);
    }
}

test "a retry keeps the failed work summary separate from the new attempt" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "first" });
    rig.time.awake_ms = 1_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "second" });
    rig.time.awake_ms = 2_000;
    try rig.apply(&.{ .tail_discarded = 2 });
    rig.time.awake_ms = 9_000;
    try rig.apply(&.{ .attempt_failed = .{
        .attempt = 1,
        .failure = .{ .reason = .overloaded },
        .delay_ms = 0,
    } });
    rig.time.awake_ms = 10_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "new" });
    rig.time.awake_ms = 12_000;
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try expectSummary(painted, "Work: failed · Time: 9s · Tool calls: 0");
    try expectSummary(painted, "Work: complete · Time: 2s · Tool calls: 0");
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, painted, "Work: "));
}

test "a work row folds thinking and finished calls across steps until agent text ends it" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const read: core.Tool.Call = .{
        .id = "r1",
        .name = "read",
        .arguments = "{\"path\":\"a.zig\"}",
    };
    const bash: core.Tool.Call = .{
        .id = "b1",
        .name = "bash",
        .arguments = "{\"command\":\"zig build\"}",
    };
    rig.time.awake_ms = 1_000;
    try rig.apply(&.{ .tool_call_started = "read" });
    rig.time.awake_ms = 2_000;
    try rig.apply(&.{ .tool_started = read });
    try rig.apply(&.{ .tool_result = .{ .call = read, .output = .{ .content = "x" } } });
    try rig.apply(&.committed);
    rig.time.awake_ms = 3_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "plan" });
    try rig.apply(&.{ .tool_call_started = "bash" });
    try rig.apply(&.{ .tool_started = bash });
    rig.time.awake_ms = 5_000;
    const running = try rig.paintPlain(80);
    defer gpa.free(running);
    try expectSummary(
        running,
        "Work: agent runs bash $ zig build · Time: 4s",
    );
    try std.testing.expect(std.mem.find(u8, running, "Tool:") == null);

    try rig.apply(&.{ .tool_result = .{ .call = bash, .output = .{} } });
    try rig.apply(&.committed);
    rig.time.awake_ms = 6_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "done" });
    rig.time.awake_ms = 8_000;
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    rig.time.awake_ms = 9_000;
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const complete = try rig.paintPlain(80);
    defer gpa.free(complete);
    try expectSummary(complete, "Work: complete · Time: 7s · Tool calls: 2");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, complete, "Work: "));
    try std.testing.expect(std.mem.find(u8, complete, "Tool:") == null);
    try testing.expectContains(complete, "answer");

    rig.screen.setVerbose(!rig.screen.verbose);
    const full = try rig.paintPlain(80);
    defer gpa.free(full);
    for ([_][]const u8{ "Tool: read (complete)", "Tool: bash (complete)", "plan", "done" }) |part|
        try testing.expectContains(full, part);
    try std.testing.expect(std.mem.find(u8, full, "Work: ") == null);
}

test "verbose off names the work that runs now and hides the rows of running calls" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const idle = try rig.paintPlain(80);
    defer gpa.free(idle);
    try std.testing.expect(std.mem.find(u8, idle, "Work: ") == null);

    rig.time.awake_ms = 1_000;
    try rig.apply(&.{ .tool_call_started = "read" });
    try rig.apply(&.{ .tool_call_arguments = "{}" });
    try rig.apply(&.{ .tool_call_started = "grep" });
    try rig.apply(&.{ .tool_call_started = "read" });
    rig.time.awake_ms = 3_000;
    const streamed = try rig.paintPlain(80);
    defer gpa.free(streamed);
    try expectSummary(
        streamed,
        "Work: agent calls read, grep · Time: 2s",
    );
    try std.testing.expect(std.mem.find(u8, streamed, "Tool:") == null);

    const calls = [_]core.Tool.Call{
        .{ .id = "r1", .name = "read", .arguments = "{}" },
        .{ .id = "g1", .name = "grep", .arguments = "{}" },
        .{ .id = "r2", .name = "read", .arguments = "{}" },
    };
    for (&calls) |*call| try rig.apply(&.{ .tool_started = call.* });
    for (&calls) |*call| {
        try rig.apply(&.{ .tool_result = .{ .call = call.*, .output = .{ .content = "x" } } });
    }
    try rig.apply(&.committed);
    rig.time.awake_ms = 4_000;
    const waiting = try rig.paintPlain(80);
    defer gpa.free(waiting);
    try expectSummary(waiting, "Work: agent waits for the model · Time: 3s");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, waiting, "Work: "));

    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "next" });
    const thinking = try rig.paintPlain(80);
    defer gpa.free(thinking);
    try expectSummary(
        thinking,
        "Work: agent thinks · Time: 3s",
    );
    try rig.apply(&.committed);
    const prepared = try rig.paintPlain(80);
    defer gpa.free(prepared);
    try expectSummary(prepared, "Work: agent waits for the model · Time: 3s");
    try rig.end(&.canceled);
    const canceled = try rig.paintPlain(80);
    defer gpa.free(canceled);
    try expectSummary(canceled, "Work: canceled · Time: 3s · Tool calls: 3");
}

test "work activities name requested calls until a call runs, isolate thinking, and wait" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const calls = [_]core.Tool.Call{
        .{ .id = "r1", .name = "read", .arguments = "{}" },
        .{ .id = "g1", .name = "grep", .arguments = "{}" },
        .{ .id = "r2", .name = "read", .arguments = "{}" },
    };
    for (&calls) |*call| {
        try rig.apply(&.{ .tool_call_started = call.name });
        try rig.apply(&.{ .tool_call_arguments = call.arguments });
    }
    const streamed = try rig.paintPlain(80);
    defer gpa.free(streamed);
    try expectSummary(
        streamed,
        "Work: agent calls read, grep · Time: 0s",
    );
    try std.testing.expect(std.mem.find(u8, streamed, "Now:") == null);

    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "plan" });
    const thinking = try rig.paintPlain(80);
    defer gpa.free(thinking);
    try expectSummary(
        thinking,
        "Work: agent thinks · Time: 0s",
    );
    try rig.apply(&.{ .tool_started = calls[0] });
    const first = try rig.paintPlain(80);
    defer gpa.free(first);
    try expectSummary(first, "Work: agent runs read · Time: 0s");
    for (calls[1..]) |*call| try rig.apply(&.{ .tool_started = call.* });
    const running = try rig.paintPlain(80);
    defer gpa.free(running);
    try expectSummary(
        running,
        "Work: agent runs read, grep · Time: 0s",
    );

    for ([_]usize{ 0, 2 }) |index| {
        try rig.apply(&.{ .tool_result = .{ .call = calls[index], .output = .{} } });
        const active = try rig.paintPlain(80);
        defer gpa.free(active);
        try expectSummary(active, if (index == 0)
            "Work: agent runs grep, read · Time: 0s"
        else
            "Work: agent runs grep · Time: 0s");
    }
    try rig.apply(&.{ .tool_result = .{ .call = calls[1], .output = .{} } });
    try rig.apply(&.committed);
    rig.time.awake_ms = 1_000;
    const waiting = try rig.paintPlain(80);
    defer gpa.free(waiting);
    try expectSummary(waiting, "Work: agent waits for the model · Time: 1s");
    try rig.end(&.{ .stopped = .complete });
    const complete = try rig.paintPlain(80);
    defer gpa.free(complete);
    try expectSummary(complete, "Work: complete · Time: 1s · Tool calls: 3");
    rig.screen.setVerbose(!rig.screen.verbose);
    const full = try rig.paintPlain(80);
    defer gpa.free(full);
    try testing.expectContains(full, "plan");
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, full, "Tool:"));
}

test "work activities remove optional metrics before truncating the activity" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    for ([_][]const u8{ "read", "write", "edit", "find", "grep", "bash", "describe_drinky" }) |name|
        try rig.apply(&.{ .tool_call_started = name });
    const identity = "Work: agent calls read, write, edit, find, grep, bash, describe_drinky";
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 90, .expected = identity ++ " · Time: 0s" },
        .{ .columns = 81, .expected = identity ++ " · Time: 0s" },
        .{ .columns = 80, .expected = identity },
        .{ .columns = 70, .expected = identity },
        .{ .columns = 69, .expected = identity[0 .. identity.len - 2] ++ "…" },
        .{ .columns = 30, .expected = "Work: agent calls read, write…" },
        .{ .columns = 20, .expected = "Work: agent calls r…" },
        .{ .columns = 15, .expected = "Work: agent ca…" },
        .{ .columns = 7, .expected = "Work: …" },
        .{ .columns = 1, .expected = "…" },
    };
    for (cases) |case| {
        const painted = try rig.paintPlain(case.columns);
        defer gpa.free(painted);
        try expectSummary(painted, case.expected);
        var rows = std.mem.splitScalar(u8, painted, '\n');
        while (rows.next()) |row|
            try std.testing.expect(terminal.width.ofText(std.mem.trimEnd(u8, row, "\r")) <=
                case.columns);
        if (case.columns >= 7)
            try testing.expectContains(rig.out.written(), "\x1b[36m\x1b[2mWork: ");
    }
}

test "work activities keep complete Unicode graphemes after the prefix" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    try rig.apply(&.{ .tool_call_started = "読む👩‍💻" });
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 80, .expected = "Work: agent calls 読む👩‍💻 · Time: 0s" },
        .{ .columns = 35, .expected = "Work: agent calls 読む👩‍💻 · Time: 0s" },
        .{ .columns = 34, .expected = "Work: agent calls 読む👩‍💻" },
        .{ .columns = 24, .expected = "Work: agent calls 読む👩‍💻" },
        .{ .columns = 23, .expected = "Work: agent calls 読む…" },
        .{ .columns = 21, .expected = "Work: agent calls 読…" },
        .{ .columns = 7, .expected = "Work: …" },
    };
    for (cases) |case| {
        const painted = try rig.paintPlain(case.columns);
        defer gpa.free(painted);
        try expectSummary(painted, case.expected);
        try testing.expectContains(rig.out.written(), "\x1b[36m\x1b[2mWork: ");
    }
}

test "work activities keep the prefix for a single overwide grapheme" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "読", "👩‍💻", "🇩🇪" }) |name| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        try rig.apply(&.{ .tool_call_started = name });
        const painted = try rig.paintPlain(19);
        defer gpa.free(painted);
        try expectSummary(painted, "Work: agent calls …");
        try testing.expectContains(rig.out.written(), "\x1b[36m\x1b[2mWork: agent calls …");
    }
}

test "an attempt that fails without work closes the committed work row as complete" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const call: core.Tool.Call = .{ .id = "c1", .name = "read", .arguments = "{}" };
    try rig.apply(&.{ .tool_call_started = "read" });
    try rig.apply(&.{ .tool_started = call });
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = .{ .content = "x" } } });
    try rig.apply(&.committed);
    rig.time.awake_ms = 3_000;
    try rig.apply(&.{ .tail_discarded = 0 });
    try rig.apply(&.{ .attempt_failed = .{
        .attempt = 1,
        .failure = .{ .reason = .overloaded },
        .delay_ms = 0,
    } });
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try expectSummary(painted, "Work: complete · Time: 3s · Tool calls: 1");
}

test "agent text, a notice, and a skill note end a work run, and a commit or blank text does not" {
    const call: core.Tool.Call = .{ .id = "c1", .name = "read", .arguments = "{}" };
    const cases = [_]struct { between: []const core.Session.Event, runs: usize }{
        .{ .between = &.{.committed}, .runs = 1 },
        .{ .between = &.{
            .{ .tool_call_started = "read" },
            .{ .tool_started = call },
            .{ .tool_result = .{ .call = call, .output = .{ .content = "x" } } },
        }, .runs = 1 },
        .{ .between = &.{ .text_started, .{ .text = " \n" } }, .runs = 1 },
        .{ .between = &.{ .text_started, .{ .text = "said" } }, .runs = 2 },
        .{ .between = &.{.{ .model_served = .{ .requested = "a", .served = "b" } }}, .runs = 2 },
        .{
            .between = &.{.{ .skill_loaded = .{ .name = "zig-style", .source = "/SKILL.md" } }},
            .runs = 2,
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        try rig.apply(&.reasoning_started);
        try rig.apply(&.{ .reasoning = "a" });
        for (case.between) |*event| try rig.apply(event);
        try rig.apply(&.reasoning_started);
        try rig.apply(&.{ .reasoning = "b" });
        try rig.apply(&.committed);
        try rig.end(&.{ .stopped = .complete });
        const painted = try rig.paintPlain(80);
        defer std.testing.allocator.free(painted);
        try std.testing.expectEqual(case.runs, std.mem.count(u8, painted, "Work: "));
    }
}

test "a discard removes every part of a text run that a model notice split" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "discard-before" });
    try rig.apply(&.{ .model_served = .{ .requested = "requested", .served = "served" } });
    try rig.apply(&.{ .text = "discard-after" });
    try rig.apply(&.{ .tail_discarded = 1 });
    try rig.end(&.{ .stopped = .complete });
    const painted = try rig.paintPlain(80);
    defer std.testing.allocator.free(painted);
    try testing.expectContains(painted, "prompt");
    try std.testing.expect(std.mem.find(u8, painted, "discard-before") == null);
    try std.testing.expect(std.mem.find(u8, painted, "discard-after") == null);
}

test "work after a model notice starts a new run with its own time and status" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    rig.time.awake_ms = 1_000;
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "aaa" });
    rig.time.awake_ms = 2_000;
    try rig.apply(&.{ .model_served = .{ .requested = "requested", .served = "served" } });
    rig.time.awake_ms = 3_000;
    try rig.apply(&.{ .reasoning = "bbbb" });
    rig.time.awake_ms = 5_000;
    try rig.end(&.canceled);
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try expectSummary(painted, "Work: complete · Time: 1s · Tool calls: 0");
    try expectSummary(painted, "Work: canceled · Time: 2s · Tool calls: 0");
}

test "the open work row names a streaming call, and a cancel closes the row" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "abc" });
    try rig.apply(&.{ .tool_call_started = "read" });
    try rig.apply(&.{ .tool_call_arguments = "{\"path\":\"a\"}" });
    const open = try rig.paintPlain(80);
    defer gpa.free(open);
    try expectSummary(
        open,
        "Work: agent calls read · Time: 0s",
    );
    try rig.apply(&.{ .tail_discarded = 2 });
    try rig.end(&.canceled);
    const canceled = try rig.paintPlain(80);
    defer gpa.free(canceled);
    try expectSummary(canceled, "Work: canceled · Time: 0s · Tool calls: 0");
}

test "a verbose tool call streams and runs in the work row and ends as a block" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("run it");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "plan" });
    const thinking = try rig.paintPlain(80);
    defer gpa.free(thinking);
    try std.testing.expect(std.mem.find(u8, thinking, "Work: ") == null);

    try rig.apply(&.{ .tool_call_started = "bash" });
    try rig.apply(&.{ .tool_call_arguments = "{\"command\":" });
    try rig.apply(&.{ .tool_call_arguments = "\"zig build\"}" });
    const streamed = try rig.paintPlain(80);
    defer gpa.free(streamed);
    try expectSummary(
        streamed,
        "Work: agent calls bash · Time: 0s",
    );

    rig.time.awake_ms = 1_000;
    try rig.apply(&.{ .tool_started = .{
        .id = "c1",
        .name = "bash",
        .arguments = "{\"command\":\"zig build\"}",
    } });
    rig.time.awake_ms = 13_400;
    const running = try rig.paintPlain(80);
    defer gpa.free(running);
    try expectSummary(running, "Work: agent runs bash $ zig build · Time: 13s");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, running, "$ zig build"));

    var output: core.Tool.Output = .{ .content = "ok\n" };
    output.measures.put(.duration_ms, 1500);
    output.measures.put(.exit_code, 0);
    output.measures.put(.lines, 1);
    try rig.apply(&.{ .tool_result = .{
        .call = .{ .id = "c1", .name = "bash", .arguments = "{\"command\":\"zig build\"}" },
        .output = output,
    } });
    try rig.expectKinds(&.{ .user, .thinking, .tool_result });
    const block = rig.blocks()[2].content.tool_result;
    try std.testing.expectEqualStrings(
        "Tool: bash (complete) · Time: 1.5s · Exit code: 0 · Lines: 1\nzig build",
        block.text.items,
    );
    try std.testing.expectEqual(.success, block.metadata.identity.role);
    const done = try rig.paintPlain(80);
    defer gpa.free(done);
    try std.testing.expect(std.mem.find(u8, done, "Work: ") == null);
    try testing.expectContains(done, "\r\n$ zig build");

    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
}

test "a failed tool result keeps its sentence below the call row" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("read it");
    try rig.apply(&.{ .tool_call_started = "read" });
    const call: core.Tool.Call = .{
        .id = "c1",
        .name = "read",
        .arguments = "{\"path\":\"a.txt\"}",
    };
    try rig.apply(&.{ .tool_started = call });
    const sentence = "Drinky could not read a.txt because of error FileNotFound.";
    var output: core.Tool.Output = .{ .content = sentence };
    output.conditions.insert(.path_missing);
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
    const block = rig.blocks()[1].content.tool_result;
    try std.testing.expectEqualStrings(
        "Tool: read (failed) · File: a.txt\nError: " ++ sentence,
        block.text.items,
    );
    try std.testing.expectEqual(.@"error", block.metadata.identity.role);

    try rig.apply(&.{ .tool_call_started = "describe_drinky" });
    const describe: core.Tool.Call = .{ .id = "c2", .name = "describe_drinky", .arguments = "{}" };
    try rig.apply(&.{ .tool_started = describe });
    try rig.apply(&.{ .tool_result = .{ .call = describe, .output = .{ .content = "# Drinky" } } });
    try std.testing.expectEqualStrings(
        "Tool: describe_drinky (complete)",
        rig.blocks()[2].content.tool_result.text.items,
    );
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
}

test "a pending or completed call keeps the draft across verbosity toggles" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.screen.setDraft("draft");
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "bash",
        .name = "bash",
        .arguments = "{\"command\":\"git diff --check\\n  second\\n\\nlast-line\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_started = call });
    for (0..2) |stage| {
        rig.screen.setVerbose(!rig.screen.verbose);
        rig.screen.setVerbose(!rig.screen.verbose);
        gpa.free(try rig.paintPlain(40));
        const draft = try rig.screen.editor.expanded();
        defer gpa.free(draft);
        try std.testing.expectEqualStrings("draft", draft);
        if (stage == 0) {
            try std.testing.expect(rig.screen.widget == .turn);
            try rig.apply(&.{ .tool_result = .{ .call = call, .output = .{} } });
            try rig.apply(&.committed);
            try rig.end(&.{ .stopped = .complete });
        }
    }
}

test "verbose off shows the main command in the work row, and verbose on shows the full command" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { arguments: []const u8, hidden: []const u8 }{
        .{
            .arguments = "{\"command\":\"echo abcdefghijklmnopqrstuvwxyz0123456789\"}",
            .hidden = "rstuvwxyz0123456789",
        },
        .{
            .arguments = "{\"command\":\"echo first\\nError: command text\\nlast-line\\n\"}",
            .hidden = "last-line",
        },
        .{
            .arguments = "{\"command\":\"echo 你好\\r\\nlast-line\"}",
            .hidden = "last-line",
        },
    };
    const sentence = "Drinky could not run the command because of error AccessDenied.";
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        try rig.apply(&.{ .tool_call_started = "bash" });
        const call: core.Tool.Call = .{
            .id = "bash",
            .name = "bash",
            .arguments = case.arguments,
        };
        try rig.apply(&.{ .tool_started = call });
        const running = try rig.paintPlain(80);
        defer gpa.free(running);
        try expectSummary(
            running,
            "Work: agent runs bash $ echo · Time: 0s",
        );
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, running, "$ echo"));
        try std.testing.expect(std.mem.find(u8, running, case.hidden) == null);

        var output: core.Tool.Output = .{ .content = sentence };
        output.conditions.insert(.failed);
        try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
        try rig.apply(&.committed);
        try rig.end(&.{ .stopped = .complete });
        const complete = try rig.paintPlain(56);
        defer gpa.free(complete);
        try testing.expectContains(complete, "Work: complete");
        try std.testing.expect(std.mem.find(u8, complete, "$ echo") == null);
        try std.testing.expect(std.mem.find(u8, complete, "Error:") == null);

        rig.screen.setVerbose(!rig.screen.verbose);
        const full = try rig.paintPlain(100);
        defer gpa.free(full);
        try testing.expectContains(full, case.hidden);
        try testing.expectContains(full, sentence);
        try std.testing.expect(std.mem.find(u8, full, "…") == null);
        try testing.expectContains(rig.out.written(), "\x1b[31m\x1b[2mTool: bash (failed)");
        try testing.expectContains(rig.out.written(), "\x1b[2;39m$ echo");
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[7m") == null);
        if (std.mem.find(u8, case.arguments, "Error:") != null)
            try testing.expectContains(rig.out.written(), "\x1b[2;39m  Error: command text");
        try testing.expectContains(rig.out.written(), "\x1b[0m\r\n\x1b[2;39mError: Drinky");

        rig.screen.setVerbose(!rig.screen.verbose);
        const restored = try rig.paintPlain(56);
        defer gpa.free(restored);
        try testing.expectContains(restored, "Work: complete");
        try std.testing.expect(std.mem.find(u8, restored, "$ echo") == null);
    }
}

test "verbose tools color each identity by its status and mark search limits in yellow" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        name: []const u8,
        conditions: []const core.Tool.Condition = &.{},
        measures: []const struct { core.Tool.Measure, u64 } = &.{},
        status: []const u8 = "complete",
        qualifier: []const u8,
        warning: bool = false,
    }{
        .{
            .name = "read",
            .measures = &.{ .{ .lines, 50 }, .{ .line_first, 1 }, .{ .lines_total, 300 } },
            .qualifier = "Lines: 1–50 of 300",
        },
        .{
            .name = "bash",
            .conditions = &.{.output_truncated},
            .measures = &.{ .{ .exit_code, 0 }, .{ .lines, 3 } },
            .qualifier = "Output: truncated",
        },
        .{ .name = "read", .conditions = &.{.line_truncated}, .qualifier = "Line: truncated" },
        .{ .name = "grep", .conditions = &.{.lines_truncated}, .qualifier = "Lines: truncated" },
        .{
            .name = "find",
            .measures = &.{ .{ .matches, 1 }, .{ .matches_omitted, 2 } },
            .qualifier = "Omitted matches: 2",
        },
        .{
            .name = "grep",
            .conditions = &.{.incomplete},
            .measures = &.{.{ .entries_unread, 2 }},
            .status = "partial",
            .qualifier = "Unreadable: 2 entries",
            .warning = true,
        },
        .{
            .name = "find",
            .conditions = &.{.time_limit_reached},
            .status = "partial",
            .qualifier = "Stopped: time limit",
            .warning = true,
        },
        .{
            .name = "grep",
            .conditions = &.{.match_limit_reached},
            .status = "partial",
            .qualifier = "Stopped: match limit",
            .warning = true,
        },
        .{
            .name = "grep",
            .conditions = &.{.byte_limit_reached},
            .status = "partial",
            .qualifier = "Stopped: byte limit",
            .warning = true,
        },
        .{
            .name = "grep",
            .conditions = &.{
                .time_limit_reached,
                .match_limit_reached,
                .byte_limit_reached,
                .incomplete,
            },
            .status = "partial",
            .qualifier = "Stopped: time limit, byte limit, match limit",
            .warning = true,
        },
        .{
            .name = "bash",
            .conditions = &.{.failed},
            .measures = &.{.{ .exit_code, 2 }},
            .status = "failed",
            .qualifier = "Exit code: 2",
        },
        .{
            .name = "grep",
            .conditions = &.{ .failed, .incomplete },
            .measures = &.{ .{ .matches, 0 }, .{ .entries_unread, 1 } },
            .status = "failed",
            .qualifier = "Unreadable: 1 entry",
            .warning = true,
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.start("prompt");
        const call: core.Tool.Call = .{ .id = "c1", .name = case.name, .arguments = "{}" };
        try rig.apply(&.{ .tool_call_started = call.name });
        try rig.apply(&.{ .tool_started = call });
        var output: core.Tool.Output = .{};
        for (case.conditions) |condition| output.conditions.insert(condition);
        for (case.measures) |measure| output.measures.put(measure[0], measure[1]);
        try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
        try rig.apply(&.committed);
        try rig.end(&.{ .stopped = .complete });
        const partial = std.mem.eql(u8, case.status, "partial");
        const color = if (std.mem.eql(u8, case.status, "failed"))
            "\x1b[31m"
        else if (partial) "\x1b[33m" else "\x1b[32m";
        for ([_]usize{ 120, 8, 1, 120 }) |columns| {
            const plain = try rig.paintPlain(columns);
            defer gpa.free(plain);
            if (columns <= 8) {
                const shortened = try gpa.print("{s}\x1b[2m{s}", .{
                    color,
                    if (columns == 1) "…" else "Tool:",
                });
                defer gpa.free(shortened);
                try testing.expectContains(rig.out.written(), shortened);
                if (!partial)
                    try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[33m") == null);
                continue;
            }
            const identity = try gpa.print("Tool: {s} ({s})", .{ case.name, case.status });
            defer gpa.free(identity);
            try testing.expectContains(plain, identity);
            try testing.expectContains(plain, case.qualifier);
            const colored = try gpa.print("{s}\x1b[2m{s}\x1b[0m", .{ color, identity });
            defer gpa.free(colored);
            try testing.expectContains(rig.out.written(), colored);
            if (case.warning) {
                const qualifier = try gpa.print("\x1b[33m\x1b[2m{s}", .{case.qualifier});
                defer gpa.free(qualifier);
                try testing.expectContains(rig.out.written(), qualifier);
            } else try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[33m") == null);
        }
    }
}

test "tool results keep file metadata neutral across terminal widths" {
    const cases = [_]struct {
        condition: ?core.Tool.Condition,
        state: []const u8,
        color: []const u8,
    }{
        .{ .condition = null, .state = "complete", .color = "\x1b[32m" },
        .{ .condition = .incomplete, .state = "partial", .color = "\x1b[33m" },
        .{ .condition = .failed, .state = "failed", .color = "\x1b[31m" },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.start("prompt");
        try rig.apply(&.{ .tool_call_started = "read" });
        const call: core.Tool.Call = .{
            .id = "read",
            .name = "read",
            .arguments = "{\"path\":\"a.zig\"}",
        };
        try rig.apply(&.{ .tool_started = call });
        var output: core.Tool.Output = .{};
        output.measures.put(.lines, 1);
        if (case.condition) |condition| output.conditions.insert(condition);
        try rig.apply(&.{ .tool_result = .{ .call = call, .output = output } });
        try rig.apply(&.committed);
        try rig.end(&.{ .stopped = .complete });
        const plain = try rig.paintPlain(80);
        defer std.testing.allocator.free(plain);
        const identity = try std.testing.allocator.print(
            "{s}\x1b[2mTool: read ({s})\x1b[0m",
            .{ case.color, case.state },
        );
        defer std.testing.allocator.free(identity);
        try testing.expectContains(rig.out.written(), identity);
        try testing.expectContains(rig.out.written(), "\x1b[2;39m · File: a.zig");
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[32;7m") == null);
        try std.testing.expect(std.mem.find(u8, rig.out.written(), "\x1b[31;7m") == null);

        const narrow = try rig.paintPlain(1);
        defer std.testing.allocator.free(narrow);
        const ellipsis = try std.testing.allocator.print("{s}\x1b[2m…", .{case.color});
        defer std.testing.allocator.free(ellipsis);
        try testing.expectContains(rig.out.written(), ellipsis);
    }
}

test "a reasoning discard keeps a retained call result that arrived after the reasoning" {
    for ([_]bool{ true, false }) |verbose| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        if (!verbose) rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        try rig.apply(&.reasoning_started);
        try rig.apply(&.{ .tool_call_started = "write" });
        try rig.apply(&.reasoning_started);
        try rig.apply(&.{ .tool_call_started = "read" });
        const call: core.Tool.Call = .{ .id = "first", .name = "write", .arguments = "{}" };
        try rig.apply(&.{ .tool_started = call });
        try rig.apply(&.{ .tool_result = .{
            .call = call,
            .output = .{ .content = "done" },
        } });
        try rig.apply(&.{ .tail_discarded = 2 });
        try rig.apply(&.committed);
        try rig.end(&.canceled);
        const painted = try rig.paintPlain(80);
        defer std.testing.allocator.free(painted);
        if (verbose) try testing.expectContains(painted, "Tool: write");
        try std.testing.expect(std.mem.find(u8, painted, "Tool: read") == null);
        var results: usize = 0;
        for (rig.blocks()) |*block| results += @intFromBool(block.content == .tool_result);
        try std.testing.expectEqual(@as(usize, 1), results);
    }
}

test "a cancel preserves thinking from its discarded tail and the committed blocks" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "I read " });
    try rig.apply(&.{ .tool_call_started = "read" });
    try rig.apply(&.{ .tool_started = .{ .id = "c1", .name = "read", .arguments = "{}" } });
    try rig.apply(&.{ .tool_result = .{
        .call = .{ .id = "c1", .name = "read", .arguments = "{}" },
        .output = .{ .content = "x" },
    } });
    try rig.apply(&.{ .tool_call_started = "write" });
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "afterthought" });
    try rig.expectKinds(&.{ .user, .model, .tool_result, .thinking });

    try rig.apply(&.{ .tail_discarded = 2 });
    try rig.expectKinds(&.{ .user, .model, .tool_result });
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try std.testing.expect(std.mem.find(u8, painted, "Tool: write") == null);
    try std.testing.expect(std.mem.find(u8, painted, "afterthought") == null);

    try rig.apply(&.committed);
    try rig.end(&.canceled);
    try rig.expectKinds(&.{ .user, .model, .tool_result, .thinking, .event });
    try std.testing.expectEqualStrings("You canceled the turn.", rig.eventText(4));
    try std.testing.expectEqualStrings("I read ", rig.blocks()[1].content.model.items);
    const canceled = try rig.paintPlain(80);
    defer gpa.free(canceled);
    try testing.expectContains(canceled, "afterthought");
}

test "a rejected attempt drops its tail, records the retry, and the retry survives the discard" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "partial" });
    try rig.apply(&.{ .usage = .{ .input = 1_000_000 } });
    try rig.apply(&.{ .tail_discarded = 1 });
    try rig.apply(&.{ .attempt_failed = .{
        .attempt = 1,
        .failure = .{ .reason = .overloaded, .message = "529 Overloaded: busy" },
        .delay_ms = 1500,
    } });
    try rig.expectKinds(&.{ .user, .event });
    try std.testing.expectEqualStrings(
        "Attempt 1 failed. The provider is overloaded. Drinky tries again in 1.5s. " ++
            "Details: 529 Overloaded: busy",
        rig.eventText(1),
    );
    try std.testing.expectApproxEqAbs(@as(f64, 3), rig.screen.statusInfo(0).cost, 1e-9);

    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "again" });
    try rig.apply(&.{ .tail_discarded = 1 });
    try rig.apply(&.{ .attempt_failed = .{
        .attempt = 2,
        .failure = .{ .reason = .network },
        .delay_ms = 1000,
    } });
    try rig.expectKinds(&.{ .user, .event, .event });
    try std.testing.expectEqualStrings(
        "Attempt 2 failed. Drinky could not reach the provider. Drinky tries again in 1.0s.",
        rig.eventText(2),
    );

    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "done" });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    try rig.expectKinds(&.{ .user, .event, .event, .model });
}

test "every outcome states its end, and a failure names its details" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();

    try rig.start("a");
    try rig.end(&.{ .stopped = .truncated });
    try std.testing.expectEqualStrings(testing.truncated_text, rig.eventText(1));
    try std.testing.expectEqual(.failure, rig.blocks()[1].content.event.severity);

    try rig.start("b");
    try rig.end(&.exhausted);
    try std.testing.expectEqualStrings(
        "The turn reached the limit for tool rounds.",
        rig.eventText(3),
    );

    try rig.start("c");
    try rig.end(&.{ .failed = .{ .reason = .unauthorized, .message = "401 Unauthorized" } });
    try std.testing.expectEqualStrings(
        "The credential is missing or invalid. Details: 401 Unauthorized",
        rig.eventText(5),
    );

    try rig.start("d");
    try rig.end(&.{ .failed = .{ .reason = .empty_reply } });
    try std.testing.expectEqualStrings("The model returned an empty reply.", rig.eventText(7));
    try std.testing.expect(rig.screen.notice == null);
}

test "a served model records one warning per turn, and a skill a note" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.display_roots = .{ .working_directory = "/work" };
    try rig.start("hi");
    try rig.apply(&.{ .model_served = .{ .requested = "a", .served = "b" } });
    try rig.apply(&.{ .model_served = .{ .requested = "a", .served = "b" } });
    try rig.apply(&.{ .skill_loaded = .{
        .name = "zig-style",
        .source = "/work/skills/SKILL.md",
    } });
    try rig.expectKinds(&.{ .user, .event, .user_note });
    try std.testing.expectEqualStrings(
        "The provider answered with the model \"b\" instead of the requested model \"a\".",
        rig.eventText(1),
    );
    try std.testing.expectEqual(.warning, rig.blocks()[1].content.event.severity);
    try std.testing.expectEqualStrings(
        "Skill: zig-style · File: skills/SKILL.md",
        rig.blocks()[2].content.user_note.text.items,
    );
    try rig.end(&.{ .stopped = .complete });
}

test "a reply under the served name of the chosen model records no warning" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var alias = testModel();
    try alias.serveAs("claude-sonnet-4-6-20260101");
    try rig.choose(&.{
        .account = accounts.testing.anthropic_plan,
        .model = alias,
        .effort = .high,
    });
    try rig.start("hi");
    try rig.apply(&.{ .model_served = .{
        .requested = "claude-sonnet-4-6",
        .served = "claude-sonnet-4-6-20260101",
    } });
    try rig.expectKinds(&.{.user});
    try rig.apply(&.{ .model_served = .{
        .requested = "claude-opus-5",
        .served = "claude-sonnet-4-6-20260101",
    } });
    try rig.expectKinds(&.{ .user, .event });
    try rig.end(&.{ .stopped = .complete });
}

test "a reading outlasts its turn until it is 5 minutes old, and a new choice drops it" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("before");
    try rig.apply(&.{ .usage = .{ .input = 10, .cache_read = 90 } });
    try rig.apply(&.{ .quota = .{ .primary = .{ .used_percent = 25, .window_minutes = 300 } } });
    try rig.apply(&.{ .credits = .{ .total = 10, .used = 2.86 } });
    try rig.end(&.{ .stopped = .complete });
    try rig.start("hi");
    const kept = rig.screen.statusInfo(reference.reading_age_ms_max - 1);
    try std.testing.expectEqual(@as(u64, 90), kept.cache.?.cache_read);
    try std.testing.expectEqual(@as(f64, 25), kept.quota.?.windows.primary.?.used_percent);
    try std.testing.expectEqual(@as(f64, 10), kept.credits.?.total);
    try std.testing.expectEqual(
        @as(?i64, reference.reading_age_ms_max),
        rig.screen.readingExpiryMs(0),
    );
    const old = rig.screen.statusInfo(reference.reading_age_ms_max);
    try std.testing.expect(old.cache == null);
    try std.testing.expect(old.quota == null);
    try std.testing.expect(old.credits == null);
    try std.testing.expect(rig.screen.readingExpiryMs(reference.reading_age_ms_max) == null);

    rig.time.boot_ms = reference.reading_age_ms_max;
    try rig.apply(&.{ .quota = .{ .primary = .{ .used_percent = 12, .window_minutes = 300 } } });
    try rig.apply(&.{ .usage = .{ .input = 10, .cache_read = 30 } });
    try rig.end(&.{ .stopped = .complete });
    const renewed = rig.screen.statusInfo(reference.reading_age_ms_max);
    try std.testing.expectEqual(@as(f64, 12), renewed.quota.?.windows.primary.?.used_percent);
    try std.testing.expectEqual(@as(u64, 30), renewed.cache.?.cache_read);
    try std.testing.expect(renewed.credits == null);

    var lower = rig.screen.choice;
    lower.effort = .low;
    try rig.choose(&lower);
    const lowered = rig.screen.statusInfo(reference.reading_age_ms_max);
    try std.testing.expect(lowered.cache == null);
    try std.testing.expect(lowered.quota != null);

    try rig.choose(&.{ .account = accounts.testing.openai_api_key, .effort = .low });
    try std.testing.expect(rig.screen.statusInfo(reference.reading_age_ms_max).quota == null);
}

test "the cost takes a reported charge over the estimate, skips an unpriced model, and caps" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("a");
    try rig.apply(&.{ .usage = .{ .input = 1_000_000, .cost_usd = 0.42 } });
    try rig.apply(&.committed);
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), rig.screen.statusInfo(0).cost, 1e-9);
    try rig.end(&.{ .stopped = .complete });

    var unpriced = testModel();
    unpriced.price = null;
    try rig.choose(&.{
        .account = accounts.testing.anthropic_plan,
        .model = unpriced,
        .effort = .high,
    });
    try rig.start("b");
    try rig.apply(&.{ .usage = .{ .input = 1_000_000 } });
    try rig.end(&.{ .stopped = .complete });
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), rig.screen.statusInfo(0).cost, 1e-9);

    try rig.start("c");
    try rig.apply(&.{ .usage = .{ .input = 1, .cost_usd = core.Provider.amount_usd_max - 1 } });
    try rig.apply(&.committed);
    try rig.apply(&.{ .usage = .{ .input = 1, .cost_usd = 5 } });
    try rig.end(&.canceled);
    try std.testing.expectEqual(core.Provider.amount_usd_max, rig.screen.statusInfo(0).cost);
}

test "a child charge changes only the session cost and adds no transcript block" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.{ .context = 123 });
    try rig.apply(&.{ .usage = .{ .input = 10, .cache_read = 90 } });
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    const before = rig.screen.statusInfo(0);
    const count = rig.blocks().len;

    try rig.apply(&.{ .cost = 2.5 });
    const after = rig.screen.statusInfo(0);
    try std.testing.expectApproxEqAbs(before.cost + 2.5, after.cost, 1e-9);
    try std.testing.expectEqual(before.context_tokens, after.context_tokens);
    try std.testing.expectEqualDeep(before.cache, after.cache);
    try std.testing.expectEqualStrings(before.model.?, after.model.?);
    try std.testing.expectEqual(count, rig.blocks().len);
    try rig.apply(&.committed);
    try rig.end(&.canceled);
    try std.testing.expectApproxEqAbs(after.cost, rig.screen.statusInfo(0).cost, 1e-9);
    try rig.apply(&.{ .cost = core.Provider.amount_usd_max });
    try std.testing.expectEqual(core.Provider.amount_usd_max, rig.screen.statusInfo(0).cost);
}

test "a reported charge does not require model prices or a selected model" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.choose(&.{ .effort = .high });
    try rig.apply(&.{ .usage = .{ .cost_usd = 0.42 } });
    try std.testing.expectApproxEqAbs(@as(f64, 0.42), rig.screen.statusInfo(0).cost, 1e-9);
}

test "a finished attempt adds its cost before tools and charges it only once" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.{ .usage = .{ .input = 1_000_000 } });
    try std.testing.expectApproxEqAbs(@as(f64, 3), rig.screen.statusInfo(0).cost, 1e-9);
    try rig.apply(&.committed);
    try rig.end(&.canceled);
    try std.testing.expectApproxEqAbs(@as(f64, 3), rig.screen.statusInfo(0).cost, 1e-9);
}

test "a usage between turns adds its cost at once and keeps the cache figure of the last turn" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.{ .usage = .{ .input = 10, .cache_read = 90 } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    const cost = rig.screen.statusInfo(0).cost;

    try rig.apply(&.{ .usage = .{ .input = 1_000_000 } });
    const info = rig.screen.statusInfo(0);
    try std.testing.expectApproxEqAbs(cost + 3, info.cost, 1e-9);
    try std.testing.expectEqual(@as(u64, 90), info.cache.?.cache_read);
}

test "an account switch keeps every block and the scrollback" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.reasoning_started);
    try rig.apply(&.{ .reasoning = "weigh it" });
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });

    const own = try rig.paintPlain(80);
    defer gpa.free(own);
    try testing.expectContains(own, "weigh it");

    try rig.choose(&.{ .account = accounts.testing.openai_api_key, .effort = .high });
    const switched = try rig.paintPlain(80);
    defer gpa.free(switched);
    try std.testing.expect(
        std.mem.find(u8, rig.out.written(), terminal.escape.screen_reset) == null,
    );
    const wider = try rig.paintPlain(100);
    defer gpa.free(wider);
    try testing.expectContains(wider, "weigh it");
    try testing.expectContains(wider, "answer");
}

test "the authorization record renders its URL with a device code or a callback hint" {
    const cases = [_]struct { code: ?[]const u8, text: []const u8 }{
        .{
            .code = "ABCD-1234",
            .text = "Open this URL to authorize the sign-in to openai-plan:\n\n" ++
                "https://auth.example/device\n\nEnter this code if the page asks for one: " ++
                "ABCD-1234",
        },
        .{
            .code = null,
            .text = "Open this URL to authorize the sign-in to openai-plan:\n\n" ++
                "https://auth.example/device\n\nIf the browser shows an error, paste the " ++
                "callback URL from its address bar and press Enter.",
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.screen.applyChange(&.{ .append_record = &.{
            .id = 7,
            .content = .{ .authorization = .{
                .account = accounts.testing.openai_plan,
                .url = "https://auth.example/device",
                .code = case.code,
            } },
        } });
        const block = rig.blocks()[0];
        try std.testing.expectEqual(@as(?u64, 7), block.record_id);
        try std.testing.expectEqual(.information, block.content.event.severity);
        try std.testing.expectEqualStrings(case.text, block.content.event.text.items);
    }
}

test "the authorization URL links its complete address on each wrapped row" {
    const gpa = std.testing.allocator;
    const url = "https://auth.example/auth?callback_url=http%3A%2F%2Flocalhost%3A53694" ++
        "%2Fdeadbeef&code_challenge_method=S256";
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.screen.applyChange(&.{ .append_record = &.{
        .id = 7,
        .content = .{ .authorization = .{
            .account = accounts.testing.openrouter_api,
            .url = url,
            .code = null,
        } },
    } });
    const plain = try rig.paintPlain(40);
    defer gpa.free(plain);
    try testing.expectContains(plain, url[0..40] ++ "\r\n" ++ url[40..80] ++ "\r\n" ++ url[80..]);
    const link = terminal.escape.link_set ++ url ++ terminal.escape.string_end;
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, rig.out.written(), link));
}

test "a notice replaces its predecessor, and a turn end drops it" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setNotice(
        try ui.Message.print(std.testing.allocator, .information, "First.", .{}),
    );
    rig.screen.setNotice(
        try ui.Message.print(std.testing.allocator, .failure, "Second.", .{}),
    );
    try std.testing.expectEqual(@as(usize, 0), rig.blocks().len);
    try std.testing.expectEqualStrings("Second.", rig.screen.notice.?.content);
    try std.testing.expectEqual(ui.Message.Severity.failure, rig.screen.notice.?.severity);

    try rig.start("hi");
    rig.screen.setNotice(
        try ui.Message.print(std.testing.allocator, .warning, "Turn notice.", .{}),
    );
    try rig.end(&.{ .stopped = .complete });
    try std.testing.expect(rig.screen.notice == null);
}

test "a conversation clear drops the blocks, the cost, and the cache and keeps quota and credits" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "answer" });
    try rig.apply(&.{ .usage = .{ .input = 1_000_000 } });
    try rig.apply(&.{ .quota = .{ .primary = .{ .used_percent = 25, .window_minutes = 300 } } });
    try rig.apply(&.{ .credits = .{ .total = 10, .used = 2.86 } });
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    try std.testing.expectApproxEqAbs(@as(f64, 3), rig.screen.statusInfo(0).cost, 1e-9);

    rig.reduction.surface.clearConversation();
    try rig.forward();
    try rig.expectKinds(&.{.intro});
    const cleared = rig.screen.statusInfo(0);
    try std.testing.expectEqual(@as(f64, 0), cleared.cost);
    try std.testing.expect(cleared.cache == null);
    try std.testing.expect(cleared.quota != null);
    try std.testing.expect(cleared.credits != null);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", cleared.model.?);
}

test "the work row names the main command of the running bash call alone" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "c1",
        .name = "bash",
        .arguments = "{\"command\":\"cd lib && git push origin main\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try expectWorkCommand(&rig, null);
    try rig.apply(&.{ .tool_started = call });
    try expectWorkCommand(&rig, "Work: agent runs bash $ git push · Time: 0s");
    try rig.apply(&.{ .tool_result = .{ .call = call, .output = .{ .content = "ok" } } });
    const read: core.Tool.Call = .{
        .id = "c2",
        .name = "read",
        .arguments = "{\"path\":\"src/App.zig\"}",
    };
    try rig.apply(&.{ .tool_call_started = read.name });
    try rig.apply(&.{ .tool_started = read });
    try expectWorkCommand(&rig, null);
}

test "the work row drops the command, then the time as it narrows" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "c1",
        .name = "bash",
        .arguments = "{\"command\":\"zig build test\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try rig.apply(&.{ .tool_started = call });
    rig.time.awake_ms = 30_000;
    const head = "Work: agent runs bash $ zig build test · Time: 30s";
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 80, .expected = head },
        .{ .columns = 50, .expected = head },
        .{ .columns = 49, .expected = "Work: agent runs bash · Time: 30s" },
        .{ .columns = 33, .expected = "Work: agent runs bash · Time: 30s" },
        .{ .columns = 32, .expected = "Work: agent runs bash" },
        .{ .columns = 21, .expected = "Work: agent runs bash" },
        .{ .columns = 20, .expected = "Work: agent runs ba…" },
    };
    for (cases) |case| {
        const painted = try rig.paintPlain(case.columns);
        defer gpa.free(painted);
        try expectSummary(painted, case.expected);
    }
}

fn expectWorkCommand(rig: *Rig, maybe_segment: ?[]const u8) !void {
    const painted = try rig.paintPlain(120);
    defer std.testing.allocator.free(painted);
    var lines = std.mem.splitScalar(u8, painted, '\n');
    while (lines.next()) |line| {
        const row = std.mem.trim(u8, line, "\r ");
        if (!std.mem.startsWith(u8, row, "Work: ") or
            std.mem.startsWith(u8, row, "Work: complete")) continue;
        if (maybe_segment) |segment| {
            if (std.mem.find(u8, row, segment) != null) return;
        } else if (std.mem.find(u8, row, "$ ") == null) return;
    }
    std.debug.print("expected a work row that ends with \"{?s}\" in:\n{s}\n", .{
        maybe_segment,
        painted,
    });
    return error.TestExpectedWorkCommand;
}

test "new data during a turn neither delays nor resets the chomper" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.selectAnimation(.chomp);
    var emulator = try terminal.testing.Emulator.init(gpa, 80);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 80, .rows = 24 };
    emulator.resize(size.rows);
    try rig.start("prompt");
    try rig.paintInto(&emulator, size);
    try rig.apply(&.text_started);
    for (0..8) |_| {
        _ = rig.screen.advanceFrame(0);
        try rig.apply(&.{ .text = "x" });
    }
    try rig.paintInto(&emulator, size);
    try std.testing.expect(screenRowStarts(&emulator, "   ●─"));
}

fn screenRowStarts(emulator: *const terminal.testing.Emulator, prefix: []const u8) bool {
    for (emulator.document.items[emulator.screen_top..]) |row| {
        if (std.mem.startsWith(u8, row.items, prefix)) return true;
    }
    return false;
}

test "a waiting picker frame shows the chomper like the editor frame of a turn" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.selectAnimation(.chomp);
    const options = [_]ui.Picker.Option{.{ .name = "row" }};
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options, .depth = 1 });
    try rig.screen.beginPickerWait(Flow.fetch_wait_text);
    try expectChomper(&rig);
    try rig.start("prompt");
    try expectChomper(&rig);
}

fn expectChomper(rig: *Rig) !void {
    for (0..8) |_| {
        _ = rig.screen.advanceFrame(0);
        const painted = try rig.paintPlain(80);
        defer std.testing.allocator.free(painted);
        if (std.mem.find(u8, painted, "ᗧ") != null) return;
    }
    return error.TestExpectedChomper;
}

test "the game keeps its level from one turn to the next" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.selectAnimation(.chomp);
    try rig.start("first");
    std.testing.allocator.free(try rig.paintPlain(80));
    for (0..6000) |_| _ = rig.screen.advanceFrame(0);
    const first = try rig.paintPlain(80);
    defer std.testing.allocator.free(first);
    const label = try shownLevel(first);
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    try rig.start("second");
    const second = try rig.paintPlain(80);
    defer std.testing.allocator.free(second);
    try testing.expectContains(second, label);
}

fn shownLevel(painted: []const u8) ![]const u8 {
    const start = std.mem.find(u8, painted, " Level ") orelse return error.TestExpectedLevel;
    const end = std.mem.findPos(u8, painted, start, "─") orelse return error.TestExpectedLevel;
    return painted[start..end];
}

test "a conversation clear starts a new game at level 1" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.selectAnimation(.chomp);
    try rig.start("first");
    std.testing.allocator.free(try rig.paintPlain(80));
    for (0..6000) |_| _ = rig.screen.advanceFrame(0);
    const first = try rig.paintPlain(80);
    defer std.testing.allocator.free(first);
    try std.testing.expect(!std.mem.eql(u8, try shownLevel(first), " Level 1 "));
    try rig.apply(&.committed);
    try rig.end(&.{ .stopped = .complete });
    rig.reduction.surface.clearConversation();
    try rig.forward();
    try rig.start("second");
    const second = try rig.paintPlain(80);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(" Level 1 ", try shownLevel(second));
}

test "a turn segment grows without an update and an update returns it to its base length" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.selectAnimation(.orbit);
    var emulator = try terminal.testing.Emulator.init(gpa, 40);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 40, .rows = 24 };
    emulator.resize(size.rows);
    try rig.start("hi");
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 6), activityCells(&emulator));

    for (0..37) |_| _ = rig.screen.advanceFrame(0);
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 8), activityCells(&emulator));

    try rig.apply(&.text_started);
    try rig.apply(&.{ .text = "hello" });
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 6), activityCells(&emulator));

    try rig.apply(&.{ .tool_call_started = "bash" });
    for (0..37) |_| _ = rig.screen.advanceFrame(0);
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 8), activityCells(&emulator));

    try rig.apply(&.{ .tool_call_arguments = "{" });
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 6), activityCells(&emulator));

    try rig.apply(&.{ .tool_started = .{ .id = "c1", .name = "bash", .arguments = "{}" } });
    for (0..37) |_| _ = rig.screen.advanceFrame(0);
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 8), activityCells(&emulator));

    try rig.apply(&.{ .tool_progress = .{
        .call_id = "c1",
        .progress = .{ .bash = .{
            .timing = .{ .started_ms = 0, .deadline_ms = 120_000 },
            .output_bytes = 5,
        } },
    } });
    try rig.paintInto(&emulator, size);
    try std.testing.expectEqual(@as(usize, 6), activityCells(&emulator));
}

test "a subagent work row drops the command, then the context, then the time as it narrows" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "s1",
        .name = "subagent",
        .arguments = "{\"prompt\":\"Review.\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try rig.apply(&.{ .tool_started = call });
    const agent: core.Tool.Agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high };
    try rig.apply(&.{ .tool_progress = .{ .call_id = "s1", .progress = .{ .subagent = .{
        .agent = agent,
        .phase = .thinking,
        .phase_started_ms = 0,
        .reports = 1,
    } } } });
    rig.time.awake_ms = 180_000;
    const thinking = try rig.paintPlain(120);
    defer gpa.free(thinking);
    try expectSummary(thinking, "Work: subagent thinks · Time: 3m 0s");

    rig.time.awake_ms = 184_000;
    try rig.apply(&.{ .tool_progress = .{ .call_id = "s1", .progress = .{ .subagent = .{
        .agent = agent,
        .phase = .{ .running = .{
            .names = &.{"bash"},
            .command = .{ .text = "cd lib && zig build test --summary all" },
        } },
        .phase_started_ms = 184_000,
        .reports = 2,
        .context = .{ .tokens = 58_000, .window = 128_000 },
    } } } });
    rig.time.awake_ms = 904_000;
    const identity = "Work: subagent runs bash $ zig build test · Time: 15m 4s · Context: 45%";
    const reduced = "Work: subagent runs bash";
    const cases = [_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 80, .expected = identity },
        .{ .columns = 71, .expected = identity },
        .{ .columns = 70, .expected = reduced ++ " · Time: 15m 4s · Context: 45%" },
        .{ .columns = 54, .expected = reduced ++ " · Time: 15m 4s · Context: 45%" },
        .{ .columns = 53, .expected = reduced ++ " · Time: 15m 4s" },
        .{ .columns = 39, .expected = reduced ++ " · Time: 15m 4s" },
        .{ .columns = 38, .expected = reduced },
        .{ .columns = 24, .expected = reduced },
        .{ .columns = 23, .expected = "Work: subagent runs ba…" },
    };
    for (cases) |case| {
        const painted = try rig.paintPlain(case.columns);
        defer gpa.free(painted);
        try expectSummary(painted, case.expected);
    }
}

test "the context gauge of a subagent work row takes the words and roles of the status gauge" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { tokens: u64, shown: []const u8, role: []const u8 }{
        .{ .tokens = 500_000, .shown = "50%", .role = "" },
        .{ .tokens = 750_000, .shown = "75%", .role = "\x1b[33m" },
        .{ .tokens = 900_000, .shown = "90%", .role = "\x1b[31m" },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.screen.setVerbose(!rig.screen.verbose);
        try rig.start("prompt");
        try rig.apply(&.{ .context = case.tokens });
        const call: core.Tool.Call = .{ .id = "s1", .name = "subagent", .arguments = "{}" };
        try rig.apply(&.{ .tool_call_started = call.name });
        try rig.apply(&.{ .tool_started = call });
        try rig.apply(&.{ .tool_progress = .{ .call_id = "s1", .progress = .{ .subagent = .{
            .agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high },
            .phase = .thinking,
            .phase_started_ms = 0,
            .reports = 1,
            .context = .{ .tokens = case.tokens, .window = testModel().context_window },
        } } } });
        const plain = try rig.paintPlain(120);
        defer gpa.free(plain);
        const row = try gpa.print("Work: subagent thinks · Time: 0s · Context: {s}", .{case.shown});
        defer gpa.free(row);
        try expectSummary(plain, row);
        const status = try gpa.print("Context: {s} (", .{case.shown});
        defer gpa.free(status);
        try testing.expectContains(plain, status);
        if (case.role.len == 0) {
            const muted = try gpa.print(" · Context: {s}", .{case.shown});
            defer gpa.free(muted);
            try testing.expectContains(rig.out.written(), muted);
            continue;
        }
        const accented = try gpa.print("Context: {s}\x1b[2m{s}", .{ case.role, case.shown });
        defer gpa.free(accented);
        try testing.expectContains(rig.out.written(), accented);
        const status_accented = try gpa.print("Context: \x1b[0m{s}{s}", .{ case.role, case.shown });
        defer gpa.free(status_accented);
        try testing.expectContains(rig.out.written(), status_accented);
    }
}

test "a subagent phase shows each tool name on one row" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    rig.screen.setVerbose(!rig.screen.verbose);
    try rig.start("prompt");
    const call: core.Tool.Call = .{
        .id = "s1",
        .name = "subagent",
        .arguments = "{\"prompt\":\"Review.\"}",
    };
    try rig.apply(&.{ .tool_call_started = call.name });
    try rig.apply(&.{ .tool_call_arguments = call.arguments });
    try rig.apply(&.{ .tool_started = call });
    try rig.apply(&.{ .tool_progress = .{ .call_id = "s1", .progress = .{ .subagent = .{
        .agent = .{ .model = "openai-api-key/gpt-5.6-sol", .effort = .high },
        .phase = .{ .running = .{ .names = &.{ "read\n\x1b[31mfile", "grep" }, .command = null } },
        .phase_started_ms = 0,
        .reports = 1,
    } } } });
    const painted = try rig.paintPlain(120);
    defer gpa.free(painted);
    try expectSummary(painted, "Work: subagent runs read [31mfile, grep · Time: 0s");
}

test "a turn keeps the caret of the editor visible on every frame" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var emulator = try terminal.testing.Emulator.init(gpa, 40);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 40, .rows = 24 };
    emulator.resize(size.rows);
    try rig.start("hi");
    for (0..100) |_| {
        _ = rig.screen.advanceFrame(0);
        try rig.paintInto(&emulator, size);
        try std.testing.expect(emulator.cursor_visible);
    }
}

fn activityCells(emulator: *const terminal.testing.Emulator) usize {
    var cells: usize = 0;
    for (emulator.document.items[emulator.screen_top..]) |row| {
        cells += std.mem.count(u8, row.items, "━");
    }
    return cells;
}

test "a picker displays public options and waits with animation" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const options = [_]ui.Picker.Option{.{ .name = "row" }};
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options, .depth = 1 });
    try std.testing.expect(!rig.screen.animating());
    try rig.screen.beginPickerWait(Flow.fetch_wait_text);
    try std.testing.expect(rig.screen.animating());
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try testing.expectContains(painted, "Drinky fetches");
    try std.testing.expect(std.mem.find(u8, painted, "> row") == null);
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options });
    try std.testing.expect(!rig.screen.animating());
    rig.screen.closePicker();
    try std.testing.expect(rig.screen.widget == .prompt);
}

test "a short terminal keeps the picker selection visible after a resize or a move" {
    const gpa = std.testing.allocator;
    var names: [8][5]u8 = undefined;
    var options: [8]ui.Picker.Option = undefined;
    for (&options, &names, 0..) |*option, *name, index|
        option.* = .{ .name = try std.fmt.bufPrint(name, "row{d:0>2}", .{index}) };

    for ([_]usize{ 40, 8, 80 }) |columns| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.addUser("Earlier message.");
        try rig.screen.openPicker(&.{ .title = "Command", .options = &options });
        var emulator = try terminal.testing.Emulator.init(gpa, columns);
        defer emulator.deinit();

        for ([_]usize{ 6, 24, 1, 2, 3, 4, 5, 8 }) |rows| {
            const size: terminal.View.Size = .{ .columns = columns, .rows = rows };
            emulator.resize(rows);
            for (0..options.len + 1) |_| {
                try rig.paintInto(&emulator, size);
                const picker = rig.screen.activePicker().?;
                var buffer: [16]u8 = undefined;
                const selected = try std.fmt.bufPrint(
                    &buffer,
                    " > {s}",
                    .{options[picker.cursor().?].name},
                );
                var visible = false;
                const end = @min(emulator.document.items.len, emulator.screen_top + rows);
                for (emulator.document.items[emulator.screen_top..end]) |row| {
                    if (std.mem.find(u8, row.items, selected) == null) continue;
                    visible = true;
                    break;
                }
                if (!visible) {
                    std.debug.print("The {d} by {d} terminal hides \"{s}\".\n", .{
                        columns, rows, selected,
                    });
                    return error.TestExpectedSelection;
                }
                try picker.moveDown();
            }
        }
    }
}

test "a one-row picker shows notices and confirmations before its selection" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 80, 24 }) |columns| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.screen.openPicker(&.{ .title = "Command", .options = &.{.{ .name = "row" }} });
        var emulator = try terminal.testing.Emulator.init(gpa, columns);
        defer emulator.deinit();
        const size: terminal.View.Size = .{ .columns = columns, .rows = 1 };
        emulator.resize(size.rows);
        try rig.paintInto(&emulator, size);
        try emulator.expectScreen(&.{" > row"});

        const cases = [_]struct {
            severity: ui.Message.Severity,
            confirmation: ?ui.status.Confirmation = null,
            expected: []const u8,
        }{
            .{ .severity = .warning, .confirmation = .rewind, .expected = "⚠ Press Enter again" },
            .{ .severity = .information, .expected = "ℹ Notice." },
            .{ .severity = .warning, .expected = "⚠ Notice." },
            .{ .severity = .failure, .expected = "⚠ Notice." },
        };
        for (cases) |case| {
            const notice = try ui.Message.print(gpa, case.severity, "Notice.", .{});
            if (case.confirmation) |confirmation|
                rig.screen.confirm(confirmation, notice)
            else
                rig.screen.setNotice(notice);
            try rig.paintInto(&emulator, size);
            try testing.expectContains(
                emulator.document.items[emulator.screen_top].items,
                case.expected,
            );
            rig.screen.clearNotice();
            try rig.paintInto(&emulator, size);
            try emulator.expectScreen(&.{" > row"});
        }
    }
}

test "only a painted information notice without a confirmation expires" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        severity: ui.Message.Severity,
        confirmation: ?ui.status.Confirmation = null,
        expires: bool,
    }{
        .{ .severity = .information, .expires = true },
        .{ .severity = .information, .confirmation = .message, .expires = false },
        .{ .severity = .warning, .expires = false },
        .{ .severity = .failure, .expires = false },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        rig.time.boot_ms = 1_000;
        const notice = try ui.Message.print(gpa, case.severity, "Notice.", .{});
        if (case.confirmation) |confirmation|
            rig.screen.confirm(confirmation, notice)
        else
            rig.screen.setNotice(notice);
        try std.testing.expectEqual(@as(?i64, null), rig.screen.noticeExpiryMs());
        const first = try rig.paintPlain(80);
        defer gpa.free(first);
        rig.time.boot_ms = 3_000;
        const second = try rig.paintPlain(80);
        defer gpa.free(second);
        const expected: ?i64 = if (case.expires) 1_000 + reference.information_age_ms_max else null;
        try std.testing.expectEqual(expected, rig.screen.noticeExpiryMs());
    }
}

test "picker option counts use the full height and reserve only visible borders" {
    const gpa = std.testing.allocator;
    var names: [16][5]u8 = undefined;
    var options: [16]ui.Picker.Option = undefined;
    for (&options, &names, 0..) |*option, *name, index|
        option.* = .{ .name = try std.fmt.bufPrint(name, "row{d:0>2}", .{index}) };
    const cases = [_]struct { rows: usize, options: usize }{
        .{ .rows = 20, .options = 6 },
        .{ .rows = 24, .options = 7 },
        .{ .rows = 40, .options = 11 },
        .{ .rows = 3, .options = 2 },
    };
    var matched = true;
    for (cases) |case| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.screen.openPicker(&.{ .title = "Command", .options = &options });
        var emulator = try terminal.testing.Emulator.init(gpa, 80);
        defer emulator.deinit();
        const size: terminal.View.Size = .{ .columns = 80, .rows = case.rows };
        emulator.resize(size.rows);
        try rig.paintInto(&emulator, size);
        var count: usize = 0;
        for (emulator.document.items[emulator.screen_top..]) |row| {
            if (std.mem.startsWith(u8, row.items, " > row") or
                std.mem.startsWith(u8, row.items, "   row")) count += 1;
        }
        if (count == case.options) continue;
        std.debug.print("Terminal height: {d} rows. Option count: {d}. Expected count: {d}.\n", .{
            case.rows, count, case.options,
        });
        matched = false;
    }
    try std.testing.expect(matched);
}

test "a picker opening releases every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkPickerOpening,
        .{},
    );
}

fn checkPickerOpening(gpa: std.mem.Allocator) !void {
    var rig: Rig = undefined;
    rig.initWith(gpa, null);
    defer rig.deinit();
    const options = [_]ui.Picker.Option{
        .{ .name = "first", .extra = "Extra.", .tag = "Set" },
        .{ .name = "second" },
    };
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options, .current = 0 });
    try rig.screen.openPicker(&.{ .title = "Child", .options = options[1..], .depth = 1 });
}

test "a picker wait keeps its text after the event text is gone and the next paint composes it" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const options = [_]ui.Picker.Option{.{ .name = "row" }};
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options });
    const text = try gpa.dupe(u8, Flow.fetch_wait_text);
    try rig.screen.beginPickerWait(text);
    @memset(text, 'x');
    gpa.free(text);
    const painted = try rig.paintPlain(60);
    defer gpa.free(painted);
    try testing.expectContains(painted, Flow.fetch_wait_text);
}

test "a waiting page ticks its time, adds a note, and ends at text" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.showResult(&.{
        .id = 1,
        .text = "",
        .phase = .{ .generating = .{ .started_ms = 1_000 } },
    });
    rig.time.awake_ms = 1_000;
    try std.testing.expect(rig.screen.animating());
    const waiting = try rig.paintPlain(80);
    defer gpa.free(waiting);
    try testing.expectContains(waiting, "Work: agent waits for the model · Time: 0s");
    try std.testing.expect(!rig.screen.advanceFrame(1_999));
    try std.testing.expect(rig.screen.advanceFrame(3_000));

    rig.time.awake_ms = 3_000;
    try rig.showResult(&.{
        .id = 1,
        .text = "",
        .phase = .{ .generating = .{
            .started_ms = 1_000,
            .thinking = true,
            .retry = overloaded_attempt,
        } },
    });
    const thinking = try rig.paintPlain(80);
    defer gpa.free(thinking);
    try testing.expectContains(thinking, "Work: agent thinks · Time: 2s");
    try testing.expectContains(thinking, "Attempt 1 failed.");

    try std.testing.expect(!rig.screen.advanceFrame(3_999));
    try std.testing.expect(rig.screen.advanceFrame(9_000));
    rig.time.awake_ms = 9_000;
    const ticked = try rig.paintPlain(80);
    defer gpa.free(ticked);
    try testing.expectContains(ticked, "Work: agent thinks · Time: 8s");

    try rig.screen.activePage().?.append("Gist.");
    try std.testing.expect(!rig.screen.animating());
    try std.testing.expect(!rig.screen.advanceFrame(12_000));
    const answered = try rig.paintPlain(80);
    defer gpa.free(answered);
    try testing.expectContains(answered, "Gist.");
    try std.testing.expect(std.mem.find(u8, answered, "Work: ") == null);
    rig.screen.closePage();
}

test "page wait lines keep one adaptive row with the transcript work style" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { columns: usize, waiting: []const u8, thinking: []const u8 }{
        .{
            .columns = 80,
            .waiting = "Work: agent waits for the model · Time: 0s",
            .thinking = "Work: agent thinks · Time: 0s",
        },
        .{
            .columns = 42,
            .waiting = "Work: agent waits for the model · Time: 0s",
            .thinking = "Work: agent thinks · Time: 0s",
        },
        .{
            .columns = 41,
            .waiting = "Work: agent waits for the model",
            .thinking = "Work: agent thinks · Time: 0s",
        },
        .{
            .columns = 29,
            .waiting = "Work: agent waits for the mo…",
            .thinking = "Work: agent thinks · Time: 0s",
        },
        .{
            .columns = 28,
            .waiting = "Work: agent waits for the m…",
            .thinking = "Work: agent thinks",
        },
        .{ .columns = 18, .waiting = "Work: agent waits…", .thinking = "Work: agent thinks" },
        .{ .columns = 17, .waiting = "Work: agent wait…", .thinking = "Work: agent thin…" },
        .{ .columns = 12, .waiting = "Work: agent…", .thinking = "Work: agent…" },
        .{ .columns = 7, .waiting = "Work: …", .thinking = "Work: …" },
        .{ .columns = 1, .waiting = "…", .thinking = "…" },
    };
    for ([_]ui.Page.Presentation{ .markdown, .source }) |presentation| {
        for (cases) |case| {
            for ([_]bool{ false, true }) |thinking| {
                var rig: Rig = undefined;
                rig.init();
                defer rig.deinit();
                try rig.showResult(&.{
                    .id = 1,
                    .text = "",
                    .phase = .{ .generating = .{
                        .started_ms = 0,
                        .thinking = thinking,
                    } },
                });
                if (presentation == .source) rig.screen.activePage().?.toggleSource(.{
                    .columns = case.columns,
                    .rows = 24,
                });
                const plain = try rig.paintPlain(case.columns);
                defer gpa.free(plain);
                const expected = if (thinking) case.thinking else case.waiting;
                try expectSummary(plain, expected);
                try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, plain, "\r\n"));
                const colored = try gpa.print(
                    "\x1b[36m\x1b[2m{s}",
                    .{expected[0..@min(expected.len, "Work: ".len)]},
                );
                defer gpa.free(colored);
                try testing.expectContains(rig.out.written(), colored);
                if (case.columns >= 42)
                    try testing.expectContains(rig.out.written(), "\x1b[2;39m · Time: 0s");
            }
        }
    }
}

test "page retry notes use the transcript information symbol and color in both presentations" {
    const gpa = std.testing.allocator;
    for ([_]ui.Page.Presentation{ .markdown, .source }) |presentation| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        try rig.showResult(&.{
            .id = 1,
            .text = "",
            .phase = .{ .generating = .{
                .started_ms = 0,
                .retry = .{
                    .attempt = 1,
                    .reason = .overloaded,
                    .details = "**down**",
                    .delay_ms = 0,
                },
            } },
        });
        if (presentation == .source)
            rig.screen.activePage().?.toggleSource(.{ .columns = 80, .rows = 24 });
        const plain = try rig.paintPlain(80);
        defer gpa.free(plain);
        try testing.expectContains(rig.out.written(), "\x1b[22;36mℹ Attempt 1 failed.");
        try testing.expectContains(plain, "**down**");
        try rig.screen.activePage().?.append("Answer");
        const answer = try rig.paintPlain(80);
        defer gpa.free(answer);
        try testing.expectContains(answer, "Answer");
        try std.testing.expect(std.mem.find(u8, answer, "Attempt 1 failed.") == null);
    }
}

test "a result that completes without text ends its wait line" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var emulator = try terminal.testing.Emulator.init(gpa, 80);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 80, .rows = 6 };
    emulator.resize(size.rows);
    try rig.showResult(&.{
        .id = 1,
        .text = "",
        .phase = .{ .generating = .{ .started_ms = 0 } },
    });
    try rig.paintInto(&emulator, size);
    try expectBodyRows(&emulator, &.{"Work: agent waits for the model · Time: 0s"});
    try rig.showResult(&.{ .id = 1, .phase = .complete, .text = "" });
    try std.testing.expect(!rig.screen.animating());
    try rig.paintInto(&emulator, size);
    try testing.expectContains(
        emulator.document.items[emulator.screen_top].items,
        "Gist · Enter: Save",
    );
    for (emulator.document.items) |row|
        try std.testing.expect(std.mem.find(u8, row.items, "Work: ") == null);
}

test "a tick of the wait line keeps the scroll position, and a new note returns to the top" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var emulator = try terminal.testing.Emulator.init(gpa, 80);
    defer emulator.deinit();
    const size: terminal.View.Size = .{ .columns = 80, .rows = 4 };
    emulator.resize(size.rows);
    try rig.showResult(&.{
        .id = 1,
        .text = "",
        .phase = .{ .generating = .{ .started_ms = 0 } },
    });
    try rig.setRetry("N1\nN2\nN3");
    try rig.paintInto(&emulator, size);
    rig.screen.activePage().?.moveDown(size);
    try rig.paintInto(&emulator, size);
    try expectBodyRows(&emulator, &.{ "ℹ N1", "N2" });

    rig.time.awake_ms = 1_000;
    try rig.paintInto(&emulator, size);
    try expectBodyRows(&emulator, &.{ "ℹ N1", "N2" });

    try rig.setRetry("M1");
    try rig.paintInto(&emulator, size);
    try expectBodyRows(&emulator, &.{ "Work: agent waits for the model · Time: 1s", "ℹ M1" });
    rig.screen.closePage();
}

fn expectBodyRows(emulator: *const terminal.testing.Emulator, expected: []const []const u8) !void {
    const body_top = emulator.screen_top + 2;
    for (expected, body_top..) |row, index| {
        try std.testing.expectEqualStrings(row, std.mem.trimEnd(
            u8,
            emulator.document.items[index].items,
            " ",
        ));
    }
}

test "a step back restores the scroll row and the rotation of the parent picker" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var names: [40][5]u8 = undefined;
    var options: [40]ui.Picker.Option = undefined;
    for (&options, &names, 0..) |*option, *name, index|
        option.* = .{ .name = try std.fmt.bufPrint(name, "row{d:0>2}", .{index}) };
    try rig.screen.openPicker(&.{ .title = "Parent", .options = &options });
    for (0..30) |_| try rig.screen.activePicker().?.moveDown();
    gpa.free(try rig.paintPlain(80));
    for (0..10) |_| try rig.screen.activePicker().?.moveUp();
    for (0..5) |_| try rig.screen.activePicker().?.rotateDown();
    gpa.free(try rig.paintPlain(80));
    const parent = rig.screen.activePicker().?;
    const scroll = parent.window.scroll;
    const cursor = parent.cursor().?;
    try std.testing.expect(scroll > 0);
    try rig.screen.openPicker(&.{ .title = "Child", .options = options[0..2], .depth = 1 });
    try rig.screen.openPicker(&.{ .title = "Parent", .options = &options, .cursor = cursor });
    gpa.free(try rig.paintPlain(80));
    try std.testing.expectEqual(scroll, rig.screen.activePicker().?.window.scroll);
    try std.testing.expectEqual(@as(usize, 5), rig.screen.activePicker().?.position().rotation);
}

test "a picker position restores the selected row" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const options = [_]ui.Picker.Option{
        .{ .name = "first" },
        .{ .name = "second" },
        .{ .name = "third" },
    };
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options, .cursor = 2 });
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try testing.expectContains(painted, "> third");
    try rig.screen.openPicker(&.{ .title = "Step", .options = &options });
    try std.testing.expectEqual(@as(usize, 0), rig.screen.activePicker().?.cursor().?);
    rig.screen.closePicker();
}

test "a picked line replaces the draft, and a page opens over the prompt" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.screen.editor.insert("draft");
    try rig.screen.setDraft("/skill:demo ");
    try std.testing.expectEqualStrings("/skill:demo ", rig.screen.editor.visible());

    try rig.screen.openPage(&.{ .title = "System prompt", .content = "# Prompt\n\nbody" });
    try std.testing.expect(rig.screen.widget == .page);
    const painted = try rig.paintPlain(80);
    defer gpa.free(painted);
    try testing.expectContains(painted, "body");
    rig.screen.closePage();
    try std.testing.expect(rig.screen.widget == .prompt);
}

test "a page repaints the screen and keeps the scrollback" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.screen.openPage(&.{ .title = "Page", .content = "body" });
    try rig.screen.paint(.{ .columns = 80, .rows = 24 }, rig.time, &no_caption);
    const painted = rig.out.written();
    try std.testing.expect(std.mem.find(u8, painted, terminal.escape.screen_repaint) != null);
    try std.testing.expect(std.mem.find(u8, painted, "\x1b[3J") == null);
}

test "a window without a column or a row paints as one column and one row" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    try rig.start("hi");
    try rig.apply(&.{ .text = "an answer that needs more than one column" });
    try rig.screen.paint(.{ .columns = 0, .rows = 0 }, rig.time, &no_caption);
    try std.testing.expectEqual(@as(usize, 1), rig.screen.columns);
    try std.testing.expectEqual(@as(usize, 1), rig.screen.rows);
    try rig.end(&.{ .stopped = .complete });
    try rig.screen.openPage(&.{ .title = "Page", .content = "body" });
    try rig.screen.paint(.{ .columns = 0, .rows = 0 }, rig.time, &no_caption);
}

test "snapshot restoration releases every partial allocation and keeps the draft" {
    var controller: application.testing.Rig = undefined;
    try controller.init(&.{});
    defer controller.deinit();
    const initial = try controller.snapshot();
    defer initial.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkSnapshotRestore,
        .{&initial},
    );
}

fn checkSnapshotRestore(gpa: std.mem.Allocator, snapshot: *const application.Snapshot) !void {
    var rig: Rig = undefined;
    rig.initWith(gpa, null);
    defer rig.deinit();
    const screen = &rig.screen;
    try rig.addUser("Kept user message.");
    try screen.setDraft("Kept draft.");
    screen.verbose = true;
    screen.window_pages = application.Settings.window_pages_min;
    try screen.restore(snapshot);
    try std.testing.expectEqualStrings("Kept draft.", screen.editor.visible());
    try std.testing.expect(screen.verbose);
    try std.testing.expectEqual(snapshot.settings.window_pages, screen.window_pages);
}

test "a display change adopts the window pages, the gauge, and the animation" {
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    const screen = &rig.screen;
    try screen.applyChange(&.{ .display = .{
        .window_pages = 12,
        .gauge = .{ .percent_warning = 10, .percent_error = 20 },
        .animation = .chomp,
    } });
    try std.testing.expectEqual(@as(usize, 12), screen.window_pages);
    try std.testing.expectEqual(@as(f64, 10), screen.gauge.percent_warning);
    try std.testing.expect(screen.animation == .chomp);
}

test "a snapshot keeps a local picker with its position and its wait" {
    var names: [20][8]u8 = undefined;
    var options: [names.len]ui.Picker.Option = undefined;
    for (&names, &options, 0..) |*buffer, *option, index| {
        option.* = .{ .name = try std.mem.print(buffer, "row{d:0>2}", .{index}) };
    }
    const snapshot: application.Snapshot = .{
        .records = &.{},
        .statistics = .{},
        .state = .{ .choice = .{ .effort = .high } },
        .working_directory = "/work",
        .home_directory = "/home",
    };
    for ([_]usize{ 24, 80 }) |columns| {
        var rig: Rig = undefined;
        rig.init();
        defer rig.deinit();
        const size: terminal.View.Size = .{ .columns = columns, .rows = 8 };
        try rig.screen.openPicker(&.{ .title = "Pick", .options = &options, .preselected = 2 });
        for (2..names.len - 1) |_| try rig.screen.activePicker().?.moveDown();
        try rig.screen.paint(size, rig.time, &no_caption);
        const scroll = rig.screen.activePicker().?.window.scroll;
        try std.testing.expect(scroll > 0);
        try rig.screen.restore(&snapshot);
        try std.testing.expectEqual(names.len - 1, rig.screen.activePicker().?.cursor().?);
        try rig.screen.paint(size, rig.time, &no_caption);
        try std.testing.expectEqual(scroll, rig.screen.activePicker().?.window.scroll);
        try testing.expectContains(rig.screen.activePicker().?.content.items, " > row19");
        try rig.screen.beginPickerWait(Flow.fetch_wait_text);
        try rig.screen.restore(&snapshot);
        try std.testing.expect(rig.screen.animating());
        const painted = try rig.paintPlain(columns);
        defer std.testing.allocator.free(painted);
        try testing.expectContains(painted, "Drinky fetches");
    }
}

test "page snapshots keep the source position and start new content at its first row" {
    const snapshot: application.Snapshot = .{
        .records = &.{},
        .statistics = .{},
        .state = .{
            .result = .{
                .id = 1,
                .phase = .complete,
                .text = application.support.repeat(
                    "# Heading\n\nA long paragraph with **bold text**.\n\n",
                    40,
                ),
            },
            .choice = .{ .effort = .high },
        },
        .working_directory = "/work",
        .home_directory = "/home",
    };
    for (std.enums.values(ui.Page.Presentation)) |presentation| {
        for ([_]usize{ 24, 80 }) |columns| {
            var rig: Rig = undefined;
            rig.init();
            defer rig.deinit();
            const size: terminal.View.Size = .{ .columns = columns, .rows = 24 };
            try rig.screen.restore(&snapshot);
            try rig.screen.paint(size, rig.time, &no_caption);
            const page = rig.screen.activePage().?;
            if (presentation == .source) page.toggleSource(size);
            page.moveEnd(size);
            const scroll = page.scroll;
            try std.testing.expect(scroll > 0);
            try rig.screen.restore(&snapshot);
            try rig.screen.paint(size, rig.time, &no_caption);
            try std.testing.expectEqual(presentation, rig.screen.activePage().?.presentation);
            try std.testing.expectEqual(scroll, rig.screen.activePage().?.scroll);
            const resized: terminal.View.Size = .{
                .columns = if (columns == 24) 80 else 24,
                .rows = size.rows,
            };
            const restored = rig.screen.activePage().?;
            restored.reflow(resized);
            const resized_scroll = restored.scroll;
            restored.reflow(size);
            try rig.screen.restore(&snapshot);
            try rig.screen.paint(resized, rig.time, &no_caption);
            try std.testing.expectEqual(resized_scroll, rig.screen.activePage().?.scroll);
        }
    }
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var waiting = snapshot;
    waiting.state.result.?.text = "";
    waiting.state.result.?.phase = .{ .generating = .{
        .started_ms = 0,
        .retry = .{
            .attempt = 1,
            .reason = .overloaded,
            .details = application.support.repeat("The attempt failed. ", 100),
            .delay_ms = 0,
        },
    } };
    const size: terminal.View.Size = .{ .columns = 24, .rows = 24 };
    try rig.screen.restore(&waiting);
    try rig.screen.paint(size, rig.time, &no_caption);
    rig.screen.activePage().?.moveEnd(size);
    try std.testing.expect(rig.screen.activePage().?.scroll > 0);
    try rig.screen.restore(&snapshot);
    try rig.screen.paint(size, rig.time, &no_caption);
    try std.testing.expectEqual(@as(usize, 0), rig.screen.activePage().?.scroll);
}

test "a streaming snapshot continues the current text record after restoration" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    rig.init();
    defer rig.deinit();
    var transport: application.testing.StreamTransport = .{
        .prefix = "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m1\"" ++
            ",\"delta\":\"partial\"}\n\n",
        .tail = "data: {\"type\":\"response.output_text.delta\",\"item_id\":\"m1\"" ++
            ",\"delta\":\" answer\"}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"" ++
            "m1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"" ++
            "type\":\"output_text\",\"text\":\"partial answer\"}]}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
    };
    var controller: application.testing.Rig = undefined;
    try controller.init(&.{ .transport = transport.transport() });
    defer controller.deinit();
    defer transport.released.set(std.testing.io);
    const initial = try controller.snapshot();
    initial.deinit(gpa);
    _ = controller.send(&.{ .send_message = "Task." });
    try transport.reached.wait(std.testing.io);
    const snapshot = try controller.snapshot();
    defer snapshot.deinit(gpa);
    try rig.screen.restore(&snapshot);
    transport.released.set(std.testing.io);
    for (0..4096) |_| {
        const event = try controller.next();
        defer event.deinit(gpa);
        try rig.mirror(&event);
        if (event == .turn_ended) break;
    } else return error.TestExpectedEnd;
    try rig.expectKinds(&.{ .intro, .user, .model });
    try std.testing.expectEqualStrings("partial answer", rig.blocks()[2].content.model.items);
}
