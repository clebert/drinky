const std = @import("std");

const core = @import("core");

const bash = @import("bash.zig");
const Context = @import("Context.zig");
const format = @import("format.zig");
const output = @import("output.zig");
const parse = @import("parse.zig");
const process = @import("process.zig");
const read = @import("read.zig");
const ReportPipe = @import("ReportPipe.zig");
const Sandbox = @import("Sandbox.zig");
const testing = @import("testing.zig");

const capture_bytes_max = 8 << 20;

const read_buffer_bytes = 4096;

pub const restricted_calls_max = 4;

pub const Mode = enum {
    normal,
    read_only,
    isolated,

    pub fn flag(self: Mode) ?[:0]const u8 {
        return switch (self) {
            .normal => null,
            .read_only => "--readonly",
            .isolated => "--isolated",
        };
    }

    pub fn toolName(self: Mode) []const u8 {
        return switch (self) {
            .normal => "subagent",
            .read_only => "readonly_subagent",
            .isolated => "isolated_subagent",
        };
    }
};

const common_description = "The subagent answers one prompt in its own conversation. " ++
    "Drinky does not forward this conversation, so the prompt must hold the whole task. " ++
    "It cannot start another subagent. " ++
    "The result holds its final reply. " ++
    "The call has no time limit. For a small lookup, use the tools directly.";

const project_description = "It loads the user and project instructions. " ++ common_description;

const parallel_description = std.fmt.comptimePrint(
    "The {s} and {s} tools share a limit of {d} parallel calls. ",
    .{ Mode.read_only.toolName(), Mode.isolated.toolName(), restricted_calls_max },
);

pub const read_only_spec: core.Tool = .{
    .name = Mode.read_only.toolName(),
    .description = "Start a read-only subagent for independent analysis of local files. " ++
        "It cannot change files, run commands, or access the web. " ++
        parallel_description ++ project_description,
    .parameters = spec.parameters,
    .execution = .{ .limited_read_only = restricted_calls_max },
};

pub const isolated_spec: core.Tool = .{
    .name = Mode.isolated.toolName(),
    .description = "Start an isolated subagent for independent design or analysis. " ++
        "It has no tools, project instructions, or skills. " ++
        "Drinky supplies the date and the configured user instructions. It adds no paths. " ++
        parallel_description ++ common_description,
    .parameters = spec.parameters,
    .execution = .{ .limited_read_only = restricted_calls_max },
};

pub const spec: core.Tool = .{
    .name = Mode.normal.toolName(),
    .description = "Start a subagent that can change files and run commands. " ++
        "It can use Git, run tests, and access the web. " ++
        "Drinky runs this call alone. " ++ project_description,
    .parameters = &.{
        .{
            .name = "prompt",
            .type = .string,
            .required = true,
            .description = "The complete task for the subagent",
        },
        .{
            .name = "description",
            .type = .string,
            .required = true,
            .description = "Describe the task in at most 8 words. Drinky shows this description " ++
                "to the user.",
        },
        .{
            .name = "model",
            .type = .string,
            .description = "The account/model value (default: the model of this session)",
        },
        .{
            .name = "effort",
            .type = .string,
            .description = "The effort level: " ++ core.Provider.effort_levels ++
                " (default: the effort of this session)",
        },
    },
    .execution = .mutating,
};

const Input = struct {
    description: parse.Description = .{},
    prompt: []const u8,
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
};

comptime {
    parse.check(Input, spec.parameters);
}

const Request = struct {
    prompt: []const u8,
    agent: core.Tool.Agent,
    mode: Mode,
};

const Captured = struct {
    reply: std.Io.Writer.Allocating,
    failure: std.Io.Writer.Allocating,

    fn init(gpa: std.mem.Allocator) Captured {
        return .{ .reply = .init(gpa), .failure = .init(gpa) };
    }

    fn deinit(self: *Captured) void {
        self.reply.deinit();
        self.failure.deinit();
    }
};

const CollectError = process.SpawnError || std.process.Child.WaitError ||
    process.PipeError || std.Io.File.ReadStreamingError || std.Io.ConcurrentError ||
    ReportPipe.Error || error{ReadFailed};

pub fn run(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    return start(context, input_json, .normal);
}

pub fn runReadOnly(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    return start(context, input_json, .read_only);
}

pub fn runIsolated(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    return start(context, input_json, .isolated);
}

fn start(
    context: *const Context,
    input_json: []const u8,
    mode: Mode,
) Context.Error!core.Tool.Output {
    const gpa = context.gpa;
    const parsed = switch (try parse.input(Input, gpa, input_json)) {
        .valid => |parsed| parsed,
        .invalid => |*problem| return problem.failure(gpa, mode.toolName()),
    };
    defer parsed.deinit();
    const input = &parsed.value;
    const model = input.model orelse context.variable(Context.model_variable) orelse
        return output.failure(
            gpa,
            .invalid_arguments,
            "Name a model for the subagent, because the session has no model.",
            .{},
        );
    if (std.mem.findScalar(u8, model, 0) != null) {
        return output.failure(
            gpa,
            .invalid_arguments,
            "The account/model value must not contain a zero byte.",
            .{},
        );
    }
    const effort_name = input.effort orelse context.variable(Context.effort_variable) orelse
        return output.failure(
            gpa,
            .invalid_arguments,
            "Name an effort level for the subagent, because the session has no effort level.",
            .{},
        );
    const effort = std.meta.stringToEnum(core.Provider.Effort, effort_name) orelse
        return output.failure(
            gpa,
            .invalid_arguments,
            "Drinky does not know the effort level \"{s}\". Use " ++
                core.Provider.effort_levels ++ ".",
            .{effort_name},
        );
    const request: Request = .{
        .prompt = input.prompt,
        .mode = mode,
        .agent = .{ .model = model, .effort = effort },
    };
    const io = context.host.io;
    const started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    var captured: Captured = .init(gpa);
    defer captured.deinit();
    const collected = core.timeout.run(io, 0, collect, .{ context, &request, &captured }, null);
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started_ms;
    const term = collected catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => return output.failure(
            gpa,
            .failed,
            "Drinky could not run the subagent because of error {s}.",
            .{@errorName(err)},
        ),
    };
    const reply = try output.sanitize(gpa, captured.reply.written());
    defer gpa.free(reply);
    const failure = try output.sanitize(gpa, captured.failure.written());
    defer gpa.free(failure);
    return render(gpa, &.{
        .term = term,
        .reply = reply,
        .failure = failure,
        .elapsed_ms = elapsed_ms,
    });
}

fn collect(
    context: *const Context,
    request: *const Request,
    captured: *Captured,
) CollectError!std.process.Child.Term {
    const io = context.host.io;
    var phases: Phases = try .init(context, &request.agent);
    defer phases.deinit();
    phases.publish();

    const input_files = try process.pipe();
    var input_owned: [2]bool = .{ true, true };
    defer closeOwned(io, &input_files, &input_owned);
    const reply_files = try process.pipe();
    var reply_owned: [2]bool = .{ true, true };
    defer closeOwned(io, &reply_files, &reply_owned);
    const failure_files = try process.pipe();
    var failure_owned: [2]bool = .{ true, true };
    defer closeOwned(io, &failure_files, &failure_owned);
    var reports = try ReportPipe.init();
    defer reports.deinit(io);
    const stops = if (request.mode == .normal) try process.pipe() else null;
    defer if (stops) |*files| std.Io.File.closeMany(io, files);
    if (stops) |files| try ReportPipe.nonblocking(files[1].handle);

    var tracked = try spawnRun(context, request, &.{
        .input = input_files[0].handle,
        .output = reply_files[1].handle,
        .errors = failure_files[1].handle,
        .report = reports.writer.?.handle,
        .stop = if (stops) |files| files[0].handle else null,
    });
    defer tracked.deinit(io);
    closeAt(io, &input_files, &input_owned, 0);
    closeAt(io, &reply_files, &reply_owned, 1);
    closeAt(io, &failure_files, &failure_owned, 1);
    reports.closeWriter(io);

    var reply_future = try io.concurrent(capture, .{ io, reply_files[0], &captured.reply });
    defer endCapture(io, &reply_future);
    var failure_future = try io.concurrent(capture, .{ io, failure_files[0], &captured.failure });
    defer endCapture(io, &failure_future);

    input_files[1].writeStreamingAll(io, request.prompt) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
    closeAt(io, &input_files, &input_owned, 1);

    var decoder: ReportPipe.Decoder = .{};
    var buffer: [read_buffer_bytes]u8 = undefined;
    while (true) {
        const count = reports.reader.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |known| return known,
        };
        var offset: usize = 0;
        while (offset < count) {
            var decoded = try decoder.decode(buffer[offset..count]);
            offset += decoded.consumed;
            const report = if (decoded.report) |*value| value else continue;
            if (report.commandTiming()) |timing| {
                const files = stops orelse return error.InvalidReport;
                timing.command_id = tracked.relayCommand(.{
                    .writer = files[1].handle,
                    .command_id = timing.command_id,
                });
            }
            try phases.apply(report);
        }
    }
    try decoder.finish();
    const term = try tracked.wait(io);
    try reply_future.await(io);
    try failure_future.await(io);
    return term;
}

fn spawnRun(
    context: *const Context,
    request: *const Request,
    files: *const process.Files,
) (process.SpawnError || error{OutOfMemory})!process.Tracked {
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const executable = try allocator.dupeSentinel(u8, context.host.executable.?, 0);
    const model = try allocator.dupeSentinel(u8, request.agent.model, 0);
    var variables: std.ArrayList([:0]const u8) = .empty;
    try variables.append(allocator, try allocator.printSentinel("{s}={d}", .{
        ReportPipe.environment,
        files.report.?,
    }, 0));
    if (files.stop) |handle| try variables.append(allocator, try allocator.printSentinel(
        "{s}={d}",
        .{ process.stop_environment, handle },
        0,
    ));
    const run_files = if (context.host.sandbox) |sandbox| sandbox.run_files else null;
    const run_id = if (run_files) |grant| id: {
        const bytes = try allocator.alloc(u8, grant.id_bytes);
        context.host.io.random(bytes);
        const value = try allocator.print("{x}", .{bytes});
        try variables.append(allocator, try allocator.printSentinel("{s}={s}", .{
            Sandbox.RunFiles.environment, value,
        }, 0));
        break :id value;
    } else null;
    const environ = try process.environ(allocator, context.host.environ, &.{
        .set = variables.items,
        .dropped = &.{
            bash.marker_variable,
            process.stop_environment,
            Sandbox.RunFiles.environment,
        },
    });
    const program = [_]?[*:0]const u8{
        executable.ptr,
        "run",
        "--model",
        model.ptr,
        "--effort",
        @tagName(request.agent.effort),
        if (request.mode.flag()) |flag| flag.ptr else null,
    };
    return process.spawn(context, &.{
        .program = std.mem.sliceTo(&program, null),
        .environ = environ.ptr,
        .files = files.*,
        .run_id = run_id,
    });
}

fn closeAt(io: std.Io, files: *const [2]std.Io.File, owned: *[2]bool, index: usize) void {
    if (!owned[index]) return;
    files[index].close(io);
    owned[index] = false;
}

fn closeOwned(io: std.Io, files: *const [2]std.Io.File, owned: *[2]bool) void {
    for (0..files.len) |index| closeAt(io, files, owned, index);
}

const CaptureError = std.Io.File.ReadStreamingError || error{OutOfMemory};

fn endCapture(io: std.Io, future: *std.Io.Future(CaptureError!void)) void {
    future.cancel(io) catch |err| switch (err) {
        error.OutOfMemory => core.fatal.outOfMemory(),
        else => {},
    };
}

fn capture(
    io: std.Io,
    file: std.Io.File,
    captured: *std.Io.Writer.Allocating,
) CaptureError!void {
    var buffer: [read_buffer_bytes]u8 = undefined;
    while (true) {
        const count = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => return,
            else => |known| return known,
        };
        const room = capture_bytes_max -| captured.written().len;
        captured.writer.writeAll(buffer[0..@min(count, room)]) catch return error.OutOfMemory;
    }
}

const Phases = struct {
    context: *const Context,
    current: core.Tool.Progress.Subagent,
    same_account: bool,

    fn init(context: *const Context, agent: *const core.Tool.Agent) error{OutOfMemory}!Phases {
        const io = context.host.io;
        return .{
            .context = context,
            .current = .{
                .agent = try agent.dupe(context.gpa),
                .phase = .starting,
                .phase_started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds(),
                .reports = 0,
            },
            .same_account = sameAccount(agent.model, context.variable(Context.model_variable)),
        };
    }

    fn deinit(self: *Phases) void {
        const progress: core.Tool.Progress = .{ .subagent = self.current };
        progress.deinit(self.context.gpa);
    }

    fn publish(self: *const Phases) void {
        self.context.sink.emit(self.context.host.io, &.{ .progress = .{
            .subagent = self.current,
        } });
    }

    fn apply(self: *Phases, report: *const ReportPipe.Report) error{OutOfMemory}!void {
        const io = self.context.host.io;
        switch (report.*) {
            .quota => |quota| if (self.same_account) {
                self.context.sink.emit(io, &.{ .quota = quota });
            },
            .credits => |credits| if (self.same_account) {
                self.context.sink.emit(io, &.{ .credits = credits });
            },
            .context => |context| {
                self.current.agent.context = context;
                self.publish();
            },
            .phase => |*phase| {
                const previous = &self.current;
                const changed = !phase.eql(&previous.phase);
                const next: core.Tool.Progress = .{ .subagent = .{
                    .agent = previous.agent,
                    .phase = phase.*,
                    .phase_started_ms = if (changed)
                        std.Io.Timestamp.now(io, .awake).toMilliseconds()
                    else
                        previous.phase_started_ms,
                    .reports = previous.reports + 1,
                } };
                const kept = try next.dupe(self.context.gpa);
                self.deinit();
                self.current = kept.subagent;
                self.publish();
            },
        }
    }
};

fn sameAccount(model: []const u8, maybe_session_model: ?[]const u8) bool {
    const session_model = maybe_session_model orelse return false;
    const slash = std.mem.findScalar(u8, model, '/') orelse return false;
    return std.mem.startsWith(u8, session_model, model[0 .. slash + 1]);
}

const Finished = struct {
    term: std.process.Child.Term,
    reply: []const u8,
    failure: []const u8,
    elapsed_ms: i64,
};

fn render(gpa: std.mem.Allocator, finished: *const Finished) error{OutOfMemory}!core.Tool.Output {
    const reply = std.mem.trimEnd(u8, finished.reply, &std.ascii.whitespace);
    const failure_text = std.mem.trim(u8, finished.failure, &std.ascii.whitespace);
    const failure = std.mem.trimEnd(u8, failure_text[0..headEnd(failure_text)], "\n");
    const head = headEnd(reply);
    var content: std.Io.Writer.Allocating = .init(gpa);
    errdefer content.deinit();
    const writer = &content.writer;
    var result: core.Tool.Output = .{};
    writer.writeAll(std.mem.trimEnd(u8, reply[0..head], "\n")) catch return error.OutOfMemory;
    if (head < reply.len) {
        const lines_whole = head > 0 and reply[head - 1] == '\n';
        if (lines_whole) {
            writer.print("\n\n[Drinky cut the reply after {d} of {d} lines.]", .{
                format.lines(reply[0..head]),
                format.lines(reply),
            }) catch return error.OutOfMemory;
        } else writer.print("\n\n[Drinky cut the reply after {d} bytes.]", .{head}) catch
            return error.OutOfMemory;
        result.conditions.insert(.output_truncated);
    }
    const ended: ?[]const u8 = switch (finished.term) {
        .exited => |code| if (code == 0) null else "[The subagent failed.]",
        else => "[The subagent stopped before it completed.]",
    };
    if (ended) |sentence| {
        if (writer.buffered().len > 0) writer.writeAll("\n\n") catch return error.OutOfMemory;
        if (failure.len > 0) writer.print("{s}\n", .{failure}) catch return error.OutOfMemory;
        writer.writeAll(sentence) catch return error.OutOfMemory;
        result.conditions.insert(switch (finished.term) {
            .exited => if (reply.len > 0) .incomplete else .failed,
            else => .terminated,
        });
    } else if (reply.len == 0) {
        writer.writeAll("[The subagent ended without a reply.]") catch return error.OutOfMemory;
    }
    result.content = try content.toOwnedSlice();
    result.measures.put(.duration_ms, @intCast(@max(finished.elapsed_ms, 0)));
    return result;
}

fn headEnd(text: []const u8) usize {
    var end: usize = 0;
    var lines: usize = 0;
    while (end < text.len and lines < read.lines_max) {
        const line_end = if (std.mem.findScalarPos(u8, text, end, '\n')) |newline|
            newline + 1
        else
            text.len;
        if (line_end > read.bytes_max) {
            if (lines == 0) return format.truncate(text, read.bytes_max).len;
            break;
        }
        end = line_end;
        lines += 1;
    }
    return end;
}

test "a reply keeps its head within the line and byte limits of a read and states the cut" {
    const gpa = std.testing.allocator;
    const lines = core.text.repeat("line\n", read.lines_max + 5);
    const cut = try render(gpa, &.{
        .term = .{ .exited = 0 },
        .reply = lines,
        .failure = "",
        .elapsed_ms = 1_500,
    });
    defer cut.deinit(gpa);
    try std.testing.expect(std.mem.startsWith(u8, cut.content, "line\nline\n"));
    try std.testing.expect(std.mem.endsWith(
        u8,
        cut.content,
        std.fmt.comptimePrint("[Drinky cut the reply after {d} of {d} lines.]", .{
            read.lines_max,
            read.lines_max + 5,
        }),
    ));
    try testing.expectConditions(&cut, &.{.output_truncated});
    try std.testing.expectEqual(@as(?u64, 1_500), cut.measures.get(.duration_ms));

    const wide = core.text.repeat("x", read.bytes_max + 10);
    const wide_cut = try render(gpa, &.{
        .term = .{ .exited = 0 },
        .reply = "short\n" ++ wide,
        .failure = "",
        .elapsed_ms = 0,
    });
    defer wide_cut.deinit(gpa);
    try std.testing.expect(std.mem.startsWith(
        u8,
        wide_cut.content,
        "short\n\n[Drinky cut the reply after 1 of 2 lines.]",
    ));
    const single = try render(gpa, &.{
        .term = .{ .exited = 0 },
        .reply = wide,
        .failure = "",
        .elapsed_ms = 0,
    });
    defer single.deinit(gpa);
    const single_head = std.fmt.comptimePrint("\n\n[Drinky cut the reply after {d} bytes.]", .{
        read.bytes_max,
    });
    try std.testing.expectEqualStrings(wide[0..read.bytes_max] ++ single_head, single.content);
    try testing.expectConditions(&single, &.{.output_truncated});

    const whole = try render(gpa, &.{
        .term = .{ .exited = 0 },
        .reply = "Looks good.\n",
        .failure = "",
        .elapsed_ms = 5,
    });
    defer whole.deinit(gpa);
    try std.testing.expectEqualStrings("Looks good.", whole.content);
    try testing.expectConditions(&whole, &.{});
}

test "a failed run keeps its partial reply and its failure, and a stop names the stop" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        term: std.process.Child.Term,
        reply: []const u8,
        failure: []const u8,
        content: []const u8,
        condition: core.Tool.Condition,
    }{
        .{
            .term = .{ .exited = 1 },
            .reply = "partial\n",
            .failure = "The reply reached the output limit.\n",
            .content = "partial\n\nThe reply reached the output limit.\n[The subagent failed.]",
            .condition = .incomplete,
        },
        .{
            .term = .{ .exited = 1 },
            .reply = "",
            .failure = "Drinky does not know the model \"x\".\n",
            .content = "Drinky does not know the model \"x\".\n[The subagent failed.]",
            .condition = .failed,
        },
        .{
            .term = .{ .signal = .KILL },
            .reply = "",
            .failure = "",
            .content = "[The subagent stopped before it completed.]",
            .condition = .terminated,
        },
    };
    for (cases) |case| {
        const result = try render(gpa, &.{
            .term = case.term,
            .reply = case.reply,
            .failure = case.failure,
            .elapsed_ms = 0,
        });
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings(case.content, result.content);
        try testing.expectConditions(&result, &.{case.condition});
    }
    const trace = core.text.repeat("frame\n", read.lines_max + 5);
    const long = try render(gpa, &.{
        .term = .{ .exited = 1 },
        .reply = "",
        .failure = trace,
        .elapsed_ms = 0,
    });
    defer long.deinit(gpa);
    try std.testing.expectEqual(read.lines_max, std.mem.count(u8, long.content, "frame"));
}

test "the subagent refuses an unknown effort level and a session without a model" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = std.testing.io, .executable = "/nonexistent/drinky" },
        .sink = testing.discard_sink,
        .variables = &.{.{ .name = Context.effort_variable, .value = "high" }},
    };
    const unknown = try run(&context,
        \\{"description":"Review the change","prompt":"Review.","model":"a/b","effort":"extreme"}
    );
    defer unknown.deinit(gpa);
    try testing.expectConditions(&unknown, &.{.invalid_arguments});
    try std.testing.expectEqualStrings(
        "Drinky does not know the effort level \"extreme\". Use " ++
            core.Provider.effort_levels ++ ".",
        unknown.content,
    );
    const missing = try run(&context,
        \\{"description":"Review the change","prompt":"Review."}
    );
    defer missing.deinit(gpa);
    try testing.expectConditions(&missing, &.{.invalid_arguments});
}

test "the subagent tools reject a zero byte in the model before progress or a child run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeReadings(&tmp, &.{});
    const executable = try writeFakeRun(&tmp);
    defer gpa.free(executable);
    var events: testing.Events = .{};
    defer events.deinit();
    const cases = [_]struct { session: []const u8, input: []const u8 }{
        .{
            .session = "openai/main",
            .input =
            \\{"description":"Review","prompt":"Review.","model":"openai/other\u0000bad"}
            ,
        },
        .{
            .session = "openai\x00bad/other",
            .input = "{\"description\":\"Review\",\"prompt\":\"Review.\"}",
        },
    };
    for (cases) |case| {
        const variables = Context.sessionVariables(case.session, .high);
        const context: Context = .{
            .gpa = gpa,
            .host = .{ .io = io, .executable = executable },
            .sink = events.sink(),
            .variables = &variables,
        };
        inline for (.{ run, runReadOnly, runIsolated }) |tool| {
            const result = try tool(&context, case.input);
            defer result.deinit(gpa);
            try testing.expectConditions(&result, &.{.invalid_arguments});
            try std.testing.expectEqualStrings(
                "The account/model value must not contain a zero byte.",
                result.content,
            );
        }
    }
    try std.testing.expectEqual(0, events.recorded().len);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "arguments", .{}));
}

fn writeFakeRun(tmp: *std.testing.TmpDir) ![:0]u8 {
    const io = std.testing.io;
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\printf '%s\n' "$*" > arguments
        \\cat > prompt
        \\printf '%s' "${DRINKY_BASH:-unset}" > marker
        \\cat readings >"/dev/fd/$DRINKY_REPORT_FD"
        \\printf 'All good.\n'
        \\
    ;
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    return tmp.dir.realPathFileAlloc(io, "drinky", std.testing.allocator);
}

test "a subagent without a description uses the session values and reports its phases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.writeReadings(&tmp, &.{ .{ .phase = .writing }, .{ .phase = .thinking } });
    const executable = try writeFakeRun(&tmp);
    defer gpa.free(executable);
    const inherited = [_:null]?[*:0]const u8{ "PATH=/bin:/usr/bin", "DRINKY_BASH=1" };
    const variables = Context.sessionVariables("openai/gpt-5.6-sol", .max);
    const arguments = "run --model openai/gpt-5.6-sol --effort max";
    const flags = .{ "", " --readonly", " --isolated" };
    inline for (.{ run, runReadOnly, runIsolated }, flags) |tool, flag| {
        var events: testing.Events = .{};
        defer events.deinit();
        const context: Context = .{
            .gpa = gpa,
            .host = .{
                .io = io,
                .executable = executable,
                .environ = .{ .block = .{ .slice = &inherited } },
            },
            .sink = events.sink(),
            .variables = &variables,
        };
        const result = try tool(&context,
            \\{"prompt":"Review the change."}
        );
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings("All good.", result.content);
        try testing.expectConditions(&result, &.{});
        try expectFile(&tmp, "arguments", arguments ++ flag ++ "\n");
        try expectFile(&tmp, "prompt", "Review the change.");
        try expectFile(&tmp, "marker", "unset");
        const expected = [_]std.meta.Tag(core.Tool.Progress.Phase){
            .starting, .writing, .thinking,
        };
        const recorded = events.recorded();
        try std.testing.expectEqual(expected.len, recorded.len);
        for (recorded, expected, 0..) |*event, phase, index| {
            const subagent = &event.progress.subagent;
            try std.testing.expectEqualStrings("openai/gpt-5.6-sol", subagent.agent.model);
            try std.testing.expectEqual(core.Provider.Effort.max, subagent.agent.effort);
            try std.testing.expectEqual(@as(u64, index), subagent.reports);
            try std.testing.expectEqual(phase, std.meta.activeTag(subagent.phase));
        }
    }
}

test "a subagent gets a fresh file grant even when its host inherited a run id" {
    if (!Sandbox.available) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\set -e
        \\cat >/dev/null
        \\cd "${0%/*}"
        \\test -d sessions || mkdir sessions
        \\path="sessions/$DRINKY_RUN_ID.json"
        \\: > "$path.lock"
        \\echo saved > "$path.tmp"
        \\mv "$path.tmp" "$path"
        \\rm "$path.lock"
        \\(echo other > sessions/0000000000000000.json) 2>/dev/null || :
        \\printf '%s' "$DRINKY_RUN_ID"
        \\
    ;
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const executable = try tmp.dir.realPathFileAlloc(io, "drinky", gpa);
    defer gpa.free(executable);
    const directory = try std.Io.Dir.path.join(gpa, &.{
        std.Io.Dir.path.dirname(executable).?, "sessions",
    });
    defer gpa.free(directory);
    const sandbox: Sandbox = .{
        .directories = &.{},
        .files = &.{},
        .protected = &.{},
        .run_files = .{
            .directory = directory,
            .id_bytes = 8,
            .suffixes = &.{ ".json", ".json.lock", ".json.tmp" },
        },
    };
    const inherited = [_:null]?[*:0]const u8{ "PATH=/bin:/usr/bin", "DRINKY_RUN_ID=old" };
    const variables = Context.sessionVariables("openai/gpt-5.6-sol", .high);
    const context: Context = .{
        .gpa = gpa,
        .host = .{
            .io = io,
            .executable = executable,
            .environ = .{ .block = .{ .slice = &inherited } },
            .sandbox = &sandbox,
        },
        .sink = testing.discard_sink,
        .variables = &variables,
    };
    const result = try runReadOnly(&context, "{\"prompt\":\"Check.\"}");
    defer result.deinit(gpa);
    try testing.expectConditions(&result, &.{});
    try std.testing.expectEqual(16, result.content.len);
    const path = try gpa.print("sessions/{s}.json", .{result.content});
    defer gpa.free(path);
    try expectFile(&tmp, path, "saved\n");
    if (!Sandbox.inherited()) try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, "sessions/0000000000000000.json", .{}),
    );
}

fn expectFile(tmp: *std.testing.TmpDir, name: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const text = try tmp.dir.readFileAlloc(std.testing.io, name, gpa, .limited(4096));
    defer gpa.free(text);
    try std.testing.expectEqualStrings(expected, text);
}

test "the subagent forwards the quota and the credits of a run on the session account only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\cat > /dev/null
        \\cat readings >"/dev/fd/$DRINKY_REPORT_FD"
        \\printf 'Done.\n'
        \\
    ;
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const quota: core.Provider.Quota = .{
        .primary = .{ .used_percent = 42, .window_minutes = 300, .reset_seconds = 600 },
    };
    const credits: core.Provider.Credits = .{ .total = 10, .used = 4 };
    try testing.writeReadings(&tmp, &.{ .{ .quota = quota }, .{ .credits = credits } });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    const inherited = [_:null]?[*:0]const u8{"PATH=/bin:/usr/bin"};
    const variables = Context.sessionVariables("openai-codex/gpt-5.6-sol", .high);
    const cases = [_]struct { input: []const u8, forwarded: bool }{
        .{ .input = "{\"description\":\"Review\",\"prompt\":\"Review.\"}", .forwarded = true },
        .{
            .input = "{\"description\":\"Review\",\"prompt\":\"Review.\"," ++
                "\"model\":\"openai-codex/gpt-5.6-luna\"}",
            .forwarded = true,
        },
        .{
            .input = "{\"description\":\"Review\",\"prompt\":\"Review.\"," ++
                "\"model\":\"openai/gpt-5.6-sol\"}",
            .forwarded = false,
        },
        .{
            .input = "{\"description\":\"Review\",\"prompt\":\"Review.\"," ++
                "\"model\":\"anthropic/claude-opus-5\"}",
            .forwarded = false,
        },
    };
    for (cases) |case| {
        var events: testing.Events = .{};
        defer events.deinit();
        const context: Context = .{
            .gpa = gpa,
            .host = .{
                .io = io,
                .executable = executable,
                .environ = .{ .block = .{ .slice = &inherited } },
            },
            .sink = events.sink(),
            .variables = &variables,
        };
        const result = try run(&context, case.input);
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings("Done.", result.content);
        const recorded = events.recorded();
        try std.testing.expectEqual(@as(usize, if (case.forwarded) 3 else 1), recorded.len);
        try std.testing.expect(recorded[0].progress.subagent.phase == .starting);
        if (case.forwarded) {
            try std.testing.expectEqualDeep(quota, recorded[1].quota);
            try std.testing.expectEqual(credits, recorded[2].credits);
        }
    }
}

test "the subagent progress shows the last context reading of its run across phases" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\cat > /dev/null
        \\cat readings >"/dev/fd/$DRINKY_REPORT_FD"
        \\printf 'Done.\n'
        \\
    ;
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const reading: core.Tool.Progress.Context = .{ .tokens = 45_000, .window = 128_000 };
    try testing.writeReadings(&tmp, &.{
        .{ .phase = .thinking },
        .{ .context = reading },
        .{ .phase = .writing },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    var events: testing.Events = .{};
    defer events.deinit();
    const variables = Context.sessionVariables("openai/gpt-5.6-sol", .high);
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io, .executable = executable },
        .sink = events.sink(),
        .variables = &variables,
    };
    const result = try run(&context, "{\"description\":\"Review\",\"prompt\":\"Review.\"}");
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("Done.", result.content);
    const expected = [_]?core.Tool.Progress.Context{ null, null, reading, reading };
    const recorded = events.recorded();
    try std.testing.expectEqual(expected.len, recorded.len);
    for (recorded, expected) |*event, value| {
        try std.testing.expectEqual(value, event.progress.subagent.agent.context);
    }
}

test "a cancel stops the subagent process and keeps its credit reading" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\cat > /dev/null
        \\echo $$ > pid
        \\cat readings >"/dev/fd/$DRINKY_REPORT_FD" || exit 1
        \\kill -STOP $$
        \\
    ;
    const credits: core.Provider.Credits = .{ .total = 10, .used = 4 };
    try testing.writeReadings(&tmp, &.{ .{ .credits = credits }, .{ .phase = .thinking } });
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    var events: testing.Events = .{};
    defer events.deinit();
    const variables = Context.sessionVariables("openai/gpt-5.6-sol", .high);
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io, .executable = executable },
        .sink = events.sink(),
        .variables = &variables,
    };
    var future = try io.concurrent(testing.Events.runTool, .{
        &events,
        run,
        &context,
        "{\"description\":\"Review\",\"prompt\":\"Wait.\"}",
    });
    const ready = events.waitFor(3);
    const canceled = try testing.cancelRun(&future);
    try ready;
    try std.testing.expect(canceled);
    try std.testing.expectEqual(credits, events.recorded()[1].credits);
    const text = try tmp.dir.readFileAlloc(io, "pid", gpa, .limited(64));
    defer gpa.free(text);
    const process_id = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
    const probe = std.posix.kill(process_id, @fromBackingInt(0));
    try std.testing.expectError(error.ProcessNotFound, probe);
}

test "repeated stops send one command id to the subagent and signal the run" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cat > /dev/null
        \\mkfifo "${0%/*}/gate" || exit 1
        \\exec 0<>"${0%/*}/gate"
        \\stop() {
        \\  trap '' USR1
        \\  read -r release
        \\  dd bs=16 count=1 <"/dev/fd/$DRINKY_STOP_FD" >"${0%/*}/target" 2>/dev/null
        \\  printf 'Stopped.\n'
        \\  exit 0
        \\}
        \\trap stop USR1
        \\cat "${0%/*}/readings" >"/dev/fd/$DRINKY_REPORT_FD" || exit 1
        \\read -r release
        \\exit 1
        \\
    ;
    try testing.writeReadings(&tmp, &.{.{ .phase = .{ .running = .{
        .names = &.{"bash"},
        .command = .{
            .description = "Wait",
            .timing = .{ .command_id = 72, .started_ms = 1, .deadline_ms = 2 },
        },
    } } }});
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    var events: testing.Events = .{};
    defer events.deinit();
    const variables = Context.sessionVariables("openai/gpt-5.6-sol", .high);
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io, .executable = executable },
        .sink = events.sink(),
        .variables = &variables,
    };
    var future = try io.concurrent(testing.Events.runTool, .{
        &events,
        run,
        &context,
        "{\"description\":\"Review\",\"prompt\":\"Wait.\"}",
    });
    stopWhenReady(&events, tmp.dir) catch |err| {
        _ = try testing.cancelRun(&future);
        return err;
    };
    const result = try future.await(io);
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("Stopped.", result.content);
    const child_id: u64 = 72;
    try expectFile(&tmp, "target", std.mem.asBytes(&child_id));
}

fn stopWhenReady(events: *testing.Events, dir: std.Io.Dir) !void {
    const io = std.testing.io;
    try events.waitFor(2);
    const gate = try dir.openFile(io, "gate", .{ .mode = .read_write });
    defer gate.close(io);
    const running = events.recorded()[1].progress.subagent.phase.running;
    const id = running.command.?.timing.?.command_id;
    try std.testing.expect(process.stopCommand(id));
    try std.testing.expect(process.stopCommand(id));
    try gate.writeStreamingAll(io, "\n\n");
}
