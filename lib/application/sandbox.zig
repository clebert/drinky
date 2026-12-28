const std = @import("std");
const builtin = @import("builtin");

const accounts = @import("accounts");
const tools = @import("tools");

const project = @import("project.zig");
const Record = @import("Record.zig");
const Reports = @import("Reports.zig");
const SessionFile = @import("SessionFile.zig");
const testing = @import("testing.zig");

const shared_temporary_directory = "/tmp";

const home_caches = [_][]const u8{ ".cache/zig", ".npm" };

pub const writable_directories_max = 32;

const link_hops_max = 40;

const Options = struct {
    directories: *const accounts.json_store.Directories,
    root: []const u8,
    environ: std.process.Environ,
};

pub const Policy = struct {
    sandbox: ?tools.Sandbox,
    reports: Reports,
};

const File = struct {
    writable_directories: []const []const u8 = &.{},
};

const Configured = struct {
    path: []const u8,
    home: []const u8,
};

const Parsed = struct {
    keys: []const []const u8,
    file: File,
};

const Entry = union(enum) {
    path: []const u8,
    invalid: Record.Event.SandboxReport.Reason,
};

const darwin = struct {
    const cs_darwin_user_cache_dir = 65538;

    extern "c" fn confstr(name: c_int, buffer: [*]u8, length: usize) usize;
};

pub fn policy(
    arena: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) error{ OutOfMemory, Canceled }!Policy {
    var reports: Reports = .{ .subject = .sandbox };
    if (!tools.Sandbox.available) return .{ .sandbox = null, .reports = reports };
    const cwd = options.directories.working_directory;
    var directories: std.ArrayList([]const u8) = .empty;
    try directories.append(arena, options.root);
    const maybe_git = try project.gitDirectory(arena, io, options.root);
    const maybe_temporary = options.environ.getPosix("TMPDIR");
    const maybe_cache = try userCacheDirectory(arena);
    for ([_]?[]const u8{ maybe_git, maybe_temporary, shared_temporary_directory, maybe_cache }) |
        maybe_directory,
    | {
        const directory = maybe_directory orelse continue;
        const real = try realPath(arena, io, directory) orelse continue;
        try directories.append(arena, real);
    }
    const home = try physicalPath(
        arena,
        io,
        try std.Io.Dir.path.resolve(arena, &.{ cwd, options.directories.home }),
    );
    for (home_caches) |cache| try directories.append(
        arena,
        try physicalPath(arena, io, try std.Io.Dir.path.join(arena, &.{ home, cache })),
    );
    const configured: Configured = .{
        .path = try accounts.json_store.locate(arena, options.directories, .sandbox),
        .home = home,
    };
    try addConfigured(arena, io, &configured, &directories, &reports);

    var files: std.ArrayList([]const u8) = .empty;
    var protected: std.ArrayList([]const u8) = .empty;
    const located: accounts.json_store.Directories = .{ .working_directory = cwd, .home = home };
    for (std.enums.values(accounts.json_store.Name)) |name| switch (toolAccess(name)) {
        .unlisted => {},
        .plain => try files.append(arena, try storePath(arena, io, &located, name)),
        .locked => {
            const path = try storePath(arena, io, &located, name);
            try files.append(arena, path);
            try files.append(arena, try accounts.json_store.lockPath(arena, path));
            if (name == .auth) for (&accounts.Account.table) |*account| {
                if (!accounts.Registry.refreshes(account)) continue;
                try files.append(arena, try accounts.oauth.store.refreshLockPath(arena, &.{
                    .path = path,
                    .account = account.id,
                }));
            };
        },
        .protected => try appendLinkChain(
            arena,
            io,
            try storePath(arena, io, &located, name),
            &protected,
        ),
    };
    const sessions = try SessionFile.directory(arena, home);
    return .{
        .sandbox = .{
            .directories = directories.items,
            .files = files.items,
            .protected = protected.items,
            .run_files = SessionFile.runFiles(try physicalPath(arena, io, sessions)),
        },
        .reports = reports,
    };
}

const Access = enum { unlisted, plain, locked, protected };

fn toolAccess(name: accounts.json_store.Name) Access {
    return switch (name) {
        .auth, .models => .locked,
        .config => .plain,
        .sandbox => .protected,
        .metadata, .state => .unlisted,
    };
}

fn storePath(
    arena: std.mem.Allocator,
    io: std.Io,
    located: *const accounts.json_store.Directories,
    name: accounts.json_store.Name,
) error{ OutOfMemory, Canceled }![]const u8 {
    return physicalParent(arena, io, try accounts.json_store.locate(arena, located, name));
}

fn physicalParent(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{ OutOfMemory, Canceled }![]const u8 {
    const parent = std.Io.Dir.path.dirname(path) orelse return path;
    return std.Io.Dir.path.join(
        arena,
        &.{ try physicalPath(arena, io, parent), std.Io.Dir.path.basename(path) },
    );
}

fn appendLinkChain(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    chain: *std.ArrayList([]const u8),
) error{ OutOfMemory, Canceled }!void {
    var current = path;
    for (0..link_hops_max) |_| {
        for (chain.items) |item| {
            if (std.mem.eql(u8, item, current)) return;
        }
        try chain.append(arena, current);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = std.Io.Dir.cwd().readLink(io, current, &buffer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return,
        };
        const parent = std.Io.Dir.path.dirname(current) orelse return;
        const target = try std.Io.Dir.path.resolve(arena, &.{ parent, buffer[0..length] });
        current = try physicalParent(arena, io, target);
    }
}

fn addConfigured(
    arena: std.mem.Allocator,
    io: std.Io,
    configured: *const Configured,
    directories: *std.ArrayList([]const u8),
    reports: *Reports,
) error{ OutOfMemory, Canceled }!void {
    const path = configured.path;
    const file = try readFile(arena, io, path, reports) orelse return;
    const entries = file.writable_directories;
    if (entries.len > writable_directories_max) try reports.add(arena, &.{ .sandbox_report = .{
        .entries_capped = .{ .path = path, .limit = writable_directories_max },
    } });
    for (entries[0..@min(entries.len, writable_directories_max)]) |entry| {
        const resolved = switch (try entryPath(arena, configured, entry)) {
            .path => |resolved| resolved,
            .invalid => |reason| {
                try reports.add(arena, &.{ .sandbox_report = .{ .entry_invalid = .{
                    .path = path,
                    .entry = entry,
                    .reason = reason,
                } } });
                continue;
            },
        };
        const physical = try physicalPath(arena, io, resolved);
        const listed = for (directories.items) |directory| {
            if (std.mem.eql(u8, directory, physical)) break true;
        } else false;
        if (!listed) try directories.append(arena, physical);
    }
}

fn readFile(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    reports: *Reports,
) error{ OutOfMemory, Canceled }!?File {
    const parsed = parseFile(arena, io, path) catch |err| {
        switch (err) {
            error.OutOfMemory, error.Canceled => |known| return known,
            error.FileNotFound => if (!try isLink(io, path)) return null,
            else => {},
        }
        try reports.add(arena, &.{ .sandbox_report = .{
            .unread = .{ .path = path, .cause = @errorName(err) },
        } });
        return null;
    };
    for (parsed.keys) |key| {
        if (std.meta.stringToEnum(std.meta.FieldEnum(File), key) != null) continue;
        try reports.add(arena, &.{ .sandbox_report = .{
            .key_unknown = .{ .path = path, .key = key },
        } });
    }
    return parsed.file;
}

fn isLink(io: std.Io, path: []const u8) error{Canceled}!bool {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    _ = std.Io.Dir.cwd().readLink(io, path, &buffer) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return false,
    };
    return true;
}

fn parseFile(arena: std.mem.Allocator, io: std.Io, path: []const u8) !Parsed {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    const source = try std.json.parseFromSliceLeaky(std.json.Value, arena, data, .{});
    const object = switch (source) {
        .object => |object| object,
        else => return error.UnexpectedToken,
    };
    return .{
        .keys = object.keys(),
        .file = try std.json.parseFromValueLeaky(
            File,
            arena,
            source,
            .{ .ignore_unknown_fields = true },
        ),
    };
}

fn entryPath(
    arena: std.mem.Allocator,
    configured: *const Configured,
    entry: []const u8,
) error{OutOfMemory}!Entry {
    if (std.mem.findScalar(u8, entry, 0) != null) return .{ .invalid = .nul };
    if (std.mem.startsWith(u8, entry, "~/")) return .{ .path = try std.Io.Dir.path.resolve(
        arena,
        &.{ configured.home, std.mem.trimStart(u8, entry[1..], "/") },
    ) };
    if (std.mem.startsWith(u8, entry, "/"))
        return .{ .path = try std.Io.Dir.path.resolve(arena, &.{entry}) };
    return .{ .invalid = .relative };
}

fn userCacheDirectory(arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    switch (builtin.os.tag) {
        .macos => {},
        else => return null,
    }
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = darwin.confstr(darwin.cs_darwin_user_cache_dir, &buffer, buffer.len);
    if (length <= 1 or length > buffer.len) return null;
    return try arena.dupe(u8, buffer[0 .. length - 1]);
}

fn physicalPath(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{ OutOfMemory, Canceled }![]const u8 {
    var existing = path;
    for (0..std.Io.Dir.max_path_bytes) |_| {
        if (try realPath(arena, io, existing)) |real| {
            const rest = std.mem.trimStart(u8, path[existing.len..], "/");
            if (rest.len == 0) return real;
            return std.Io.Dir.path.join(arena, &.{ real, rest });
        }
        existing = std.Io.Dir.path.dirname(existing) orelse return path;
    }
    return path;
}

fn realPath(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (path.len == 0) return null;
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

test "the sandbox of a worktree holds its root, its Git directory, caches, and Drinky files" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.write("repo/.git/worktrees/next/commondir", "../..\n");
    try tree.write("next/.git", "gitdir: ../repo/.git/worktrees/next\n");
    try tree.directory("home/.drinky");
    try tree.directory("temporary");
    const root = try tree.path("next");
    const temporary_entry =
        try arena.allocator().printSentinel("TMPDIR={s}/temporary/", .{tree.root}, 0);
    const entries = [_:null]?[*:0]const u8{temporary_entry.ptr};

    const sandbox = (try policy(arena.allocator(), std.testing.io, &.{
        .directories = &.{ .working_directory = root, .home = "../home" },
        .root = root,
        .environ = .{ .block = .{ .slice = &entries } },
    })).sandbox.?;

    const real_temporary = try std.Io.Dir.cwd().realPathFileAlloc(
        std.testing.io,
        shared_temporary_directory,
        arena.allocator(),
    );
    const expected_directories = [_]?[]const u8{
        root,
        try tree.path("repo/.git"),
        try tree.path("temporary"),
        real_temporary,
        null,
        try tree.path("home/.cache/zig"),
        try tree.path("home/.npm"),
    };
    try std.testing.expectEqual(expected_directories.len, sandbox.directories.len);
    for (expected_directories, sandbox.directories) |maybe_expected, directory| {
        const expected = maybe_expected orelse {
            try std.testing.expect(std.mem.startsWith(u8, directory, "/private/var/folders/"));
            try std.testing.expect(std.mem.endsWith(u8, directory, "/C"));
            continue;
        };
        try std.testing.expectEqualStrings(expected, directory);
    }
    const expected_files = [_][]const u8{
        try tree.path("home/.drinky/auth.json"),
        try tree.path("home/.drinky/auth.json.lock"),
        try tree.path("home/.drinky/auth.json.anthropic-claude.lock"),
        try tree.path("home/.drinky/auth.json.openai-chatgpt.lock"),
        try tree.path("home/.drinky/auth.json.openai-codex.lock"),
        try tree.path("home/.drinky/auth.json.xai-grok.lock"),
        try tree.path("home/.drinky/config.json"),
        try tree.path("home/.drinky/models.json"),
        try tree.path("home/.drinky/models.json.lock"),
    };
    try std.testing.expectEqual(expected_files.len, sandbox.files.len);
    for (expected_files, sandbox.files) |expected, file|
        try std.testing.expectEqualStrings(expected, file);
    const runs = sandbox.run_files.?;
    try std.testing.expectEqualStrings(try tree.path("home/.drinky/sessions"), runs.directory);
    try std.testing.expectEqual(8, runs.id_bytes);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ ".json", ".json.lock", ".json.tmp" }),
        runs.suffixes,
    );
}

test "an empty TMPDIR adds no writable directory" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("work");
    const root = try tree.path("work");
    const entries = [_:null]?[*:0]const u8{"TMPDIR="};
    const environs = [_]std.process.Environ{ .{ .block = .{ .slice = &entries } }, .empty };
    var lists: [environs.len][]const []const u8 = undefined;
    for (environs, &lists) |environ, *list| {
        const sandbox = (try policy(arena.allocator(), std.testing.io, &.{
            .directories = &.{ .working_directory = root, .home = root },
            .root = root,
            .environ = environ,
        })).sandbox.?;
        list.* = sandbox.directories;
    }

    try std.testing.expectEqual(lists[1].len, lists[0].len);
    for (lists[1], lists[0]) |expected, directory|
        try std.testing.expectEqualStrings(expected, directory);
}

test "linked directories of the home become real paths, and a linked store file stays put" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("work");
    try tree.directory("store");
    try tree.directory("npm");
    try tree.directory("cache");
    try tree.directory("home");
    try tree.link("../store", "home/.drinky", .{ .is_directory = true });
    try tree.link("../npm", "home/.npm", .{ .is_directory = true });
    try tree.link("../cache", "home/.cache", .{ .is_directory = true });
    try tree.write("secret/auth.json", "{}");
    try tree.link("../secret/auth.json", "store/auth.json", .{});
    const root = try tree.path("work");

    const sandbox = (try policy(arena.allocator(), std.testing.io, &.{
        .directories = &.{ .working_directory = root, .home = try tree.path("home") },
        .root = root,
        .environ = .empty,
    })).sandbox.?;

    try std.testing.expectEqualStrings(try tree.path("store/auth.json"), sandbox.files[0]);
    try std.testing.expectEqualStrings(try tree.path("store/auth.json.lock"), sandbox.files[1]);
    for ([_][]const u8{ try tree.path("npm"), try tree.path("cache/zig") }) |expected| {
        const listed = for (sandbox.directories) |directory| {
            if (std.mem.eql(u8, directory, expected)) break true;
        } else false;
        try std.testing.expect(listed);
    }
}

test "a cancel during the sandbox setup reaches the caller" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const canceling: tools.testing.CancelIo = .init(.real_path);
    try std.testing.expectError(error.Canceled, policy(arena.allocator(), canceling.io(), &.{
        .directories = &.{ .working_directory = "/work", .home = "/home" },
        .root = "/work",
        .environ = .empty,
    }));
}

test "the sandbox file adds directories after the built-in ones, and the policy protects its link" {
    if (!tools.Sandbox.available) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("work");
    try tree.directory("home/.drinky");
    try tree.write(
        "dotfiles/sandbox.json",
        "{\"writable_directories\":[\"~/.cargo\",\"~/.npm\"]}",
    );
    try tree.link("../../dotfiles/sandbox.json", "home/.drinky/sandbox.json", .{});
    const root = try tree.path("work");

    const result = try policy(arena.allocator(), std.testing.io, &.{
        .directories = &.{ .working_directory = root, .home = try tree.path("home") },
        .root = root,
        .environ = .empty,
    });

    try std.testing.expectEqual(@as(usize, 0), result.reports.events().len);
    const sandbox = result.sandbox.?;
    const last = sandbox.directories.len - 1;
    try std.testing.expectEqualStrings(try tree.path("home/.npm"), sandbox.directories[last - 1]);
    try std.testing.expectEqualStrings(try tree.path("home/.cargo"), sandbox.directories[last]);
    const expected_protected = [_][]const u8{
        try tree.path("home/.drinky/sandbox.json"),
        try tree.path("dotfiles/sandbox.json"),
    };
    try std.testing.expectEqual(expected_protected.len, sandbox.protected.len);
    for (expected_protected, sandbox.protected) |expected, file|
        try std.testing.expectEqualStrings(expected, file);
}

test "a protected link chain holds each link and the missing target" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("home/.drinky");
    try tree.directory("dotfiles");
    try tree.link("../../dotfiles/current.json", "home/.drinky/sandbox.json", .{});
    try tree.link("absent.json", "dotfiles/current.json", .{});
    var chain: std.ArrayList([]const u8) = .empty;

    try appendLinkChain(
        arena.allocator(),
        std.testing.io,
        try tree.path("home/.drinky/sandbox.json"),
        &chain,
    );

    const expected_chain = [_][]const u8{
        try tree.path("home/.drinky/sandbox.json"),
        try tree.path("dotfiles/current.json"),
        try tree.path("dotfiles/absent.json"),
    };
    try std.testing.expectEqual(expected_chain.len, chain.items.len);
    for (expected_chain, chain.items) |expected, item|
        try std.testing.expectEqualStrings(expected, item);
}

test "a sandbox file link without its target reports the missing file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("home/.drinky");
    try tree.link("../../dotfiles/sandbox.json", "home/.drinky/sandbox.json", .{});
    const path = try tree.path("home/.drinky/sandbox.json");
    var directories: std.ArrayList([]const u8) = .empty;
    var reports: Reports = .{ .subject = .sandbox };

    try addConfigured(arena.allocator(), std.testing.io, &.{
        .path = path,
        .home = try tree.path("home"),
    }, &directories, &reports);

    try std.testing.expectEqual(@as(usize, 0), directories.items.len);
    try std.testing.expectEqual(@as(usize, 1), reports.events().len);
    try std.testing.expectEqualDeep(
        Record.Event{ .sandbox_report = .{ .unread = .{ .path = path, .cause = "FileNotFound" } } },
        reports.events()[0],
    );
}

test "each sandbox file entry becomes one physical directory or a report" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("home/.cargo");
    try tree.directory("store/caches");
    try tree.link("../store", "home/linked", .{ .is_directory = true });
    try tree.write("home/.drinky/sandbox.json",
        \\{"writable_directories":["~/.cargo","~/.cargo/","~/linked/caches",
        \\"~/missing/../later/deeper","relative","~","/absent/./x/..","/a\u0000b",""]}
    );
    const path = try tree.path("home/.drinky/sandbox.json");
    var directories: std.ArrayList([]const u8) = .empty;
    var reports: Reports = .{ .subject = .sandbox };

    try addConfigured(arena.allocator(), std.testing.io, &.{
        .path = path,
        .home = try tree.path("home"),
    }, &directories, &reports);

    const expected_directories = [_][]const u8{
        try tree.path("home/.cargo"),
        try tree.path("store/caches"),
        try tree.path("home/later/deeper"),
        "/absent",
    };
    try std.testing.expectEqual(expected_directories.len, directories.items.len);
    for (expected_directories, directories.items) |expected, directory|
        try std.testing.expectEqualStrings(expected, directory);
    const invalid = [_]struct { entry: []const u8, reason: Record.Event.SandboxReport.Reason }{
        .{ .entry = "relative", .reason = .relative },
        .{ .entry = "~", .reason = .relative },
        .{ .entry = "/a\x00b", .reason = .nul },
        .{ .entry = "", .reason = .relative },
    };
    try std.testing.expectEqual(invalid.len, reports.events().len);
    for (invalid, reports.events()) |expected, event| try std.testing.expectEqualDeep(
        Record.Event{ .sandbox_report = .{ .entry_invalid = .{
            .path = path,
            .entry = expected.entry,
            .reason = expected.reason,
        } } },
        event,
    );
}

test "the sandbox file reports a read error, an unknown key, and the entry cap" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var many: std.Io.Writer.Allocating = .init(arena.allocator());
    try many.writer.writeAll("{\"writable_directories\":[");
    for (0..writable_directories_max + 1) |index|
        try many.writer.print("{s}\"/d{d}\"", .{ if (index == 0) "" else ",", index });
    try many.writer.writeAll("]}");
    var tree: testing.Tree = try .init();
    defer tree.deinit();
    const path = try tree.path("home/.drinky/sandbox.json");
    const cases = [_]struct {
        data: ?[]const u8,
        report: ?Record.Event.SandboxReport,
        count: usize,
    }{
        .{ .data = null, .report = null, .count = 0 },
        .{ .data = "{ not json", .report = .{ .unread = .{
            .path = path,
            .cause = "SyntaxError",
        } }, .count = 0 },
        .{ .data = "[]", .report = .{ .unread = .{
            .path = path,
            .cause = "UnexpectedToken",
        } }, .count = 0 },
        .{ .data = "{\"writable_directories\":\"/d\"}", .report = .{ .unread = .{
            .path = path,
            .cause = "UnexpectedToken",
        } }, .count = 0 },
        .{ .data = "{\"writable_directory\":[\"/d\"]}", .report = .{ .key_unknown = .{
            .path = path,
            .key = "writable_directory",
        } }, .count = 0 },
        .{ .data = many.written(), .report = .{ .entries_capped = .{
            .path = path,
            .limit = writable_directories_max,
        } }, .count = writable_directories_max },
    };
    for (cases) |case| {
        if (case.data) |data| try tree.write("home/.drinky/sandbox.json", data);
        var directories: std.ArrayList([]const u8) = .empty;
        var reports: Reports = .{ .subject = .sandbox };

        try addConfigured(arena.allocator(), std.testing.io, &.{
            .path = path,
            .home = try tree.path("home"),
        }, &directories, &reports);

        try std.testing.expectEqual(case.count, directories.items.len);
        const report = case.report orelse {
            try std.testing.expectEqual(@as(usize, 0), reports.events().len);
            continue;
        };
        try std.testing.expectEqual(@as(usize, 1), reports.events().len);
        try std.testing.expectEqualDeep(
            Record.Event{ .sandbox_report = report },
            reports.events()[0],
        );
    }
}
