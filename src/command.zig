const std = @import("std");
const application = @import("application");
const reference = @import("reference.zig");

const ui = @import("ui/root.zig");

pub fn name(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "/")) return null;
    const body = line[1..];
    const end = std.mem.findAny(u8, body, application.reference.blank_bytes) orelse body.len;
    return body[0..end];
}

pub fn skillName(command_name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, command_name, reference.skill_prefix)) return null;
    const skill = command_name[reference.skill_prefix.len..];
    return if (skill.len == 0) null else skill;
}

fn exactLookup(command_name: []const u8) ?reference.Command {
    for (std.enums.values(reference.Command)) |command| {
        const alias = reference.commands.get(command).alias;
        if (alias.len > 0 and std.mem.eql(u8, alias[1..], command_name)) return command;
    }
    return std.meta.stringToEnum(reference.Command, command_name);
}

fn availableDuringTurn(command: reference.Command) bool {
    return command == .help or reference.commands.get(command).during_turn;
}

fn lookupMode(
    command_name: []const u8,
    during_turn: bool,
    action: enum { submit, complete },
) ?reference.Command {
    const submit = switch (action) {
        .submit => true,
        .complete => false,
    };
    if (exactLookup(command_name)) |command| return if (submit) command else null;
    if (command_name.len == 0) return null;
    var found: ?reference.Command = null;
    for (std.enums.values(reference.Command)) |candidate| {
        if (submit and candidate == .new) continue;
        if (during_turn and !availableDuringTurn(candidate)) continue;
        if (!std.mem.startsWith(u8, @tagName(candidate), command_name)) continue;
        if (found != null) return null;
        found = candidate;
    }
    return found;
}

pub fn lookup(command_name: []const u8) ?reference.Command {
    return lookupMode(command_name, false, .submit);
}

pub fn lookupDuringTurn(command_name: []const u8) ?reference.Command {
    return lookupMode(command_name, true, .submit);
}

pub fn completionSuffix(line: []const u8, during_turn: bool) ?[]const u8 {
    const prefix = name(line) orelse return null;
    if (line.len != 1 + prefix.len) return null;
    const command = lookupMode(prefix, during_turn, .complete) orelse return null;
    return @tagName(command)[prefix.len..];
}

pub fn tail(line: []const u8, command_name: []const u8) []const u8 {
    std.debug.assert(std.mem.startsWith(u8, line[1..], command_name));
    return std.mem.trim(u8, line[1 + command_name.len ..], application.reference.blank_bytes);
}

const Issue = struct {
    kind: Kind,
    message: ui.Message,

    const Kind = enum { invalid, unavailable, help };
};

fn invalid(
    gpa: std.mem.Allocator,
    comptime format: []const u8,
    value: []const u8,
) error{OutOfMemory}!Issue {
    return .{
        .kind = .invalid,
        .message = try ui.Message.print(gpa, .warning, format, .{value}),
    };
}

fn turnRefusal(gpa: std.mem.Allocator, command_name: []const u8) error{OutOfMemory}!Issue {
    return .{
        .kind = .unavailable,
        .message = try ui.Message.print(
            gpa,
            .warning,
            "The command /{s} cannot run while a turn runs.",
            .{command_name},
        ),
    };
}

fn checkMode(
    gpa: std.mem.Allocator,
    line: []const u8,
    skills: []const application.query.Skill,
    during_turn: bool,
) error{OutOfMemory}!?Issue {
    const command_name = name(line) orelse return null;
    if (skillName(command_name)) |skill| {
        for (skills) |known| {
            if (!std.mem.eql(u8, known.name, skill)) continue;
            if (during_turn) return try turnRefusal(gpa, command_name);
            return null;
        }
        return try invalid(gpa, "Drinky does not recognize the skill {s}.", skill);
    }
    const resolved = lookupMode(command_name, during_turn, .submit) orelse
        return try invalid(gpa, "Drinky does not recognize the command /{s}.", command_name);
    if (tail(line, command_name).len > 0)
        return try invalid(gpa, "The command /{s} takes no argument.", command_name);
    if (!during_turn) return null;
    if (resolved == .help) return .{
        .kind = .help,
        .message = try ui.Message.print(
            gpa,
            .information,
            "Commands during a turn: " ++ comptime reference.turnCommands("") ++ ".",
            .{},
        ),
    };
    if (!availableDuringTurn(resolved)) return try turnRefusal(gpa, command_name);
    return null;
}

pub fn check(
    gpa: std.mem.Allocator,
    line: []const u8,
    skills: []const application.query.Skill,
) error{OutOfMemory}!?ui.Message {
    const issue = try checkMode(gpa, line, skills, false) orelse return null;
    return issue.message;
}

pub fn checkDuringTurn(
    gpa: std.mem.Allocator,
    line: []const u8,
    skills: []const application.query.Skill,
) error{OutOfMemory}!?Issue {
    return checkMode(gpa, line, skills, true);
}

test "check reports only what keeps a line unrunnable" {
    const gpa = std.testing.allocator;
    const skills = [_]application.query.Skill{.{ .name = "demo", .description = "Demo." }};
    for ([_][]const u8{ "/effort", "/effort \n ", "not a command", "", "/skill:demo it" }) |line|
        try std.testing.expect(try check(gpa, line, &skills) == null);
    const cases = [_]struct { line: []const u8, text: []const u8 }{
        .{ .line = "/nope", .text = "Drinky does not recognize the command /nope." },
        .{ .line = "/nope\n", .text = "Drinky does not recognize the command /nope." },
        .{ .line = "/compact", .text = "Drinky does not recognize the command /compact." },
        .{ .line = "/effort high", .text = "The command /effort takes no argument." },
        .{ .line = "/new\nmust go", .text = "The command /new takes no argument." },
        .{ .line = "/help me", .text = "The command /help takes no argument." },
        .{ .line = "/skill: do it", .text = "The command /skill: takes no argument." },
        .{ .line = "/skill:nope", .text = "Drinky does not recognize the skill nope." },
    };
    for (cases) |case| try expectMessage(try check(gpa, case.line, &skills), .warning, case.text);
}

const no_skills: []const application.query.Skill = &.{};

fn expectMessage(
    maybe_message: ?ui.Message,
    severity: ui.Message.Severity,
    text: []const u8,
) !void {
    const message = maybe_message orelse return error.TestExpectedMessage;
    defer message.deinit(std.testing.allocator);
    try std.testing.expectEqual(severity, message.severity);
    try std.testing.expectEqualStrings(text, message.content);
}

fn expectIssue(
    maybe_issue: ?Issue,
    kind: Issue.Kind,
    severity: ui.Message.Severity,
    text: []const u8,
) !void {
    const issue = maybe_issue orelse return error.TestExpectedMessage;
    try expectMessage(issue.message, severity, text);
    try std.testing.expectEqual(kind, issue.kind);
}

test "a turn accepts a message and display toggles, and refuses other commands" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try checkDuringTurn(gpa, "a message", no_skills) == null);
    try std.testing.expect(try checkDuringTurn(gpa, "/raw", no_skills) == null);
    try std.testing.expect(try checkDuringTurn(gpa, "/verbose", no_skills) == null);
    const notice = "Commands during a turn: /raw, /verbose.";
    const cases = [_]struct {
        line: []const u8,
        kind: Issue.Kind,
        severity: ui.Message.Severity,
        text: []const u8,
    }{
        .{ .line = "/verbose extra", .kind = .invalid, .severity = .warning, .text = "The " ++
            "command /verbose takes no argument." },
        .{ .line = "/effort", .kind = .unavailable, .severity = .warning, .text = "The command " ++
            "/effort cannot run while a turn runs." },
        .{ .line = "/nope", .kind = .invalid, .severity = .warning, .text = "Drinky does not " ++
            "recognize the command /nope." },
        .{ .line = "/", .kind = .help, .severity = .information, .text = notice },
        .{ .line = "/help", .kind = .help, .severity = .information, .text = notice },
    };
    for (cases) |case| {
        const issue = try checkDuringTurn(gpa, case.line, no_skills);
        try expectIssue(issue, case.kind, case.severity, case.text);
    }
}

test "a line resolves its command, its aliases, its skill, and its trimmed tail" {
    try std.testing.expect(name("just a message") == null);
    try std.testing.expect(name(" /new") == null);
    const cases = [_]struct { line: []const u8, command: reference.Command }{
        .{ .line = "/", .command = .help },
        .{ .line = "/skill:", .command = .skill },
        .{ .line = "/new", .command = .new },
    };
    for (cases) |case| try std.testing.expectEqual(case.command, lookup(name(case.line).?).?);
    try std.testing.expectEqualStrings("alpha", skillName(name("/skill:alpha it").?).?);
    try std.testing.expect(skillName("skill:") == null);
    const line = "/skill:alpha Keep decisions.\nPreserve the checks.\n";
    try std.testing.expectEqualStrings(
        "Keep decisions.\nPreserve the checks.",
        tail(line, name(line).?),
    );
}

test "prefix lookup preserves exact commands, aliases, and skill syntax" {
    const cases = [_]struct { name: []const u8, command: reference.Command }{
        .{ .name = "effort", .command = .effort },
        .{ .name = "eff", .command = .effort },
        .{ .name = "logo", .command = .logout },
        .{ .name = "sk", .command = .skill },
        .{ .name = "", .command = .help },
        .{ .name = "skill:", .command = .skill },
        .{ .name = "new", .command = .new },
    };
    for (cases) |case| try std.testing.expectEqual(case.command, lookup(case.name).?);
    try std.testing.expectEqualStrings("alpha", skillName("skill:alpha").?);
    for ([_][]const u8{ "n", "ne", "s", "l", "r", "nope" }) |command_name|
        try std.testing.expect(lookup(command_name) == null);
}

test "turn prefixes use availability and preserve exact refusals" {
    const gpa = std.testing.allocator;
    const skills = [_]application.query.Skill{.{ .name = "demo", .description = "Demo." }};
    try std.testing.expect(try checkDuringTurn(gpa, "/r", &skills) == null);
    try std.testing.expect(try checkDuringTurn(gpa, "/v", &skills) == null);
    try expectIssue(
        try checkDuringTurn(gpa, "/h", &skills),
        .help,
        .information,
        "Commands during a turn: /raw, /verbose.",
    );
    for ([_][]const u8{ "/eff", "/n", "/ne", "/s" }) |line| {
        const expected = try std.fmt.allocPrint(
            gpa,
            "Drinky does not recognize the command {s}.",
            .{line},
        );
        defer gpa.free(expected);
        try expectIssue(try checkDuringTurn(gpa, line, &skills), .invalid, .warning, expected);
    }
    try expectIssue(
        try checkDuringTurn(gpa, "/effort", &skills),
        .unavailable,
        .warning,
        "The command /effort cannot run while a turn runs.",
    );
    try expectIssue(
        try checkDuringTurn(gpa, "/new", &skills),
        .unavailable,
        .warning,
        "The command /new cannot run while a turn runs.",
    );
    try expectIssue(
        try checkDuringTurn(gpa, "/effort high", &skills),
        .invalid,
        .warning,
        "The command /effort takes no argument.",
    );
    try expectIssue(
        try checkDuringTurn(gpa, "/skill:demo", &skills),
        .unavailable,
        .warning,
        "The command /skill:demo cannot run while a turn runs.",
    );
    try expectIssue(
        try checkDuringTurn(gpa, "/skill:nope", &skills),
        .invalid,
        .warning,
        "Drinky does not recognize the skill nope.",
    );
}

test "prefix arguments keep the existing validation" {
    const gpa = std.testing.allocator;
    try expectMessage(
        try check(gpa, "/eff high", no_skills),
        .warning,
        "The command /eff takes no argument.",
    );
    try expectMessage(
        try check(gpa, "/s high", no_skills),
        .warning,
        "Drinky does not recognize the command /s.",
    );
    try expectIssue(
        try checkDuringTurn(gpa, "/r high", no_skills),
        .invalid,
        .warning,
        "The command /r takes no argument.",
    );
}
