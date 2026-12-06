const std = @import("std");
const builtin = @import("builtin");

const core = @import("core");

const Context = @import("Context.zig");
const format = @import("format.zig");
const output = @import("output.zig");
const parse = @import("parse.zig");
const process = @import("process.zig");
const Sandbox = @import("Sandbox.zig");
const testing = @import("testing.zig");

const capture_bytes_max = 8 << 20;

const read_buffer_bytes = 64 * 1024;

const progress_interval_ms = 200;

const processes_stopped =
    "Drinky stopped every process that it found in the process tree of the command.";

pub const marker_variable = "DRINKY_BASH";

pub const spec: core.Tool = .{
    .name = "bash",
    .description = "Run a bash command in the working directory and return its combined " ++
        "stdout and stderr. Drinky keeps a bounded tail of the output. The output states a " ++
        "non-zero exit code. A command that times out or writes too much output still returns " ++
        "the tail of its output. Give an optional timeout in seconds. The default comes from " ++
        "the config file. " ++
        "A command runs without a terminal, so an interactive prompt fails. " ++
        "Drinky has no web tool, so a network request also runs through this tool. " ++
        "Use the find and grep tools for normal file discovery and literal content searches. " ++
        "They skip noise directories and save time. Use this tool when they cannot express " ++
        "the search. Keep a recursive search narrow.",
    .parameters = &.{
        .{
            .name = "command",
            .type = .string,
            .required = true,
            .description = "The bash command line to run",
        },
        .{
            .name = "timeout_seconds",
            .type = .integer,
            .description = std.fmt.comptimePrint(
                "Seconds before Drinky stops the command (default: the configured limit). " ++
                    "Drinky holds the value from {d} to {d}.",
                .{
                    @divExact(Context.Bash.timeout_ms_min, std.time.ms_per_s),
                    @divExact(Context.Bash.timeout_ms_max, std.time.ms_per_s),
                },
            ),
        },
    },
    .mutates = true,
};

const Input = struct {
    command: []const u8,
    timeout_seconds: ?u64 = null,
};

comptime {
    parse.check(Input, spec.parameters);
}

const Stop = union(enum) {
    completed: std.process.Child.Term,
    timed_out: u64,
    oversized,
};

pub fn run(context: *const Context, input_json: []const u8) Context.Error!core.Tool.Output {
    const parsed = try parse.input(Input, context.gpa, input_json);
    defer parsed.deinit();
    return runWithTimeout(context, parsed.value.command, timeoutMs(&.{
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
    const collected =
        core.timeout.run(io, timeout_ms, collect, .{ context, command, &captured }, null);
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started_ms;
    const stop: Stop = if (collected) |term| .{ .completed = term } else |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => .{ .timed_out = timeout_ms },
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
    return render(gpa, text, limits, stop, elapsed_ms);
}

const CollectError = process.SpawnError || std.process.Child.WaitError ||
    std.Io.Threaded.PipeError || std.Io.File.OpenError ||
    error{ StreamTooLong, ReadFailed };

fn collect(
    context: *const Context,
    command: []const u8,
    captured: *std.Io.Writer.Allocating,
) CollectError!std.process.Child.Term {
    const io = context.host.io;
    const output_files = try process.pipe();
    var pipe_owned = true;
    defer if (pipe_owned) std.Io.File.closeMany(io, &output_files);
    var tracked = try spawnCommand(context, command, output_files[1]);
    defer tracked.release();
    output_files[1].close(io);
    defer output_files[0].close(io);
    pipe_owned = false;
    var reaped = false;
    defer if (!reaped) tracked.stop(io);

    var progress: OutputProgress = .{ .context = context };
    var read_buffer: [read_buffer_bytes]u8 = undefined;
    var reader = std.Io.File.Reader.initStreaming(output_files[0], io, &read_buffer);
    while (captured.written().len <= capture_bytes_max) {
        const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                const term = try tracked.wait(io);
                reaped = true;
                return term;
            },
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
    sent_ms: ?i64 = null,

    fn report(self: *OutputProgress, bytes: usize) void {
        const io = self.context.host.io;
        const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (self.sent_ms) |sent_ms| {
            if (now_ms - sent_ms < progress_interval_ms) return;
        }
        self.sent_ms = now_ms;
        self.context.sink.emit(io, &.{ .progress = .{ .output_bytes = bytes } });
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
    limits: *const Context.Bash,
    stop: Stop,
    elapsed_ms: i64,
) !core.Tool.Output {
    const failed = switch (stop) {
        .completed => |term| switch (term) {
            .exited => |code| code != 0,
            else => true,
        },
        .timed_out, .oversized => true,
    };
    const start = tailStart(text, limits);
    const window = text[start..];

    var result_writer: std.Io.Writer.Allocating = .init(gpa);
    errdefer result_writer.deinit();
    if (start > 0) {
        if (text[start - 1] == '\n') {
            try result_writer.writer.print(
                "[Drinky omitted earlier output. Drinky shows the last {d} of {d} lines.]\n",
                .{ format.lines(window), format.lines(text) },
            );
        } else {
            try result_writer.writer.print(
                "[Drinky omitted earlier output. Drinky shows the last {d} byte{s}.]\n",
                .{ window.len, core.text.pluralSuffix(window.len) },
            );
        }
    }
    try result_writer.writer.writeAll(window);
    if (window.len == 0 and start == 0 and !failed)
        try result_writer.writer.writeAll("(No output)");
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
            .oversized => try result_writer.writer.print(
                "[The command produced more than {d} MiB of output. {s}]",
                .{ capture_bytes_max >> 20, processes_stopped },
            ),
        }
    }
    var result: core.Tool.Output = .{ .content = try result_writer.toOwnedSlice() };
    result.measures.put(.duration_ms, @intCast(@max(elapsed_ms, 0)));
    switch (stop) {
        .completed => |term| switch (term) {
            .exited => |code| {
                result.measures.put(.exit_code, code);
                if (code != 0) result.conditions.insert(.failed);
            },
            else => result.conditions.insert(.terminated),
        },
        .timed_out => result.conditions.insert(.timed_out),
        .oversized => result.conditions.insert(.overflowed),
    }
    const lines = format.lines(text);
    if (lines > 0) result.measures.put(.lines, lines);
    if (start > 0) result.conditions.insert(.output_truncated);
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

test "bash runs a command and returns its output" {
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

test "bash marks its command and reports the bytes of its output as progress" {
    const gpa = std.testing.allocator;
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
        .sink = events.sink(),
    };
    const result = try run(&context,
        \\{"command":"printf %s \"$DRINKY_BASH\""}
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("1", result.content);
    try events.expectOutputBytes(&.{1});
}

test "a cancel and a stop of the commands also kill a process in another process group" {
    for ([_]EscapeStop{ .cancel, .stop_commands }) |stop| try checkEscapeStop(stop);
}

const EscapeStop = enum { cancel, stop_commands };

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
    defer killEscapedGroup(gpa, io, &tmp);
    var events: testing.Events = .{};
    defer events.deinit();
    const context: Context = .{ .gpa = gpa, .host = .{ .io = io }, .sink = events.sink() };
    const command = try gpa.print(
        "cd .zig-cache/tmp/{s} && mkfifo fifo && timeout 600 sh script.sh; echo done",
        .{tmp.sub_path},
    );
    defer gpa.free(command);
    const input = try std.json.Stringify.valueAlloc(gpa, .{ .command = command }, .{});
    defer gpa.free(input);
    var future = try io.concurrent(testing.Events.runTool, .{ &events, run, &context, input });
    var joined = false;
    defer if (!joined) {
        const result = future.cancel(io) catch null;
        if (result) |output_value| output_value.deinit(gpa);
    };
    try events.waitFor(1);
    var fifo = try tmp.dir.openFile(io, "fifo", .{});
    defer fifo.close(io);
    switch (stop) {
        .cancel => {
            const result = future.cancel(io);
            joined = true;
            try std.testing.expectError(error.Canceled, result);
        },
        .stop_commands => {
            process.stopCommands();
            const result = try future.await(io);
            joined = true;
            defer result.deinit(gpa);
            try testing.expectConditions(&result, &.{.terminated});
        },
    }
    try core.timeout.run(io, escape_wait_ms, readToEnd, .{ io, fifo }, null);
}

fn readToEnd(io: std.Io, file: std.Io.File) std.Io.Reader.StreamRemainingError!void {
    var buffer: [16]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    _ = try reader.interface.discardRemaining();
}

fn killEscapedGroup(gpa: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) void {
    const text = tmp.dir.readFileAlloc(io, "group", gpa, .limited(64)) catch return;
    defer gpa.free(text);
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
        \\{"command":"printf out1; printf err1 >&2; printf out2; printf err2 >&2"}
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
        \\{"command":"/bin/sh -c 'kill -STOP $$' >/dev/null 2>&1 & echo $$ $!"}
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
        \\{"command":"echo started"}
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
        \\{"command":"printf %s \"$DRINKY_BASH_TEST\""}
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
        \\{"command":"printf ok"}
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
        \\{"command":"printf unreachable"}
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
        \\{"command":"echo boom; exit 3"}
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
        \\{"command":"cat"}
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
        \\{"command":"true"}
    );
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("(No output)", result.content);
    try testing.expectTimed(&result, &.{.{ .exit_code, 0 }});
    try testing.expectConditions(&result, &.{});
}

test "bash rejects invalid input" {
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = std.testing.allocator,
        .host = .{ .io = std.testing.io },
    };
    try std.testing.expectError(error.InvalidArguments, run(&context, "{}"));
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
        const limits: Context.Bash = .{ .lines_max = 2 };
        const result =
            try render(gpa, "a\nb\nc\n", &limits, .{ .completed = .{ .exited = 0 } }, 1_500);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(?u64, 1_500), result.measures.get(.duration_ms));
        try testing.expectMeasures(&result, &.{ .{ .exit_code, 0 }, .{ .lines, 3 } });
        try testing.expectConditions(&result, &.{.output_truncated});
    }
    {
        const limits: Context.Bash = .{ .lines_max = 1000, .bytes_max = 4 };
        const result =
            try render(gpa, "abcdef\n", &limits, .{ .completed = .{ .exited = 0 } }, 0);
        defer result.deinit(gpa);
        try std.testing.expectEqual(@as(?u64, 0), result.measures.get(.duration_ms));
        try testing.expectMeasures(&result, &.{ .{ .exit_code, 0 }, .{ .lines, 1 } });
        try testing.expectConditions(&result, &.{.output_truncated});
    }
    {
        const limits: Context.Bash = .{};
        const result = try render(gpa, "", &limits, .{ .completed = .{ .signal = .KILL } }, 10);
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
    sleeps: [sleeps_max]u64,
    sleep_count: usize,

    const seen_bytes_max = 256;
    const sleeps_max = 4;

    const FireAt = enum { marker, end_after_marker };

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
        const result = try self.backend.operate(userdata, operation);
        if (operation == .file_read_streaming) {
            self.watch(&operation.file_read_streaming, result.file_read_streaming);
        }
        return result;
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
        if (self.fire_at == .marker) self.fired.set(self.backendIo());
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

test "bash timeout is absolute while output arrives" {
    const gpa = std.testing.allocator;
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "tick\n" });
    defer clock.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = clock.io() },
    };
    const result = try runWithTimeout(
        &context,
        "while true; do echo tick; sleep 0.01; done",
        test_timeout_ms,
    );
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(u8, result.content, "timed out after 200ms") != null);
    try std.testing.expectEqualSlices(u64, &.{test_timeout_ms}, clock.slept());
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
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const command = try gpa.print(
        "sleep 5 & echo $! > .zig-cache/tmp/{s}/pid; echo started; wait",
        .{tmp.sub_path},
    );
    defer gpa.free(command);
    var clock: OutputClock = undefined;
    clock.init(gpa, &.{ .marker = "started\n" });
    defer clock.deinit();
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = clock.io() },
    };
    const result = try runWithTimeout(&context, command, test_timeout_ms);
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());

    const process_id = try readProcessId(gpa, io, &tmp);
    var gone = false;
    for (0..200) |_| {
        std.posix.kill(process_id, @fromBackingInt(0)) catch |err| switch (err) {
            error.ProcessNotFound => {
                gone = true;
                break;
            },
            else => return err,
        };
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(gone);
}

fn readProcessId(gpa: std.mem.Allocator, io: std.Io, tmp: *std.testing.TmpDir) !std.posix.pid_t {
    const text = try tmp.dir.readFileAlloc(io, "pid", gpa, .limited(64));
    defer gpa.free(text);
    return std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10);
}

test "an oversized command keeps its output tail and states the stop" {
    const gpa = std.testing.allocator;
    const context: Context = .{
        .sink = testing.discard_sink,
        .gpa = gpa,
        .host = .{ .io = std.testing.io },
    };
    var command_buffer: [160]u8 = undefined;
    const input = try std.mem.print(
        &command_buffer,
        "{{\"command\":\"echo marker; yes x | head -c {d}\"}}",
        .{capture_bytes_max + (1 << 20)},
    );
    const result = try run(&context, input);
    defer result.deinit(gpa);
    try std.testing.expect(result.hasFailure());
    try std.testing.expect(std.mem.find(
        u8,
        result.content,
        "[The command produced more than 8 MiB of output. " ++
            "Drinky stopped every process that it found in the process tree of the command.]",
    ) != null);
    try std.testing.expect(std.mem.find(u8, result.content, "Drinky omitted") != null);
    try std.testing.expect(result.measures.get(.duration_ms) != null);
    try std.testing.expect(result.measures.get(.lines) != null);
    try std.testing.expectEqual(@as(?u64, null), result.measures.get(.exit_code));
    try testing.expectConditions(&result, &.{ .overflowed, .output_truncated });
}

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
