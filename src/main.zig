const std = @import("std");
const builtin = @import("builtin");
const application = @import("application");

const terminal = @import("terminal");

const App = @import("App.zig");
const command_line = @import("command_line.zig");
const headless = @import("headless.zig");
const Herdr = @import("Herdr.zig");
const mcp = @import("mcp/root.zig");
const program_resume = @import("program_resume.zig");

const failure_exit_code = 1;

const caught_signals = [_]std.posix.SIG{ .TERM, .HUP };

const TerminalStart = struct {
    directories: application.Directories,
    environment: *const std.process.Environ.Map,
    resume_path: ?[]const u8,
};

pub const panic = std.debug.FullPanic(restoreAndPanic);

pub fn main(init: std.process.Init) !void {
    run(&init) catch |err| switch (err) {
        error.OutOfMemory => application.support.outOfMemory(),
        else => return err,
    };
}

fn run(init: *const std.process.Init) !void {
    catchSignals();
    const gpa = init.gpa;
    const io = init.io;
    const home = init.environ_map.get("HOME") orelse return error.NoHomeDir;
    const cwd = try workingDirectory(gpa, io);
    defer gpa.free(cwd);

    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const parsed = command_line.parse(arguments[@min(1, arguments.len)..]);
    const directories: application.Directories = .{
        .working_directory = cwd,
        .home = home,
    };
    var environment = try init.environ_map.clone(gpa);
    defer environment.deinit();
    _ = environment.swapRemove(program_resume.token_variable);
    switch (parsed) {
        .terminal => |*options| return runTerminal(init, &.{
            .directories = directories,
            .environment = &environment,
            .resume_path = options.resume_path,
        }),
        .mcp => return runGateway(init, home),
        .models, .run, .refused => {},
    }

    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const options: headless.Options = .{
        .directories = directories,
        .environment = &environment,
        .stdout = &stdout.interface,
        .stderr = &stderr.interface,
    };
    const succeeded = switch (parsed) {
        .terminal, .mcp => unreachable,
        .models => try headless.models(gpa, io, &options),
        .run => |request| run: {
            catchStopSignal();
            var stdin_buffer: [4096]u8 = undefined;
            var stdin = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
            const prompt = try stdin.interface.allocRemaining(gpa, .unlimited);
            defer gpa.free(prompt);
            break :run try headless.run(gpa, io, &options, &.{ .run = request, .prompt = prompt });
        },
        .refused => |*refusal| refused: {
            try refusal.write(gpa, &stderr.interface);
            break :refused false;
        },
    };
    try stdout.interface.flush();
    try stderr.interface.flush();
    if (!succeeded) std.process.exit(failure_exit_code);
}

fn runGateway(init: *const std.process.Init, home: []const u8) !void {
    const gpa = init.gpa;
    const io = init.io;
    const directory = try mcp.discovery.directory(gpa, home);
    defer gpa.free(directory);
    var stdin_buffer: [64 * 1024]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &stdin_buffer);
    var stdout_buffer: [64 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var gateway: mcp.Gateway = .{
        .gpa = gpa,
        .io = io,
        .directory = directory,
        .output = &stdout.interface,
    };
    try gateway.serve(&stdin.interface);
}

fn runTerminal(init: *const std.process.Init, start: *const TerminalStart) !void {
    const gpa = init.gpa;
    const io = init.io;
    const directories = &start.directories;
    const block = try start.environment.createPosixBlock(gpa, .{});
    defer block.deinit(gpa);
    const maybe_token = program_resume.token(init.environ_map);
    var maybe_executable_error: ?App.ExecutableError = null;
    const maybe_executable: ?[:0]u8 = std.process.executablePathAlloc(io, gpa) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => executable: {
                maybe_executable_error = .{
                    .cause = @errorName(err),
                    .resume_lost = maybe_token != null,
                };
                break :executable null;
            },
        };
    defer if (maybe_executable) |path| gpa.free(path);
    const maybe_owner: ?App.ResumeOwner = if (maybe_token) |token|
        if (maybe_executable) |path| .{ .token = token, .executable = path } else null
    else
        null;
    const saving: application.Saving = if (start.resume_path) |path|
        .{ .@"resume" = path }
    else if (maybe_owner != null) .resumable else .unresumable;
    var tty: terminal.Tty = undefined;
    try tty.init(io);
    defer tty.deinit();
    const mcp_directory = try mcp.discovery.directory(gpa, directories.home);
    defer gpa.free(mcp_directory);
    var app: App = undefined;
    try app.init(gpa, io, &.{
        .working_directory = directories.working_directory,
        .home = directories.home,
        .mcp_directory = mcp_directory,
        .device = tty.device(),
        .environment = start.environment,
        .environ = .{ .block = block },
        .herdr = Herdr.fromEnviron(init.environ_map),
        .saving = saving,
        .resume_owner = maybe_owner,
        .executable = maybe_executable,
        .executable_error = maybe_executable_error,
    });
    defer app.deinit();
    try app.run();
}

fn workingDirectory(gpa: std.mem.Allocator, io: std.Io) ![:0]u8 {
    const path = try std.process.currentPathAlloc(io, gpa);
    errdefer gpa.free(path);
    if (std.unicode.utf8ValidateSlice(path)) return path;
    const safe_path = try application.support.diagnostic(gpa, path);
    defer gpa.free(safe_path);
    std.debug.print(
        "Drinky cannot use the working directory {s} because its path is not valid UTF-8.\n",
        .{safe_path},
    );
    return error.WorkingDirectoryNotUtf8;
}

fn restoreAndPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    terminal.Tty.restore();
    std.debug.defaultPanic(message, first_trace_address);
}

fn catchSignals() void {
    for (caught_signals) |signal| {
        var inherited: std.posix.Sigaction = undefined;
        std.posix.sigaction(signal, null, &inherited);
        if (inherited.handler.handler == std.posix.SIG.IGN) continue;
        std.posix.sigaction(signal, &.{
            .handler = .{ .handler = restoreAndTerminate },
            .mask = std.posix.sigemptyset(),
            .flags = std.posix.SA.RESETHAND,
        }, null);
    }
}

fn catchStopSignal() void {
    std.posix.sigaction(application.support.stop_signal, &.{
        .handler = .{ .handler = stopForUser },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    }, null);
}

fn stopForUser(_: std.posix.SIG) callconv(.c) void {
    if (builtin.link_libc) {
        const errno = std.c._errno();
        const interrupted = errno.*;
        defer errno.* = interrupted;
        application.support.stopForUser();
    } else application.support.stopForUser();
}

fn restoreAndTerminate(signal: std.posix.SIG) callconv(.c) void {
    application.support.stopCommands();
    terminal.Tty.restore();
    std.posix.raise(signal) catch {};
}

test {
    std.testing.refAllDecls(@This());
}

test "the working directory is the current path when a sandbox denies its parent directories" {
    const gpa = std.testing.allocator;
    const sandboxed: SandboxedIo = .init();

    const working_directory = try workingDirectory(gpa, sandboxed.io());
    defer gpa.free(working_directory);

    try std.testing.expectEqualStrings(SandboxedIo.current_path, working_directory);
}

const SandboxedIo = struct {
    vtable: std.Io.VTable,

    const current_path = "/private/tmp/evaluation/work";

    fn init() SandboxedIo {
        var vtable = std.testing.io.vtable.*;
        vtable.processCurrentPath = currentPath;
        vtable.dirRealPathFile = realPathFile;
        return .{ .vtable = vtable };
    }

    fn io(self: *const SandboxedIo) std.Io {
        return .{ .userdata = std.testing.io.userdata, .vtable = &self.vtable };
    }

    fn currentPath(_: ?*anyopaque, buffer: []u8) std.process.CurrentPathError!usize {
        @memcpy(buffer[0..current_path.len], current_path);
        return current_path.len;
    }

    fn realPathFile(
        _: ?*anyopaque,
        _: std.Io.Dir,
        _: []const u8,
        _: []u8,
    ) std.Io.Dir.RealPathFileError!usize {
        return error.Unexpected;
    }
};

test "a signal that the parent ignores stays ignored, and Drinky catches the other signal" {
    var inherited: [caught_signals.len]std.posix.Sigaction = undefined;
    for (caught_signals, &inherited) |signal, *action| std.posix.sigaction(signal, null, action);
    defer for (caught_signals, &inherited) |signal, *action| {
        std.posix.sigaction(signal, action, null);
    };
    setHandler(.HUP, std.posix.SIG.IGN);
    setHandler(.TERM, std.posix.SIG.DFL);

    catchSignals();

    try std.testing.expectEqual(std.posix.SIG.IGN, handlerOf(.HUP));
    try std.testing.expectEqual(
        @as(?std.posix.Sigaction.handler_fn, restoreAndTerminate),
        handlerOf(.TERM),
    );
}

test "a run installs the handler of the stop signal" {
    const signal = application.support.stop_signal;
    var inherited: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &inherited);
    defer std.posix.sigaction(signal, &inherited, null);

    catchStopSignal();

    const expected: ?std.posix.Sigaction.handler_fn = stopForUser;
    try std.testing.expectEqual(expected, handlerOf(signal));
}

fn setHandler(signal: std.posix.SIG, handler: ?std.posix.Sigaction.handler_fn) void {
    std.posix.sigaction(signal, &.{
        .handler = .{ .handler = handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, null);
}

fn handlerOf(signal: std.posix.SIG) ?std.posix.Sigaction.handler_fn {
    var action: std.posix.Sigaction = undefined;
    std.posix.sigaction(signal, null, &action);
    return action.handler.handler;
}
