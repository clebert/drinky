const std = @import("std");
const builtin = @import("builtin");

const core = @import("core");

const Context = @import("Context.zig");
const format = @import("format.zig");
const fs = @import("fs.zig");
const output = @import("output.zig");
const parse = @import("parse.zig");
const process = @import("process.zig");
const Sandbox = @import("Sandbox.zig");
const testing = @import("testing.zig");

const capture_bytes_max = 8 << 20;

const spill_random_bytes = 8;

const read_buffer_bytes = 64 * 1024;

const progress_interval_ms = 200;

const processes_stopped =
    "Drinky stopped every process that it found in the process tree of the command.";

pub const marker_variable = "DRINKY_BASH";

pub const spec: core.Tool = .{
    .name = "bash",
    .description = "Run a bash command in the working directory and return its combined " ++
        "stdout and stderr. Drinky keeps a bounded tail of the output. When Drinky omits " ++
        "earlier output, it tries to save the full sanitized output to a file. " ++
        "The result names the path only when the save succeeds. " ++
        "The output states a non-zero exit code. A command that times out or writes too much " ++
        "output still returns the tail of its output. Give an optional timeout in seconds. " ++
        "A command runs without a terminal, so an interactive prompt fails. " ++
        "To leave a program running in the background, redirect stdout and stderr: " ++
        "`server >log 2>&1 &`. Put setup commands such as `cd app || exit 1` on earlier " ++
        "lines in the same call. If an `&&` chain ends in `&`, the call can time out. " ++
        "A successful shell exit does not prove a background program started. " ++
        "Verify startup before reporting success. " ++
        "Drinky has no web tool, so a network request also runs through this tool.",
    .parameters = &.{
        .{
            .name = "command",
            .type = .string,
            .required = true,
            .description = "The bash command line to run",
        },
        .{
            .name = "description",
            .type = .string,
            .required = true,
            .description = "The purpose of the command in at most 8 words. Drinky shows it " ++
                "to the user.",
        },
        .{
            .name = "timeout_seconds",
            .type = .integer,
            .description = std.fmt.comptimePrint(
                "Seconds before Drinky stops the command (default: the default_bash_timeout " ++
                    "of the system prompt). Drinky holds the value from {d} to {d}.",
                .{
                    @divExact(Context.Bash.timeout_ms_min, std.time.ms_per_s),
                    @divExact(Context.Bash.timeout_ms_max, std.time.ms_per_s),
                },
            ),
        },
    },
    .execution = .mutating,
};

const Input = struct {
    command: []const u8,
    description: parse.Description = .{},
    timeout_seconds: ?u64 = null,
};

comptime {
    parse.check(Input, spec.parameters);
}

const Stop = union(enum) {
    completed: std.process.Child.Term,
    timed_out: u64,
    stopped,
    held_after_stop: u64,
    oversized,
};

const Spill = union(enum) {
    none,
    saved: []const u8,
    worker_unavailable,
};

const Cut = struct {
    omitted_index_last: usize,
    spill: Spill,
};

pub fn run(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    const parsed = switch (try parse.input(Input, context.gpa, input_json)) {
        .valid => |parsed| parsed,
        .invalid => |*problem| return problem.failure(context.gpa, spec.name),
    };
    defer parsed.deinit();
    const command = parsed.value.command;
    if (std.mem.findScalar(u8, command, 0) != null) {
        return output.failure(
            context.gpa,
            .invalid_arguments,
            "The command must not contain a zero byte.",
            .{},
        );
    }
    return runWithTimeout(context, command, timeoutMs(&.{
        .timeout_seconds = parsed.value.timeout_seconds,
        .timeout_ms_configured = context.host.bash.timeout_ms,
    }));
}

fn timeoutMs(source: *const struct {
    timeout_seconds: ?u64,
    timeout_ms_configured: u64,
}) u64 {
    const timeout_ms = if (source.timeout_seconds) |seconds|
        seconds *| std.time.ms_per_s
    else
        source.timeout_ms_configured;
    return std.math.clamp(timeout_ms, Context.Bash.timeout_ms_min, Context.Bash.timeout_ms_max);
}

fn runWithTimeout(
    context: *const Context,
    command: []const u8,
    timeout_ms: u64,
) !core.Tool.Output {
    const gpa = context.gpa;
    const io = context.host.io;
    const limits = &context.host.bash;
    const started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    var captured: std.Io.Writer.Allocating = .init(gpa);
    defer captured.deinit();
    var stopped_for_user = false;
    const collected = core.timeout.run(
        io,
        timeout_ms,
        collect,
        .{ context, command, .{
            .started_ms = started_ms,
            .deadline_ms = started_ms + @as(i64, @intCast(timeout_ms)),
        }, &captured, &stopped_for_user },
        null,
    );
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started_ms;
    const stop: Stop = if (collected) |term|
        (if (stopped_for_user) .stopped else .{ .completed = term })
    else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => if (stopped_for_user)
            .{ .held_after_stop = timeout_ms }
        else
            .{ .timed_out = timeout_ms },
        error.StreamTooLong => .oversized,
        else => return output.failure(
            gpa,
            .failed,
            "Drinky could not run the command because of error {s}.",
            .{@errorName(err)},
        ),
    };
    const text = try output.sanitize(gpa, captured.written());
    defer gpa.free(text);
    const start = tailStart(text, limits);
    const maybe_cut: ?Cut = if (start > 0) .{
        .omitted_index_last = start - 1,
        .spill = try saveSpill(gpa, io, context.host.environ, text),
    } else null;
    defer if (maybe_cut) |cut| switch (cut.spill) {
        .saved => |path| gpa.free(path),
        .none, .worker_unavailable => {},
    };
    return render(gpa, text, stop, &.{ .elapsed_ms = elapsed_ms, .maybe_cut = maybe_cut });
}

fn saveSpill(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    text: []const u8,
) error{ Canceled, OutOfMemory }!Spill {
    const maybe_path = core.timeout.run(
        io,
        fs.timeout_ms,
        writeSpill,
        .{ gpa, io, environ, text },
        releaseSpill,
    ) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |known| return known,
        error.Timeout => {
            try io.checkCancel();
            return .none;
        },
        error.ConcurrencyUnavailable => return .worker_unavailable,
    };
    return if (maybe_path) |path| .{ .saved = path } else .none;
}

fn writeSpill(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ: std.process.Environ,
    text: []const u8,
) error{ Canceled, OutOfMemory }!?[]const u8 {
    const directory = if (environ.getPosix("TMPDIR")) |value|
        if (std.Io.Dir.path.isAbsolute(value)) value else "/tmp"
    else
        "/tmp";
    var random_bytes: [spill_random_bytes]u8 = undefined;
    std.Io.random(io, &random_bytes);
    const random_hex = std.fmt.bytesToHex(random_bytes, .lower);
    const name = try gpa.print("drinky-bash-{s}.txt", .{&random_hex});
    defer gpa.free(name);
    const path = try std.Io.Dir.path.join(gpa, &.{ directory, name });
    var saved = false;
    defer if (!saved) gpa.free(path);
    const file = std.Io.Dir.createFileAbsolute(io, path, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        return null;
    };
    const written = file.writeStreamingAll(io, text);
    file.close(io);
    written catch |err| {
        try removeSpill(io, path);
        if (err == error.Canceled) return error.Canceled;
        return null;
    };
    saved = true;
    return path;
}

fn removeSpill(io: std.Io, path: []const u8) error{Canceled}!void {
    std.Io.Dir.deleteFileAbsolute(io, path) catch |err| {
        if (err != error.Canceled) return;
        std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        return error.Canceled;
    };
}

fn releaseSpill(
    payload: *const ?[]const u8,
    args: *const std.meta.ArgsTuple(@TypeOf(writeSpill)),
) void {
    const path = payload.* orelse return;
    const gpa, const io, _, _ = args.*;
    removeSpill(io, path) catch io.recancel();
    gpa.free(path);
}

const CollectError = process.SpawnError || std.process.Child.WaitError ||
    process.PipeError || std.Io.File.OpenError ||
    error{ StreamTooLong, ReadFailed };

fn collect(
    context: *const Context,
    command: []const u8,
    timing: struct { started_ms: i64, deadline_ms: i64 },
    captured: *std.Io.Writer.Allocating,
    stopped_for_user: *bool,
) CollectError!std.process.Child.Term {
    const io = context.host.io;
    const output_files = try process.pipe();
    var pipe_owned = true;
    defer if (pipe_owned) std.Io.File.closeMany(io, &output_files);
    var tracked = try spawnCommand(context, command, output_files[1]);
    defer stopped_for_user.* = tracked.stoppedForUser();
    output_files[1].close(io);
    defer output_files[0].close(io);
    pipe_owned = false;
    defer tracked.deinit(io);

    var progress: OutputProgress = .{ .context = context, .timing = .{
        .command_id = tracked.commandId(),
        .started_ms = timing.started_ms,
        .deadline_ms = timing.deadline_ms,
    } };
    progress.emit(0);
    var read_buffer: [read_buffer_bytes]u8 = undefined;
    var reader = std.Io.File.Reader.initStreaming(output_files[0], io, &read_buffer);
    while (captured.written().len <= capture_bytes_max) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return tracked.wait(io),
            error.ReadFailed => return reader.err orelse error.ReadFailed,
        };
        captured.writer.writeAll(chunk) catch return error.OutOfMemory;
        reader.interface.toss(chunk.len);
        progress.report(captured.written().len);
    }
    return error.StreamTooLong;
}

const OutputProgress = struct {
    context: *const Context,
    timing: core.Tool.Progress.Timing,
    sent_ms: ?i64 = null,

    fn report(self: *OutputProgress, bytes: usize) void {
        const io = self.context.host.io;
        const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (self.sent_ms) |sent_ms| {
            if (now_ms - sent_ms < progress_interval_ms) return;
        }
        self.sent_ms = now_ms;
        self.emit(bytes);
    }

    fn emit(self: *const OutputProgress, bytes: usize) void {
        self.context.sink.emit(self.context.host.io, &.{ .progress = .{ .bash = .{
            .timing = self.timing,
            .output_bytes = bytes,
        } } });
    }
};

fn spawnCommand(
    context: *const Context,
    command: []const u8,
    output_file: std.Io.File,
) (process.SpawnError || std.Io.File.OpenError)!process.Tracked {
    const io = context.host.io;
    var dev_null = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    defer dev_null.close(io);
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    const command_z = try arena.allocator().dupeSentinel(u8, command, 0);
    const environ = try commandEnviron(arena.allocator(), context);
    return process.spawn(context, &.{
        .program = &.{ "bash", "-c", command_z.ptr },
        .environ = environ.ptr,
        .files = .{
            .input = dev_null.handle,
            .output = output_file.handle,
            .errors = output_file.handle,
        },
    });
}

fn commandEnviron(
    arena: std.mem.Allocator,
    context: *const Context,
) error{OutOfMemory}![:null]const ?[*:0]const u8 {
    var set: std.ArrayList([:0]const u8) = try .initCapacity(arena, context.variables.len + 1);
    set.appendAssumeCapacity(marker_variable ++ "=1");
    for (context.variables) |variable| {
        if (std.mem.eql(u8, variable.name, marker_variable)) continue;
        set.appendAssumeCapacity(try arena.printSentinel("{s}={s}", .{
            variable.name,
            variable.value,
        }, 0));
    }
    return process.environ(arena, context.host.environ, &.{ .set = set.items, .dropped = &.{} });
}

fn render(
    gpa: std.mem.Allocator,
    text: []const u8,
    stop: Stop,
    details: *const struct { elapsed_ms: i64, maybe_cut: ?Cut },
) !core.Tool.Output {
    const failed = switch (stop) {
        .completed => |term| switch (term) {
            .exited => |code| code != 0,
            else => true,
        },
        .timed_out, .stopped, .held_after_stop, .oversized => true,
    };
    const window = if (details.maybe_cut) |cut| text[cut.omitted_index_last + 1 ..] else text;

    var result_writer: std.Io.Writer.Allocating = .init(gpa);
    errdefer result_writer.deinit();
    if (details.maybe_cut) |cut| {
        try result_writer.writer.writeAll("[Drinky omitted earlier output. ");
        if (text[cut.omitted_index_last] == '\n') {
            try result_writer.writer.print(
                "Drinky shows the last {d} of {d} lines.",
                .{ format.lines(window), format.lines(text) },
            );
        } else {
            try result_writer.writer.print(
                "Drinky shows the last {d} byte{s}.",
                .{ window.len, core.text.pluralSuffix(window.len) },
            );
        }
        switch (cut.spill) {
            .none => {},
            .saved => |path| try result_writer.writer.print(
                " Drinky saved the full sanitized output to {s}.",
                .{path},
            ),
            .worker_unavailable => try result_writer.writer.writeAll(
                " Drinky could not start the task to save the full sanitized output.",
            ),
        }
        try result_writer.writer.writeAll("]\n");
    }
    try result_writer.writer.writeAll(window);
    if (text.len == 0 and !failed) try result_writer.writer.writeAll("(No output)");
    if (failed) {
        if (result_writer.writer.buffered().len > 0) try result_writer.writer.writeAll("\n\n");
        switch (stop) {
            .completed => |term| switch (term) {
                .exited => |code| try result_writer.writer.print(
                    "[The command exited with code {d}.]",
                    .{code},
                ),
                else => try result_writer.writer.writeAll(
                    "[The command stopped before it completed.]",
                ),
            },
            .timed_out => |timeout_ms| {
                var limit_buffer: [24]u8 = undefined;
                try result_writer.writer.print("[The command timed out after {s}. {s}]", .{
                    core.text.duration(&limit_buffer, @intCast(timeout_ms)),
                    processes_stopped,
                });
            },
            .stopped => {
                var time_buffer: [24]u8 = undefined;
                try result_writer.writer.print("[The user stopped the command after {s}. {s}]", .{
                    core.text.duration(&time_buffer, details.elapsed_ms),
                    processes_stopped,
                });
            },
            .held_after_stop => |timeout_ms| {
                var limit_buffer: [24]u8 = undefined;
                try result_writer.writer.print(
                    "[The user stopped the command. " ++
                        "A process kept the output open until the time limit of {s}. {s}]",
                    .{ core.text.duration(&limit_buffer, @intCast(timeout_ms)), processes_stopped },
                );
            },
            .oversized => try result_writer.writer.print(
                "[The command produced more than {d} MiB of output. {s}]",
                .{ capture_bytes_max >> 20, processes_stopped },
            ),
        }
    }
    var result: core.Tool.Output = .{ .content = try result_writer.toOwnedSlice() };
    result.measures.put(.duration_ms, @intCast(@max(details.elapsed_ms, 0)));
    switch (stop) {
        .completed => |term| switch (term) {
            .exited => |code| {
                result.measures.put(.exit_code, code);
                if (code != 0) result.conditions.insert(.failed);
            },
            else => result.conditions.insert(.terminated),
        },
        .timed_out => result.conditions.insert(.timed_out),
        .stopped, .held_after_stop => result.conditions.insert(.stopped),
        .oversized => result.conditions.insert(.overflowed),
    }
    const lines = format.lines(text);
    if (lines > 0) result.measures.put(.lines, lines);
    if (details.maybe_cut != null) result.conditions.insert(.output_truncated);
    return result;
}

fn tailStart(text: []const u8, limits: *const Context.Bash) usize {
    if (text.len == 0) return 0;
    if (limits.lines_max == 0 or limits.bytes_max == 0) return text.len;

    var start = text.len -| limits.bytes_max;
    while (start < text.len and text[start] & 0xC0 == 0x80) start += 1;
    if (start > 0 and text[start - 1] != '\n') {
        if (std.mem.findScalarPos(u8, text, start, '\n')) |newline| {
            if (newline + 1 < text.len) start = newline + 1;
        }
    }

    var scan = text.len;
    if (text[scan - 1] == '\n') scan -= 1;
    var kept: usize = 0;
    while (scan > start) {
        const newline = std.mem.findScalarLast(u8, text[0..scan], '\n') orelse break;
        kept += 1;
        if (kept >= limits.lines_max) {
            if (newline + 1 > start) start = newline + 1;
            break;
        }
        scan = newline;
    }
    return start;
}

test "bash runs a command without a description and returns its output" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"command":"echo hello"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("hello\n", result.content);
}

test "bash marks its command and reports its timing and the bytes of its output as progress" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io },
        .sink = events.sink(),
    };
    const timeout_ms = 7 * std.time.ms_per_s;
    const started_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const result = try run(&context,
        \\{"description":"Run the test command",
        \\"command":"printf %s \"$DRINKY_BASH\"","timeout_seconds":7}
    );
    defer result.deinit(gpa);
    const ended_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectEqualStrings("1", result.content);
    try events.expectBash(&.{
        .output_bytes = &.{ 0, 1 },
        .started_ms_min = started_ms,
        .started_ms_max = ended_ms,
        .timeout_ms = timeout_ms,
    });
}

test "a stop for the user ends the command and names the stop after the output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{ .gpa = gpa, .host = .{ .io = io }, .sink = events.sink() };
    var future = try io.concurrent(testing.Events.runTool, .{
        &events,
        run,
        &context,
        "{\"description\":\"Run the test command\",\"command\":\"echo armed; exec sleep 600\"}",
    });
    events.waitFor(2) catch |err| {
        _ = try testing.cancelRun(&future);
        return err;
    };
    process.stopForUser(null);
    const result = try future.await(io);
    defer result.deinit(gpa);
    try testing.expectConditions(&result, &.{.stopped});
    const head = "armed\n\n\n[The user stopped the command after ";
    try std.testing.expect(std.mem.startsWith(u8, result.content, head));
    try std.testing.expect(std.mem.endsWith(u8, result.content, processes_stopped ++ "]"));
}

test "a cancel and a stop for the user also kill a process in another process group" {
    for ([_]EscapeStop{ .cancel, .stop_for_user }) |stop| try checkEscapeStop(stop);
}

const EscapeStop = enum { cancel, stop_for_user };

const escape_script =
    \\echo $PPID > group
    \\echo armed
    \\exec 3> fifo
    \\exec sleep 600
    \\
;

const escape_wait_ms = 5_000;

fn checkEscapeStop(stop: EscapeStop) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "script.sh", .data = escape_script });
    defer killEscapedGroup(io, &tmp);
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{ .gpa = gpa, .host = .{ .io = io }, .sink = events.sink() };
    const command = try gpa.print(
        "cd .zig-cache/tmp/{s} && mkfifo fifo && timeout 600 sh script.sh; echo done",
        .{tmp.sub_path},
    );
    defer gpa.free(command);
    const input = try std.json.Stringify.valueAlloc(gpa, .{
        .command = command,
        .description = "Run the test command",
    }, .{});
    defer gpa.free(input);
    var future = try io.concurrent(testing.Events.runTool, .{ &events, run, &context, input });
    const fifo = core.timeout.run(
        io,
        escape_wait_ms,
        openEscapeFifo,
        .{ &events, tmp.dir },
        closeEscapeFifo,
    ) catch |err| {
        _ = try testing.cancelRun(&future);
        return err;
    };
    defer fifo.close(io);
    switch (stop) {
        .cancel => try std.testing.expect(try testing.cancelRun(&future)),
        .stop_for_user => {
            process.stopForUser(null);
            const result = try future.await(io);
            defer result.deinit(gpa);
            try testing.expectConditions(&result, &.{.stopped});
        },
    }
    try core.timeout.run(io, escape_wait_ms, readToEnd, .{ io, fifo }, null);
}

fn openEscapeFifo(
    events: *testing.Events,
    dir: std.Io.Dir,
) (std.Io.File.OpenError || error{TestExpectedEvents})!std.Io.File {
    try events.waitFor(2);
    return dir.openFile(std.testing.io, "fifo", .{});
}

fn closeEscapeFifo(
    fifo: *const std.Io.File,
    _: *const std.meta.ArgsTuple(@TypeOf(openEscapeFifo)),
) void {
    fifo.close(std.testing.io);
}

fn readToEnd(io: std.Io, file: std.Io.File) std.Io.Reader.StreamRemainingError!void {
    var buffer: [16]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    _ = try reader.interface.discardRemaining();
}

fn killEscapedGroup(io: std.Io, tmp: *std.testing.TmpDir) void {
    var buffer: [64]u8 = undefined;
    const text = tmp.dir.readFile(io, "group", &buffer) catch return;
    if (text.len == buffer.len) return;
    const group = std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10) catch
        return;
    std.posix.kill(-group, .KILL) catch {};
}

test "bash preserves stdout and stderr order" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"description":"Run the test command",
        \\"command":"printf out1; printf err1 >&2; printf out2; printf err2 >&2"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("out1err1out2err2", result.content);
}

test "bash starts a command in a separate session" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"description":"Run the test command",
        \\"command":"/bin/sh -c 'kill -STOP $$' >/dev/null 2>&1 & echo $$ $!"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    var fields = std.mem.tokenizeAny(u8, result.content, " \n");
    const shell = try std.fmt.parseInt(std.posix.pid_t, fields.next().?, 10);
    const background = try std.fmt.parseInt(std.posix.pid_t, fields.next().?, 10);
    defer std.posix.kill(background, .KILL) catch {};
    try std.testing.expectEqual(shell, sessionOf(background));
}

fn sessionOf(process_id: std.posix.pid_t) std.posix.pid_t {
    return switch (builtin.os.tag) {
        .linux => @intCast(@as(isize, @bitCast(std.os.linux.getsid(process_id)))),
        else => libc.getsid(process_id),
    };
}

const libc = struct {
    extern "c" fn getsid(process_id: std.c.pid_t) std.c.pid_t;
};

test "a command inside an inherited sandbox starts no second sandbox" {
    if (!Sandbox.inherited()) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const sandbox: Sandbox = .{
        .directories = &.{"/nonexistent/drinky"},
        .files = &.{},
        .protected = &.{},
    };
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io, .sandbox = &sandbox },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"echo started"}
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("started\n", result.content);
}

test "a sandboxed command writes only to its sandbox, never to a protected file, and opens a pty" {
    if (!Sandbox.available or Sandbox.inherited()) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const inside_name = "in\"side(1).d";
    try tmp.dir.createDirPath(io, inside_name);
    try tmp.dir.createDirPath(io, "store");
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const inside = try std.Io.Dir.path.join(gpa, &.{ root, inside_name });
    defer gpa.free(inside);
    const store_file = try std.Io.Dir.path.join(gpa, &.{ root, "store", "auth.json" });
    defer gpa.free(store_file);
    var atomic = try tmp.dir.createFileAtomic(io, "store/auth.json", .{ .replace = true });
    defer atomic.deinit(io);
    const replacement_name = std.fmt.hex(atomic.file_basename_hex);
    var protected_path_buffer: [2][std.Io.Dir.max_path_bytes]u8 = undefined;
    const protected_paths = [_][]const u8{
        try std.mem.print(&protected_path_buffer[0], "{s}/sandbox.json", .{inside}),
        try std.mem.print(&protected_path_buffer[1], "{s}/absent.json", .{inside}),
    };
    try tmp.dir.writeFile(io, .{ .sub_path = inside_name ++ "/sandbox.json", .data = "kept" });

    const sandbox: Sandbox = .{
        .directories = &.{inside},
        .files = &.{store_file},
        .protected = &protected_paths,
    };
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io, .sandbox = &sandbox },
        .sink = testing.discard_sink,
    };
    const command = try gpa.print(
        "cd '{[root]s}' && : > '{[inside]s}/new' && : > store/auth.json && " ++
            ": > store/{[replacement]s} && echo allowed; " ++
            "{{ : > outside; }} 2>/dev/null || echo outside denied; " ++
            "{{ : > store/other; }} 2>/dev/null || echo sibling denied; " ++
            "{{ : > '{[inside]s}/sandbox.json'; }} 2>/dev/null || echo protected write denied; " ++
            "{{ : > '{[inside]s}/staged' && mv '{[inside]s}/staged' '{[inside]s}/sandbox.json'; " ++
            "}} 2>/dev/null || echo protected move denied; " ++
            "{{ rm -f '{[inside]s}/sandbox.json'; }} 2>/dev/null || " ++
            "echo protected remove denied; " ++
            "{{ : > '{[inside]s}/absent.json'; }} 2>/dev/null || echo protected create denied; " ++
            "{{ : > '{[inside]s}/ABSENT.json'; }} 2>/dev/null || echo protected case denied; " ++
            "{{ script -q /dev/null true; }} >/dev/null 2>&1 && echo pty opened",
        .{ .root = root, .inside = inside_name, .replacement = &replacement_name },
    );
    defer gpa.free(command);
    const result = try runWithTimeout(&context, command, Context.Bash.timeout_ms_max);
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings(
        "allowed\noutside denied\nsibling denied\nprotected write denied\n" ++
            "protected move denied\nprotected remove denied\nprotected create denied\n" ++
            "protected case denied\npty opened\n",
        result.content,
    );
    const kept = try tmp.dir.readFileAlloc(io, inside_name ++ "/sandbox.json", gpa, .limited(16));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("kept", kept);
    inline for (.{ "/absent.json", "/ABSENT.json" }) |name| try std.testing.expectError(
        error.FileNotFound,
        tmp.dir.access(io, inside_name ++ name, .{}),
    );
}

test "bash hands the environment of its host to the command" {
    const gpa = std.testing.allocator;
    const entries = [_:null]?[*:0]const u8{
        "PATH=/usr/local/bin:/bin:/usr/bin",
        "DRINKY_BASH_TEST=inherited",
    };
    const context: Context = .{
        .sink = testing.discard_sink,

        .gpa = gpa,
        .host = .{ .io = std.testing.io, .environ = .{ .block = .{ .slice = &entries } } },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"printf %s \"$DRINKY_BASH_TEST\""}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("inherited", result.content);
}

test "bash skips a directory with the executable name in PATH" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "bash", .default_dir);
    const path_entry = try gpa.printSentinel(
        "PATH=.zig-cache/tmp/{s}:/bin:/usr/bin",
        .{tmp.sub_path},
        0,
    );
    defer gpa.free(path_entry);
    const entries = [_:null]?[*:0]const u8{path_entry.ptr};
    const context: Context = .{
        .sink = testing.discard_sink,

        .gpa = gpa,
        .host = .{ .io = io, .environ = .{ .block = .{ .slice = &entries } } },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"printf ok"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("ok", result.content);
}

test "bash reports an executable search failure as a tool error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "bash", .default_dir);
    const path_entry = try gpa.printSentinel(
        "PATH=.zig-cache/tmp/{s}",
        .{tmp.sub_path},
        0,
    );
    defer gpa.free(path_entry);
    const entries = [_:null]?[*:0]const u8{path_entry.ptr};
    const context: Context = .{
        .sink = testing.discard_sink,

        .gpa = gpa,
        .host = .{ .io = io, .environ = .{ .block = .{ .slice = &entries } } },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"printf unreachable"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(u8, result.content, "error AccessDenied") != null);
    try std.testing.expect(std.mem.find(u8, result.content, "exit code") == null);
}

test "bash reports a non-zero exit as an error" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"echo boom; exit 3"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(u8, result.content, "boom") != null);
    try std.testing.expect(std.mem.find(u8, result.content, "code 3") != null);
    try testing.expectTimed(&result, &.{ .{ .exit_code, 3 }, .{ .lines, 1 } });
    try testing.expectConditions(&result, &.{.failed});
}

test "a command reads its standard input from an empty source" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"cat"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("(No output)", result.content);
}

test "bash reports empty successful output" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"true"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("(No output)", result.content);
    try testing.expectTimed(&result, &.{.{ .exit_code, 0 }});
    try testing.expectConditions(&result, &.{});
}

test "bash rejects a decoded zero byte before it runs the command or reports progress" {
    const gpa = std.testing.allocator;
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
        .sink = events.sink(),
    };
    const result = try run(&context,
        \\{"description":"Run the test command","command":"printf first\u0000; printf second"}
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("The command must not contain a zero byte.", result.content);
    try testing.expectConditions(&result, &.{.invalid_arguments});
    try std.testing.expectEqual(0, result.measures.count());
    try std.testing.expectEqual(0, events.recorded().len);
}

test "the timeout of a call comes from either source and takes the clamp" {
    const minimum = Context.Bash.timeout_ms_min;
    const maximum = Context.Bash.timeout_ms_max;
    const cases = [_]struct { timeout_seconds: ?u64, timeout_ms_configured: u64, expected: u64 }{
        .{ .timeout_seconds = 2, .timeout_ms_configured = 5_000, .expected = 2_000 },
        .{ .timeout_seconds = null, .timeout_ms_configured = 5_000, .expected = 5_000 },
        .{ .timeout_seconds = 0, .timeout_ms_configured = 5_000, .expected = minimum },
        .{ .timeout_seconds = null, .timeout_ms_configured = 0, .expected = minimum },
        .{
            .timeout_seconds = std.math.maxInt(u64),
            .timeout_ms_configured = 5_000,
            .expected = maximum,
        },
        .{
            .timeout_seconds = null,
            .timeout_ms_configured = std.math.maxInt(u64),
            .expected = maximum,
        },
    };
    for (cases) |case| try std.testing.expectEqual(case.expected, timeoutMs(&.{
        .timeout_seconds = case.timeout_seconds,
        .timeout_ms_configured = case.timeout_ms_configured,
    }));
}

test "render measures the whole output and marks a cut tail" {
    const gpa = std.testing.allocator;
    {
        const result = try render(gpa, "a\nb\nc\n", .{ .completed = .{ .exited = 0 } }, &.{
            .elapsed_ms = 1_500,
            .maybe_cut = .{ .omitted_index_last = 1, .spill = .none },
        });
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(?u64, 1_500), result.measures.get(.duration_ms));
        try testing.expectMeasures(&result, &.{ .{ .exit_code, 0 }, .{ .lines, 3 } });
        try testing.expectConditions(&result, &.{.output_truncated});
    }
    {
        const result = try render(gpa, "abcdef\n", .{ .completed = .{ .exited = 0 } }, &.{
            .elapsed_ms = 0,
            .maybe_cut = .{ .omitted_index_last = 2, .spill = .none },
        });
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(?u64, 0), result.measures.get(.duration_ms));
        try testing.expectMeasures(&result, &.{ .{ .exit_code, 0 }, .{ .lines, 1 } });
        try testing.expectConditions(&result, &.{.output_truncated});
    }
    {
        const result = try render(gpa, "", .{ .completed = .{ .signal = .KILL } }, &.{
            .elapsed_ms = 10,
            .maybe_cut = null,
        });
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings(
            "[The command stopped before it completed.]",
            result.content,
        );
        try std.testing.expectEqual(@as(?u64, 10), result.measures.get(.duration_ms));
        try testing.expectMeasures(&result, &.{});
        try testing.expectConditions(&result, &.{.terminated});
    }
}

const test_timeout_ms = 200;

const OutputClock = struct {
    threaded: std.Io.Threaded,
    backend: *const std.Io.VTable,
    vtable: std.Io.VTable,
    mutex: std.Io.Mutex,
    marker: []const u8,
    fire_at: FireAt,
    seen: [seen_bytes_max]u8,
    seen_len: usize,
    marker_handle: ?std.posix.fd_t,
    fired: std.Io.Event,
    canceled: std.atomic.Value(bool),
    sleeps: [sleeps_max]u64,
    sleep_count: usize,

    const seen_bytes_max = 256;
    const sleeps_max = 4;

    const FireAt = enum { marker, end_after_marker, stop_at_marker };

    fn init(
        self: *OutputClock,
        gpa: std.mem.Allocator,
        options: *const struct { marker: []const u8, fire_at: FireAt = .marker },
    ) void {
        self.threaded = .init(gpa, .{});
        self.backend = self.threaded.io().vtable;
        self.vtable = self.backend.*;
        self.vtable.sleep = sleep;
        self.vtable.operate = operate;
        self.mutex = .init;
        self.marker = options.marker;
        self.fire_at = options.fire_at;
        self.seen_len = 0;
        self.marker_handle = null;
        self.fired = .unset;
        self.canceled = .init(false);
        self.sleep_count = 0;
    }

    fn deinit(self: *OutputClock) void {
        self.threaded.deinit();
    }

    fn io(self: *OutputClock) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.vtable };
    }

    fn slept(self: *const OutputClock) []const u64 {
        return self.sleeps[0..@min(self.sleep_count, sleeps_max)];
    }

    fn of(userdata: ?*anyopaque) *OutputClock {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        return @fieldParentPtr("threaded", threaded);
    }

    fn backendIo(self: *OutputClock) std.Io {
        return .{ .userdata = &self.threaded, .vtable = self.backend };
    }

    fn sleep(userdata: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        const self = of(userdata);
        const milliseconds: u64 = switch (timeout) {
            .duration => |duration| @intCast(duration.raw.toMilliseconds()),
            .none, .deadline => 0,
        };
        if (self.sleep_count < sleeps_max) self.sleeps[self.sleep_count] = milliseconds;
        self.sleep_count += 1;
        return self.fired.wait(self.backendIo());
    }

    fn operate(
        userdata: ?*anyopaque,
        operation: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        const self = of(userdata);
        if (operation == .file_read_streaming and self.holds(&operation.file_read_streaming)) {
            try self.hold();
        }
        const result = try self.backend.operate(userdata, operation);
        if (operation == .file_read_streaming) {
            self.watch(&operation.file_read_streaming, result.file_read_streaming);
        }
        return result;
    }

    fn holds(self: *OutputClock, read: *const std.Io.Operation.FileReadStreaming) bool {
        self.mutex.lockUncancelable(self.backendIo());
        defer self.mutex.unlock(self.backendIo());
        return self.fire_at == .stop_at_marker and self.marker_handle == read.file.handle;
    }

    fn hold(self: *OutputClock) std.Io.Cancelable!void {
        var never: std.Io.Event = .unset;
        never.wait(self.backendIo()) catch |err| {
            self.canceled.store(true, .release);
            return err;
        };
        unreachable;
    }

    fn watch(
        self: *OutputClock,
        read: *const std.Io.Operation.FileReadStreaming,
        result: std.Io.Operation.FileReadStreaming.Result,
    ) void {
        self.mutex.lockUncancelable(self.backendIo());
        defer self.mutex.unlock(self.backendIo());
        const count = result catch |err| {
            const at_end = err == error.EndOfStream and self.fire_at == .end_after_marker;
            if (at_end and self.marker_handle == read.file.handle) self.fired.set(self.backendIo());
            return;
        };
        var remaining = count;
        for (read.data) |chunk| {
            const taken = @min(chunk.len, remaining, seen_bytes_max - self.seen_len);
            @memcpy(self.seen[self.seen_len..][0..taken], chunk[0..taken]);
            self.seen_len += taken;
            remaining -= @min(chunk.len, remaining);
        }
        if (self.marker_handle != null) return;
        if (std.mem.find(u8, self.seen[0..self.seen_len], self.marker) == null) return;
        self.marker_handle = read.file.handle;
        switch (self.fire_at) {
            .marker => self.fired.set(self.backendIo()),
            .end_after_marker => {},
            .stop_at_marker => {
                process.stopForUser(null);
                self.fired.set(self.backendIo());
            },
        }
    }
};

test "a timed-out command keeps its output and states the stop" {
    const gpa = std.testing.allocator;
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "started\n" });
    defer clock.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = clock.io() },
    };
    const result = try runWithTimeout(&context, "echo started; sleep 5", test_timeout_ms);
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expectEqualStrings(
        "started\n\n\n[The command timed out after 200ms. " ++
            "Drinky stopped every process that it found in the process tree of the command.]",
        result.content,
    );
    try testing.expectTimed(&result, &.{.{ .lines, 1 }});
    try testing.expectConditions(&result, &.{.timed_out});
    try std.testing.expectEqualSlices(u64, &.{test_timeout_ms}, clock.slept());
}

test "a stop for the user stays the stop when the time limit ends the wait for the output" {
    const gpa = std.testing.allocator;
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "armed\n", .fire_at = .stop_at_marker });
    defer clock.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = clock.io() },
    };
    const result = try runWithTimeout(&context, "echo armed; exec sleep 600", test_timeout_ms);
    defer result.deinit(gpa);
    try std.testing.expect(clock.canceled.load(.acquire));
    try testing.expectConditions(&result, &.{.stopped});
    try std.testing.expectEqualStrings(
        "armed\n\n\n[The user stopped the command. " ++
            "A process kept the output open until the time limit of 200ms. " ++
            processes_stopped ++ "]",
        result.content,
    );
}

test "bash timeout is absolute while output arrives" {
    try core.timeout.run(std.testing.io, escape_wait_ms, checkOutputTimeout, .{.shell}, null);
}

test "bash timeout reaps a command after output closes" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const command = try gpa.print(
        "echo $$ > .zig-cache/tmp/{s}/pid; echo closing; exec 1>&- 2>&-; sleep 5",
        .{tmp.sub_path},
    );
    defer gpa.free(command);
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "closing\n", .fire_at = .end_after_marker });
    defer clock.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = clock.io() },
    };
    const result = try runWithTimeout(&context, command, test_timeout_ms);
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(u8, result.content, "timed out after 200ms") != null);

    const process_id = try readProcessId(gpa, std.testing.io, &tmp);
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    const wait_result = std.posix.system.waitpid(process_id, &status, std.posix.W.NOHANG);
    try std.testing.expectEqual(std.posix.E.CHILD, std.posix.errno(wait_result));
}

test "bash timeout kills descendant processes" {
    try core.timeout.run(std.testing.io, escape_wait_ms, checkOutputTimeout, .{.descendant}, null);
}

const TimeoutTestError = Context.Error || std.Io.ConcurrentError || std.Io.File.OpenError ||
    std.Io.Reader.ShortError || error{
    TestExpectedEvents,
    TestExpectedEqual,
    TestUnexpectedResult,
};

fn checkOutputTimeout(writer: enum { shell, descendant }) TimeoutTestError!void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ticks = "echo tick; exec 3>fifo <gate || exit 1; printf x >&3 || exit 1; " ++
        "echo tick; read -r release";
    const command = try gpa.print("cd .zig-cache/tmp/{s} && mkfifo fifo gate || exit 1; {s}", .{
        tmp.sub_path,
        switch (writer) {
            .shell => ticks,
            .descendant => "(trap '' HUP; " ++ ticks ++ ") & wait",
        },
    });
    defer gpa.free(command);
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "tick\ntick\n" });
    defer clock.deinit();
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{ .gpa = gpa, .host = .{ .io = clock.io() }, .sink = events.sink() };
    var future = try io.concurrent(testing.Events.runTool, .{
        &events, runTimedCommand, &context, command,
    });
    const fifo, const gate = openTimeoutPipes(&events, tmp.dir) catch |err| {
        _ = try testing.cancelRun(&future);
        return err;
    };
    defer fifo.close(io);
    defer gate.close(io);
    const result = try future.await(io);
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try testing.expectConditions(&result, &.{.timed_out});
    try std.testing.expectEqualStrings(
        "tick\ntick\n\n\n[The command timed out after 200ms. " ++ processes_stopped ++ "]",
        result.content,
    );
    try std.testing.expectEqualSlices(u64, &.{test_timeout_ms}, clock.slept());
    var reader = fifo.readerStreaming(io, &.{});
    try std.testing.expectEqual(1, try reader.interface.discardRemaining());
}

fn runTimedCommand(context: *const Context, command: []const u8) Context.Error!core.Tool.Output {
    return runWithTimeout(context, command, test_timeout_ms);
}

fn openTimeoutPipes(events: *testing.Events, dir: std.Io.Dir) ![2]std.Io.File {
    const io = std.testing.io;
    try events.waitFor(2);
    const anchor = try dir.openFile(io, "fifo", .{ .mode = .read_write });
    defer anchor.close(io);
    const fifo = try dir.openFile(io, "fifo", .{});
    errdefer fifo.close(io);
    return .{ fifo, try dir.openFile(io, "gate", .{ .mode = .read_write }) };
}

fn readProcessId(gpa: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !std.posix.pid_t {
    const text = try tmp.dir.readFileAlloc(io, "pid", gpa, .limited(64));
    defer gpa.free(text);
    return std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
}

test "an oversized command keeps its output tail and states the stop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var command_buffer: [160]u8 = undefined;
    const input = try std.mem.print(
        &command_buffer,
        "{{\"description\":\"Run the test command\"," ++
            "\"command\":\"echo marker; yes x | head -c {d}\"}}",
        .{capture_bytes_max + (1 << 20)},
    );
    const result = try runSpillTest(io, root, &.{ .input = input, .limits = .{} });
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(
        u8,
        result.content,
        "[The command produced more than 8 MiB of output. " ++
            "Drinky stopped every process that it found in the process tree of the command.]",
    ) != null);
    try std.testing.expect(std.mem.find(u8, result.content, "Drinky omitted") != null);
    try std.testing.expect(
        std.mem.find(u8, result.content, "Drinky saved the full sanitized output to ") != null,
    );
    try std.testing.expect(result.measures.get(.duration_ms) != null);
    try std.testing.expect(result.measures.get(.lines) != null);
    try std.testing.expectEqual(@as(?u64, null), result.measures.get(.exit_code));
    try testing.expectConditions(&result, &.{ .overflowed, .output_truncated });
}

test "bash saves the full sanitized output of a cut command and names the path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const result = try runSpillTest(io, root, &.{
        .input =
        \\{"description":"Run the test command",
        \\"command":"printf '\\033[31m1\\033[0m\\n2\\r\\n3\\n'"}
        ,
        .limits = spill_command.limits,
    });
    defer result.deinit(gpa);
    try testing.expectConditions(&result, &.{.output_truncated});
    const path = try reportedSpillPath(result.content);
    try std.testing.expectEqualStrings(root, std.Io.Dir.path.dirname(path).?);
    const name = std.Io.Dir.path.basename(path);
    const saved = try tmp.dir.readFileAlloc(io, name, gpa, .limited(64));
    defer gpa.free(saved);
    try std.testing.expectEqualStrings("1\n2\n3\n", saved);
    const stat = try tmp.dir.statFile(io, name, .{});
    try std.testing.expectEqual(
        @as(std.posix.mode_t, 0o600),
        stat.permissions.toMode() & 0o777,
    );
}

test "bash names no spill path when the spill directory is missing" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const absent = try std.Io.Dir.path.join(gpa, &.{ root, "absent" });
    defer gpa.free(absent);
    const result = try runSpillTest(io, absent, &spill_command);
    defer result.deinit(gpa);
    try std.testing.expect(std.mem.find(u8, result.content, "Drinky saved") == null);
    try testing.expectConditions(&result, &.{.output_truncated});
}

test "a cancel during the spill write ends the call as canceled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const cancel: testing.CancelIo = .init(.file_write);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    try std.testing.expectError(error.Canceled, runSpillTest(cancel.io(), root, &spill_command));
    var iterator = tmp.dir.iterate();
    try std.testing.expect(try iterator.next(io) == null);
}

test "bash saves a spill in /tmp when TMPDIR is relative" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var directory_buffer: [128]u8 = undefined;
    const directory = try std.fmt.bufPrint(
        &directory_buffer,
        ".zig-cache/tmp/{s}",
        .{tmp.sub_path},
    );
    const result = try runSpillTest(io, directory, &spill_command);
    defer result.deinit(std.testing.allocator);
    const path = try reportedSpillPath(result.content);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    try std.testing.expectEqualStrings("/tmp", std.Io.Dir.path.dirname(path).?);
}

test "a cancel during spill cleanup ends the call and removes the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var cleanup: SpillCleanupIo = .{ .threaded = .init(gpa, .{}) };
    defer cleanup.threaded.deinit();
    if (runSpillTest(cleanup.io(), root, &spill_command)) |result| {
        result.deinit(gpa);
        return error.TestExpectedCancel;
    } else |err| try std.testing.expectEqual(error.Canceled, err);
    var iterator = tmp.dir.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try iterator.next(io));
}

test "a stalled spill returns the output tail without a path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var stall: testing.StallIo = undefined;
    stall.init(gpa, .write);
    defer stall.deinit();
    const result = try runSpillTest(stall.io(), root, &spill_command);
    defer result.deinit(gpa);
    try std.testing.expect(stall.canceled.load(.acquire));
    try testing.expectConditions(&result, &.{.output_truncated});
    try std.testing.expect(std.mem.endsWith(u8, result.content, "2\n3\n"));
    try std.testing.expect(std.mem.find(u8, result.content, "Drinky saved") == null);
    var iterator = tmp.dir.iterate();
    try std.testing.expect(try iterator.next(io) == null);
}

test "spill creation releases allocations when an allocation fails" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const entry = try gpa.printSentinel("TMPDIR={s}", .{root}, 0);
    defer gpa.free(entry);
    const entries = [_:null]?[*:0]const u8{entry};
    const environ: std.process.Environ = .{ .block = .{ .slice = &entries } };
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkSpillAllocations,
        .{environ},
    );
    var iterator = tmp.dir.iterate();
    try std.testing.expect(try iterator.next(std.testing.io) == null);
}

fn checkSpillAllocations(gpa: std.mem.Allocator, environ: std.process.Environ) !void {
    const io = std.testing.io;
    const path = (try writeSpill(gpa, io, environ, "text\n")) orelse
        return error.TestExpectedSpill;
    defer gpa.free(path);
    try std.Io.Dir.deleteFileAbsolute(io, path);
}

const SpillTestCommand = struct {
    input: []const u8,
    limits: Context.Bash,
};

const spill_command: SpillTestCommand = .{
    .input =
    \\{"description":"Run the test command","command":"seq 3"}
    ,
    .limits = .{ .lines_max = 2 },
};

fn runSpillTest(
    io: std.Io,
    directory: []const u8,
    command: *const SpillTestCommand,
) !core.Tool.Output {
    const gpa = std.testing.allocator;
    const entry = try gpa.printSentinel("TMPDIR={s}", .{directory}, 0);
    defer gpa.free(entry);
    const entries = [_:null]?[*:0]const u8{entry};
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{
            .io = io,
            .environ = .{ .block = .{ .slice = &entries } },
            .bash = command.limits,
        },
    };
    return run(&context, command.input);
}

fn reportedSpillPath(content: []const u8) ![]const u8 {
    const marker = "Drinky saved the full sanitized output to ";
    const start = std.mem.find(u8, content, marker) orelse return error.TestUnexpectedResult;
    const suffix = content[start + marker.len ..];
    const end = std.mem.find(u8, suffix, ".]") orelse return error.TestUnexpectedResult;
    return suffix[0..end];
}

const SpillCleanupIo = struct {
    threaded: std.Io.Threaded,
    vtable: std.Io.VTable = undefined,
    cancel_delete: bool = true,

    fn io(self: *SpillCleanupIo) std.Io {
        const backend = self.threaded.io();
        self.vtable = backend.vtable.*;
        self.vtable.operate = operate;
        self.vtable.dirDeleteFile = deleteFile;
        return .{ .userdata = backend.userdata, .vtable = &self.vtable };
    }

    fn operate(
        userdata: ?*anyopaque,
        operation: std.Io.Operation,
    ) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation == .file_write_streaming) {
            return .{ .file_write_streaming = error.NoSpaceLeft };
        }
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        return threaded.io().vtable.operate(userdata, operation);
    }

    fn deleteFile(
        userdata: ?*anyopaque,
        dir: std.Io.Dir,
        path: []const u8,
    ) std.Io.Dir.DeleteFileError!void {
        const threaded: *std.Io.Threaded = @ptrCast(@alignCast(userdata));
        const self: *SpillCleanupIo = @fieldParentPtr("threaded", threaded);
        if (self.cancel_delete) {
            self.cancel_delete = false;
            return error.Canceled;
        }
        return threaded.io().vtable.dirDeleteFile(userdata, dir, path);
    }
};

test "tailStart keeps the last lines within the line budget" {
    const text = "a\nb\nc\nd\n";
    const two_lines: Context.Bash = .{ .lines_max = 2 };
    const ten_lines: Context.Bash = .{ .lines_max = 10 };
    try std.testing.expectEqual(@as(usize, 4), tailStart(text, &two_lines));
    try std.testing.expectEqual(@as(usize, 0), tailStart(text, &ten_lines));
    try std.testing.expectEqualStrings("c\nd\n", text[tailStart(text, &two_lines)..]);
}

test "tailStart keeps the last lines within the byte budget" {
    const text = "aaaa\nbbbb\ncccc\n";
    const limits: Context.Bash = .{ .lines_max = 1000, .bytes_max = 6 };
    try std.testing.expectEqualStrings("cccc\n", text[tailStart(text, &limits)..]);
}

test "tailStart preserves a trailing line that exactly fits" {
    const text = "aaaa\nbbbb\ncccc\n";
    const limits: Context.Bash = .{ .lines_max = 1000, .bytes_max = 5 };
    try std.testing.expectEqualStrings("cccc\n", text[tailStart(text, &limits)..]);
}

test "tailStart cuts a newline-terminated oversized line" {
    const text = "abcdef\n";
    const limits: Context.Bash = .{ .lines_max = 1000, .bytes_max = 4 };
    try std.testing.expectEqualStrings("def\n", text[tailStart(text, &limits)..]);
}

test "tailStart cuts a lone oversized line on a codepoint boundary" {
    const text = "\u{00e9}\u{00e9}\u{00e9}\u{00e9}";
    const limits: Context.Bash = .{ .lines_max = 1000, .bytes_max = 3 };
    const start = tailStart(text, &limits);
    try std.testing.expect(start % 2 == 0);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text[start..]));
}

test "tailStart honors zero output limits" {
    const text = "a\nb\n";
    const no_lines: Context.Bash = .{ .lines_max = 0 };
    const no_bytes: Context.Bash = .{ .bytes_max = 0 };
    try std.testing.expectEqual(text.len, tailStart(text, &no_lines));
    try std.testing.expectEqual(text.len, tailStart(text, &no_bytes));
}
