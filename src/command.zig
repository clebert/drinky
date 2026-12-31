const std = @import("std");
const application = @import("application");
const reference = @import("reference.zig");

const ui = @import("ui/root.zig");

pub fn parse(line: []const u8) ?Line {
    if (!std.mem.startsWith(u8, line, "/")) return null;
    const body = line[1..];
    const end = std.mem.findAny(u8, body, application.reference.blank_bytes) orelse body.len;
    return .{ .text = line, .name = body[0..end] };
}

fn skillName(command_name: []const u8) ?[]const u8 {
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

pub fn completionSuffix(line: []const u8, during_turn: bool) ?[]const u8 {
    const prefix = (parse(line) orelse return null).name;
    if (line.len != 1 + prefix.len) return null;
    const command = lookupMode(prefix, during_turn, .complete) orelse return null;
    return @tagName(command)[prefix.len..];
}

const Line = struct {
    text: []const u8,
    name: []const u8,

    pub fn resolve(
        self: *const Line,
        gpa: std.mem.Allocator,
        skills: []const application.query.Skill,
        during_turn: bool,
    ) error{OutOfMemory}!Resolution {
        const tail = self.text[1 + self.name.len ..];
        const arguments = std.mem.trim(u8, tail, application.reference.blank_bytes);
        if (skillName(self.name)) |skill| {
            for (skills) |*known| {
                if (!std.mem.eql(u8, known.name, skill)) continue;
                if (during_turn) return turnRefusal(gpa, self.name);
                return .{ .skill = .{ .name = skill, .arguments = arguments, .line = self.text } };
            }
            return invalid(gpa, "Drinky does not recognize the skill {s}.", skill);
        }
        const command = lookupMode(self.name, during_turn, .submit) orelse
            return invalid(gpa, "Drinky does not recognize the command /{s}.", self.name);
        if (arguments.len > 0)
            return invalid(gpa, "The command /{s} takes no argument.", self.name);
        if (during_turn and command == .help) return .{ .help = try ui.Message.print(
            gpa,
            .information,
            "Commands during a turn: " ++ comptime reference.turnCommands("") ++ ".",
            .{},
        ) };
        if (during_turn and !availableDuringTurn(command)) return turnRefusal(gpa, self.name);
        return .{ .command = command };
    }
};

const Resolution = union(enum) {
    command: reference.Command,
    skill: application.Command.Skill,
    invalid: ui.Message,
    unavailable: ui.Message,
    help: ui.Message,
};

fn invalid(
    gpa: std.mem.Allocator,
    comptime format: []const u8,
    value: []const u8,
) error{OutOfMemory}!Resolution {
    return .{ .invalid = try ui.Message.print(gpa, .warning, format, .{value}) };
}

fn turnRefusal(gpa: std.mem.Allocator, command_name: []const u8) error{OutOfMemory}!Resolution {
    return .{ .unavailable = try ui.Message.print(
        gpa,
        .warning,
        "The command /{s} cannot run while a turn runs.",
        .{command_name},
    ) };
}

test "the prompt accepts messages, commands and skills and warns about invalid lines" {
    const gpa = std.testing.allocator;
    try std.testing.expect(parse("not a command") == null);
    try std.testing.expect(parse("") == null);
    for ([_][]const u8{ "/effort", "/effort \n " }) |line|
        try expectResolution(gpa, line, &demo, false, &.{ .command = .effort });
    try expectResolution(gpa, "/skill:demo it", &demo, false, &.{ .skill = .{
        .name = "demo",
        .arguments = "it",
        .line = "/skill:demo it",
    } });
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
    for (cases) |case|
        try expectResolution(gpa, case.line, &demo, false, &.{ .invalid = warning(case.text) });
}

const demo = [_]application.query.Skill{.{ .name = "demo", .description = "Demo." }};
const alpha = [_]application.query.Skill{.{ .name = "alpha", .description = "Alpha." }};
const turn_help: ui.Message = .{
    .severity = .information,
    .content = "Commands during a turn: /raw, /session, /verbose.",
};

fn warning(text: []const u8) ui.Message {
    return .{ .severity = .warning, .content = text };
}

fn expectResolution(
    gpa: std.mem.Allocator,
    line: []const u8,
    skills: []const application.query.Skill,
    during_turn: bool,
    expected: *const Resolution,
) !void {
    const input = parse(line) orelse return error.TestExpectedCommand;
    const actual = try input.resolve(gpa, skills, during_turn);
    defer switch (actual) {
        .command, .skill => {},
        .invalid, .unavailable, .help => |*message| message.deinit(gpa),
    };
    try std.testing.expectEqualDeep(expected.*, actual);
}

test "a turn accepts a message, the session command and display toggles" {
    const core = @import("core");
    try std.testing.expect(parse("a message") == null);
    const cases = [_]struct { line: []const u8, expected: Resolution }{
        .{ .line = "/raw", .expected = .{ .command = .raw } },
        .{ .line = "/session", .expected = .{ .command = .session } },
        .{ .line = "/verbose", .expected = .{ .command = .verbose } },
        .{ .line = "/verbose extra", .expected = .{
            .invalid = warning("The command /verbose takes no argument."),
        } },
        .{ .line = "/effort", .expected = .{
            .unavailable = warning("The command /effort cannot run while a turn runs."),
        } },
        .{ .line = "/nope", .expected = .{
            .invalid = warning("Drinky does not recognize the command /nope."),
        } },
        .{ .line = "/", .expected = .{ .help = turn_help } },
        .{ .line = "/help", .expected = .{ .help = turn_help } },
    };
    for (&cases) |*case| {
        try std.testing.checkAllAllocationFailures(
            core.testing.no_resize_allocator,
            expectResolution,
            .{ case.line, &.{}, true, &case.expected },
        );
    }
}

test "a line resolves its command, its aliases, its skill, and its trimmed tail" {
    const gpa = std.testing.allocator;
    try std.testing.expect(parse("just a message") == null);
    try std.testing.expect(parse(" /new") == null);
    const cases = [_]struct { line: []const u8, command: reference.Command }{
        .{ .line = "/", .command = .help },
        .{ .line = "/skill:", .command = .skill },
        .{ .line = "/new", .command = .new },
    };
    for (cases) |case|
        try expectResolution(gpa, case.line, &.{}, false, &.{ .command = case.command });
    try expectResolution(gpa, "/skill:alpha it", &alpha, false, &.{ .skill = .{
        .name = "alpha",
        .arguments = "it",
        .line = "/skill:alpha it",
    } });
    const line = "/skill:alpha Keep decisions.\nPreserve the checks.\n";
    try expectResolution(gpa, line, &alpha, false, &.{ .skill = .{
        .name = "alpha",
        .arguments = "Keep decisions.\nPreserve the checks.",
        .line = line,
    } });
}

test "prefix lookup preserves exact commands, aliases, and skill syntax" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { line: []const u8, command: reference.Command }{
        .{ .line = "/effort", .command = .effort },
        .{ .line = "/eff", .command = .effort },
        .{ .line = "/logo", .command = .logout },
        .{ .line = "/sk", .command = .skill },
        .{ .line = "/", .command = .help },
        .{ .line = "/skill:", .command = .skill },
        .{ .line = "/new", .command = .new },
    };
    for (cases) |case|
        try expectResolution(gpa, case.line, &alpha, false, &.{ .command = case.command });
    try expectResolution(gpa, "/skill:alpha", &alpha, false, &.{ .skill = .{
        .name = "alpha",
        .arguments = "",
        .line = "/skill:alpha",
    } });
    for ([_][]const u8{ "/n", "/ne", "/s", "/l", "/r", "/nope" }) |line|
        try expectUnknown(line, &alpha, false);
}

fn expectUnknown(
    line: []const u8,
    skills: []const application.query.Skill,
    during_turn: bool,
) !void {
    const gpa = std.testing.allocator;
    const text = try gpa.print("Drinky does not recognize the command {s}.", .{line});
    defer gpa.free(text);
    try expectResolution(gpa, line, skills, during_turn, &.{ .invalid = warning(text) });
}

test "turn prefixes use availability and preserve exact refusals" {
    const gpa = std.testing.allocator;
    try expectResolution(gpa, "/r", &demo, true, &.{ .command = .raw });
    try expectResolution(gpa, "/s", &demo, true, &.{ .command = .session });
    try expectResolution(gpa, "/v", &demo, true, &.{ .command = .verbose });
    try expectResolution(gpa, "/h", &demo, true, &.{ .help = turn_help });
    try std.testing.expectEqualStrings("ession", completionSuffix("/s", true).?);
    for ([_][]const u8{ "/eff", "/n", "/ne" }) |line|
        try expectUnknown(line, &demo, true);
    try expectResolution(gpa, "/effort", &demo, true, &.{
        .unavailable = warning("The command /effort cannot run while a turn runs."),
    });
    try expectResolution(gpa, "/new", &demo, true, &.{
        .unavailable = warning("The command /new cannot run while a turn runs."),
    });
    try expectResolution(gpa, "/effort high", &demo, true, &.{
        .invalid = warning("The command /effort takes no argument."),
    });
    try expectResolution(gpa, "/skill:demo", &demo, true, &.{
        .unavailable = warning("The command /skill:demo cannot run while a turn runs."),
    });
    try expectResolution(gpa, "/skill:nope", &demo, true, &.{
        .invalid = warning("Drinky does not recognize the skill nope."),
    });
}

test "prefix arguments keep the existing validation" {
    const gpa = std.testing.allocator;
    try expectResolution(gpa, "/eff high", &.{}, false, &.{
        .invalid = warning("The command /eff takes no argument."),
    });
    try expectResolution(gpa, "/s high", &.{}, false, &.{
        .invalid = warning("Drinky does not recognize the command /s."),
    });
    try expectResolution(gpa, "/r high", &.{}, true, &.{
        .invalid = warning("The command /r takes no argument."),
    });
}
