const std = @import("std");
const terminal = @import("terminal");

pub const token_variable = "OSC7577_TOKEN";
const token_length_min = 22;
const token_length_max = 64;
const sequence_bytes_max = 2048;
const body_bytes_max = 8192;
const mac_field = ":mac=";
const mac_length = 64;

pub const Owner = struct {
    token: []const u8,
    pid: std.posix.pid_t,
    time_s: i64,
};

pub const Command = struct {
    argv: []const []const u8,
    cwd: []const u8,
};

const Signed = struct { token: []const u8, body: []const u8 };

pub fn token(environment: *const std.process.Environ.Map) ?[]const u8 {
    const value = environment.get(token_variable) orelse return null;
    if (value.len < token_length_min or value.len > token_length_max) return null;
    for (value) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
        else => return null,
    };
    return value;
}

pub fn writeReport(
    writer: *std.Io.Writer,
    owner: *const Owner,
    command: *const Command,
) std.Io.Writer.Error!void {
    var buffer: [body_bytes_max]u8 = undefined;
    var body: std.Io.Writer = .fixed(&buffer);
    const written = writeBody(&body, owner, command) catch false;
    if (!written) return writeClear(writer, owner);
    const length = terminal.escape.program_resume_set.len + body.end + mac_field.len +
        mac_length + terminal.escape.string_end.len;
    if (length > sequence_bytes_max) try writeClear(writer, owner);
    try writeSigned(writer, &.{ .token = owner.token, .body = body.buffered() });
}

pub fn writeClear(writer: *std.Io.Writer, owner: *const Owner) std.Io.Writer.Error!void {
    var buffer: [64]u8 = undefined;
    const body = std.fmt.bufPrint(&buffer, "pid={d}:time={d}:clear=1", .{
        owner.pid,
        owner.time_s,
    }) catch unreachable;
    try writeSigned(writer, &.{ .token = owner.token, .body = body });
}

fn writeBody(
    writer: *std.Io.Writer,
    owner: *const Owner,
    command: *const Command,
) std.Io.Writer.Error!bool {
    for (command.argv) |argument| if (!reportable(argument)) return false;
    if (command.argv.len == 0 or command.argv[0].len == 0 or !reportable(command.cwd)) return false;
    try writer.print("pid={d}:time={d}:argv=", .{ owner.pid, owner.time_s });
    for (command.argv, 0..) |argument, index| {
        if (index > 0) try writer.writeByte(',');
        try std.base64.standard.Encoder.encodeWriter(writer, argument);
    }
    try writer.writeAll(":cwd=");
    try std.base64.standard.Encoder.encodeWriter(writer, command.cwd);
    return true;
}

fn writeSigned(writer: *std.Io.Writer, signed: *const Signed) std.Io.Writer.Error!void {
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    hash.update(signed.body);
    hash.update(":");
    hash.update(signed.token);
    const mac = std.fmt.bytesToHex(hash.finalResult(), .lower);
    try writer.print("{s}{s}" ++ mac_field ++ "{s}{s}", .{
        terminal.escape.program_resume_set,
        signed.body,
        &mac,
        terminal.escape.string_end,
    });
}

fn reportable(text: []const u8) bool {
    const view = std.unicode.Utf8View.init(text) catch return false;
    var codepoints = view.iterator();
    while (codepoints.nextCodepoint()) |codepoint| {
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) return false;
    }
    return true;
}

test "a report and a clear carry the mac of the protocol examples" {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeReport(&writer, &example_owner, &.{
        .argv = &.{"lazygit"},
        .cwd = "/home/user/src/project",
    });
    try writeClear(&writer, &example_owner);
    try std.testing.expectEqualStrings(
        "\x1b]7577;pid=74877:time=1795543200:argv=bGF6eWdpdA==:" ++
            "cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:" ++
            "mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1\x1b\\" ++
            "\x1b]7577;pid=74877:time=1795543200:clear=1:" ++
            "mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93\x1b\\",
        writer.buffered(),
    );
}

const example_owner: Owner = .{
    .token = "dummy-token-replace-me",
    .pid = 74877,
    .time_s = 1795543200,
};

test "a command with a control character or no program sends a clear in place of a report" {
    const commands = [_]Command{
        .{ .argv = &.{ "/usr/bin/drinky", "--resume", "/tmp/a\nb.json" }, .cwd = "/tmp" },
        .{ .argv = &.{"/usr/bin/drinky"}, .cwd = "/tmp/\u{85}" },
        .{ .argv = &.{ "/usr/bin/drinky", "\xff" }, .cwd = "/tmp" },
        .{ .argv = &.{}, .cwd = "/tmp" },
    };
    for (&commands) |*command| {
        var buffer: [256]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try writeReport(&writer, &example_owner, command);
        try std.testing.expect(std.mem.find(u8, writer.buffered(), ":clear=1:") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, writer.buffered(), "\x1b]"));
    }
}

test "a report above the size limit follows a clear" {
    const long_path = "/" ++ @as([2000]u8, @splat('a'));
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try writeReport(&writer, &example_owner, &.{ .argv = &.{long_path}, .cwd = "/" });
    const written = writer.buffered();
    const clear = "\x1b]7577;pid=74877:time=1795543200:clear=1:";
    try std.testing.expect(std.mem.startsWith(u8, written, clear));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, written, "\x1b]7577;"));
}

test "a token needs 22 to 64 characters of the token alphabet" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { value: []const u8, valid: bool }{
        .{ .value = "dummy-token-replace-me", .valid = true },
        .{ .value = "short-token", .valid = false },
        .{ .value = "dummy-token-replace-me!", .valid = false },
        .{ .value = &@as([65]u8, @splat('a')), .valid = false },
    };
    for (cases) |case| {
        var environment: std.process.Environ.Map = .init(gpa);
        defer environment.deinit();
        try environment.put(token_variable, case.value);
        try std.testing.expectEqual(case.valid, token(&environment) != null);
    }
    var empty: std.process.Environ.Map = .init(gpa);
    defer empty.deinit();
    try std.testing.expect(token(&empty) == null);
}
