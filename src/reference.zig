const std = @import("std");

pub const termination_signals = [_]std.posix.SIG{ .HUP, .INT, .TERM };
pub const repeat_window_ms = 500;
pub const reading_age_ms_max = 5 * std.time.ms_per_min;
pub const information_age_ms_max = 5 * std.time.ms_per_s;
pub const command_stop_delay_ms = 500;
pub const sign_out_controls = "Esc: Stop remote revocation";
pub const stop_command_hint = "Ctrl+K: Stop";
pub const context_controls = "Ctrl+R: Continue · Ctrl+T: Handoff · Esc: Cancel turn";
pub const key_hints = [_][]const u8{
    "Enter: Send",
    "Shift+Enter: New line",
    "Esc: Cancel",
    "Ctrl+C: Clear",
    "Ctrl+D: Quit",
};

pub const Command = enum {
    effort,
    help,
    login,
    logout,
    model,
    new,
    raw,
    rewind,
    session,
    skill,
    sources,
    system,
    verbose,

    const Facts = struct {
        summary: []const u8,
        during_turn: bool = false,
        alias: []const u8 = "",
    };
};

pub const commands: std.enums.EnumArray(Command, Command.Facts) = .init(.{
    .effort = .{ .summary = "Set the reasoning effort" },
    .help = .{ .summary = "List every command", .alias = "/" },
    .login = .{ .summary = "Sign in or switch the account" },
    .logout = .{ .summary = "Drop the credentials of an account" },
    .model = .{ .summary = "Switch the model" },
    .new = .{ .summary = "Clear the conversation" },
    .raw = .{ .summary = "Toggle raw scrollback", .during_turn = true },
    .rewind = .{ .summary = "Return to an earlier prompt" },
    .session = .{ .summary = "Copy the command to resume this session", .during_turn = true },
    .skill = .{ .summary = "Pick a skill", .alias = "/" ++ skill_prefix },
    .sources = .{ .summary = "Show the loaded instruction files and skills" },
    .system = .{ .summary = "Show the complete system prompt" },
    .verbose = .{
        .summary = "Toggle thinking text, tool rows, commands, and prompts",
        .during_turn = true,
    },
});

pub const skill_prefix = @tagName(Command.skill) ++ ":";

pub fn turnCommands(comptime quote: []const u8) []const u8 {
    comptime var text: []const u8 = "";
    inline for (comptime std.enums.values(Command)) |command| {
        if (comptime commands.get(command).during_turn) {
            const separator = if (text.len == 0) "" else ", ";
            text = text ++ separator ++ quote ++ line(command) ++ quote;
        }
    }
    return text;
}

pub inline fn line(comptime command: Command) []const u8 {
    return "/" ++ @tagName(command);
}

const Summary = struct {
    name: []const u8,
    summary: []const u8,
    alias: []const u8 = "",
    tail: []const u8 = "",
};

pub const summaries = list: {
    const values = std.enums.values(Command);
    var result: [values.len + 1]Summary = undefined;
    for (values, 0..) |command, index| {
        const facts = commands.get(command);
        result[index] = .{
            .name = @tagName(command),
            .summary = facts.summary,
            .alias = facts.alias,
        };
    }
    result[values.len] = .{
        .name = skill_prefix ++ "name",
        .summary = "Load a skill",
        .tail = "the task of the skill",
    };
    break :list result;
};

comptime {
    const values = std.enums.values(Command);
    for (values[1..], 0..) |command, index| {
        if (!std.mem.lessThan(u8, @tagName(values[index]), @tagName(command)))
            @compileError("the command table must be sorted by name: " ++ @tagName(command));
    }
}
