const std = @import("std");
const application = @import("application");
const reference = @import("reference.zig");
const accounts = @import("accounts");
const core = @import("core");
const providers = @import("providers");
const tools = @import("tools");
const command_line = @import("command_line.zig");
const describe = @import("describe.zig");
const testing = @import("testing.zig");
const wording = @import("wording.zig");
const nested_refusal = "Drinky cannot start drinky run inside another drinky run process.";
const bash_refusal = "Drinky cannot start drinky run from the bash tool. " ++
    "Use one of the subagent tools.";
const prompt_missing = "Drinky received no prompt on stdin.";
const prompt_not_utf8 = "Drinky cannot use the prompt because it is not valid UTF-8.";
const models_missing = "No signed-in account has a saved model list. Sign in and fetch a " ++
    "list with " ++ reference.line(.model) ++ " in Drinky.";
pub const Options = struct {
    directories: application.Directories,
    environment: *const std.process.Environ.Map,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    transport: ?application.Transport = null,
};
pub const Request = struct { run: command_line.Run, prompt: []const u8 };
const queue_capacity = 64;
const report_interval_ms = 250;
const Listener = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    reporter: ?application.ReportWriter,
    final: std.ArrayList(u8) = .empty,
    outcome: ?application.Outcome = null,
    refusal: ?application.StartupRefusal = null,
    unsaved: ?application.Record.Event = null,
    mail: std.Io.Queue(application.Mail),
    mail_buffer: [queue_capacity]application.Mail = undefined,
    activity: Activity = .{},
    quota_sent: ?application.Statistics.Reading(application.Quota) = null,
    credits_sent: ?application.Statistics.Reading(application.Credits) = null,
    context_tokens_sent: ?u64 = (application.Statistics{}).context_tokens,
    context_window: ?u64 = null,

    const sink_vtable: application.Sink.VTable = .{ .emit = emit };
    const mailbox_vtable: application.Mailbox.VTable = .{ .post = post };

    fn init(
        self: *Listener,
        gpa: std.mem.Allocator,
        io: std.Io,
        reporter: ?application.ReportWriter,
    ) void {
        self.* = .{ .gpa = gpa, .io = io, .reporter = reporter, .mail = undefined };
        self.mail = .init(&self.mail_buffer);
    }

    fn deinit(self: *Listener) void {
        self.closeMail();
        self.final.deinit(self.gpa);
        self.activity.deinit(self.gpa);
        if (self.outcome) |*outcome| outcome.deinit(self.gpa);
        if (self.refusal) |*refusal| refusal.deinit(self.gpa);
        if (self.unsaved) |*event| event.deinit(self.gpa);
    }

    fn closeMail(self: *Listener) void {
        self.mail.close(self.io);
        var buffer: [queue_capacity]application.Mail = undefined;
        while (true) {
            const count = self.mail.get(self.io, &buffer, 0) catch return;
            if (count == 0) return;
            for (buffer[0..count]) |*mail| mail.deinit(self.gpa);
        }
    }

    fn ended(self: *const Listener) bool {
        return self.outcome != null or self.refusal != null;
    }

    fn wait(self: *Listener, controller: *application.Controller) void {
        while (!self.ended()) {
            const mail = self.mail.getOneUncancelable(self.io) catch return;
            controller.receive(mail);
        }
    }

    fn emit(ptr: *anyopaque, message: *const application.Event) void {
        const self: *Listener = @ptrCast(@alignCast(ptr));
        switch (message.*) {
            .startup_refused => |*refusal| {
                self.refusal = refusal.dupe(self.gpa) catch application.support.outOfMemory();
            },
            .turn_ended => |*turn| {
                self.outcome = turn.outcome.dupe(self.gpa) catch application.support.outOfMemory();
                self.final.appendSlice(self.gpa, turn.answer) catch
                    application.support.outOfMemory();
            },
            .live => |*live| if (self.reporter != null) {
                self.activity.observeLive(self.gpa, live);
                self.reportPhase();
            },
            .append_record => |*record| {
                if (record.content == .event and record.content.event == .session_unsaved and
                    self.unsaved == null)
                {
                    self.unsaved = record.content.event.dupe(self.gpa) catch
                        application.support.outOfMemory();
                }
                self.activity.observeRecord(record);
                self.reportPhase();
            },
            .record_text => |text| {
                self.activity.observeText(text.id);
                self.reportPhase();
            },
            .state => |*state| {
                if (state.choice.model) |*model| self.context_window = model.context_window;
                self.reportPhase();
            },
            .statistics => |*statistics| self.reportReadings(statistics),
            .snapshot,
            .replace_record,
            .remove_records,
            .clear_conversation,
            .paste_replayed,
            .messages_returned,
            .sign_in_ended,
            .fetch_ended,
            .no_account,
            .display,
            .session_moved,
            => {},
        }
    }

    fn post(ptr: *anyopaque, mail: application.Mail) void {
        const self: *Listener = @ptrCast(@alignCast(ptr));
        self.mail.putOneUncancelable(self.io, mail) catch mail.deinit(self.gpa);
    }

    fn reportPhase(self: *Listener) void {
        const reporter = self.reporter orelse return;
        var names: [application.report_names_max][]const u8 = undefined;
        const phase = self.activity.phase(&names);
        const hash = phaseHash(&phase);
        const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
        const activity = &self.activity;
        if (activity.sent) |sent| if (sent.hash == hash) {
            if (!activity.data) return;
            if (now_ms - sent.time_ms < report_interval_ms) return;
        };
        reporter.send(&.{ .phase = phase }) catch return;
        activity.sent = .{ .hash = hash, .time_ms = now_ms };
        activity.data = false;
    }

    fn reportReadings(self: *Listener, statistics: *const application.Statistics) void {
        const reporter = self.reporter orelse return;
        if (!std.meta.eql(statistics.quota, self.quota_sent)) {
            self.quota_sent = statistics.quota;
            if (statistics.quota) |reading| reporter.send(&.{ .quota = reading.value }) catch {};
        }
        if (!std.meta.eql(statistics.credits, self.credits_sent)) {
            self.credits_sent = statistics.credits;
            if (statistics.credits) |reading| {
                reporter.send(&.{ .credits = reading.value }) catch {};
            }
        }
        if (std.meta.eql(statistics.context_tokens, self.context_tokens_sent)) return;
        self.context_tokens_sent = statistics.context_tokens;
        reporter.send(&.{ .context = .{
            .tokens = statistics.context_tokens,
            .window = self.context_window,
        } }) catch {};
    }

    fn report(self: *Listener, options: *const Options) !bool {
        if (self.refusal) |*refusal| return refuseStartup(self.gpa, options.stderr, refusal);
        if (self.unsaved) |*event| {
            const message = try wording.event(self.gpa, event);
            defer message.deinit(self.gpa);
            try options.stderr.print("{s}\n", .{message.content});
        }
        switch (self.outcome.?) {
            .stopped => |reason| {
                try self.writeFinal(options.stdout);
                return switch (reason) {
                    .complete => true,
                    .truncated => refuseEvent(self.gpa, options.stderr, &.reply_truncated),
                };
            },
            .exhausted => {
                try self.writeFinal(options.stdout);
                return refuseEvent(self.gpa, options.stderr, &.tool_rounds_exhausted);
            },
            .failed => |*failure| return refuseEvent(
                self.gpa,
                options.stderr,
                &.{ .request_failed = .from(failure) },
            ),
            .canceled => unreachable,
        }
    }

    fn writeFinal(self: *const Listener, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const text = self.final.items;
        if (text.len == 0) return;
        try writer.writeAll(text);
        if (text[text.len - 1] != '\n') try writer.writeByte('\n');
    }
};

const Activity = struct {
    live: ?application.Live = null,
    model_record: ?u64 = null,
    idle: Idle = .waiting,
    data: bool = false,
    sent: ?Sent = null,

    const Idle = enum { waiting, writing, retrying };
    const Sent = struct { hash: u64, time_ms: i64 };

    fn deinit(self: *Activity, gpa: std.mem.Allocator) void {
        if (self.live) |*live| live.deinit(gpa);
    }

    fn observeLive(self: *Activity, gpa: std.mem.Allocator, live: *const application.Live) void {
        const copy = live.dupe(gpa) catch application.support.outOfMemory();
        if (self.live) |*previous| previous.deinit(gpa);
        self.live = copy;
        self.data = true;
        if (live.calls.len > 0 or live.thinking) self.idle = .waiting;
    }

    fn observeRecord(self: *Activity, record: *const application.Record) void {
        switch (record.content) {
            .model => {
                self.model_record = record.id;
                self.idle = .writing;
                self.data = true;
            },
            .tool_result => self.idle = .waiting,
            .event => |*event| if (event.* == .attempt_failed) {
                self.idle = .retrying;
            },
            .user, .user_note, .thinking, .authorization => {},
        }
    }

    fn observeText(self: *Activity, id: u64) void {
        self.data = true;
        if (self.model_record == id) self.idle = .writing;
    }

    fn phase(
        self: *const Activity,
        names: *[application.report_names_max][]const u8,
    ) application.ToolProgress.Phase {
        const live = if (self.live) |*live| live else return self.idlePhase();
        return live.activity(names) orelse self.idlePhase();
    }

    fn idlePhase(self: *const Activity) application.ToolProgress.Phase {
        return switch (self.idle) {
            .waiting => .waiting,
            .writing => .writing,
            .retrying => .retrying,
        };
    }
};

fn phaseHash(phase: *const application.ToolProgress.Phase) u64 {
    var hasher: std.hash.Wyhash = .init(0);
    phase.hash(&hasher);
    return hasher.final();
}

pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    request: *const Request,
) !bool {
    const reporter = if (options.environment.get(application.report_environment)) |value|
        application.ReportWriter.fromEnvironment(io, value) catch |err| {
            try options.stderr.print(
                "Drinky could not open the report pipe because of error {s}.\n",
                .{@errorName(err)},
            );
            return false;
        }
    else
        null;
    var listener: Listener = undefined;
    listener.init(gpa, io, reporter);
    defer listener.deinit();
    const document = try describe.compose(gpa);
    defer gpa.free(document);
    const frontend: application.Frontend = .{
        .instructions = switch (request.run.mode) {
            .normal, .read_only => describe.run_instructions,
            .isolated => describe.isolated_instructions,
        },
        .reference = document,
        .context_warning = wording.contextWarning,
    };
    const controller = try application.Controller.create(gpa, io, &.{
        .directories = options.directories,
        .environment = options.environment,
        .transport = options.transport,
        .frontend = frontend,
        .startup = .{ .run = .{
            .model = request.run.model,
            .effort = request.run.effort,
            .mode = request.run.mode,
            .prompt = request.prompt,
        } },
        .sink = .{ .ptr = &listener, .vtable = &Listener.sink_vtable },
        .mailbox = .{ .ptr = &listener, .vtable = &Listener.mailbox_vtable },
    });
    defer {
        listener.closeMail();
        controller.destroy();
    }
    listener.wait(controller);
    return listener.report(options);
}

pub fn models(gpa: std.mem.Allocator, io: std.Io, options: *const Options) !bool {
    const list = try application.model_list.compose(gpa, io, &.{
        .directories = options.directories,
        .environment = options.environment,
        .transport = options.transport,
    });
    defer gpa.free(list);
    if (list.len == 0) return refuse(options.stderr, models_missing);
    try options.stdout.writeAll(list);
    return true;
}

fn refuse(writer: *std.Io.Writer, sentence: []const u8) std.Io.Writer.Error!bool {
    try writer.print("{s}\n", .{sentence});
    return false;
}

fn refuseEvent(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    event: *const application.Record.Event,
) (std.Io.Writer.Error || error{OutOfMemory})!bool {
    const message = try wording.event(gpa, event);
    defer message.deinit(gpa);
    return refuse(writer, message.content);
}

fn refuseStartup(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    refusal: *const application.StartupRefusal,
) (std.Io.Writer.Error || error{OutOfMemory})!bool {
    switch (refusal.*) {
        .nested => try writer.writeAll(nested_refusal),
        .bash_command => try writer.writeAll(bash_refusal),
        .prompt_missing => try writer.writeAll(prompt_missing),
        .prompt_not_utf8 => try writer.writeAll(prompt_not_utf8),
        .unknown_model => |value| {
            const shown = try application.support.diagnostic(gpa, value);
            defer gpa.free(shown);
            try writer.print(
                "Drinky does not know the model \"{s}\". Run drinky models for the valid values.",
                .{shown},
            );
        },
        .account_unloaded => |*unloaded| {
            const message = try wording.accountUnloaded(gpa, unloaded, .run);
            defer message.deinit(gpa);
            try writer.writeAll(message.content);
        },
        .signed_out => |account| try writer.print(
            "Drinky cannot use the account {s} because it is signed out. Sign in with " ++
                reference.line(.login) ++ " in Drinky.",
            .{application.query.accountId(account)},
        ),
        .servers_missing => |account| try writer.print(
            "Set {s} in ~/.drinky/config.json to use the account {s}.",
            .{
                application.support.config.keyPath("servers"),
                application.query.accountId(account),
            },
        ),
    }
    try writer.writeByte('\n');
    return false;
}

test "a run uses concise stdout instructions and tool variables and writes only the final reply" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = marker_call_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();

    try std.testing.expect(try rig.ask(.max, "openai/gpt-5.6-sol", "check"));
    try std.testing.expectEqualStrings("done\n", rig.stdout.written());
    try std.testing.expectEqualStrings("", rig.stderr.written());
    const requests = rig.transport.requests.items;
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try testing.expectContains(requests[0], "keep it short");
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, requests[0], "You run inside Drinky"),
    );
    try testing.expectContains(
        requests[0],
        "## Frontend\\n\\nDrinky writes your final answer to stdout without a terminal.",
    );
    try std.testing.expect(std.mem.find(u8, requests[0], "terminal coding-agent harness") == null);
    try testing.expectContains(requests[1], "marker:1:openai/gpt-5.6-sol:max");
}

test "a read-only run offers only inspection tools and refuses a bash call" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = marker_call_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    try std.testing.expect(try run(std.testing.allocator, std.testing.io, &rig.setup(), &.{
        .run = .{ .model = "openai/gpt-5.6-sol", .effort = .high, .mode = .read_only },
        .prompt = "Inspect the project.",
    }));
    const requests = rig.transport.requests.items;
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try testing.expectContains(requests[0], "This run is read-only.");
    for (application.support.read_only_tool_names) |name| {
        var buffer: [64]u8 = undefined;
        const field = try std.mem.print(&buffer, "\"name\":\"{s}\"", .{name});
        try testing.expectContains(requests[0], field);
    }
    for ([_][]const u8{
        "default_bash_timeout",
        "writable_directories",
        "\"name\":\"bash\"",
        "\"name\":\"write\"",
        "\"name\":\"edit\"",
        "\"name\":\"subagent\"",
        "\"name\":\"readonly_subagent\"",
        "\"name\":\"isolated_subagent\"",
    }) |text| try std.testing.expect(std.mem.find(u8, requests[0], text) == null);
    try testing.expectContains(requests[1], "Drinky does not recognize the tool bash.");
}

test "an isolated run offers no tools, rejects a stray call and reports a partial reply" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = application.testing.describe_call_stream },
        .{ .body = truncated_stream },
    } });
    defer rig.deinit();
    try std.testing.expect(!try run(std.testing.allocator, std.testing.io, &rig.setup(), &.{
        .run = .{ .model = "openai/gpt-5.6-sol", .effort = .max, .mode = .isolated },
        .prompt = "Propose a design.",
    }));
    const requests = rig.transport.requests.items;
    try std.testing.expectEqual(2, requests.len);
    for (requests) |request| {
        try testing.expectContains(request, "Propose a design.");
        try testing.expectContains(request, "This run has no tools.");
        try testing.expectContains(request, "stdout without a terminal");
        try testing.expectContains(request, "\"effort\":\"high\"");
        for ([_][]const u8{
            "\"tools\":", "\"tool_choice\":",     "Use the available tools", "## Environment",
            "## Sandbox", "default_bash_timeout", "writable_directories",    rig.directory,
        }) |marker| try std.testing.expect(std.mem.find(u8, request, marker) == null);
    }
    try std.testing.expect(std.mem.find(u8, requests[0], "describe_drinky") == null);
    try testing.expectContains(requests[1], "Drinky does not recognize the tool describe_drinky.");
    try std.testing.expectEqualStrings("partial\n", rig.stdout.written());
    try std.testing.expectEqualStrings(testing.truncated_text ++ "\n", rig.stderr.written());
}

test "the reference describes run modes and the effect of a credential rejection" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = application.testing.describe_call_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    try std.testing.expect(try rig.ask(.high, "openai/gpt-5.6-sol", "Describe Drinky."));
    const document = rig.transport.requests.items[1];
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(
        u8,
        document,
        "the models of a rejected account",
    ));
    try testing.expectContains(document, "`readonly_subagent` adds `--readonly` to the run.");
    try testing.expectContains(document, "`isolated_subagent` adds `--isolated` to the run.");
    try testing.expectContains(document, "[--readonly|--isolated]");
    try testing.expectContains(document, "With `--isolated`, the model has no tools.");
    try testing.expectContains(document, "An isolated run skips this discovery.");
    try testing.expectContains(document, "A run can save a refreshed sign-in.");
    try testing.expectContains(document, "If the provider rejects a credential, the run keeps " ++
        "the saved model list.");
}

test "a subagent run reports a rejected grant and keeps the sign-in and the model list" {
    const account = accounts.testing.openai_codex;
    var rig: Rig = undefined;
    try rig.init(&.{
        .keys = &.{},
        .store = application.testing.expired_plan_store,
        .seeds = &.{.{ .account = account, .names = &.{"gpt-5.6-sol"} }},
        .replies = &.{.{ .status = .bad_request, .body = "{\"error\":\"invalid_grant\"}" }},
    });
    defer rig.deinit();
    var reports: Reports = undefined;
    try reports.init();
    defer reports.deinit();
    try rig.reportTo(&reports.pipe);
    try std.testing.expect(!try rig.ask(.high, "openai-codex/gpt-5.6-sol", "check"));
    try reports.collect();
    try std.testing.expectEqualStrings("", rig.stdout.written());
    try testing.expectContains(rig.stderr.written(), "Retry to check for a saved replacement. " ++
        "If no saved credential works, use /logout and then /login in the Drinky terminal.");
    try std.testing.expect(try rig.listModels());
    try testing.expectContains(rig.stdout.written(), "openai-codex/gpt-5.6-sol");
}

test "subagents read retention at startup and keep independent sessions in every mode" {
    const io = std.testing.io;
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = providers.testing.reply_stream },
        .{ .body = marker_call_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = providers.testing.reply_stream },
        .{ .body = truncated_stream },
    } });
    defer rig.deinit();
    const dir = rig.tmp.dir;
    const config_path = ".drinky/config.json";
    const sessions = ".drinky/sessions/";
    const model = "openai/gpt-5.6-sol";
    try dir.writeFile(io, .{ .sub_path = config_path, .data = application.testing.config_resume });
    const cases = [_]struct { mode: application.RunMode, id: []const u8, prompt: []const u8 }{
        .{ .mode = .normal, .id = "0000000000000001", .prompt = "Skip this session." },
        .{ .mode = .normal, .id = "0000000000000002", .prompt = "Print the marker." },
        .{ .mode = .read_only, .id = "0000000000000003", .prompt = "Read the file." },
        .{ .mode = .isolated, .id = "0000000000000004", .prompt = "Answer in isolation." },
    };
    for (cases, 0..) |case, index| {
        var reports: Reports = undefined;
        try reports.init();
        defer reports.deinit();
        try rig.reportTo(&reports.pipe);
        try rig.environment.put(tools.Sandbox.RunFiles.environment, case.id);
        const succeeded = try run(std.testing.allocator, io, &rig.setup(), &.{
            .run = .{ .mode = case.mode, .model = model, .effort = .high },
            .prompt = case.prompt,
        });
        try reports.collect();
        try std.testing.expectEqual(case.mode != .isolated, succeeded);
        if (index == 0) {
            try std.testing.expectError(error.FileNotFound, dir.access(io, sessions, .{}));
            try dir.writeFile(io, .{
                .sub_path = config_path,
                .data = application.testing.config_retain,
            });
        }
    }
    const gpa = std.testing.allocator;
    for (cases[1..]) |case| {
        const path = try gpa.print(sessions ++ "{s}.json", .{case.id});
        defer gpa.free(path);
        const bytes = try dir.readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(bytes);
        try testing.expectContains(bytes, case.prompt);
        try testing.expectContains(bytes, switch (case.mode) {
            .normal => "marker:1:openai/gpt-5.6-sol:high",
            .read_only => "done",
            .isolated => "partial",
        });
        for ([_][]const u8{ ".lock", ".tmp" }) |suffix| {
            const other = try gpa.print("{s}{s}", .{ path, suffix });
            defer gpa.free(other);
            try std.testing.expectError(error.FileNotFound, dir.access(io, other, .{}));
        }
    }
}

test "a session storage failure warns on stderr without replacing the run result" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();
    try rig.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".drinky/config.json",
        .data = application.testing.config_retain,
    });
    try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".drinky/sessions", .data = "" });
    try std.testing.expect(try rig.ask(.high, "openai/gpt-5.6-sol", "check"));
    try std.testing.expectEqualStrings("done\n", rig.stdout.written());
    try testing.expectContains(rig.stderr.written(), "Drinky could not save the session");
}

test "a run reports each change of its phase for the subagent tool" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = marker_call_stream },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    var reports: Reports = undefined;
    try reports.init();
    defer reports.deinit();
    try rig.reportTo(&reports.pipe);

    const started_ms = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    try std.testing.expect(try rig.ask(.high, "openai/gpt-5.6-sol", "check"));
    const ended_ms = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    try reports.collect();
    const phases = reports.phases.items;
    try std.testing.expect(phases.len >= 3);
    try std.testing.expectEqual(.waiting, phases[0]);
    const calling = std.mem.findScalar(Reports.Tag, phases, .calling) orelse
        return error.TestExpectedCalling;
    const running = std.mem.findScalar(Reports.Tag, phases, .running) orelse
        return error.TestExpectedRunning;
    try std.testing.expect(calling < running);
    try std.testing.expectEqual(.writing, phases[phases.len - 1]);
    try std.testing.expectEqualStrings("bash", reports.tool_name.items);
    try std.testing.expectEqualStrings("Print the marker", reports.command_description.items);
    const timeout_ms: i64 = @intCast((tools.Context.Bash{}).timeout_ms);
    const timing = reports.timing orelse return error.TestExpectedTiming;
    try std.testing.expect(timing.started_ms >= started_ms);
    try std.testing.expect(timing.started_ms <= ended_ms);
    try std.testing.expectEqual(timing.started_ms + timeout_ms, timing.deadline_ms);
}

test "a run reports each new quota and credit reading once for the subagent tool" {
    const quota_headers = [_]std.http.Header{
        .{ .name = "x-codex-primary-used-percent", .value = "42" },
        .{ .name = "x-codex-primary-window-minutes", .value = "300" },
    };
    const balance = "{\"balance_infos\":[{\"currency\":\"USD\",\"total_balance\":\"7.14\"}]}";
    const cases = [_]struct {
        fixture: Rig.Fixture,
        model: []const u8,
        quotas: []const application.Quota,
        credits: []const application.Credits,
    }{
        .{
            .fixture = .{ .replies = &.{.{
                .headers = &quota_headers,
                .body = providers.testing.reply_stream,
            }} },
            .model = "openai/gpt-5.6-sol",
            .quotas = &.{.{ .primary = .{ .used_percent = 42, .window_minutes = 300 } }},
            .credits = &.{},
        },
        .{
            .fixture = .{
                .keys = &.{.{ "deepseek", "sk-deepseek" }},
                .seeds = &.{.{
                    .account = accounts.testing.deepseek,
                    .names = &.{"deepseek-v4-pro"},
                }},
                .replies = &.{ .{ .body = providers.testing.reply_stream }, .{ .body = balance } },
            },
            .model = "deepseek/deepseek-v4-pro",
            .quotas = &.{},
            .credits = &.{.{ .total = 7.14, .used = 0 }},
        },
    };
    for (&cases) |*case| {
        var rig: Rig = undefined;
        try rig.init(&case.fixture);
        defer rig.deinit();
        var reports: Reports = undefined;
        try reports.init();
        defer reports.deinit();
        try rig.reportTo(&reports.pipe);
        try std.testing.expect(try rig.ask(.high, case.model, "check"));
        try reports.collect();
        try std.testing.expectEqualStrings("done\n", rig.stdout.written());
        try std.testing.expectEqualStrings("", rig.stderr.written());
        try std.testing.expectEqualDeep(case.quotas, reports.quotas.items);
        try std.testing.expectEqualSlices(application.Credits, case.credits, reports.credits.items);
    }
}

test "a run reports context to its parent and sends the warning only to the model" {
    const gpa = std.testing.allocator;
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{
        .{ .body = application.testing.callStream("read", 127_999) },
        .{ .body = providers.testing.reply_stream },
    } });
    defer rig.deinit();
    var catalog: accounts.testing.Rig = undefined;
    try catalog.init(gpa, std.testing.io, &.{ .home = rig.directory });
    defer catalog.deinit();
    var model = try accounts.Model.init("windowed-child");
    model.context_window = 128_000;
    try catalog.registry.catalog.setAccount(accounts.testing.openai, &.{model}, .local_and_saved);
    var reports: Reports = undefined;
    try reports.init();
    defer reports.deinit();
    try rig.reportTo(&reports.pipe);

    try std.testing.expect(try rig.ask(.high, "openai/windowed-child", "check"));
    try reports.collect();
    try std.testing.expectEqualSlices(application.ToolProgress.Context, &.{
        .{ .tokens = 127_999, .window = 128_000 },
        .{ .tokens = 12, .window = 128_000 },
    }, reports.contexts.items);
    try testing.expectContains(
        rig.transport.requests.items[1],
        "Approximately 1 token remains in the context window.",
    );
    try std.testing.expectEqualStrings("done\n", rig.stdout.written());
    try std.testing.expectEqualStrings("", rig.stderr.written());
}

test "a run rejects an invalid report pipe before it sends a request" {
    var rig: Rig = undefined;
    try rig.init(&.{});
    defer rig.deinit();
    try rig.environment.put(application.report_environment, "2");
    try std.testing.expect(!try rig.ask(.high, "openai/gpt-5.6-sol", "check"));
    try std.testing.expectEqualStrings(
        "Drinky could not open the report pipe because of error InvalidReport.\n",
        rig.stderr.written(),
    );
    try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
}

const Reports = struct {
    pipe: tools.ReportPipe,
    decoder: tools.ReportPipe.Decoder = .{},
    phases: std.ArrayList(Tag) = .empty,
    quotas: std.ArrayList(application.Quota) = .empty,
    credits: std.ArrayList(application.Credits) = .empty,
    contexts: std.ArrayList(application.ToolProgress.Context) = .empty,
    tool_name: std.ArrayList(u8) = .empty,
    command_description: std.ArrayList(u8) = .empty,
    timing: ?application.ToolProgress.Timing = null,

    const Tag = std.meta.Tag(application.ToolProgress.Phase);
    const gpa = std.testing.allocator;

    fn init(self: *Reports) !void {
        self.* = .{ .pipe = try tools.ReportPipe.init() };
    }

    fn deinit(self: *Reports) void {
        self.pipe.deinit(std.testing.io);
        self.phases.deinit(gpa);
        self.quotas.deinit(gpa);
        self.credits.deinit(gpa);
        self.contexts.deinit(gpa);
        self.tool_name.deinit(gpa);
        self.command_description.deinit(gpa);
    }

    fn collect(self: *Reports) !void {
        self.pipe.closeWriter(std.testing.io);
        var buffer: [4096]u8 = undefined;
        while (true) {
            const count = self.pipe.reader.readStreaming(std.testing.io, &.{&buffer}) catch |err|
                switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
            try self.feed(buffer[0..count]);
        }
        try self.decoder.finish();
    }

    fn feed(self: *Reports, data: []const u8) !void {
        var offset: usize = 0;
        while (offset < data.len) {
            const decoded = try self.decoder.decode(data[offset..]);
            offset += decoded.consumed;
            const report = decoded.report orelse continue;
            switch (report) {
                .quota => |quota| try self.quotas.append(gpa, quota),
                .credits => |credits| try self.credits.append(gpa, credits),
                .context => |context| try self.contexts.append(gpa, context),
                .phase => |phase| {
                    try self.phases.append(gpa, std.meta.activeTag(phase));
                    switch (phase) {
                        .running => |running| {
                            self.tool_name.clearRetainingCapacity();
                            try self.tool_name.appendSlice(gpa, running.names[0]);
                            if (running.command) |command| {
                                self.command_description.clearRetainingCapacity();
                                if (command.description) |description| {
                                    try self.command_description.appendSlice(gpa, description);
                                }
                                self.timing = command.timing orelse self.timing;
                            }
                        },
                        .starting, .waiting, .thinking, .writing, .retrying, .calling => {},
                    }
                },
            }
        }
    }
};

const Rig = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]const u8,
    environment: std.process.Environ.Map,
    transport: providers.testing.FakeTransport,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,

    const config = "{\"request\":{\"attempts_max\":2,\"delay_ms_initial\":0,\"delay_ms_max\":0}}";

    const Seed = struct {
        account: usize,
        names: []const []const u8,
    };

    const Fixture = struct {
        keys: []const [2][]const u8 = &.{.{ "openai", "sk-openai" }},
        variables: []const [2][]const u8 = &.{},
        store: ?[]const u8 = null,
        seeds: []const Seed = &.{
            .{ .account = accounts.testing.openai, .names = &.{"gpt-5.6-sol"} },
        },
        replies: []const providers.testing.FakeTransport.Reply = &.{},
    };

    fn init(self: *Rig, fixture: *const Fixture) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        try self.tmp.dir.writeFile(io, .{ .sub_path = ".git", .data = "" });
        var store = try self.tmp.dir.createDirPathOpen(io, ".drinky", .{});
        defer store.close(io);
        try store.writeFile(io, .{ .sub_path = "config.json", .data = config });
        if (fixture.store) |data|
            try store.writeFile(io, .{ .sub_path = "auth.json", .data = data });
        self.directory = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.directory);
        for (fixture.seeds) |seed| {
            var catalog: accounts.testing.Rig = undefined;
            try catalog.init(gpa, io, &.{ .home = self.directory });
            defer catalog.deinit();
            try catalog.seed(seed.account, seed.names);
        }
        try accounts.testing.saveKeys(gpa, io, self.directory, fixture.keys);
        self.environment = .init(gpa);
        errdefer self.environment.deinit();
        for (fixture.variables) |variable| try self.environment.put(variable[0], variable[1]);
        self.transport = .{ .gpa = gpa, .replies = fixture.replies };
        self.stdout = .init(gpa);
        self.stderr = .init(gpa);
    }

    fn deinit(self: *Rig) void {
        self.stderr.deinit();
        self.stdout.deinit();
        self.transport.deinit();
        self.environment.deinit();
        std.testing.allocator.free(self.directory);
        self.tmp.cleanup();
    }

    fn setup(self: *Rig) Options {
        return .{
            .directories = .{ .working_directory = self.directory, .home = self.directory },
            .environment = &self.environment,
            .stdout = &self.stdout.writer,
            .stderr = &self.stderr.writer,
            .transport = self.transport.transport(),
        };
    }

    fn ask(self: *Rig, effort: core.Provider.Effort, model: []const u8, prompt: []const u8) !bool {
        return run(std.testing.allocator, std.testing.io, &self.setup(), &.{
            .run = .{ .model = model, .effort = effort },
            .prompt = prompt,
        });
    }

    fn listModels(self: *Rig) !bool {
        return models(std.testing.allocator, std.testing.io, &self.setup());
    }

    fn reportTo(self: *Rig, pipe: *const tools.ReportPipe) !void {
        const value = try std.testing.allocator.print("{d}", .{pipe.writer.?.handle});
        defer std.testing.allocator.free(value);
        try self.environment.put(application.report_environment, value);
    }
};

fn frame(comptime payload: []const u8) []const u8 {
    return "data: " ++ providers.testing.oneLine(payload) ++ "\n\n";
}

const marker_call_stream = frame(
    \\{"type":"response.output_text.delta","item_id":"msg_1","delta":"I check the marker."}
) ++ frame(
    \\{"type":"response.output_item.done","item":{"id":"msg_1","type":"message",
    \\"role":"assistant","content":[{"type":"output_text","text":"I check the marker."}]}}
) ++ frame(
    \\{"type":"response.output_item.done","item":{"id":"fc_1","type":"function_call",
    \\"status":"completed","call_id":"call_1","name":"bash",
    \\"arguments":"{\"command\":\"echo marker:$DRINKY_RUN:$DRINKY_MODEL:$DRINKY_EFFORT\",
    \\\"description\":\"Print the marker\"}"}}
) ++ frame(
    \\{"type":"response.completed","response":{"status":"completed"}}
);

const truncated_stream = frame(
    \\{"type":"response.output_text.delta","item_id":"msg_1","delta":"partial"}
) ++ frame(
    \\{"type":"response.output_item.done","item":{"id":"msg_1","type":"message",
    \\"role":"assistant","status":"incomplete","content":[{"type":"output_text",
    \\"text":"partial"}]}}
) ++ frame(
    \\{"type":"response.incomplete","response":{"status":"incomplete"}}
);

test "a run respects drinky-run and ignores user-invocable in its system prompt" {
    const io = std.testing.io;
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();
    try rig.tmp.dir.createDirPath(io, ".agents/skills/listed");
    try rig.tmp.dir.writeFile(io, .{
        .sub_path = ".agents/skills/listed/SKILL.md",
        .data = "---\nname: listed\ndescription: the listed skill\n" ++
            "user-invocable: false\n---\nbody\n",
    });
    try rig.tmp.dir.createDirPath(io, ".agents/skills/review");
    try rig.tmp.dir.writeFile(io, .{
        .sub_path = ".agents/skills/review/SKILL.md",
        .data = "---\nname: review\ndescription: the review skill\n" ++
            "metadata:\n  drinky-run: hidden\n---\nbody\n",
    });

    try std.testing.expect(try rig.ask(.high, "openai/gpt-5.6-sol", "check"));
    const request = rig.transport.requests.items[0];
    try testing.expectContains(request, "the listed skill");
    try std.testing.expect(std.mem.find(u8, request, "the review skill") == null);
}

test "a run asks for the effort level of the model that is nearest to the requested level" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = providers.testing.reply_stream }} });
    defer rig.deinit();

    try std.testing.expect(try rig.ask(.max, "openai/gpt-5.6-sol", "check"));
    try testing.expectContains(rig.transport.requests.items[0], "\"effort\":\"high\"");
}

test "a truncated final reply reaches stdout, and its event reaches stderr as a failure" {
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{.{ .body = truncated_stream }} });
    defer rig.deinit();

    try std.testing.expect(!try rig.ask(.high, "openai/gpt-5.6-sol", "review"));
    try std.testing.expectEqualStrings("partial\n", rig.stdout.written());
    try std.testing.expectEqualStrings(
        testing.truncated_text ++ "\n",
        rig.stderr.written(),
    );
}

test "a failed turn writes its failure to stderr and nothing to stdout" {
    const down: providers.testing.FakeTransport.Reply = .{
        .status = .internal_server_error,
        .body = "{\"error\":{\"message\":\"down\"}}",
    };
    var rig: Rig = undefined;
    try rig.init(&.{ .replies = &.{ down, down } });
    defer rig.deinit();

    try std.testing.expect(!try rig.ask(.high, "openai/gpt-5.6-sol", "review"));
    try std.testing.expectEqualStrings("", rig.stdout.written());
    try testing.expectContains(rig.stderr.written(), ": down\n");
}

test "a run refuses a nested start, a bash start, then a bad prompt, before it checks the model" {
    const Case = struct {
        variables: []const [2][]const u8 = &.{},
        prompt: []const u8,
        refusal: []const u8,
    };
    const cases = [_]Case{
        .{
            .variables = &.{
                .{ application.reference.nested, "1" },
                .{ tools.bash.marker_variable, "1" },
            },
            .prompt = " \n\t",
            .refusal = nested_refusal,
        },
        .{
            .variables = &.{.{ tools.bash.marker_variable, "1" }},
            .prompt = " \n\t",
            .refusal = bash_refusal,
        },
        .{ .prompt = " \n\t", .refusal = prompt_missing },
        .{ .prompt = "review \xff", .refusal = prompt_not_utf8 },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{ .variables = case.variables });
        defer rig.deinit();
        try std.testing.expect(!try rig.ask(.high, "openai/gpt-9", case.prompt));
        try std.testing.expectEqualStrings("", rig.stdout.written());
        try std.testing.expectEqualStrings(case.refusal, std.mem.trimEnd(
            u8,
            rig.stderr.written(),
            "\n",
        ));
        try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
    }
}

test "a run refuses an unknown model and names why it cannot use an account" {
    const Case = struct {
        store: ?[]const u8 = null,
        model: []const u8,
        refusal: []const u8,
    };
    const cases = [_]Case{
        .{
            .model = "openai/gpt-9",
            .refusal = "Drinky does not know the model \"openai/gpt-9\". Run drinky " ++
                "models for the valid values.\n",
        },
        .{
            .model = "gpt-5.6-sol",
            .refusal = "Drinky does not know the model \"gpt-5.6-sol\". Run drinky models for " ++
                "the valid values.\n",
        },
        .{
            .model = "anthropic-claude/claude-opus-5",
            .refusal = "Drinky cannot use the account anthropic-claude because it is signed " ++
                "out. Sign in with /login in Drinky.\n",
        },
        .{
            .model = "anthropic/claude-opus-5",
            .refusal = "Drinky cannot use the account anthropic because it is signed " ++
                "out. Sign in with /login in Drinky.\n",
        },
        .{
            .store = "{\"xai\":{}}",
            .model = "xai/grok-5",
            .refusal = "Drinky could not load the xai account because of error " ++
                "BadCredentials.\n",
        },
        .{
            .model = "server/llama/qwen4",
            .refusal = "Set servers in ~/.drinky/config.json to use the account server.\n",
        },
    };
    for (cases) |case| {
        var rig: Rig = undefined;
        try rig.init(&.{ .store = case.store });
        defer rig.deinit();
        try std.testing.expect(!try rig.ask(.high, case.model, "review"));
        try std.testing.expectEqualStrings(case.refusal, rig.stderr.written());
        try std.testing.expectEqual(@as(usize, 0), rig.transport.requests.items.len);
    }
}

test "a run names the server whose key failed to load when another server is signed in" {
    var rig: Rig = undefined;
    try rig.init(&.{
        .store = "{\"server/a\":{}}",
        .keys = &.{.{ "server/b", "key" }},
        .seeds = &.{},
    });
    defer rig.deinit();
    try rig.tmp.dir.writeFile(std.testing.io, .{
        .sub_path = ".drinky/config.json",
        .data =
        \\{"servers":{"a":{"base_url":"http://a/v1"},"b":{"base_url":"http://b/v1"}}}
        ,
    });

    try std.testing.expect(!try rig.ask(.high, "server/a/m", "Private."));
    try std.testing.expectEqualStrings(
        "Drinky could not load the key of server/a because of error BadCredentials.\n",
        rig.stderr.written(),
    );
    try std.testing.expectEqualStrings("", rig.stdout.written());
    try std.testing.expectEqual(0, rig.transport.requests.items.len);
}

test "the model list names each saved model of a signed-in account and fails when empty" {
    var rig: Rig = undefined;
    try rig.init(&.{ .seeds = &.{
        .{
            .account = accounts.testing.openai,
            .names = &.{ "gpt-5.6-sol", "gpt-5.6-luna" },
        },
        .{ .account = accounts.testing.anthropic, .names = &.{"claude-opus-5"} },
    } });
    defer rig.deinit();
    try std.testing.expect(try rig.listModels());
    try std.testing.expectEqualStrings(
        "openai/gpt-5.6-sol\nopenai/gpt-5.6-luna\n",
        rig.stdout.written(),
    );

    var empty: Rig = undefined;
    try empty.init(&.{ .seeds = &.{} });
    defer empty.deinit();
    try std.testing.expect(!try empty.listModels());
    try std.testing.expectEqualStrings("", empty.stdout.written());
    try std.testing.expectEqualStrings(
        models_missing ++ "\n",
        empty.stderr.written(),
    );
}
