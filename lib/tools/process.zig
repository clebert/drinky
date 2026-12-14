const std = @import("std");
const builtin = @import("builtin");

const Context = @import("Context.zig");
const process_tree = @import("process_tree.zig");
const ReportPipe = @import("ReportPipe.zig");
const Sandbox = @import("Sandbox.zig");
const testing = @import("testing.zig");

const pipe_cloexec_atomic = @TypeOf(std.posix.system.pipe2) != void;

var fork_mutex: std.Io.Mutex = .init;

const child_setup_attempts_max = 64;

const child_error_exit_code = 1;

const ChildErrorInt = @Int(.unsigned, @sizeOf(anyerror) * 8);

const groups_tracked_max = 16;

const group_reserved: std.posix.pid_t = -1;

pub const stop_signal: std.posix.SIG = .USR1;

pub const UserStop = enum(u8) { kill, relay };

const Slot = struct {
    group: std.atomic.Value(std.posix.pid_t) = .init(0),
    user_stop: std.atomic.Value(UserStop) = .init(.kill),
    stopped: std.atomic.Value(bool) = .init(false),
};

var slots: [groups_tracked_max]Slot = @splat(.{});

pub const Files = struct {
    input: std.posix.fd_t,
    output: std.posix.fd_t,
    errors: std.posix.fd_t,
    report: ?std.posix.fd_t = null,
};

pub const Options = struct {
    program: []const ?[*:0]const u8,
    environ: [*:null]const ?[*:0]const u8,
    files: Files,
    user_stop: UserStop,
};

pub const SpawnError = std.process.SpawnError || std.Io.File.ReadStreamingError;

const ChildSetup = struct {
    files: Files,
    argv: [*:null]const ?[*:0]const u8,
    environ: [*:null]const ?[*:0]const u8,
    error_handle: std.posix.fd_t,
    path: []const u8,
};

const Duplication = struct { source: std.posix.fd_t, target: std.posix.fd_t };

pub const Tracked = struct {
    child: std.process.Child,
    group: std.posix.pid_t,
    slot: ?usize,

    pub fn wait(self: *Tracked, io: std.Io) std.process.Child.WaitError!std.process.Child.Term {
        return self.child.wait(io);
    }

    pub fn stop(self: *Tracked, io: std.Io) void {
        process_tree.kill(self.group);
        if (self.child.id == null) self.child.id = self.group;
        self.child.kill(io);
    }

    pub fn stoppedForUser(self: *const Tracked) bool {
        const slot = self.slot orelse return false;
        return slots[slot].stopped.load(.acquire);
    }

    pub fn release(self: *const Tracked) void {
        const slot = self.slot orelse return;
        slots[slot].group.store(0, .release);
    }
};

pub fn spawn(context: *const Context, options: *const Options) SpawnError!Tracked {
    const io = context.host.io;
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    const program = try arena.allocator().dupeSentinel(?[*:0]const u8, options.program, null);
    var argv: [*:null]const ?[*:0]const u8 = program.ptr;
    if (context.host.sandbox) |sandbox| {
        if (!Sandbox.inherited()) argv = (try sandbox.argv(arena.allocator(), program)).ptr;
    }
    const path = context.host.environ.getPosix("PATH") orelse std.Io.Threaded.default_PATH;

    const error_files = try pipe();
    var error_files_owned = true;
    defer if (error_files_owned) std.Io.File.closeMany(io, &error_files);

    const setup: ChildSetup = .{
        .files = options.files,
        .argv = argv,
        .environ = options.environ,
        .error_handle = error_files[1].handle,
        .path = path,
    };

    const process_id = try fork(&setup);

    error_files[1].close(io);
    defer error_files[0].close(io);
    error_files_owned = false;
    const maybe_child_error = readChildError(io, error_files[0]) catch |err| {
        killAndReapChild(process_id);
        return err;
    };
    if (maybe_child_error) |child_error| {
        reapChild(process_id);
        return child_error;
    }

    return .{
        .child = .{
            .id = process_id,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = null,
            .request_resource_usage_statistics = false,
        },
        .group = process_id,
        .slot = track(process_id, options.user_stop),
    };
}

fn fork(setup: *const ChildSetup) SpawnError!std.posix.pid_t {
    if (!pipe_cloexec_atomic) try std.Io.Threaded.mutexLock(&fork_mutex);
    defer if (!pipe_cloexec_atomic) std.Io.Threaded.mutexUnlock(&fork_mutex);

    const result = std.posix.system.fork();
    switch (std.posix.errno(result)) {
        .SUCCESS => {},
        .AGAIN, .NOMEM => return error.SystemResources,
        .NOSYS => return error.OperationUnsupported,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    if (result == 0) runChild(setup);
    return @intCast(result);
}

pub const PipeError = std.Io.Threaded.PipeError || std.Io.Cancelable;

pub fn pipe() PipeError![2]std.Io.File {
    if (!pipe_cloexec_atomic) try std.Io.Threaded.mutexLock(&fork_mutex);
    defer if (!pipe_cloexec_atomic) std.Io.Threaded.mutexUnlock(&fork_mutex);

    const handles = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    return .{
        .{ .handle = handles[0], .flags = .{ .nonblocking = false } },
        .{ .handle = handles[1], .flags = .{ .nonblocking = false } },
    };
}

pub fn environ(
    arena: std.mem.Allocator,
    inherited: std.process.Environ,
    options: *const struct {
        set: []const [:0]const u8,
        dropped: []const []const u8,
    },
) error{OutOfMemory}![:null]const ?[*:0]const u8 {
    const entries_inherited = inherited.block.slice;
    var entries: std.ArrayList(?[*:0]const u8) =
        try .initCapacity(arena, options.set.len + entries_inherited.len);
    for (options.set) |entry| entries.appendAssumeCapacity(entry.ptr);
    for (entries_inherited) |maybe_entry| {
        const entry = maybe_entry.?;
        const name = std.mem.sliceTo(entry, '=');
        const replaced = for (options.set) |set| {
            if (std.mem.eql(u8, std.mem.sliceTo(set, '='), name)) break true;
        } else false;
        const dropped = for (options.dropped) |dropped_name| {
            if (std.mem.eql(u8, dropped_name, name)) break true;
        } else false;
        if (!replaced and !dropped) entries.appendAssumeCapacity(entry);
    }
    return entries.toOwnedSliceSentinel(arena, null);
}

pub fn stopCommands() void {
    for (&slots) |*slot| {
        const process_group = slot.group.load(.acquire);
        if (process_group > 0) process_tree.kill(process_group);
    }
}

pub fn stopForUser() void {
    for (&slots) |*slot| {
        const process_group = slot.group.load(.acquire);
        if (process_group <= 0) continue;
        switch (slot.user_stop.load(.acquire)) {
            .kill => {
                slot.stopped.store(true, .release);
                process_tree.kill(process_group);
            },
            .relay => _ = std.posix.system.kill(process_group, stop_signal),
        }
    }
}

fn track(process_group: std.posix.pid_t, user_stop: UserStop) ?usize {
    for (&slots, 0..) |*slot, index| {
        if (slot.group.cmpxchgStrong(0, group_reserved, .acq_rel, .acquire) != null) continue;
        slot.user_stop.store(user_stop, .release);
        slot.stopped.store(false, .release);
        slot.group.store(process_group, .release);
        return index;
    }
    return null;
}

fn runChild(setup: *const ChildSetup) noreturn {
    const files = setup.files;
    const duplications = [_]Duplication{
        .{ .source = files.input, .target = std.posix.STDIN_FILENO },
        .{ .source = files.output, .target = std.posix.STDOUT_FILENO },
        .{ .source = files.errors, .target = std.posix.STDERR_FILENO },
    };
    for (duplications) |handles| duplicateHandle(handles) catch |err|
        failChild(setup.error_handle, err);
    if (files.report) |handle| ReportPipe.inherit(handle) catch |err|
        failChild(setup.error_handle, err);
    createSession() catch |err| failChild(setup.error_handle, err);
    failChild(setup.error_handle, exec(setup));
}

fn duplicateHandle(handles: Duplication) !void {
    for (0..child_setup_attempts_max) |_| switch (std.posix.errno(
        std.posix.system.dup2(handles.source, handles.target),
    )) {
        .SUCCESS => return,
        .BUSY, .INTR => continue,
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    };
    return error.SystemResources;
}

fn createSession() !void {
    switch (std.posix.errno(std.posix.system.setsid())) {
        .SUCCESS => {},
        .PERM => return error.PermissionDenied,
        else => return error.Unexpected,
    }
}

fn exec(setup: *const ChildSetup) std.process.SpawnError {
    const name = std.mem.span(setup.argv[0].?);
    if (std.mem.findScalar(u8, name, '/') != null) return execError(std.posix.errno(
        std.posix.system.execve(setup.argv[0].?, setup.argv, setup.environ),
    ));
    var path_buffer: [std.posix.PATH_MAX]u8 = undefined;
    var search = std.mem.tokenizeScalar(u8, setup.path, ':');
    var access_denied = false;
    while (search.next()) |directory| {
        const path_len = directory.len + name.len + 1;
        if (path_buffer.len < path_len + 1) return error.NameTooLong;
        @memcpy(path_buffer[0..directory.len], directory);
        path_buffer[directory.len] = '/';
        @memcpy(path_buffer[directory.len + 1 ..][0..name.len], name);
        path_buffer[path_len] = 0;
        const executable_path = path_buffer[0..path_len :0];
        const exec_error = execError(std.posix.errno(std.posix.system.execve(
            executable_path,
            setup.argv,
            setup.environ,
        )));
        switch (exec_error) {
            error.AccessDenied => access_denied = true,
            error.FileNotFound, error.NotDir => {},
            else => return exec_error,
        }
    }
    if (access_denied) return error.AccessDenied;
    return error.FileNotFound;
}

fn execError(err: std.posix.E) std.process.SpawnError {
    return switch (err) {
        .@"2BIG", .NOMEM => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .INVAL, .NOEXEC => error.InvalidExe,
        .IO, .LOOP => error.FileSystem,
        .ISDIR => error.IsDir,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .TXTBSY => error.FileBusy,
        else => switch (builtin.target.os.tag) {
            .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => switch (err) {
                .BADEXEC, .BADARCH => error.InvalidExe,
                else => error.Unexpected,
            },
            .linux => switch (err) {
                .LIBBAD => error.InvalidExe,
                else => error.Unexpected,
            },
            else => error.Unexpected,
        },
    };
}

fn failChild(error_handle: std.posix.fd_t, child_error: std.process.SpawnError) noreturn {
    var buffer: [@sizeOf(ChildErrorInt)]u8 = undefined;
    std.mem.writeInt(ChildErrorInt, &buffer, @intFromError(child_error), .little);
    var offset: usize = 0;
    for (0..child_setup_attempts_max) |_| {
        const write_result = std.posix.system.write(
            error_handle,
            buffer[offset..].ptr,
            buffer.len - offset,
        );
        switch (std.posix.errno(write_result)) {
            .SUCCESS => {
                const count: usize = @intCast(write_result);
                offset += count;
                if (offset == buffer.len) break;
            },
            .INTR => continue,
            else => break,
        }
    }
    exitChild(child_error_exit_code);
}

fn readChildError(io: std.Io, error_file: std.Io.File) !?std.process.SpawnError {
    var buffer: [@sizeOf(ChildErrorInt)]u8 = undefined;
    var offset: usize = 0;
    for (0..child_setup_attempts_max) |_| {
        const count = error_file.readStreaming(io, &.{buffer[offset..]}) catch |err| switch (err) {
            error.EndOfStream => return if (offset == 0) null else error.Unexpected,
            else => |read_error| return read_error,
        };
        offset += count;
        if (offset == buffer.len) {
            const child_error: std.process.SpawnError = @errorCast(@errorFromInt(
                std.mem.readInt(ChildErrorInt, &buffer, .little),
            ));
            return @as(?std.process.SpawnError, child_error);
        }
    }
    return error.SystemResources;
}

fn reapChild(process_id: std.posix.pid_t) void {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    for (0..child_setup_attempts_max) |_| switch (std.posix.errno(
        std.posix.system.waitpid(process_id, &status, 0),
    )) {
        .INTR => continue,
        else => return,
    };
}

fn killAndReapChild(process_id: std.posix.pid_t) void {
    _ = std.posix.system.kill(-process_id, .KILL);
    _ = std.posix.system.kill(process_id, .KILL);
    reapChild(process_id);
}

fn exitChild(code: u8) noreturn {
    if (comptime builtin.link_libc) {
        std.c._exit(code);
    } else if (comptime builtin.target.os.tag == .linux) {
        std.os.linux.exit_group(code);
    } else {
        @compileError("The child exit path needs a POSIX implementation.");
    }
}

test "a child inherits no pipe that another task opens during spawn" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const context: Context = .{
        .gpa = gpa,
        .host = .{ .io = io },
        .sink = testing.discard_sink,
    };
    const check = check: {
        const first = try pipe();
        defer std.Io.File.closeMany(io, &first);
        const second = try pipe();
        defer std.Io.File.closeMany(io, &second);
        break :check try gpa.printSentinel(
            "for fd in {d} {d} {d} {d}; do [ ! -p /dev/fd/$fd ] || exit 1; done",
            .{ first[0].handle, first[1].handle, second[0].handle, second[1].handle },
            0,
        );
    };
    defer gpa.free(check);
    var ready: std.Io.Event = .unset;
    var worker = try io.concurrent(cyclePipes, .{&ready});
    errdefer worker.cancel(io) catch {};
    try ready.wait(io);
    for (0..24) |_| {
        var tracked = try spawn(&context, &.{
            .program = &.{ "/bin/sh", "-c", check.ptr },
            .environ = &.{null},
            .files = .{ .input = 0, .output = 1, .errors = 2 },
            .user_stop = .kill,
        });
        defer tracked.release();
        const term = tracked.wait(io) catch |err| {
            tracked.stop(io);
            return err;
        };
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    }
    worker.cancel(io) catch |err| if (err != error.Canceled) return err;
}

fn cyclePipes(ready: *std.Io.Event) !void {
    const io = std.testing.io;
    defer ready.set(io);
    for (0..100_000) |index| {
        try io.checkCancel();
        const files = try pipe();
        if (index == 0) ready.set(io);
        std.Io.File.closeMany(io, &files);
    }
}

test "an environment puts the set entries first and drops replaced or dropped entries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const inherited = [_:null]?[*:0]const u8{ "PATH=/bin", "DRINKY_MODEL=old", "DRINKY_RUN=1" };
    const entries = try environ(arena.allocator(), .{ .block = .{ .slice = &inherited } }, &.{
        .set = &.{"DRINKY_MODEL=new"},
        .dropped = &.{"DRINKY_RUN"},
    });
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("DRINKY_MODEL=new", std.mem.span(entries[0].?));
    try std.testing.expectEqualStrings("PATH=/bin", std.mem.span(entries[1].?));
}
