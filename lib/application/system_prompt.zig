const std = @import("std");

const core = @import("core");
const tools = @import("tools");

const discovery = @import("discovery/root.zig");
const escape = @import("escape.zig");
const testing = @import("testing.zig");

const introduction =
    "# System prompt\n\n" ++
    "You are a coding assistant. You run inside Drinky.\n\n" ++
    "Complete the user's request.\n";

const core_start = introduction ++
    "Use the available tools according to their schemas.\n" ++
    "Drinky runs adjacent read-only tool calls in parallel.\n";

const core_end =
    "Answer a question about Drinky itself from the describe_drinky tool, and never from " ++
    "memory.";

const default_core = core_start ++
    "Drinky runs each call that can change files or run commands alone.\n" ++
    "Read a file before you change it, because an edit must match the current bytes.\n" ++ core_end;

const read_only_core = core_start ++
    "This run is read-only.\nYou cannot change files or run commands.\n" ++ core_end;

const date_timestamp_nanoseconds_max: i96 =
    253_402_300_800 * std.time.ns_per_s - 1;

const Options = struct {
    current_time: std.Io.Timestamp,
    frontend_instructions: []const u8,
    working_directory: []const u8,
    commands: ?struct {
        bash_timeout_ms: u64,
        sandbox: ?*const tools.Sandbox,
    },
    user_instructions: []const discovery.instructions.File,
    project_instructions: *const discovery.instructions.Result,
    skills: []const discovery.skills.Skill,
    required_skills: []const tools.SkillGuard.Rule,
    surface: discovery.skills.Skill.Surface,
};

const InstructionsOptions = struct {
    title: []const u8,
    tag: []const u8,
    files: []const discovery.instructions.File,
    include_paths: bool = true,
};

pub fn isolated(gpa: std.mem.Allocator, options: *const struct {
    current_time: std.Io.Timestamp,
    frontend_instructions: []const u8,
    user_instructions: []const discovery.instructions.File,
}) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    const writer = &output.writer;
    writer.print(introduction ++ "This run has no tools.\n\n## Frontend\n\n{s}\n\n", .{
        options.frontend_instructions,
    }) catch return error.OutOfMemory;
    writeDate(writer, options.current_time) catch return error.OutOfMemory;
    const has_user_instructions = options.user_instructions.len > 0;
    writePrecedence(writer, &.{ .has_user_instructions = has_user_instructions }) catch
        return error.OutOfMemory;
    if (has_user_instructions) writeInstructions(gpa, writer, &.{
        .title = "User instructions",
        .tag = "user_instructions",
        .files = options.user_instructions,
        .include_paths = false,
    }) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

pub fn compose(gpa: std.mem.Allocator, options: *const Options) error{OutOfMemory}![]u8 {
    var output: std.Io.Writer.Allocating = .init(gpa);
    errdefer output.deinit();
    write(gpa, &output.writer, options) catch return error.OutOfMemory;
    return output.toOwnedSlice();
}

fn write(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: *const Options,
) (std.Io.Writer.Error || error{OutOfMemory})!void {
    try writer.writeAll(if (options.commands == null) read_only_core else default_core);
    try writer.writeAll("\n\n## Frontend\n\n");
    try writer.writeAll(options.frontend_instructions);
    try writeEnvironment(gpa, writer, options);
    if (options.commands) |commands| try writeSandbox(gpa, writer, commands.sandbox);
    const has_user_instructions = options.user_instructions.len > 0;
    const project_files = options.project_instructions.files();
    const has_skills = anyAdvertised(options);
    try writePrecedence(writer, &.{
        .has_user_instructions = has_user_instructions,
        .project_file_count = project_files.len,
        .has_skills = has_skills,
    });
    if (has_user_instructions) try writeInstructions(gpa, writer, &.{
        .title = "User instructions",
        .tag = "user_instructions",
        .files = options.user_instructions,
    });
    if (project_files.len > 0) try writeInstructions(gpa, writer, &.{
        .title = "Project instructions",
        .tag = "project_instructions",
        .files = project_files,
    });
    if (has_skills) try writeSkills(gpa, writer, options);
    if (options.required_skills.len > 0)
        try writeRequiredSkills(gpa, writer, options);
}

fn writePrecedence(writer: *std.Io.Writer, sources: *const struct {
    has_user_instructions: bool,
    project_file_count: usize = 0,
    has_skills: bool = false,
}) !void {
    if (!sources.has_user_instructions and sources.project_file_count == 0 and !sources.has_skills)
        return;
    try writer.writeAll("\n\n## Instruction precedence\n\n" ++
        "Drinky gives you instructions from the sources below. Where two conflict, obey this " ++
        "order:\n\n" ++
        "1. The system prompt core.\n");
    var rank: usize = 1;
    if (sources.has_user_instructions) {
        rank += 1;
        try writer.print("{d}. The user instructions.\n", .{rank});
    }
    if (sources.project_file_count > 0) {
        rank += 1;
        try writer.print("{d}. The project instructions.\n", .{rank});
    }
    if (sources.has_skills) {
        rank += 1;
        try writer.print("{d}. The skills.\n", .{rank});
    }
    try writer.writeAll(
        "\nA request in the conversation wins over a conflicting instruction from these sources.",
    );
    if (sources.project_file_count > 1) try writer.writeAll(
        "\nA more specific project instruction file wins in its own directory tree.",
    );
}

fn writeInstructions(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: *const InstructionsOptions,
) !void {
    try writer.print("\n\n## {s}\n\n<{s}>\n", .{ options.title, options.tag });
    for (options.files) |file| {
        try writer.writeAll("  <instruction_file");
        if (options.include_paths) {
            try writer.writeAll(" path=\"");
            try writePath(gpa, writer, file.path);
            try writer.writeByte('"');
        }
        try writer.writeAll(">\n");
        try writer.writeAll(file.content);
        if (!std.mem.endsWith(u8, file.content, "\n")) try writer.writeByte('\n');
        try writer.writeAll("  </instruction_file>\n");
    }
    try writer.print("</{s}>", .{options.tag});
}

fn dateUtc(timestamp: std.Io.Timestamp) ?[10]u8 {
    const timestamp_nanoseconds = timestamp.toNanoseconds();
    if (timestamp_nanoseconds < 0 or
        timestamp_nanoseconds > date_timestamp_nanoseconds_max)
    {
        return null;
    }
    const epoch_seconds: std.time.epoch.EpochSeconds = .{
        .secs = @intCast(@divFloor(timestamp_nanoseconds, std.time.ns_per_s)),
    };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    var date: [10]u8 = undefined;
    const rendered = std.mem.print(&date, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch unreachable;
    std.debug.assert(rendered.len == date.len);
    return date;
}

fn writeDate(writer: *std.Io.Writer, current_time: std.Io.Timestamp) !void {
    if (dateUtc(current_time)) |date| {
        try writer.print("<current_date>{s}</current_date>", .{date});
    } else try writer.writeAll("<current_date />");
}

fn writeEnvironment(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: *const Options,
) !void {
    try writer.writeAll("\n\n## Environment\n\n<environment>\n  ");
    try writeDate(writer, options.current_time);
    try writer.writeAll("\n  <working_directory>");
    try writePath(gpa, writer, options.working_directory);
    try writer.writeAll("</working_directory>\n");
    if (options.project_instructions.projectRoot()) |project_root| {
        try writer.writeAll("  <repository_root>");
        try writePath(gpa, writer, project_root);
        try writer.writeAll("</repository_root>\n");
    } else {
        try writer.writeAll("  <repository_root />\n");
    }
    if (options.commands) |commands| {
        var timeout_buffer: [24]u8 = undefined;
        try writer.print("  <default_bash_timeout>{s}</default_bash_timeout>\n", .{
            core.text.duration(&timeout_buffer, @intCast(commands.bash_timeout_ms)),
        });
    }
    try writer.writeAll("</environment>");
}

fn writeSandbox(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    maybe_sandbox: ?*const tools.Sandbox,
) !void {
    try writer.writeAll("\n\n## Sandbox\n\n");
    const sandbox = maybe_sandbox orelse
        return writer.writeAll("Drinky runs the tools without a sandbox on this system.");
    try writer.writeAll(
        "Commands and the file tools can write only in the directories below and in the " ++
            "files of Drinky that the describe_drinky tool names.\n" ++
            "A command fails with \"Operation not permitted\" when it writes elsewhere.\n" ++
            "The write tool and the edit tool refuse a path elsewhere.\n" ++
            "Programs with the setuid bit, such as ps and sudo, do not start.\n" ++
            "A program that starts its own sandbox fails, so run swift build with " ++
            "--disable-sandbox.\n" ++
            "Ask the user to run a command that needs more access.\n" ++
            "Ask the user to add a needed directory to ~/.drinky/sandbox.json, because only " ++
            "the user can change it.\n" ++
            "A change of that file takes effect at the next clear of the conversation or start " ++
            "of Drinky.\n\n" ++
            "<writable_directories>\n",
    );
    for (sandbox.directories) |directory| {
        try writer.writeAll("  <directory>");
        try writePath(gpa, writer, directory);
        try writer.writeAll("</directory>\n");
    }
    try writer.writeAll("</writable_directories>");
}

fn anyAdvertised(options: *const Options) bool {
    for (options.skills) |*skill| {
        if (skill.advertised(options.surface)) return true;
    }
    return false;
}

fn writeSkills(gpa: std.mem.Allocator, writer: *std.Io.Writer, options: *const Options) !void {
    try writer.writeAll("\n\n## Skills\n\n");
    try writer.writeAll(
        "The skills below provide specialized instructions.\n" ++
            "When the user requests a skill or the task matches a skill description, read the " ++
            "skill file before you proceed.\n\n" ++
            "<skills>\n",
    );
    for (options.skills) |*skill| {
        if (!skill.advertised(options.surface)) continue;
        try writer.writeAll("  <skill_file path=\"");
        try writePath(gpa, writer, skill.path);
        try writer.writeAll("\">\n    <name>");
        try writeEscaped(writer, skill.name);
        try writer.writeAll("</name>\n    <description>");
        try writeEscaped(writer, skill.description);
        if (skill.description_truncated) try writer.writeAll("…");
        try writer.writeAll("</description>\n  </skill_file>\n");
    }
    try writer.writeAll("</skills>");
}

fn writeRequiredSkills(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    options: *const Options,
) !void {
    try writer.writeAll("\n\n## Required skills\n\n");
    try writer.writeAll("A rule below pairs a path pattern with a skill file.\n");
    if (options.commands == null) {
        try writer.writeAll(
            "Drinky sends you the whole skill file after you first read a matching file.\n" ++
                "Follow that skill file for every matching file.\n\n",
        );
    } else try writer.writeAll(
        "Drinky sends you the whole skill file after you first read a matching file, and " ++
            "after it refuses a write or edit of one.\n" ++
            "Drinky refuses the write and edit tools for a matching file until the whole " ++
            "skill file is in this conversation.\n" ++
            "Follow that skill file for every matching file.\n" ++
            "Read it yourself before you change such a file with bash.\n\n",
    );
    try writer.writeAll("<required_skills>\n");
    for (options.required_skills) |rule| {
        try writer.writeAll("  <required_skill pattern=\"");
        try writeEscaped(writer, rule.glob);
        try writer.writeAll("\" skill=\"");
        try writeEscaped(writer, rule.skill);
        try writer.writeAll("\" path=\"");
        try writePath(gpa, writer, rule.source);
        try writer.writeAll("\" />\n");
    }
    try writer.writeAll("</required_skills>");
}

fn writePath(gpa: std.mem.Allocator, writer: *std.Io.Writer, path: []const u8) !void {
    const display = try escape.display(gpa, path);
    defer gpa.free(display);
    try writeEscaped(writer, display);
}

fn writeEscaped(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try writer.writeAll("&amp;"),
        '<' => try writer.writeAll("&lt;"),
        '>' => try writer.writeAll("&gt;"),
        '"' => try writer.writeAll("&quot;"),
        '\'' => try writer.writeAll("&apos;"),
        else => try writer.writeByte(byte),
    };
}

test "UTC date formatting handles bounds and a leap day" {
    const epoch_date = dateUtc(.zero).?;
    try std.testing.expectEqualStrings("1970-01-01", &epoch_date);

    const leap_date = dateUtc(.fromNanoseconds(951_782_400 * std.time.ns_per_s)).?;
    try std.testing.expectEqualStrings("2000-02-29", &leap_date);

    const final_date = dateUtc(.fromNanoseconds(date_timestamp_nanoseconds_max)).?;
    try std.testing.expectEqualStrings("9999-12-31", &final_date);
    try std.testing.expectEqual(@as(?[10]u8, null), dateUtc(.fromNanoseconds(-1)));
    try std.testing.expectEqual(
        @as(?[10]u8, null),
        dateUtc(.fromNanoseconds(date_timestamp_nanoseconds_max + 1)),
    );
}

const test_core = default_core ++ "\n\n## Frontend\n\n" ++
    testing.frontend_default.instructions;

const default_timeout = "  <default_bash_timeout>2m 0s</default_bash_timeout>\n";

const no_sandbox = "\n\n## Sandbox\n\nDrinky runs the tools without a sandbox on this system.";

const no_instructions: discovery.instructions.Result = .init(std.testing.allocator, .project);

fn emptyOptions() Options {
    return .{
        .current_time = .zero,
        .frontend_instructions = testing.frontend_default.instructions,
        .working_directory = "/work",
        .commands = .{ .bash_timeout_ms = 120_000, .sandbox = null },
        .user_instructions = &.{},
        .project_instructions = &no_instructions,
        .skills = &.{},
        .required_skills = &.{},
        .surface = .session,
    };
}

fn testSkill(options: *const struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    description_truncated: bool = false,
    model_invocation_disabled: bool = false,
    run_hidden: bool = false,
    scope: discovery.skills.Skill.Scope = .user,
}) discovery.skills.Skill {
    return .{
        .name = options.name,
        .description = options.description,
        .description_truncated = options.description_truncated,
        .path = options.path,
        .model_invocation_disabled = options.model_invocation_disabled,
        .run_hidden = options.run_hidden,
        .scope = options.scope,
    };
}

test "a wall clock outside the supported years empties the date but composes" {
    const gpa = std.testing.allocator;
    var options = emptyOptions();
    options.current_time = .fromNanoseconds(-1);
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);
    try std.testing.expectEqualStrings(
        test_core ++ "\n\n## Environment\n\n<environment>\n" ++
            "  <current_date />\n" ++
            "  <working_directory>/work</working_directory>\n" ++
            "  <repository_root />\n" ++ default_timeout ++ "</environment>" ++ no_sandbox,
        prompt,
    );
}

test "composition orders sections and preserves instruction Markdown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tree: testing.Tree = try .init();
    defer tree.deinit();

    const broad = "# Broad\n\n```sh\nleft && printf '<tag>'\n```\n";
    try tree.directory("repo&root/.git");
    try tree.write("repo&root/AGENTS.md", broad);
    try tree.write("repo&root/package/AGENTS.md", "specific");
    const working_directory = try tree.path("repo&root/package");
    var discovered = try discovery.instructions.discover(gpa, io, working_directory);
    defer discovered.deinit();

    const skill_items = [_]discovery.skills.Skill{
        testSkill(&.{
            .name = "example",
            .description = "Use <this> & \"that\"",
            .path = "/skills/a'b/SKILL.md",
            .description_truncated = true,
        }),
        testSkill(&.{
            .name = "second",
            .description = "Use the second skill.",
            .path = "/skills/second/SKILL.md",
            .scope = .project,
        }),
        testSkill(&.{
            .name = "hidden",
            .description = "not shown",
            .path = "/skills/hidden/SKILL.md",
            .model_invocation_disabled = true,
        }),
    };
    var options = emptyOptions();
    options.working_directory = working_directory;
    options.project_instructions = &discovered;
    options.skills = &skill_items;
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);

    try std.testing.expect(std.mem.startsWith(u8, prompt, test_core));
    const environment_index = std.mem.find(u8, prompt, "## Environment").?;
    const precedence_index = std.mem.find(u8, prompt, "## Instruction precedence").?;
    const project_index = std.mem.find(u8, prompt, "## Project instructions").?;
    const skills_index = std.mem.find(u8, prompt, "## Skills").?;
    try std.testing.expect(environment_index < precedence_index);
    try std.testing.expect(precedence_index < project_index);
    try std.testing.expect(project_index < skills_index);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "<current_date>1970-01-01</current_date>",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "1. The system prompt core.\n" ++
            "2. The project instructions.\n" ++
            "3. The skills.\n\n" ++
            "A request in the conversation wins over a conflicting instruction from these " ++
            "sources.\n" ++
            "A more specific project instruction file wins in its own directory tree.",
    ) != null);
    try std.testing.expect(std.mem.find(u8, prompt, "The user instructions.") == null);
    try std.testing.expect(std.mem.find(u8, prompt, "repo&amp;root/package") != null);
    try std.testing.expect(std.mem.find(u8, prompt, broad) != null);
    try std.testing.expect(std.mem.find(u8, prompt, "left &amp;&amp;") == null);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "Use &lt;this&gt; &amp; &quot;that&quot;…",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "The skills below provide specialized instructions.\n" ++
            "When the user requests a skill or the task matches a skill description, read the " ++
            "skill file before you proceed.\n\n" ++
            "<skills>\n  <skill_file path=\"/skills/a&apos;b/SKILL.md\">",
    ) != null);
    try std.testing.expect(std.mem.find(u8, prompt, "<location>") == null);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "<skill_file path=\"/skills/second/SKILL.md\">\n" ++
            "    <name>second</name>\n" ++
            "    <description>Use the second skill.</description>",
    ) != null);
    try std.testing.expect(std.mem.find(u8, prompt, "<name>hidden</name>") == null);
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, prompt, "<skill_file path="),
    );
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "## Project instructions\n\n" ++
            "<project_instructions>\n" ++
            "  <instruction_file path=\"",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "  </instruction_file>\n</project_instructions>\n\n## Skills",
    ) != null);
    const broad_index = std.mem.find(u8, prompt, "# Broad").?;
    const specific_index = std.mem.find(u8, prompt, "\">\nspecific\n").?;
    try std.testing.expect(broad_index < specific_index);
}

test "configured user instructions keep their order and omit paths only in an isolated run" {
    const gpa = std.testing.allocator;
    const user_instructions = [_]discovery.instructions.File{
        .{
            .path = "/home/a&b/first.md",
            .content = "# Tone\n\nKeep <xml> && shell operators.",
            .identity = "/home/a&b/first.md",
        },
        .{
            .path = "/home/second.md",
            .content = "Use direct language.\n",
            .identity = "/home/second.md",
        },
    };
    var options = emptyOptions();
    options.current_time = .fromNanoseconds(1_785_628_800 * std.time.ns_per_s);
    options.user_instructions = &user_instructions;
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);

    try std.testing.expectEqualStrings(
        test_core ++ "\n\n## Environment\n\n<environment>\n" ++
            "  <current_date>2026-08-02</current_date>\n" ++
            "  <working_directory>/work</working_directory>\n" ++
            "  <repository_root />\n" ++
            default_timeout ++
            "</environment>" ++ no_sandbox ++ "\n\n" ++
            "## Instruction precedence\n\n" ++
            "Drinky gives you instructions from the sources below. Where two conflict, obey " ++
            "this order:\n\n" ++
            "1. The system prompt core.\n" ++
            "2. The user instructions.\n\n" ++
            "A request in the conversation wins over a conflicting instruction from these " ++
            "sources.\n\n" ++
            "## User instructions\n\n" ++
            "<user_instructions>\n" ++
            "  <instruction_file path=\"/home/a&amp;b/first.md\">\n" ++
            "# Tone\n\nKeep <xml> && shell operators.\n" ++
            "  </instruction_file>\n" ++
            "  <instruction_file path=\"/home/second.md\">\n" ++
            "Use direct language.\n" ++
            "  </instruction_file>\n" ++
            "</user_instructions>",
        prompt,
    );
    try std.testing.checkAllAllocationFailures(
        core.testing.no_resize_allocator,
        checkIsolatedInstructions,
        .{&user_instructions},
    );
}

fn checkIsolatedInstructions(
    gpa: std.mem.Allocator,
    files: []const discovery.instructions.File,
) !void {
    const prompt = try isolated(gpa, &.{
        .current_time = .zero,
        .frontend_instructions = testing.frontend_default.instructions,
        .user_instructions = files,
    });
    defer gpa.free(prompt);
    try std.testing.expect(std.mem.find(u8, prompt, "/home/") == null);
    const section = std.mem.find(u8, prompt, "<user_instructions>").?;
    var rest = prompt[section..];
    for (files) |file| {
        const start = std.mem.find(u8, rest, file.content) orelse return error.TestExpectedContent;
        rest = rest[start + file.content.len ..];
    }
}

test "an isolated prompt states precedence only for configured user instructions" {
    const gpa = std.testing.allocator;
    const prompt = try isolated(gpa, &.{
        .current_time = .zero,
        .frontend_instructions = testing.frontend_default.instructions,
        .user_instructions = &.{.{
            .path = "/home/rules.md",
            .identity = "/home/rules.md",
            .content = "Reply in German.",
        }},
    });
    defer gpa.free(prompt);
    try testing.expectContains(prompt, "Reply in German.");
    try testing.expectContains(prompt, "1. The system prompt core.\n" ++
        "2. The user instructions.\n\n" ++
        "A request in the conversation wins over a conflicting instruction from these " ++
        "sources.\n\n## User instructions");

    const empty = try isolated(gpa, &.{
        .current_time = .zero,
        .frontend_instructions = testing.frontend_default.instructions,
        .user_instructions = &.{},
    });
    defer gpa.free(empty);
    try std.testing.expect(std.mem.find(u8, empty, "## Instruction precedence") == null);
}

test "the required skills section names every rule and stays out without one" {
    const gpa = std.testing.allocator;
    const skill_items = [_]discovery.skills.Skill{
        testSkill(&.{
            .name = "zig-style",
            .description = "Zig conventions.",
            .path = "/work/.agents/skills/zig-style/SKILL.md",
            .scope = .project,
        }),
    };
    const rules = [_]tools.SkillGuard.Rule{
        .{
            .glob = "**/*.zig",
            .skill = "zig-style",
            .source = "/work/.agents/skills/zig-style/SKILL.md",
        },
        .{ .glob = "src/<b>/*.ts", .skill = "ts-style", .source = "/work/skills/ts/SKILL.md" },
    };
    var options = emptyOptions();
    options.skills = &skill_items;
    options.required_skills = &rules;
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);

    const skills_index = std.mem.find(u8, prompt, "## Skills").?;
    const required_index = std.mem.find(u8, prompt, "## Required skills").?;
    try std.testing.expect(skills_index < required_index);
    options.commands = null;
    const read_only = try compose(gpa, &options);
    defer gpa.free(read_only);
    for ([_][]const u8{ prompt, read_only }) |instructions| try testing.expectContains(
        instructions,
        "Drinky sends you the whole skill file after you first read a matching file",
    );
    for ([_][]const u8{
        "after it refuses a write or edit of one.",
        "Drinky refuses the write and edit tools for a matching file until the whole skill file " ++
            "is in this conversation.",
        "Read it yourself before you change such a file with bash.",
    }) |text| {
        try testing.expectContains(prompt, text);
        try std.testing.expect(std.mem.find(u8, read_only, text) == null);
    }
    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "<required_skills>\n" ++
            "  <required_skill pattern=\"**/*.zig\" skill=\"zig-style\" " ++
            "path=\"/work/.agents/skills/zig-style/SKILL.md\" />\n" ++
            "  <required_skill pattern=\"src/&lt;b&gt;/*.ts\" skill=\"ts-style\" " ++
            "path=\"/work/skills/ts/SKILL.md\" />\n" ++
            "</required_skills>",
    ) != null);

    var plain_options = emptyOptions();
    plain_options.skills = &skill_items;
    const plain = try compose(gpa, &plain_options);
    defer gpa.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "## Skills") != null);
    try std.testing.expect(std.mem.find(u8, plain, "## Required skills") == null);
}

test "the sandbox section lists each writable directory after the environment" {
    const gpa = std.testing.allocator;
    const sandbox: tools.Sandbox = .{
        .directories = &.{ "/work", "/tmp/a&b" },
        .files = &.{"/home/.drinky/auth.json"},
        .protected = &.{},
    };
    var options = emptyOptions();
    options.commands.?.sandbox = &sandbox;
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);
    try std.testing.expect(std.mem.endsWith(
        u8,
        prompt,
        "</environment>\n\n## Sandbox\n\n" ++
            "Commands and the file tools can write only in the directories below and in the " ++
            "files of Drinky that the describe_drinky tool names.\n" ++
            "A command fails with \"Operation not permitted\" when it writes elsewhere.\n" ++
            "The write tool and the edit tool refuse a path elsewhere.\n" ++
            "Programs with the setuid bit, such as ps and sudo, do not start.\n" ++
            "A program that starts its own sandbox fails, so run swift build with " ++
            "--disable-sandbox.\n" ++
            "Ask the user to run a command that needs more access.\n" ++
            "Ask the user to add a needed directory to ~/.drinky/sandbox.json, because only " ++
            "the user can change it.\n" ++
            "A change of that file takes effect at the next clear of the conversation or start " ++
            "of Drinky.\n\n" ++
            "<writable_directories>\n" ++
            "  <directory>/work</directory>\n" ++
            "  <directory>/tmp/a&amp;b</directory>\n" ++
            "</writable_directories>",
    ));
}

test "generated paths cannot add prompt lines or controls" {
    const gpa = std.testing.allocator;
    var options = emptyOptions();
    options.working_directory = "/work\n```\x1b\xe2\x80\xae&\"'";
    const prompt = try compose(gpa, &options);
    defer gpa.free(prompt);

    try std.testing.expect(std.mem.find(
        u8,
        prompt,
        "  <working_directory>/work\\x0a```\\x1b\\xe2\\x80\\xae&amp;&quot;&apos;" ++
            "</working_directory>\n",
    ) != null);
}

test "a session lists a skill that its metadata hides from a run, and a run leaves it out" {
    const gpa = std.testing.allocator;
    const skill_items = [_]discovery.skills.Skill{
        testSkill(&.{
            .name = "review",
            .description = "Review through a second agent.",
            .path = "/skills/review/SKILL.md",
            .run_hidden = true,
        }),
    };
    var session_options = emptyOptions();
    session_options.skills = &skill_items;
    const session_prompt = try compose(gpa, &session_options);
    defer gpa.free(session_prompt);
    try std.testing.expect(std.mem.find(u8, session_prompt, "<name>review</name>") != null);
    try std.testing.expect(std.mem.find(u8, session_prompt, "2. The skills.") != null);

    var run_options = emptyOptions();
    run_options.skills = &skill_items;
    run_options.surface = .run;
    const run_prompt = try compose(gpa, &run_options);
    defer gpa.free(run_prompt);
    try std.testing.expectEqualStrings(
        test_core ++ "\n\n## Environment\n\n<environment>\n" ++
            "  <current_date>1970-01-01</current_date>\n" ++
            "  <working_directory>/work</working_directory>\n" ++
            "  <repository_root />\n" ++ default_timeout ++ "</environment>" ++ no_sandbox,
        run_prompt,
    );
}

test "empty project and skill sections are omitted independently" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const hidden_items = [_]discovery.skills.Skill{
        testSkill(&.{
            .name = "hidden",
            .description = "manual only",
            .path = "/hidden/SKILL.md",
            .model_invocation_disabled = true,
        }),
    };
    var empty_options = emptyOptions();
    empty_options.working_directory = "/work&space";
    empty_options.skills = &hidden_items;
    const empty_prompt = try compose(gpa, &empty_options);
    defer gpa.free(empty_prompt);
    try std.testing.expectEqualStrings(
        test_core ++ "\n\n## Environment\n\n<environment>\n" ++
            "  <current_date>1970-01-01</current_date>\n" ++
            "  <working_directory>/work&amp;space</working_directory>\n" ++
            "  <repository_root />\n" ++ default_timeout ++ "</environment>" ++ no_sandbox,
        empty_prompt,
    );

    const visible_items = [_]discovery.skills.Skill{
        testSkill(&.{ .name = "visible", .description = "shown", .path = "/visible/SKILL.md" }),
    };
    var skill_options = emptyOptions();
    skill_options.skills = &visible_items;
    const skill_prompt = try compose(gpa, &skill_options);
    defer gpa.free(skill_prompt);
    try std.testing.expect(std.mem.find(u8, skill_prompt, "## Project instructions") == null);
    try std.testing.expect(std.mem.find(u8, skill_prompt, "## Skills") != null);

    var tree: testing.Tree = try .init();
    defer tree.deinit();
    try tree.directory("repo/.git");
    try tree.write("repo/AGENTS.md", "project");
    const working_directory = try tree.path("repo");
    var project_instructions = try discovery.instructions.discover(gpa, io, working_directory);
    defer project_instructions.deinit();
    var project_options = emptyOptions();
    project_options.working_directory = working_directory;
    project_options.project_instructions = &project_instructions;
    project_options.skills = &hidden_items;
    const project_prompt = try compose(gpa, &project_options);
    defer gpa.free(project_prompt);
    try std.testing.expect(std.mem.find(u8, project_prompt, "## Project instructions") != null);
    try std.testing.expect(std.mem.find(u8, project_prompt, "## Skills") == null);
}
