const std = @import("std");

const grapheme = @import("grapheme.zig");

pub const Wrapper = struct {
    text: []const u8,
    columns_max: usize,
    line_start: usize = 0,
    done: bool = false,

    pub const Span = struct { start: usize, end: usize };

    pub fn next(self: *Wrapper) ?[]const u8 {
        const span = self.nextSpan() orelse return null;
        return rowText(self.text[span.start..span.end]);
    }

    pub fn nextSpan(self: *Wrapper) ?Span {
        if (self.done) return null;
        const text = self.text;
        const start = self.line_start;
        var columns: usize = 0;
        var index = start;
        while (index < text.len) {
            if (NativeRows.LineBreaks.lf.length(text[index..])) |length| {
                self.line_start = index + length;
                return .{ .start = start, .end = index };
            }
            const word = nextWord(text[index..], self.columns_max);
            std.debug.assert(word.bytes > 0);
            if (columns + word.columns > self.columns_max) {
                if (index > start) {
                    self.line_start = index;
                    return .{ .start = start, .end = index };
                }
                const cut = truncate(text[index..][0..word.bytes], self.columns_max);
                std.debug.assert(cut.len > 0);
                self.line_start = index + cut.len;
                return .{ .start = start, .end = self.line_start };
            }
            columns += word.columns + word.blank_columns;
            index += word.bytes;
        }
        self.done = true;
        return .{ .start = start, .end = text.len };
    }
};

pub const NativeRows = struct {
    text: []const u8,
    start: ?usize = 0,
    columns: usize,
    continued: bool = false,
    breaks: LineBreaks = .lf,

    pub const LineBreaks = enum {
        lf,
        unicode,

        fn separators(self: LineBreaks) []const []const u8 {
            return switch (self) {
                .lf => &.{},
                .unicode => &.{ "\u{2028}", "\u{2029}" },
            };
        }

        pub fn count(self: LineBreaks, text: []const u8) usize {
            var total = std.mem.count(u8, text, "\n");
            for (self.separators()) |separator| total += std.mem.count(u8, text, separator);
            return total;
        }

        fn length(self: LineBreaks, text: []const u8) ?usize {
            if (text[0] == '\n') return 1;
            if (text[0] == '\r' and text.len > 1 and text[1] == '\n') return 2;
            if (text[0] < 0x80) return null;
            for (self.separators()) |separator| {
                if (std.mem.startsWith(u8, text, separator)) return separator.len;
            }
            return null;
        }
    };

    pub const Row = struct {
        text: []const u8,
        start: usize,
        continued: bool,
        caret_end: usize,
    };

    pub const Position = struct { offset: usize, column: usize };
    pub const Measurement = struct {
        rows: usize,
        caret: Caret,
        margin_start: ?usize = null,
    };

    pub fn init(text: []const u8, columns: usize) NativeRows {
        std.debug.assert(columns > 0);
        return .{ .text = text, .columns = columns };
    }

    pub fn advance(self: *const NativeRows, at: Position) Position {
        const unit = displayUnit(self.text[at.offset..]);
        const width = switch (unit.kind) {
            .tab => if (at.column == self.columns) 1 else tabColumns(at.column, self.columns),
            .text, .replacement, .line_break => fittedColumns(&unit, self.columns),
        };
        return .{ .offset = at.offset + unit.bytes, .column = at.column + width };
    }

    pub fn next(self: *NativeRows) ?Row {
        const start = self.start orelse return null;
        const continued = self.continued;
        var at: Position = .{ .offset = start, .column = 0 };
        var caret_end = start;
        self.continued = false;
        while (at.offset < self.text.len) {
            if (self.breaks.length(self.text[at.offset..])) |length| {
                self.start = at.offset + length;
                caret_end = at.offset;
                break;
            }
            const after = self.advance(at);
            if (after.column > self.columns) {
                self.start = at.offset;
                self.continued = true;
                break;
            }
            if (at.column < self.columns) caret_end = at.offset;
            at = after;
        } else {
            self.start = null;
            if (at.column < self.columns) caret_end = at.offset;
        }
        return .{
            .text = self.text[start..at.offset],
            .start = start,
            .continued = continued,
            .caret_end = caret_end,
        };
    }

    pub fn measure(self: *const NativeRows, offset: usize) Measurement {
        var iterator = init(self.text, self.columns);
        iterator.breaks = self.breaks;
        var result: Measurement = .{ .rows = 0, .caret = .{ .row = 0, .column = 0 } };
        while (iterator.next()) |row| : (result.rows += 1) {
            if (row.start > offset) continue;
            if (iterator.start) |start| if (start <= offset) continue;
            var at: Position = .{ .offset = row.start, .column = 0 };
            const end = @min(offset, row.start + row.text.len);
            var last = row.start;
            while (at.offset < end) {
                const after = self.advance(at);
                if (after.column > at.column) last = at.offset;
                at = after;
            }
            if (at.column < self.columns) {
                result.caret = .{ .row = result.rows, .column = at.column };
            } else if (iterator.start != null and !iterator.continued) {
                result.caret = .{ .row = result.rows, .column = self.columns - 1 };
                result.margin_start = last;
            } else {
                result.caret = .{ .row = result.rows + 1, .column = 0 };
            }
        }
        return result;
    }
};

const Caret = struct {
    row: usize,
    column: usize,

    const Options = struct { offset: usize, columns_max: usize };
};

const Word = struct { bytes: usize, columns: usize, blank_columns: usize };
const Fitting = struct {
    columns: usize,
    at_margin: bool = true,
    tabs: Tabs = .single,

    const Tabs = union(enum) { single, stops: struct { column: usize } };
};

const tab_stop_columns = 8;

const UnitKind = enum { text, tab, replacement, line_break };

const DisplayUnit = struct {
    bytes: usize,
    columns: usize,
    kind: UnitKind,
};

pub const grapheme_boundary = "\u{200B}";

const replacement = grapheme_boundary ++ "�" ++ grapheme_boundary;
const tab = grapheme_boundary ++ " " ++ grapheme_boundary;

pub fn ofText(text: []const u8) usize {
    return fittedWidth(text, std.math.maxInt(usize));
}

pub fn truncate(text: []const u8, columns_max: usize) []const u8 {
    var columns: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const unit = displayUnit(text[index..]);
        const unit_columns = fittedColumns(&unit, columns_max);
        if (unit.kind == .line_break or (unit.columns > 0 and unit_columns == 0) or
            columns + unit_columns > columns_max) break;
        columns += unit_columns;
        index += unit.bytes;
    }
    return text[0..index];
}

pub fn writeFitted(writer: *std.Io.Writer, text: []const u8, options: Fitting) !usize {
    var columns: usize = 0;
    var index: usize = 0;
    var at_margin = options.at_margin;
    while (index < text.len) {
        const bytes = text[index..];
        const unit = displayUnit(bytes);
        index += unit.bytes;
        if (at_margin and unit.columns == 0) continue;
        const fitted = fittedColumns(&unit, options.columns -| columns);
        if (unit.columns > 0 and fitted == 0) break;
        const skip = if (at_margin) grapheme_boundary.len else 0;
        switch (unit.kind) {
            .text => if (unit.columns == fitted) {
                try writer.writeAll(bytes[0..unit.bytes]);
            } else {
                try writer.writeAll(replacement[skip..]);
            },
            .tab => switch (options.tabs) {
                .single => try writer.writeAll(tab[skip..]),
                .stops => |stops| {
                    const column = stops.column + columns;
                    const spaces = tabColumns(column, stops.column + options.columns);
                    const before_tab = text[0 .. index - unit.bytes];
                    if (!at_margin and grapheme.endsJoining(before_tab))
                        try writer.writeAll(grapheme_boundary);
                    try writer.splatBytesAll(" ", spaces);
                    if (grapheme.startsJoining(text[index..]))
                        try writer.writeAll(grapheme_boundary);
                    at_margin = false;
                    columns += spaces;
                    continue;
                },
            },
            .replacement => try writer.writeAll(replacement[skip..]),
            .line_break => try writer.writeAll(grapheme_boundary),
        }
        at_margin = false;
        columns += fitted;
    }
    return columns;
}

pub fn wrapper(text: []const u8, columns_max: usize) Wrapper {
    return .{ .text = text, .columns_max = columns_max };
}

pub fn rowText(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, " \t");
}

pub fn rows(text: []const u8, columns_max: usize) usize {
    var iterator = wrapper(text, columns_max);
    var count: usize = 0;
    while (iterator.nextSpan()) |_| count += 1;
    return count;
}

pub fn caret(text: []const u8, options: Caret.Options) Caret {
    const target = @min(options.offset, text.len);
    var iterator = wrapper(text, options.columns_max);
    var result: Caret = .{ .row = 0, .column = 0 };
    var row: usize = 0;
    while (iterator.nextSpan()) |span| : (row += 1) {
        if (span.start > target) break;
        const line = text[span.start..@min(span.end, target)];
        result = .{
            .row = row,
            .column = @min(fittedWidth(line, options.columns_max), options.columns_max),
        };
    }
    if (options.columns_max != 0 and result.column == options.columns_max) {
        result.row += 1;
        result.column = 0;
    }
    return result;
}

pub fn nextWord(text: []const u8, columns_max: usize) Word {
    var result: Word = .{ .bytes = 0, .columns = 0, .blank_columns = 0 };
    while (result.bytes < text.len) {
        const rest = text[result.bytes..];
        if (NativeRows.LineBreaks.lf.length(rest) != null) return result;
        const unit = displayUnit(rest);
        if (blankUnit(rest, &unit)) break;
        result.columns += fittedColumns(&unit, columns_max);
        result.bytes += unit.bytes;
        if (result.columns > columns_max) {
            result.columns = columns_max + 1;
            return result;
        }
    }
    while (result.bytes < text.len) {
        const unit = displayUnit(text[result.bytes..]);
        if (!blankUnit(text[result.bytes..], &unit)) break;
        result.blank_columns += fittedColumns(&unit, columns_max);
        result.bytes += unit.bytes;
    }
    return result;
}

pub fn boundaryAfter(text: []const u8, offset: usize) usize {
    if (offset >= text.len) return text.len;
    const rest = text[offset..];
    const length = NativeRows.LineBreaks.unicode.length(rest) orelse displayUnit(rest).bytes;
    return offset + length;
}

pub fn boundaryBefore(text: []const u8, offset: usize) usize {
    const target = @min(offset, text.len);
    var boundary: usize = 0;
    var index: usize = 0;
    while (index < target) {
        boundary = index;
        index = boundaryAfter(text, index);
    }
    return boundary;
}

pub fn boundaryAtOrAfter(text: []const u8, offset: usize) usize {
    if (offset >= text.len) return text.len;
    var index: usize = 0;
    while (index < offset) index = boundaryAfter(text, index);
    return index;
}

fn tabColumns(column: usize, columns_max: usize) usize {
    const stop = tab_stop_columns - column % tab_stop_columns;
    return @min(stop, columns_max -| column);
}

fn displayUnit(text: []const u8) DisplayUnit {
    const lead = text[0];
    if (lead < 0x80) return switch (lead) {
        '\n' => .{ .bytes = 1, .columns = 0, .kind = .line_break },
        '\t' => .{ .bytes = 1, .columns = 1, .kind = .tab },
        0x00...0x08, 0x0b...0x1f, 0x7f => .{ .bytes = 1, .columns = 1, .kind = .replacement },
        else => printableUnit(text),
    };

    const length = std.unicode.utf8ByteSequenceLength(lead) catch return replacementUnit();
    if (text.len < length) return replacementUnit();
    const codepoint = std.unicode.utf8Decode(text[0..length]) catch return replacementUnit();
    if (codepoint >= 0x80 and codepoint <= 0x9f) {
        return .{ .bytes = length, .columns = 1, .kind = .replacement };
    }
    return printableUnit(text);
}

fn printableUnit(text: []const u8) DisplayUnit {
    const step = grapheme.stepAt(text);
    return .{ .bytes = step.bytes, .columns = step.columns, .kind = .text };
}

fn replacementUnit() DisplayUnit {
    return .{ .bytes = 1, .columns = 1, .kind = .replacement };
}

fn blankUnit(text: []const u8, unit: *const DisplayUnit) bool {
    return unit.bytes == 1 and (text[0] == ' ' or text[0] == '\t');
}

fn fittedWidth(text: []const u8, columns_max: usize) usize {
    var columns: usize = 0;
    var index: usize = 0;
    while (index < text.len) {
        const unit = displayUnit(text[index..]);
        columns += fittedColumns(&unit, columns_max);
        index += unit.bytes;
    }
    return columns;
}

fn fittedColumns(unit: *const DisplayUnit, columns_max: usize) usize {
    if (unit.columns == 0 or unit.columns <= columns_max) return unit.columns;
    return @intFromBool(columns_max > 0);
}

test ofText {
    try std.testing.expectEqual(@as(usize, 5), ofText("hello"));
    try std.testing.expectEqual(@as(usize, 0), ofText(""));
    try std.testing.expectEqual(@as(usize, 1), ofText("é"));
    try std.testing.expectEqual(@as(usize, 6), ofText("a\x1b[31m"));
    try std.testing.expectEqual(@as(usize, 2), ofText("x\x1b"));
    try std.testing.expectEqual(@as(usize, 4), ofText("\x1b[31"));
}

test "ofText measures wide glyphs and zero-width marks" {
    try std.testing.expectEqual(@as(usize, 4), ofText("你好"));
    try std.testing.expectEqual(@as(usize, 2), ofText("😀"));
    try std.testing.expectEqual(@as(usize, 4), ofText("a你b"));
    try std.testing.expectEqual(@as(usize, 1), ofText("e\u{0301}"));
}

test "ofText canonicalizes controls and malformed utf-8" {
    try std.testing.expectEqual(@as(usize, 3), ofText("a\tb"));
    try std.testing.expectEqual(@as(usize, 1), ofText("\x7f"));
    try std.testing.expectEqual(@as(usize, 1), ofText("\xc2\x9b"));
    try std.testing.expectEqual(@as(usize, 1), ofText("\xff"));
    try std.testing.expectEqual(@as(usize, 2), ofText("\xf0\x9f"));
    try std.testing.expectEqual(@as(usize, 3), ofText("\xf0\x9f\x98"));
    try std.testing.expectEqual(@as(usize, 2), ofText("\xe4\xb8"));
    try std.testing.expectEqual(@as(usize, 2), ofText("\xe2A"));
}

test "writeFitted without a column limit writes each unit in its canonical form" {
    const unlimited: Fitting = .{ .columns = std.math.maxInt(usize) };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const input = "a\t\x07\x1b\xc2\x9b\x7f\xff\xf0\x9f\nb";
    const columns = try writeFitted(&out.writer, input, unlimited);
    try std.testing.expectEqualStrings(
        "a" ++ grapheme_boundary ++ " " ++ grapheme_boundary ++ replacement ++ replacement ++
            replacement ++ replacement ++ replacement ++ replacement ++ replacement ++
            grapheme_boundary ++ "b",
        out.written(),
    );
    try std.testing.expectEqual(@as(usize, 10), columns);
    try std.testing.expectEqual(columns, ofText(out.written()));

    out.clearRetainingCapacity();
    _ = try writeFitted(&out.writer, "a\xd8\x80\xff", unlimited);
    try std.testing.expectEqualStrings("a\xd8\x80" ++ replacement, out.written());

    out.clearRetainingCapacity();
    const separated_columns = try writeFitted(&out.writer, "\x1b\u{FE0F}", unlimited);
    try std.testing.expectEqualStrings("�" ++ grapheme_boundary ++ "\u{FE0F}", out.written());
    try std.testing.expectEqual(@as(usize, 1), separated_columns);
    try std.testing.expectEqual(separated_columns, ofText(out.written()));

    out.clearRetainingCapacity();
    const tab_columns = try writeFitted(&out.writer, "\t\u{FE0F}", unlimited);
    try std.testing.expectEqualStrings(
        " " ++ grapheme_boundary ++ "\u{FE0F}",
        out.written(),
    );
    try std.testing.expectEqual(@as(usize, 1), tab_columns);
    try std.testing.expectEqual(tab_columns, ofText(out.written()));

    out.clearRetainingCapacity();
    const prepend_columns = try writeFitted(&out.writer, "\u{0D4E}\t\x1b", unlimited);
    try std.testing.expectEqualStrings(
        "\u{0D4E}" ++ grapheme_boundary ++ " " ++ grapheme_boundary ++ replacement,
        out.written(),
    );
    try std.testing.expectEqual(prepend_columns, ofText(out.written()));

    out.clearRetainingCapacity();
    const line_break_columns = try writeFitted(&out.writer, "\u{0D4E}\nA", unlimited);
    try std.testing.expectEqualStrings("\u{0D4E}" ++ grapheme_boundary ++ "A", out.written());
    try std.testing.expectEqual(line_break_columns, ofText(out.written()));
}

test "writeFitted keeps the selector after a tab only when the tab fits" {
    const full = "#" ++ grapheme_boundary ++ " " ++ grapheme_boundary ++ "\u{FE0F}";
    for ([_]struct { columns: usize, expected: []const u8 }{
        .{ .columns = 2, .expected = full },
        .{ .columns = 1, .expected = "#" },
    }) |case| {
        var buffer: [full.len]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const columns = try writeFitted(&writer, "#\t\u{FE0F}", .{ .columns = case.columns });
        try std.testing.expectEqual(case.columns, columns);
        try std.testing.expectEqual(columns, ofText(writer.buffered()));
        try std.testing.expectEqualStrings(case.expected, writer.buffered());
    }
}

test "only a standardized emoji variation sequence widens a narrow character" {
    try std.testing.expectEqual(@as(usize, 0), ofText("\u{FE0F}"));
    try std.testing.expectEqual(@as(usize, 1), ofText("A\u{FE0F}"));
    try std.testing.expectEqual(@as(usize, 2), ofText("#\u{FE0F}"));
    try std.testing.expectEqual(@as(usize, 1), rows("\t\u{FE0F}abc", 5));
}

test "a grapheme wider than one column has a fitted replacement" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const columns = try writeFitted(&out.writer, "你", .{ .columns = 1 });
    try std.testing.expectEqualStrings("�" ++ grapheme_boundary, out.written());
    try std.testing.expectEqual(@as(usize, 1), columns);
    try std.testing.expectEqual(@as(usize, 1), rows("你", 1));
    try expectCaret(&.{ .text = "你", .offset = 3, .columns_max = 1, .row = 1 });
}

test "grapheme clusters measure as one terminal cell" {
    try std.testing.expectEqual(@as(usize, 2), ofText("❤\u{FE0F}"));
    try std.testing.expectEqual(@as(usize, 1), ofText("❤\u{FE0E}"));
    try std.testing.expectEqual(@as(usize, 2), ofText("1\u{FE0F}\u{20E3}"));
    try std.testing.expectEqual(@as(usize, 2), ofText("👍\u{1F3FD}"));
    try std.testing.expectEqual(@as(usize, 2), ofText("👨\u{200D}👩\u{200D}👧\u{200D}👦"));
    try std.testing.expectEqual(@as(usize, 2), ofText("🇯🇵"));
    try std.testing.expectEqual(@as(usize, 4), ofText("🇯🇵🇺🇸"));
}

test truncate {
    try std.testing.expectEqualStrings("hel", truncate("hello", 3));
    try std.testing.expectEqualStrings("hello", truncate("hello", 10));
    try std.testing.expectEqualStrings("", truncate("hello", 0));
    try std.testing.expectEqualStrings("", truncate("", 3));
    try std.testing.expectEqualStrings("a\x1b", truncate("a\x1b[31mbc", 2));
    try std.testing.expectEqualStrings("ab", truncate("abc\x1b[0m", 2));
    try std.testing.expectEqualStrings("ab", truncate("ab\ncd", 10));
    try std.testing.expectEqualStrings("你", truncate("你好", 3));
    try std.testing.expectEqualStrings("你", truncate("你好", 2));
    try std.testing.expectEqualStrings("你", truncate("你好", 1));
    try std.testing.expectEqualStrings("🇯🇵", truncate("🇯🇵", 2));
    try std.testing.expectEqualStrings("🇯🇵", truncate("🇯🇵", 1));
}

test wrapper {
    var basic = wrapper("abcdef", 3);
    try std.testing.expectEqualStrings("abc", basic.next().?);
    try std.testing.expectEqualStrings("def", basic.next().?);
    try std.testing.expect(basic.next() == null);

    var tabbed = wrapper("ab\tcd", 4);
    try std.testing.expectEqualStrings("ab", tabbed.next().?);
    try std.testing.expectEqualStrings("cd", tabbed.next().?);
    try std.testing.expect(tabbed.next() == null);

    var wide = wrapper("你好世", 3);
    try std.testing.expectEqualStrings("你", wide.next().?);
    try std.testing.expectEqualStrings("好", wide.next().?);
    try std.testing.expectEqualStrings("世", wide.next().?);
    try std.testing.expect(wide.next() == null);

    var empty = wrapper("", 3);
    try std.testing.expectEqualStrings("", empty.next().?);
    try std.testing.expect(empty.next() == null);

    var trailing = wrapper("ab\n", 10);
    try std.testing.expectEqualStrings("ab", trailing.next().?);
    try std.testing.expectEqualStrings("", trailing.next().?);
    try std.testing.expect(trailing.next() == null);

    var newline = wrapper("ab\ncd", 10);
    try std.testing.expectEqualStrings("ab", newline.next().?);
    try std.testing.expectEqualStrings("cd", newline.next().?);
    try std.testing.expect(newline.next() == null);

    var narrow = wrapper("ab cd\nef", 0);
    try std.testing.expectEqualStrings("ab cd", narrow.next().?);
    try std.testing.expectEqualStrings("ef", narrow.next().?);
    try std.testing.expect(narrow.next() == null);
}

test "word wrapping keeps CRLF between source spans" {
    for ([_]usize{ 4, 80, 0 }) |columns| {
        var lines = wrapper("abcd\r\nx", columns);
        try std.testing.expectEqual(Wrapper.Span{ .start = 0, .end = 4 }, lines.nextSpan().?);
        try std.testing.expectEqual(Wrapper.Span{ .start = 6, .end = 7 }, lines.nextSpan().?);
        try std.testing.expect(lines.nextSpan() == null);
    }
}

test "the wrap breaks between words and keeps each word whole" {
    var prose = wrapper("one two three", 7);
    try std.testing.expectEqualStrings("one two", prose.next().?);
    try std.testing.expectEqualStrings("three", prose.next().?);
    try std.testing.expect(prose.next() == null);

    var early = wrapper("aaa bbbb", 5);
    try std.testing.expectEqualStrings("aaa", early.next().?);
    try std.testing.expectEqualStrings("bbbb", early.next().?);
    try std.testing.expect(early.next() == null);

    var long = wrapper("aaa bbbbbbb", 5);
    try std.testing.expectEqualStrings("aaa", long.next().?);
    try std.testing.expectEqualStrings("bbbbb", long.next().?);
    try std.testing.expectEqualStrings("bb", long.next().?);
    try std.testing.expect(long.next() == null);

    const spaced = "abcde   fgh";
    var blanks = wrapper(spaced, 5);
    const first = blanks.nextSpan().?;
    try std.testing.expectEqual(Wrapper.Span{ .start = 0, .end = 8 }, first);
    try std.testing.expectEqualStrings("abcde", rowText(spaced[first.start..first.end]));
    try std.testing.expectEqualStrings("fgh", blanks.next().?);
    try std.testing.expect(blanks.next() == null);

    var joined = wrapper("ab c\u{00A0}d", 4);
    try std.testing.expectEqualStrings("ab", joined.next().?);
    try std.testing.expectEqualStrings("c\u{00A0}d", joined.next().?);
    try std.testing.expect(joined.next() == null);
}

test nextWord {
    const one: Word = .{ .bytes = 4, .columns = 3, .blank_columns = 1 };
    try std.testing.expectEqual(one, nextWord("one two", 80));
    const last: Word = .{ .bytes = 3, .columns = 3, .blank_columns = 0 };
    try std.testing.expectEqual(last, nextWord("two", 80));
    const blanks: Word = .{ .bytes = 2, .columns = 0, .blank_columns = 2 };
    try std.testing.expectEqual(blanks, nextWord("  two", 80));
    const empty: Word = .{ .bytes = 0, .columns = 0, .blank_columns = 0 };
    try std.testing.expectEqual(empty, nextWord("", 80));
    const wide: Word = .{ .bytes = 8, .columns = 4, .blank_columns = 2 };
    try std.testing.expectEqual(wide, nextWord("你好\t x", 80));
    const line: Word = .{ .bytes = 2, .columns = 2, .blank_columns = 0 };
    try std.testing.expectEqual(line, nextWord("ab\ncd", 80));
    const line_blanks: Word = .{ .bytes = 3, .columns = 2, .blank_columns = 1 };
    try std.testing.expectEqual(line_blanks, nextWord("ab \ncd", 80));
    const broken: Word = .{ .bytes = 0, .columns = 0, .blank_columns = 0 };
    try std.testing.expectEqual(broken, nextWord("\nab", 80));
    const narrow: Word = .{ .bytes = 6, .columns = 2, .blank_columns = 0 };
    try std.testing.expectEqual(narrow, nextWord("你好", 1));
    const none: Word = .{ .bytes = 4, .columns = 0, .blank_columns = 0 };
    try std.testing.expectEqual(none, nextWord("word", 0));
    const stopped: Word = .{ .bytes = 4, .columns = 4, .blank_columns = 0 };
    try std.testing.expectEqual(stopped, nextWord("abcdef gh", 3));
    const saturated: Word = .{ .bytes = 6, .columns = 3, .blank_columns = 0 };
    try std.testing.expectEqual(saturated, nextWord("你你x", 2));
}

test rows {
    try std.testing.expectEqual(@as(usize, 1), rows("", 3));
    try std.testing.expectEqual(@as(usize, 2), rows("abcd", 3));
    try std.testing.expectEqual(@as(usize, 2), rows("one two three", 7));
}

test "only the Unicode policy starts native rows at line and paragraph separators" {
    var lines = NativeRows.init("a\u{2028}b\u{2029}c", 10);
    try std.testing.expectEqual(1, lines.measure(0).rows);
    lines.breaks = .unicode;
    try std.testing.expectEqual(3, lines.measure(0).rows);
}

test "native measurements cover the whole text and preserve the iterator position" {
    var lines = NativeRows.init("ab\r\ncd", 10);
    try std.testing.expectEqualStrings("ab", lines.next().?.text);
    try std.testing.expectEqual(2, lines.measure(2).rows);
    try std.testing.expectEqual(Caret{ .row = 0, .column = 2 }, lines.measure(2).caret);
    try std.testing.expectEqualStrings("cd", lines.next().?.text);
    const end = lines.measure(lines.text.len);
    try std.testing.expectEqual(2, end.rows);
    try std.testing.expectEqual(Caret{ .row = 1, .column = 2 }, end.caret);
    try std.testing.expect(lines.next() == null);
}

test "display boundaries keep CRLF together and separate malformed bytes" {
    try std.testing.expectEqual(@as(usize, 1), boundaryAfter("\xf0\x9f", 0));
    try std.testing.expectEqual(@as(usize, 1), boundaryBefore("\xf0\x9f", 2));
    try std.testing.expectEqual(@as(usize, 1), boundaryBefore("ab", 100));
    try std.testing.expectEqual(0, boundaryBefore("\r\n", 2));
    try std.testing.expectEqual(2, boundaryAfter("\r\n", 0));
    try std.testing.expectEqual(2, boundaryAtOrAfter("\r\n", 1));
    try std.testing.expectEqual(@as(usize, 2), boundaryAfter("\xc2\x9b", 0));
    try std.testing.expectEqual(@as(usize, 3), boundaryAtOrAfter("e\u{0301}", 1));
}

const CaretCase = struct {
    text: []const u8,
    offset: usize,
    columns_max: usize,
    row: usize = 0,
    column: usize = 0,
};

fn expectCaret(case: *const CaretCase) !void {
    errdefer std.debug.print("The caret case is \"{s}\" at offset {d} in {d} columns.\n", .{
        case.text,
        case.offset,
        case.columns_max,
    });
    const expected: Caret = .{ .row = case.row, .column = case.column };
    const options: Caret.Options = .{ .offset = case.offset, .columns_max = case.columns_max };
    try std.testing.expectEqual(expected, caret(case.text, options));
}

test caret {
    for ([_]CaretCase{
        .{ .text = "", .offset = 0, .columns_max = 3 },
        .{ .text = "he", .offset = 2, .columns_max = 3, .column = 2 },
        .{ .text = "hel", .offset = 3, .columns_max = 3, .row = 1 },
        .{ .text = "你你", .offset = 6, .columns_max = 4, .row = 1 },
        .{ .text = "hello", .offset = 4, .columns_max = 3, .row = 1, .column = 1 },
        .{ .text = "你好", .offset = 6, .columns_max = 3, .row = 1, .column = 2 },
        .{ .text = "ab\ncd", .offset = 4, .columns_max = 10, .row = 1, .column = 1 },
        .{ .text = "a\n", .offset = 2, .columns_max = 10, .row = 1 },
        .{ .text = "a\n\n", .offset = 3, .columns_max = 10, .row = 2 },
        .{ .text = "abcd", .offset = 1, .columns_max = 3, .column = 1 },
        .{ .text = "abcd", .offset = 3, .columns_max = 3, .row = 1 },
    }) |case| try expectCaret(&case);
}

test "a caret reads the row the word wrap gives it" {
    for ([_]CaretCase{
        .{ .text = "aaa bbbb", .offset = 6, .columns_max = 5, .row = 1, .column = 2 },
        .{ .text = "aaa bbbb", .offset = 4, .columns_max = 5, .row = 1 },
        .{ .text = "abcde  f", .offset = 6, .columns_max = 5, .row = 1 },
        .{ .text = "abcde  f", .offset = 7, .columns_max = 5, .row = 1 },
    }) |case| try expectCaret(&case);
}

test "the last caret on a native row stops before the soft wrap" {
    var iterator = NativeRows.init("aaa bbbb", 5);
    try std.testing.expectEqual(4, iterator.next().?.caret_end);
    try std.testing.expectEqual(8, iterator.next().?.caret_end);

    const texts = [_][]const u8{
        "",
        "aaa bbbb",
        "abcde  f",
        "abc\ndef",
        "aaa  ",
        "你好世界",
        "a\tb",
        "a\t\nb",
        "abcde\r\nx",
    };
    for ([_]usize{ 5, 2, 1 }) |columns| {
        for (texts) |text| {
            var lines = NativeRows.init(text, columns);
            var index: usize = 0;
            while (lines.next()) |row| : (index += 1) {
                const end = row.caret_end;
                try std.testing.expect(row.start <= end and end <= row.start + row.text.len);
                var offset = row.start;
                while (offset <= end) {
                    try std.testing.expectEqual(index, lines.measure(offset).caret.row);
                    if (offset == text.len) break;
                    offset = boundaryAfter(text, offset);
                }
                if (end == text.len) continue;
                try std.testing.expect(lines.measure(boundaryAfter(text, end)).caret.row > index);
            }
        }
    }
}
