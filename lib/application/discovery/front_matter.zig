const std = @import("std");

const Parsed = struct {
    name: ?[]const u8,
    description: ?[]u8,
    user_invocable: bool,
    model_invocation_disabled: bool,
    run_hidden: bool,
    metadata_inline: bool,

    pub fn deinit(self: *Parsed, gpa: std.mem.Allocator) void {
        if (self.description) |description| gpa.free(description);
        self.* = undefined;
    }
};

const Scalar = struct {
    value: []const u8,
    quote: ?Quote = null,
};

const Quote = enum {
    double,
    single,

    fn of(byte: u8) ?Quote {
        return switch (byte) {
            '"' => .double,
            '\'' => .single,
            else => null,
        };
    }

    fn symbol(self: Quote) u8 {
        return switch (self) {
            .double => '"',
            .single => '\'',
        };
    }
};

const BlockHeader = struct {
    mode: Mode,
    indent: ?usize,

    const Mode = enum { literal, folded };
};

pub fn parse(
    gpa: std.mem.Allocator,
    data: []const u8,
) error{ OutOfMemory, MissingFrontmatter, UnclosedFrontmatter }!Parsed {
    var lines = std.mem.splitScalar(u8, data, '\n');
    const first = trimLine(lines.next() orelse return error.MissingFrontmatter);
    if (!frontmatterFence(first)) return error.MissingFrontmatter;

    var name: ?[]const u8 = null;
    var description_seen = false;
    var user_invocable = true;
    var model_invocation_disabled = false;
    var run_hidden = false;
    var metadata_inline = false;
    var closed = false;
    var description: std.Io.Writer.Allocating = .init(gpa);
    errdefer description.deinit();

    while (lines.next()) |raw_line| {
        const line = trimLine(raw_line);
        if (frontmatterFence(line)) {
            closed = true;
            break;
        }
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t') continue;

        const separator = std.mem.findScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..separator], " \t");
        const value = std.mem.trim(u8, line[separator + 1 ..], " \t");
        if (std.mem.eql(u8, key, "name")) {
            if (name == null and value.len > 0) name = scalarValue(value);
        } else if (std.mem.eql(u8, key, "description")) {
            if (description_seen) continue;
            description_seen = true;
            collectDescription(&lines, value, &description.writer) catch
                return error.OutOfMemory;
        } else if (std.mem.eql(u8, key, "user-invocable")) {
            user_invocable = !std.ascii.eqlIgnoreCase(scalarValue(value), "false");
        } else if (std.mem.eql(u8, key, "disable-model-invocation")) {
            model_invocation_disabled = std.ascii.eqlIgnoreCase(scalarValue(value), "true");
        } else if (std.mem.eql(u8, key, "metadata")) {
            const inline_value = scalar(value);
            if (inline_value.value.len > 0 or inline_value.quote != null) {
                metadata_inline = true;
            } else if (metadataRunHidden(&lines)) run_hidden = true;
        }
    }
    if (!closed) return error.UnclosedFrontmatter;

    return .{
        .name = name,
        .description = if (description_seen) try description.toOwnedSlice() else null,
        .user_invocable = user_invocable,
        .model_invocation_disabled = model_invocation_disabled,
        .run_hidden = run_hidden,
        .metadata_inline = metadata_inline,
    };
}

fn metadataRunHidden(lines: *std.mem.SplitIterator(u8, .scalar)) bool {
    var entry_indent: ?usize = null;
    var run_hidden = false;
    while (true) {
        const resume_index = lines.index;
        const line = trimLine(lines.next() orelse break);
        const indent = leadingWhitespace(line);
        if (indent == line.len or line[indent] == '#') continue;
        if (indent == 0) {
            lines.index = resume_index;
            break;
        }
        if ((entry_indent orelse indent) != indent) continue;
        entry_indent = indent;
        const entry = line[indent..];
        const separator = keySeparator(entry) orelse continue;
        if (!std.mem.eql(u8, scalarValue(entry[0..separator]), "drinky-run")) continue;
        const hidden = std.ascii.eqlIgnoreCase(scalarValue(entry[separator + 1 ..]), "hidden");
        if (hidden) run_hidden = true;
    }
    return run_hidden;
}

fn keySeparator(entry: []const u8) ?usize {
    const key_end = if (Quote.of(entry[0])) |quote|
        (flowClose(entry[1..], quote) orelse return null) + 2
    else
        0;
    const offset = std.mem.findScalar(u8, entry[key_end..], ':') orelse return null;
    return key_end + offset;
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r");
}

fn frontmatterFence(line: []const u8) bool {
    if (line.len == 0 or line[0] == ' ' or line[0] == '\t') return false;
    return std.mem.eql(u8, scalarValue(std.mem.trimEnd(u8, line, " \t")), "---");
}

fn scalar(value: []const u8) Scalar {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return .{ .value = "" };
    if (Quote.of(trimmed[0])) |quote| {
        const content = trimmed[1..];
        const end = flowClose(content, quote) orelse content.len;
        return .{ .value = content[0..end], .quote = quote };
    }
    for (trimmed, 0..) |byte, index| {
        if (byte == '#' and (index == 0 or std.ascii.isWhitespace(trimmed[index - 1]))) {
            return .{ .value = std.mem.trimEnd(u8, trimmed[0..index], " \t") };
        }
    }
    return .{ .value = trimmed };
}

fn scalarValue(value: []const u8) []const u8 {
    return scalar(value).value;
}

fn blockHeader(value: []const u8) ?BlockHeader {
    if (value.len == 0) return null;
    const mode: BlockHeader.Mode = switch (value[0]) {
        '|' => .literal,
        '>' => .folded,
        else => return null,
    };
    var indent: ?usize = null;
    var chomping_seen = false;
    for (value[1..]) |byte| switch (byte) {
        '1'...'9' => {
            if (indent != null) return null;
            indent = byte - '0';
        },
        '-', '+' => {
            if (chomping_seen) return null;
            chomping_seen = true;
        },
        else => return null,
    };
    return .{ .mode = mode, .indent = indent };
}

fn appendDescription(writer: *std.Io.Writer, raw: []const u8) !void {
    const part = scalar(raw);
    if (part.value.len == 0) return;
    if (writer.end > 0) try writer.writeByte(' ');
    const quote = part.quote orelse return writer.writeAll(part.value);
    try writeQuoted(writer, part.value, quote);
}

fn collectDescription(
    lines: *std.mem.SplitIterator(u8, .scalar),
    first_value: []const u8,
    out: *std.Io.Writer,
) !void {
    if (first_value.len > 0) {
        if (Quote.of(first_value[0])) |quote| {
            return collectQuoted(lines, first_value[1..], quote, out);
        }
    }
    if (blockHeader(scalarValue(first_value))) |header| return collectBlock(lines, &header, out);
    return collectPlain(lines, first_value, out);
}

fn collectPlain(
    lines: *std.mem.SplitIterator(u8, .scalar),
    first_value: []const u8,
    out: *std.Io.Writer,
) !void {
    try appendDescription(out, first_value);
    while (true) {
        const resume_index = lines.index;
        const line = trimLine(lines.next() orelse break);
        if (line.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') {
            lines.index = resume_index;
            break;
        }
        const part = std.mem.trim(u8, line, " \t");
        if (part.len > 0 and part[0] != '#') try appendDescription(out, part);
    }
}

fn collectQuoted(
    lines: *std.mem.SplitIterator(u8, .scalar),
    first_content: []const u8,
    quote: Quote,
    out: *std.Io.Writer,
) !void {
    if (flowClose(first_content, quote)) |end| {
        return writeQuoted(out, first_content[0..end], quote);
    }

    var started = false;
    var breaks: usize = 0;
    const opening = std.mem.trimEnd(u8, first_content, " \t");
    if (opening.len > 0) {
        try writeQuoted(out, opening, quote);
        started = true;
    }
    while (true) {
        const resume_index = lines.index;
        const line = trimLine(lines.next() orelse break);
        if (line.len == 0) {
            breaks += 1;
            continue;
        }
        if (line[0] != ' ' and line[0] != '\t') {
            lines.index = resume_index;
            break;
        }
        const content = std.mem.trimStart(u8, line, " \t");
        if (content.len == 0) {
            breaks += 1;
            continue;
        }
        if (flowClose(content, quote)) |end| {
            if (end > 0) {
                try foldSeparator(out, &started, &breaks);
                try writeQuoted(out, content[0..end], quote);
            }
            return;
        }
        try foldSeparator(out, &started, &breaks);
        try writeQuoted(out, std.mem.trimEnd(u8, content, " \t"), quote);
    }
}

fn collectBlock(
    lines: *std.mem.SplitIterator(u8, .scalar),
    header: *const BlockHeader,
    out: *std.Io.Writer,
) !void {
    var base_indent = header.indent;
    var started = false;
    while (true) {
        const resume_index = lines.index;
        const line = trimLine(lines.next() orelse break);
        const indent = leadingWhitespace(line);
        const blank = indent == line.len;
        if (!blank) {
            if (indent == 0) {
                lines.index = resume_index;
                break;
            }
            if (base_indent) |base| {
                if (indent < base) {
                    lines.index = resume_index;
                    break;
                }
            } else base_indent = indent;
        } else if (!started) continue;
        const strip = if (base_indent) |base| @min(base, indent) else 0;
        const content = if (blank) "" else line[strip..];
        if (started) switch (header.mode) {
            .literal => try out.writeByte('\n'),
            .folded => if (content.len == 0) {
                try out.writeByte('\n');
            } else if (out.end > 0 and out.buffer[out.end - 1] != '\n') {
                try out.writeByte(' ');
            },
        };
        try out.writeAll(content);
        started = true;
    }
}

fn flowClose(content: []const u8, quote: Quote) ?usize {
    var index: usize = 0;
    while (index < content.len) {
        const byte = content[index];
        if (quote == .double and byte == '\\' and index + 1 < content.len) {
            index += 2;
            continue;
        }
        if (byte == quote.symbol()) {
            if (quote == .single and index + 1 < content.len and content[index + 1] == '\'') {
                index += 2;
                continue;
            }
            return index;
        }
        index += 1;
    }
    return null;
}

fn foldSeparator(out: *std.Io.Writer, started: *bool, breaks: *usize) !void {
    if (!started.*) {
        started.* = true;
    } else if (breaks.* == 0) {
        try out.writeByte(' ');
    } else for (0..breaks.*) |_| try out.writeByte('\n');
    breaks.* = 0;
}

fn writeQuoted(out: *std.Io.Writer, value: []const u8, quote: Quote) !void {
    switch (quote) {
        .double => try writeDoubleQuoted(out, value),
        .single => try writeSingleQuoted(out, value),
    }
}

fn leadingWhitespace(line: []const u8) usize {
    var index: usize = 0;
    while (index < line.len and (line[index] == ' ' or line[index] == '\t')) index += 1;
    return index;
}

fn writeDoubleQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    var index: usize = 0;
    while (index < value.len) {
        const byte = value[index];
        if (byte != '\\' or index + 1 == value.len) {
            try writer.writeByte(byte);
            index += 1;
            continue;
        }
        const escaped = value[index + 1];
        index += 2;
        switch (escaped) {
            '0' => try writer.writeByte(0),
            'a' => try writer.writeByte(0x07),
            'b' => try writer.writeByte(0x08),
            't' => try writer.writeByte('\t'),
            'n' => try writer.writeByte('\n'),
            'v' => try writer.writeByte(0x0b),
            'f' => try writer.writeByte(0x0c),
            'r' => try writer.writeByte('\r'),
            'e' => try writer.writeByte(0x1b),
            ' ' => try writer.writeByte(' '),
            '"' => try writer.writeByte('"'),
            '/' => try writer.writeByte('/'),
            '\\' => try writer.writeByte('\\'),
            'N' => try writer.writeAll("\u{85}"),
            '_' => try writer.writeAll("\u{a0}"),
            'L' => try writer.writeAll("\u{2028}"),
            'P' => try writer.writeAll("\u{2029}"),
            'x', 'u', 'U' => {
                const width: usize = switch (escaped) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                const codepoint = hexCodepoint(value[index..], width) orelse {
                    try writer.writeByte('\\');
                    try writer.writeByte(escaped);
                    continue;
                };
                var buffer: [4]u8 = undefined;
                const encoded = std.unicode.utf8Encode(codepoint, &buffer) catch unreachable;
                try writer.writeAll(buffer[0..encoded]);
                index += width;
            },
            else => {
                try writer.writeByte('\\');
                try writer.writeByte(escaped);
            },
        }
    }
}

fn hexCodepoint(rest: []const u8, width: usize) ?u21 {
    if (rest.len < width) return null;
    var codepoint: u32 = 0;
    for (rest[0..width]) |character| {
        const digit = std.fmt.charToDigit(character, 16) catch return null;
        codepoint = codepoint * 16 + digit;
    }
    if (codepoint > 0x10ffff or (codepoint >= 0xd800 and codepoint <= 0xdfff)) return null;
    return @intCast(codepoint);
}

fn writeSingleQuoted(writer: *std.Io.Writer, value: []const u8) !void {
    var index: usize = 0;
    while (index < value.len) {
        if (value[index] == '\'' and index + 1 < value.len and value[index + 1] == '\'') {
            try writer.writeByte('\'');
            index += 2;
        } else {
            try writer.writeByte(value[index]);
            index += 1;
        }
    }
}

test "parses multiline descriptions and invocation policy" {
    var parsed = try parse(std.testing.allocator, "---\r\n" ++
        "name: example-skill\r\n" ++
        "description:\r\n" ++
        "  Handles examples and\r\n" ++
        "  explains when to use them.\r\n" ++
        "disable-model-invocation: true\r\n" ++
        "---\r\n" ++
        "# Example\r\n");
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("example-skill", parsed.name.?);
    try std.testing.expectEqualStrings(
        "Handles examples and explains when to use them.",
        parsed.description.?,
    );
    try std.testing.expect(parsed.model_invocation_disabled);
}

test "handles inline comments and quoted escapes" {
    var parsed = try parse(std.testing.allocator, "--- # frontmatter\n" ++
        "name: quoted\n" ++
        "description: \"Use # tags and \\\"quotes\\\".\" # metadata comment\n" ++
        "user-invocable: 'False' # omit from the picker\n" ++
        "disable-model-invocation: true # explicit only\n" ++
        "--- # end\n" ++
        "body\n");
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("quoted", parsed.name.?);
    try std.testing.expectEqualStrings("Use # tags and \"quotes\".", parsed.description.?);
    try std.testing.expect(!parsed.user_invocable);
    try std.testing.expect(parsed.model_invocation_disabled);
}

test "preserves block scalar content" {
    var literal = try parse(std.testing.allocator, "---\n" ++
        "name: literal\n" ++
        "description: |-\n" ++
        "  # literal heading\n" ++
        "  Use \"quotes\" # literally\n" ++
        "---\n");
    defer literal.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "# literal heading\nUse \"quotes\" # literally",
        literal.description.?,
    );

    var folded = try parse(std.testing.allocator, "---\n" ++
        "name: folded\n" ++
        "description: >-\n" ++
        "  First # literally\n" ++
        "  \"second\"\n" ++
        "---\n");
    defer folded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("First # literally \"second\"", folded.description.?);
}

test "decodes valid escapes, keeps invalid ones, and reads indented block headers" {
    var quoted = try parse(std.testing.allocator, "---\n" ++
        "name: escapes\n" ++
        "description: \"em\\u2014dash, tab\\tstop, and \\x41\"\n" ++
        "---\n");
    defer quoted.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("em\u{2014}dash, tab\tstop, and A", quoted.description.?);

    var invalid = try parse(std.testing.allocator, "---\n" ++
        "name: invalid\n" ++
        "description: \"half \\uD800, short \\x4, and odd \\xZZ\"\n" ++
        "---\n");
    defer invalid.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings(
        "half \\uD800, short \\x4, and odd \\xZZ",
        invalid.description.?,
    );

    var folded = try parse(std.testing.allocator, "---\n" ++
        "name: folded\n" ++
        "description: >2-\n" ++
        "  first\n" ++
        "  second\n" ++
        "---\n");
    defer folded.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("first second", folded.description.?);
}

test "folds multi-line flow scalars and never reads a quote as a block header" {
    const gpa = std.testing.allocator;

    var wrapped = try parse(gpa, "---\n" ++
        "name: wrapped\n" ++
        "description: \"Extract PDFs and\n" ++
        "  use when forms are mentioned.\"\n" ++
        "---\n");
    defer wrapped.deinit(gpa);
    try std.testing.expectEqualStrings(
        "Extract PDFs and use when forms are mentioned.",
        wrapped.description.?,
    );

    var pipe = try parse(gpa, "---\nname: pipe\ndescription: \"|\"\n---\n");
    defer pipe.deinit(gpa);
    try std.testing.expectEqualStrings("|", pipe.description.?);

    var single = try parse(gpa, "---\n" ++
        "name: single\n" ++
        "description: 'it''s a\n" ++
        "  multi-line value'\n" ++
        "---\n");
    defer single.deinit(gpa);
    try std.testing.expectEqualStrings("it's a multi-line value", single.description.?);
}

test "literal block scalars preserve relative indentation" {
    var parsed = try parse(std.testing.allocator, "---\n" ++
        "name: literal\n" ++
        "description: |-\n" ++
        "  line one\n" ++
        "    indented\n" ++
        "  line three\n" ++
        "---\n");
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("line one\n  indented\nline three", parsed.description.?);
}

test "block headers tolerate a trailing comment" {
    var parsed = try parse(std.testing.allocator, "---\n" ++
        "name: commented\n" ++
        "description: |- # header comment\n" ++
        "  body line\n" ++
        "---\n");
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("body line", parsed.description.?);
}

test "only a block metadata map can hide a skill from a run, and an inline value is flagged" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { entries: []const u8, run_hidden: bool, metadata_inline: bool }{
        .{
            .entries = "metadata: { note: \"before, drinky-run: hidden, after\" }\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata: { note: \"a # b\", drinky-run: hidden }\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata: {\n  drinky-run: hidden\n  }\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata: {drinky-run: hidden}\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata: \"\"\n  drinky-run: hidden\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata: |\n  drinky-run: hidden\n",
            .run_hidden = false,
            .metadata_inline = true,
        },
        .{
            .entries = "metadata:\n  drinky-run: hidden\n",
            .run_hidden = true,
            .metadata_inline = false,
        },
        .{
            .entries = "metadata: # client keys\n" ++
                "  author: example\n" ++
                "\n" ++
                "  # the run entry\n" ++
                "  \"drinky-run\": \"Hidden\" # in a run\n",
            .run_hidden = true,
            .metadata_inline = false,
        },
        .{
            .entries = "metadata:\n  note: \"before, drinky-run: hidden\"\n",
            .run_hidden = false,
            .metadata_inline = false,
        },
        .{
            .entries = "metadata:\n  \"drinky-run: 'hidden'\": shown\n",
            .run_hidden = false,
            .metadata_inline = false,
        },
        .{
            .entries = "metadata:\n  drinky-run: shown\n",
            .run_hidden = false,
            .metadata_inline = false,
        },
        .{
            .entries = "metadata:\n  author:\n    drinky-run: hidden\n",
            .run_hidden = false,
            .metadata_inline = false,
        },
        .{
            .entries = "drinky-run: hidden\n",
            .run_hidden = false,
            .metadata_inline = false,
        },
    };
    for (cases) |case| {
        const source = try gpa.print(
            "---\nname: case\n{s}description: after the map\n---\nbody\n",
            .{case.entries},
        );
        defer gpa.free(source);
        var parsed = try parse(gpa, source);
        defer parsed.deinit(gpa);
        try std.testing.expectEqual(case.run_hidden, parsed.run_hidden);
        try std.testing.expectEqual(case.metadata_inline, parsed.metadata_inline);
        try std.testing.expectEqualStrings("after the map", parsed.description.?);
    }
}

test "requires both fences" {
    try std.testing.expectError(
        error.MissingFrontmatter,
        parse(std.testing.allocator, "name: nope\n"),
    );
    try std.testing.expectError(
        error.UnclosedFrontmatter,
        parse(std.testing.allocator, "---\nname: nope\n"),
    );
}
