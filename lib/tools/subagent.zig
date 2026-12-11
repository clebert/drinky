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
const testing = @import("testing.zig");

const capture_bytes_max = 8 << 20;

const read_buffer_bytes = 4096;

const drain_reads_max = 64;

const read_only_calls_max = 4;

const common_description = "The subagent answers one prompt in its own conversation. " ++
    "It sees no part of this conversation, so the prompt must hold the whole task. " ++
    "It loads the user and project instructions. It cannot start another subagent. " ++
    "The result holds its final reply. " ++
    "The call has no time limit. A small lookup costs less without a subagent.";

pub const read_only_spec: core.Tool = .{
    .name = "readonly_subagent",
    .description = std.fmt.comptimePrint(
        "Start a read-only subagent for independent analysis of local files. " ++
            "It cannot change files, run commands, or access the web. " ++
            "Drinky runs up to {d} of these calls in parallel. " ++ common_description,
        .{read_only_calls_max},
    ),
    .parameters = spec.parameters,
    .execution = .{ .limited_read_only = read_only_calls_max },
};

pub const spec: core.Tool = .{
    .name = "subagent",
    .description = "Start a subagent that can change files and run commands. " ++
        "It can use Git, run tests, and access the web. " ++
        "Drinky runs this call alone. " ++ common_description,
    .parameters = &.{
        .{
            .name = "prompt",
            .type = .string,
            .required = true,
            .description = "The complete task for the subagent",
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
    read_only: bool,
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
    std.Io.Threaded.PipeError || std.Io.File.ReadStreamingError || std.Io.ConcurrentError ||
    ReportPipe.Error || error{ReadFailed};

pub fn run(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    return start(context, input_json, false);
}

pub fn runReadOnly(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    return start(context, input_json, true);
}

fn start(
    context: *const Context,
    input_json: []const u8,
    read_only: bool,
) Context.Error!core.Tool.Output {
    const gpa = context.gpa;
    const parsed = try parse.input(Input, gpa, input_json);
    defer parsed.deinit();
    const input = &parsed.value;
    const model = input.model orelse context.variable(Context.model_variable) orelse
        return output.failure(
            gpa,
            .invalid_arguments,
            "Name a model for the subagent, because the session has no model.",
            .{},
        );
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
        .read_only = read_only,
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
    var decoder: ReportPipe.Decoder = .{};

    var tracked = try spawnRun(context, request, &.{
        .input = input_files[0].handle,
        .output = reply_files[1].handle,
        .errors = failure_files[1].handle,
        .report = reports.writer.?.handle,
    });
    defer tracked.release();
    var reaped = false;
    defer if (!reaped) {
        tracked.stop(io);
        drainCosts(context, &reports, &decoder);
    };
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

    var buffer: [read_buffer_bytes]u8 = undefined;
    while (true) {
        const count = reports.reader.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |known| return known,
        };
        var offset: usize = 0;
        while (offset < count) {
            const decoded = try decoder.decode(buffer[offset..count]);
            offset += decoded.consumed;
            if (decoded.report) |*report| try phases.apply(report);
        }
    }
    try decoder.finish();
    const term = try tracked.wait(io);
    reaped = true;
    try reply_future.await(io);
    try failure_future.await(io);
    return term;
}

fn drainCosts(context: *const Context, reports: *ReportPipe, decoder: *ReportPipe.Decoder) void {
    var buffer: [read_buffer_bytes]u8 = undefined;
    for (0..drain_reads_max) |_| {
        const count = reports.readQueued(&buffer) catch return;
        if (count == 0) return;
        var offset: usize = 0;
        while (offset < count) {
            const decoded = decoder.decode(buffer[offset..count]) catch return;
            offset += decoded.consumed;
            const report = decoded.report orelse continue;
            switch (report) {
                .cost => |amount| context.sink.emit(context.host.io, &.{ .cost = amount }),
                .phase, .quota, .credits, .context => {},
            }
        }
    }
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
    const report = try allocator.printSentinel("{s}={d}", .{
        ReportPipe.environment,
        files.report.?,
    }, 0);
    const environ = try process.environ(allocator, context.host.environ, &.{
        .set = &.{report},
        .dropped = &.{bash.marker_variable},
    });
    const program = [_]?[*:0]const u8{
        executable.ptr,
        "run",
        "--model",
        model.ptr,
        "--effort",
        @tagName(request.agent.effort),
        "--readonly",
    };
    return process.spawn(context, &.{
        .program = if (request.read_only) &program else program[0 .. program.len - 1],
        .environ = environ.ptr,
        .files = files.*,
        .user_stop = .relay,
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
            .cost => |amount| self.context.sink.emit(io, &.{ .cost = amount }),
            .quota => |quota| if (self.same_account) {
                self.context.sink.emit(io, &.{ .quota = quota });
            },
            .credits => |credits| if (self.same_account) {
                self.context.sink.emit(io, &.{ .credits = credits });
            },
            .context => |context| {
                self.current.context = context;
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
                    .context = previous.context,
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
        \\{"prompt":"Review.","model":"a/b","effort":"extreme"}
    );
    defer unknown.deinit(gpa);
    try testing.expectConditions(&unknown, &.{.invalid_arguments});
    try std.testing.expectEqualStrings(
        "Drinky does not know the effort level \"extreme\". Use " ++
            core.Provider.effort_levels ++ ".",
        unknown.content,
    );
    const missing = try run(&context,
        \\{"prompt":"Review."}
    );
    defer missing.deinit(gpa);
    try testing.expectConditions(&missing, &.{.invalid_arguments});
}

test "the subagent starts the run with the session values and reports its phases and costs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\printf '%s\n' "$*" > arguments
        \\cat > prompt
        \\printf '%s' "${DRINKY_BASH:-unset}" > marker
        \\report="/dev/fd/$DRINKY_REPORT_FD"
        \\printf 'drinky\000\006\002\001\000\003' >"$report"
        \\printf 'drinky\000\006\001\010\000\000\000\000\000\000\000\004\100' >"$report"
        \\printf 'drinky\000\006\002\001\000\002' >"$report"
        \\printf 'All good.\n'
        \\
    ;
    try tmp.dir.writeFile(io, .{
        .sub_path = "drinky",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    const inherited = [_:null]?[*:0]const u8{ "PATH=/bin:/usr/bin", "DRINKY_BASH=1" };
    var events: testing.Events = .{};
    defer events.deinit();
    const variables = Context.sessionVariables("openai-api-key/gpt-5.6-sol", .max);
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
    const result = try run(&context,
        \\{"prompt":"Review the change."}
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("All good.", result.content);
    try testing.expectConditions(&result, &.{});
    try expectFile(&tmp, "arguments", "run --model openai-api-key/gpt-5.6-sol --effort max\n");
    try expectFile(&tmp, "prompt", "Review the change.");
    try expectFile(&tmp, "marker", "unset");
    try events.expectCosts(&.{2.5});
    const recorded = events.recorded();
    var phases: [3]std.meta.Tag(core.Tool.Progress.Phase) = undefined;
    var count: usize = 0;
    for (recorded) |*event| switch (event.*) {
        .progress => |*progress| {
            const subagent = &progress.subagent;
            try std.testing.expectEqualStrings("openai-api-key/gpt-5.6-sol", subagent.agent.model);
            try std.testing.expectEqual(core.Provider.Effort.max, subagent.agent.effort);
            try std.testing.expectEqual(@as(u64, count), subagent.reports);
            phases[count] = std.meta.activeTag(subagent.phase);
            count += 1;
        },
        .cost, .quota, .credits => {},
    };
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualSlices(
        std.meta.Tag(core.Tool.Progress.Phase),
        &.{ .starting, .writing, .thinking },
        &phases,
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
    try testing.writeReadings(&tmp, &.{
        .{ .quota = quota }, .{ .credits = credits }, .{ .cost = 0.5 },
    });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const executable = try std.Io.Dir.path.join(gpa, &.{ root, "drinky" });
    defer gpa.free(executable);
    const inherited = [_:null]?[*:0]const u8{"PATH=/bin:/usr/bin"};
    const variables = Context.sessionVariables("openai-api-key/gpt-5.6-sol", .high);
    const cases = [_]struct { input: []const u8, forwarded: bool }{
        .{ .input = "{\"prompt\":\"Review.\"}", .forwarded = true },
        .{
            .input = "{\"prompt\":\"Review.\",\"model\":\"openai-api-key/gpt-5.6-luna\"}",
            .forwarded = true,
        },
        .{
            .input = "{\"prompt\":\"Review.\",\"model\":\"openai/gpt-5.6-sol\"}",
            .forwarded = false,
        },
        .{
            .input = "{\"prompt\":\"Review.\",\"model\":\"anthropic-api-key/claude-opus-5\"}",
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
        try events.expectCosts(&.{0.5});
        var readings: usize = 0;
        for (events.recorded()) |*event| switch (event.*) {
            .quota => |*seen| {
                try std.testing.expectEqualDeep(quota, seen.*);
                readings += 1;
            },
            .credits => |seen| {
                try std.testing.expectEqual(credits, seen);
                readings += 1;
            },
            .cost, .progress => {},
        };
        try std.testing.expectEqual(@as(usize, if (case.forwarded) 2 else 0), readings);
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
    const variables = Context.sessionVariables("openai-api-key/gpt-5.6-sol", .high);
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io, .executable = executable },
        .sink = events.sink(),
        .variables = &variables,
    };
    const result = try run(&context, "{\"prompt\":\"Review.\"}");
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("Done.", result.content);
    const expected = [_]?core.Tool.Progress.Context{ null, null, reading, reading };
    var count: usize = 0;
    for (events.recorded()) |*event| switch (event.*) {
        .progress => |*progress| {
            try std.testing.expect(count < expected.len);
            try std.testing.expectEqual(expected[count], progress.subagent.context);
            count += 1;
        },
        .cost, .quota, .credits => {},
    };
    try std.testing.expectEqual(expected.len, count);
}

test "a cancel stops the subagent process and keeps its costs" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cd "$(dirname "$0")"
        \\cat > /dev/null
        \\echo $$ > pid
        \\report="/dev/fd/$DRINKY_REPORT_FD"
        \\printf 'drinky\000\006\001\010\000\000\000\000\000\000\000\004\100' >"$report"
        \\printf 'drinky\000\006\002\001\000\002' >"$report"
        \\kill -STOP $$
        \\
    ;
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
    const variables = Context.sessionVariables("openai-api-key/gpt-5.6-sol", .high);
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
        "{\"prompt\":\"Wait.\"}",
    });
    var joined = false;
    defer if (!joined) {
        const result = future.cancel(io) catch null;
        if (result) |output_value| output_value.deinit(gpa);
    };
    try events.waitFor(3);
    const result = future.cancel(io);
    joined = true;
    try std.testing.expectError(error.Canceled, result);
    try events.expectCosts(&.{2.5});
    const text = try tmp.dir.readFileAlloc(io, "pid", gpa, .limited(64));
    defer gpa.free(text);
    const process_id = try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
    const probe = std.posix.kill(process_id, @fromBackingInt(0));
    try std.testing.expectError(error.ProcessNotFound, probe);
}

test "a stop for the user reaches the subagent run as its signal, and the run continues" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\cat > /dev/null
        \\trap 'printf "Stopped.\n"; exit 0' USR1
        \\printf 'drinky\000\006\002\001\000\002' >"/dev/fd/$DRINKY_REPORT_FD"
        \\while :; do sleep 0.05; done
        \\
    ;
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
    const variables = Context.sessionVariables("openai-api-key/gpt-5.6-sol", .high);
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
        "{\"prompt\":\"Wait.\"}",
    });
    var joined = false;
    defer if (!joined) {
        const result = future.cancel(io) catch null;
        if (result) |output_value| output_value.deinit(gpa);
    };
    try events.waitFor(2);
    process.stopForUser();
    const result = try future.await(io);
    joined = true;
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("Stopped.", result.content);
}

test "a drain after a stop emits each cost that waits in the report pipe" {
    const io = std.testing.io;
    var reports = try ReportPipe.init();
    defer reports.deinit(io);
    const writer = try testing.reportWriter(&reports);
    try writer.send(&.{ .cost = 0.5 });
    try writer.send(&.{ .phase = .thinking });
    try writer.send(&.{ .cost = 0.25 });
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{
        .gpa = std.testing.allocator,
        .host = .{ .io = io },
        .sink = events.sink(),
    };
    var decoder: ReportPipe.Decoder = .{};
    drainCosts(&context, &reports, &decoder);
    try events.expectCosts(&.{ 0.5, 0.25 });
    try std.testing.expectEqual(@as(usize, 2), events.recorded().len);
}
