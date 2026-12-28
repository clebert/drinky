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
const stops_per_signal_max = 64;

const child_error_exit_code = 1;

const ChildErrorInt = @Int(.unsigned, @sizeOf(anyerror) * 8);

const groups_tracked_max = 16;

const group_reserved: std.posix.pid_t = -1;

pub const stop_signal: std.posix.SIG = .USR1;

pub const stop_environment = "DRINKY_STOP_FD";

const Relay = struct { writer: std.posix.fd_t, command_id: u64 };

const Slot = struct {
    group: std.atomic.Value(std.posix.pid_t) = .init(0),
    state: std.atomic.Value(State) = .init(.{ .command_id = 0 }),
    relay: ?Relay = null,

    const State = bitpack struct(u64) { command_id: u63, stopped: bool = false };

    fn assign(self: *Slot) void {
        self.state.store(.{ .command_id = command_id_next }, .release);
        command_id_next += 1;
    }

    fn release(self: *Slot) bool {
        std.Io.Threaded.mutexLockUncancelable(&slots_mutex);
        defer std.Io.Threaded.mutexUnlock(&slots_mutex);
        self.group.store(0, .release);
        return self.state.swap(.{ .command_id = 0 }, .acq_rel).stopped;
    }

    fn stop(self: *Slot, group: std.posix.pid_t, active: State) bool {
        if (active.command_id == 0) return false;
        if (active.stopped) return true;
        if (std.posix.errno(std.posix.system.kill(group, @fromBackingInt(0))) == .SRCH)
            return false;
        const stopped: State = .{ .command_id = active.command_id, .stopped = true };
        if (self.state.cmpxchgStrong(active, stopped, .acq_rel, .acquire) != null) return false;
        process_tree.kill(group);
        return true;
    }
};

var slots: [groups_tracked_max]Slot = @splat(.{});
var slots_mutex: std.Io.Mutex = .init;
var terminating: std.atomic.Value(bool) = .init(false);
var command_id_next: u63 = 1;

pub const Files = struct {
    input: std.posix.fd_t,
    output: std.posix.fd_t,
    errors: std.posix.fd_t,
    report: ?std.posix.fd_t = null,
    stop: ?std.posix.fd_t = null,
};

pub const Options = struct {
    program: []const ?[*:0]const u8,
    environ: [*:null]const ?[*:0]const u8,
    files: Files,
    run_id: ?[]const u8 = null,
};

pub const SpawnError = std.process.SpawnError || std.Io.File.ReadStreamingError;

const ChildSetup = struct {
    files: Files,
    argv: [*:null]const ?[*:0]const u8,
    environ: [*:null]const ?[*:0]const u8,
    error_handle: std.posix.fd_t,
    start: [2]std.Io.File,
    path: []const u8,
};

const Duplication = struct { source: std.posix.fd_t, target: std.posix.fd_t };

pub const Tracked = struct {
    child: std.process.Child,
    group: std.posix.pid_t,
    status: union(enum) { active: *Slot, ended: bool },

    pub fn wait(self: *Tracked, io: std.Io) std.process.Child.WaitError!std.process.Child.Term {
        const term = try self.child.wait(io);
        self.retire();
        return term;
    }

    pub fn deinit(self: *Tracked, io: std.Io) void {
        if (self.status == .ended) return;
        process_tree.kill(self.group);
        if (self.child.id == null) self.child.id = self.group;
        self.child.kill(io);
        self.retire();
    }

    fn retire(self: *Tracked) void {
        const stopped = self.status.active.release();
        self.status = .{ .ended = stopped };
    }

    pub fn commandId(self: *const Tracked) u64 {
        return self.status.active.state.load(.acquire).command_id;
    }

    pub fn relayCommand(self: *const Tracked, relay: Relay) u64 {
        std.Io.Threaded.mutexLockUncancelable(&slots_mutex);
        defer std.Io.Threaded.mutexUnlock(&slots_mutex);
        if (self.status.active.relay) |previous| {
            if (previous.command_id == relay.command_id) return self.commandId();
        }
        self.status.active.relay = relay;
        self.status.active.assign();
        return self.commandId();
    }

    pub fn stoppedForUser(self: *const Tracked) bool {
        return switch (self.status) {
            .active => |slot| slot.state.load(.acquire).stopped,
            .ended => |stopped| stopped,
        };
    }
};

pub fn spawn(context: *const Context, options: *const Options) SpawnError!Tracked {
    const io = context.host.io;
    var arena: std.heap.ArenaAllocator = .init(context.gpa);
    defer arena.deinit();
    const program = try arena.allocator().dupeSentinel(?[*:0]const u8, options.program, null);
    var argv: [*:null]const ?[*:0]const u8 = program.ptr;
    if (context.host.sandbox) |sandbox| {
        if (!Sandbox.inherited()) {
            argv = (try sandbox.argv(arena.allocator(), io, program, options.run_id)).ptr;
        }
    }
    const path = context.host.environ.getPosix("PATH") orelse std.Io.Threaded.default_PATH;

    const error_files = try pipe();
    var error_files_owned = true;
    defer if (error_files_owned) std.Io.File.closeMany(io, &error_files);

    const slot = reserve() orelse return error.SystemResources;
    errdefer _ = slot.release();
    const process_id = launch: {
        try std.Io.Threaded.mutexLock(&fork_mutex);
        defer std.Io.Threaded.mutexUnlock(&fork_mutex);
        const start = try openPipe();
        defer std.Io.File.closeMany(io, &start);
        const pid = try fork(&.{
            .start = start,
            .files = options.files,
            .argv = argv,
            .environ = options.environ,
            .error_handle = error_files[1].handle,
            .path = path,
        });
        errdefer killAndReapChild(pid);
        error_files[1].close(io);
        error_files_owned = false;
        errdefer error_files[0].close(io);
        if (try readChildError(io, error_files[0], .setup)) |err| return err;
        slot.group.store(pid, .seq_cst);
        if (terminating.load(.seq_cst)) return error.Canceled;
        try io.checkCancel();
        try sendSetup(start[1].handle, "1");
        break :launch pid;
    };
    defer error_files[0].close(io);
    errdefer {
        process_tree.kill(process_id);
        reapChild(process_id);
    }
    if (try readChildError(io, error_files[0], .exec)) |err| return err;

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
        .status = .{ .active = slot },
    };
}

fn fork(setup: *const ChildSetup) SpawnError!std.posix.pid_t {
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

    return openPipe();
}

fn openPipe() PipeError![2]std.Io.File {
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
    terminating.store(true, .seq_cst);
    for (&slots) |*slot| {
        const process_group = slot.group.load(.seq_cst);
        if (process_group > 0) process_tree.kill(process_group);
    }
}

pub fn stopCommand(command_id: u64) bool {
    std.Io.Threaded.mutexLockUncancelable(&slots_mutex);
    defer std.Io.Threaded.mutexUnlock(&slots_mutex);
    for (&slots) |*slot| {
        const group = slot.group.load(.acquire);
        const active = slot.state.load(.acquire);
        if (group <= 0 or active.command_id != command_id) continue;
        if (slot.relay) |relay| {
            if (active.stopped) return true;
            const bytes = std.mem.asBytes(&relay.command_id);
            const written = std.posix.system.write(relay.writer, bytes.ptr, bytes.len);
            if (written != bytes.len) return false;
            if (std.posix.system.kill(group, stop_signal) != 0) return false;
            slot.state.store(.{ .command_id = active.command_id, .stopped = true }, .release);
            return true;
        }
        return slot.stop(group, active);
    }
    return false;
}

pub fn stopForUser(reader: ?std.Io.File) void {
    if (reader) |file| {
        for (0..stops_per_signal_max) |_| {
            var id: u64 = undefined;
            const bytes = std.mem.asBytes(&id);
            const count = std.posix.system.read(file.handle, bytes.ptr, bytes.len);
            if (std.posix.errno(count) == .INTR) continue;
            if (count != bytes.len) return;
            stopLocal(id);
        }
        std.posix.raise(stop_signal) catch {};
    } else stopLocal(null);
}

fn stopLocal(command_id: ?u64) void {
    for (&slots) |*slot| {
        const active = slot.state.load(.acquire);
        if (command_id) |id| if (active.command_id != id) continue;
        const group = slot.group.load(.acquire);
        if (group > 0) _ = slot.stop(group, active);
    }
}

fn reserve() ?*Slot {
    std.Io.Threaded.mutexLockUncancelable(&slots_mutex);
    defer std.Io.Threaded.mutexUnlock(&slots_mutex);
    for (&slots) |*slot| {
        if (slot.group.load(.acquire) != 0) continue;
        slot.group.store(group_reserved, .release);
        slot.assign();
        slot.relay = null;
        return slot;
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
    for ([_]?std.posix.fd_t{ files.report, files.stop }) |descriptor| {
        if (descriptor) |handle| ReportPipe.inherit(handle) catch |err|
            failChild(setup.error_handle, err);
    }
    createSession() catch |err| failChild(setup.error_handle, err);
    _ = std.posix.system.close(setup.start[1].handle);
    sendStatus(setup.error_handle, 0);
    var token: [1]u8 = undefined;
    for (0..child_setup_attempts_max) |_| {
        const count = std.posix.system.read(setup.start[0].handle, &token, 1);
        if (std.posix.errno(count) == .INTR) continue;
        if (count != 1) exitChild(child_error_exit_code);
        break;
    } else exitChild(child_error_exit_code);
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
    sendStatus(error_handle, @intFromError(child_error));
    exitChild(child_error_exit_code);
}

fn sendStatus(error_handle: std.posix.fd_t, code: ChildErrorInt) void {
    var buffer: [@sizeOf(ChildErrorInt)]u8 = undefined;
    std.mem.writeInt(ChildErrorInt, &buffer, code, .little);
    sendSetup(error_handle, &buffer) catch exitChild(child_error_exit_code);
}

fn sendSetup(handle: std.posix.fd_t, bytes: []const u8) error{Unexpected}!void {
    for (0..child_setup_attempts_max) |_| {
        const count = std.posix.system.write(handle, bytes.ptr, bytes.len);
        if (std.posix.errno(count) == .INTR) continue;
        if (count != bytes.len) return error.Unexpected;
        return;
    }
    return error.Unexpected;
}

fn readChildError(
    io: std.Io,
    error_file: std.Io.File,
    phase: enum { setup, exec },
) !?std.process.SpawnError {
    var buffer: [@sizeOf(ChildErrorInt)]u8 = undefined;
    var offset: usize = 0;
    for (0..child_setup_attempts_max) |_| {
        const count = error_file.readStreaming(io, &.{buffer[offset..]}) catch |err| switch (err) {
            error.EndOfStream => return if (phase == .exec and offset == 0)
                null
            else
                error.Unexpected,
            else => |read_error| return read_error,
        };
        offset += count;
        if (offset == buffer.len) {
            const code = std.mem.readInt(ChildErrorInt, &buffer, .little);
            if (code == 0) return if (phase == .setup) null else error.Unexpected;
            const child_error: std.process.SpawnError = @errorCast(@errorFromInt(code));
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

test "termination stops a running command and prevents another from starting during setup" {
    defer terminating.store(false, .seq_cst);
    const Interrupt = struct {
        fn operate(
            userdata: ?*anyopaque,
            operation: std.Io.Operation,
        ) std.Io.Cancelable!std.Io.Operation.Result {
            const result = try std.testing.io.vtable.operate(userdata, operation);
            if (operation == .file_read_streaming) stopCommands();
            return result;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.operate = Interrupt.operate;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const context: Context = .{
        .gpa = std.testing.allocator,
        .host = .{ .io = io },
        .sink = testing.discard_sink,
    };
    const gate = try pipe();
    defer std.Io.File.closeMany(io, &gate);
    var normal = context;
    normal.host.io = std.testing.io;
    var running = try spawn(&normal, &.{
        .program = &.{ "/bin/sh", "-c", "read -r line" },
        .environ = &.{null},
        .files = .{ .input = gate[0].handle, .output = 1, .errors = 2 },
    });
    defer running.deinit(io);
    try std.testing.expectError(error.Canceled, spawn(&context, &.{
        .program = &.{ "/bin/sh", "-c", "exit 0" },
        .environ = &.{null},
        .files = .{ .input = 0, .output = 1, .errors = 2 },
    }));
    try gate[1].writeStreamingAll(io, "continue\n");
    try std.testing.expect((try running.wait(io)) == .signal);
}

test "cancel after exec stops descendants in other groups before spawn returns" {
    const Interrupt = struct {
        var output: ReportPipe = undefined;

        fn operate(
            userdata: ?*anyopaque,
            operation: std.Io.Operation,
        ) std.Io.Cancelable!std.Io.Operation.Result {
            const result = try std.testing.io.vtable.operate(userdata, operation);
            if (result != .file_read_streaming) return result;
            _ = result.file_read_streaming catch |err| {
                if (err != error.EndOfStream) return result;
                output.closeWriter(std.testing.io);
                var marker: [1]u8 = undefined;
                _ = output.reader.readStreaming(std.testing.io, &.{&marker}) catch return result;
                if (marker[0] == 'a') return error.Canceled;
                return result;
            };
            return result;
        }
    };
    const io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.operate = Interrupt.operate;
    const context: Context = .{
        .gpa = std.testing.allocator,
        .host = .{ .io = .{ .userdata = io.userdata, .vtable = &vtable } },
        .sink = testing.discard_sink,
    };
    const gate = try pipe();
    defer std.Io.File.closeMany(io, &gate);
    Interrupt.output = try .init();
    defer Interrupt.output.deinit(io);
    const command = "timeout 10 /bin/sh -c 'printf a; read -r line && printf b'; wait";
    try std.testing.expectError(error.Canceled, spawn(&context, &.{
        .program = &.{ "/bin/sh", "-c", command },
        .environ = &.{null},
        .files = .{
            .input = gate[0].handle,
            .output = Interrupt.output.writer.?.handle,
            .errors = 2,
        },
    }));
    try gate[1].writeStreamingAll(io, "continue\n");
    var byte: [1]u8 = undefined;
    const after_cancel = Interrupt.output.reader.readStreaming(io, &.{&byte});
    try std.testing.expectError(error.EndOfStream, after_cancel);
}

test "a relayed stop selects one command and a stale signal cannot stop another" {
    const io = std.testing.io;
    const context: Context = .{
        .gpa = std.testing.allocator,
        .host = .{ .io = io },
        .sink = testing.discard_sink,
    };
    const gate = try pipe();
    defer std.Io.File.closeMany(io, &gate);
    const command: Options = .{
        .program = &.{ "/bin/sh", "-c", "read -r line" },
        .environ = &.{null},
        .files = .{ .input = gate[0].handle, .output = 1, .errors = 2 },
    };
    var first = try spawn(&context, &command);
    defer first.deinit(io);
    var second = try spawn(&context, &command);
    defer second.deinit(io);
    const stops = try pipe();
    defer std.Io.File.closeMany(io, &stops);
    try ReportPipe.nonblocking(stops[0].handle);
    const id = first.commandId();
    try stops[1].writeStreamingAll(io, std.mem.asBytes(&id));
    stopForUser(stops[0]);
    try std.testing.expect(first.stoppedForUser());
    try std.testing.expect((try first.wait(io)) == .signal);
    stopForUser(stops[0]);
    try std.testing.expect(!second.stoppedForUser());
    const second_id = second.commandId();
    try gate[1].writeStreamingAll(io, "continue\n");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try second.wait(io));
    try std.testing.expect(!stopCommand(second_id));
    try std.testing.expect(!second.stoppedForUser());
}

test "a stop between reaping and retirement cannot change the exit result" {
    const LateStop = struct {
        var id: u64 = undefined;
        var accepted: bool = undefined;

        fn wait(
            userdata: ?*anyopaque,
            child: *std.process.Child,
        ) std.process.Child.WaitError!std.process.Child.Term {
            const term = try std.testing.io.vtable.childWait(userdata, child);
            accepted = stopCommand(id);
            return term;
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.childWait = LateStop.wait;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    const context: Context = .{
        .gpa = std.testing.allocator,
        .host = .{ .io = io },
        .sink = testing.discard_sink,
    };
    var tracked = try spawn(&context, &.{
        .program = &.{ "/bin/sh", "-c", "exit 0" },
        .environ = &.{null},
        .files = .{ .input = 0, .output = 1, .errors = 2 },
    });
    defer tracked.deinit(io);
    LateStop.id = tracked.commandId();
    try std.testing.expectEqual(std.process.Child.Term.success, try tracked.wait(io));
    try std.testing.expect(!tracked.stoppedForUser());
    try std.testing.expect(!LateStop.accepted);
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
        });
        defer tracked.deinit(io);
        const term = try tracked.wait(io);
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
