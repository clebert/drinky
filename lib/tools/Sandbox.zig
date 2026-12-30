const std = @import("std");
const builtin = @import("builtin");
const core = @import("core");

const Sandbox = @This();

directories: []const []const u8,
files: []const []const u8,
protected: []const []const u8,
run_files: ?RunFiles = null,

pub const RunFiles = struct {
    directory: []const u8,
    id_bytes: usize,
    suffixes: []const []const u8,

    pub const environment = "DRINKY_RUN_ID";

    fn availablePaths(
        self: *const RunFiles,
        arena: std.mem.Allocator,
        io: std.Io,
        id: []const u8,
    ) error{ OutOfMemory, Canceled }!?[]const []const u8 {
        const paths = try arena.alloc([]const u8, self.suffixes.len);
        for (paths, self.suffixes) |*path, suffix| {
            path.* = try arena.print("{s}/{s}{s}", .{ self.directory, id, suffix });
            _ = std.Io.Dir.cwd().statFile(io, path.*, .{ .follow_symlinks = false }) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    error.Canceled => return error.Canceled,
                    else => return null,
                };
            return null;
        }
        return paths;
    }
};

pub const Access = enum { writable, outside, protected };

pub const available = switch (builtin.os.tag) {
    .macos => true,
    else => false,
};

const executable = "/usr/bin/sandbox-exec";

const devices = [_][]const u8{
    "/dev/null", "/dev/zero", "/dev/tty", "/dev/dtracehelper", "/dev/ptmx",
};

const device_patterns = [_][]const u8{ "^/dev/fd/", "^/dev/ttys[0-9]+$" };

const regex_special = "\\.^$|?*+()[]{}";

const replacement_name_digits = 2 * @sizeOf(@FieldType(std.Io.File.Atomic, "file_basename_hex"));

const darwin = struct {
    extern "c" fn sandbox_check(
        process_id: std.c.pid_t,
        operation: ?[*:0]const u8,
        filter: c_int,
        ...,
    ) c_int;
};

pub fn inherited() bool {
    return switch (builtin.os.tag) {
        .macos => darwin.sandbox_check(std.c.getpid(), null, 0) != 0,
        else => false,
    };
}

pub fn access(self: *const Sandbox, path: []const u8) Access {
    for (self.protected) |file| {
        if (std.ascii.eqlIgnoreCase(file, path)) return .protected;
    }
    for (self.directories) |directory| {
        if (contains(&.{ .directory = directory, .path = path })) return .writable;
    }
    for (self.files) |file| {
        if (std.mem.eql(u8, file, path)) return .writable;
    }
    return .outside;
}

pub fn argv(
    self: *const Sandbox,
    arena: std.mem.Allocator,
    io: std.Io,
    program: []const ?[*:0]const u8,
    run_id: ?[]const u8,
) error{ OutOfMemory, Canceled }![:null]?[*:0]const u8 {
    const paths = if (run_id) |id| try self.run_files.?.availablePaths(arena, io, id) else null;
    var profile: std.Io.Writer.Allocating = .init(arena);
    self.writeProfile(&profile.writer, paths) catch return error.OutOfMemory;
    const text = try profile.toOwnedSliceSentinel(0);
    const wrapped = try arena.allocSentinel(?[*:0]const u8, program.len + 3, null);
    wrapped[0] = executable;
    wrapped[1] = "-p";
    wrapped[2] = text.ptr;
    @memcpy(wrapped[3..], program);
    return wrapped;
}

fn contains(options: *const struct { directory: []const u8, path: []const u8 }) bool {
    const directory = options.directory;
    const path = options.path;
    if (!std.mem.startsWith(u8, path, directory)) return false;
    if (path.len == directory.len) return true;
    return std.mem.endsWith(u8, directory, "/") or path[directory.len] == '/';
}

fn writeProfile(
    self: *const Sandbox,
    writer: *std.Io.Writer,
    run_paths: ?[]const []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("(version 1)\n(allow default)\n(deny file-write*)\n");
    if (run_paths) |paths| {
        try writer.writeAll("(allow file-write-create\n");
        try writeFilter(writer, "literal", self.run_files.?.directory);
        try writer.writeAll(")\n(allow file-write*\n");
        for (paths) |path| try writeFilter(writer, "literal", path);
        try writer.writeAll(")\n");
    }
    try writer.writeAll("(allow file-write*\n");
    for (devices) |device| try writeFilter(writer, "literal", device);
    for (device_patterns) |pattern| try writeFilter(writer, "regex", pattern);
    for (self.directories) |directory| try writeFilter(writer, "subpath", directory);
    for (self.files, 0..) |file, index| {
        try writeFilter(writer, "literal", file);
        const parent = std.Io.Dir.path.dirname(file).?;
        const repeated = for (self.files[0..index]) |earlier| {
            if (std.mem.eql(u8, std.Io.Dir.path.dirname(earlier).?, parent)) break true;
        } else false;
        if (repeated) continue;
        try writer.writeAll("  (regex \"^");
        try writeRegexQuoted(writer, std.mem.trimEnd(u8, parent, "/"));
        try writer.writeByte('/');
        for (0..replacement_name_digits) |_| try writer.writeAll("[0-9a-f]");
        try writer.writeAll("$\")\n");
    }
    try writer.writeAll(")\n");
    if (self.protected.len == 0) return;
    try writer.writeAll("(deny file-write*\n");
    for (self.protected) |file| {
        try writer.writeAll("  (regex \"^");
        for (file) |byte| {
            if (std.ascii.isAlphabetic(byte)) {
                try writer.print("[{c}{c}]", .{ std.ascii.toLower(byte), std.ascii.toUpper(byte) });
            } else try writeRegexQuoted(writer, &.{byte});
        }
        try writer.writeAll("$\")\n");
    }
    try writer.writeAll(")\n");
}

fn writeFilter(
    writer: *std.Io.Writer,
    comptime kind: []const u8,
    path: []const u8,
) std.Io.Writer.Error!void {
    try writer.writeAll("  (" ++ kind ++ " \"");
    try writeQuoted(writer, path);
    try writer.writeAll("\")\n");
}

fn writeQuoted(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| {
        if (byte == '\\' or byte == '"') try writer.writeByte('\\');
        try writer.writeByte(byte);
    }
}

fn writeRegexQuoted(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    for (text) |byte| {
        if (std.mem.findScalar(u8, regex_special, byte) != null) try writer.writeAll("\\\\");
        try writeQuoted(writer, &.{byte});
    }
}

test "only the subagent profile grants the named files and creation of their directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkRunProfile,
        .{root},
    );
}

fn checkRunProfile(gpa: std.mem.Allocator, root: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const sandbox: Sandbox = .{
        .directories = &.{},
        .files = &.{},
        .protected = &.{},
        .run_files = .{
            .directory = try allocator.print("{s}/a\"b/sessions", .{root}),
            .id_bytes = 8,
            .suffixes = &.{ ".json", ".json.lock", ".json.tmp" },
        },
    };
    const bash = try sandbox.argv(allocator, io, &.{"bash"}, null);
    try std.testing.expect(std.mem.find(u8, std.mem.span(bash[2].?), "sessions") == null);
    const run = try sandbox.argv(allocator, io, &.{"drinky"}, "1234567890abcdef");
    const profile = std.mem.span(run[2].?);
    const backslashes_doubled = try std.mem.replaceOwned(u8, allocator, root, "\\", "\\\\");
    const quoted_root = try std.mem.replaceOwned(u8, allocator, backslashes_doubled, "\"", "\\\"");
    const directory = try allocator.print("{s}/a\\\"b/sessions", .{quoted_root});
    try std.testing.expectEqual(4, std.mem.count(u8, profile, directory));
    const create = try allocator.print(
        "(allow file-write-create\n  (literal \"{s}\")\n)",
        .{directory},
    );
    try std.testing.expect(std.mem.find(u8, profile, create) != null);
    for ([_][]const u8{ ".json", ".json.lock", ".json.tmp" }) |suffix| {
        const rule = try allocator.print(
            "(literal \"{s}/1234567890abcdef{s}\")",
            .{ directory, suffix },
        );
        try std.testing.expect(std.mem.find(u8, profile, rule) != null);
    }
}

test "an occupied run path prevents all additional sandbox permissions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    const suffixes = [_][]const u8{ ".json", ".json.lock", ".json.tmp" };
    const sandbox: Sandbox = .{
        .directories = &.{},
        .files = &.{},
        .protected = &.{},
        .run_files = .{ .directory = root, .id_bytes = 8, .suffixes = &suffixes },
    };
    const id = "1234567890abcdef";
    for (suffixes) |suffix| {
        const path = try arena.allocator().print("{s}{s}", .{ id, suffix });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "other" });
        const run = try sandbox.argv(arena.allocator(), io, &.{"drinky"}, id);
        try std.testing.expect(std.mem.find(u8, std.mem.span(run[2].?), root) == null);
        try tmp.dir.deleteFile(io, path);
    }
}

test "a sandbox allows its directories and its exact files, but no protected file in them" {
    const sandbox: Sandbox = .{
        .directories = &.{ "/work/repo", "/tmp/" },
        .files = &.{"/home/.drinky/auth.json"},
        .protected = &.{ "/work/repo/sandbox.json", "/home/.drinky/sandbox.json" },
    };
    const cases = [_]struct { path: []const u8, access: Access }{
        .{ .path = "/work/repo", .access = .writable },
        .{ .path = "/work/repo/src/a.zig", .access = .writable },
        .{ .path = "/work/repository", .access = .outside },
        .{ .path = "/work", .access = .outside },
        .{ .path = "/tmp/a", .access = .writable },
        .{ .path = "/tmpa", .access = .outside },
        .{ .path = "/home/.drinky/auth.json", .access = .writable },
        .{ .path = "/home/.drinky/auth.json.bak", .access = .outside },
        .{ .path = "/home/.drinky", .access = .outside },
        .{ .path = "/work/repo/sandbox.json", .access = .protected },
        .{ .path = "/work/repo/SANDBOX.json", .access = .protected },
        .{ .path = "/work/repo/sandbox.json.bak", .access = .writable },
        .{ .path = "/home/.drinky/sandbox.json", .access = .protected },
    };
    for (cases) |case| try std.testing.expectEqual(case.access, sandbox.access(case.path));
}
