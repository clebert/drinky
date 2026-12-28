const builtin = @import("builtin");
const std = @import("std");

const accounts = @import("accounts");
const core = @import("core");
const tools = @import("tools");

const testing = @import("testing.zig");
const Transcript = @import("Transcript.zig");
const Turns = @import("Turns.zig");

const SessionFile = @This();

const id_bytes = 8;
const name_suffix = ".json";
const lock_suffix = ".lock";
const temporary_suffix = ".tmp";
const directory_mode = 0o700;
const file_mode = 0o600;
const names_scanned_max = 1 << 16;

gpa: std.mem.Allocator,
path: []u8,
lock: std.Io.File,
owned_lock_path: ?[]const u8,
temporary: union(enum) { random, reserved, pending: std.Io.File } = .random,
failed: bool = false,

pub const Request = union(enum) { unresumable, resumable, @"resume": []const u8 };

pub const Content = struct {
    awake_ms: i64,
    durable: core.Session.Durable,
    records: []const Transcript.Saved,
    turns: []const Turns.Saved,
    account: ?[]const u8,
    server: ?[]const u8 = null,
    model: ?[]const u8,
    effort: core.Provider.Effort,
    context_tokens: ?u64,
    offer: ?Offer,
    waiting: []const []const u8,
    draft: []const u8,
    verbose: bool,
    raw: bool,

    pub const Offer = union(enum) { retry: []const u8, removal };
};

const format_without_agent_context: u64 = 4291891260485325583;
const format_without_mistral: u64 = 12454414431020231092;
const format_without_context_notes: u64 = 2863142956749780022;
const format_before_handoff_rename: u64 = 15352198524711318779;
const format: u64 = fingerprint: {
    @setEvalBranchQuota(200_000);
    var text: []const u8 = shape(Header) ++ shape(Content) ++ shape(core.Tool.Condition) ++
        shape(core.Tool.Measure);
    for (accounts.Account.table) |row| text = text ++ "|" ++ row.id;
    break :fingerprint std.hash.Wyhash.hash(0, text);
};

pub const Loaded = union(enum) {
    missing,
    foreign,
    unreadable: []const u8,
    content: std.json.Parsed(Content),
};

pub const OpenError = std.Io.Dir.CreateDirPathError || std.Io.Dir.StatFileError ||
    error{ OutOfMemory, InvalidRunId };
pub const WriteError = std.Io.File.OpenError || std.Io.File.Writer.Error ||
    std.Io.File.SyncError || std.Io.Dir.RenameError || std.Io.Dir.StatFileError || RemoveError;
pub const RemoveError = std.Io.Dir.DeleteFileError;

pub const Disposal = enum { release, delete };

const Header = struct { format: u64, checksum: ?u64 = null };

pub fn directory(gpa: std.mem.Allocator, home: []const u8) error{OutOfMemory}![]u8 {
    return std.Io.Dir.path.join(gpa, &.{ home, ".drinky", "sessions" });
}

pub fn randomId(io: std.Io) [2 * id_bytes]u8 {
    var id: [id_bytes]u8 = undefined;
    io.random(&id);
    return std.fmt.bytesToHex(id, .lower);
}

fn randomName(io: std.Io) [2 * id_bytes + name_suffix.len]u8 {
    return randomId(io) ++ name_suffix.*;
}

pub fn runFiles(root: []const u8) tools.Sandbox.RunFiles {
    return .{
        .directory = root,
        .id_bytes = id_bytes,
        .suffixes = &.{ name_suffix, name_suffix ++ lock_suffix, name_suffix ++ temporary_suffix },
    };
}

pub fn create(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    run_id: ?[]const u8,
) OpenError!SessionFile {
    const name = if (run_id) |id| name: {
        if (!validId(id)) return error.InvalidRunId;
        break :name id[0 .. 2 * id_bytes].* ++ name_suffix.*;
    } else randomName(io);
    const root = try directory(gpa, home);
    defer gpa.free(root);
    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, root, .fromMode(directory_mode));
    const path = try std.Io.Dir.path.join(gpa, &.{ root, &name });
    defer gpa.free(path);
    var file = try claim(gpa, io, path) orelse return error.WouldBlock;
    errdefer file.close(io, .release);
    if (run_id != null) {
        if (try exists(cwd, io, path)) return error.PathAlreadyExists;
        file.temporary = .reserved;
    }
    return file;
}

fn exists(dir: std.Io.Dir, io: std.Io, path: []const u8) std.Io.Dir.StatFileError!bool {
    _ = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn claim(gpa: std.mem.Allocator, io: std.Io, path: []const u8) OpenError!?SessionFile {
    const owned = try gpa.dupe(u8, path);
    errdefer gpa.free(owned);
    const lock_path = try lockPath(gpa, path);
    const lock = openLock(std.Io.Dir.cwd(), io, lock_path) catch |err| {
        gpa.free(lock_path);
        if (err != error.WouldBlock) return err;
        gpa.free(owned);
        return null;
    };
    if (!lock.created) gpa.free(lock_path);
    return .{
        .gpa = gpa,
        .path = owned,
        .lock = lock.file,
        .owned_lock_path = if (lock.created) lock_path else null,
    };
}

fn openLock(dir: std.Io.Dir, io: std.Io, path: []const u8) std.Io.Dir.StatFileError!struct {
    file: std.Io.File,
    created: bool,
} {
    var created = true;
    const file = dir.createFile(io, path, .{
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
        .permissions = .fromMode(file_mode),
    }) catch |err| existing: {
        if (err != error.PathAlreadyExists) return err;
        created = false;
        break :existing try dir.openFile(io, path, .{
            .mode = .read_write,
            .follow_symlinks = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        });
    };
    errdefer file.close(io);
    if (!try sameFile(dir, io, path, file)) return error.WouldBlock;
    return .{ .file = file, .created = created };
}

fn sameFile(
    dir: std.Io.Dir,
    io: std.Io,
    path: []const u8,
    file: std.Io.File,
) std.Io.Dir.StatFileError!bool {
    const held = try file.stat(io);
    const current = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return current.inode == held.inode;
}

fn removeOwned(dir: std.Io.Dir, io: std.Io, path: []const u8, file: std.Io.File) !void {
    if (try sameFile(dir, io, path, file)) try dir.deleteFile(io, path);
}

pub fn close(self: *SessionFile, io: std.Io, disposal: Disposal) void {
    if (self.temporary == .pending) self.temporary.pending.close(io);
    if (disposal == .delete) self.remove(io) catch {};
    if (self.owned_lock_path) |path| {
        removeOwned(std.Io.Dir.cwd(), io, path, self.lock) catch {};
        self.gpa.free(path);
    }
    self.lock.close(io);
    self.gpa.free(self.path);
}

pub fn load(self: *const SessionFile, gpa: std.mem.Allocator, io: std.Io) error{
    OutOfMemory,
    Canceled,
}!Loaded {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, self.path, gpa, .unlimited) catch |err|
        switch (err) {
            error.FileNotFound => return .missing,
            error.OutOfMemory, error.Canceled => |known| return known,
            else => |cause| return .{ .unreadable = @errorName(cause) },
        };
    defer gpa.free(bytes);
    return decode(gpa, bytes);
}

pub fn write(self: *SessionFile, io: std.Io, bytes: []const u8) WriteError!void {
    const cwd = std.Io.Dir.cwd();
    const name = std.Io.Dir.path.basename(self.path);
    const parent = self.path[0 .. self.path.len - name.len];
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const temporary = std.fmt.bufPrint(&buffer, "{s}{s}{s}", .{
        parent, if (self.temporary == .random) &randomName(io) else name, temporary_suffix,
    }) catch return error.NameTooLong;
    if (self.temporary == .pending) {
        try removeOwned(cwd, io, temporary, self.temporary.pending);
        self.temporary.pending.close(io);
        self.temporary = .reserved;
    }
    const file = try cwd.createFile(io, temporary, .{
        .exclusive = true,
        .permissions = .fromMode(file_mode),
    });
    defer if (self.temporary != .pending) file.close(io);
    errdefer removeOwned(cwd, io, temporary, file) catch {
        if (self.temporary == .reserved) self.temporary = .{ .pending = file };
    };
    try file.writeStreamingAll(io, bytes);
    try syncBeforeRename(io, file);
    try std.Io.Dir.rename(cwd, temporary, cwd, self.path, io);
}

fn syncBeforeRename(io: std.Io, file: std.Io.File) std.Io.File.SyncError!void {
    if (comptime builtin.os.tag.isDarwin()) {
        if (std.c.fcntl(file.handle, std.c.F.BARRIERFSYNC) == 0) return;
    }
    try file.sync(io);
}

pub fn remove(self: *const SessionFile, io: std.Io) RemoveError!void {
    std.Io.Dir.cwd().deleteFile(io, self.path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |other| return other,
    };
}

pub fn encode(gpa: std.mem.Allocator, content: *const Content) error{OutOfMemory}![]u8 {
    const body = try std.json.Stringify.valueAlloc(gpa, content.*, .{});
    defer gpa.free(body);
    const header = try std.json.Stringify.valueAlloc(gpa, Header{
        .format = format,
        .checksum = checksumOf(body),
    }, .{});
    defer gpa.free(header);
    return std.mem.concat(gpa, u8, &.{ header, "\n", body });
}

pub fn decode(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Loaded {
    const header_end = std.mem.findScalar(u8, bytes, '\n') orelse bytes.len;
    const header = std.json.parseFromSlice(Header, gpa, bytes[0..header_end], .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |cause| return .{ .unreadable = @errorName(cause) },
    };
    defer header.deinit();
    switch (header.value.format) {
        format,
        format_before_handoff_rename,
        format_without_context_notes,
        format_without_mistral,
        format_without_agent_context,
        => {},
        else => return .foreign,
    }
    const body = bytes[@min(header_end + 1, bytes.len)..];
    if (header.value.checksum != checksumOf(body))
        return .{ .unreadable = @errorName(error.ChecksumMismatch) };
    const parsed = std.json.parseFromSlice(Content, gpa, body, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |cause| return .{ .unreadable = @errorName(cause) },
    };
    return .{ .content = parsed };
}

pub fn sweep(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    retention_days: usize,
    now_ms: i64,
) error{ OutOfMemory, Canceled }!void {
    const retention_ms = std.time.ms_per_day * @as(i64, @intCast(retention_days));
    const root = try directory(gpa, home);
    defer gpa.free(root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer dir.close(io);
    var stale: std.ArrayList([]u8) = .empty;
    defer {
        for (stale.items) |name| gpa.free(name);
        stale.deinit(gpa);
    }
    var iterator = dir.iterate();
    for (0..names_scanned_max) |_| {
        const entry = (iterator.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => break,
        }) orelse break;
        const name = sessionName(entry.name) orelse continue;
        const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        if (now_ms - stat.mtime.toMilliseconds() <= retention_ms) continue;
        for (stale.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else {
            try stale.ensureUnusedCapacity(gpa, 1);
            stale.appendAssumeCapacity(try gpa.dupe(u8, name));
        }
    }
    for (stale.items) |name| try removeStale(gpa, io, dir, name, retention_ms);
}

fn removeStale(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    retention_ms: i64,
) error{ OutOfMemory, Canceled }!void {
    const lock_name = try lockPath(gpa, name);
    defer gpa.free(lock_name);
    const lock = openLock(dir, io, lock_name) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return,
    };
    defer lock.file.close(io);
    if (!try canRemove(io, dir, name, retention_ms)) return;
    const temporary_name = try std.mem.concat(gpa, u8, &.{ name, temporary_suffix });
    defer gpa.free(temporary_name);
    for ([_][]const u8{ name, temporary_name }) |stale| {
        dir.deleteFile(io, stale) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => {},
        };
    }
    removeOwned(dir, io, lock_name, lock.file) catch |err| {
        if (err == error.Canceled) return error.Canceled;
    };
}

fn canRemove(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    retention_ms: i64,
) error{Canceled}!bool {
    const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.FileNotFound => return true,
        else => return false,
    };
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    return now_ms - stat.mtime.toMilliseconds() > retention_ms;
}

fn sessionName(name: []const u8) ?[]const u8 {
    const session = for ([_][]const u8{ lock_suffix, temporary_suffix }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) break name[0 .. name.len - suffix.len];
    } else name;
    if (!std.mem.endsWith(u8, session, name_suffix)) return null;
    if (!validId(session[0 .. session.len - name_suffix.len])) return null;
    return session;
}

fn validId(id: []const u8) bool {
    if (id.len != id_bytes * 2) return false;
    for (id) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

fn checksumOf(body: []const u8) u64 {
    return std.hash.Wyhash.hash(0, body);
}

fn lockPath(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    return std.mem.concat(gpa, u8, &.{ path, lock_suffix });
}

fn shape(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| fields: {
            var text: []const u8 = "{";
            for (info.field_names, info.field_types) |name, field_type| {
                text = text ++ name ++ ":" ++ shape(field_type) ++ ",";
            }
            break :fields text ++ "}";
        },
        .@"union" => |info| fields: {
            var text: []const u8 = "<";
            for (info.field_names, info.field_types) |name, field_type| {
                text = text ++ name ++ ":" ++ shape(field_type) ++ ",";
            }
            break :fields text ++ ">";
        },
        .@"enum" => |info| names: {
            var text: []const u8 = "(";
            for (info.field_names) |name| text = text ++ name ++ ",";
            break :names text ++ ")";
        },
        .optional => |info| "?" ++ shape(info.child),
        .pointer => |info| "[]" ++ shape(info.child),
        .array => |info| std.fmt.comptimePrint("[{d}]", .{info.len}) ++ shape(info.child),
        else => @typeName(T),
    };
}

test "a session file keeps its content through a write and a load" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var file = try create(gpa, io, tree.root, null);
    defer file.close(io, .delete);
    try std.testing.expect(std.mem.startsWith(u8, file.path, tree.root));

    var loaded = try file.load(gpa, io);
    try std.testing.expect(loaded == .missing);

    const arguments = "{\"prompt\":\"Review.\"}";
    const agent: core.Tool.Agent = .{
        .model = "a/reviewer",
        .effort = .high,
        .context = .{ .tokens = 45_000, .window = 128_000 },
    };
    const records = [_]Transcript.Saved{
        .{
            .id = 3,
            .survives_discard = false,
            .work = null,
            .source = .{ .user = "Fix the test." },
        },
        .{
            .id = 4,
            .survives_discard = false,
            .work = null,
            .source = .{ .tool_result = .{
                .name = "subagent",
                .agent = agent,
                .description = .{ .subject = null },
                .arguments = arguments,
                .output = .{},
                .started_ms = 5,
            } },
        },
    };
    const content: Content = .{
        .awake_ms = 5,
        .durable = .{
            .items = &.{.{ .message = .{ .role = .user, .text = "Fix the test." } }},
            .cache_key = "key",
            .prompts = &.{.{ .item = 0, .turn = 0 }},
            .turn_count = 1,
            .measured = null,
        },
        .records = &records,
        .turns = &.{},
        .account = "openai",
        .model = null,
        .effort = .high,
        .context_tokens = null,
        .offer = .removal,
        .waiting = &.{"Also."},
        .draft = "Next",
        .verbose = true,
        .raw = true,
    };
    const bytes = try encode(gpa, &content);
    defer gpa.free(bytes);
    try file.write(io, bytes);
    loaded = try file.load(gpa, io);
    defer loaded.content.deinit();
    const value = &loaded.content.value;
    try std.testing.expectEqualStrings("Fix the test.", value.records[0].source.user);
    const result = &value.records[1].source.tool_result;
    try std.testing.expectEqualStrings(arguments, result.arguments);
    try std.testing.expectEqualDeep(agent, result.agent.?);
    try std.testing.expectEqualStrings("Also.", value.waiting[0]);
    try std.testing.expect(value.offer.? == .removal);

    const stat = try std.Io.Dir.cwd().statFile(io, file.path, .{});
    const mode = stat.permissions.toMode() & 0o777;
    try std.testing.expectEqual(@as(std.posix.mode_t, file_mode), mode);
}

test "earlier session formats keep the subagent model and effort and the server account" {
    const gpa = std.testing.allocator;
    const body =
        \\{"awake_ms":0,"durable":{"items":[],"cache_key":"key","prompts":[],
        \\"turn_count":0,"measured":null},"records":[{"id":1,"survives_discard":false,
        \\"work":null,"source":{"tool_result":{"name":"subagent","description":{"subject":null},
        \\"output":{"content":"Done.","conditions":[],"measures":{}},"started_ms":0,
        \\"arguments":"{}","agent":{"model":"a/m","effort":"low"}}}},
        \\{"id":2,"survives_discard":false,"work":null,"source":{"event":{"account_active":11}}}],
        \\"turns":[],"account":null,"model":null,"effort":"high","context_tokens":null,
        \\"offer":null,"waiting":[],"draft":"","verbose":true,"raw":false}
    ;
    const versions = [_]u64{ 4291891260485325583, 12454414431020231092, 2863142956749780022 };
    for (versions) |version| {
        const bytes = try gpa.print("{{\"format\":{d},\"checksum\":{d}}}\n{s}", .{
            version, checksumOf(body), body,
        });
        defer gpa.free(bytes);
        const loaded = try decode(gpa, bytes);
        try std.testing.expectEqual(.content, std.meta.activeTag(loaded));
        defer loaded.content.deinit();
        const records = loaded.content.value.records;
        const agent = records[0].source.tool_result.agent.?;
        try std.testing.expectEqualStrings("a/m", agent.model);
        try std.testing.expectEqual(.low, agent.effort);
        try std.testing.expect(agent.context == null);
        const account = records[1].source.event.account_active;
        try std.testing.expectEqualStrings("server", accounts.Account.table[account].id);
    }
}

test "a session saved with the previous name keeps its handoff note" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkPreviousHandoff,
        .{},
    );
}

fn checkPreviousHandoff(gpa: std.mem.Allocator) !void {
    const body =
        \\{"awake_ms":0,"durable":{"items":[],"cache_key":"key","prompts":[],
        \\"turn_count":0,"measured":null},"records":[{"id":1,"survives_discard":false,
        \\"work":null,"source":{"user_note":{"context":{"handover":{}}}}}],
        \\"turns":[],"account":null,"model":null,"effort":"high","context_tokens":null,
        \\"offer":null,"waiting":[],"draft":"","verbose":true,"raw":false}
    ;
    const bytes = try gpa.print("{{\"format\":15352198524711318779,\"checksum\":{d}}}\n{s}", .{
        checksumOf(body), body,
    });
    defer gpa.free(bytes);
    const loaded = try decode(gpa, bytes);
    try std.testing.expectEqual(.content, std.meta.activeTag(loaded));
    defer loaded.content.deinit();
    try std.testing.expect(loaded.content.value.records[0].source.user_note.context == .handoff);
}

test "a run id cannot select a path or replace another session" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidRunId, create(gpa, io, tree.root, "../other"));
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRunFile,
        .{tree.root},
    );
    const path = ".drinky/sessions/0123456789abcdef.json";
    try tree.write(path, "keep");
    try std.testing.expectError(
        error.PathAlreadyExists,
        create(gpa, io, tree.root, "0123456789abcdef"),
    );
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tree.tmp.dir.readFile(io, path, &buffer));
    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, path ++ ".lock", .{}));
}

fn checkRunFile(gpa: std.mem.Allocator, home: []const u8) !void {
    var file = try create(gpa, std.testing.io, home, "0123456789abcdef");
    defer file.close(std.testing.io, .release);
}

test "a claim never deletes a lock file that already exists" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    try tree.write("example.json.lock", "other lock");
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkClaim,
        .{try tree.path("example.json")},
    );
    var buffer: [32]u8 = undefined;
    const text = try tree.tmp.dir.readFile(io, "example.json.lock", &buffer);
    try std.testing.expectEqualStrings("other lock", text);
}

fn checkClaim(gpa: std.mem.Allocator, path: []const u8) !void {
    var file = (try claim(gpa, std.testing.io, path)).?;
    file.close(std.testing.io, .release);
}

test "closing a session preserves a replacement at the lock path" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    var file = (try claim(std.testing.allocator, io, try tree.path("example.json"))).?;
    {
        defer file.close(io, .release);
        try tree.tmp.dir.deleteFile(io, "example.json.lock");
        try tree.write("example.json.lock", "replacement");
    }
    try tree.tmp.dir.access(io, "example.json.lock", .{});
}

test "a session save preserves an existing temporary file beside the session" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try tree.write("example.json.tmp", "other draft");
    var file = (try claim(gpa, io, try tree.path("example.json"))).?;
    defer file.close(io, .delete);
    try file.write(io, "new session");
    var buffer: [32]u8 = undefined;
    const text = try tree.tmp.dir.readFile(io, "example.json.tmp", &buffer);
    try std.testing.expectEqualStrings("other draft", text);
    try std.testing.expectEqualStrings(
        "new session",
        try tree.tmp.dir.readFile(io, "example.json", &buffer),
    );
}

test "a claim rejects a lock that lost its path during acquisition" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write("example.json.lock", "");
    var vtable = std.testing.io.vtable.*;
    vtable.dirOpenFile = openUnlinkedLock;
    const io: std.Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var claimed = try claim(std.testing.allocator, io, try tree.path("example.json"));
    defer if (claimed) |*file| file.close(io, .release);
    try std.testing.expect(claimed == null);
}

fn openUnlinkedLock(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.OpenFileOptions,
) std.Io.File.OpenError!std.Io.File {
    const file = try std.testing.io.vtable.dirOpenFile(userdata, dir, path, options);
    dir.deleteFile(std.testing.io, path) catch unreachable;
    return file;
}

test "a save retries after both the rename and the temporary file cleanup fail" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    var vtable = io.vtable.*;
    vtable.dirRename = testing.refuseRename;
    vtable.dirDeleteFile = refuseDelete;
    const blocked: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    for ([_]?[]const u8{ null, "0123456789abcdef" }) |id| {
        var file = try create(std.testing.allocator, io, tree.root, id);
        defer file.close(io, .delete);
        try std.testing.expectError(error.AccessDenied, file.write(blocked, "first"));
        try file.write(io, "retry");
    }
}

test "a run does not delete a replacement at its temporary path on retry" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const io = std.testing.io;
    var file = try create(std.testing.allocator, io, tree.root, "0123456789abcdef");
    defer file.close(io, .release);
    var vtable = io.vtable.*;
    vtable.dirRename = testing.refuseRename;
    vtable.dirDeleteFile = refuseDelete;
    const blocked: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    try std.testing.expectError(error.AccessDenied, file.write(blocked, "first"));
    const temporary = ".drinky/sessions/0123456789abcdef.json.tmp";
    try tree.tmp.dir.deleteFile(io, temporary);
    try tree.write(temporary, "keep");
    try std.testing.expectError(error.PathAlreadyExists, file.write(io, "retry"));
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tree.tmp.dir.readFile(io, temporary, &buffer));
}

fn refuseDelete(_: ?*anyopaque, _: std.Io.Dir, _: []const u8) std.Io.Dir.DeleteFileError!void {
    return error.AccessDenied;
}

test "a second claim of a session file finds the lock of the first" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var first = try create(gpa, io, tree.root, null);
    defer first.close(io, .delete);
    try std.testing.expect(try claim(gpa, io, first.path) == null);
}

test "a file of another format or with broken JSON loads as foreign or unreadable" {
    const gpa = std.testing.allocator;
    const foreign = try decode(gpa, "{\"format\":1,\"durable\":{}}");
    try std.testing.expect(foreign == .foreign);
    const broken = try decode(gpa, "{\"format\":");
    try std.testing.expect(broken == .unreadable);
    var bytes: [128]u8 = undefined;
    const partial = try decode(gpa, try std.fmt.bufPrint(
        &bytes,
        "{{\"format\":{d},\"checksum\":{d}}}\n{{}}",
        .{ format, checksumOf("{}") },
    ));
    try std.testing.expectEqualStrings("MissingField", partial.unreadable);
}

test "a sweep deletes the unlocked session files older than the retention" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var held = try create(gpa, io, tree.root, null);
    defer held.close(io, .delete);
    try held.write(io, "{}");
    const old = ".drinky/sessions/00000000000000aa.json";
    try tree.write(old, "{}");
    try tree.write(old ++ temporary_suffix, "{");
    try tree.write(".drinky/sessions/notes.txt", "keep");
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const age_ms = 5 * std.time.ms_per_day;
    for ([_][]const u8{ try tree.path(old), held.path }) |path| {
        var file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{
            .new = .fromNanoseconds(@as(i96, now_ms - age_ms) * std.time.ns_per_ms),
        } });
    }
    try sweep(gpa, io, tree.root, 7, now_ms);
    try tree.tmp.dir.access(io, old, .{});
    try sweep(gpa, io, tree.root, 3, now_ms);
    for ([_][]const u8{ old, old ++ lock_suffix, old ++ temporary_suffix }) |stale| {
        try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, stale, .{}));
    }
    try std.Io.Dir.cwd().access(io, held.path, .{});
    try tree.tmp.dir.access(io, ".drinky/sessions/notes.txt", .{});
}

test "a sweep keeps a session on a metadata error but removes an orphaned temporary file" {
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const path = ".drinky/sessions/0123456789abcdef.json";
    const temporary = path ++ temporary_suffix;
    try tree.write(path, "{}");
    try tree.write(temporary, "{");
    {
        const file = try tree.tmp.dir.openFile(io, temporary, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(0) } });
    }
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var vtable = io.vtable.*;
    vtable.dirStatFile = denySessionStat;
    try sweep(gpa, .{ .userdata = io.userdata, .vtable = &vtable }, tree.root, 7, now_ms);
    try tree.tmp.dir.access(io, path, .{});
    try tree.tmp.dir.access(io, temporary, .{});

    try tree.tmp.dir.deleteFile(io, path);
    try sweep(gpa, io, tree.root, 7, now_ms);
    try std.testing.expectError(error.FileNotFound, tree.tmp.dir.access(io, temporary, .{}));
}

fn denySessionStat(
    userdata: ?*anyopaque,
    dir: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    if (std.mem.endsWith(u8, path, name_suffix)) return error.AccessDenied;
    return std.testing.io.vtable.dirStatFile(userdata, dir, path, options);
}
