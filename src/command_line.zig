const std = @import("std");
const application = @import("application");
const core = @import("core");

const usage = "Use drinky, drinky --resume path, drinky --draft text, drinky models, " ++
    "or drinky run --model account/model --effort level " ++ mode_flags ++ ".";
pub const resume_flag = "--resume";
pub const draft_flag = "--draft";
pub const mode_flags = blk: {
    var flags: []const u8 = "";
    for (std.enums.values(application.RunMode)) |mode| {
        const flag = mode.flag() orelse continue;
        if (flags.len > 0) flags = flags ++ "|";
        flags = flags ++ flag;
    }
    break :blk "[" ++ flags ++ "]";
};

pub const Parsed = union(enum) {
    terminal: Terminal,
    models,
    run: Run,
    refused: Refusal,
};

pub const Terminal = union(enum) {
    default,
    @"resume": []const u8,
    draft: []const u8,
};

pub const Run = struct {
    model: []const u8,
    effort: application.Effort,
    mode: application.RunMode = .normal,
};

pub const Refusal = union(enum) {
    unknown_argument: []const u8,
    value_missing: []const u8,
    draft_not_utf8,
    conflicting_modes,
    model_missing,
    effort_missing,
    effort_unknown: []const u8,

    pub fn write(
        self: *const Refusal,
        gpa: std.mem.Allocator,
        writer: *std.Io.Writer,
    ) (error{OutOfMemory} || std.Io.Writer.Error)!void {
        switch (self.*) {
            .unknown_argument => |argument| {
                const shown = try application.support.diagnostic(gpa, argument);
                defer gpa.free(shown);
                try writer.print("Drinky does not know the argument \"{s}\". {s}\n", .{
                    shown,
                    usage,
                });
            },
            .value_missing => |flag| try writer.print("Add a value after the flag {s}.\n", .{flag}),
            .draft_not_utf8 => try writer.writeAll(
                "Drinky cannot use the draft because it is not valid UTF-8.\n",
            ),
            .conflicting_modes => try writer.writeAll(
                "Use --readonly or --isolated, not both.\n",
            ),
            .model_missing => try writer.writeAll(
                "Add the flag --model with an account/model value. Run drinky models for the " ++
                    "valid values.\n",
            ),
            .effort_missing => try writer.writeAll(
                "Add the flag --effort with one of the levels " ++
                    application.support.effort_levels ++ ".\n",
            ),
            .effort_unknown => |level| {
                const shown = try application.support.diagnostic(gpa, level);
                defer gpa.free(shown);
                try writer.print("Drinky does not know the effort level \"{s}\". Use {s}.\n", .{
                    shown,
                    application.support.effort_levels,
                });
            },
        }
    }
};

pub fn writeResume(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    path: []const u8,
) (error{OutOfMemory} || std.Io.Writer.Error)!void {
    try writer.writeAll("drinky " ++ resume_flag ++ " ");
    for (path) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '-', '_' => {},
        else => break,
    } else return writer.writeAll(path);

    const shown = try application.support.display(gpa, path);
    defer gpa.free(shown);
    if (std.mem.eql(u8, path, shown)) {
        try writer.writeByte('\'');
        for (path) |byte| switch (byte) {
            '\'' => try writer.writeAll("'\\''"),
            else => try writer.writeByte(byte),
        };
    } else {
        try writer.writeAll("$'");
        for (path) |byte| switch (byte) {
            '\'', '\\', 0...0x1f, 0x7f...0xff => try writer.print("\\x{x:0>2}", .{byte}),
            else => try writer.writeByte(byte),
        };
    }
    try writer.writeByte('\'');
}

pub fn parse(arguments: []const [:0]const u8) Parsed {
    if (arguments.len == 0) return .{ .terminal = .default };
    const name = arguments[0];
    const rest = arguments[1..];
    const is_resume = std.mem.eql(u8, name, resume_flag);
    if (is_resume or std.mem.eql(u8, name, draft_flag)) {
        const flag = if (is_resume) resume_flag else draft_flag;
        if (rest.len == 0 or rest[0].len == 0)
            return .{ .refused = .{ .value_missing = flag } };
        if (rest.len > 1) return .{ .refused = .{ .unknown_argument = rest[1] } };
        if (is_resume) return .{ .terminal = .{ .@"resume" = rest[0] } };
        if (!std.unicode.utf8ValidateSlice(rest[0])) return .{ .refused = .draft_not_utf8 };
        return .{ .terminal = .{ .draft = rest[0] } };
    }
    if (std.mem.eql(u8, name, "models")) {
        if (rest.len > 0) return .{ .refused = .{ .unknown_argument = rest[0] } };
        return .models;
    }
    if (std.mem.eql(u8, name, "run")) return parseRun(rest);
    return .{ .refused = .{ .unknown_argument = name } };
}

fn parseRun(arguments: []const [:0]const u8) Parsed {
    var maybe_model: ?[]const u8 = null;
    var maybe_level: ?[]const u8 = null;
    var mode: application.RunMode = .normal;
    var index: usize = 0;
    while (index < arguments.len) : (index += 1) {
        const flag = arguments[index];
        const selected = for (std.enums.values(application.RunMode)) |candidate| {
            const value = candidate.flag() orelse continue;
            if (std.mem.eql(u8, flag, value)) break candidate;
        } else null;
        if (selected) |candidate| {
            if (mode != .normal and mode != candidate) return .{ .refused = .conflicting_modes };
            mode = candidate;
            continue;
        }
        const slot = if (std.mem.eql(u8, flag, "--model"))
            &maybe_model
        else if (std.mem.eql(u8, flag, "--effort"))
            &maybe_level
        else
            return .{ .refused = .{ .unknown_argument = flag } };
        index += 1;
        if (index == arguments.len or std.mem.startsWith(u8, arguments[index], "--"))
            return .{ .refused = .{ .value_missing = flag } };
        slot.* = arguments[index];
    }
    const model = maybe_model orelse return .{ .refused = .model_missing };
    const level = maybe_level orelse return .{ .refused = .effort_missing };
    const effort = std.meta.stringToEnum(application.Effort, level) orelse
        return .{ .refused = .{ .effort_unknown = level } };
    return .{ .run = .{ .model = model, .effort = effort, .mode = mode } };
}

test "the resume command keeps the path as one shell argument without a trailing newline" {
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkResumeCommand,
        .{},
    );
}

fn checkResumeCommand(gpa: std.mem.Allocator) !void {
    const cases = [_]struct { path: []const u8, argument: []const u8 }{
        .{ .path = "/tmp/my-session.json", .argument = "/tmp/my-session.json" },
        .{ .path = "/tmp/review  my-session.json", .argument = "'/tmp/review  my-session.json'" },
        .{ .path = "/tmp/a · b.json", .argument = "'/tmp/a · b.json'" },
        .{ .path = "/tmp/it's-$(id).json", .argument = "'/tmp/it'\\''s-$(id).json'" },
        .{ .path = "/tmp/a\nb\\c.json", .argument = "$'/tmp/a\\x0ab\\x5cc.json'" },
    };
    for (cases) |case| {
        var line: std.Io.Writer.Allocating = .init(gpa);
        defer line.deinit();
        writeResume(gpa, &line.writer, case.path) catch return error.OutOfMemory;
        const expected = try gpa.print("drinky --resume {s}", .{case.argument});
        defer gpa.free(expected);
        try std.testing.expectEqualStrings(expected, line.written());
    }
}

test "the arguments select a terminal start, the models, or a run" {
    const Case = struct { arguments: []const [:0]const u8, expected: Parsed };
    const cases = [_]Case{
        .{ .arguments = &.{}, .expected = .{ .terminal = .default } },
        .{
            .arguments = &.{ "--resume", "/home/user/.drinky/sessions/a.json" },
            .expected = .{ .terminal = .{
                .@"resume" = "/home/user/.drinky/sessions/a.json",
            } },
        },
        .{
            .arguments = &.{ "--draft", "Improve Markdown rendering in the terminal." },
            .expected = .{ .terminal = .{
                .draft = "Improve Markdown rendering in the terminal.",
            } },
        },
        .{
            .arguments = &.{ "--draft", "  --resume\nλ  " },
            .expected = .{ .terminal = .{ .draft = "  --resume\nλ  " } },
        },
        .{
            .arguments = &.{ "--draft", "--resume" },
            .expected = .{ .terminal = .{ .draft = "--resume" } },
        },
        .{
            .arguments = &.{"--resume"},
            .expected = .{ .refused = .{ .value_missing = "--resume" } },
        },
        .{
            .arguments = &.{ "--resume", "" },
            .expected = .{ .refused = .{ .value_missing = "--resume" } },
        },
        .{
            .arguments = &.{ "--resume", "a.json", "b.json" },
            .expected = .{ .refused = .{ .unknown_argument = "b.json" } },
        },
        .{
            .arguments = &.{"--draft"},
            .expected = .{ .refused = .{ .value_missing = "--draft" } },
        },
        .{
            .arguments = &.{ "--draft", "" },
            .expected = .{ .refused = .{ .value_missing = "--draft" } },
        },
        .{
            .arguments = &.{ "--draft", "one", "two" },
            .expected = .{ .refused = .{ .unknown_argument = "two" } },
        },
        .{
            .arguments = &.{ "--draft", "\xff" },
            .expected = .{ .refused = .draft_not_utf8 },
        },
        .{
            .arguments = &.{ "--resume", "a.json", "--draft", "text" },
            .expected = .{ .refused = .{ .unknown_argument = "--draft" } },
        },
        .{
            .arguments = &.{ "models", "--draft", "text" },
            .expected = .{ .refused = .{ .unknown_argument = "--draft" } },
        },
        .{
            .arguments = &.{ "run", "--draft", "text" },
            .expected = .{ .refused = .{ .unknown_argument = "--draft" } },
        },
        .{ .arguments = &.{"models"}, .expected = .models },
        .{
            .arguments = &.{ "run", "--model", "openai/gpt-5.6-sol", "--effort", "max" },
            .expected = .{ .run = .{ .model = "openai/gpt-5.6-sol", .effort = .max } },
        },
        .{
            .arguments = &.{ "run", "--effort", "low", "--model", "openrouter/openai/o5" },
            .expected = .{ .run = .{ .model = "openrouter/openai/o5", .effort = .low } },
        },
        .{
            .arguments = &.{ "run", "--readonly", "--model", "a/b", "--effort", "high" },
            .expected = .{ .run = .{ .model = "a/b", .effort = .high, .mode = .read_only } },
        },
        .{
            .arguments = &.{ "run", "--model", "a/b", "--effort", "high", "--isolated" },
            .expected = .{ .run = .{ .model = "a/b", .effort = .high, .mode = .isolated } },
        },
        .{
            .arguments = &.{
                "run", "--readonly", "--model", "a/b", "--effort", "high", "--readonly",
            },
            .expected = .{ .run = .{ .model = "a/b", .effort = .high, .mode = .read_only } },
        },
        .{
            .arguments = &.{
                "run", "--isolated", "--model", "a/b", "--effort", "high", "--isolated",
            },
            .expected = .{ .run = .{ .model = "a/b", .effort = .high, .mode = .isolated } },
        },
        .{
            .arguments = &.{ "run", "--readonly", "--isolated" },
            .expected = .{ .refused = .conflicting_modes },
        },
        .{
            .arguments = &.{ "run", "--isolated", "--readonly" },
            .expected = .{ .refused = .conflicting_modes },
        },
        .{
            .arguments = &.{ "run", "--model", "--readonly", "--effort", "high" },
            .expected = .{ .refused = .{ .value_missing = "--model" } },
        },
        .{
            .arguments = &.{"--readonly"},
            .expected = .{ .refused = .{ .unknown_argument = "--readonly" } },
        },
        .{ .arguments = &.{"chat"}, .expected = .{ .refused = .{ .unknown_argument = "chat" } } },
        .{
            .arguments = &.{ "models", "--all" },
            .expected = .{ .refused = .{ .unknown_argument = "--all" } },
        },
        .{
            .arguments = &.{ "run", "--model", "a/b", "--effort", "high", "review" },
            .expected = .{ .refused = .{ .unknown_argument = "review" } },
        },
        .{
            .arguments = &.{ "run", "--effort", "high", "--model" },
            .expected = .{ .refused = .{ .value_missing = "--model" } },
        },
        .{
            .arguments = &.{ "run", "--effort", "high" },
            .expected = .{ .refused = .model_missing },
        },
        .{
            .arguments = &.{ "run", "--model", "a/b" },
            .expected = .{ .refused = .effort_missing },
        },
        .{
            .arguments = &.{ "run", "--model", "a/b", "--effort", "extreme" },
            .expected = .{ .refused = .{ .effort_unknown = "extreme" } },
        },
    };
    for (cases) |case| {
        const parsed = parse(case.arguments);
        try std.testing.expectEqualDeep(case.expected, parsed);
    }
}
