const std = @import("std");

const core = @import("core");

const bash = @import("bash.zig");
const Context = @import("Context.zig");
const context_usage = @import("context_usage.zig");
const describe_drinky = @import("describe_drinky.zig");
const edit = @import("edit.zig");
const find = @import("find.zig");
const fs = @import("fs.zig");
const grep = @import("grep.zig");
const output = @import("output.zig");
const read = @import("read.zig");
const search = @import("search.zig");
const SkillGuard = @import("SkillGuard.zig");
const subagent = @import("subagent.zig");
const testing = @import("testing.zig");
const write = @import("write.zig");

const Registry = @This();

pub const subagents_max = subagent.restricted_calls_max;

host: Context.Host,
mode: subagent.Mode = .normal,
skill_guard: ?*SkillGuard = null,

const Entry = struct {
    tool: core.Tool,
    run: *const fn (*const Context, []const u8) Context.Error!core.Tool.Output,
    subject_kind: ?Description.Kind = null,
    timeout_ms: ?u64 = null,
};

pub const Description = struct {
    subject: ?Subject,

    pub const Subject = struct {
        kind: Kind,
        text: []const u8,
    };

    pub const Kind = enum { path, pattern, command, prompt };

    pub fn deinit(self: *const Description, gpa: std.mem.Allocator) void {
        if (self.subject) |subject| gpa.free(subject.text);
    }
};

pub const Purpose = union(enum) {
    command: []const u8,
    task: []const u8,

    pub fn dupe(self: *const Purpose, gpa: std.mem.Allocator) error{OutOfMemory}!Purpose {
        return switch (self.*) {
            inline else => |text, tag| @unionInit(Purpose, @tagName(tag), try gpa.dupe(u8, text)),
        };
    }

    pub fn deinit(self: *const Purpose, gpa: std.mem.Allocator) void {
        switch (self.*) {
            inline else => |text| gpa.free(text),
        }
    }
};

const read_only_entries = [_]Entry{
    .{
        .tool = read.spec,
        .run = read.run,
        .subject_kind = .path,
        .timeout_ms = fs.timeout_ms,
    },
    .{
        .tool = find.spec,
        .run = find.run,
        .subject_kind = .pattern,
        .timeout_ms = search.timeout_ms,
    },
    .{
        .tool = grep.spec,
        .run = grep.run,
        .subject_kind = .pattern,
        .timeout_ms = search.timeout_ms,
    },
    .{ .tool = describe_drinky.spec, .run = describe_drinky.run },
    .{ .tool = context_usage.spec, .run = context_usage.run },
};

const run_entries = read_only_entries ++ [_]Entry{
    .{
        .tool = write.spec,
        .run = write.run,
        .subject_kind = .path,
        .timeout_ms = fs.timeout_ms,
    },
    .{
        .tool = edit.spec,
        .run = edit.run,
        .subject_kind = .path,
        .timeout_ms = fs.timeout_ms,
    },
    .{
        .tool = bash.spec,
        .run = bash.run,
        .subject_kind = .command,
    },
};

const entries = run_entries ++ [_]Entry{
    .{
        .tool = subagent.spec,
        .run = subagent.run,
        .subject_kind = .prompt,
    },
    .{
        .tool = subagent.read_only_spec,
        .run = subagent.runReadOnly,
        .subject_kind = .prompt,
    },
    .{
        .tool = subagent.isolated_spec,
        .run = subagent.runIsolated,
        .subject_kind = .prompt,
    },
};

pub const read_only_names = blk: {
    var list: [read_only_entries.len][]const u8 = undefined;
    for (read_only_entries, 0..) |entry, index| list[index] = entry.tool.name;
    break :blk list;
};

const specs = blk: {
    var list: [entries.len]core.Tool = undefined;
    for (entries, 0..) |entry, index| list[index] = entry.tool;
    break :blk list;
};

const vtable: core.Runner.VTable = .{ .run = run, .takeSkill = takeSkill, .reset = reset };

pub fn runner(self: *Registry) core.Runner {
    return .{ .ptr = self, .vtable = &vtable };
}

pub fn execution(name: []const u8) ?core.Tool.Execution {
    const entry = entryNamed(&entries, name) orelse return null;
    return entry.tool.execution;
}

pub fn offered(self: *const Registry) []const core.Tool {
    return specs[0..self.offeredCount()];
}

fn offeredCount(self: *const Registry) usize {
    return switch (self.mode) {
        .normal => if (self.host.executable == null) run_entries.len else entries.len,
        .read_only => read_only_entries.len,
        .isolated => 0,
    };
}

fn offeredEntry(self: *const Registry, name: []const u8) ?*const Entry {
    return entryNamed(entries[0..self.offeredCount()], name);
}

fn run(
    ptr: *anyopaque,
    gpa: std.mem.Allocator,
    call: *const core.Tool.Call,
    options: *const core.Runner.Options,
    sink: core.Runner.Sink,
) core.Runner.Error!core.Tool.Output {
    const self: *Registry = @ptrCast(@alignCast(ptr));
    const entry = self.offeredEntry(call.name) orelse return output.failure(
        gpa,
        .unknown_tool,
        "Drinky does not recognize the tool {s}.",
        .{call.name},
    );
    const deadline: core.timeout.Deadline = if (entry.timeout_ms) |timeout_ms|
        .start(self.host.io, timeout_ms)
    else
        .unbounded;
    const context: Context = .{
        .gpa = gpa,
        .host = self.host,
        .variables = options.variables,
        .sink = sink,
        .deadline = deadline,
        .skill_guard = self.skill_guard,
        .history = options.history,
        .usage = options.context,
    };
    return entry.run(&context, call.arguments) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => |known| known,
        error.WriteFailed => error.OutOfMemory,
    };
}

fn takeSkill(
    ptr: *anyopaque,
    gpa: std.mem.Allocator,
    items: []const core.Conversation.Item,
) core.Runner.Error!?core.Runner.Skill {
    const self: *Registry = @ptrCast(@alignCast(ptr));
    const guard = self.skill_guard orelse return null;
    return guard.takeQueued(gpa, self.host.io, items);
}

fn reset(ptr: *anyopaque) void {
    const self: *Registry = @ptrCast(@alignCast(ptr));
    if (self.skill_guard) |guard| guard.forget(self.host.io);
}

pub fn startsSubagent(name: []const u8) bool {
    return for (std.enums.values(subagent.Mode)) |mode| {
        if (std.mem.eql(u8, name, mode.toolName())) break true;
    } else false;
}

pub fn describe(
    gpa: std.mem.Allocator,
    call: *const core.Tool.Call,
) error{OutOfMemory}!Description {
    const entry = entryNamed(&entries, call.name) orelse return .{ .subject = null };
    const kind = entry.subject_kind orelse return .{ .subject = null };
    const text = try stringArgument(gpa, &entry.tool, &.{
        .arguments = call.arguments,
        .name = @tagName(kind),
    }) orelse return .{ .subject = null };
    return .{ .subject = .{ .kind = kind, .text = text } };
}

pub fn purpose(
    self: *const Registry,
    gpa: std.mem.Allocator,
    call: *const core.Tool.Call,
) error{OutOfMemory}!?Purpose {
    if (self.offeredEntry(call.name) == null) return null;
    return purposeOf(gpa, &.{ .name = call.name, .arguments = call.arguments });
}

pub fn purposeOf(
    gpa: std.mem.Allocator,
    request: *const struct { name: []const u8, arguments: []const u8 },
) error{OutOfMemory}!?Purpose {
    const entry = entryNamed(&entries, request.name) orelse return null;
    const kind: std.meta.Tag(Purpose) = switch (entry.subject_kind orelse return null) {
        .command => .command,
        .prompt => .task,
        .path, .pattern => return null,
    };
    const owned = try stringArgument(gpa, &entry.tool, &.{
        .arguments = request.arguments,
        .name = "description",
    }) orelse return null;
    return switch (kind) {
        .command => .{ .command = owned },
        .task => .{ .task = owned },
    };
}

fn entryNamed(available: []const Entry, name: []const u8) ?*const Entry {
    for (available) |*entry| {
        if (std.mem.eql(u8, name, entry.tool.name)) return entry;
    }
    return null;
}

fn stringArgument(
    gpa: std.mem.Allocator,
    tool: *const core.Tool,
    request: *const struct { arguments: []const u8, name: []const u8 },
) error{OutOfMemory}!?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var scanner = std.json.Scanner.initCompleteInput(gpa, request.arguments);
    defer scanner.deinit();
    const text = scanArgument(arena.allocator(), &scanner, tool, request.name) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    return try gpa.dupe(u8, text orelse return null);
}

fn scanArgument(
    arena: std.mem.Allocator,
    scanner: *std.json.Scanner,
    tool: *const core.Tool,
    name: []const u8,
) !?[]const u8 {
    if (try scanner.next() != .object_begin) return null;
    const seen = try arena.alloc(bool, tool.parameters.len);
    @memset(seen, false);
    var result: ?[]const u8 = null;
    while (try scanner.peekNextTokenType() != .object_end) {
        const key = switch (try scanner.nextAllocMax(arena, .alloc_if_needed, scanner.input.len)) {
            inline .string, .allocated_string => |text| text,
            else => return null,
        };
        for (tool.parameters, 0..) |parameter, index| {
            if (!std.mem.eql(u8, parameter.name, key)) continue;
            if (seen[index]) return null;
            seen[index] = true;
            break;
        }
        if (std.mem.eql(u8, key, name)) {
            result = switch (try scanner.nextAllocMax(arena, .alloc_if_needed, scanner.input.len)) {
                inline .string, .allocated_string => |text| text,
                else => return null,
            };
        } else try scanner.skipValue();
    }
    _ = try scanner.next();
    if (try scanner.next() != .end_of_document) return null;
    return result;
}

test "the registry offers tools with their execution rules and refuses the rest" {
    const gpa = std.testing.allocator;
    const expected = [_]struct { name: []const u8, execution: core.Tool.Execution }{
        .{ .name = "read", .execution = .read_only },
        .{ .name = "find", .execution = .read_only },
        .{ .name = "grep", .execution = .read_only },
        .{ .name = "describe_drinky", .execution = .read_only },
        .{ .name = "context_usage", .execution = .read_only },
        .{ .name = "write", .execution = .mutating },
        .{ .name = "edit", .execution = .mutating },
        .{ .name = "bash", .execution = .mutating },
        .{ .name = "subagent", .execution = .mutating },
        .{ .name = "readonly_subagent", .execution = .{ .limited_read_only = 4 } },
        .{ .name = "isolated_subagent", .execution = .{ .limited_read_only = 4 } },
    };
    const host: Context.Host = .{ .io = std.testing.io, .executable = "/drinky" };
    const no_executable: Context.Host = .{ .io = std.testing.io, .executable = null };
    var cases = [_]struct { registry: Registry, count: usize }{
        .{ .registry = .{ .host = host }, .count = expected.len },
        .{ .registry = .{ .host = no_executable, .mode = .normal }, .count = 8 },
        .{ .registry = .{ .host = host, .mode = .read_only }, .count = 5 },
        .{ .registry = .{ .host = host, .mode = .isolated }, .count = 0 },
    };
    for (&cases) |*case| {
        const registry = &case.registry;
        const available = registry.offered();
        try std.testing.expectEqual(case.count, available.len);
        for (expected[0..case.count], available) |want, spec| {
            try std.testing.expectEqualStrings(want.name, spec.name);
            try std.testing.expectEqualDeep(want.execution, spec.execution);
        }
        for (expected[case.count..]) |tool| {
            const call: core.Tool.Call = .{
                .id = "1",
                .name = tool.name,
                .arguments = "{\"description\":\"Review the change\"}",
            };
            const shown = try registry.purpose(gpa, &call);
            defer if (shown) |*value| value.deinit(gpa);
            try std.testing.expect(shown == null);
            const refused = try registry.runner().run(gpa, &call, &.{}, testing.discard_sink);
            defer refused.deinit(gpa);
            try testing.expectConditions(&refused, &.{.unknown_tool});
        }
    }
}

test "Bash and the subagent tools reject a byte array as a description" {
    const gpa = std.testing.allocator;
    var registry: Registry = .{ .host = .{ .io = std.testing.io, .executable = "/drinky" } };
    inline for (.{ "subagent", "readonly_subagent", "isolated_subagent", "bash" }) |name| {
        const call: core.Tool.Call = .{
            .id = "1",
            .name = name,
            .arguments =
            \\{"description":[65],"prompt":"Review.","command":":"}
            ,
        };
        const shown = try registry.purpose(gpa, &call);
        defer if (shown) |*value| value.deinit(gpa);
        try std.testing.expect(shown == null);
        const result = try registry.runner().run(gpa, &call, &.{}, testing.discard_sink);
        defer result.deinit(gpa);
        try testing.expectConditions(&result, &.{.invalid_arguments});
        try std.testing.expectEqualStrings(
            "The " ++ name ++ " argument \"description\" must be a string.",
            result.content,
        );
    }
}

test "an unknown tool comes back as a failed output" {
    const gpa = std.testing.allocator;
    var registry: Registry = .{ .host = .{ .io = std.testing.io } };
    const tools = registry.runner();

    const unknown = try tools.run(
        gpa,
        &.{ .id = "1", .name = "nope", .arguments = "{}" },
        &.{},
        testing.discard_sink,
    );
    defer unknown.deinit(gpa);
    try testing.expectConditions(&unknown, &.{.unknown_tool});
    try std.testing.expectEqualStrings("Drinky does not recognize the tool nope.", unknown.content);
}

test "an invalid call tells the model which argument to correct and why" {
    const limit_max = std.fmt.comptimePrint("{d}", .{std.math.maxInt(usize)});
    const cases = [_]struct { name: []const u8, arguments: []const u8, expected: []const u8 }{
        .{
            .name = "grep",
            .arguments =
            \\{"pattern": "tinker", "pattern": "tinker", "path": "."}
            ,
            .expected = "The grep call repeats the argument \"pattern\". Send it only once.",
        },
        .{
            .name = "read",
            .arguments = "{}",
            .expected = "The read call is missing the required argument \"path\".",
        },
        .{
            .name = "isolated_subagent",
            .arguments = "{}",
            .expected = "The isolated_subagent call is missing the required argument \"prompt\".",
        },
        .{
            .name = "grep",
            .arguments =
            \\{"pattern":"x","ignore_case":"false"}
            ,
            .expected = "The grep argument \"ignore_case\" must be a boolean.",
        },
        .{
            .name = "grep",
            .arguments =
            \\{"pattern":"x","limit":18446744073709551616}
            ,
            .expected = "The grep argument \"limit\" must be an integer from 1 to " ++
                limit_max ++ ".",
        },
        .{
            .name = "read",
            .arguments =
            \\{"path":"a.zig","limit":1.5}
            ,
            .expected = "The read argument \"limit\" must be a positive integer.",
        },
        .{
            .name = "find",
            .arguments =
            \\{"pattern":"*","limit":false}
            ,
            .expected = "The find argument \"limit\" must be a positive integer.",
        },
        .{
            .name = "bash",
            .arguments = "{}",
            .expected = "The bash call is missing the required argument \"command\".",
        },
        .{
            .name = "bash",
            .arguments = "{\"command\":false}",
            .expected = "The bash argument \"command\" must be a string.",
        },
        .{
            .name = "bash",
            .arguments =
            \\{"command":":","timeout_seconds":18446744073709551616}
            ,
            .expected = "The bash argument \"timeout_seconds\" must be an integer from 0 to " ++
                "18446744073709551615.",
        },
        .{
            .name = "bash",
            .arguments =
            \\{"command":":","description":"Test","descr\u0069ption":"Test"}
            ,
            .expected = "The bash call repeats the argument \"description\". Send it only once.",
        },
        .{
            .name = "bash",
            .arguments =
            \\{"command":":","description":null}
            ,
            .expected = "The bash argument \"description\" must be a string.",
        },
        .{
            .name = "write",
            .arguments = "{\"path\":",
            .expected = "The write arguments must form a valid JSON object.",
        },
    };
    var registry: Registry = .{ .host = .{ .io = std.testing.io, .executable = "/drinky" } };
    for (cases) |case| {
        const call: core.Tool.Call = .{ .id = "1", .name = case.name, .arguments = case.arguments };
        try std.testing.checkAllAllocationFailures(
            core.testing.no_resize_allocator,
            expectInvalidCall,
            .{ registry.runner(), &call, case.expected },
        );
    }
}

fn expectInvalidCall(
    gpa: std.mem.Allocator,
    tools: core.Runner,
    call: *const core.Tool.Call,
    expected: []const u8,
) !void {
    const invalid = try tools.run(gpa, call, &.{}, testing.discard_sink);
    defer invalid.deinit(gpa);
    try testing.expectConditions(&invalid, &.{.invalid_arguments});
    try testing.expectMeasures(&invalid, &.{});
    try std.testing.expectEqualStrings(expected, invalid.content);
}

test "the runner hands a call to its tool with the state of the host" {
    const gpa = std.testing.allocator;
    var registry: Registry = .{ .host = .{ .io = std.testing.io, .document = "# Drinky\n" } };
    const tools = registry.runner();

    const described = try tools.run(gpa, &.{
        .id = "1",
        .name = "describe_drinky",
        .arguments = "{}",
    }, &.{}, testing.discard_sink);
    defer described.deinit(gpa);
    try std.testing.expect(!described.hasFailure());
    try std.testing.expectEqualStrings("# Drinky\n", described.content);
    try testing.expectMeasures(&described, &.{});
    try testing.expectConditions(&described, &.{});

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = "one\ntwo\n" });
    var arguments_buffer: [128]u8 = undefined;
    const arguments = try std.mem.print(&arguments_buffer,
        \\{{"path":".zig-cache/tmp/{s}/f.txt"}}
    , .{tmp.sub_path});
    const shown = try tools.run(
        gpa,
        &.{ .id = "2", .name = "read", .arguments = arguments },
        &.{},
        testing.discard_sink,
    );
    defer shown.deinit(gpa);
    try std.testing.expectEqualStrings("one\ntwo\n", shown.content);
    try testing.expectMeasures(&shown, &.{
        .{ .lines, 2 },
        .{ .line_first, 1 },
        .{ .lines_total, 2 },
    });
}

test "context_usage reports each known count and never reports a negative remainder" {
    const cases = [_]struct { context: core.Tool.Progress.Context, expected: []const u8 }{
        .{
            .context = .{ .tokens = 0, .window = 128_000 },
            .expected = "Context window: 128000 tokens\nUsed at last measurement: 0 tokens\n" ++
                "Estimated remaining: 128000 tokens",
        },
        .{
            .context = .{ .tokens = 130_000, .window = 128_000 },
            .expected = "Context window: 128000 tokens\n" ++
                "Used at last measurement: 130000 tokens\nEstimated remaining: 0 tokens",
        },
        .{
            .context = .{ .tokens = 1, .window = null },
            .expected = "Context window: unknown\nUsed at last measurement: 1 token\n" ++
                "Estimated remaining: unknown",
        },
        .{
            .context = .{ .tokens = null, .window = 128_000 },
            .expected = "Context window: 128000 tokens\nUsed at last measurement: unknown\n" ++
                "Estimated remaining: unknown",
        },
        .{
            .context = .{ .tokens = null, .window = null },
            .expected = "Context window: unknown\nUsed at last measurement: unknown\n" ++
                "Estimated remaining: unknown",
        },
    };
    for (&cases) |*case| try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        expectContextUsage,
        .{ &case.context, case.expected },
    );
}

fn expectContextUsage(
    gpa: std.mem.Allocator,
    context: *const core.Tool.Progress.Context,
    expected: []const u8,
) !void {
    var registry: Registry = .{ .host = .{ .io = std.testing.io }, .mode = .read_only };
    const call: core.Tool.Call = .{ .id = "1", .name = "context_usage", .arguments = "{}" };
    const result = try registry.runner().run(
        gpa,
        &call,
        &.{ .context = context.* },
        testing.discard_sink,
    );
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings(expected, result.content);
    try testing.expectConditions(&result, &.{});
    try testing.expectMeasures(&result, &.{});
}

test "find and grep distinguish line breaks from literal escapes in result paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a\nb\rc\\n.zig", .data = "hit\\n\n" });
    const context = testing.toolContext(io);
    var buffer: [128]u8 = undefined;
    const found = try find.run(&context, try std.mem.print(&buffer,
        \\{{"path":".zig-cache/tmp/{s}","pattern":"*.zig"}}
    , .{tmp.sub_path}));
    defer found.deinit(std.testing.allocator);
    const matched = try grep.run(&context, try std.mem.print(&buffer,
        \\{{"path":".zig-cache/tmp/{s}","pattern":"hit"}}
    , .{tmp.sub_path}));
    defer matched.deinit(std.testing.allocator);
    const path = ".zig-cache/tmp/{s}/a\\nb\\rc\\\\n.zig";
    const file = try std.mem.print(&buffer, path, .{tmp.sub_path});
    try std.testing.expectEqualStrings(file, found.content);
    const line = try std.mem.print(&buffer, path ++ ":1:hit\\n", .{tmp.sub_path});
    try std.testing.expectEqualStrings(line, matched.content);
    try testing.expectTimed(&found, &.{.{ .matches, 1 }});
    try testing.expectTimed(&matched, &.{.{ .matches, 1 }});
}

test "a command gets the variables of its call in place of the same names of the host" {
    const gpa = std.testing.allocator;
    const host_entries = [_:null]?[*:0]const u8{
        "PATH=/usr/local/bin:/bin:/usr/bin",
        "SHARED=host",
        "KEPT=host",
    };
    var registry: Registry = .{
        .host = .{ .io = std.testing.io, .environ = .{ .block = .{ .slice = &host_entries } } },
    };
    const variables = [_]core.Runner.Variable{
        .{ .name = "SHARED", .value = "call" },
        .{ .name = "ADDED", .value = "call" },
    };
    const result = try registry.runner().run(gpa, &.{
        .id = "1",
        .name = "bash",
        .arguments =
        \\{"command":"env | grep -E '^(SHARED|ADDED|KEPT)=' | sort",
        \\"description":"List the variables"}
        ,
    }, &.{ .variables = &variables }, testing.discard_sink);
    defer result.deinit(gpa);
    try std.testing.expect(!result.hasFailure());
    try std.testing.expectEqualStrings("ADDED=call\nKEPT=host\nSHARED=call\n", result.content);
}

test "a guarded change waits for its skill, which a round boundary delivers and a reset forgets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "old.zig", .data = "const x = 1;\n" });
    var registry: Registry = .{ .host = .{ .io = io }, .skill_guard = &fixture.guard };
    const tools = registry.runner();

    const write_arguments = try gpa.print(
        "{{\"path\":\"{s}/new.zig\",\"content\":\"const y = 2;\\n\"}}",
        .{fixture.root},
    );
    defer gpa.free(write_arguments);
    const edit_arguments = try gpa.print(
        "{{\"path\":\"{s}/old.zig\",\"old_text\":\"1\",\"new_text\":\"2\"}}",
        .{fixture.root},
    );
    defer gpa.free(edit_arguments);
    const calls = [_]core.Tool.Call{
        .{ .id = "1", .name = "write", .arguments = write_arguments },
        .{ .id = "2", .name = "edit", .arguments = edit_arguments },
    };
    for (&calls) |*call| {
        const refused = try tools.run(gpa, call, &.{}, testing.discard_sink);
        defer refused.deinit(gpa);
        try testing.expectConditions(&refused, &.{.skill_required});
    }
    try std.testing.expectError(
        error.FileNotFound,
        fixture.tmp.dir.readFileAlloc(io, "new.zig", gpa, .limited(64)),
    );
    const kept = try fixture.tmp.dir.readFileAlloc(io, "old.zig", gpa, .limited(64));
    defer gpa.free(kept);
    try std.testing.expectEqualStrings("const x = 1;\n", kept);

    const skill = (try tools.takeSkill(gpa, &.{})).?;
    defer skill.deinit(gpa);
    try std.testing.expectEqualStrings("zig-style", skill.name);
    try std.testing.expectEqualStrings(fixture.source, skill.source);
    try std.testing.expect(std.mem.endsWith(u8, skill.text, fixture.body));

    const history = [_]core.Conversation.Item{
        .{ .message = .{ .role = .user, .text = skill.text } },
    };
    try std.testing.expect((try tools.takeSkill(gpa, &history)) == null);
    for (&calls) |*call| {
        const changed = try tools.run(gpa, call, &.{ .history = &history }, testing.discard_sink);
        defer changed.deinit(gpa);
        try std.testing.expect(!changed.hasFailure());
    }
    const written = try fixture.tmp.dir.readFileAlloc(io, "new.zig", gpa, .limited(64));
    defer gpa.free(written);
    try std.testing.expectEqualStrings("const y = 2;\n", written);
    const edited = try fixture.tmp.dir.readFileAlloc(io, "old.zig", gpa, .limited(64));
    defer gpa.free(edited);
    try std.testing.expectEqualStrings("const x = 2;\n", edited);

    const proven = try tools.run(gpa, &calls[0], &.{}, testing.discard_sink);
    defer proven.deinit(gpa);
    try std.testing.expect(!proven.hasFailure());
    tools.reset();
    const forgotten = try tools.run(gpa, &calls[0], &.{}, testing.discard_sink);
    defer forgotten.deinit(gpa);
    try testing.expectConditions(&forgotten, &.{.skill_required});
}

test "the skill guard accepts repeated unknown fields like the file tools" {
    try expectGuardedCalls(.repeated_unknown);
}

test "the skill guard accepts byte array paths like the file tools" {
    try expectGuardedCalls(.byte_array);
}

fn expectGuardedCalls(encoding: enum { repeated_unknown, byte_array }) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "old" });
    var registry: Registry = .{ .host = .{ .io = io }, .skill_guard = &fixture.guard };
    const tools = registry.runner();
    const path = try std.Io.Dir.path.join(gpa, &.{ fixture.root, "a.zig" });
    defer gpa.free(path);
    const encoded = try std.json.Stringify.valueAlloc(gpa, path, .{
        .emit_strings_as_arrays = encoding == .byte_array,
    });
    defer gpa.free(encoded);
    const extra = if (encoding == .repeated_unknown) ",\"extra\":1,\"extra\":2" else "";
    const cases = [_]struct { name: []const u8, fields: []const u8 }{
        .{ .name = "write", .fields = ",\"content\":\"new\"" },
        .{ .name = "edit", .fields = ",\"old_text\":\"old\",\"new_text\":\"new\"" },
        .{ .name = "read", .fields = "" },
    };
    for (cases) |case| {
        const arguments = try gpa.print("{{\"path\":{s}{s}{s}}}", .{ encoded, case.fields, extra });
        defer gpa.free(arguments);
        const call: core.Tool.Call = .{ .id = "1", .name = case.name, .arguments = arguments };
        try std.testing.checkAllAllocationFailures(
            core.testing.no_resize_allocator,
            expectGuardedCall,
            .{ tools, &call },
        );
    }
}

fn expectGuardedCall(
    gpa: std.mem.Allocator,
    tools: core.Runner,
    call: *const core.Tool.Call,
) !void {
    tools.reset();
    const result = try tools.run(gpa, call, &.{}, testing.discard_sink);
    defer result.deinit(gpa);
    if (std.mem.eql(u8, call.name, "read")) {
        try std.testing.expectEqualStrings("old", result.content);
    } else try testing.expectConditions(&result, &.{.skill_required});
    const skill = (try tools.takeSkill(gpa, &.{})) orelse return error.TestExpectedSkill;
    defer skill.deinit(gpa);
    try std.testing.expectEqualStrings("zig-style", skill.name);
}

test "duplicate file arguments stay invalid without a skill or a transcript subject" {
    const gpa = std.testing.allocator;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    var registry: Registry = .{ .host = .{ .io = std.testing.io }, .skill_guard = &fixture.guard };
    const tools = registry.runner();
    for ([_][]const u8{
        \\{"path":"a.zig","path":"b.zig","content":"x"}
        ,
        \\{"path":"a.zig","content":"x","content":"y"}
        ,
    }) |arguments| {
        const call: core.Tool.Call = .{ .id = "1", .name = "write", .arguments = arguments };
        const result = try tools.run(gpa, &call, &.{}, testing.discard_sink);
        defer result.deinit(gpa);
        try testing.expectConditions(&result, &.{.invalid_arguments});
        try std.testing.expect((try tools.takeSkill(gpa, &.{})) == null);
        const shown = try describe(gpa, &call);
        defer shown.deinit(gpa);
        try std.testing.expect(shown.subject == null);
    }
}

test "an invalid edit with repeated unknown fields queues no skill" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "old" });
    var registry: Registry = .{ .host = .{ .io = io }, .skill_guard = &fixture.guard };
    const tools = registry.runner();
    const arguments = try gpa.print(
        \\{{"path":"{s}/a.zig","old_text":"","new_text":"x","extra":1,"extra":2}}
    , .{fixture.root});
    defer gpa.free(arguments);
    const call: core.Tool.Call = .{ .id = "1", .name = "edit", .arguments = arguments };
    const result = try tools.run(gpa, &call, &.{}, testing.discard_sink);
    defer result.deinit(gpa);
    try testing.expectConditions(&result, &.{.invalid_arguments});
    try std.testing.expect((try tools.takeSkill(gpa, &.{})) == null);
}

test "a guarded call holds one time limit across every skill file that it reads" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    var other = try fixture.tmp.dir.createDirPathOpen(io, "other", .{});
    defer other.close(io);
    try other.writeFile(io, .{ .sub_path = "SKILL.md", .data = "---\nname: zig-extra\n---\n" });
    const other_source = try std.Io.Dir.path.join(gpa, &.{ fixture.root, "other", "SKILL.md" });
    defer gpa.free(other_source);
    try fixture.guard.add(.{ .glob = "**/*.zig", .skill = "zig-extra", .source = other_source });
    var stall: testing.StallIo = undefined;
    stall.init(gpa, .{ .open_file = "SKILL.md" });
    defer stall.deinit();
    var registry: Registry = .{ .host = .{ .io = stall.io() }, .skill_guard = &fixture.guard };
    const arguments = try gpa.print(
        "{{\"path\":\"{s}/new.zig\",\"content\":\"x\"}}",
        .{fixture.root},
    );
    defer gpa.free(arguments);

    const refused = try registry.runner().run(gpa, &.{
        .id = "1",
        .name = "write",
        .arguments = arguments,
    }, &.{}, testing.discard_sink);
    defer refused.deinit(gpa);
    try testing.expectConditions(&refused, &.{.skill_required});
    try std.testing.expect(std.mem.find(u8, refused.content, "error Timeout") != null);
    try std.testing.expectEqual(@as(usize, 1), stall.slept().len);
    try std.testing.expect(stall.canceled.load(.acquire));
}

test "a read of a guarded file queues its skill, and a failed read queues none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: testing.SkillFixture = try .init(gpa);
    defer fixture.deinit(gpa);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "const x = 1;\n" });
    var registry: Registry = .{ .host = .{ .io = io }, .skill_guard = &fixture.guard };
    const tools = registry.runner();

    const missing_arguments = try gpa.print(
        "{{\"path\":\"{s}/missing.zig\"}}",
        .{fixture.root},
    );
    defer gpa.free(missing_arguments);
    const missing = try tools.run(gpa, &.{
        .id = "1",
        .name = "read",
        .arguments = missing_arguments,
    }, &.{}, testing.discard_sink);
    defer missing.deinit(gpa);
    try testing.expectConditions(&missing, &.{.path_missing});
    try std.testing.expect((try tools.takeSkill(gpa, &.{})) == null);

    const arguments = try gpa.print("{{\"path\":\"{s}/a.zig\"}}", .{fixture.root});
    defer gpa.free(arguments);
    const shown = try tools.run(
        gpa,
        &.{ .id = "2", .name = "read", .arguments = arguments },
        &.{},
        testing.discard_sink,
    );
    defer shown.deinit(gpa);
    try std.testing.expectEqualStrings("const x = 1;\n", shown.content);
    const skill = (try tools.takeSkill(gpa, &.{})).?;
    defer skill.deinit(gpa);
    try std.testing.expectEqualStrings("zig-style", skill.name);
    try std.testing.expect(std.mem.endsWith(u8, skill.text, fixture.body));
}

test "a registry without a guard queues no skill" {
    var registry: Registry = .{ .host = .{ .io = std.testing.io } };
    try std.testing.expect((try registry.runner().takeSkill(std.testing.allocator, &.{})) == null);
}

test describe {
    const gpa = std.testing.allocator;
    const cases = [_]struct { name: []const u8, input: []const u8, expected: ?Description.Subject }{
        .{
            .name = "read",
            .input = "{\"path\":\"src/App.zig\"}",
            .expected = .{ .kind = .path, .text = "src/App.zig" },
        },
        .{
            .name = "write",
            .input = "{\"path\":\"a.zig\",\"content\":\"x\"}",
            .expected = .{ .kind = .path, .text = "a.zig" },
        },
        .{
            .name = "edit",
            .input = "{\"path\":\"a.zig\",\"old_text\":\"x\",\"new_text\":\"y\"}",
            .expected = .{ .kind = .path, .text = "a.zig" },
        },
        .{
            .name = "find",
            .input = "{\"pattern\":\"*.zig\"}",
            .expected = .{ .kind = .pattern, .text = "*.zig" },
        },
        .{
            .name = "grep",
            .input = "{\"pattern\":\"  \"}",
            .expected = .{ .kind = .pattern, .text = "  " },
        },
        .{
            .name = "bash",
            .input = "{\"command\":\"cat <<'EOF'\\n  one\\nEOF\"}",
            .expected = .{ .kind = .command, .text = "cat <<'EOF'\n  one\nEOF" },
        },
        .{
            .name = "bash",
            .input = "{\"command\":\"zig build\",\"extra\":1,\"extra\":2}",
            .expected = .{ .kind = .command, .text = "zig build" },
        },
        .{
            .name = "readonly_subagent",
            .input =
            \\{"extra":1,"prompt":"Review.","extra":{"x":1,"x":2}}
            ,
            .expected = .{ .kind = .prompt, .text = "Review." },
        },
        .{
            .name = "bash",
            .input =
            \\{"command":"ls","timeout_seconds":3,"timeout_\u0073econds":4}
            ,
            .expected = null,
        },
        .{ .name = "describe_drinky", .input = "{}", .expected = null },
        .{ .name = "write", .input = "{\"path\":\"a.zig\",\"conte", .expected = null },
        .{ .name = "read", .input = "{\"offset\":3}", .expected = null },
        .{ .name = "read", .input = "{\"path\":3}", .expected = null },
        .{ .name = "nonesuch", .input = "{\"path\":\"a.zig\"}", .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} input: {s}\n", .{ case.name, case.input });
        const description = try describe(gpa, &.{
            .id = "",
            .name = case.name,
            .arguments = case.input,
        });
        defer description.deinit(gpa);
        try std.testing.expectEqualDeep(case.expected, description.subject);
    }
}

test "commands and tasks carry their short purpose separately from the input" {
    const gpa = std.testing.allocator;
    const registry: Registry = .{ .host = .{ .io = std.testing.io, .executable = "/drinky" } };
    const cases = [_]struct { name: []const u8, input: []const u8, expected: ?Purpose }{
        .{
            .name = "bash",
            .input = "{\"command\":\"zig build test\",\"description\":\"Run the tests\"}",
            .expected = .{ .command = "Run the tests" },
        },
        .{ .name = "bash", .input = "{\"command\":\"zig build test\"}", .expected = null },
        .{ .name = "subagent", .input = "{\"prompt\":\"Review.\"}", .expected = null },
        .{ .name = "bash", .input = "{\"description\":3}", .expected = null },
        .{
            .name = "bash",
            .input = "{\"command\":\"ls\",\"command\":\"pwd\",\"description\":\"Check the path\"}",
            .expected = null,
        },
        .{ .name = "bash", .input = "{\"description\":\"Run", .expected = null },
        .{
            .name = "subagent",
            .input =
            \\{"prompt":"Review.","description":"Review the changes","extra":1,"extra":2}
            ,
            .expected = .{ .task = "Review the changes" },
        },
        .{
            .name = "readonly_subagent",
            .input = "{\"description\":\"Check timing\"}",
            .expected = .{ .task = "Check timing" },
        },
        .{ .name = "nonesuch", .input = "{\"description\":\"Run the tests\"}", .expected = null },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s} input: {s}\n", .{ case.name, case.input });
        const shown = try registry.purpose(gpa, &.{
            .id = "",
            .name = case.name,
            .arguments = case.input,
        });
        defer if (shown) |*value| value.deinit(gpa);
        try std.testing.expectEqualDeep(case.expected, shown);
    }
}
