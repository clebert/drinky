const std = @import("std");

pub const sync_set = "\x1b[?2026h";
pub const sync_reset = "\x1b[?2026l";

pub const paste_set = "\x1b[?2004h";
pub const paste_reset = "\x1b[?2004l";

pub const paste_begin = "\x1b[200~";
pub const paste_end = "\x1b[201~";

pub const keyboard_set = "\x1b[>1u";
pub const keyboard_reset = "\x1b[<u";

pub const grapheme_set = "\x1b[?2027h";
pub const grapheme_reset = "\x1b[?2027l";

pub const string_end = "\x1b\\";

pub const link_set = "\x1b]8;;";
pub const link_reset = link_set ++ string_end;

pub const program_status_set = "\x1b]7501;";
pub const program_status_reset = program_status_set ++ "state=clear" ++ string_end;

pub const program_resume_set = "\x1b]7577;";

pub const cursor_hide = "\x1b[?25l";
pub const cursor_show = "\x1b[?25h";

pub const screen_alternate_set = "\x1b[?1049h";
pub const screen_alternate_reset = "\x1b[?1049l";

pub const scroll_alternate_set = "\x1b[?1007s\x1b[?1007h";
pub const scroll_alternate_reset = "\x1b[?1007r";

pub const mouse_report_set = "\x1b[?1000h\x1b[?1006h";
pub const mouse_report_reset = "\x1b[?1006l\x1b[?1000l";

pub const screen_clear_below = "\x1b[0J";
pub const screen_repaint = "\x1b[2J\x1b[H";
pub const screen_reset = screen_repaint ++ "\x1b[3J";

pub fn copyToClipboard(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    if (writer.end != 0) try writer.flush();
    errdefer writer.end = 0;
    try writer.writeAll("\x1b]52;c;");
    try std.base64.standard.Encoder.encodeWriter(writer, text);
    try writer.writeAll(string_end);
    writer.flush() catch |err| {
        if (writer.end == 0) return err;
        try writer.flush();
    };
}

pub fn cursorMove(writer: *std.Io.Writer, comptime final: u8, count: usize) !void {
    if (count == 0) return;
    try writer.print("\x1b[{d}{c}", .{ count, final });
}

pub fn eraseCharacters(writer: *std.Io.Writer, count: usize) !void {
    std.debug.assert(count > 0);
    try writer.print("\x1b[{d}X", .{count});
}

test "a clipboard write sends one OSC 52 sequence even if the first flush fails" {
    const Sink = struct {
        writer: std.Io.Writer,
        attempts: usize = 0,

        fn flush(writer: *std.Io.Writer) std.Io.Writer.Error!void {
            const self: *@This() = @fieldParentPtr("writer", writer);
            self.attempts += 1;
            if (self.attempts == 1) return error.WriteFailed;
        }
    };
    var buffer: [64]u8 = undefined;
    var sink: Sink = .{ .writer = .{
        .buffer = &buffer,
        .vtable = &.{ .drain = std.Io.Writer.failingDrain, .flush = Sink.flush },
    } };
    try copyToClipboard(&sink.writer, "hello");
    try std.testing.expectEqual(2, sink.attempts);
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", sink.writer.buffered());
}

test "cursor motion emits nothing at zero" {
    var buffer: [16]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try cursorMove(&writer, 'A', 0);
    try cursorMove(&writer, 'B', 0);
    try cursorMove(&writer, 'C', 0);
    try std.testing.expectEqualStrings("", writer.buffered());
    try cursorMove(&writer, 'A', 2);
    try cursorMove(&writer, 'B', 3);
    try cursorMove(&writer, 'C', 4);
    try std.testing.expectEqualStrings("\x1b[2A\x1b[3B\x1b[4C", writer.buffered());
}
